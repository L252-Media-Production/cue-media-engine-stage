#!/bin/bash
# bare-matrix.sh: run the compositor-free DeckLink output experiments (StageEngine --bare-outputs) on ONE
# Duo 2 and summarise them. These are card/driver numbers, not engine numbers.
#
# Usage:
#   scripts/bare-matrix.sh STAGEENGINE_BINARY [INDEXES]
#
#   INDEXES  the four DeckLink device indexes of one card (see StageEngine --list-decklink),
#            comma- or space-separated. Default: 4,5,6,7.
#
# Environment:
#   BARE_MATRIX_SECONDS  seconds per case (default 90)
#   BARE_MATRIX_PAUSE    seconds between cases (default 10)
#   BARE_MATRIX_OUT      parent folder for the timestamped log folder (default: current folder)
#
# Cases (--depth 6 --warmup 5):
#   1. 3 outputs, callbacks, 2vuy, 59.94   (control, expected PASS)
#   2. 4 outputs, callbacks, 2vuy, 59.94
#   3. 4 outputs, callbacks, v210, 59.94
#   4. 4 outputs, leader,    2vuy, 59.94
#   5. 4 outputs, leader,    v210, 59.94
#   6. 4 outputs, callbacks, 2vuy, 29.97
#   7. 4 outputs, callbacks, 2vuy, 30
#
# Result per case: the binary's own "bare: PASS" / "bare: FAIL" (late, dropped and flushed all 0 on every
# output after warm-up, and frames completed), SKIP when the card does not support the mode or format,
# ERROR when the run exits non-zero or prints no final report.

set -u

SECONDS_PER_CASE="${BARE_MATRIX_SECONDS:-90}"
PAUSE="${BARE_MATRIX_PAUSE:-10}"
WARMUP=5
DEPTH=6

die() { echo "bare-matrix: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: $0 STAGEENGINE_BINARY [INDEXES, default 4,5,6,7]"
BIN="$1"
shift
INDEX_TEXT="${*:-4,5,6,7}"
INDEX_TEXT="$(echo "$INDEX_TEXT" | tr ',' ' ')"
# shellcheck disable=SC2206
INDEXES=($INDEX_TEXT)

[ -x "$BIN" ] || die "$BIN is not an executable StageEngine binary"
[ "${#INDEXES[@]}" -eq 4 ] || die "need exactly four DeckLink indexes (one card), got: ${INDEXES[*]}"
for i in "${INDEXES[@]}"; do
    case "$i" in ''|*[!0-9]*) die "bad DeckLink index: $i" ;; esac
done

stage_engine_running() { pgrep -x StageEngine >/dev/null 2>&1; }
stage_engine_running && die "StageEngine is already running (pgrep -x StageEngine). Stop it first: two processes on one card spoil the results."

STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${BARE_MATRIX_OUT:-$PWD}/bare-matrix-$STAMP"
mkdir -p "$OUT" || die "cannot create $OUT"

IDX4="${INDEXES[0]},${INDEXES[1]},${INDEXES[2]},${INDEXES[3]}"
IDX3="${INDEXES[0]},${INDEXES[1]},${INDEXES[2]}"

# name|outputs|drive|format|rate
CASES="
1-3out-callbacks-2vuy-5994|3|callbacks|2vuy|5994
2-4out-callbacks-2vuy-5994|4|callbacks|2vuy|5994
3-4out-callbacks-v210-5994|4|callbacks|v210|5994
4-4out-leader-2vuy-5994|4|leader|2vuy|5994
5-4out-leader-v210-5994|4|leader|v210|5994
6-4out-callbacks-2vuy-2997|4|callbacks|2vuy|2997
7-4out-callbacks-2vuy-30|4|callbacks|2vuy|30
"

CHILD=""
cleanup() {
    if [ -n "$CHILD" ] && kill -0 "$CHILD" 2>/dev/null; then
        kill "$CHILD" 2>/dev/null
        sleep 2
        kill -9 "$CHILD" 2>/dev/null
    fi
    echo
    echo "bare-matrix: interrupted; logs so far are in $OUT"
    exit 130
}
trap cleanup INT TERM

# Summarise one log. Only the final report block counts (from "final report" to the "bare: PASS|FAIL"
# line; --report-every progress blocks are ignored). Prints tab-separated:
# result late dropped flushed outputs lowestFps maxSpreadMs
summarise() {
    awk -v status="$2" '
    function val(field,   v) { v = field; sub(/^[a-zA-Z0-9]+=/, "", v); sub(/(ms|fps)$/, "", v); return v }
    /^SKIP:/ { skip = 1 }
    /^bare output test \(no compositor\): final report/ { inReport = 1; next }
    inReport && /^bare: (PASS|FAIL)$/ { verdict = $2; inReport = 0; next }
    inReport && / bare: scheduled=/ {
        outputs++
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^late=/) late += val($i)
            if ($i ~ /^dropped=/) dropped += val($i)
            if ($i ~ /^flushed=/) flushed += val($i)
            if ($i ~ /^rate=/) { r = val($i) + 0; if (!haveRate || r < lowRate) { lowRate = r; haveRate = 1 } }
            if ($i ~ /^spread=/ && $i != "spread=n/a") { s = val($i) + 0; if (!haveSpread || s > maxSpread) { maxSpread = s; haveSpread = 1 } }
        }
    }
    END {
        if (skip) { printf "SKIP\t-\t-\t-\t0\t-\t-\n"; exit }
        if (status != 0 || verdict == "" || outputs == 0) { printf "ERROR\t-\t-\t-\t%d\t-\t-\n", outputs; exit }
        printf "%s\t%d\t%d\t%d\t%d\t%s\t%s\n", verdict, late, dropped, flushed, outputs,
            haveRate ? sprintf("%.3f", lowRate) : "-", haveSpread ? sprintf("%.3f", maxSpread) : "-"
    }' "$1"
}

echo "bare-matrix: card indexes ${INDEXES[*]}, ${SECONDS_PER_CASE} s per case (+${WARMUP} s warm-up), ${PAUSE} s between cases"
echo "bare-matrix: binary $BIN"
echo "bare-matrix: logs   $OUT"
{
    echo "bare-matrix $STAMP (compositor-free card test, not engine numbers)"
    echo "binary: $BIN"
    echo "indexes: ${INDEXES[*]}"
    echo "seconds per case: $SECONDS_PER_CASE, warm-up: $WARMUP, depth: $DEPTH"
    echo "host: $(sw_vers -productVersion 2>/dev/null) $(uname -m)"
    echo "desktop video: $(defaults read /Library/Frameworks/DeckLinkAPI.framework/Resources/Info CFBundleShortVersionString 2>/dev/null || echo unknown)"
} > "$OUT/run-info.txt"

ROWS=""
FIRST=1
for line in $CASES; do
    IFS='|' read -r NAME OUTPUTS DRIVE FORMAT RATE <<EOF_CASE
$line
EOF_CASE
    if [ "$FIRST" -eq 0 ]; then
        echo "bare-matrix: pausing ${PAUSE} s"
        sleep "$PAUSE"
    fi
    FIRST=0
    if stage_engine_running; then
        echo "bare-matrix: another StageEngine is running; stopping the matrix before $NAME" >&2
        break
    fi

    if [ "$OUTPUTS" -eq 3 ]; then IDX="$IDX3"; else IDX="$IDX4"; fi
    LOG="$OUT/$NAME.log"
    set -- --bare-outputs "$IDX" --bare-drive "$DRIVE" --bare-format "$FORMAT" --bare-rate "$RATE" \
        --depth "$DEPTH" --warmup "$WARMUP" --seconds "$SECONDS_PER_CASE" --report-every 30
    echo "bare-matrix: $NAME: $OUTPUTS outputs ($IDX), drive=$DRIVE format=$FORMAT rate=$RATE"
    {
        printf 'command:'
        printf ' %q' "$BIN" "$@"
        printf '\n\n'
    } > "$LOG"

    "$BIN" "$@" >> "$LOG" 2>&1 &
    CHILD=$!
    # Watchdog: a case still running 60 s after it should have finished is killed (logged as ERROR).
    LIMIT=$((SECONDS_PER_CASE + WARMUP + 60))
    WAITED=0
    while kill -0 "$CHILD" 2>/dev/null; do
        sleep 1
        WAITED=$((WAITED + 1))
        if [ "$WAITED" -ge "$LIMIT" ]; then
            echo "bare-matrix: $NAME did not finish within $LIMIT s; killing it" | tee -a "$LOG" >&2
            kill "$CHILD" 2>/dev/null
            sleep 2
            kill -9 "$CHILD" 2>/dev/null
            break
        fi
    done
    wait "$CHILD" 2>/dev/null
    STATUS=$?
    CHILD=""
    echo "exit status: $STATUS" >> "$LOG"

    ROW="$(summarise "$LOG" "$STATUS")"
    echo "bare-matrix: $NAME -> $(echo "$ROW" | cut -f1) (exit $STATUS)"
    ROWS="$ROWS$(printf '%s\t%s' "$NAME" "$ROW")"$'\n'
done

{
    echo
    printf '%-28s %-6s %7s %8s %8s %4s %14s %15s\n' \
        "case" "result" "late" "dropped" "flushed" "outs" "lowest fps" "lateness spread"
    printf '%s\n' "$ROWS" | awk -F'\t' '
    function ms(v) { return v == "-" ? v : v "ms" }
    NF >= 8 {
        printf "%-28s %-6s %7s %8s %8s %4s %14s %15s\n", $1, $2, $3, $4, $5, $6, $7, ms($8)
    }'
    echo
    echo "PASS = late 0, dropped 0, flushed 0 on every output after warm-up (and frames completed). SKIP = the card"
    echo "does not support that mode/format. ERROR = non-zero exit or no final report."
    echo "lowest fps = slowest output's completion rate. lateness spread = largest (max - min) completion lateness of any output."
    echo "Logs: $OUT"
} | tee "$OUT/summary.txt"
