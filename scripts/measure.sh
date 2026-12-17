#!/usr/bin/env bash
# Measures the speed targets with the Release build and prints a table.
# Exit code: 0 all targets met, 1 a median misses its target, 2 the screen could not be measured
# (locked, asleep, window covered), 3 error.
#
# Everything lives in one new directory below $TMPDIR (invented, empty files, own settings for the
# app and the tool). It is removed on exit, also after an error or Ctrl-C. The windows of the tool
# and of the app appear briefly on the screen: frame times cannot be measured without one.
set -euo pipefail
cd "$(dirname "$0")/.."

bash scripts/build.sh
swift build -c release --product finderchen-bench
bench="$(swift build -c release --show-bin-path)/finderchen-bench"

base="$(mktemp -d "${TMPDIR:-/tmp}/finderchen-measure-XXXXXX")"
case "$base" in
    */finderchen-measure-?*) ;;
    *) echo "Unerwarteter Messordner: $base" >&2; exit 3 ;;
esac
cleanup() {
    # Only the directory made above, and only if it still has its name.
    case "${base:-}" in
        */finderchen-measure-?*) [ -d "$base" ] && rm -rf -- "$base" ;;
    esac
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo "Lege Messordner an (700, 10.000 und 100.000 leere Dateien, je zweimal) …"
"$bench" prepare "$base"
"$bench" run "$base" "$(pwd)/build/finderchen.app" "${MEASURE_RUNS:-20}"
