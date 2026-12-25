#!/usr/bin/env bash
# Tests of install-jdk.sh: Temurin is extracted only once its archive matches the SHA-256 published next to it, the
# JAVA_HOME it prints is the extracted JDK (Contents/Home on macOS), and a bad feature version or release tag is
# refused before anything is downloaded.
# Offline: TEMURIN_DIST_BASE points at a file:// copy of the GitHub release layout, TEMURIN_TAG names the release.
# Run: bash setup-maven/install-jdk-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

failures=0
check() {
  local name="$1" expected="$2" actual="$3"
  if [[ "$actual" == *"$expected"* ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name: expected '$expected' in '$actual'"
    failures=$((failures + 1))
  fi
}

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{print $1}'; }

case "$(uname -s)" in Darwin) os=mac ;; *) os=linux ;; esac
case "$(uname -m)" in x86_64 | amd64) arch=x64 ;; aarch64 | arm64) arch=aarch64 ;; *) arch="$(uname -m)" ;; esac

# A release in the GitHub layout: <base>/temurin<f>-binaries/releases/download/<tag>/OpenJDK<f>U-jdk_<arch>_<os>_hotspot_<v>.tar.gz
REPO="$WORK/repo"
publish() { # publish <feature> <tag> [<macos layout: yes>] -> an archive with bin/java and its .sha256.txt
  local f="$1" tag="$2" mac="${3:-}" v dir src top
  v="${tag#jdk-}"; v="${v/+/_}"
  dir="$REPO/temurin$f-binaries/releases/download/$tag"
  src="$WORK/src-$tag"; top="$src/$tag"
  [ -n "$mac" ] && top="$top/Contents/Home"
  mkdir -p "$dir" "$top/bin"
  printf '#!/bin/sh\necho "openjdk %s"\n' "$tag" > "$top/bin/java"
  chmod +x "$top/bin/java"
  local name="OpenJDK${f}U-jdk_${arch}_${os}_hotspot_$v.tar.gz"
  tar -czf "$dir/$name" -C "$src" "$tag"
  printf '%s  %s\n' "$(sha256 "$dir/$name")" "$name" > "$dir/$name.sha256.txt"
}
publish 25 'jdk-25.0.5.1+2'
publish 26 'jdk-26+30' yes

# run <feature> <tag> -> "<stdout>|<rc>|<java -version of the printed home>"
run() {
  local out rc java=""
  out="$(TEMURIN_DIST_BASE="file://$REPO" TEMURIN_TAG="$2" TEMURIN_RETRY_DELAY=0 \
    bash "$HERE/install-jdk.sh" "$1" "$WORK/dest-$1" 2>"$WORK/err")"
  rc=$?
  [ -x "$out/bin/java" ] && java="$("$out/bin/java")"
  echo "$out|$rc|$java|$(cat "$WORK/err")"
}

r="$(run 25 'jdk-25.0.5.1+2')"
check "installs the release and prints its JAVA_HOME" "|0|openjdk jdk-25.0.5.1+2|" "$r"
check "prints the JAVA_HOME alone on stdout" "$WORK/dest-25/jdk-25.0.5.1+2|" "$r"

r="$(run 26 'jdk-26+30')"
check "a macOS layout: JAVA_HOME is Contents/Home" "jdk-26+30/Contents/Home|0|openjdk jdk-26+30|" "$r"

# An archive that no longer matches its SHA-256 is never extracted.
name="OpenJDK25U-jdk_${arch}_${os}_hotspot_25.0.5.1_2.tar.gz"
dir="$REPO/temurin25-binaries/releases/download/jdk-25.0.5.1+2"
cp "$dir/$name.sha256.txt" "$WORK/good.sha256"
printf '%064d  %s\n' 0 "$name" > "$dir/$name.sha256.txt"
rm -rf "$WORK/dest-25"
r="$(run 25 'jdk-25.0.5.1+2')"
check "an archive that does not match its SHA-256 fails" "|1||" "$r"
check "  and says so" "does not match" "$r"
check "  and extracts nothing" "absent" "$([ -e "$WORK/dest-25/jdk-25.0.5.1+2" ] && echo present || echo absent)"
cp "$WORK/good.sha256" "$dir/$name.sha256.txt"

r="$(run 25.0.5 'jdk-25.0.5.1+2')"
check "a version that is not a feature number is refused" "|2||" "$r"
r="$(run 25 'jdk-25;rm -rf /')"
check "a tag that is not a Temurin tag is refused" "|2||" "$r"
r="$(run 25 'jdk-26+30')"
check "a tag of another feature version is refused" "|2||" "$r"

r="$(run 24 'jdk-24+36')"
check "a release that does not exist fails" "|1||" "$r"

[ "$failures" -eq 0 ] && echo "install-jdk-test: all passed" || { echo "install-jdk-test: $failures failure(s)"; exit 1; }
