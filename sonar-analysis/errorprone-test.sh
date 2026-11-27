#!/usr/bin/env bash
# Tests of sonar-analysis/errorprone.sh: Error Prone's warnings of a build log turned into SonarQube's generic
# format, with the severity of the input errorprone-severity (INFO keeps them out of a gate counting new issues
# of severity LOW and above). Offline, no Maven: a build log and a reactor written by the test.
# Run: bash sonar-analysis/errorprone-test.sh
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

# A reactor of two modules: app, analysed, and bench, which SonarQube skips (sonar.skip).
WS="$TMP/ws"
mkdir -p "$WS/app/src/main/java/demo" "$WS/bench/src/main/java/demo"
cat > "$WS/pom.xml" <<'EOF'
<project><modelVersion>4.0.0</modelVersion><modules><module>app</module><module>bench</module></modules></project>
EOF
echo '<project><modelVersion>4.0.0</modelVersion></project>' > "$WS/app/pom.xml"
echo '<project><modelVersion>4.0.0</modelVersion><properties><sonar.skip>true</sonar.skip></properties></project>' > "$WS/bench/pom.xml"
echo 'package demo; class A { }' > "$WS/app/src/main/java/demo/A.java"
echo 'package demo; class B { }' > "$WS/bench/src/main/java/demo/B.java"

# Two Error Prone findings in app (one twice, as a module compiled twice logs it), one in bench, and a javac
# lint warning, which is no Error Prone finding.
cat > "$TMP/build.log" <<EOF
[INFO] --- compiler:3.14.0:compile (default-compile) @ app ---
[WARNING] $WS/app/src/main/java/demo/A.java:[12,20] [ReferenceEquality] Comparison using reference equality instead of value equality
    (see https://errorprone.info/bugpattern/ReferenceEquality)
  Did you mean 'if (a.equals(b)) {'?
[WARNING] $WS/app/src/main/java/demo/A.java:[12,20] [ReferenceEquality] Comparison using reference equality instead of value equality
    (see https://errorprone.info/bugpattern/ReferenceEquality)
  Did you mean 'if (a.equals(b)) {'?
[WARNING] $WS/app/src/main/java/demo/A.java:[30,5] [FutureReturnValueIgnored] Return value of methods returning Future must be checked.
    (see https://errorprone.info/bugpattern/FutureReturnValueIgnored)
[WARNING] $WS/app/src/main/java/demo/A.java:[40,9] [deprecation] foo() in demo.Old has been deprecated
[WARNING] $WS/bench/src/main/java/demo/B.java:[3,1] [ReferenceEquality] Comparison using reference equality
    (see https://errorprone.info/bugpattern/ReferenceEquality)
[INFO] BUILD SUCCESS
EOF
printf '[INFO] --- compiler:3.14.0:compile (default-compile) @ app ---\n[INFO] BUILD SUCCESS\n' > "$TMP/clean.log"

# Runs the script in the reactor; sets out (stdout), err (stderr) and status.
run() {
  local work="$TMP/run-$RANDOM"
  mkdir -p "$work"
  out=$(cd "$WS" && GITHUB_WORKSPACE="$WS" RUNNER_TEMP="$work" bash "$HERE/errorprone.sh" "$@" 2> "$work/stderr")
  status=$?
  err=$(cat "$work/stderr")
}

# Severity of every rule, engine, quality and the issues of a generic report, one line.
summary() {
  python3 -I - "$1" "$WS" <<'PY'
import json, sys
report, root = json.load(open(sys.argv[1])), sys.argv[2]
sev = sorted({i["severity"] for r in report["rules"] for i in r["impacts"]})
quality = sorted({i["softwareQuality"] for r in report["rules"] for i in r["impacts"]})
engines = sorted({r["engineId"] for r in report["rules"]})
issues = sorted("%s:%s:%s" % (i["ruleId"], i["primaryLocation"]["filePath"].replace(root + "/", ""),
                              i["primaryLocation"]["textRange"]["startLine"]) for i in report["issues"])
print("%s %s %s %s" % (",".join(sev), ",".join(quality), ",".join(engines), " ".join(issues)))
PY
}

expected_issues="FutureReturnValueIgnored:app/src/main/java/demo/A.java:30 ReferenceEquality:app/src/main/java/demo/A.java:12"

# The severity INFO, the monorepo's choice while its findings are not cleaned up.
run "$TMP/build.log" INFO
check "INFO: status" "0" "$status"
check "INFO: report printed" "true" "$([ -n "$out" ] && [ -f "$out" ] && echo true || echo false)"
check "INFO: rules, engine, issues (bench skipped, lint warning and duplicate left out)" \
  "INFO RELIABILITY error-prone $expected_issues" "$(summary "$out")"
check "INFO: absolute paths" "true" \
  "$(python3 -I -c 'import json,os,sys; print(str(all(os.path.isabs(i["primaryLocation"]["filePath"]) for i in json.load(open(sys.argv[1]))["issues"])).lower())' "$out")"
check "INFO: count logged" "Error Prone: 2 finding(s), severity INFO" "$err"

# No severity given: MEDIUM, the behaviour before the input.
run "$TMP/build.log"
check "default: status" "0" "$status"
check "default: MEDIUM" "MEDIUM RELIABILITY error-prone $expected_issues" "$(summary "$out")"

# The input in lower case.
run "$TMP/build.log" info
check "lower case: status" "0" "$status"
check "lower case: INFO" "INFO" "$(summary "$out" | cut -d' ' -f1)"

# Every severity SonarQube's generic format accepts.
for severity in BLOCKER HIGH MEDIUM LOW INFO; do
  run "$TMP/build.log" "$severity"
  check "$severity: accepted" "0 $severity" "$status $(summary "$out" | cut -d' ' -f1)"
done

# An unknown severity: nothing imported, status 2, a warning.
run "$TMP/build.log" CRITICAL
check "unknown severity: status" "2" "$status"
check "unknown severity: no report" "" "$out"
check "unknown severity: warning" "true" "$(grep -q "unknown severity 'CRITICAL'" <<< "$err" && echo true || echo false)"

# A log without a finding: no report, status 0.
run "$TMP/clean.log" INFO
check "no finding: status" "0" "$status"
check "no finding: no report" "" "$out"

# A log that cannot be read: status 3, a warning.
run "$TMP/missing.log" INFO
check "missing log: status" "3" "$status"
check "missing log: no report" "" "$out"

# sarif-to-generic.py refuses an unknown severity itself (Infer's call goes through it too).
python3 -I "$HERE/sarif-to-generic.py" /dev/null "$TMP/x.json" "$WS" e RELIABILITY CRITICAL LOGICAL 2> /dev/null
check "sarif-to-generic.py: unknown severity refused" "1" "$?"

if [ "$failures" -gt 0 ]; then
  echo "$failures failure(s)"
  exit 1
fi
echo "all passed"
