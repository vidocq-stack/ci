#!/usr/bin/env bash
# Tests of the patch release mode of release.sh (PATCH_MODULES), in a throwaway git repository:
# the pre-checks (a patch x.y.Z, Z > 0, from maintenance/x.y only), the module selection and the coordinates
# step_wait_central polls. Run: bash release-maven/release-patch-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fails=0

check() {  # check <description> <expected exit: 0|1> <command...>
  local what="$1" want="$2"; shift 2
  local out rc
  out=$("$@" 2>&1); rc=$?
  if { [[ "$want" == 0 ]] && [[ "$rc" == 0 ]]; } || { [[ "$want" != 0 ]] && [[ "$rc" != 0 ]]; }; then
    printf 'ok   %s\n' "$what"
  else
    printf 'FAIL %s (exit %s)\n%s\n' "$what" "$rc" "$out" | sed 's/^/     /'
    fails=$((fails + 1))
  fi
}

expect_eq() {  # expect_eq <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"
    fails=$((fails + 1))
  fi
}

cd "$WORK"
git init -q -b main repo && cd repo
git config user.email t@example.org && git config user.name test
mkdir -p brick/brick-core ext/brick-extension
cat > pom.xml <<'XML'
<project xmlns="http://maven.apache.org/POM/4.0.0"><groupId>io.x</groupId><artifactId>build</artifactId><version>0.4.0</version></project>
XML
cat > brick/brick-core/pom.xml <<'XML'
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <parent><groupId>io.x.brick</groupId><artifactId>brick-parent</artifactId><version>0.4.0</version></parent>
  <!-- <artifactId>not-this-one</artifactId> -->
  <artifactId>brick-core</artifactId>
  <dependencies><dependency><groupId>io.y</groupId><artifactId>other</artifactId></dependency></dependencies>
</project>
XML
cat > ext/brick-extension/pom.xml <<'XML'
<project xmlns="http://maven.apache.org/POM/4.0.0">
  <parent><groupId>io.x</groupId><artifactId>x-parent</artifactId><version>0.4.0</version></parent>
  <groupId>io.x.ext</groupId>
  <artifactId>brick-extension</artifactId>
</project>
XML
git add -A && git commit -q -m base

# shellcheck source=release.sh
source "$HERE/release.sh"
set +e

export RELEASE_VERSION NEXT_DEV_VERSION="" CENTRAL_USERNAME=u CENTRAL_PASSWORD=p GPG_PRIVATE_KEY=k \
       GPG_PASSPHRASE=p GPG_KEY_ID=i DRY_RUN=true EXCLUDED_MODULES="" OVERRIDES=""
PATCH_MODULES=$'brick/brick-core\n# a comment\n\next/brick-extension/\n'
export PATCH_MODULES

expect_eq "the patch folders, without blanks, comments or trailing slash" \
  $'brick/brick-core\next/brick-extension' "$(_patch_folders)"
expect_eq "every Maven call selects the patch modules" "brick/brick-core,ext/brick-extension" "$(_selection_pl_args)"
expect_eq "the coordinates of the patch modules, the groupId inherited when absent" \
  $'io.x.brick:brick-core\nio.x.ext:brick-extension' "$(_patch_coords)"

PATCH_MODULES=$'.\nbrick/brick-core\n'
expect_eq "the build root is selected as '.', with the other patch modules" ".,brick/brick-core" "$(_selection_pl_args)"
expect_eq "the coordinates of the build root, polled on Central like any patch module" \
  $'io.x:build\nio.x.brick:brick-core' "$(_patch_coords)"
PATCH_MODULES=$'brick/brick-core\n# a comment\n\next/brick-extension/\n'

git checkout -q -b maintenance/0.4
RELEASE_VERSION=0.4.1
check "a patch 0.4.1 runs from maintenance/0.4, without a next development version" 0 step_precheck
RELEASE_VERSION=0.4.0
check "x.y.0 is a full release, not a patch" 1 step_precheck
RELEASE_VERSION=0.5.1
check "a patch of another line does not run from maintenance/0.4" 1 step_precheck
RELEASE_VERSION=0.4.1-RC1
check "a patch version is x.y.Z" 1 step_precheck
git checkout -q main
RELEASE_VERSION=0.4.1
check "a patch does not run from main" 1 step_precheck
PATCH_MODULES="" NEXT_DEV_VERSION=0.5.0
check "a full release runs from main, as before" 0 step_precheck
git checkout -q maintenance/0.4
check "a full release does not run from a maintenance branch" 1 step_precheck

if (( fails > 0 )); then
  printf '\n%d failure(s)\n' "$fails"
  exit 1
fi
printf '\nall release patch tests passed\n'
