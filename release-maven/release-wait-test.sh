#!/usr/bin/env bash
# Tests of the coordinates step_wait_central polls after a full release: those of the bundle central-publishing
# uploaded, not a guess from the reactor. Vidocq/vidocq 0.5.0 waited an hour for nine grouping POMs no bundle held:
# its root sets maven.deploy.skip to a property, which the reactor walk read as "deployed".
# Run: bash release-maven/release-wait-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
fails=0

expect_eq() {  # expect_eq <description> <expected> <actual>
  if [[ "$2" == "$3" ]]; then
    printf 'ok   %s\n' "$1"
  else
    printf 'FAIL %s\n     expected: %s\n     actual:   %s\n' "$1" "$2" "$3"
    fails=$((fails + 1))
  fi
}

cd "$WORK"
mkdir -p repo/group/brick && cd repo
# A root that skips deploy through a property, as the Vidocq monorepo does, and a grouping POM below it.
cat > pom.xml <<'XML'
<project xmlns="http://maven.apache.org/POM/4.0.0"><groupId>io.x</groupId><artifactId>build</artifactId><version>0.5.0</version>
<properties><aggregator.skip>true</aggregator.skip><maven.deploy.skip>${aggregator.skip}</maven.deploy.skip></properties>
<modules><module>group</module></modules></project>
XML
cat > group/pom.xml <<'XML'
<project xmlns="http://maven.apache.org/POM/4.0.0"><parent><groupId>io.x</groupId><artifactId>build</artifactId><version>0.5.0</version></parent>
<groupId>io.x.build</groupId><artifactId>group</artifactId><modules><module>brick</module></modules></project>
XML
cat > group/brick/pom.xml <<'XML'
<project xmlns="http://maven.apache.org/POM/4.0.0"><parent><groupId>io.x.build</groupId><artifactId>group</artifactId><version>0.5.0</version></parent>
<groupId>io.x.brick</groupId><artifactId>brick-core</artifactId></project>
XML

# shellcheck source=release.sh
source "$HERE/release.sh"
RELEASE_VERSION=0.5.0
EXCLUDED_MODULES=""

expect_eq "no bundle: no coordinates from it" "" "$(_bundle_coords)"

# The bundle central-publishing leaves on the root: the root POM and the brick, not the grouping POM.
python3 - <<'PY'
import pathlib, zipfile
d = pathlib.Path('target/central-publishing'); d.mkdir(parents=True)
with zipfile.ZipFile(d / 'central-bundle.zip', 'w') as z:
    for g, a, files in (('io/x', 'build', ('.pom', '.pom.asc', '-cyclonedx.json')),
                        ('io/x/brick', 'brick-core', ('.pom', '.pom.asc', '.jar', '.jar.asc', '-sources.jar'))):
        for f in files:
            z.writestr(f'{g}/{a}/0.5.0/{a}-0.5.0{f}', b'x')
        z.writestr(f'{g}/{a}/maven-metadata-local.xml', b'x')
PY
expect_eq "the bundle names what was uploaded, one coordinate per POM" \
  $'io.x.brick:brick-core\nio.x:build' "$(_bundle_coords | sort)"

RELEASE_VERSION=0.6.0
expect_eq "a POM of another version is not this release's" "" "$(_bundle_coords)"

if (( fails > 0 )); then
  printf '\n%d failure(s)\n' "$fails"
  exit 1
fi
printf '\nall release wait tests passed\n'
