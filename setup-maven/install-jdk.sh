#!/usr/bin/env bash
# Installs the latest Temurin JDK <feature> (e.g. 25) in <dest-dir>/<release tag>, from Adoptium's GitHub releases,
# and prints its JAVA_HOME on stdout (everything else goes to stderr).
#
#   install-jdk.sh <feature> <dest-dir>
#
# The fallback of setup-maven when actions/setup-java cannot install Temurin: setup-java asks api.adoptium.net which
# archive to take, and that API can be down while the archives themselves, on GitHub, are served (2026-12-24). The
# archive is the one setup-java would take, and it is extracted only once it matches the SHA-256 that Adoptium
# publishes next to it; a failed or truncated download is tried again rather than handed to tar.
#
#   TEMURIN_DIST_BASE    where the temurin<feature>-binaries releases are, https://github.com/adoptium by default
#   TEMURIN_TAG          the release to take (jdk-25.0.5.1+2); by default the latest one, read from GitHub's
#                        releases/latest redirect, which needs no API token
#   TEMURIN_RETRY_DELAY  seconds to wait after a failed attempt, times its number, 5 by default
set -euo pipefail

[ $# -eq 2 ] || { echo "usage: install-jdk.sh <feature> <dest-dir>" >&2; exit 2; }
feature=$1
dest=$2
# The feature version goes into a URL and a path: digits only (25, not 25.0.5).
[[ $feature =~ ^[0-9]+$ ]] \
  || { echo "install-jdk.sh: not a Java feature version such as 25 (got '$feature')" >&2; exit 2; }

attempts=4
delay=${TEMURIN_RETRY_DELAY:-5}
base=${TEMURIN_DIST_BASE:-https://github.com/adoptium}
repo="$base/temurin$feature-binaries"

fetch() { curl -fsSL --connect-timeout 20 --max-time 600 -o "$2" "$1"; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{print $1}'; }
pause() { if [ "$1" -lt "$attempts" ]; then sleep $((delay * $1)); fi; }

tag=${TEMURIN_TAG:-}
if [ -z "$tag" ]; then
  for ((i = 1; i <= attempts; i++)); do
    if url=$(curl -fsSLI --connect-timeout 20 --max-time 60 -o /dev/null -w '%{url_effective}' "$repo/releases/latest"); then
      tag=${url##*/}
      tag=${tag//%2B/+}
      tag=${tag//%2b/+}
      break
    fi
    echo "attempt $i of $attempts: cannot read $repo/releases/latest" >&2
    pause "$i"
  done
  [ -n "$tag" ] || { echo "install-jdk.sh: cannot find the latest Temurin $feature release ($repo)" >&2; exit 1; }
fi
# jdk-25+36, jdk-25.0.1+8, jdk-25.0.5.1+2: the tag goes into a URL, a path and the archive's name.
[[ $tag =~ ^jdk-$feature(\.[0-9]+)*\+[0-9]+$ ]] \
  || { echo "install-jdk.sh: not a Temurin $feature release tag (got '$tag')" >&2; exit 2; }

case "$(uname -s)" in
  Linux) os=linux ;;
  Darwin) os=mac ;;
  *) echo "install-jdk.sh: no Temurin archive for $(uname -s)" >&2; exit 1 ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) arch=x64 ;;
  aarch64 | arm64) arch=aarch64 ;;
  *) echo "install-jdk.sh: no Temurin archive for $(uname -m)" >&2; exit 1 ;;
esac

version=${tag#jdk-}
name="OpenJDK${feature}U-jdk_${arch}_${os}_hotspot_${version/+/_}.tar.gz"
path_tag=$tag
[[ $base == http* ]] && path_tag=${tag/+/%2B}
url="$repo/releases/download/$path_tag/$name"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

expected=""
for ((i = 1; i <= attempts; i++)); do
  if fetch "$url.sha256.txt" "$tmp/sha256"; then
    expected=$(awk 'NR == 1 { print tolower($1) }' "$tmp/sha256")
    break
  fi
  echo "attempt $i of $attempts: cannot read $url.sha256.txt" >&2
  pause "$i"
done
[ -n "$expected" ] || { echo "install-jdk.sh: cannot read the SHA-256 of $name ($url.sha256.txt)" >&2; exit 1; }
[[ $expected =~ ^[0-9a-f]{64}$ ]] \
  || { echo "install-jdk.sh: $url.sha256.txt is not a SHA-256 (starts with '${expected:0:40}')" >&2; exit 1; }

for ((i = 1; i <= attempts; i++)); do
  if ! fetch "$url" "$tmp/$name"; then
    echo "attempt $i of $attempts: cannot download $url" >&2
  elif [ "$(sha256 "$tmp/$name")" != "$expected" ]; then
    echo "attempt $i of $attempts: the SHA-256 does not match, the download was cut short or altered" >&2
  else
    mkdir -p "$dest"
    tar -xzf "$tmp/$name" -C "$dest"
    home="$dest/$tag"
    [ -d "$home/Contents/Home" ] && home="$home/Contents/Home"
    [ -x "$home/bin/java" ] || { echo "install-jdk.sh: $name holds no $tag/bin/java" >&2; exit 1; }
    echo "Temurin $tag installed in $home (SHA-256 checked, from $repo)" >&2
    echo "$home"
    exit 0
  fi
  pause "$i"
done
echo "install-jdk.sh: no $name matching its SHA-256 after $attempts attempts ($url)" >&2
exit 1
