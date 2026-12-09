#!/bin/bash
# card-matrix.sh: run the four-outputs-per-card experiments on ONE DeckLink Duo 2 and summarise them.
#
# Usage:
#   scripts/card-matrix.sh STAGEENGINE_BINARY VIDEO_FILE [INDEXES]
#
#   INDEXES  the four DeckLink device indexes of one card (see StageEngine --list-decklink),
#            comma- or space-separated. Default: 4,5,6,7.
#
# Environment:
#   CARD_MATRIX_SECONDS  seconds per case (default 120)
#   CARD_MATRIX_PAUSE    seconds between cases (default 10)
#   CARD_MATRIX_OUT      parent folder for the timestamped log folder (default: current folder)
#
# Every case renders a 3840x2160 canvas laid out as a 2x2 grid of 1920x1080 screens (three outputs use
# the first three screens) with the video covering it, `--depth 6 --realtime --warmup 5`:
#   1. 3 outputs, wrap,  independent   (control, should pass)
#   2. 4 outputs, wrap,  independent   (expected to fail)
#   3. 4 outputs, create, independent
#   4. 4 outputs, alloc, independent
#   5. 4 outputs, wrap,  together
#   6. 4 outputs, alloc, together
#   7. 4 outputs, wrap,  independent, --depth 12
#
# PASS means late=0, dropped=0 and flushed=0 on every output in the final report (counted after warm-up).
# Each case's full log is kept in the log folder, with summary.txt.

set -u

SECONDS_PER_CASE="${CARD_MATRIX_SECONDS:-120}"
PAUSE="${CARD_MATRIX_PAUSE:-10}"
WARMUP=5

die() { echo "card-matrix: $*" >&2; exit 1; }

[ $# -ge 2 ] || die "usage: $0 STAGEENGINE_BINARY VIDEO_FILE [INDEXES, default 4,5,6,7]"
BIN="$1"
VIDEO="$2"
shift 2
INDEX_TEXT="${*:-4,5,6,7}"
INDEX_TEXT="$(echo "$INDEX_TEXT" | tr ',' ' ')"
# shellcheck disable=SC2206
INDEXES=($INDEX_TEXT)

[ -x "$BIN" ] || die "$BIN is not an executable StageEngine binary"
[ -r "$VIDEO" ] && [ -f "$VIDEO" ] || die "cannot read the video $VIDEO (macOS blocks Downloads, Desktop and Documents for tools; copy it elsewhere)"
[ "${#INDEXES[@]}" -eq 4 ] || die "need exactly four DeckLink indexes (one card), got: ${INDEXES[*]}"
for i in "${INDEXES[@]}"; do
    case "$i" in ''|*[!0-9]*) die "bad DeckLink index: $i" ;; esac
done

stage_engine_running() { pgrep -x StageEngine >/dev/null 2>&1; }
stage_engine_running && die "StageEngine is already running (pgrep -x StageEngine). Stop it first: two processes on one card spoil the results."

STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${CARD_MATRIX_OUT:-$PWD}/card-matrix-$STAMP"
mkdir -p "$OUT" || die "cannot create $OUT"

CANVAS="3840x2160"
SCREENS4="0,0,1920,1080;1920,0,1920,1080;0,1080,1920,1080;1920,1080,1920,1080"
SCREENS3="0,0,1920,1080;1920,0,1920,1080;0,1080,1920,1080"
IDX4="${INDEXES[0]},${INDEXES[1]},${INDEXES[2]},${INDEXES[3]}"
IDX3="${INDEXES[0]},${INDEXES[1]},${INDEXES[2]}"

# name|outputs|frames|start|depth
CASES="
1-3out-wrap-independent|3|wrap|independent|6
2-4out-wrap-independent|4|wrap|independent|6
3-4out-create-independent|4|create|independent|6
4-4out-alloc-independent|4|alloc|independent|6
5-4out-wrap-together|4|wrap|together|6
6-4out-alloc-together|4|alloc|together|6
7-4out-wrap-independent-depth12|4|wrap|independent|12
"

CHILD=""
cleanup() {
    if [ -n "$CHILD" ] && kill -0 "$CHILD" 2>/dev/null; then
        kill "$CHILD" 2>/dev/null
        sleep 2
        kill -9 "$CHILD" 2>/dev/null
    fi
    echo
    echo "card-matrix: interrupted; logs so far are in $OUT"
    exit 130
}
trap cleanup INT TERM

# Summarise one log's final report (the block from "output     :" to "render loop:"; progress blocks
# printed by --report-every are not counted). Prints tab-separated:
# result late dropped flushed outputs fps p99ms schedMeanMs schedMaxMs
summarise() {
    awk '
    function val(field,   v) { v = field; sub(/^[a-z0-9]+=/, "", v); sub(/ms$/, "", v); return v + 0 }
    /^output     : / { inReport = 1; sub(/^output     : /, "") }
    inReport && /^render loop:/ {
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^mean=/) loopMean = val($i)
            if ($i ~ /^p99=/) loopP99 = val($i)
        }
        inReport = 0; haveReport = 1; next
    }
    inReport && /card: scheduled=/ {
        outputs++
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^late=/) late += val($i)
            if ($i ~ /^dropped=/) dropped += val($i)
            if ($i ~ /^flushed=/) flushed += val($i)
        }
    }
    inReport && /driver: schedule / {
        inSchedule = 0
        for (i = 1; i <= NF; i++) {
            if ($i == "schedule") { inSchedule = 1; continue }
            if ($i == "wait") inSchedule = 0
            if (inSchedule && $i ~ /^mean=/) { schedSum += val($i); schedN++ }
            if (inSchedule && $i ~ /^max=/) { m = val($i); if (m > schedMax) schedMax = m }
        }
    }
    END {
        if (!haveReport || outputs == 0) { printf "ERROR\t-\t-\t-\t0\t-\t-\t-\t-\n"; exit }
        result = (late == 0 && dropped == 0 && flushed == 0) ? "PASS" : "FAIL"
        fps = loopMean > 0 ? 1000 / loopMean : 0
        schedMean = schedN > 0 ? schedSum / schedN : 0
        printf "%s\t%d\t%d\t%d\t%d\t%.2f\t%.3f\t%.3f\t%.3f\n", result, late, dropped, flushed, outputs, fps, loopP99, schedMean, schedMax
    }' "$1"
}

echo "card-matrix: card indexes ${INDEXES[*]}, ${SECONDS_PER_CASE} s per case (+${WARMUP} s warm-up), ${PAUSE} s between cases"
echo "card-matrix: binary $BIN"
echo "card-matrix: video  $VIDEO"
echo "card-matrix: logs   $OUT"
{
    echo "card-matrix $STAMP"
    echo "binary: $BIN"
    echo "video: $VIDEO"
    echo "indexes: ${INDEXES[*]}"
    echo "seconds per case: $SECONDS_PER_CASE, warm-up: $WARMUP"
    echo "host: $(sw_vers -productVersion 2>/dev/null) $(uname -m)"
    echo "desktop video: $(defaults read /Library/Frameworks/DeckLinkAPI.framework/Resources/Info CFBundleShortVersionString 2>/dev/null || echo unknown)"
} > "$OUT/run-info.txt"

ROWS=""
FIRST=1
for line in $CASES; do
    IFS='|' read -r NAME OUTPUTS FRAMES START DEPTH <<EOF_CASE
$line
EOF_CASE
    if [ "$FIRST" -eq 0 ]; then
        echo "card-matrix: pausing ${PAUSE} s"
        sleep "$PAUSE"
    fi
    FIRST=0
    if stage_engine_running; then
        echo "card-matrix: another StageEngine is running; stopping the matrix before $NAME" >&2
        break
    fi

    if [ "$OUTPUTS" -eq 3 ]; then IDX="$IDX3"; SCREENS="$SCREENS3"; else IDX="$IDX4"; SCREENS="$SCREENS4"; fi
    LOG="$OUT/$NAME.log"
    set -- --canvas "$CANVAS" --decklink "$IDX" --screens "$SCREENS" --video "$VIDEO" \
        --depth "$DEPTH" --realtime --warmup "$WARMUP" --seconds "$SECONDS_PER_CASE" --report-every 30 \
        --decklink-frames "$FRAMES" --decklink-start "$START"
    echo "card-matrix: $NAME: $OUTPUTS outputs ($IDX), frames=$FRAMES start=$START depth=$DEPTH"
    {
        printf 'command:'
        printf ' %q' "$BIN" "$@"
        printf '\n\n'
    } > "$LOG"

    "$BIN" "$@" >> "$LOG" 2>&1 &
    CHILD=$!
    # Watchdog: a case that has not finished 60 s after it should have is killed (logged as ERROR).
    LIMIT=$((SECONDS_PER_CASE + WARMUP + 60))
    WAITED=0
    while kill -0 "$CHILD" 2>/dev/null; do
        sleep 1
        WAITED=$((WAITED + 1))
        if [ "$WAITED" -ge "$LIMIT" ]; then
            echo "card-matrix: $NAME did not finish within $LIMIT s; killing it" | tee -a "$LOG" >&2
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

    ROW="$(summarise "$LOG")"
    if [ "$STATUS" -ne 0 ]; then ROW="$(echo "$ROW" | awk -F'\t' 'BEGIN { OFS = "\t" } { $1 = "ERROR"; print }')"; fi
    echo "card-matrix: $NAME -> $(echo "$ROW" | cut -f1) (exit $STATUS)"
    ROWS="$ROWS$(printf '%s\t%s\t%s\t%s\t%s\t%s' "$NAME" "$OUTPUTS" "$FRAMES" "$START" "$DEPTH" "$ROW")"$'\n'
done

{
    echo
    printf '%-34s %-6s %6s %8s %8s %4s %8s %8s %11s %10s\n' \
        "case" "result" "late" "dropped" "flushed" "outs" "loop fps" "loop p99" "sched mean" "sched max"
    printf '%s\n' "$ROWS" | awk -F'\t' '
    function ms(v) { return v == "-" ? v : v "ms" }
    NF >= 14 {
        printf "%-34s %-6s %6s %8s %8s %4s %8s %8s %11s %10s\n", $1, $6, $7, $8, $9, $10, $11, ms($12), ms($13), ms($14)
    }'
    echo
    echo "PASS = late 0, dropped 0, flushed 0 on every output after warm-up. ERROR = no final report or a non-zero exit."
    echo "loop fps = 1000 / render-loop mean interval. sched = time inside ScheduleVideoFrame (mean of the outputs' means, max of their maxes)."
    echo "Logs: $OUT"
} | tee "$OUT/summary.txt"
