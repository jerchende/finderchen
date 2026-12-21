#!/usr/bin/env bash
# Measures the speed targets with the Release build and prints a table.
# Exit code: 0 all targets met, 1 a median misses its target, 2 the screen could not be measured
# (locked, asleep, window covered), 3 error (also a failed build).
#
# TMPDIR must be set (it always is in a normal session). Everything lives in one new directory
# below it (invented, empty files, own settings for the app and the tool). The directory is removed
# on exit, also after an error, Ctrl-C or TERM. The windows of the tool and of the app appear briefly
# on the screen: frame times cannot be measured without one. The search tree (100,000 files in 1,111
# folders) and the 10,000 small files for packing are made once, before the measuring, and are not timed.
set -uo pipefail
cd "$(dirname "$0")/.."

if [ -z "${TMPDIR:-}" ]; then
    echo "TMPDIR ist nicht gesetzt; die Messung legt ihre Ordner nur dort an." >&2
    exit 3
fi

bash scripts/build.sh || { echo "Build der App fehlgeschlagen." >&2; exit 3; }
swift build -c release --product finderchen-bench || { echo "Build des Messwerkzeugs fehlgeschlagen." >&2; exit 3; }
bench="$(swift build -c release --show-bin-path)/finderchen-bench" || exit 3

base="$(mktemp -d "${TMPDIR%/}/finderchen-measure-XXXXXX")" || exit 3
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
tool=""
# Ctrl-C or TERM: end the tool first (it stops the app it started), then leave.
forward() {
    if [ -n "$tool" ]; then
        kill -TERM "$tool" 2>/dev/null
        wait "$tool" 2>/dev/null
    fi
    exit "$1"
}
trap cleanup EXIT
trap 'forward 130' INT
trap 'forward 143' TERM

# Runs the tool in the background and waits, so that a signal reaches this script at once.
run_tool() {
    "$bench" "$@" &
    tool=$!
    local status=0
    wait "$tool" || status=$?
    tool=""
    return "$status"
}

echo "Lege Messordner an (700, 10.000 und 100.000 leere Dateien, je zweimal, ein Ordner mit 10.000 Dateien zum Umbenennen, ein Suchbaum mit 100.000 Dateien in 1.111 Ordnern, 10.000 kleine Dateien zum Packen) …"
echo "Das dauert etwas, und es zählt nicht zur Messung."
run_tool prepare "$base" || { echo "Vorbereiten fehlgeschlagen." >&2; exit 3; }
status=0
run_tool run "$base" "$(pwd)/build/finderchen.app" "${MEASURE_RUNS:-20}" || status=$?
case "$status" in
    0|1|2) exit "$status" ;;
    *) echo "Das Messwerkzeug endete mit Fehler ($status)." >&2; exit 3 ;;
esac
