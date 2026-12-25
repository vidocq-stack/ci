#!/usr/bin/env bash
# Picks the newest JDK <feature> (e.g. 25) that runs, among the JDKs under the given folders, and prints its
# JAVA_HOME on stdout (everything else goes to stderr).
#
#   cached-jdk.sh <feature> <dir>...
#
# The last resort of setup-maven, when neither setup-java nor install-jdk.sh could install Temurin (Adoptium's API
# and GitHub both down): the folders are those the JDK cache restored, setup-java's tool cache
# (Java_Temurin-Hotspot_jdk/<version>/<arch>[/Contents/Home]) and install-jdk.sh's (<tag>[/Contents/Home]). A JDK is
# taken only when its bin/java answers `java -version` with the feature version asked: a cache cut short or of
# another version is passed over.
set -euo pipefail

[ $# -ge 2 ] || { echo "usage: cached-jdk.sh <feature> <dir>..." >&2; exit 2; }
feature=$1
shift
[[ $feature =~ ^[0-9]+$ ]] \
  || { echo "cached-jdk.sh: not a Java feature version such as 25 (got '$feature')" >&2; exit 2; }

best_home=""
best_version=""
for dir in "$@"; do
  [ -d "$dir" ] || continue
  while IFS= read -r java; do
    home=${java%/bin/java}
    if ! out=$("$java" -version 2>&1); then
      echo "cached-jdk.sh: $home does not run, passed over" >&2
      continue
    fi
    # openjdk version "25.0.1" 2025-10-21 LTS, openjdk version "25" 2025-09-16
    version=$(printf '%s\n' "$out" | sed -n '1s/^.* version "\([0-9][0-9.]*\)[^"]*".*$/\1/p')
    if [ "${version%%.*}" != "$feature" ]; then
      echo "cached-jdk.sh: $home is Java '${version:-unknown}', not $feature, passed over" >&2
      continue
    fi
    if [ -z "$best_version" ] \
        || [ "$(printf '%s\n%s\n' "$best_version" "$version" | sort -V | tail -n 1)" != "$best_version" ]; then
      best_home=$home
      best_version=$version
    fi
  done < <(find "$dir" -maxdepth 6 -path '*/bin/java' \( -type f -o -type l \) 2>/dev/null | sort)
done

[ -n "$best_home" ] || { echo "cached-jdk.sh: no JDK $feature that runs under $*" >&2; exit 1; }
echo "Java $best_version found in $best_home" >&2
echo "$best_home"
