#!/bin/bash
# overload-check.sh: run one canvas case with overload handling off, then on, and judge both.
#
# Usage:
#   scripts/overload-check.sh STAGEENGINE_BINARY                 fake outputs (no hardware)
#   scripts/overload-check.sh STAGEENGINE_BINARY INDEXES         real DeckLink outputs, e.g. 0,1,2,3,6,7 (healthy) or 4,5,6,7,0,1 (overload)
#   scripts/overload-check.sh --judge OFF_LOG ON_LOG             judge two existing logs, run nothing
#
# Without INDEXES: OVERLOAD_FAKES fake outputs (default 4); with OVERLOAD_SLOW_FACTOR != 1 (default 1.2) the
# fakes in OVERLOAD_SLOW_OUTPUTS (default 0) are slowed down, which reproduces the Studio overload signature
# on a laptop. With INDEXES: those DeckLink outputs, side by side on a (1920 x N) x 1080 canvas, in the order
# given (the first one paces the loop when it is healthy).
#
# Environment:
#   OVERLOAD_EXPECT       healthy | overload: what the case should show (default: overload for fake runs with
#                         a slow output, healthy otherwise, including every real-DeckLink run and --judge)
#   OVERLOAD_SECONDS      seconds per run (default 30)
#   OVERLOAD_WARMUP       warm-up seconds (default 5)
#   OVERLOAD_SLOW_FACTOR  fake runs: slow factor of the slow output (default 1.2; 1 = no slow output)
#   OVERLOAD_SLOW_OUTPUTS fake runs: which fakes are slow, 0-based (default 0; empty = no slow output)
#   OVERLOAD_FAKES        fake runs: number of fake outputs (default 4)
#   OVERLOAD_FRAME_RATE   5994 | 2997 | 30: passed to StageEngine as --frame-rate (default: not passed, 5994)
#   OVERLOAD_VIDEO        optional video covering the canvas
#   OVERLOAD_OUT          parent folder for the timestamped log folder (default: current folder)
#
# Every run: --depth 6 --realtime --report-every 10. The summary prints, per run, the render loop line,
# every output's status line, the final health line and the overload/pacer/health events, then a verdict
# for each run. "Marked overloaded" means the final health line shows `overloaded` or any `health: ... ->
# overloaded` event appears (warm-up included); "recovery" means any `overload: ... recovered` event or a
# non-zero recovered=/recoveries= on the final health line; "left the cards" means any
# `pacer: ... -> the software clock` event. Loop at rate = render loop mean within 0.5% of the `target=` on the
# render loop line (16.683 ms at 59.94, 33.367 at 29.97, 33.333 at 30; 16.683 if the line has no target).
#
#   expect healthy, off run: FAIL if any output is marked overloaded, any output has late or dropped
#                            frames, or the loop is not at rate.
#   expect healthy, on run:  FAIL as for off, and also on any recovery, if the pacer ever left the cards,
#                            if softwarePacedFrames or pacerTimeouts is more than 1% of the frames, or if
#                            any pacer hand-over / passed-over event appears. The summary prints frames,
#                            softwarePacedFrames, pacerTimeouts and the hand-over count. A healthy rig must
#                            show recovered=0 and a loop paced by the cards here before the overload case
#                            is trusted.
#   expect overload, off:    not judged (shows the unhandled overload for comparison).
#   expect overload, on:     PASS when at least one output is marked overloaded, the loop is at rate, and
#                            every output not overloaded shows late=0 dropped=0.

set -u

SECS="${OVERLOAD_SECONDS:-30}"
WARMUP="${OVERLOAD_WARMUP:-5}"
SLOW_FACTOR="${OVERLOAD_SLOW_FACTOR:-1.2}"
SLOW_OUTPUTS="${OVERLOAD_SLOW_OUTPUTS-0}"
FAKES="${OVERLOAD_FAKES:-4}"

die() { echo "overload-check: $*" >&2; exit 1; }

# judge MODE EXPECT LOG: print "PASS ..." / "FAIL ..." / "NOT JUDGED ..." for one run's log.
judge() {
    local mode="$1" expect="$2" log="$3"
    [ -r "$log" ] || { echo "FAIL (cannot read $log)"; return; }
    local mean health events
    mean=$(grep '^render loop:' "$log" | tail -1 | sed -n 's/.* mean=\([0-9.]*\)ms.*/\1/p')
    local target
    target=$(grep '^render loop:' "$log" | tail -1 | sed -n 's/.* target=\([0-9.]*\)ms.*/\1/p')
    health=$(grep '^health     :' "$log" | tail -1)
    # Counts of events over the whole log (warm-up included: counters are reset after warm-up, events are not).
    local flagged recovered_events software
    flagged=$(grep -cE '^health: .* -> overloaded' "$log")
    recovered_events=$(grep -cE '^overload: .* recovered \(' "$log")
    software=$(grep -cE '^pacer: .*-> the software clock' "$log")
    # Pacing on a healthy rig: frames rendered, and the hand-over events (a pacer change, or an output
    # passed over for finishing no frame).
    local frames handovers
    frames=$(grep '^render loop:' "$log" | tail -1 | sed -n 's/^render loop: frames=\([0-9]*\).*/\1/p')
    handovers=$(grep -cE '^pacer: .*(->|passed over)' "$log")
    [ "$expect" = overload ] && [ "$mode" = off ] && { echo "NOT JUDGED (expect overload: the off run is for comparison)"; return; }
    echo "$health" | awk -v mean="${mean:-0}" -v target="${target:-16.683}" -v mode="$mode" -v expect="$expect" \
        -v flagged="$flagged" -v recev="$recovered_events" -v software="$software" \
        -v frames="${frames:-0}" -v handovers="$handovers" '
        function val(field,   v) { v = field; sub(/^[^=]*=/, "", v); return v + 0 }
        {
            n = split($0, parts, " \\| ")
            outs = 0; over = 0; dirty = 0; rec = 0; timeouts = -1; swframes = -1
            for (i = 1; i <= n; i++) {
                p = parts[i]
                m = split(p, f, " ")
                for (j = 1; j <= m; j++) {
                    if (f[j] ~ /^pacerTimeouts=/) timeouts = val(f[j])
                    if (f[j] ~ /^softwarePacedFrames=/) swframes = val(f[j])
                }
                if (p !~ /\[[0-9]+\]/) continue
                outs++
                isOver = (p ~ / overloaded /)
                if (isOver) over++
                m = split(p, f, " ")
                for (j = 1; j <= m; j++) {
                    if (f[j] ~ /^(late|dropped)=/ && val(f[j]) > 0 && (expect == "healthy" || !isOver)) dirty++
                    if (f[j] ~ /^(recovered|recoveries)=/ && val(f[j]) > 0) rec++
                }
            }
        }
        END {
            loop_ok = (mean >= target * 0.995 && mean <= target * 1.005)
            why = ""
            pacing = ""
            if (mode == "on" && timeouts >= 0) pacing = sprintf(", frames=%d softwarePacedFrames=%d pacerTimeouts=%d hand-overs=%d", frames, swframes, timeouts, handovers)
            if (outs == 0) why = why " no final health line;"
            if (!loop_ok) why = why sprintf(" render loop mean %s ms not at rate;", mean)
            if (expect == "healthy") {
                if (over > 0 || flagged > 0) why = why sprintf(" %d output(s) overloaded at the end, %d overloaded event(s);", over, flagged)
                if (dirty > 0) why = why sprintf(" %d late/dropped count(s) above 0;", dirty)
                if (mode == "on" && (rec > 0 || recev > 0)) why = why sprintf(" recoveries (%d recovery event(s), %d non-zero recovered/recoveries field(s));", recev, rec)
                if (mode == "on" && software > 0) why = why sprintf(" pacer left the cards %d time(s) (software clock);", software)
                if (mode == "on") {
                    if (frames <= 0) why = why " no frame count on the render loop line;"
                    if (timeouts < 0 || swframes < 0) why = why " no pacerTimeouts/softwarePacedFrames on the health line;"
                    else {
                        if (swframes * 100 > frames) why = why sprintf(" %d of %d frames were paced by the software clock, not the cards (limit 1%%);", swframes, frames)
                        if (timeouts * 100 > frames) why = why sprintf(" %d pacer timeouts in %d frames (limit 1%%);", timeouts, frames)
                    }
                    if (handovers > 0) why = why sprintf(" %d pacer hand-over event(s) on a healthy rig;", handovers)
                }
            } else {
                if (over == 0 && flagged == 0) why = why " no output was marked overloaded;"
                if (dirty > 0) why = why sprintf(" %d late/dropped count(s) above 0 on outputs not overloaded;", dirty)
            }
            if (why == "") {
                if (expect == "healthy") print "PASS (expect healthy: none overloaded, late=0 dropped=0" (mode == "on" ? ", recovered=0, pacer stayed on the cards" : "") ", loop mean " mean " ms" pacing ")"
                else print "PASS (expect overload: " (over > 0 ? over : flagged) " output(s) overloaded, others clean, loop mean " mean " ms)"
            } else {
                sub(/;$/, "", why)
                print "FAIL (expect " expect ":" why pacing ")"
            }
        }'
}

if [ "${1:-}" = "--judge" ]; then
    [ $# -eq 3 ] || die "usage: $0 --judge OFF_LOG ON_LOG"
    EXPECT="${OVERLOAD_EXPECT:-healthy}"
    case "$EXPECT" in healthy|overload) ;; *) die "OVERLOAD_EXPECT must be healthy or overload" ;; esac
    echo "off: $(judge off "$EXPECT" "$2")"
    echo "on:  $(judge on "$EXPECT" "$3")"
    exit 0
fi

[ $# -ge 1 ] || die "usage: $0 STAGEENGINE_BINARY [DECKLINK_INDEXES] | $0 --judge OFF_LOG ON_LOG"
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
    DEFAULT_EXPECT=healthy
else
    COUNT="$FAKES"
    if [ -n "$SLOW_OUTPUTS" ] && [ "$SLOW_FACTOR" != 1 ] && [ "$SLOW_FACTOR" != 1.0 ]; then
        OUTPUT_ARGS="--fake-outputs $FAKES --fake-slow-factor $SLOW_FACTOR --fake-slow-outputs $SLOW_OUTPUTS"
        LABEL="$FAKES fake outputs, slow x$SLOW_FACTOR on $SLOW_OUTPUTS"
        DEFAULT_EXPECT=overload
    else
        OUTPUT_ARGS="--fake-outputs $FAKES"
        LABEL="$FAKES fake outputs, none slow"
        DEFAULT_EXPECT=healthy
    fi
fi
EXPECT="${OVERLOAD_EXPECT:-$DEFAULT_EXPECT}"
case "$EXPECT" in healthy|overload) ;; *) die "OVERLOAD_EXPECT must be healthy or overload" ;; esac
[ "$COUNT" -ge 1 ] && [ "$COUNT" -le 8 ] || die "need 1 to 8 outputs, got $COUNT"
CANVAS="$((1920 * COUNT))x1080"
RATE_ARGS=""
if [ -n "${OVERLOAD_FRAME_RATE:-}" ]; then
    case "$OVERLOAD_FRAME_RATE" in 5994|2997|30) ;; *) die "OVERLOAD_FRAME_RATE must be 5994, 2997 or 30" ;; esac
    RATE_ARGS="--frame-rate $OVERLOAD_FRAME_RATE"
    LABEL="$LABEL, --frame-rate $OVERLOAD_FRAME_RATE"
fi

if [ -n "${OVERLOAD_VIDEO:-}" ]; then
    [ -r "$OVERLOAD_VIDEO" ] || die "cannot read $OVERLOAD_VIDEO"
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
OUT="${OVERLOAD_OUT:-$PWD}/overload-check-$STAMP"
mkdir -p "$OUT" || die "cannot create $OUT"
SUMMARY="$OUT/summary.txt"

echo "overload-check: $LABEL, canvas $CANVAS, $SECS s per run, expect $EXPECT, logs in $OUT" | tee "$SUMMARY"

for MODE in off on; do
    LOG="$OUT/handling-$MODE.log"
    echo "--- overload handling $MODE" | tee -a "$SUMMARY"
    # shellcheck disable=SC2086
    if [ -n "${OVERLOAD_VIDEO:-}" ]; then
        "$BIN" --canvas "$CANVAS" $OUTPUT_ARGS $RATE_ARGS --video "$OVERLOAD_VIDEO" --depth 6 --realtime \
            --seconds "$SECS" --warmup "$WARMUP" --report-every 10 --overload-handling "$MODE" > "$LOG" 2>&1
    else
        "$BIN" --canvas "$CANVAS" $OUTPUT_ARGS $RATE_ARGS --depth 6 --realtime \
            --seconds "$SECS" --warmup "$WARMUP" --report-every 10 --overload-handling "$MODE" > "$LOG" 2>&1
    fi
    STATUS=$?
    [ $STATUS -eq 0 ] || echo "  StageEngine exited with $STATUS (see $LOG)" | tee -a "$SUMMARY"

    # Final report: the status block after "output     :" up to "render loop:", then render loop and health.
    awk '/^output     :/{on=1} /^render loop:/{print; on=0} on{print}' "$LOG" | sed 's/^/  /' | tee -a "$SUMMARY"
    grep '^health     :' "$LOG" | tail -1 | sed 's/^/  /' | tee -a "$SUMMARY"
    grep -E '^(overload|pacer|health):' "$LOG" | head -20 | sed 's/^/  event: /' | tee -a "$SUMMARY"

    echo "  verdict ($MODE): $(judge "$MODE" "$EXPECT" "$LOG")" | tee -a "$SUMMARY"
    [ "$MODE" = "off" ] && sleep 3
done

echo "overload-check: summary in $SUMMARY"
