#!/bin/sh
# Checks scripts/release-text.sh in a throwaway Git repository with invented commits and tags. No network, no GitHub.
#
# Usage: sh scripts/test-release-text.sh
set -eu

script="$(cd "$(dirname "$0")" && pwd)/release-text.sh"
base=${TMPDIR:-/tmp}
tmp=$(mktemp -d "${base%/}/release-text.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
failed=0
compare=https://github.com/owner/sample/compare

# Neither the user's Git settings (signing) nor a surrounding repository take part.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=Sample GIT_AUTHOR_EMAIL=sample@example.org
export GIT_COMMITTER_NAME=Sample GIT_COMMITTER_EMAIL=sample@example.org
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GITHUB_SERVER_URL

git init -q "$tmp/repo"
cd "$tmp/repo"

# Each commit one second after the one before: the order in the text depends on the date.
time=1767222000
tick() {
    time=$((time + 1))
    export GIT_AUTHOR_DATE="$time +0000" GIT_COMMITTER_DATE="$time +0000"
}
commit() {
    tick
    git commit -q --allow-empty -m "$1"
}

commit "feat: very first state"
git tag v0.1.0
commit "feat: one"
commit "fix: two"
commit "docs: three"
main=$(git symbolic-ref --short HEAD)
git checkout -q -b side
commit "feat!: four"
git checkout -q "$main"
tick
git merge -q --no-ff -m "feat: a merge does not count" side
commit "feat(orders): five"
commit "feature without a type"
commit "refactor: feat: nothing new"
git tag v0.9.0
commit "fix: six „quoted“ #15 & more"
git tag v0.10.0
git tag v0.10.1
# Not a version tag, must never count as the previous version.
git tag v0.10.1-sample
# A version on a branch that was never merged is not a previous version either.
git checkout -q -b aside
commit "feat: aside"
git tag v0.10.2
git checkout -q "$main"
commit "feat: seven"
git tag v0.11.0

result() {
    if [ "$2" = yes ]; then
        echo "ok   $1"
    else
        echo "FAIL $1" >&2
        failed=1
    fi
}

# text <description> <tag> [versions with a release]: the whole text must equal standard input.
text() {
    what=$1
    version=$2
    shift 2
    cat >"$tmp/expected"
    if [ "$#" -gt 0 ]; then
        : >"$tmp/releases"
        for release in $1; do echo "$release" >>"$tmp/releases"; done
        set -- "$tmp/releases"
    fi
    good=yes
    GITHUB_REPOSITORY=owner/sample sh "$script" "$version" "$@" >"$tmp/actual" 2>"$tmp/message" || good=no
    [ ! -s "$tmp/message" ] || good=no
    diff "$tmp/expected" "$tmp/actual" >&2 || good=no
    [ "$good" = yes ] || cat "$tmp/message" >&2
    result "$what" "$good"
}

# fails <description> <GITHUB_REPOSITORY> <word of the message> [arguments]: exit 1, message names the word, no text.
fails() {
    what=$1
    repo=$2
    word=$3
    shift 3
    code=0
    GITHUB_REPOSITORY=$repo sh "$script" "$@" >"$tmp/actual" 2>"$tmp/message" || code=$?
    good=yes
    [ "$code" -eq 1 ] || good=no
    [ ! -s "$tmp/actual" ] || good=no
    grep -qF "$word" "$tmp/message" || good=no
    [ "$good" = yes ] || { echo "Exit $code:" >&2; cat "$tmp/message" >&2; }
    result "$what" "$good"
}

text "first version: no list, no comparison" v0.1.0 <<END
First version.
END

text "New and Fixed, oldest first, without merges and other types" v0.9.0 <<END
### New

- one
- four
- five

### Fixed

- two

[All changes]($compare/v0.1.0...v0.9.0)
END

text "only Fixed; v0.10.0 follows v0.9.0; the subject stays as it is" v0.10.0 <<END
### Fixed

- six „quoted“ #15 & more

[All changes]($compare/v0.9.0...v0.10.0)
END

text "two versions on one commit: nothing new" v0.10.1 <<END
Internal changes only.

[All changes]($compare/v0.10.0...v0.10.1)
END

text "only New; other tags are no previous version" v0.11.0 <<END
### New

- seven

[All changes]($compare/v0.10.1...v0.11.0)
END

text "previous versions without a release: their changes are included" v0.11.0 "v0.11.0 v0.9.0 v0.1.0" <<END
### New

- seven

### Fixed

- six „quoted“ #15 & more

[All changes]($compare/v0.9.0...v0.11.0)
END

text "no release at all yet: from the previous version" v0.11.0 "" <<END
### New

- seven

[All changes]($compare/v0.10.1...v0.11.0)
END

fails "unknown tag" owner/sample v9.9.9 v9.9.9
fails "wrong form" owner/sample v1.2.3 0.9.0
fails "tag with a suffix" owner/sample v1.2.3 v0.10.1-sample
fails "without a tag" owner/sample v1.2.3
fails "without GITHUB_REPOSITORY" "" GITHUB_REPOSITORY v0.9.0

if [ "$failed" -ne 0 ]; then
    echo "Release text test: FAILED" >&2
    exit 1
fi
echo "Release text test: all checks passed"
