import XCTest
@testable import Engine

final class FrameTimingLoggerTests: XCTestCase {
    func testSteadyFramesHaveNoLateFrames() {
        let log = FrameTimingLogger(targetFPS: 60)
        let step: UInt64 = 16_666_667
        for i in 0..<120 {
            log.recordFrame(at: UInt64(i) * step)
        }
        let s = log.summary()
        XCTAssertEqual(s.frames, 120)
        XCTAssertEqual(s.lateFrames, 0)
        XCTAssertEqual(s.meanMs, 16.666667, accuracy: 0.001)
    }

    func testStallIsCountedAsLate() {
        let log = FrameTimingLogger(targetFPS: 60)
        let step: UInt64 = 16_666_667
        var t: UInt64 = 0
        for _ in 0..<10 { log.recordFrame(at: t); t += step }
        t += 3 * step // a 50 ms stall
        log.recordFrame(at: t)
        let s = log.summary()
        XCTAssertEqual(s.lateFrames, 1)
        XCTAssertGreaterThan(s.maxMs, 60)
    }

    func testEmptySummary() {
        let s = FrameTimingLogger(targetFPS: 30).summary()
        XCTAssertEqual(s.frames, 0)
        XCTAssertEqual(s.targetMs, 33.333, accuracy: 0.01)
    }

    func testResetClearsHistory() {
        let log = FrameTimingLogger(targetFPS: 60)
        log.recordFrame(at: 0)
        log.recordFrame(at: 16_000_000)
        log.reset()
        XCTAssertEqual(log.summary().frames, 0)
    }

    func testLateEventsRecordWhenTheyHappened() {
        let log = FrameTimingLogger(targetFPS: 60)
        let step: UInt64 = 16_666_667
        var t: UInt64 = 1_000_000_000
        for _ in 0..<5 { log.recordFrame(at: t); t += step }
        t += 4 * step // a stall
        log.recordFrame(at: t)
        let events = log.lateEvents()
        XCTAssertEqual(events.count, 1)
        XCTAssertGreaterThan(events[0].intervalMs, 60)
        XCTAssertEqual(events[0].atMs, 150, accuracy: 1.0)
    }

    // MARK: - Bounded storage (IntervalHistogram)

    /// The exact percentile the logger computed before it switched to a histogram.
    private func exactPercentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count) * p).rounded(.down)))]
    }

    /// Deterministic jittery intervals: mostly near 16.683 ms, some up to +/-3 ms, rare stalls.
    private func jitteryIntervals(count: Int) -> [Double] {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(1 << 53)
        }
        return (0..<count).map { _ in
            let r = next()
            if r < 0.005 { return 25 + next() * 200 }            // stalls
            if r < 0.05 { return 13.683 + next() * 6 }           // wide jitter
            return 16.683 + (next() - 0.5) * 0.4                 // normal
        }
    }

    func testHistogramPercentilesMatchExactWithinOnePercent() {
        let values = jitteryIntervals(count: 200_000)
        var h = IntervalHistogram()
        for v in values { h.add(v) }
        for p in [0.5, 0.9, 0.99, 0.999] {
            let exact = exactPercentile(values, p)
            XCTAssertEqual(h.percentile(p), exact, accuracy: exact * 0.01, "p=\(p)")
        }
        XCTAssertEqual(h.maxValue, values.max()!)
        XCTAssertEqual(h.mean, values.reduce(0, +) / Double(values.count), accuracy: 1e-9)
        XCTAssertEqual(h.count, values.count)
    }

    func testHistogramSmallSamples() {
        var h = IntervalHistogram()
        XCTAssertEqual(h.percentile(0.99), 0)
        h.add(16.7)
        XCTAssertEqual(h.percentile(0.99), 16.7)                // clamped to the exact min/max
        for v in [10.0, 20.0, 30.0] { h.add(v) }
        // Sorted [10, 16.7, 20, 30]: index min(3, floor(4 * 0.99)) = 3 -> 30.
        XCTAssertEqual(h.percentile(0.99), 30, accuracy: 30 * 0.01)
        XCTAssertEqual(h.percentile(0.0), 10, accuracy: 10 * 0.01)
    }

    func testHistogramHandlesValuesOutsideItsRange() {
        var h = IntervalHistogram()
        h.add(0)                       // below the lowest bucket
        h.add(0.0001)
        h.add(250_000)                 // a 250 s stall, above the highest bucket
        XCTAssertEqual(h.maxValue, 250_000)
        XCTAssertEqual(h.percentile(0.99), 250_000)
        XCTAssertEqual(h.percentile(0.0), 0)
    }

    func testHistogramStorageDoesNotGrow() {
        var h = IntervalHistogram()
        let buckets = h.counts.count
        for i in 0..<1_000_000 { h.add(16.683 + Double(i % 7) * 0.01) }
        XCTAssertEqual(h.counts.count, buckets)
        XCTAssertEqual(buckets, IntervalHistogram.bucketCount)
        XCTAssertLessThan(buckets, 5_000)
        h.reset()
        XCTAssertEqual(h.count, 0)
        XCTAssertEqual(h.percentile(0.99), 0)
        XCTAssertEqual(h.counts.count, buckets)
    }

    func testLoggerSummaryMatchesExactMaths() {
        let log = FrameTimingLogger(targetFPS: 60000.0 / 1001.0)
        let values = jitteryIntervals(count: 50_000)
        var t: UInt64 = 1_000_000_000
        var recorded: [Double] = []
        log.recordFrame(at: t)
        for v in values {
            let step = UInt64((v * 1_000_000).rounded())
            t += step
            recorded.append(Double(step) / 1_000_000.0)
            log.recordFrame(at: t)
        }
        let s = log.summary()
        let threshold = 1001.0 / 60.0 * 1.5
        XCTAssertEqual(s.frames, values.count + 1)
        XCTAssertEqual(s.meanMs, recorded.reduce(0, +) / Double(recorded.count), accuracy: 1e-6)
        XCTAssertEqual(s.maxMs, recorded.max()!)
        let exactP99 = exactPercentile(recorded, 0.99)
        XCTAssertEqual(s.p99Ms, exactP99, accuracy: exactP99 * 0.01)
        XCTAssertEqual(s.lateFrames, recorded.filter { $0 > threshold }.count)
        XCTAssertEqual(log.lateEvents().count, min(200, s.lateFrames))   // late list still capped at 200
    }
}
