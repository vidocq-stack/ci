#!/usr/bin/env bash
# Error Prone's findings of the build log, as external issues for the SonarQube analysis (Vidocq/vidocq#269),
# when the build ran a repository's errorprone profile in report mode.
#
# Usage: errorprone.sh <build.log> [severity]
#
# The warnings Error Prone wrote in the log (errorprone-sarif.py) become a SARIF report, minus the modules SonarQube
# does not analyse (normalize-sarif.py), then SonarQube's generic format (sarif-to-generic.py): reliability issues, a
# SARIF import would count each of them as a vulnerability. Their severity is the second argument (input
# errorprone-severity): BLOCKER, HIGH, MEDIUM (the default), LOW or INFO, in any case. A quality gate whose conditions
# count new issues of severity BLOCKER to LOW, as the MQR conditions of SonarQube do, lets INFO issues through: they
# stay visible on the server without failing the gate.
#
# Prints the path of the report on stdout when it holds at least one finding, nothing otherwise; everything else goes
# to stderr.
#
# Exit status: 0 when the log was read (with or without a finding); 2 for an unknown severity; 3 when the log or the
# report could not be read or converted. The analysis goes on without Error Prone's findings in every case.
set -uo pipefail

LOG="${1:?usage: errorprone.sh <build.log> [severity]}"
SEVERITY="${2:-MEDIUM}"
SEVERITY="${SEVERITY^^}"
ROOT="${GITHUB_WORKSPACE:-$PWD}"
WORK="${RUNNER_TEMP:-/tmp}/vidocq-errorprone"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { echo "$*" >&2; }

case "$SEVERITY" in
    BLOCKER|HIGH|MEDIUM|LOW|INFO) ;;
    *) log "::warning::Error Prone: unknown severity '${2:-}' (BLOCKER, HIGH, MEDIUM, LOW or INFO), findings not imported."
       exit 2 ;;
esac

mkdir -p "$WORK"
if ! found=$(python3 "$HERE/errorprone-sarif.py" "$LOG" "$WORK/raw.sarif"); then
    log "::warning::Cannot read the Error Prone findings of the build log."
    exit 3
fi
if [ "$found" -eq 0 ]; then
    exit 0
fi
if ! python3 "$HERE/normalize-sarif.py" "$ROOT" "$WORK/raw.sarif" "$WORK/error-prone.sarif" error-prone > /dev/null \
    || ! kept=$(python3 "$HERE/sarif-to-generic.py" "$WORK/error-prone.sarif" "$WORK/error-prone.json" "$ROOT" \
                error-prone RELIABILITY "$SEVERITY" LOGICAL); then
    log "::warning::Cannot convert the Error Prone report."
    exit 3
fi
log "Error Prone: ${kept} finding(s), severity ${SEVERITY}"
if [ "$kept" -gt 0 ]; then echo "$WORK/error-prone.json"; fi
