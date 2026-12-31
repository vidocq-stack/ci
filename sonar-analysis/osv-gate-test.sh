#!/usr/bin/env bash
# Tests of sonar-analysis/osv-gate.py (Vidocq/vidocq#269):
#   tooling-bom  the test dependencies and the Maven plugins a listing of Maven names, as a CycloneDX SBOM, without
#                what the SBOM of the build already holds;
#   verdict      the policy: a known vulnerability in what ships fails, any severity; in the build tooling, only a
#                HIGH or CRITICAL one with a fixed version fails, the others are reported.
# Run: bash sonar-analysis/osv-gate-test.sh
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

# What maven-dependency-plugin writes with -DappendOutput=true: list (with scopes) and resolve-plugins, one block per
# module, in one file.
cat > "$TMP/maven.txt" <<'EOF'

The following files have been resolved:
   none

The following files have been resolved:
   io.netty:netty-codec-http:jar:4.1.121.Final:test -- module io.netty.codec.http [auto]
   org.junit.jupiter:junit-jupiter-api:jar:5.11.0:test -- module org.junit.jupiter.api
   org.example:shipped:jar:1.0:compile -- module org.example.shipped
   org.example:native:jar:linux-x86_64:2.0:test
   io.vidocq:chappe-core:jar:0.6.0-SNAPSHOT:compile -- module io.vidocq.transport.chappe

The following plugins have been resolved:
   org.apache.maven.plugins:maven-surefire-plugin:maven-plugin:3.5.2
      org.apache.maven.surefire:surefire-api:jar:3.5.2
      org.codehaus.plexus:plexus-utils:jar:4.0.3
      org.example:classified:jar:tests:3.0
   org.junit.jupiter:junit-jupiter-api:jar:5.11.0

The following plugins have been resolved:
   org.apache.maven.plugins:maven-surefire-plugin:maven-plugin:3.5.2
EOF
cat > "$TMP/bom.json" <<'EOF'
{"bomFormat":"CycloneDX","components":[{"group":"org.example","name":"shipped","version":"1.0"}]}
EOF

python3 "$HERE/osv-gate.py" tooling-bom "$TMP/maven.txt" "$TMP/bom.json" "$TMP/tooling.cdx.json" > "$TMP/out" 2>&1
check "tooling-bom: exit status" "0" "$?"
purls() { python3 -c 'import json,sys; print("|".join(sorted(c["purl"] for c in json.load(open(sys.argv[1]))["components"])))' "$1"; }
check "tooling-bom: test dependencies and plugins once each, without what ships and the reactor's own modules" \
  "pkg:maven/io.netty/netty-codec-http@4.1.121.Final|pkg:maven/org.apache.maven.plugins/maven-surefire-plugin@3.5.2|pkg:maven/org.apache.maven.surefire/surefire-api@3.5.2|pkg:maven/org.codehaus.plexus/plexus-utils@4.0.3|pkg:maven/org.example/classified@3.0|pkg:maven/org.example/native@2.0|pkg:maven/org.junit.jupiter/junit-jupiter-api@5.11.0" \
  "$(purls "$TMP/tooling.cdx.json")"
check "tooling-bom: says how many packages" "1" "$(grep -c '^Build tooling: 7 packages' "$TMP/out")"
origin() { python3 -c 'import json,sys; print(next(p["value"] for c in json.load(open(sys.argv[1]))["components"] if c["name"] == sys.argv[2] for p in c.get("properties", []) if p["name"] == "vidocq:pulled-by"))' "$TMP/tooling.cdx.json" "$1"; }
check "tooling-bom: a plugin's dependency is pulled by that plugin" \
  "org.apache.maven.plugins:maven-surefire-plugin:3.5.2" "$(origin plexus-utils)"
check "tooling-bom: a dependency of a module is pulled by its scope" "test scope" "$(origin netty-codec-http)"
check "tooling-bom: one package pulled two ways names both" \
  "test scope, a Maven plugin" "$(origin junit-jupiter-api)"
check "tooling-bom: a plugin itself is a Maven plugin" "a Maven plugin" "$(origin maven-surefire-plugin)"
check "tooling-bom: a CycloneDX document" "CycloneDX" \
  "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["bomFormat"])' "$TMP/tooling.cdx.json")"

# osv <file> <package> <version> <id> <max_severity> <database severity> <fixed or empty>: an OSV-Scanner JSON answer
# with one vulnerability.
osv() {
  python3 - "$@" <<'PY'
import json, sys
path, package, version, vid, score, label, fixed = sys.argv[1:8]
events = [{"introduced": "0"}] + ([{"fixed": fixed}] if fixed else [])
vulnerability = {"id": vid, "aliases": ["CVE-2026-0001"], "database_specific": {"severity": label} if label else {},
                 "affected": [{"package": {"ecosystem": "Maven", "name": package},
                               "ranges": [{"type": "ECOSYSTEM", "events": events}]},
                              {"package": {"ecosystem": "Maven", "name": "other:package"},
                               "ranges": [{"type": "ECOSYSTEM", "events": [{"introduced": "0"}, {"fixed": "9"}]}]}]}
# OSV-Scanner names a Maven package of a CycloneDX SBOM by its artifactId alone; the vulnerability names it in full.
answer = {"results": [{"source": {"path": "x", "type": "sbom"}, "packages": [
    {"package": {"name": package.split(":")[-1], "version": version, "ecosystem": "Maven"},
     "vulnerabilities": [vulnerability], "groups": [{"ids": [vid], "max_severity": score}]}]}]}
json.dump(answer, open(path, "w"))
PY
}
echo '{"results":[]}' > "$TMP/none.json"

verdict() { # verdict <ships answer> <tooling answer or empty> -> exit status; the report in $TMP/report
  local args=(--ships "$1")
  [ -n "${2:-}" ] && args+=(--tooling "$2")
  python3 "$HERE/osv-gate.py" verdict "${args[@]}" > "$TMP/report" 2>&1
  echo $?
}

check "nothing found: passes" "0" "$(verdict "$TMP/none.json" "$TMP/none.json")"
check "... and says so" "1" "$(grep -c 'No known vulnerability' "$TMP/report")"

osv "$TMP/ships-low.json" org.example:shipped 1.0 GHSA-aaaa 2.1 LOW ""
check "what ships: a LOW vulnerability without a fix fails" "1" "$(verdict "$TMP/ships-low.json" "$TMP/none.json")"
check "... the report names it as blocking" "1" "$(grep -c '| blocking | what ships | org.example:shipped | 1.0 | GHSA-aaaa (CVE-2026-0001) | LOW | no fix yet |' "$TMP/report")"
check "... and the log gets an error for it, then the count" "2|1" \
  "$(grep -c '^::error title=Dependency gate::' "$TMP/report")|$(grep -c '^::error title=Dependency gate::1 known vulnerabilities fail the gate, listed above' "$TMP/report")"

osv "$TMP/tool-high-fix.json" io.netty:netty-codec-http 4.1.121.Final GHSA-bbbb 7.5 HIGH 4.1.125.Final
check "build tooling: HIGH with a fix fails" "1" "$(verdict "$TMP/none.json" "$TMP/tool-high-fix.json")"
check "... the fixed version is named" "1" "$(grep -c '| blocking | build tooling | io.netty:netty-codec-http | 4.1.121.Final | GHSA-bbbb (CVE-2026-0001) | HIGH | 4.1.125.Final |' "$TMP/report")"
check "... the log names it, in an error line of its own" "1" \
  "$(grep -c '^::error title=Dependency gate::io.netty:netty-codec-http 4.1.121.Final: GHSA-bbbb (CVE-2026-0001), HIGH, fixed in 4.1.125.Final$' "$TMP/report")"

# With the tooling SBOM, the report and the log say what pulls the package in.
python3 "$HERE/osv-gate.py" verdict --ships "$TMP/none.json" --tooling "$TMP/tool-high-fix.json" \
  --tooling-bom "$TMP/tooling.cdx.json" > "$TMP/report" 2>&1
check "with the tooling SBOM: the table names what pulls the package" "1" \
  "$(grep -c '| blocking | build tooling | io.netty:netty-codec-http | 4.1.121.Final | GHSA-bbbb (CVE-2026-0001) | HIGH | 4.1.125.Final | test scope |' "$TMP/report")"
check "... and so does the error line" "1" \
  "$(grep -c '^::error title=Dependency gate::io.netty:netty-codec-http 4.1.121.Final: GHSA-bbbb (CVE-2026-0001), HIGH, fixed in 4.1.125.Final, pulled by test scope$' "$TMP/report")"

osv "$TMP/tool-critical-fix.json" io.netty:netty-codec-http 4.1.121.Final GHSA-cccc 9.8 "" 4.1.125.Final
check "build tooling: CRITICAL by its CVSS score alone, with a fix, fails" "1" "$(verdict "$TMP/none.json" "$TMP/tool-critical-fix.json")"

osv "$TMP/tool-high-nofix.json" io.netty:netty-codec-http 4.1.121.Final GHSA-dddd 7.5 HIGH ""
check "build tooling: HIGH without a fix is reported only" "0" "$(verdict "$TMP/none.json" "$TMP/tool-high-nofix.json")"
check "... as reported" "1" "$(grep -c '| reported | build tooling | io.netty:netty-codec-http |' "$TMP/report")"
check "... and as a warning" "1" "$(grep -c '^::warning title=Dependency gate::' "$TMP/report")"

osv "$TMP/tool-moderate-fix.json" io.netty:netty-codec-http 4.1.121.Final GHSA-eeee 5.3 MODERATE 4.1.125.Final
check "build tooling: MODERATE with a fix is reported only" "0" "$(verdict "$TMP/none.json" "$TMP/tool-moderate-fix.json")"

osv "$TMP/tool-label-only.json" io.netty:netty-codec-http 4.1.121.Final GHSA-ffff "" HIGH 4.1.125.Final
check "build tooling: HIGH by the database label alone, with a fix, fails" "1" "$(verdict "$TMP/none.json" "$TMP/tool-label-only.json")"

check "no tooling answer: the gate reads what ships alone" "0" "$(verdict "$TMP/none.json")"

echo 'not json' > "$TMP/broken.json"
check "an unreadable answer: exit 2, not a pass" "2" "$(verdict "$TMP/broken.json" "$TMP/none.json")"

if [ "$failures" -gt 0 ]; then
  echo "$failures test(s) failed"
  exit 1
fi
echo "all tests passed"
