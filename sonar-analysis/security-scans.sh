#!/usr/bin/env bash
# Security scans run between the build and the SonarQube analysis (Vidocq/vidocq#269, report mode):
#   OSV-Scanner  known vulnerabilities in the dependencies the build ships: it reads the CycloneDX
#                SBOM the build just wrote (SBOM_PATH, target/bom.json by default), so it resolves
#                nothing itself and leaves out test dependencies and unpublished modules
#   OpenGrep     security patterns in the Java sources, from the community rules at a pinned commit
#   Trivy        leaked secrets and Dockerfile misconfigurations, offline; its dependency scan would
#                duplicate OSV-Scanner
#
# None of them sends a request to Maven Central: dependency resolution by the scanners themselves
# got a runner's address rate-limited (HTTP 429, blocked for 30 minutes) during the trial.
#
# Each tool is a pinned release, at least two weeks old when it was chosen: the asset of the
# machine's architecture (amd64 or arm64), whose SHA-256 is checked before it runs. The SARIF
# reports get paths relative to the repository and stable rule ids, and lose the findings of modules
# SonarQube does not analyse (normalize-sarif.py); the analysis then imports them through
# sonar.sarifReportPaths, as external issues. A tool that cannot be downloaded or fails is reported
# and skipped: the scans never stop the analysis. Its name is handed to the quality-gate step, which
# says on the pull request that the scan gave no result (BUG-20261116-01).
#
# Writes the comma-separated report list (possibly empty) to $RUNNER_TEMP/vidocq-security/sarif-paths
# and to SONAR_SARIF_PATHS in $GITHUB_ENV, and the scans without a result ("OSV-Scanner, OpenGrep",
# empty when the three gave one) to SONAR_SCANS_NOT_RUN in $GITHUB_ENV.
#
# The dependency gate (DEPENDENCY_GATE=true, the action's dependency-gate input): OSV-Scanner answers
# again in JSON, on the SBOM and on the build tooling TOOLING_LISTING names (a maven-dependency-plugin
# listing the action writes), and osv-gate.py applies the policy. Its table goes to the job summary,
# its verdict (passed, failed, not-run) to DEPENDENCY_GATE_RESULT in $GITHUB_ENV; the script still
# ends with 0, and the action's last step fails the job on "failed".
set -uo pipefail

ROOT="${GITHUB_WORKSPACE:-$PWD}"
WORK="${RUNNER_TEMP:-/tmp}/vidocq-security"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
rm -rf "$WORK"
mkdir -p "$WORK/bin" "$WORK/reports"

# fetch <url> <file> <sha256>: downloads and checks; returns non-zero, with a warning, otherwise.
fetch() {
    if ! curl -fsSL --retry 3 --retry-delay 5 -o "$2" "$1"; then
        echo "::warning::security scans: cannot download $1"
        return 1
    fi
    if ! echo "$3  $2" | sha256sum -c --status; then
        echo "::warning::security scans: SHA-256 mismatch for $1, not run"
        rm -f "$2"
        return 1
    fi
}

reports=()
# The tools whose report was read, between spaces: the others gave no result.
scanned=" "

# keep <tool> <raw-sarif>: normalises a report and keeps it when it holds at least one result.
keep() {
    local out="$WORK/reports/$1.sarif"
    if [ ! -s "$2" ]; then
        echo "::warning::security scans: $1 wrote no report"
        return
    fi
    local count
    if count=$(python3 "$HERE/normalize-sarif.py" "$ROOT" "$2" "$out" "$1"); then
        echo "$1: $count finding(s)"
        scanned="$scanned$1 "
        [ "$count" -gt 0 ] && reports+=("$out")
    else
        echo "::warning::security scans: cannot read the $1 report"
    fi
}

# hand_over: the kept reports go to the analysis, and the names of the scans without a result to the
# quality-gate step. A pull request's green comment read as "the scans found nothing" when none of
# them had run (BUG-20261116-01).
hand_over() {
    local paths scan missing=""
    paths=$(IFS=,; echo "${reports[*]:-}")
    for scan in osv-scanner:OSV-Scanner opengrep:OpenGrep trivy:Trivy; do
        case "$scanned" in
            *" ${scan%%:*} "*) ;;
            *) missing="${missing:+$missing, }${scan#*:}" ;;
        esac
    done
    printf '%s' "$paths" > "$WORK/sarif-paths"
    {
        echo "SONAR_SARIF_PATHS=$paths"
        echo "SONAR_SCANS_NOT_RUN=$missing"
    } >> "${GITHUB_ENV:-/dev/null}"
    echo "Reports handed to SonarQube: ${paths:-none}"
    if [ -n "$missing" ]; then echo "Security scans without a result: $missing"; fi
}

# gate_result <passed|failed|not-run> [reason]: the dependency gate's result, for the action's last step, which fails
# the job on "failed". "not-run" is a scan that could not run: reported, like the other scans without a result.
gate_result() {
    echo "DEPENDENCY_GATE_RESULT=$1" >> "${GITHUB_ENV:-/dev/null}"
    if [ "$1" = "not-run" ]; then echo "::warning::dependency gate: not run, $2"; fi
}

OSV_VERSION=2.6.0
OPENGREP_VERSION=1.30.1
# opengrep-rules: the community rules, forked from semgrep-rules before its 2025 licence change
# (LGPL-2.1 with the Commons Clause, which forbids selling them; scanning our own code is fine).
RULES_COMMIT=f1d2b562b414783763fd02a6ed2736eaed622efa
RULES_SHA256=9a5f1cd5c625418cc1c776120123e2d4371df9bb66e099426b17c3488e13619d
TRIVY_VERSION=0.75.0

# The release asset of each tool and its SHA-256, by the machine's architecture: the shared runners
# are amd64 or arm64, and a binary of the other architecture does not execute (exit 126,
# BUG-20261116-01). The rules are sources: one archive for both.
ARCH="$(uname -m)"
case "$ARCH" in
    x86_64 | amd64)
        OSV_ASSET=osv-scanner_linux_amd64
        OSV_SHA256=ca69b3d3cd08f889a49dc0a383122f71cc528b83803671df5fd874d97485b108
        OPENGREP_ASSET=opengrep_manylinux_x86
        OPENGREP_SHA256=d3195b9d8d5ae93179f6aa5f5daaba6a920a5a09d38c5d5ae5e60924050210c4
        TRIVY_ASSET="trivy_${TRIVY_VERSION}_Linux-64bit.tar.gz"
        TRIVY_SHA256=c6e65abddb348e25f10549df887045629cf28cc72453cd1c63acb717316b3f3f
        ;;
    aarch64 | arm64)
        OSV_ASSET=osv-scanner_linux_arm64
        OSV_SHA256=2c71403eb443d05891c4f268c3ad771cf4f16e5443463fd7851ef8f454d3c7e4
        OPENGREP_ASSET=opengrep_manylinux_aarch64
        OPENGREP_SHA256=a730f6fdce1e978ea29e610a2e0503bfe1ec31fce08979a9a84e3699f03e16ee
        TRIVY_ASSET="trivy_${TRIVY_VERSION}_Linux-ARM64.tar.gz"
        TRIVY_SHA256=a1ee9f6ffb7d112b64ff726a2a0717c21175c1114361391f4a132956751a13b3
        ;;
    *)
        echo "::warning::security scans: no pinned release for the architecture $ARCH, no scan runs"
        if [ "${DEPENDENCY_GATE:-false}" = "true" ]; then gate_result not-run "no OSV-Scanner for $ARCH"; fi
        hand_over
        exit 0
        ;;
esac

# The allowlists, at the root of the repository, in OSV-Scanner's format ([[IgnoredVulns]], each with its reason and
# an ignoreUntil): osv-scanner.toml for what ships, osv-scanner-tooling.toml for the build tooling alone, so that an
# exception granted to a test dependency or a Maven plugin never hides the same vulnerability in what ships. Without
# osv-scanner-tooling.toml, the build tooling is read with osv-scanner.toml.
SHIPS_ALLOWLIST="$ROOT/osv-scanner.toml"
TOOLING_ALLOWLIST="$ROOT/osv-scanner-tooling.toml"
[ -f "$TOOLING_ALLOWLIST" ] || TOOLING_ALLOWLIST="$SHIPS_ALLOWLIST"

# osv <output> <format> <allowlist> <file>...: OSV-Scanner over CycloneDX files, with the allowlist when it exists.
# Returns OSV-Scanner's status: 0 nothing found, 1 vulnerabilities found, anything else a failure of the tool.
osv() {
    local out="$1" format="$2" allowlist="$3" args=()
    shift 3
    for file in "$@"; do args+=(-L "$file"); done
    if [ -f "$allowlist" ]; then args+=(--config "$allowlist"); fi
    "$WORK/bin/osv-scanner" scan source "${args[@]}" --format "$format" --output-file "$out"
}

# The dependency gate (DEPENDENCY_GATE=true): what ships, then the build tooling the TOOLING_LISTING file names (a
# maven-dependency-plugin listing, see osv-gate.py), through the policy of osv-gate.py. Its report goes to the job
# summary, its result to DEPENDENCY_GATE_RESULT.
dependency_gate() {
    local answers=(--ships "$WORK/osv-ships.json") rc
    osv "$WORK/osv-ships.json" json "$SHIPS_ALLOWLIST" "$SBOM"
    rc=$?
    if [ "$rc" -gt 1 ]; then gate_result not-run "OSV-Scanner failed on what ships (exit $rc)"; return; fi
    if [ -s "${TOOLING_LISTING:-}" ]; then
        if python3 "$HERE/osv-gate.py" tooling-bom "$TOOLING_LISTING" "$SBOM" "$WORK/tooling.cdx.json"; then
            osv "$WORK/osv-tooling.json" json "$TOOLING_ALLOWLIST" "$WORK/tooling.cdx.json"
            rc=$?
            if [ "$rc" -gt 1 ]; then gate_result not-run "OSV-Scanner failed on the build tooling (exit $rc)"; return; fi
            # The tooling SBOM too: it says what pulls each package in, for the error lines of a failing gate.
            answers+=(--tooling "$WORK/osv-tooling.json" --tooling-bom "$WORK/tooling.cdx.json")
        else
            gate_result not-run "cannot read the build tooling listing"
            return
        fi
    else
        echo "::warning::dependency gate: no build tooling listing, only what ships is scanned"
    fi
    python3 "$HERE/osv-gate.py" verdict "${answers[@]}" > "$WORK/dependency-gate.md"
    rc=$?
    grep -v '^::' "$WORK/dependency-gate.md" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
    grep '^::' "$WORK/dependency-gate.md"
    case "$rc" in
        0) gate_result passed ;;
        1) gate_result failed ;;
        *) gate_result not-run "cannot read the OSV-Scanner answers" ;;
    esac
}

echo "::group::OSV-Scanner $OSV_VERSION (dependencies)"
SBOM="${SBOM_PATH:-$ROOT/target/bom.json}"
if [ ! -s "$SBOM" ]; then
    echo "::warning::security scans: no SBOM at $SBOM, OSV-Scanner skipped"
    if [ "${DEPENDENCY_GATE:-false}" = "true" ]; then gate_result not-run "no SBOM at $SBOM"; fi
elif fetch "https://github.com/google/osv-scanner/releases/download/v$OSV_VERSION/$OSV_ASSET" "$WORK/bin/osv-scanner" "$OSV_SHA256"; then
    chmod +x "$WORK/bin/osv-scanner"
    # The file name tells OSV-Scanner it is a CycloneDX SBOM (bom.json, per the specification).
    osv "$WORK/osv.sarif" sarif "$SHIPS_ALLOWLIST" "$SBOM"
    rc=$?
    # 0: nothing found, 1: vulnerabilities found; anything else is a failure of the tool.
    if [ "$rc" -le 1 ]; then keep osv-scanner "$WORK/osv.sarif"; else echo "::warning::OSV-Scanner failed (exit $rc)"; fi
    if [ "${DEPENDENCY_GATE:-false}" = "true" ]; then dependency_gate; fi
elif [ "${DEPENDENCY_GATE:-false}" = "true" ]; then
    gate_result not-run "OSV-Scanner could not be downloaded"
fi
echo "::endgroup::"

echo "::group::OpenGrep $OPENGREP_VERSION (security patterns)"
if fetch "https://github.com/opengrep/opengrep/releases/download/v$OPENGREP_VERSION/$OPENGREP_ASSET" "$WORK/bin/opengrep" "$OPENGREP_SHA256" \
    && fetch "https://codeload.github.com/opengrep/opengrep-rules/tar.gz/$RULES_COMMIT" "$WORK/rules.tar.gz" "$RULES_SHA256"; then
    chmod +x "$WORK/bin/opengrep"
    mkdir -p "$WORK/rules" && tar -xzf "$WORK/rules.tar.gz" -C "$WORK/rules" --strip-components=1
    # Run from the rules directory: OpenGrep builds rule ids from the config path, so they read
    # java.lang.security... on every runner. Only the rule families that match our stack.
    (
        cd "$WORK/rules" || exit 2
        "$WORK/bin/opengrep" scan --quiet \
            --config java/lang --config java/jax-rs --config java/servlets \
            --config java/java-jwt --config java/jjwt --config java/rmi \
            --exclude='src/test' --exclude='target' \
            --sarif-output="$WORK/opengrep.sarif" "$ROOT"
    )
    rc=$?
    if [ "$rc" -eq 0 ]; then keep opengrep "$WORK/opengrep.sarif"; else echo "::warning::OpenGrep failed (exit $rc)"; fi
fi
echo "::endgroup::"

echo "::group::Trivy $TRIVY_VERSION (secrets, Dockerfiles)"
if fetch "https://github.com/aquasecurity/trivy/releases/download/v$TRIVY_VERSION/$TRIVY_ASSET" "$WORK/trivy.tar.gz" "$TRIVY_SHA256"; then
    tar -xzf "$WORK/trivy.tar.gz" -C "$WORK/bin" trivy
    # Offline: without --offline-scan Trivy resolves the pom.xml dependencies on Maven Central even
    # when the vulnerability scanner is off; the misconfiguration checks embedded in the release
    # are used instead of a download. The scan runs after the build: '**/target' keeps every
    # module's build output out ('target' alone only skips the root one).
    "$WORK/bin/trivy" fs --quiet --scanners secret,misconfig \
        --offline-scan --skip-db-update --skip-check-update --skip-dirs '**/target' \
        --cache-dir "$WORK/trivy-cache" --format sarif --output "$WORK/trivy.sarif" --exit-code 0 "$ROOT"
    rc=$?
    if [ "$rc" -eq 0 ]; then keep trivy "$WORK/trivy.sarif"; else echo "::warning::Trivy failed (exit $rc)"; fi
fi
echo "::endgroup::"

hand_over
