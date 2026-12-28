#!/usr/bin/env bash
# Runs the "Import GPG signing key" and "Deploy" scripts of action.yml with stubs of gpg and mvn:
# a SNAPSHOT is deployed without a signing key, a release is refused before Maven publishes anything.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
step() { # name: the script of that step
  awk -v name="    - name: $1" '$0 == name {found=1} /^    - name: / && $0 != name {found=0; on=0}
    found && /^      run: \|$/ {on=1; next} on {sub(/^        /, ""); print}' "$here/action.yml"
}
step "Import GPG signing key" > "$tmp/import.sh"; step "Deploy" > "$tmp/deploy.sh"
[ -s "$tmp/import.sh" ] && [ -s "$tmp/deploy.sh" ] || { echo "FAIL: a step was not found"; exit 1; }
mkdir "$tmp/bin"
cat > "$tmp/bin/mvn" <<'STUB'
#!/usr/bin/env bash
case "$*" in *help:evaluate*) echo "$TEST_VERSION" ;; *) echo "mvn $*" >> "$CALLS" ;; esac
STUB
cat > "$tmp/bin/gpg" <<'STUB'
#!/usr/bin/env bash
case "$*" in
  *--import*) grep -q "^KEY$" && touch "$HOME/imported" ;;
  *--list-secret-keys*) if [ -f "$HOME/imported" ]; then echo "sec:u:"; fi ;;
esac
STUB
printf '#!/bin/sh\n' > "$tmp/bin/gpgconf"; chmod +x "$tmp"/bin/*

failures=0
check() { # name, expected status (0 or 1), expected deploys, version, key
  rm -rf "$tmp/home"; mkdir "$tmp/home"; : > "$tmp/calls"
  env PATH="$tmp/bin:$PATH" HOME="$tmp/home" CALLS="$tmp/calls" TEST_VERSION="$4" GPG_PRIVATE_KEY="$5" \
    GPG_PASSPHRASE=x MVN_ARGS=-B SNAPSHOT_PROFILE=snapshot RELEASE_PROFILE=release SKIP_TESTS=true \
    SNAPSHOT_URL=https://stub/snapshots SNAPSHOT_PASSWORD=x ALSO_CENTRAL=false \
    bash -c 'bash "$0" && bash "$1"' "$tmp/import.sh" "$tmp/deploy.sh" > "$tmp/out" 2>&1
  local status=$(( $? == 0 ? 0 : 1 )) deploys; deploys=$(grep -c ' deploy ' "$tmp/calls")
  if [ "$status" = "$2" ] && [ "$deploys" = "$3" ]; then echo "ok   $1"
  else echo "FAIL $1: status $status, $deploys deploys"; sed 's/^/     /' "$tmp/out"; failures=$((failures + 1)); fi
}
check "a SNAPSHOT without a key is deployed"          0 1 1.0.0-SNAPSHOT ""
check "a SNAPSHOT with a key is deployed"             0 1 1.0.0-SNAPSHOT KEY
check "a release without a key publishes nothing"     1 0 1.0.0 ""
check "a release with a key is deployed"              0 1 1.0.0 KEY
check "a key that cannot be imported stops the build" 1 0 1.0.0-SNAPSHOT garbage
[ "$failures" = 0 ]
