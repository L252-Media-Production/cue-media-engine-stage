import XCTest
@testable import Engine

/// Scripted counter sequences for `OutputHealthMonitor` and `RecoveryLimiter`. An output at 59.94 fps
/// finishes about 6 frames per 0.1 s tick; the helpers below build cumulative counters tick by tick.
final class OutputHealthMonitorTests: XCTestCase {
    /// Cumulative counters for a scripted output.
    struct Script {
        var t = 0.0
        var sample = OutputHealthSample()

        /// Advance `dt` seconds with this many frames finished on time, late and dropped.
        mutating func step(_ dt: Double = 0.1, completed: UInt64 = 6, late: UInt64 = 0, dropped: UInt64 = 0,
                           latenessMs: Double? = nil) -> (OutputHealthSample, Double) {
            t += dt
            sample.completed += completed
            sample.late += late
            sample.dropped += dropped
            sample.scheduled += completed + late + dropped
            if let latenessMs { sample.latenessMs = latenessMs }
            return (sample, t)
        }
    }

    func run(_ monitor: inout OutputHealthMonitor, _ script: inout Script, ticks: Int,
             completed: UInt64 = 6, late: UInt64 = 0, dropped: UInt64 = 0,
             lateness: ((Int) -> Double?)? = nil) -> [OutputHealth] {
        var states: [OutputHealth] = []
        for i in 0..<ticks {
            let (s, t) = script.step(completed: completed, late: late, dropped: dropped, latenessMs: lateness?(i))
            states.append(monitor.update(s, at: t))
        }
        return states
    }

    func testHealthyOutputStaysHealthy() {
        var m = OutputHealthMonitor()
        var s = Script()
        let states = run(&m, &s, ticks: 100, completed: 6, lateness: { _ in 0.4 })
        XCTAssertTrue(states.allSatisfy { $0 == .healthy })
        XCTAssertEqual(m.lateFraction ?? -1, 0, accuracy: 1e-9)
    }

    func testOccasionalLateFramesAreDegradedNotOverloaded() {
        var m = OutputHealthMonitor()
        var s = Script()
        // 1 late frame in every 6 = 16.7%: above 5%, below 50%.
        let states = run(&m, &s, ticks: 40, completed: 5, late: 1)
        XCTAssertEqual(states.last, .degraded)
        XCTAssertFalse(states.contains(.overloaded))
    }

    func testEveryFrameLateIsOverloaded() {
        // The Studio signature: completed=0, every frame displayed late.
        var m = OutputHealthMonitor()
        var s = Script()
        let states = run(&m, &s, ticks: 5, completed: 0, late: 6)
        XCTAssertEqual(states.first, .healthy, "fewer than minimumFrames: not judged yet")
        XCTAssertEqual(states.last, .overloaded)
    }

    func testDroppedFramesCountLikeLateFrames() {
        var m = OutputHealthMonitor()
        var s = Script()
        let states = run(&m, &s, ticks: 10, completed: 2, dropped: 4)
        XCTAssertEqual(states.last, .overloaded)
    }

    func testGrowingLatenessAboveThresholdIsOverloadedEvenIfCountersLookFine() {
        var m = OutputHealthMonitor()
        var s = Script()
        // Counted as completed, but each frame is 20 ms later than the one before.
        let states = run(&m, &s, ticks: 10, completed: 6, lateness: { i in 20.0 * Double(i + 1) })
        XCTAssertEqual(states[3], .healthy, "80 ms: below the lateness threshold")
        XCTAssertEqual(states[5], .overloaded, "120 ms and growing")
    }

    func testLargeButSteadyLatenessIsNotOverloaded() {
        var m = OutputHealthMonitor()
        var s = Script()
        let states = run(&m, &s, ticks: 40, completed: 6, lateness: { _ in 150 })
        XCTAssertTrue(states.allSatisfy { $0 == .healthy }, "a constant offset is not sliding behind")
    }

    func testLeavingOverloadedNeedsAFullCleanWindow() {
        var m = OutputHealthMonitor()
        var s = Script()
        _ = run(&m, &s, ticks: 10, completed: 0, late: 6)
        XCTAssertEqual(m.health, .overloaded)
        m.restartWindow()                 // as after a recovery
        let clean = run(&m, &s, ticks: 25, completed: 6)
        // The window is 2 s = 20 ticks; the first tick after the restart is the baseline.
        XCTAssertTrue(clean.prefix(20).allSatisfy { $0 == .overloaded }, "\(clean)")
        XCTAssertEqual(clean.last, .healthy)
    }

    func testOverloadedStaysOverloadedWhenNothingCompletes() {
        var m = OutputHealthMonitor()
        var s = Script()
        _ = run(&m, &s, ticks: 10, completed: 0, late: 6)
        let stuck = run(&m, &s, ticks: 40, completed: 0)
        XCTAssertTrue(stuck.allSatisfy { $0 == .overloaded }, "no finished frames is not a clean window")
    }

    func testNoFlappingNearTheDegradedThreshold() {
        var m = OutputHealthMonitor()
        var s = Script()
        // Enter degraded with ~8% late.
        _ = run(&m, &s, ticks: 30, completed: 11, late: 1)
        XCTAssertEqual(m.health, .degraded)
        // Hover between the exit (2.5%) and entry (5%) thresholds: about 3.6% late (1 in 28).
        var states: [OutputHealth] = []
        for i in 0..<60 {
            let late: UInt64 = i % 4 == 0 ? 1 : 0
            let (sample, t) = s.step(completed: 7 - late, late: late)
            states.append(m.update(sample, at: t))
        }
        XCTAssertTrue(states.allSatisfy { $0 == .degraded }, "hysteresis keeps it degraded: \(states)")
        // Clean again: back to healthy.
        let clean = run(&m, &s, ticks: 30, completed: 6)
        XCTAssertEqual(clean.last, .healthy)
    }

    func testCounterResetRestartsTheWindowWithoutFalseAlarm() {
        var m = OutputHealthMonitor()
        var s = Script()
        _ = run(&m, &s, ticks: 30, completed: 6)
        s.sample = OutputHealthSample()   // resetStatistics() after warm-up
        let after = run(&m, &s, ticks: 30, completed: 6)
        XCTAssertTrue(after.allSatisfy { $0 == .healthy })
    }
}

final class RecoveryLimiterTests: XCTestCase {
    func testNoRecoveryUnlessOverloaded() {
        var l = RecoveryLimiter()
        XCTAssertFalse(l.shouldRecover(health: .healthy, at: 0))
        XCTAssertFalse(l.shouldRecover(health: .degraded, at: 1))
        XCTAssertTrue(l.shouldRecover(health: .overloaded, at: 2))
    }

    func testAtMostOneRecoveryPerInterval() {
        var l = RecoveryLimiter(minimumInterval: 5, maximumPerMinute: 10)
        XCTAssertTrue(l.shouldRecover(health: .overloaded, at: 10))
        l.noteRecovery(at: 10)
        XCTAssertFalse(l.shouldRecover(health: .overloaded, at: 12))
        XCTAssertFalse(l.shouldRecover(health: .overloaded, at: 14.9))
        XCTAssertTrue(l.shouldRecover(health: .overloaded, at: 15))
    }

    func testPausesAfterTooManyRecoveriesInAMinuteUntilHealthy() {
        var l = RecoveryLimiter(minimumInterval: 5, maximumPerMinute: 3)
        for t in [0.0, 5, 10] {
            XCTAssertTrue(l.shouldRecover(health: .overloaded, at: t))
            l.noteRecovery(at: t)
        }
        XCTAssertFalse(l.shouldRecover(health: .overloaded, at: 15))
        XCTAssertTrue(l.paused)
        // Still paused a long time later while it stays overloaded.
        XCTAssertFalse(l.shouldRecover(health: .overloaded, at: 200))
        XCTAssertFalse(l.shouldRecover(health: .degraded, at: 201))
        XCTAssertTrue(l.paused)
        // Healthy (after a full clean window, per the monitor) lifts the pause.
        XCTAssertFalse(l.shouldRecover(health: .healthy, at: 202))
        XCTAssertFalse(l.paused)
        XCTAssertTrue(l.shouldRecover(health: .overloaded, at: 203))
        XCTAssertEqual(l.count, 3)
    }

    func testOldRecoveriesAgeOutOfTheMinute() {
        var l = RecoveryLimiter(minimumInterval: 5, maximumPerMinute: 2)
        l.noteRecovery(at: 0)
        l.noteRecovery(at: 30)
        XCTAssertTrue(l.shouldRecover(health: .overloaded, at: 61), "the recovery at 0 s is more than a minute old")
        XCTAssertFalse(l.paused)
    }
}
