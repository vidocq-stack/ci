#!/usr/bin/env bash
# Tests of sonar-analysis/normalize-sarif.py: a result the source suppresses (OpenGrep under a nosemgrep
# comment, suppression of kind inSource) is dropped, since SonarQube's import ignores suppressions; a
# rejected suppression keeps the result; a result without suppression is kept.
# Run: bash sonar-analysis/normalize-sarif-test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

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

mkdir -p "$TMP/ws/src/main/java"
echo '<project><modelVersion>4.0.0</modelVersion></project>' > "$TMP/ws/pom.xml"
touch "$TMP/ws/src/main/java/A.java"

result() { # <line> <suppressions as JSON, or empty>
  local sup=""
  [ -n "$2" ] && sup=",\"suppressions\":$2"
  printf '{"ruleId":"rules.java.lang.security.audit.crypto.unencrypted-socket","message":{"text":"m"},"locations":[{"physicalLocation":{"artifactLocation":{"uri":"src/main/java/A.java"},"region":{"startLine":%s}}}]%s}' "$1" "$sup"
}
printf '{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"Opengrep","rules":[]}},"results":[%s,%s,%s,%s]}]}' \
  "$(result 1 '')" \
  "$(result 2 '[{"kind":"inSource"}]')" \
  "$(result 3 '[{"kind":"inSource","status":"accepted"}]')" \
  "$(result 4 '[{"kind":"external","status":"rejected"}]')" > "$TMP/in.sarif"

kept="$(python3 -I "$HERE/normalize-sarif.py" "$TMP/ws" "$TMP/in.sarif" "$TMP/out.sarif" opengrep)"
check "results kept" "2" "$kept"
check "lines kept" "1 4" "$(python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(" ".join(str(r["locations"][0]["physicalLocation"]["region"]["startLine"]) for r in d["runs"][0]["results"]))' "$TMP/out.sarif")"

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all normalize-sarif tests passed"
