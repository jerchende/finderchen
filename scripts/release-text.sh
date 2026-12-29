#!/bin/sh
# Prints the text of a GitHub release: the commits since the previous version, feat as "New", fix as "Fixed",
# everything else is left out. Only reads Git (needs the whole history with tags), changes nothing.
#
# Usage: GITHUB_REPOSITORY=<owner>/<name> sh scripts/release-text.sh v1.2.3 [file]
# file: the versions that have a release, one per line. The text then starts at the latest of them, so the changes of a
# version that never got a release show up in the next one. Without it the text starts at the previous version.
set -eu

version=${1:-}
printf '%s\n' "$version" | grep -Eqx 'v[0-9]+\.[0-9]+\.[0-9]+' \
    || { echo "The version must look like v1.2.3" >&2; exit 1; }
[ -n "${GITHUB_REPOSITORY:-}" ] || { echo "GITHUB_REPOSITORY is missing (<owner>/<name>)" >&2; exit 1; }
git rev-parse -q --verify "refs/tags/$version^{commit}" >/dev/null || { echo "There is no tag $version" >&2; exit 1; }

# The smaller versions contained in this one, largest first.
earlier=$(git tag --merged "refs/tags/$version" --sort=-v:refname \
    | awk -v version="$version" '!/^v[0-9]+\.[0-9]+\.[0-9]+$/ { next } seen { print } $0 == version { seen = 1 }')
if [ -z "$earlier" ]; then
    echo "First version."
    exit 0
fi
released=
[ -z "${2:-}" ] || released=$(printf '%s\n' "$earlier" | grep -Fxf "$2" || true)
previous=$(printf '%s\n' "${released:-$earlier}" | sed -n 1p)

subjects=$(git log --reverse --no-merges --format=%s "refs/tags/$previous..refs/tags/$version")

# section <heading> <type>: the subjects of this type as a list, otherwise nothing.
section() {
    list=$(printf '%s\n' "$subjects" | sed -nE "s/^$2(\([^)]*\))?!?: */- /p")
    [ -z "$list" ] || printf '### %s\n\n%s\n\n' "$1" "$list"
}

text=$(section New feat; section Fixed fix)
printf '%s\n\n[All changes](%s/%s/compare/%s...%s)\n' "${text:-Internal changes only.}" \
    "${GITHUB_SERVER_URL:-https://github.com}" "$GITHUB_REPOSITORY" "$previous" "$version"
