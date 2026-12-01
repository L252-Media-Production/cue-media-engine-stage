#!/bin/bash
# overload-check.sh: run one canvas case with overload handling off, then on, and summarise both.
#
# Usage:
#   scripts/overload-check.sh STAGEENGINE_BINARY                 fake outputs (no hardware)
#   scripts/overload-check.sh STAGEENGINE_BINARY INDEXES         real DeckLink outputs, e.g. 4,5,6,7,0,1
#
# Without INDEXES: 4 fake outputs, the first one slowed down (--fake-slow-factor 1.2
# --fake-slow-outputs 0), which reproduces the Studio overload signature on a laptop.
# With INDEXES: those DeckLink outputs, side by side on a (1920 x N) x 1080 canvas, in the order given
# (the first one paces the loop when it is healthy).
#
# Environment:
#   OVERLOAD_SECONDS      seconds per run (default 30)
#   OVERLOAD_WARMUP       warm-up seconds (default 5)
#   OVERLOAD_SLOW_FACTOR  fake runs: slow factor of the slow output (default 1.2)
#   OVERLOAD_SLOW_OUTPUTS fake runs: which fakes are slow, 0-based (default 0)
#   OVERLOAD_FAKES        fake runs: number of fake outputs (default 4)
#   OVERLOAD_VIDEO        optional video covering the canvas
#   OVERLOAD_OUT          parent folder for the timestamped log folder (default: current folder)
#
# Every run: --depth 6 --realtime --report-every 10. The summary prints, per run, the render loop line,
# every output's status line and the final health line, then a verdict for the "on" run:
#   PASS when the render loop mean is within 0.5% of 16.683 ms and every output that is not overloaded
#   shows late=0 dropped=0. The overloaded output's lateness and recovered frames are listed.

set -u

SECS="${OVERLOAD_SECONDS:-30}"
WARMUP="${OVERLOAD_WARMUP:-5}"
SLOW_FACTOR="${OVERLOAD_SLOW_FACTOR:-1.2}"
SLOW_OUTPUTS="${OVERLOAD_SLOW_OUTPUTS:-0}"
FAKES="${OVERLOAD_FAKES:-4}"

die() { echo "overload-check: $*" >&2; exit 1; }

[ $# -ge 1 ] || die "usage: $0 STAGEENGINE_BINARY [DECKLINK_INDEXES]"
BIN="$1"
INDEX_TEXT="${2:-}"
[ -x "$BIN" ] || die "$BIN is not an executable StageEngine binary"
pgrep -x StageEngine >/dev/null 2>&1 && die "StageEngine is already running (pgrep -x StageEngine). Stop it first."

if [ -n "$INDEX_TEXT" ]; then
    INDEX_TEXT="$(echo "$INDEX_TEXT" | tr ' ' ',')"
    COUNT=$(echo "$INDEX_TEXT" | tr ',' '\n' | grep -c .)
    for i in $(echo "$INDEX_TEXT" | tr ',' ' '); do
        case "$i" in ''|*[!0-9]*) die "bad DeckLink index: $i" ;; esac
    done
    OUTPUT_ARGS="--decklink $INDEX_TEXT"
    LABEL="decklink $INDEX_TEXT"
else
    COUNT="$FAKES"
    OUTPUT_ARGS="--fake-outputs $FAKES --fake-slow-factor $SLOW_FACTOR --fake-slow-outputs $SLOW_OUTPUTS"
    LABEL="$FAKES fake outputs, slow x$SLOW_FACTOR on $SLOW_OUTPUTS"
fi
[ "$COUNT" -ge 1 ] && [ "$COUNT" -le 8 ] || die "need 1 to 8 outputs, got $COUNT"
CANVAS="$((1920 * COUNT))x1080"

if [ -n "${OVERLOAD_VIDEO:-}" ]; then
    [ -r "$OVERLOAD_VIDEO" ] || die "cannot read $OVERLOAD_VIDEO"
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${OVERLOAD_OUT:-$PWD}/overload-check-$STAMP"
mkdir -p "$OUT" || die "cannot create $OUT"
SUMMARY="$OUT/summary.txt"

echo "overload-check: $LABEL, canvas $CANVAS, $SECS s per run, logs in $OUT" | tee "$SUMMARY"

for MODE in off on; do
    LOG="$OUT/handling-$MODE.log"
    echo "--- overload handling $MODE" | tee -a "$SUMMARY"
    # shellcheck disable=SC2086
    if [ -n "${OVERLOAD_VIDEO:-}" ]; then
        "$BIN" --canvas "$CANVAS" $OUTPUT_ARGS --video "$OVERLOAD_VIDEO" --depth 6 --realtime \
            --seconds "$SECS" --warmup "$WARMUP" --report-every 10 --overload-handling "$MODE" > "$LOG" 2>&1
    else
        "$BIN" --canvas "$CANVAS" $OUTPUT_ARGS --depth 6 --realtime \
            --seconds "$SECS" --warmup "$WARMUP" --report-every 10 --overload-handling "$MODE" > "$LOG" 2>&1
    fi
    STATUS=$?
    [ $STATUS -eq 0 ] || echo "  StageEngine exited with $STATUS (see $LOG)" | tee -a "$SUMMARY"

    # Final report: the status block after "output     :" up to "render loop:", then render loop and health.
    awk '/^output     :/{on=1} /^render loop:/{print; on=0} on{print}' "$LOG" | sed 's/^/  /' | tee -a "$SUMMARY"
    grep '^health     :' "$LOG" | tail -1 | sed 's/^/  /' | tee -a "$SUMMARY"
    grep -E '^(overload|pacer):' "$LOG" | head -20 | sed 's/^/  event: /' | tee -a "$SUMMARY"

    if [ "$MODE" = "on" ]; then
        MEAN=$(grep '^render loop:' "$LOG" | tail -1 | sed -n 's/.* mean=\([0-9.]*\)ms.*/\1/p')
        HEALTH=$(grep '^health     :' "$LOG" | tail -1)
        VERDICT=$(echo "$HEALTH" | awk -v mean="${MEAN:-0}" '
            {
                n = split($0, parts, " \\| ")
                bad = 0
                for (i = 1; i <= n; i++) {
                    p = parts[i]
                    if (p !~ /\[[0-9]+\]/) continue
                    if (p ~ / overloaded /) continue
                    if (p !~ / late=0 / || p !~ / dropped=0 /) bad = 1
                }
                loop_ok = (mean >= 16.60 && mean <= 16.77)
                if (loop_ok && !bad) print "PASS"; else print "FAIL"
            }')
        echo "  verdict: $VERDICT (render loop mean ${MEAN:-n/a} ms; outputs not overloaded must be late=0 dropped=0)" | tee -a "$SUMMARY"
    fi
    [ "$MODE" = "off" ] && sleep 3
done

echo "overload-check: summary in $SUMMARY"
