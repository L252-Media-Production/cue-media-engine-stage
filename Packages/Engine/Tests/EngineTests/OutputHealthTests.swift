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

    func testHealthyOutputAt2997And30StaysHealthy() {
        // 29.97 fps: about 3 frames per 0.1 s tick; 30 fps: exactly 3. Window of 2 s = 60 frames.
        for lateness in [nil, 0.4] as [Double?] {
            var m = OutputHealthMonitor()
            var s = Script()
            let states = run(&m, &s, ticks: 200, completed: 3, lateness: { _ in lateness })
            XCTAssertTrue(states.allSatisfy { $0 == .healthy }, "lateness \(String(describing: lateness))")
            XCTAssertEqual(m.lateFraction ?? -1, 0, accuracy: 1e-9)
        }
    }

    func testEveryFrameLateAt2997IsOverloaded() {
        var m = OutputHealthMonitor()
        var s = Script()
        let states = run(&m, &s, ticks: 40, completed: 0, late: 3)
        XCTAssertEqual(states.last, .overloaded)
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

    func testGrowingLatenessWithNoLateOrDroppedFramesNeverTriggers() {
        // Relative growth alone is not overload: the card reports every frame completed on time.
        var m = OutputHealthMonitor()
        var s = Script()
        let slow = run(&m, &s, ticks: 600, completed: 6, lateness: { i in 1.25e8 + 8.0 * Double(i) })    // 80 ms/s
        XCTAssertTrue(slow.allSatisfy { $0 == .healthy }, "\(Set(slow))")
        XCTAssertGreaterThan(m.latenessGrowthMs ?? 0, 100, "the growth signal itself is above the threshold")
        let fast = run(&m, &s, ticks: 600, completed: 6, lateness: { i in 1.25e8 + 50.0 * Double(i) })   // 500 ms/s
        XCTAssertTrue(fast.allSatisfy { $0 == .healthy }, "\(Set(fast))")
    }

    func testGrowingLatenessWithSomeLateFramesIsOverloaded() {
        // 1 late frame in 6 (16.7%: only degraded by the counters) while the lateness grows 80 ms/s:
        // growth above 100 ms over the window plus late frames in it = sliding behind.
        var m = OutputHealthMonitor()
        var s = Script()
        let states = run(&m, &s, ticks: 30, completed: 5, late: 1, lateness: { i in 1.07e8 + 8.0 * Double(i) })
        XCTAssertEqual(states.prefix(12).filter { $0 == .overloaded }.count, 0, "growth below 100 ms so far: \(states)")
        XCTAssertEqual(states.last, .overloaded)
    }

    func testCounterOverloadWithFlatLatenessStillTriggers() {
        // Every frame late, lateness perfectly flat (at the Studio's absolute offset): counters decide.
        var m = OutputHealthMonitor()
        var s = Script()
        let states = run(&m, &s, ticks: 10, completed: 0, late: 6, lateness: { _ in 1.25121455e8 })
        XCTAssertEqual(states.last, .overloaded)
        XCTAssertEqual(m.latenessGrowthMs ?? -1, 0, accuracy: 1e-6)
    }

    func testLargeButSteadyLatenessIsNotOverloaded() {
        var m = OutputHealthMonitor()
        var s = Script()
        let states = run(&m, &s, ticks: 40, completed: 6, lateness: { _ in 150 })
        XCTAssertTrue(states.allSatisfy { $0 == .healthy }, "a constant offset is not sliding behind")
        XCTAssertEqual(m.relativeLatenessMs ?? -1, 0, accuracy: 1e-9)
    }

    func testNoBaselineYetMeansNoLatenessSignal() {
        // A sink that has not displayed a frame yet (no lateness, no baseline) is judged on counters only.
        var m = OutputHealthMonitor()
        var s = Script()
        let states = run(&m, &s, ticks: 30, completed: 6)
        XCTAssertTrue(states.allSatisfy { $0 == .healthy })
        XCTAssertNil(m.relativeLatenessMs)
        XCTAssertNil(m.latenessGrowthMs)
    }

    func testRelativeLatenessIsMeasuredFromEachPlaybackStart() {
        var m = OutputHealthMonitor()
        var s = Script()
        _ = run(&m, &s, ticks: 5, completed: 6, lateness: { i in 1.25e8 + Double(i) })
        XCTAssertEqual(m.relativeLatenessMs ?? -1, 4, accuracy: 1e-6)
        s.sample.playbackStarts += 1   // restart: new start clock, new offset
        _ = run(&m, &s, ticks: 3, completed: 6, lateness: { i in 1.25e8 - 3500 + 2 * Double(i) })
        XCTAssertEqual(m.relativeLatenessMs ?? -1, 4, accuracy: 1e-6)
        XCTAssertEqual(m.relativeLateness(of: OutputHealthSample(latenessMs: 1.0, playbackStarts: 99)), nil,
                       "a start with no baseline yet has no relative lateness")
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

/// Sequences built from the Studio runs of 2026-11-30 / 12-01 (prompt 08): the card lateness statistic is an
/// absolute figure against each sub-device's own clock, about 1.25e8 ms, while late and dropped are 0.
final class OutputHealthStudioSequenceTests: XCTestCase {
    /// The six `lateness=` values printed by the healthy six-output run that was wrongly flagged.
    static let studioLateness: [Double] = [125121455.0, 125121329.5, 125121401.2, 125121388.7, 125121342.9, 125121417.3]

    /// What `OutputSupervisor.check()` does per output: update the monitor, ask the limiter, recover.
    struct Output {
        var monitor = OutputHealthMonitor()
        var limiter = RecoveryLimiter()
        var sample = OutputHealthSample()
        var recoveries: [Double] = []
        var states: [OutputHealth] = []

        mutating func tick(at t: Double, completed: UInt64, late: UInt64, latenessMs: Double?) {
            sample.completed += completed
            sample.late += late
            sample.scheduled += completed + late
            sample.latenessMs = latenessMs
            let h = monitor.update(sample, at: t)
            states.append(h)
            if limiter.shouldRecover(health: h, at: t) {
                limiter.noteRecovery(at: t)
                recoveries.append(t)
                monitor.restartWindow()
                sample.latenessMs = nil          // the sink forgets its lateness until playback restarts
                sample.playbackStarts += 1       // and restarts with a new start clock
            }
        }
    }

    func testSixHealthyStudioOutputsWithHugeConstantLatenessStayHealthy() {
        // 120 s at the supervisor's 0.1 s check interval, 6 frames per tick, late=0 dropped=0, lateness at
        // the Studio's absolute values with +-0.5 ms jitter. Warm-up reset at 5 s; at 60 s every output
        // restarts playback and its lateness offset jumps by 3,500 ms.
        var outputs = Array(repeating: Output(), count: 6)
        var restartedAt = -1.0
        for tick in 1...1200 {
            let t = Double(tick) * 0.1
            if tick == 50 { for i in outputs.indices { outputs[i].sample = OutputHealthSample(playbackStarts: outputs[i].sample.playbackStarts) } }
            if tick == 600 { restartedAt = t; for i in outputs.indices { outputs[i].sample.playbackStarts += 1 } }
            for i in outputs.indices {
                let offset = tick >= 600 ? 3500.0 : 0
                let jitter = Double((tick * 7 + i * 13) % 11 - 5) / 10.0
                outputs[i].tick(at: t, completed: 6, late: 0, latenessMs: Self.studioLateness[i] + offset + jitter)
            }
        }
        XCTAssertEqual(restartedAt, 60, accuracy: 1e-9)
        for (i, o) in outputs.enumerated() {
            XCTAssertTrue(o.states.allSatisfy { $0 == .healthy }, "output \(i + 1): \(Set(o.states))")
            XCTAssertEqual(o.recoveries, [], "output \(i + 1) must never be recovered")
            XCTAssertLessThan(abs(o.monitor.relativeLatenessMs ?? 99), 1.01, "output \(i + 1) relLateness near 0")
        }
    }

    func testUnsignalledLatenessJumpWithNoLateFramesStaysHealthy() {
        // Even if a sink failed to report a restart, a 3,500 ms jump in lateness with late=0 dropped=0
        // must not be overload.
        var o = Output()
        for tick in 1...300 {
            let jump = tick >= 150 ? 3500.0 : 0
            o.tick(at: Double(tick) * 0.1, completed: 6, late: 0, latenessMs: 1.25121455e8 + jump)
        }
        XCTAssertTrue(o.states.allSatisfy { $0 == .healthy })
        XCTAssertEqual(o.recoveries, [])
    }

    func testKnownStudioFailureIsOverloadedWithinTheWindowAndRecoveredOnceThenRateLimited() {
        // Four outputs on DL 201-204: completed=0, late about equal to scheduled, lateness growing 80 ms/s
        // from an absolute offset of about 1.07e8 ms (new offset after every restart). It keeps failing.
        var o = Output()
        var t = 0.0
        var sinceStart = 0.0
        var lastStarts: UInt64 = 0
        for _ in 1...700 {
            t += 0.1
            if o.sample.playbackStarts != lastStarts { lastStarts = o.sample.playbackStarts; sinceStart = 0 }
            sinceStart += 0.1
            let offset = 1.07e8 + Double(o.sample.playbackStarts) * 3500
            o.tick(at: t, completed: 0, late: 6, latenessMs: offset + 80 * sinceStart)
        }
        let firstOverload = o.states.firstIndex(of: .overloaded).map { Double($0 + 1) * 0.1 }
        XCTAssertNotNil(firstOverload)
        XCTAssertLessThanOrEqual(firstOverload ?? 99, 2.0 + 1e-9, "overloaded within the 2 s window")
        // Recovered once at the first overload, then at most once per 5 s and 3 per minute, then paused.
        XCTAssertEqual(o.recoveries.first ?? -1, firstOverload ?? -2, accuracy: 1e-9)
        XCTAssertEqual(o.recoveries.filter { $0 < (firstOverload ?? 0) + 5 - 1e-9 }.count, 1)
        XCTAssertEqual(o.recoveries.count, 3, "\(o.recoveries)")
        for (a, b) in zip(o.recoveries, o.recoveries.dropFirst()) { XCTAssertGreaterThanOrEqual(b - a, 5 - 1e-9) }
        XCTAssertTrue(o.limiter.paused)
        XCTAssertEqual(o.monitor.health, .overloaded)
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
