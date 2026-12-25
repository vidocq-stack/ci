#!/usr/bin/env bash
# Tests of cached-jdk.sh: among the JDKs a cache restored, it prints the JAVA_HOME of the newest one of the feature
# version asked that runs (Contents/Home on macOS), passes over one that does not run or is of another version, and
# fails when none is left.
# Offline: each JDK is a bin/java script that prints what `java -version` prints, on stderr as the real one does.
# Run: bash setup-maven/cached-jdk-test.sh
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

jdk() { # jdk <home> <version> [<exit code>] -> a bin/java that answers -version with <version>
  mkdir -p "$1/bin"
  printf '#!/bin/sh\necho "openjdk version \\"%s\\" 2026-10-20 LTS" >&2\nexit %s\n' "$2" "${3:-0}" > "$1/bin/java"
  chmod +x "$1/bin/java"
}

# run <feature> <dir>... -> "<stdout>|<rc>|<stderr>"
run() {
  local out rc
  out="$(bash "$HERE/cached-jdk.sh" "$@" 2>"$WORK/err")"
  rc=$?
  echo "$out|$rc|$(cat "$WORK/err")"
}

TC="$WORK/tool/Java_Temurin-Hotspot_jdk"
FB="$WORK/temurin"
jdk "$TC/25.0.1-8/x64" 25.0.1
jdk "$TC/25.0.10-2/x64" 25.0.10
jdk "$FB/jdk-25.0.2+10" 25.0.2

r="$(run 25 "$TC" "$FB")"
check "takes the newest JDK of the feature version (25.0.10 over 25.0.2)" "$TC/25.0.10-2/x64|0|" "$r"

jdk "$FB/jdk-25.0.11+3" 25.0.11 1
r="$(run 25 "$TC" "$FB")"
check "passes over a JDK that does not run" "$TC/25.0.10-2/x64|0|" "$r"
check "  and says so" "jdk-25.0.11+3 does not run" "$r"

jdk "$TC/26.0.1-3/x64" 26.0.1
r="$(run 25 "$TC")"
check "passes over a JDK of another feature version" "$TC/25.0.10-2/x64|0|" "$r"
check "  and says so" "is Java '26.0.1', not 25" "$r"

M="$WORK/mac"
jdk "$M/jdk-25+36/Contents/Home" 25
r="$(run 25 "$WORK/missing" "$M")"
check "a macOS layout: JAVA_HOME is Contents/Home, a missing folder is skipped" "$M/jdk-25+36/Contents/Home|0|" "$r"

r="$(run 21 "$TC" "$FB")"
check "no JDK of the feature version fails" "|1|" "$r"
check "  and says so" "no JDK 21 that runs" "$r"

r="$(run 25 "$WORK/missing")"
check "an empty cache fails" "|1|" "$r"

r="$(run 25.0.1 "$TC")"
check "a version that is not a feature number is refused" "|2|" "$r"
r="$(run 25)"
check "no folder is a usage error" "|2|" "$r"

[ "$failures" -eq 0 ] && echo "cached-jdk-test: all passed" || { echo "cached-jdk-test: $failures failure(s)"; exit 1; }
