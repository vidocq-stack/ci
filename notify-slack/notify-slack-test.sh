#!/usr/bin/env bash
# Runs the script of action.yml with a stub curl, and reads the message it would post.
# What a pull request author writes must reach Slack as text: no link, no mention.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
awk '/^      run: \|$/ {on=1; next} on {sub(/^        /, ""); print}' "$here/action.yml" > "$tmp/run.sh"
mkdir "$tmp/bin"
cat > "$tmp/bin/curl" <<'STUB'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do if [ "$1" = -d ]; then printf '%s' "$2" > "$PAYLOAD"; fi; shift; done
STUB
chmod +x "$tmp/bin/curl"

fail() { echo "FAIL: $1" >&2; exit 1; }
message() { # VAR=value...: the text posted
  env PATH="$tmp/bin:$PATH" PAYLOAD="$tmp/payload" SLACK_WEBHOOK_URL=http://stub REPO=Vidocq/demo SHA='' "$@" \
    bash "$tmp/run.sh"
  node -e 'process.stdout.write(JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")).text)' "$tmp/payload"
}

hostile='<!channel> <https://evil.example|View PR> a & b'
escaped='&lt;!channel&gt; &lt;https://evil.example|View PR&gt; a &amp; b'
for status in pr-open pr-merged pr-validated; do
  text=$(message STATUS=$status PR_NUM=7 PR_AUTHOR=someone PR_URL=https://codefloe.com/pr/7 BASE_REF=main PR_TITLE="$hostile")
  [[ "$text" == *"$escaped"* ]] || fail "$status: the title is not escaped: $text"
  [[ "$text" == *'<https://codefloe.com/pr/7|View PR>'* ]] || fail "$status: our own link is broken: $text"
done
text=$(message STATUS=success REF="$hostile" SHA=0123456789 COMMIT_AUTHOR="$hostile" COMMIT_MSG="$hostile" RUN_URL=https://codefloe.com/run/1)
[[ "$text" != *'<!channel>'* && "$text" != *'<https://evil'* ]] || fail "success: commit text is not escaped: $text"
[[ "$text" == *'<https://codefloe.com/run/1|View run>'* ]] || fail "success: our own link is broken: $text"
text=$(message STATUS=failure REF="$hostile" RUN_URL=https://codefloe.com/run/1)
[[ "$text" != *'<!channel>'* ]] || fail "failure: the branch name is not escaped: $text"
echo "notify-slack: ok"
