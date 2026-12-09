#!/bin/bash
# test-overload-check.sh: check overload-check.sh verdicts against the stand-in logs in
# scripts/testdata/overload-check (no binary, no hardware). Exits non-zero on any mismatch.
#
#   healthy-clean            expect healthy   off PASS, on PASS
#   studio-healthy-flagged   expect healthy   off FAIL, on FAIL  (the 2026-12-01 Studio false positive)
#   studio-pacer-software    expect healthy   off PASS, on FAIL  (2026-12-01: healthy rig, pacer on the software clock)
#   healthy-2997             expect healthy   off PASS, on PASS  (29.97: loop mean 33.366 ms against target=33.367)
#   wrong-rate-2997          expect healthy   off FAIL, on FAIL  (target 33.367 ms but the loop ran at 16.683 ms)
#   fake-overload-recovered  expect overload  off NOT JUDGED, on PASS
#   fake-overload-recovered  expect healthy   off FAIL, on FAIL  (an overload is not a healthy rig)

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
DATA="$HERE/testdata/overload-check"
failures=0

check() {
    local expect="$1" case="$2" want_off="$3" want_on="$4"
    local out off on
    out="$(OVERLOAD_EXPECT="$expect" "$HERE/overload-check.sh" --judge "$DATA/$case/handling-off.log" "$DATA/$case/handling-on.log")"
    off="$(echo "$out" | sed -n 's/^off: //p')"
    on="$(echo "$out" | sed -n 's/^on:  //p')"
    for pair in "off|$want_off|$off" "on|$want_on|$on"; do
        IFS='|' read -r mode want got <<< "$pair"
        if [[ "$got" == "$want"* ]]; then
            echo "ok    $case expect=$expect $mode: $got"
        else
            echo "FAIL  $case expect=$expect $mode: wanted $want, got: $got"
            failures=$((failures + 1))
        fi
    done
}

check healthy  healthy-clean           PASS         PASS
check healthy  studio-healthy-flagged  FAIL         FAIL
check healthy  studio-pacer-software   PASS         FAIL
check healthy  healthy-2997            PASS         PASS
check healthy  wrong-rate-2997         FAIL         FAIL
check overload fake-overload-recovered "NOT JUDGED" PASS
check healthy  fake-overload-recovered FAIL         FAIL

[ "$failures" -eq 0 ] && echo "test-overload-check: all verdicts as expected" || echo "test-overload-check: $failures mismatch(es)"
exit "$failures"
