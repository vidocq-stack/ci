#!/usr/bin/env bash
# release.sh — drive a Maven Central release end-to-end inside Forgejo Actions.
#
# Required env (passed by action.yml):
#   RELEASE_VERSION, NEXT_DEV_VERSION
#   OVERRIDES                      multiline "groupId:artifactId=version"
#   EXCLUDED_MODULES               multiline artifactIds excluded from `mvn deploy`
#   CENTRAL_USERNAME, CENTRAL_PASSWORD
#   GPG_PRIVATE_KEY, GPG_PASSPHRASE, GPG_KEY_ID
#   BOT_NAME, BOT_EMAIL, BOT_TOKEN
#   RELEASE_PROFILE                (default: release)
#   WAIT_TIMEOUT_SECONDS, WAIT_INTERVAL_SECONDS
#   DRY_RUN                        "true" → no push, no upload (branch + tag local only)
#   AUTO_PUBLISH                   "true" → bundle auto-published on Central
#
# Optional env:
#   PATCH_MODULES                  multiline reactor folders: a patch release (x.y.Z, Z > 0) run on the
#                                  maintenance branch maintenance/x.y. Only these modules move to
#                                  RELEASE_VERSION (patch-versions.py), are built and are deployed; the
#                                  others keep the version of the release that last changed them and are
#                                  taken from Maven Central. The tag is pushed and the maintenance branch
#                                  moves to the release commit; main is not touched, NEXT_DEV_VERSION and
#                                  OVERRIDES are not used.
#   GIT_SIGNING_PRIVATE_KEY, GIT_SIGNING_PASSPHRASE, GIT_SIGNING_KEY_ID
#                                  Dedicated key (separate from GPG_*) used to GPG-sign
#                                  the release/bump commits pushed to main. Unset →
#                                  commits are pushed unsigned, which fails branch
#                                  protection on repos with require_signed_commits.
#
# Flow (11 steps):
#    1. precheck             release guard (.forgejo/release-blocked), clean tree,
#                            branch=main, env present, format versions
#    2. write_settings       ~/.m2/settings.xml (central + central-snapshots)
#    3. import_gpg           GPG signing key (base64 or armored)
#    4. import_git_signing_key
#                            optional dedicated key to sign the release/bump commits
#                            themselves (distinct from the Maven-artifact GPG key)
#    5. reroute_ssh          insteadOf SSH→HTTPS for forge pushes (bot token)
#    6. branch_create        git checkout -b release/${RELEASE_VERSION} (off main)
#                            All POM mutations land on the release branch — main
#                            is left untouched until the deploy succeeds.
#    7. apply_overrides      versions:update-parent / set-property / use-dep-version
#                            then fail-fast scan for residual io.vidocq.* SNAPSHOTs
#    8. set_version_and_commit
#                            versions:set RELEASE_VERSION (processAllModules)
#                            git commit on release/${RELEASE_VERSION}
#                            DRY_RUN=false → push branch, DRY_RUN=true → keep local
#    9. validate_build       mvn clean install (reactor) with a module-by-module
#                            fallback if Maven 4 RC-5 mis-orders the DAG
#   10. deploy               mvn -P release deploy -pl !${excluded}
#                            DRY_RUN=true → replaced by `verify` (sign + bundle, no upload)
#   11. tag_and_finalize     git tag v${RELEASE_VERSION} on release branch HEAD
#                            DRY_RUN=false → push tag, checkout main, versions:set
#                              NEXT_DEV_VERSION, commit, push main
#                            DRY_RUN=true → tag local only, main untouched
#       wait_central         DRY_RUN=true → skip (nothing was uploaded)
#                            DRY_RUN=false + AUTO_PUBLISH=true → poll repo1.maven.org
#                            DRY_RUN=false + AUTO_PUBLISH=false → print Portal URL
#
# Isolation guarantee:
# - main never moves before deploy succeeds. If anything fails between step 5
#   and step 9, main is bit-for-bit identical to its pre-release state.
# - If the Central upload fails (step 9), the release/${RELEASE_VERSION} branch
#   is destroyed automatically on both local and remote so the next attempt
#   starts from a clean slate. The Maven build log is the only evidence kept.
# - On deploy SUCCESS, release/${RELEASE_VERSION} stays as the audit trail and
#   hotfix base.

set -euo pipefail

# ---------------------------------------------------------------- helpers

# A project carrying this file cannot be released (see step_precheck).
RELEASE_BLOCKED_FILE=".forgejo/release-blocked"

die()  { printf '❌ %s\n' "$*" >&2; exit 1; }
info() { printf '▸  %s\n' "$*"; }
ok()   { printf '✅ %s\n' "$*"; }

# Maven Resolver default connectTimeout is 10s and requestTimeout 30 min. On
# the Forgejo runner (Foix), 10s is too short for the first cold downloads —
# we see `HTTP connect timed out` on Maven Central even though the deps exist.
# Bump both connect and request via Aether system properties on every mvn call.
MVN_NET_FLAGS="-Daether.connector.connectTimeout=60000 -Daether.connector.requestTimeout=300000"

# Globals filled by step_branch_create — consumed by later steps.
RELEASE_BRANCH=""
PRE_RELEASE_SHA=""
# The branch the release starts from: main, or maintenance/x.y for a patch release.
START_BRANCH="main"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# A patch release: PATCH_MODULES names the modules it publishes.
is_patch() { [[ -n "${PATCH_MODULES//[[:space:]]/}" ]]; }

# PATCH_MODULES, one folder per line (blanks and # comments dropped).
_patch_folders() {
  local line
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    printf '%s\n' "${line%/}"
  done <<< "${PATCH_MODULES:-}"
}

# The -pl value of every Maven call: the patch modules, or the full reactor minus the exclusions.
_selection_pl_args() {
  if is_patch; then
    _patch_folders | paste -sd, -
  else
    _build_excluded_pl_args
  fi
}

require_env() {
  local v
  for v in "$@"; do
    [[ -n "${!v:-}" ]] || die "env $v is required but empty"
  done
}

# Walk every parent's <modules> tree depth-first starting from ./pom.xml. The
# declaration order is already topological by Vidocq convention (the maintainer
# lists producers before consumers). Used to bypass the Maven 4 RC-5 DAG sort
# bug where consumers are scheduled before their producers in vanilla reactor.
_walk_modules_in_declaration_order() {
  python3 - <<'PY'
import re, xml.etree.ElementTree as ET
from pathlib import Path

def parse(pom):
    text = pom.read_text(encoding='utf-8', errors='replace')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: return None, None
    ns = m.group(1)
    try:
        return ET.parse(pom).getroot(), ns
    except ET.ParseError:
        return None, None

def walk(pom_path, out, seen):
    p = pom_path.resolve()
    if p in seen: return
    seen.add(p)
    root, ns = parse(pom_path)
    if root is None: return
    out.append(str(pom_path.parent))
    modules_el = root.find(f'{{{ns}}}modules')
    if modules_el is None: return
    for m in modules_el.findall(f'{{{ns}}}module'):
        sub = (m.text or '').strip()
        if not sub: continue
        sub_pom = pom_path.parent / sub / 'pom.xml'
        if sub_pom.exists():
            walk(sub_pom, out, seen)

ordered = []
walk(Path('pom.xml'), ordered, set())
for d in ordered: print(d)
PY
}

# Run `mvn -N -P release clean install` in every reactor module, in <modules>
# declaration order. Each invocation handles a single POM (no recursion), so
# ~/.m2 fills linearly and consumers always find their producers' artifacts.
# The release profile is activated to pre-warm the cache (javadoc, source, gpg
# plugins) and attach sources/javadocs at install time — the deploy step (pass
# 2) then has nothing left to download.
_install_modules_in_declaration_order() {
  local modules_in_order rc=0 module_dir rel
  modules_in_order=$(_walk_modules_in_declaration_order)
  while IFS= read -r module_dir; do
    [[ -z "$module_dir" ]] && continue
    rel="${module_dir#./}"
    [[ "$rel" == "." || -z "$rel" ]] && rel="<root>"
    info "    • install ${rel}"
    set +e
    ( cd "$module_dir" && mvn -B -ntp ${MVN_NET_FLAGS} -N -P"${RELEASE_PROFILE}" clean install \
        -DskipTests \
        -Dgpg.passphrase="${GPG_PASSPHRASE}" \
        -Dgpg.keyname="${GPG_KEY_ID}" )
    rc=$?
    set -e
    [[ "$rc" != "0" ]] && return "$rc"
  done <<< "$modules_in_order"
  return 0
}

# Transform EXCLUDED_MODULES (multiline, one artifactId per line, # comments
# tolerated) into a comma-separated "!a,!b,!c" string suitable for `mvn -pl`.
# Empty input → empty output (caller must omit -pl entirely in that case).
_build_excluded_pl_args() {
  local result="" mod listed
  # release.yml lists the modules that were flagged when it was generated; a module
  # added since (maven.deploy.skip=true in its own properties) would be bundled
  # unsigned and fail Central validation. Add every flagged reactor module here too.
  listed="${EXCLUDED_MODULES:-}"$'\n'"$(_deploy_skip_modules)"
  while IFS= read -r mod; do
    mod="${mod#"${mod%%[![:space:]]*}"}"
    mod="${mod%"${mod##*[![:space:]]}"}"
    [[ -z "$mod" || "$mod" == \#* ]] && continue
    # A module that left the reactor since release.yml was generated would make
    # `mvn -pl` fail with "Could not find the selected project". Skip it, loudly.
    if ! grep -rqF --include=pom.xml "<artifactId>${mod}</artifactId>" . 2>/dev/null; then
      echo "::warning::excluded module '${mod}' is not in the reactor any more: ignored" >&2
      continue
    fi
    [[ ",${result}," == *",!:${mod},"* ]] && continue
    # ':artifactId' selector form: a bare name is resolved as a RELATIVE PATH
    # first, so nested modules (cassini-examples/cassini-examples-chappe)
    # break `mvn -pl` with "Could not find the selected project in the
    # reactor". The :artifactId form matches wherever the module lives.
    if [[ -z "$result" ]]; then
      result="!:${mod}"
    else
      result="${result},!:${mod}"
    fi
  done <<< "$listed"
  printf '%s' "$result"
}

# artifactId of every reactor module whose effective maven.deploy.skip is true: its own
# <properties> value, else the one of its <parent> when that is a module of the reactor
# (the integration-test modules take it from vidocq-runtime-integration-tests). Walks
# <modules> from the root pom (modules of inactive profiles are not in the reactor).
_deploy_skip_modules() {
  python3 - <<'PY'
import re
import xml.etree.ElementTree as ET
from pathlib import Path

def parse(pom):
    text = pom.read_text(encoding='utf-8', errors='replace')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: return None, None
    try: return ET.fromstring(text), m.group(1)
    except ET.ParseError: return None, None

info, seen, order = {}, set(), []
def walk(pom):
    pp = pom.resolve()
    if pp in seen or not pom.exists(): return
    seen.add(pp)
    root, ns = parse(pom)
    if root is None: return
    t = lambda el, tag: (el.findtext(f'{{{ns}}}{tag}') or '').strip()
    par = root.find(f'{{{ns}}}parent')
    props = root.find(f'{{{ns}}}properties')
    own = None
    if props is not None and props.find(f'{{{ns}}}maven.deploy.skip') is not None:
        own = (props.findtext(f'{{{ns}}}maven.deploy.skip') or '').strip().lower() == 'true'
    g = t(root, 'groupId') or (t(par, 'groupId') if par is not None else '')
    a = t(root, 'artifactId')
    info[(g, a)] = (own, (t(par, 'groupId'), t(par, 'artifactId')) if par is not None else None)
    order.append((g, a))
    # direct <modules> only: a module declared inside an inactive <profile> is not in the
    # reactor, and `mvn -pl !:x` fails on a project it cannot select
    mods = root.find(f'{{{ns}}}modules')
    if mods is not None:
        for m in mods.findall(f'{{{ns}}}module'):
            if (m.text or '').strip(): walk(pom.parent / m.text.strip() / 'pom.xml')
walk(Path('pom.xml'))

def effective(key, depth=0):
    own, par = info[key]
    if own is not None: return own
    if par in info and depth < 20: return effective(par, depth + 1)
    return False

for key in order:
    if effective(key): print(key[1])
PY
}

# ---------------------------------------------------------------- 1. pre-checks

step_precheck() {
  info "Pre-checks"
  # A patch release has no next development version: the maintenance branch keeps the released ones.
  if is_patch; then : "${NEXT_DEV_VERSION:=${RELEASE_VERSION:-}}"; fi
  require_env RELEASE_VERSION NEXT_DEV_VERSION \
              CENTRAL_USERNAME CENTRAL_PASSWORD \
              GPG_PRIVATE_KEY GPG_PASSPHRASE GPG_KEY_ID

  # Default the two toggles if unset (e.g. when sourced standalone).
  : "${DRY_RUN:=false}"
  : "${AUTO_PUBLISH:=false}"
  : "${EXCLUDED_MODULES:=}"

  # Release guard. A project that must not be released yet carries a tracked
  # .forgejo/release-blocked file, whose content says why. A real run stops
  # here, before any branch, tag, push or upload. A dry run goes on: it
  # publishes nothing, and it is how the project rehearses its release.
  # The file is not in release.yml, so regenerating that workflow keeps it.
  if [[ -f "$RELEASE_BLOCKED_FILE" ]]; then
    if [[ "$DRY_RUN" == "true" ]]; then
      info "${RELEASE_BLOCKED_FILE} is present: a real release is blocked, the dry run goes on"
    else
      echo "❌ release is blocked by ${RELEASE_BLOCKED_FILE}:" >&2
      sed 's/^/    /' "$RELEASE_BLOCKED_FILE" >&2
      die "remove ${RELEASE_BLOCKED_FILE} in the pull request that prepares the release, then run again"
    fi
  fi

  [[ "$RELEASE_VERSION" != *-SNAPSHOT ]] \
    || die "RELEASE_VERSION must not end with -SNAPSHOT, got '$RELEASE_VERSION'"

  # NEXT_DEV_VERSION is entered without -SNAPSHOT (e.g. "0.2.0"). Append it
  # here so downstream steps (versions:set, commit message, log line) all see
  # the same -SNAPSHOT-suffixed value. Tolerate operators who add it anyway.
  if [[ "$NEXT_DEV_VERSION" == *-SNAPSHOT ]]; then
    info "NEXT_DEV_VERSION already carries -SNAPSHOT, keeping as-is"
  else
    NEXT_DEV_VERSION="${NEXT_DEV_VERSION}-SNAPSHOT"
    info "Appended -SNAPSHOT → NEXT_DEV_VERSION=${NEXT_DEV_VERSION}"
  fi

  local branch dirty untracked tracked
  branch=$(git symbolic-ref --short HEAD)
  if is_patch; then
    [[ "$RELEASE_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] \
      || die "a patch release needs a version x.y.Z, got '$RELEASE_VERSION'"
    (( BASH_REMATCH[3] > 0 )) || die "a patch release is x.y.Z with Z > 0, got '$RELEASE_VERSION'; x.y.0 is a full release"
    local line="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
    [[ "$branch" == "maintenance/${line}" ]] \
      || die "branch is '$branch'; patch release ${RELEASE_VERSION} must run on maintenance/${line}"
    START_BRANCH="$branch"
    info "Patch release of $(_patch_folders | wc -l | tr -d ' ') module(s) from ${branch}:"
    _patch_folders | sed 's/^/    /'
  else
    [[ "$branch" == "main" ]] || die "branch is '$branch'; release must run on main"
  fi

  # Distinguish untracked (safe to remove — typically tooling leaks like .m2/,
  # .gradle/, .ci-action/) from modified-tracked (must NOT be auto-cleaned).
  untracked=$(git status --porcelain | grep -c '^?? ' || true)
  tracked=$(git status --porcelain | grep -cv '^?? ' || true)

  if (( untracked > 0 )); then
    info "Found $untracked untracked path(s) (tooling leak — removing):"
    git status --porcelain | grep '^?? ' | sed 's/^/    /'
    git clean -fdq -e .git
  fi

  dirty=$(git status --porcelain | wc -l | tr -d ' ')
  if [[ "$dirty" != "0" ]]; then
    echo "❌ working tree still has $dirty modified TRACKED file(s) after untracked cleanup:" >&2
    git status --porcelain >&2
    echo "" >&2
    echo "Hint: these are tracked files modified between checkout and the precheck." >&2
    echo "      Could not auto-clean (would lose data). Investigate the workflow." >&2
    exit 1
  fi

  git config user.name  "${BOT_NAME:-Vidocq CI Bot}"
  git config user.email "${BOT_EMAIL:-ci@vidocq.io}"

  local mode="real release"
  [[ "$DRY_RUN" == "true" ]] && mode="DRY-RUN (no push, no upload)"
  ok "pre-checks passed (branch=$branch, clean, $RELEASE_VERSION → $NEXT_DEV_VERSION, $mode)"
  if [[ "$DRY_RUN" != "true" ]]; then
    if [[ "$AUTO_PUBLISH" == "true" ]]; then
      info "AUTO_PUBLISH=true → bundle will be published automatically after Sonatype validation"
    else
      info "AUTO_PUBLISH=false → bundle will stay in VALIDATED state, waiting for manual click on Portal"
    fi
  fi
  local pl_args
  pl_args=$(_build_excluded_pl_args)
  if is_patch; then
    info "Patch release: only the modules above are built and deployed"
  elif [[ -n "$pl_args" ]]; then
    info "Excluded modules (deploy will skip): ${pl_args//,/ }"
  else
    info "No module exclusions — every reactor module will be deployed"
  fi
}

# ---------------------------------------------------------------- 2. settings.xml

step_write_settings() {
  info "Writing ~/.m2/settings.xml"
  mkdir -p ~/.m2
  cat > ~/.m2/settings.xml <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<settings>
  <servers>
    <server>
      <id>central</id>
      <username>${CENTRAL_USERNAME}</username>
      <password>${CENTRAL_PASSWORD}</password>
    </server>
    <server>
      <id>central-snapshots</id>
      <username>${CENTRAL_USERNAME}</username>
      <password>${CENTRAL_PASSWORD}</password>
    </server>
  </servers>
  <profiles>
    <profile>
      <id>vidocq-snapshots</id>
      <repositories>
        <repository>
          <id>central-snapshots</id>
          <url>https://central.sonatype.com/repository/maven-snapshots/</url>
          <releases><enabled>false</enabled></releases>
          <snapshots><enabled>true</enabled></snapshots>
        </repository>
      </repositories>
      <pluginRepositories>
        <pluginRepository>
          <id>central-snapshots</id>
          <url>https://central.sonatype.com/repository/maven-snapshots/</url>
          <releases><enabled>false</enabled></releases>
          <snapshots><enabled>true</enabled></snapshots>
        </pluginRepository>
      </pluginRepositories>
    </profile>
  </profiles>
  <activeProfiles>
    <activeProfile>vidocq-snapshots</activeProfile>
  </activeProfiles>
</settings>
EOF
  ok "settings.xml written"
}

# ---------------------------------------------------------------- 3. GPG + SSH reroute

# Reroute `git push ssh://git@<forge>/...` to HTTPS-with-token. POMs
# declare <developerConnection>ssh://...</developerConnection> by convention,
# and the runner has no SSH key for the forge (Codefloe). The insteadOf config is global
# so every subsequent git push is rerouted transparently.
step_reroute_ssh() {
  if [[ -z "${BOT_TOKEN:-}" ]]; then
    info "Skipping SSH→HTTPS reroute (BOT_TOKEN not provided)"
    return 0
  fi
  info "Rerouting ssh forge remotes to https://oauth2:<token>@<forge>/*"
  # Legacy shim: POMs predating the Codefloe migration declared
  # ssh://git@codeberg.org/... as developerConnection. Every POM on main now
  # declares codefloe.com, but rerouting the old host is harmless, so it stays.
  FORGE_HOST="${GITHUB_SERVER_URL:-https://codefloe.com}"; FORGE_HOST="${FORGE_HOST#https://}"; FORGE_HOST="${FORGE_HOST%/}"
  git config --global --add "url.https://oauth2:${BOT_TOKEN}@${FORGE_HOST}/.insteadOf" "ssh://git@codeberg.org/"
  git config --global --add "url.https://oauth2:${BOT_TOKEN}@${FORGE_HOST}/.insteadOf" "ssh://codeberg.org/"
  git config --global --add "url.https://oauth2:${BOT_TOKEN}@${FORGE_HOST}/.insteadOf" "ssh://git@${FORGE_HOST}/"
  git config --global --add "url.https://oauth2:${BOT_TOKEN}@${FORGE_HOST}/.insteadOf" "ssh://${FORGE_HOST}/"
  ok "SSH→HTTPS reroute armed (forge: ${FORGE_HOST})"
}

step_import_gpg() {
  info "Importing GPG signing key"
  if echo "$GPG_PRIVATE_KEY" | base64 -d 2>/dev/null | gpg --batch --import 2>/dev/null; then
    ok "GPG key imported (base64-decoded)"
  else
    echo "$GPG_PRIVATE_KEY" | gpg --batch --import
    ok "GPG key imported (ASCII-armored)"
  fi
  gpg --list-secret-keys --with-colons | grep -q '^sec' \
    || die "GPG key import failed — no secret key visible"
  local fpr
  fpr=$(gpg --list-secret-keys --with-colons | awk -F: '/^fpr:/ {print $10; exit}')
  echo -e "5\ny\n" | gpg --batch --command-fd 0 --expert --edit-key "$fpr" trust quit 2>/dev/null || true
}

# Configures `git commit` to GPG-sign the release/bump commits pushed directly
# to main. Deliberately a SEPARATE key from GPG_PRIVATE_KEY (which only signs
# Maven artifacts) — see Vidocq/governance/.forgejo/keys/README.md. Optional:
# when unset, commits are pushed unsigned, which fails branch protection on
# any repo with require_signed_commits enabled (this is a hard requirement on
# every Vidocq repo as of the org-wide governance hardening).
step_import_git_signing_key() {
  if [[ -z "${GIT_SIGNING_PRIVATE_KEY:-}" ]]; then
    info "GIT_SIGNING_PRIVATE_KEY not provided — release/bump commits will be UNSIGNED"
    info "(this will be rejected by 'require_signed_commits' branch protection)"
    return 0
  fi
  require_env GIT_SIGNING_PASSPHRASE GIT_SIGNING_KEY_ID

  info "Importing git commit-signing key"
  if echo "$GIT_SIGNING_PRIVATE_KEY" | base64 -d 2>/dev/null | gpg --batch --import 2>/dev/null; then
    ok "Git signing key imported (base64-decoded)"
  else
    echo "$GIT_SIGNING_PRIVATE_KEY" | gpg --batch --import
    ok "Git signing key imported (ASCII-armored)"
  fi
  gpg --list-secret-keys --with-colons "$GIT_SIGNING_KEY_ID" | grep -q '^sec' \
    || die "Git signing key import failed — key $GIT_SIGNING_KEY_ID not visible"

  # Non-interactive signing: git invokes `gpg.program` with no TTY attached,
  # so a plain `gpg -bsau` would block on a pinentry prompt. Point git at a
  # tiny wrapper that always answers the passphrase via --pinentry-mode
  # loopback, reading it from a file (never from argv/env, to keep it out of
  # `ps`/CI logs).
  local passfile wrapper
  passfile=$(mktemp)
  wrapper=$(mktemp)
  printf '%s' "$GIT_SIGNING_PASSPHRASE" > "$passfile"
  chmod 600 "$passfile"
  cat > "$wrapper" <<WRAP
#!/bin/sh
exec gpg --batch --pinentry-mode loopback --passphrase-file "$passfile" "\$@"
WRAP
  chmod 700 "$wrapper"

  git config gpg.program "$wrapper"
  git config commit.gpgsign true
  git config user.signingkey "$GIT_SIGNING_KEY_ID"
  ok "git commits will be signed with key $GIT_SIGNING_KEY_ID"
}

# ---------------------------------------------------------------- 5. branch_create

# Create the release/${RELEASE_VERSION} branch off main BEFORE any POM mutation.
# Every subsequent commit (overrides, version bump) lands on this branch, never
# on main. If the release fails, deleting the branch is the entire rollback.
#
# Pre-existence checks: a leftover branch from a previous failed run blocks the
# retry so the maintainer can audit before discarding.
step_branch_create() {
  PRE_RELEASE_SHA=$(git rev-parse HEAD)
  RELEASE_BRANCH="release/${RELEASE_VERSION}"

  if git show-ref --verify --quiet "refs/heads/${RELEASE_BRANCH}"; then
    die "branch ${RELEASE_BRANCH} already exists locally — investigate, delete, retry"
  fi
  if [[ "$DRY_RUN" != "true" ]] \
     && git ls-remote --exit-code --heads origin "${RELEASE_BRANCH}" >/dev/null 2>&1; then
    die "branch ${RELEASE_BRANCH} already exists on remote — release likely in flight or failed previously"
  fi

  info "Creating ${RELEASE_BRANCH} off ${START_BRANCH} (${PRE_RELEASE_SHA})"
  git checkout -b "${RELEASE_BRANCH}"
  ok "on branch ${RELEASE_BRANCH}"
}

# ---------------------------------------------------------------- 6. apply_overrides + failfast

# Parse OVERRIDES env. Accepted formats (one per line, blanks/# ignored):
#   groupId=version           → applies to every io.vidocq.* dep with that groupId
#   groupId:artifactId=version → narrow override for one coord
# Emits tab-separated "scope\tkey\tversion" where scope is "group" or "coord".
parse_overrides() {
  local line key v
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    [[ "$line" == *=* ]] || die "bad override line (missing '='): $line"
    key="${line%%=*}"; v="${line#*=}"
    if [[ "$key" == *:* ]]; then
      printf 'coord\t%s\t%s\n' "$key" "$v"
    else
      printf 'group\t%s\t%s\n' "$key" "$v"
    fi
  done <<< "$OVERRIDES"
}

# List the property names referenced as ${X} inside any <dependency groupId="$1">
# version field across the reactor. Used to drive versions:set-property.
detect_props_for_group() {
  local g="$1"
  python3 - "$g" <<'PY'
import sys, re, xml.etree.ElementTree as ET
from pathlib import Path
g = sys.argv[1]
PROP_RE = re.compile(r'^\$\{([^}]+)\}$')
seen = set()
for pom in Path('.').rglob('pom.xml'):
    if any(p in ('target', 'node_modules') or (p != '.' and p.startswith('.')) for p in pom.parts): continue
    text = pom.read_text(encoding='utf-8', errors='replace')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: continue
    ns = m.group(1)
    try: root = ET.parse(pom).getroot()
    except ET.ParseError: continue
    for dep in root.iter(f'{{{ns}}}dependency'):
        if (dep.findtext(f'{{{ns}}}groupId') or '') != g: continue
        raw = (dep.findtext(f'{{{ns}}}version') or '').strip()
        mp = PROP_RE.match(raw)
        if mp: seen.add(mp.group(1))
    parent = root.find(f'{{{ns}}}parent')
    if parent is not None and (parent.findtext(f'{{{ns}}}groupId') or '') == g:
        raw = (parent.findtext(f'{{{ns}}}version') or '').strip()
        mp = PROP_RE.match(raw)
        if mp: seen.add(mp.group(1))
for p in sorted(seen): print(p)
PY
}

# List groupId:artifactId of <dependency> blocks for this groupId whose
# <version> is a LITERAL SNAPSHOT (not a ${prop}). Feeds versions:use-dep-version.
# Skips <parent> (handled by versions:update-parent) and own-project artifacts.
detect_literal_coords_for_group() {
  local g="$1"
  python3 - "$g" <<'PY'
import sys, re, xml.etree.ElementTree as ET
from pathlib import Path
g = sys.argv[1]
PROP_RE = re.compile(r'^\$\{([^}]+)\}$')
own_aids = set()
poms = []
for pom in Path('.').rglob('pom.xml'):
    if any(p in ('target', 'node_modules') or (p != '.' and p.startswith('.')) for p in pom.parts): continue
    poms.append(pom)
for pom in poms:
    text = pom.read_text(encoding='utf-8', errors='replace')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: continue
    ns = m.group(1)
    try: root = ET.parse(pom).getroot()
    except ET.ParseError: continue
    aid = root.findtext(f'{{{ns}}}artifactId')
    if aid: own_aids.add(aid)
seen = set()
for pom in poms:
    text = pom.read_text(encoding='utf-8', errors='replace')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: continue
    ns = m.group(1)
    try: root = ET.parse(pom).getroot()
    except ET.ParseError: continue
    for dep in root.iter(f'{{{ns}}}dependency'):
        if (dep.findtext(f'{{{ns}}}groupId') or '') != g: continue
        a = (dep.findtext(f'{{{ns}}}artifactId') or '')
        if a in own_aids: continue
        raw = (dep.findtext(f'{{{ns}}}version') or '').strip()
        if PROP_RE.match(raw): continue
        if raw.endswith('-SNAPSHOT'):
            seen.add(f"{g}:{a}")
for c in sorted(seen): print(c)
PY
}

# Replace io.vidocq.* SNAPSHOTs by running versions-maven-plugin goals:
#   - versions:update-parent      → root <parent>
#   - versions:set-property       → <dependency><version>${X}</version>
#   - versions:use-dep-version    → <dependency><version>X-SNAPSHOT</version> literal
# Runs on the release branch — main is untouched.
step_apply_overrides() {
  info "Applying overrides (on ${RELEASE_BRANCH})"
  if [[ -z "${OVERRIDES// /}" ]]; then
    ok "no overrides given (project has no io.vidocq.* SNAPSHOT deps to lock)"
    return
  fi

  local parent_coords parent_g parent_a
  parent_coords=$(python3 - <<'PY'
import re, xml.etree.ElementTree as ET
try:
    text = open('pom.xml', encoding='utf-8').read()
except FileNotFoundError:
    print(""); raise SystemExit(0)
m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
if not m:
    print(""); raise SystemExit(0)
ns = m.group(1)
try:
    root = ET.fromstring(text)
except ET.ParseError:
    print(""); raise SystemExit(0)
p = root.find(f'{{{ns}}}parent')
if p is None:
    print("")
else:
    g = (p.findtext(f'{{{ns}}}groupId') or '').strip()
    a = (p.findtext(f'{{{ns}}}artifactId') or '').strip()
    print(f"{g}\t{a}")
PY
  )
  parent_g="${parent_coords%%$'\t'*}"
  parent_a="${parent_coords##*$'\t'}"
  [[ "$parent_coords" == *$'\t'* ]] || { parent_g=""; parent_a=""; }
  info "  root parent: ${parent_g:-<none>}:${parent_a:-<none>}"

  local scope key v g a
  while IFS=$'\t' read -r scope key v; do
    [[ -z "${scope:-}" ]] && continue
    if [[ "$scope" == "coord" ]]; then
      g="${key%%:*}"; a="${key#*:}"
    else
      g="$key"; a=""
    fi
    info "Override: ${key} → ${v}"

    # 1) <parent>. Preferred: versions:update-parent (validates via repos).
    #    Fallback: direct XML edit when the parent version has been UPLOADED
    #    but not yet PUBLISHED on Central, OR when mvn silently no-ops because
    #    `allowSnapshots=false` discarded the only candidate it found.
    if [[ -n "$parent_g" && "$g" == "$parent_g" ]] \
       && { [[ -z "$a" ]] || [[ "$a" == "$parent_a" ]]; }; then
      info "  • <parent> ${parent_g}:${parent_a} → ${v}"
      local up_log=/tmp/release-update-parent.$$.log
      set +e
      mvn -B -ntp ${MVN_NET_FLAGS} versions:update-parent \
          -DparentVersion="$v" -DallowSnapshots=false -DgenerateBackupPoms=false 2>&1 | tee "$up_log"
      local up_rc=${PIPESTATUS[0]}
      set -e
      local current_v
      current_v=$(python3 - <<'PY'
import re, xml.etree.ElementTree as ET
try:
    text = open('pom.xml', encoding='utf-8').read()
except FileNotFoundError:
    print(""); raise SystemExit(0)
m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
if not m: print(""); raise SystemExit(0)
ns = m.group(1)
try: root = ET.fromstring(text)
except ET.ParseError: print(""); raise SystemExit(0)
p = root.find(f'{{{ns}}}parent')
print((p.findtext(f'{{{ns}}}version') or '').strip() if p is not None else "")
PY
)
      if [[ "$up_rc" != "0" ]] \
         || grep -q 'No versions found' "$up_log" \
         || [[ "$current_v" != "$v" ]]; then
        if [[ "$current_v" != "$v" && "$up_rc" == "0" ]] \
           && ! grep -q 'No versions found' "$up_log"; then
          info "    ↻ mvn finished BUILD SUCCESS but left pom.xml unchanged"
          info "    ↻ (parent version still ${current_v:-<empty>}, expected ${v})"
        else
          info "    ↻ mvn could not resolve ${parent_g}:${parent_a}:${v} on the configured repos"
        fi
        info "    ↻ falling back to a direct XML edit of pom.xml's <parent><version>"
        python3 - "$parent_g" "$parent_a" "$v" <<'PY'
import sys, re, xml.etree.ElementTree as ET
g, a, v = sys.argv[1], sys.argv[2], sys.argv[3]
text = open('pom.xml', encoding='utf-8').read()
m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
if not m:
    raise SystemExit("pom.xml has no xmlns")
ns = m.group(1)
ET.register_namespace('', ns)
tree = ET.parse('pom.xml')
root = tree.getroot()
p = root.find(f'{{{ns}}}parent')
if p is None:
    print(f"      (root pom has no <parent>; nothing to do)")
    raise SystemExit(0)
pg = (p.findtext(f'{{{ns}}}groupId') or '').strip()
pa = (p.findtext(f'{{{ns}}}artifactId') or '').strip()
if pg != g or pa != a:
    print(f"      (root <parent> is {pg}:{pa}, not {g}:{a}; nothing to do)")
    raise SystemExit(0)
ve = p.find(f'{{{ns}}}version')
if ve is None:
    raise SystemExit(0)
old = (ve.text or '').strip()
ve.text = v
tree.write('pom.xml', encoding='utf-8', xml_declaration=True)
print(f"      patched <parent><version>: {old} → {v}")
PY
      fi
      rm -f "$up_log"
    fi

    # 1b) <parent> of every OTHER reactor module that points straight at the
    #     overridden coordinate (vidocq-runtime-bom -> io.vidocq:vidocq-parent):
    #     versions:update-parent above only touches the root pom.
    python3 - "$g" "$a" "$v" <<'PY'
def _all_modules(root, ns):
    # The <modules> of the project AND of the profiles the release activates (RELEASE_PROFILE, e.g.
    # "release,crac": vidocq's crac profile module is published with the release, so its coordinates are own
    # ones). Modules of any other profile (the TCK runners, never published) are left out.
    import os as _os
    import xml.etree.ElementTree as _ET
    active = {p.strip() for p in _os.environ.get('RELEASE_PROFILE', '').split(',') if p.strip()}
    merged = _ET.Element('modules')
    direct = root.find(f'{{{ns}}}modules')
    if direct is not None:
        merged.extend(list(direct))
    for prof in root.iter(f'{{{ns}}}profile'):
        if (prof.findtext(f'{{{ns}}}id') or '').strip() in active:
            mods = prof.find(f'{{{ns}}}modules')
            if mods is not None:
                merged.extend(list(mods))
    return merged if len(merged) else None

import sys, re
import xml.etree.ElementTree as ET
from pathlib import Path
g, a, v = sys.argv[1], sys.argv[2], sys.argv[3]
seen = set()
def visit(pom):
    pp = pom.resolve()
    if pp in seen or not pom.exists(): return
    seen.add(pp)
    text = pom.read_text(encoding='utf-8')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: return
    ns = m.group(1)
    try: root = ET.fromstring(text)
    except ET.ParseError: return
    par = root.find(f'{{{ns}}}parent')
    if par is not None and pom.name == 'pom.xml' and pom.parent != Path('.'):
        pg = (par.findtext(f'{{{ns}}}groupId') or '').strip()
        pa = (par.findtext(f'{{{ns}}}artifactId') or '').strip()
        pv = (par.findtext(f'{{{ns}}}version') or '').strip()
        if pg == g and (not a or pa == a) and pv.endswith('-SNAPSHOT'):
            def fix(block):
                return re.sub(r'(<version>)\s*[^<]*-SNAPSHOT\s*(</version>)', lambda x: x.group(1) + v + x.group(2), block.group(0), count=1)
            new = re.sub(r'<parent>.*?</parent>', fix, text, count=1, flags=re.S)
            if new != text:
                pom.write_text(new, encoding='utf-8')
                print(f"      patched <parent> of {pom}: {pv} -> {v}")
    mods = _all_modules(root, ns)
    if mods is not None:
        for mm in mods.findall(f'{{{ns}}}module'):
            if (mm.text or '').strip(): visit(pom.parent / mm.text.strip() / 'pom.xml')
visit(Path('pom.xml'))
PY

    # 2) Properties referenced by <dependency groupId=$g> blocks.
    local prop
    while IFS= read -r prop; do
      [[ -z "$prop" ]] && continue
      info "  • property \${${prop}} → ${v}"
      mvn -B -ntp ${MVN_NET_FLAGS} versions:set-property \
          -Dproperty="$prop" -DnewVersion="$v" \
          -DallowSnapshots=false -DgenerateBackupPoms=false
    done < <(detect_props_for_group "$g")

    # 3) Literal <dependency><version>X-SNAPSHOT</version> (rare under Vidocq
    #    convention but covered for safety).
    local ga
    while IFS= read -r ga; do
      [[ -z "$ga" ]] && continue
      if [[ -n "$a" && "$ga" != "${g}:${a}" ]]; then continue; fi
      info "  • literal <dependency> ${ga} → ${v}"
      mvn -B -ntp ${MVN_NET_FLAGS} versions:use-dep-version \
          -Dincludes="$ga" -DdepVersion="$v" -DforceVersion=true \
          -DgenerateBackupPoms=false
    done < <(detect_literal_coords_for_group "$g")
  done < <(parse_overrides)

  ok "overrides applied"
}

# Scan for residual io.vidocq.* SNAPSHOTs (resolved through properties).
# Self-references (this project's own artifactIds) are ignored — they will be
# flipped by step_set_version_and_commit.
step_failfast_scan() {
  info "Scanning for residual io.vidocq.* SNAPSHOTs (and banning fr.vidocq.* legacy coords)"
  python3 <<'PY' || exit 1
import re, sys, xml.etree.ElementTree as ET
from pathlib import Path

PROP_RE = re.compile(r'^\$\{([^}]+)\}$')
LEGACY_GROUP_RE = re.compile(r'^fr\.vidocq(\..+)?$')

own_aids = set()
def _all_modules(root, ns):
    # The <modules> of the project AND of the profiles the release activates (RELEASE_PROFILE, e.g.
    # "release,crac": vidocq's crac profile module is published with the release, so its coordinates are own
    # ones). Modules of any other profile (the TCK runners, never published) are left out.
    import os as _os
    import xml.etree.ElementTree as _ET
    active = {p.strip() for p in _os.environ.get('RELEASE_PROFILE', '').split(',') if p.strip()}
    merged = _ET.Element('modules')
    direct = root.find(f'{{{ns}}}modules')
    if direct is not None:
        merged.extend(list(direct))
    for prof in root.iter(f'{{{ns}}}profile'):
        if (prof.findtext(f'{{{ns}}}id') or '').strip() in active:
            mods = prof.find(f'{{{ns}}}modules')
            if mods is not None:
                merged.extend(list(mods))
    return merged if len(merged) else None

def parse(pom):
    text = pom.read_text(encoding='utf-8', errors='replace')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: return None, None
    ns = m.group(1)
    try:
        return ET.parse(pom).getroot(), ns
    except ET.ParseError:
        return None, None

# Walk <modules> from the root POM. Off-reactor POMs (Model 4.0.0 standalone
# TCK runners — champollion-tck, cassini-tck, foy-tck, …) are NOT listed in any
# <modules>, so they're skipped: they never reach Maven Central, so their
# SNAPSHOT deps must not gate the release. Previously we used rglob('pom.xml')
# which dragged them in and blocked champollion 0.1.0 at the fail-fast scan.
def walk_reactor(root_pom):
    seen = set()
    ordered = []
    def visit(pom_path):
        p = pom_path.resolve()
        if p in seen: return
        seen.add(p)
        root, ns = parse(pom_path)
        if root is None: return
        ordered.append(pom_path)
        modules_el = _all_modules(root, ns)
        if modules_el is None: return
        for m in modules_el.findall(f'{{{ns}}}module'):
            sub = (m.text or '').strip()
            if not sub: continue
            sub_pom = pom_path.parent / sub / 'pom.xml'
            if sub_pom.exists():
                visit(sub_pom)
    visit(root_pom)
    return ordered

poms = walk_reactor(Path('pom.xml'))

# Pre-pass: own artifactIds + reactor-wide property table. Child modules
# routinely reference ${X.version} defined only in the root POM; without
# this merge, resolve() on the child returns '' and a real SNAPSHOT slips
# by undetected (the bug that let ravel 0.1.0 reach Sonatype with two
# io.vidocq.vauban SNAPSHOTs in ravel-cdi-vauban).
global_props = {}
for pom in poms:
    root, ns = parse(pom)
    if root is None: continue
    aid = root.findtext(f'{{{ns}}}artifactId')
    if aid: own_aids.add(aid)
    p = root.find(f'{{{ns}}}properties')
    if p is not None:
        for child in p:
            name = child.tag.split('}', 1)[-1]
            global_props.setdefault(name, (child.text or '').strip())

bad = []
legacy = []
for pom in poms:
    root, ns = parse(pom)
    if root is None: continue
    props = dict(global_props)
    props_el = root.find(f'{{{ns}}}properties')
    if props_el is not None:
        for child in props_el:
            name = child.tag.split('}', 1)[-1]
            props[name] = (child.text or '').strip()   # local override wins

    def resolve(v):
        m = PROP_RE.match(v or '')
        return props.get(m.group(1), '') if m else (v or '')

    def coord(elem):
        return (elem.findtext(f'{{{ns}}}groupId') or '',
                elem.findtext(f'{{{ns}}}artifactId') or '',
                elem.findtext(f'{{{ns}}}version') or '')
    for tag in (f'{{{ns}}}parent', f'{{{ns}}}dependency'):
        for elem in root.iter(tag):
            g, a, v = coord(elem)
            # Ban legacy fr.vidocq.* coords outright: they were renamed to
            # io.vidocq.* on Central, so anything still under fr.vidocq.* would
            # publish an unresolvable dependency. Flag every occurrence (not
            # just SNAPSHOT ones) so the maintainer sees the full picture.
            if LEGACY_GROUP_RE.match(g):
                legacy.append((str(pom), g, a, v))
                continue
            if not g.startswith('io.vidocq'): continue
            if a in own_aids: continue
            resolved = resolve(v)
            if resolved.endswith('-SNAPSHOT'):
                bad.append((str(pom), g, a, v, resolved))

if legacy:
    print("❌ Legacy fr.vidocq.* groupIds detected — these coords no longer exist on Maven Central:", file=sys.stderr)
    for pom, g, a, v in legacy:
        print(f"  - {g}:{a} (version {v or '<inherited>'}) in {pom}", file=sys.stderr)
    print("\nUpdate every <groupId>fr.vidocq.*</groupId> to <groupId>io.vidocq.*</groupId> in the affected POMs.", file=sys.stderr)
    sys.exit(1)

if bad:
    print("❌ Residual io.vidocq.* SNAPSHOTs — provide overrides for these:", file=sys.stderr)
    for pom, g, a, raw, resolved in bad:
        if raw != resolved:
            print(f"  - {g}:{a} = {raw} (resolved {resolved}) in {pom}", file=sys.stderr)
        else:
            print(f"  - {g}:{a} = {resolved} in {pom}", file=sys.stderr)
    print("\nAdd to the workflow's `overrides` input (one per line):", file=sys.stderr)
    print("    <groupId>=<stable-version>             # all artifacts of that groupId", file=sys.stderr)
    print("    <groupId>:<artifactId>=<stable-version> # narrow override", file=sys.stderr)
    sys.exit(1)
print("  no io.vidocq.* SNAPSHOTs remain, no fr.vidocq.* legacy coords")
PY
  ok "no residual io.vidocq.* SNAPSHOTs, no fr.vidocq.* legacy coords"
}

# ---------------------------------------------------------------- 7. set_version_and_commit

# versions:set does not always hold: on vidocq's CI runs the log shows nested aggregators
# going "from 0.4.0-SNAPSHOT to 0.4.0-RC1" and straight back, and the root pom kept its
# own SNAPSHOT version while its children moved ("Non-resolvable parent POM ...-build:pom:
# 0.4.0-RC1 (absent)"). Reproduced on no other machine. So the result is checked and
# completed here: in every reactor pom, the project's own literal <version>, the <version>
# of a <parent> naming a module of this reactor, and the literal <version> of a dependency
# naming one (or a plugin naming one), are all RELEASE_VERSION. Properties and external coordinates are not touched.
lock_internal_parents() {
  RELEASE_VERSION="$RELEASE_VERSION" python3 <<'PY' || die "could not align the internal versions"
import os, re
import xml.etree.ElementTree as ET
from pathlib import Path

release = os.environ['RELEASE_VERSION']
poms, seen = [], set()
def parse(pom):
    text = pom.read_text(encoding='utf-8')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: return None, None, text
    try: return ET.fromstring(text), m.group(1), text
    except ET.ParseError: return None, None, text
def visit(pom):
    pp = pom.resolve()
    if pp in seen or not pom.exists(): return
    seen.add(pp)
    root, ns, _ = parse(pom)
    if root is None: return
    poms.append(pom)
    for mods in root.iter(f'{{{ns}}}modules'):   # also the ones declared inside a <profile>
        for m in mods.findall(f'{{{ns}}}module'):
            if (m.text or '').strip(): visit(pom.parent / m.text.strip() / 'pom.xml')
visit(Path('pom.xml'))

def text_of(el, ns, tag): return (el.findtext(f'{{{ns}}}{tag}') or '').strip()
internal = set()
for pom in poms:
    root, ns, _ = parse(pom)
    par = root.find(f'{{{ns}}}parent')
    g = text_of(root, ns, 'groupId') or (text_of(par, ns, 'groupId') if par is not None else '')
    internal.add((g, text_of(root, ns, 'artifactId')))

SET = lambda v: (lambda x: x.group(1) + v + x.group(2))
VER = re.compile(r'(<version>)[^<]*(</version>)')
fixed = 0
for pom in poms:
    root, ns, text = parse(pom)
    new = text
    changes = []
    # 1) the project's own literal version: first <version> after the parent block
    own = root.find(f'{{{ns}}}version')
    if own is not None and (own.text or '').strip() != release and not (own.text or '').strip().startswith('${'):
        cut = new.find('</parent>')
        cut = cut + len('</parent>') if cut >= 0 else new.find('<artifactId>')
        m = VER.search(new, cut)
        if m:
            new = new[:m.start()] + m.group(1) + release + m.group(2) + new[m.end():]
            changes.append(f"own {(own.text or '').strip()}")
    # 2) the parent, when it is a module of this reactor
    par = root.find(f'{{{ns}}}parent')
    if par is not None and (text_of(par, ns, 'groupId'), text_of(par, ns, 'artifactId')) in internal \
            and text_of(par, ns, 'version') != release:
        new = re.sub(r'<parent>.*?</parent>', lambda b: VER.sub(SET(release), b.group(0), count=1), new, count=1, flags=re.S)
        changes.append(f"parent {text_of(par, ns, 'version')}")
    # 3) literal versions of dependencies naming a module of this reactor
    for tag, dep in [(t, d) for t in ('dependency', 'plugin') for d in root.iter(f'{{{ns}}}{t}')]:
        key = (text_of(dep, ns, 'groupId'), text_of(dep, ns, 'artifactId'))
        v = text_of(dep, ns, 'version')
        if key in internal and v and not v.startswith('${') and v != release:
            blk = re.compile(r'<' + tag + r'>(?:(?!</' + tag + r'>).)*?<artifactId>' + re.escape(key[1]) + r'</artifactId>.*?</' + tag + r'>', re.S)
            new2 = blk.sub(lambda b: VER.sub(SET(release), b.group(0), count=1) if '<version>' in b.group(0) else b.group(0), new)
            if new2 != new:
                new = new2
                changes.append(f"{tag} {key[1]} {v}")
    if new != text:
        pom.write_text(new, encoding='utf-8')
        print(f"  {pom}: {', '.join(changes)} -> {release}")
        fixed += 1
print(f"  internal versions aligned on {release} ({fixed} pom(s) completed)")
PY
}


# A property whose value is the project's version (`<vauban.version>0.4.0-SNAPSHOT</vauban.version>`) is
# not touched by versions:set: on the release branch it kept the SNAPSHOT, and Central rejected the bundle
# ("Dependencies to SNAPSHOT versions not allowed", vidocq 0.4.0). A parent that applications inherit
# (vidocq-runtime-parent) cannot write ${project.version} there: in the application it is the application's
# version. So every property of a reactor pom whose value is exactly FROM becomes TO, at the release and at
# the bump of main. Then no reactor pom may still name FROM outside a comment.
reactor_version() {
  python3 <<'PY'
import re
from pathlib import Path
t = re.sub(r'<!--.*?-->', '', Path('pom.xml').read_text(encoding='utf-8'), flags=re.S)
t = re.sub(r'<parent>.*?</parent>', '', t, count=1, flags=re.S)
m = re.search(r'<version>\s*([^<\s]+)\s*</version>', t)
print(m.group(1) if m else '')
PY
}

align_version_properties() {
  FROM_VERSION="$1" TO_VERSION="$2" python3 <<'PY' || die "a reactor pom still names $1 after the version change"
import os, re
import xml.etree.ElementTree as ET
from pathlib import Path

old, new = os.environ['FROM_VERSION'], os.environ['TO_VERSION']
poms, seen = [], set()
def visit(pom):
    pp = pom.resolve()
    if pp in seen or not pom.exists(): return
    seen.add(pp)
    text = pom.read_text(encoding='utf-8')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: return
    try: root = ET.fromstring(text)
    except ET.ParseError: return
    poms.append(pom)
    ns = m.group(1)
    for mods in root.iter(f'{{{ns}}}modules'):   # also the ones declared inside a <profile>
        for mm in mods.findall(f'{{{ns}}}module'):
            if (mm.text or '').strip(): visit(pom.parent / mm.text.strip() / 'pom.xml')
visit(Path('pom.xml'))

prop = re.compile(r'(<([A-Za-z_][\w.\-]*)>)\s*' + re.escape(old) + r'\s*(</\2>)')
left = []
for pom in poms:
    text = pom.read_text(encoding='utf-8')
    names = []
    def in_block(b):
        def one(x):
            names.append(x.group(2))
            return x.group(1) + new + x.group(3)
        return prop.sub(one, b.group(0))
    out = re.sub(r'<properties>.*?</properties>', in_block, text, flags=re.S)
    if out != text:
        pom.write_text(out, encoding='utf-8')
        print(f"  {pom}: {', '.join(names)} {old} -> {new}")
    bare = re.sub(r'<!--.*?-->', '', out, flags=re.S)
    if re.search(r'>\s*' + re.escape(old) + r'\s*<', bare):
        left.append(str(pom))
for pom in left:
    print(f"  {pom} still names {old}")
raise SystemExit(1 if left else 0)
PY
}

# Flip every reactor module to RELEASE_VERSION and commit on the release branch.
# -DprocessAllModules=true is critical under Model 4.1: submodules whose
# <parent> declares an implicit version (no <version> tag) are skipped by
# versions:set without it.
step_set_version_and_commit() {
  if is_patch; then
    info "Setting the patch modules to ${RELEASE_VERSION}, the others keep their version"
    local -a folders
    mapfile -t folders < <(_patch_folders)
    python3 -I -B "${SCRIPT_DIR}/patch-versions.py" "${RELEASE_VERSION}" "${folders[@]}" \
      || die "patch-versions.py refused the patch modules"
  else
    info "Setting reactor version to ${RELEASE_VERSION}"
    local dev_version
    dev_version="$(reactor_version)"
    mvn -B -ntp ${MVN_NET_FLAGS} versions:set \
        -DnewVersion="${RELEASE_VERSION}" \
        -DprocessAllModules=true \
        -DgenerateBackupPoms=false
    lock_internal_parents
    [[ -n "$dev_version" ]] && align_version_properties "$dev_version" "$RELEASE_VERSION"
  fi

  if [[ -z "$(git status --porcelain)" ]]; then
    info "no POM changes — versions:set was a no-op"
  else
    info "Committing on ${RELEASE_BRANCH}"
    git add -A
    git commit -m "release: ${RELEASE_VERSION}"
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY-RUN: branch ${RELEASE_BRANCH} kept LOCAL (not pushed)"
    return 0
  fi

  info "Pushing ${RELEASE_BRANCH} to origin"
  git push -u origin "${RELEASE_BRANCH}"
  ok "${RELEASE_BRANCH} pushed"
}

# ---------------------------------------------------------------- 8. validate_build

# Build the full reactor to validate the release-locked POMs and pre-warm
# ~/.m2 for the deploy step. The release profile is activated here so every
# release-time plugin (javadoc, source, gpg) is resolved and run during
# install — without it, those plugins would be pulled at deploy time, when
# any transient network glitch on the Forgejo runner (Foix has shown timeouts
# fetching central transitives) aborts the upload after we already committed
# and pushed the release branch.
#
# Try the standard reactor first; if Maven 4 RC-5 mis-orders the DAG (consumers
# scheduled before producers — visible as `Could not find artifact io.vidocq.*`),
# fall back to a module-by-module install in <modules> declaration order.
step_validate_build() {
  info "Validating build with -P${RELEASE_PROFILE} (reactor first, pre-warms ~/.m2 for deploy)"
  local log pl_args pl_flag=""
  log=$(mktemp)
  # Same selection as the deploy: a module kept out of the release (its dependencies need
  # not even be on Central, e.g. an external SNAPSHOT) is not built here either.
  pl_args=$(_selection_pl_args)
  [[ -n "$pl_args" ]] && pl_flag="-pl ${pl_args}"
  set +e
  mvn -B -ntp ${MVN_NET_FLAGS} -P"${RELEASE_PROFILE}" clean install ${pl_flag} \
      -DskipTests \
      -Dgpg.passphrase="${GPG_PASSPHRASE}" \
      -Dgpg.keyname="${GPG_KEY_ID}" 2>&1 | tee "$log"
  local rc=${PIPESTATUS[0]}
  set -e

  if [[ "$rc" == "0" ]]; then
    rm -f "$log"
    ok "build OK (reactor)"
    return 0
  fi

  # A patch takes the modules it does not publish from Central: a missing one is a real error there.
  if ! is_patch && grep -q 'Could not find artifact io.vidocq' "$log"; then
    info "↻ DAG reorder detected — falling back to module-by-module install"
    rm -f "$log"
    if _install_modules_in_declaration_order; then
      ok "build OK (module-by-module fallback)"
      return 0
    fi
    die "module-by-module install failed too — real compile/test error"
  fi
  rm -f "$log"
  die "reactor build failed (rc=${rc}) — not a DAG reorder, real error in the logs above"
}

# ---------------------------------------------------------------- 9. deploy

# Real release: `mvn -P release deploy -pl !X,!Y,!Z` with central-publishing
# bundling and signing everything. Pass 1 (validate_build) populated ~/.m2 so
# central-publishing's reactor reorder no longer breaks dependency resolution.
#
# DRY_RUN: replaced by `mvn verify`. Signs and bundles locally, never uploads.
step_deploy() {
  export GPG_TTY=$(tty || echo /dev/null)
  local pl_args
  pl_args=$(_selection_pl_args)
  local pl_flag=""
  [[ -n "$pl_args" ]] && pl_flag="-pl ${pl_args}"

  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY-RUN: mvn -P${RELEASE_PROFILE} verify ${pl_flag} (sign + bundle, NO upload)"
    set +e
    mvn -B -ntp ${MVN_NET_FLAGS} -P"${RELEASE_PROFILE}" verify ${pl_flag} \
        -DskipTests \
        -Dmaven.install.skip=true \
        -Dgpg.passphrase="${GPG_PASSPHRASE}" \
        -Dgpg.keyname="${GPG_KEY_ID}" \
        -Dcentral.publishing.autoPublish=false
    local rc=$?
    set -e
    if [[ "$rc" != "0" ]]; then
      die "DRY-RUN verify failed (rc=${rc}) — nothing was pushed, branch ${RELEASE_BRANCH} stays local"
    fi
    info "Bundle artifacts (target/central-publishing or target/checkout):"
    find . -path '*/target/central-publishing*' -name '*.zip' -print 2>/dev/null | head -20 || true
    find . -path '*/target/*.asc' -print 2>/dev/null | head -10 || true
    ok "DRY-RUN deploy complete — POMs signed, bundle generated, NOT uploaded"
    return 0
  fi

  info "mvn -P${RELEASE_PROFILE} deploy ${pl_flag} (autoPublish=${AUTO_PUBLISH})"
  set +e
  mvn -B -ntp ${MVN_NET_FLAGS} -P"${RELEASE_PROFILE}" deploy ${pl_flag} \
      -DskipTests \
      -Dmaven.install.skip=true \
      -Dgpg.passphrase="${GPG_PASSPHRASE}" \
      -Dgpg.keyname="${GPG_KEY_ID}" \
      -Dcentral.publishing.autoPublish="${AUTO_PUBLISH}"
  local rc=$?
  set -e
  if [[ "$rc" != "0" ]]; then
    info "↻ deploy failed (rc=${rc}) — destroying release branch ${RELEASE_BRANCH} (local + remote)"
    info "↻ ${START_BRANCH} is untouched ; the Maven build log above is the only evidence kept"
    # Switch off the branch so we can delete it. Use the start branch as the safe parking spot.
    git checkout "${START_BRANCH}" 2>/dev/null || true
    git branch -D "${RELEASE_BRANCH}" 2>/dev/null && info "  - local branch deleted" || info "  - local branch not present (already gone)"
    if git push origin --delete "${RELEASE_BRANCH}" 2>&1; then
      info "  - remote branch deleted on origin"
    else
      info "  - remote branch delete failed (possibly already gone or never pushed)"
    fi
    die "deploy failed (rc=${rc}) — release branch destroyed, no tag, no main bump, no Slack release-success"
  fi
  ok "deploy complete"
}

# ---------------------------------------------------------------- 10. tag + finalize

# Tag v${RELEASE_VERSION} on the release branch HEAD. On a real run: push the
# tag, switch back to main, bump main to NEXT_DEV_VERSION, push main.
# On a dry run: tag locally only; main is never touched, branch stays local.
step_tag_and_finalize() {
  info "Tagging v${RELEASE_VERSION} on ${RELEASE_BRANCH}"
  git tag -a "v${RELEASE_VERSION}" -m "Release ${RELEASE_VERSION}"

  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY-RUN: tag v${RELEASE_VERSION} kept LOCAL (not pushed)"
    info "DRY-RUN: main NOT bumped; branch ${RELEASE_BRANCH} stays local"
    ok "DRY-RUN finalize complete"
    return 0
  fi

  info "Pushing tag v${RELEASE_VERSION}"
  git push origin "v${RELEASE_VERSION}"

  if is_patch; then
    # The maintenance branch moves to the release commit: its poms hold the versions just published, which
    # the next patch release of the line starts from. main is not touched.
    info "Moving ${START_BRANCH} to the release commit"
    git push origin "HEAD:refs/heads/${START_BRANCH}"
    ok "${START_BRANCH} at the versions of ${RELEASE_VERSION}; main untouched"
    return 0
  fi

  info "Switching back to main to bump dev version"
  git checkout main
  local main_version
  main_version="$(reactor_version)"
  mvn -B -ntp ${MVN_NET_FLAGS} versions:set \
      -DnewVersion="${NEXT_DEV_VERSION}" \
      -DprocessAllModules=true \
      -DgenerateBackupPoms=false
  [[ -n "$main_version" ]] && align_version_properties "$main_version" "$NEXT_DEV_VERSION"

  # versions:set never touches the <parent> reference, so without this the
  # root pom keeps pointing at the pre-release parent SNAPSHOT forever (a
  # coordinate that is no longer republished once vidocq-parent itself moves
  # on). Rewrite it in place — a plain text edit, deterministic and offline,
  # whereas versions:update-parent would need the target SNAPSHOT to already
  # exist in a reachable repository.
  info "Bumping io.vidocq:vidocq-parent reference in root pom to ${NEXT_DEV_VERSION}"
  NEXT_DEV_VERSION="${NEXT_DEV_VERSION}" python3 <<'PY'
import os, re
from pathlib import Path

pom = Path('pom.xml')
text = pom.read_text(encoding='utf-8')
m = re.search(r'<parent>.*?</parent>', text, re.DOTALL)
if m and '<groupId>io.vidocq</groupId>' in m.group(0) \
     and '<artifactId>vidocq-parent</artifactId>' in m.group(0):
    block = re.sub(r'(<version>)[^<]+(</version>)',
                   rf'\g<1>{os.environ["NEXT_DEV_VERSION"]}\g<2>',
                   m.group(0), count=1)
    pom.write_text(text[:m.start()] + block + text[m.end():], encoding='utf-8')
    print(f"parent reference set to {os.environ['NEXT_DEV_VERSION']}")
else:
    print("no io.vidocq:vidocq-parent <parent> block — nothing to bump")
PY

  if [[ -n "$(git status --porcelain)" ]]; then
    git add -A
    git commit -m "post-release: bump to ${NEXT_DEV_VERSION}"
    git push origin main
    ok "main bumped to ${NEXT_DEV_VERSION} and pushed"
  else
    info "main already at ${NEXT_DEV_VERSION} — nothing to commit"
  fi
}

# ---------------------------------------------------------------- 11. wait Central

# Enumerate (groupId, artifactId) for every reactor module that is deployable
# AND not in EXCLUDED_MODULES. Walks the reactor from the root pom via
# <modules> (direct children of <project> only — profile-activated modules are
# not part of the default release reactor), propagating an inherited
# <maven.deploy.skip>true</maven.deploy.skip>: Maven properties are inherited,
# so a skip on an aggregator silences all its descendants even when they do
# not repeat the property. Out-of-reactor poms (standalone TCK runners, …) are
# never visited, unlike the previous rglob-based scan which listed them as
# deployable and made step_wait_central poll Central forever for artifacts
# that were never uploaded.
list_deployable_coords() {
  EXCLUDED_MODULES="${EXCLUDED_MODULES:-}" python3 <<'PY'
import os, re, xml.etree.ElementTree as ET
from pathlib import Path

excluded = set()
for line in (os.environ.get('EXCLUDED_MODULES') or '').splitlines():
    line = line.strip()
    if line and not line.startswith('#'):
        excluded.add(line)

def ns(pom):
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"',
                  pom.read_text(encoding='utf-8', errors='replace'))
    return m.group(1) if m else 'http://maven.apache.org/POM/4.0.0'

def skip_deploy(root, ns_):
    p = root.find(f'{{{ns_}}}properties')
    if p is None: return False
    v = p.findtext(f'{{{ns_}}}maven.deploy.skip')
    return (v or '').strip().lower() == 'true'

def resolve_g(root, ns_):
    g = root.findtext(f'{{{ns_}}}groupId')
    if g: return g
    parent = root.find(f'{{{ns_}}}parent')
    if parent is not None:
        return parent.findtext(f'{{{ns_}}}groupId') or ''
    return ''

visited = set()

def walk(pom, inherited_skip):
    pom = pom.resolve()
    if pom in visited or not pom.is_file():
        return
    visited.add(pom)
    n = ns(pom)
    try:
        root = ET.parse(pom).getroot()
    except ET.ParseError:
        return
    skip = inherited_skip or skip_deploy(root, n)
    a = root.findtext(f'{{{n}}}artifactId') or ''
    g = resolve_g(root, n)
    if not skip and g and a and a not in excluded:
        print(f"{g}:{a}")
    modules = root.find(f'{{{n}}}modules')
    if modules is not None:
        for m in modules.findall(f'{{{n}}}module'):
            child = (m.text or '').strip()
            if child:
                walk(pom.parent / child / 'pom.xml', skip)

walk(Path('pom.xml'), False)
PY
}

# The coordinates of the bundles central-publishing uploaded (target/central-publishing/*.zip, left by step_deploy):
# one per POM at RELEASE_VERSION, exactly what Central is about to serve. Empty when there is no bundle. A full
# release waits on these rather than on list_deployable_coords, which guesses from maven.deploy.skip: a root that
# sets it to a property (Vidocq/vidocq: ${vidocq.aggregator.deploy.skip}) reads as deployed, and 0.5.0 waited an
# hour for nine grouping POMs no bundle held.
_bundle_coords() {
  python3 - "$RELEASE_VERSION" <<'PY2'
import os, sys, zipfile
version = sys.argv[1]
for top, dirs, files in os.walk('.'):
    dirs[:] = sorted(d for d in dirs if d not in ('.git', 'node_modules'))
    if os.path.basename(top) != 'central-publishing' or os.path.basename(os.path.dirname(top)) != 'target':
        continue
    for name in sorted(f for f in files if f.endswith('.zip')):
        with zipfile.ZipFile(os.path.join(top, name)) as bundle:
            for entry in bundle.namelist():
                parts = entry.split('/')
                if len(parts) >= 4 and parts[-2] == version and parts[-1] == f'{parts[-3]}-{version}.pom':
                    print(f"{'.'.join(parts[:-3])}:{parts[-3]}")
PY2
}

step_wait_central() {
  if [[ "$DRY_RUN" == "true" ]]; then
    info "DRY-RUN: skipping wait-for-Central (nothing was uploaded)"
    return 0
  fi
  if [[ "$AUTO_PUBLISH" != "true" ]]; then
    info "Skipping wait-for-Central (AUTO_PUBLISH=false → bundle awaiting manual Publish on the Portal)"
    info "  → Go to: https://central.sonatype.com/publishing/deployments"
    info "  → Locate the deployment for ${RELEASE_VERSION}, click Publish."
    info "  → Then verify https://repo1.maven.org/maven2/io/vidocq/... after ~15-30 min."
    return 0
  fi
  info "Waiting for Maven Central propagation (timeout=${WAIT_TIMEOUT_SECONDS}s, interval=${WAIT_INTERVAL_SECONDS}s)"
  local coords pom_url deadline now
  if is_patch; then
    mapfile -t coords < <(_patch_coords | sort -u)
  else
    mapfile -t coords < <(_bundle_coords | sort -u)
    if (( ${#coords[@]} == 0 )); then
      info "  no central-publishing bundle found; falling back to the reactor's deployable modules"
      mapfile -t coords < <(list_deployable_coords | sort -u)
    fi
  fi
  info "  Checking ${#coords[@]} deployable artifact(s) for version ${RELEASE_VERSION}"

  deadline=$(( $(date +%s) + WAIT_TIMEOUT_SECONDS ))
  local pending=("${coords[@]}")
  local next_pending=()

  while (( ${#pending[@]} > 0 )); do
    next_pending=()
    for ga in "${pending[@]}"; do
      local g="${ga%%:*}" a="${ga#*:}"
      local g_path="${g//.//}"
      pom_url="https://repo1.maven.org/maven2/${g_path}/${a}/${RELEASE_VERSION}/${a}-${RELEASE_VERSION}.pom"
      local code
      code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$pom_url" || echo 000)
      if [[ "$code" == "200" ]]; then
        ok "  ${ga}:${RELEASE_VERSION} visible on Central"
      else
        next_pending+=("$ga")
      fi
    done
    pending=("${next_pending[@]}")
    if (( ${#pending[@]} == 0 )); then break; fi
    now=$(date +%s)
    if (( now > deadline )); then
      printf '❌ Central propagation timed out after %ds; still missing:\n' "$WAIT_TIMEOUT_SECONDS" >&2
      printf '   - %s\n' "${pending[@]}" >&2
      return 1
    fi
    info "  still waiting on ${#pending[@]} artifact(s); next poll in ${WAIT_INTERVAL_SECONDS}s"
    sleep "$WAIT_INTERVAL_SECONDS"
  done
  ok "all artifacts propagated to Maven Central"
}

# A release.yml is generated at one point in time: it can miss an io.vidocq family the
# project began to depend on since (humboldt -> cyrano). When the whole ecosystem is
# released on one line, such a dependency still points at this line's SNAPSHOT
# (NEXT_DEV_VERSION): lock it to RELEASE_VERSION, the version its own release publishes.
# Anything else (another line, a family already overridden) is left to the fail-fast scan.
step_auto_lock_same_line() {
  local extra
  extra=$(OVERRIDES="${OVERRIDES:-}" NEXT_DEV_VERSION="$NEXT_DEV_VERSION" RELEASE_VERSION="$RELEASE_VERSION" python3 <<'PY'
import os, re, xml.etree.ElementTree as ET
from pathlib import Path

PROP_RE = re.compile(r'^\$\{([^}]+)\}$')
line, release = os.environ['NEXT_DEV_VERSION'], os.environ['RELEASE_VERSION']
covered = set()
for l in os.environ.get('OVERRIDES', '').splitlines():
    l = l.strip()
    if l and not l.startswith('#') and '=' in l:
        covered.add(l.split('=', 1)[0].strip())

def _all_modules(root, ns):
    # The <modules> of the project AND of the profiles the release activates (RELEASE_PROFILE, e.g.
    # "release,crac": vidocq's crac profile module is published with the release, so its coordinates are own
    # ones). Modules of any other profile (the TCK runners, never published) are left out.
    import os as _os
    import xml.etree.ElementTree as _ET
    active = {p.strip() for p in _os.environ.get('RELEASE_PROFILE', '').split(',') if p.strip()}
    merged = _ET.Element('modules')
    direct = root.find(f'{{{ns}}}modules')
    if direct is not None:
        merged.extend(list(direct))
    for prof in root.iter(f'{{{ns}}}profile'):
        if (prof.findtext(f'{{{ns}}}id') or '').strip() in active:
            mods = prof.find(f'{{{ns}}}modules')
            if mods is not None:
                merged.extend(list(mods))
    return merged if len(merged) else None

def parse(pom):
    text = pom.read_text(encoding='utf-8', errors='replace')
    m = re.search(r'<project\b[^>]*\bxmlns="([^"]+)"', text)
    if not m: return None, None
    try: return ET.parse(pom).getroot(), m.group(1)
    except ET.ParseError: return None, None

seen, poms = set(), []
def visit(pom):
    p = pom.resolve()
    if p in seen or not pom.exists(): return
    seen.add(p)
    root, ns = parse(pom)
    if root is None: return
    poms.append(pom)
    mods = _all_modules(root, ns)
    if mods is not None:
        for m in mods.findall(f'{{{ns}}}module'):
            if (m.text or '').strip(): visit(pom.parent / m.text.strip() / 'pom.xml')
visit(Path('pom.xml'))

own, gprops = set(), {}
for pom in poms:
    root, ns = parse(pom)
    own.add(root.findtext(f'{{{ns}}}artifactId') or '')
    pe = root.find(f'{{{ns}}}properties')
    if pe is not None:
        for c in pe: gprops.setdefault(c.tag.split('}', 1)[-1], (c.text or '').strip())

found = set()
for pom in poms:
    root, ns = parse(pom)
    props = dict(gprops)
    pe = root.find(f'{{{ns}}}properties')
    if pe is not None:
        for c in pe: props[c.tag.split('}', 1)[-1]] = (c.text or '').strip()
    for tag in (f'{{{ns}}}parent', f'{{{ns}}}dependency'):
        for e in root.iter(tag):
            g, a, v = (e.findtext(f'{{{ns}}}{k}') or '' for k in ('groupId', 'artifactId', 'version'))
            if not g.startswith('io.vidocq') or a in own or g in covered or f'{g}:{a}' in covered: continue
            m = PROP_RE.match(v)
            if (props.get(m.group(1), '') if m else v) == line:
                found.add(f'{g}:{a}')
for c in sorted(found): print(f'{c}={release}')
PY
  ) || die "could not scan for same-line io.vidocq SNAPSHOTs"
  if [[ -n "$extra" ]]; then
    info "Not in the overrides but on ${NEXT_DEV_VERSION}: locked to ${RELEASE_VERSION}"
    while IFS= read -r l; do info "  • ${l}"; done <<< "$extra"
    OVERRIDES="${OVERRIDES:-}"$'\n'"${extra}"
  fi
}

# groupId:artifactId of each patch module, read from its pom (groupId inherited from its parent when absent).
_patch_coords() {
  local folder
  while IFS= read -r folder; do
    python3 -I - "$folder/pom.xml" <<'PY'
import re, sys
text = re.sub(r'<!--.*?-->', '', open(sys.argv[1], encoding='utf-8').read(), flags=re.S)
parent = re.search(r'<parent>(.*?)</parent>', text, re.S)
body = text[parent.end():] if parent else text
head = re.split(r'<(?:properties|dependencyManagement|dependencies|build|profiles|modules)\b', body, maxsplit=1)[0]
g = re.search(r'<groupId>\s*([^<\s]+)', head) or (parent and re.search(r'<groupId>\s*([^<\s]+)', parent.group(1)))
a = re.search(r'<artifactId>\s*([^<\s]+)', head)
if g and a:
    print('%s:%s' % (g.group(1), a.group(1)))
PY
  done < <(_patch_folders)
}

# ---------------------------------------------------------------- main

main() {
  step_precheck
  step_write_settings
  step_import_gpg
  step_import_git_signing_key
  step_reroute_ssh
  step_branch_create
  # A patch release starts from released versions: no SNAPSHOT to lock, no override to apply.
  if ! is_patch; then
    step_auto_lock_same_line
    step_apply_overrides
  fi
  step_failfast_scan
  step_set_version_and_commit
  step_validate_build
  step_deploy
  step_tag_and_finalize
  step_wait_central

  if [[ "$DRY_RUN" == "true" ]]; then
    ok "DRY-RUN ${RELEASE_VERSION} complete — no push, no upload, ${START_BRANCH} untouched"
  else
    ok "Release ${RELEASE_VERSION} complete"
  fi
}

# Sourced by its tests, run by action.yml.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
