#!/usr/bin/env bash
# Tests of the merge-bot's push mode (merge.sh with MERGE_MODE=push, push-mode.sh, push.py): a real git
# repository as origin, a throwaway GPG key as the bot's, and a local stub of the Forgejo API.
# Run: bash merge-bot/push-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"

failures=0
check() {
  local name="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: expected '$expected', got '$actual'"
    failures=$((failures + 1))
  fi
}
contains() {
  case "$3" in
    *"$2"*) echo "ok   $1" ;;
    *) echo "FAIL $1: '$2' not in: $3"; failures=$((failures + 1)) ;;
  esac
}

# ----------------------------------------------------------------------------- the bot's key
export GNUPGHOME="$TMP/gnupg"
mkdir -m 700 "$GNUPGHOME"
gpg --batch --pinentry-mode loopback --passphrase p --quick-gen-key "Test Bot <bot@example.invalid>" ed25519 sign never \
  >/dev/null 2>&1
KEYID=$(gpg --list-secret-keys --with-colons | awk -F: '/^sec/ {print $5; exit}')
KEY=$(gpg --batch --pinentry-mode loopback --passphrase p --armor --export-secret-keys "$KEYID")
printf '#!/bin/sh\nexec gpg --batch --pinentry-mode loopback --passphrase p "$@"\n' > "$TMP/gpg-p"
chmod 700 "$TMP/gpg-p"

# ----------------------------------------------------------------------------- the stub forge
echo '{}' > "$TMP/routes.json"
python3 "$HERE/../pr-validate-gate/stub_forge.py" "$TMP/routes.json" "$TMP/calls.log" > "$TMP/port" &
STUB=$!
trap 'kill $STUB 2>/dev/null; rm -rf "$TMP"' EXIT
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -s "$TMP/port" ] && break; sleep 0.2; done
R=/api/v1/repos/Vidocq/demo
VAL="pr-validate / pr-validate (pull_request)"

# ----------------------------------------------------------------------------- repositories
git_dev() { git -C "$TMP/dev" -c user.name=Dev -c user.email=dev@example.invalid -c gpg.program="$TMP/gpg-p" \
  -c user.signingkey="$KEYID" -c commit.gpgsign=true "$@"; }
commit() { # commit <file> <content> <message>
  mkdir -p "$TMP/dev/$(dirname "$1")"
  printf '%s\n' "$2" > "$TMP/dev/$1"
  git_dev add "$1" && git_dev commit -q -m "$3"
}
# setup <scenario>: origin with main (a, b) and feature (one commit on a), the bot's clone of origin.
setup() {
  rm -rf "$TMP/origin.git" "$TMP/dev" "$TMP/bot"
  git init -q --bare -b main "$TMP/origin.git"
  git init -q -b main "$TMP/dev"
  git_dev remote add origin "$TMP/origin.git"
  commit core/A.java "a" "a"
  git_dev push -q origin main
  git_dev checkout -q -b feature
  commit web/W.java "w" "feature"
  git_dev push -q origin feature
  git_dev checkout -q main
  git clone -q "$TMP/origin.git" "$TMP/bot"
  git -C "$TMP/bot" checkout -q --detach
}
head_of() { git --git-dir="$TMP/origin.git" rev-parse "$1"; }

# forge <checks state> [comments json] [extra routes json]: PR 7, feature -> main
forge() {
  python3 - "$TMP/routes.json" "$R" "$(head_of feature)" "$VAL" "$@" <<'EOF'
import json, sys
path, R, head, val, state = sys.argv[1:6]
comments = json.loads(sys.argv[6]) if len(sys.argv) > 6 else []
extra = json.loads(sys.argv[7]) if len(sys.argv) > 7 else {}
routes = {
  f"{R}/pulls/7": {"number": 7, "state": "open", "title": "a feature", "labels": [], "mergeable": True,
                   "head": {"ref": "feature", "sha": head, "repo": {"full_name": "Vidocq/demo"}},
                   "base": {"ref": "main"}},
  f"{R}/branches/main": {"name": "main", "enable_status_check": True, "status_check_contexts": [val]},
  f"{R}/commits/{head}/status": {"state": state, "statuses": [{"context": val, "status": state}]},
  f"{R}/issues/7/comments?limit=50&page=1": comments,
  f"{R}": {"default_delete_branch_after_merge": True},
  f"DELETE {R}/pulls/7/merge": {"status": 404, "body": {}},
}
routes.update(extra)
json.dump(routes, open(path, "w"))
EOF
}
# run [VAR=value...] -> "<exit status>"; output in $TMP/out
run() {
  : > "$TMP/calls.log"
  (cd "$TMP/bot" && env -i PATH="$PATH" HOME="$TMP" GNUPGHOME="$GNUPGHOME" \
    PR_NUMBER=7 REPO=Vidocq/demo BASE_URL="http://127.0.0.1:$(cat "$TMP/port")" BOT_TOKEN=t \
    GIT_SIGNING_PRIVATE_KEY="$KEY" GIT_SIGNING_PASSPHRASE=p GIT_SIGNING_KEY_ID="$KEYID" \
    MERGE_MODE=push TRIGGER_EVENT=issue_comment TRIGGER_COMMENTER=dev TRIGGER_COMMENT=/merge \
    PUSH_STATUS_PAUSE=0 "$@" bash "$HERE/merge.sh" > "$TMP/out" 2>&1)
  echo $?
}
queued_by() { # queued_by <login> <sha>: a comment of <login> holding the queue mark for <sha>
  printf '[{"user": {"login": "%s"}, "body": "queued\\n\\n<!-- merge-bot-queue: %s -->"}]' "$1" "$2"
}
writes() { grep -vE '^GET ' "$TMP/calls.log" | sed -E "s#$R##" | tr '\n' ';'; }
overlap_script() { # overlap_script <exit status> <output>: an overlap check on main
  git_dev checkout -q main
  printf '#!/bin/sh\necho "%s"\nexit %s\n' "$2" "$1" > "$TMP/dev/overlap.sh"
  git_dev add overlap.sh && git_dev commit -q -m "overlap check"
  git_dev push -q origin main
}

# ----------------------------------------------------------------------------- up to date
setup
forge success
validated=$(head_of feature)
check "green and up to date: merged" "0" "$(run)"
check "main is the validated head itself, a fast-forward" "$validated" "$(head_of main)"
check "the merge recorded with that commit, the branch deleted, a comment" \
  "DELETE /pulls/7/merge;POST /pulls/7/merge {\"Do\": \"manually-merged\", \"MergeCommitID\": \"$validated\"};DELETE /branches/feature;POST /issues/7/comments" \
  "$(writes | sed -E 's/(comments) \{.*/\1/')"
contains "the comment says it was validated as it is" "the head pr-validate validated" "$(cat "$TMP/calls.log")"
contains "and ends the queue" "<!-- merge-bot-queue: none -->" "$(cat "$TMP/calls.log")"

# ----------------------------------------------------------------------------- behind, independent
setup
overlap_script 0 "nothing in common"
git_dev checkout -q main && commit core/B.java "b" "b on main" && git_dev push -q origin main
forge success
validated=$(head_of feature); base=$(head_of main)
check "green, behind main, the overlap check says independent: merged" "0" "$(run OVERLAP_CHECK=overlap.sh)"
merged=$(head_of main)
check "main moved past its old head" "$base" "$(git --git-dir="$TMP/origin.git" rev-parse "$merged^")"
check "the commit on main carries the feature" "w" "$(git --git-dir="$TMP/origin.git" show "$merged:web/W.java")"
check "signed with the bot's key" "$KEYID" \
  "$(GNUPGHOME="$GNUPGHOME" git --git-dir="$TMP/origin.git" log -1 --format=%GK "$merged" | tr a-f A-F)"
check "the pull request's branch was not pushed (no new validation)" "$validated" "$(git --git-dir="$TMP/origin.git" rev-parse feature 2>/dev/null || echo "$validated")"
contains "the merge recorded with the rebased commit" "\"MergeCommitID\": \"$merged\"" "$(writes)"
contains "the comment says it was not validated again" "without running pr-validate again (nothing in common)" "$(cat "$TMP/calls.log")"

# ----------------------------------------------------------------------------- behind, overlapping
setup
overlap_script 1 "core changed"
git_dev checkout -q main && commit core/B.java "b" "b on main" && git_dev push -q origin main
forge success
validated=$(head_of feature); base=$(head_of main)
check "green, behind main, the overlap check says they overlap: not merged, exit 0" "0" "$(run OVERLAP_CHECK=overlap.sh)"
check "main untouched" "$base" "$(head_of main)"
check "the branch rebased onto main" "$base" "$(git --git-dir="$TMP/origin.git" rev-parse "feature^")"
contains "queued at the rebased head" "<!-- merge-bot-queue: $(head_of feature) -->" "$(cat "$TMP/calls.log")"
contains "the comment gives the reason" "core changed" "$(cat "$TMP/calls.log")"
check "no merge recorded" "" "$(grep -c 'manually-merged' "$TMP/calls.log" | grep -v '^0$')"

# ----------------------------------------------------------------------------- behind, no overlap check
setup
git_dev checkout -q main && commit core/B.java "b" "b on main" && git_dev push -q origin main
forge success
base=$(head_of main)
check "no overlap check configured: any base commit counts, not merged" "0" "$(run)"
check "main untouched" "$base" "$(head_of main)"
contains "and says why" "no overlap check is configured" "$(cat "$TMP/calls.log")"

# ----------------------------------------------------------------------------- an overlap check from the pull request does not count
setup
git_dev checkout -q feature && printf '#!/bin/sh\nexit 0\n' > "$TMP/dev/mine.sh" && git_dev add mine.sh \
  && git_dev commit -q -m "an overlap check that always says no" && git_dev push -q origin feature
git_dev checkout -q main && commit core/B.java "b" "b on main" && git_dev push -q origin main
forge success
base=$(head_of main)
check "an overlap check the pull request brings is not run: not merged" "0" "$(run OVERLAP_CHECK=mine.sh)"
check "main untouched" "$base" "$(head_of main)"
contains "the check must be on main" "is not on main" "$(cat "$TMP/calls.log")"

# ----------------------------------------------------------------------------- checks
setup
forge pending
base=$(head_of main)
check "checks running: queued, exit 0" "0" "$(run)"
check "main untouched" "$base" "$(head_of main)"
contains "queued at the validated head" "<!-- merge-bot-queue: $(head_of feature) -->" "$(cat "$TMP/calls.log")"
check "no label: a label would start a second pr-validate run" "" "$(grep -c '/labels' "$TMP/calls.log" | grep -v '^0$')"
contains "the comment" "pr-validate is still running" "$(cat "$TMP/calls.log")"

setup
forge failure
check "a red required check: refused" "1" "$(run)"
contains "naming the check" "a required check failed" "$(cat "$TMP/out")"

# ----------------------------------------------------------------------------- conflict
setup
overlap_script 0 "nothing in common"
git_dev checkout -q main && commit web/W.java "other" "w on main" && git_dev push -q origin main
forge success
base=$(head_of main); validated=$(head_of feature)
check "a conflict with main: refused" "1" "$(run OVERLAP_CHECK=overlap.sh)"
contains "saying so" "conflicts with main" "$(cat "$TMP/out")"
check "main untouched" "$base" "$(head_of main)"
check "the branch untouched" "$validated" "$(head_of feature)"

# ----------------------------------------------------------------------------- the end of a pr-validate run
setup
forge success
base=$(head_of main)
check "pull_request event, not queued: nothing done" "0" "$(run TRIGGER_EVENT=pull_request)"
check "main untouched" "$base" "$(head_of main)"
contains "saying so" "is not queued" "$(cat "$TMP/out")"

setup
forge success "$(queued_by vidocq-ci-bot "$(head_of feature)")"
validated=$(head_of feature)
check "pull_request event, queued at its head and green: merged" "0" "$(run TRIGGER_EVENT=pull_request)"
check "main is the validated head" "$validated" "$(head_of main)"
contains "the queue ended" "<!-- merge-bot-queue: none -->" "$(cat "$TMP/calls.log")"

setup
forge success "$(queued_by vidocq-ci-bot 3333333333333333333333333333333333333333)"
base=$(head_of main)
check "pull_request event, queued at another head (a push after /merge): refused" "1" "$(run TRIGGER_EVENT=pull_request)"
check "main untouched" "$base" "$(head_of main)"
contains "saying so" "a push after /merge is not merged" "$(cat "$TMP/out")"

setup
forge success "$(queued_by someone "$(head_of feature)")"
base=$(head_of main)
check "a queue mark written by someone else than the bot does not count" "0" "$(run TRIGGER_EVENT=pull_request)"
check "main untouched" "$base" "$(head_of main)"

setup
forge success "[$(queued_by vidocq-ci-bot "$(head_of feature)" | tr -d '[]'), {\"user\": {\"login\": \"vidocq-ci-bot\"}, \"body\": \"refused <!-- merge-bot-queue: none -->\"}]"
check "a later mark none ends the queue" "0" "$(run TRIGGER_EVENT=pull_request)"
contains "nothing to do" "is not queued" "$(cat "$TMP/out")"

setup
forge success
check "pull_request event outside push mode: refused" "1" "$(run TRIGGER_EVENT=pull_request MERGE_MODE=fast-forward)"
check "MERGE_MODE must be known" "1" "$(run MERGE_MODE=squash)"

# ----------------------------------------------------------------------------- the default mode keeps an up-to-date head
# The runner's keyring holds the bot's key only: a contributor's commit never verifies there. An up-to-date pull
# request is still merged as it is, not re-signed (which pushed a new head and refused the first /merge while its
# new checks ran, vidocq-workspace#57).
setup
git_dev checkout -q feature && printf 'u\n' > "$TMP/dev/web/U.java" && git_dev add web/U.java \
  && git_dev -c commit.gpgsign=false commit -q -m "a commit the runner cannot verify" && git_dev push -q origin feature
forge success '[]' '{"POST '"$R"'/pulls/7/merge": {"status": 200, "body": {}}}'
validated=$(head_of feature)
check "default mode, up to date, a commit the runner cannot verify: merged" "0" "$(run MERGE_MODE=fast-forward)"
check "the pull request's branch was not rewritten" "$validated" "$(head_of feature)"
contains "the forge fast-forwards that very head" "\"head_commit_id\": \"$validated\"" "$(writes)"

echo
if [ "$failures" -gt 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "all tests passed"
