import XCTest
@testable import Engine

/// The pacer on a simulated clock with card-like fake outputs (see PacerSim.swift).
final class PacerTests: XCTestCase {
    private func makeLoop(outputs: Int = 6, depth: Int = 6, skew: [Double] = [], groupStart: Bool = true,
                          startDelay: Double = 0.0, options: OverloadOptions = OverloadOptions(),
                          rate: OutputFrameRate = .default) -> (SimWorld, SimLoop) {
        let world = SimWorld()
        let sinks = (0..<outputs).map { i in
            SimSink(index: i, world: world, depth: depth, skewPPM: i < skew.count ? skew[i] : 0,
                    phase: 0.15 + 0.13 * Double(i), rate: rate)
        }
        return (world, SimLoop(world: world, sinks: sinks, options: options, groupStart: groupStart, startDelay: startDelay))
    }

    private func measure(_ loop: SimLoop, warmup: Double = 3, seconds: Double) -> (frames: Int, timeouts: Int, software: Int) {
        loop.run(seconds: warmup)
        loop.resetStatistics()
        let frames = loop.run(seconds: seconds)
        let c = loop.supervisor.pacerCounts
        return (frames, c.timeouts, c.softwareFrames)
    }

    // MARK: Healthy cards

    func testHealthyCardsPaceTheLoopWithoutGroupStart() {
        let (_, loop) = makeLoop(groupStart: false)
        let r = measure(loop, seconds: 60)
        XCTAssertEqual(r.software, 0)
        XCTAssertLessThan(r.timeouts, r.frames / 1000 + 1)
        XCTAssertTrue(loop.events.isEmpty, "\(loop.events)")
    }

    func testHealthyCardsPaceTheLoopWithGroupStart() {
        let (_, loop) = makeLoop()
        let r = measure(loop, seconds: 60)
        XCTAssertEqual(r.software, 0)
        XCTAssertLessThan(r.timeouts, r.frames / 1000 + 1)
        XCTAssertTrue(loop.events.isEmpty, "\(loop.events)")
    }

    /// The Studio defect: the start group takes longer than a frame plus the margin, so the lead output
    /// sits at depth and its first waits time out. Those frames used to push it to depth + 1 and the
    /// pacer never found room again (every wait timed out, every frame software-paced).
    func testSlowGroupStartDoesNotLeaveThePacerOnTheSoftwareClock() {
        let (_, loop) = makeLoop(startDelay: 0.060)
        let r = measure(loop, seconds: 60)
        print("PACER slow start: frames=\(r.frames) timeouts=\(r.timeouts) software=\(r.software) events=\(loop.events.map { $0.text })")
        XCTAssertEqual(r.software, 0)
        XCTAssertLessThan(r.timeouts, r.frames / 1000 + 1)
        XCTAssertTrue(loop.events.isEmpty, "\(loop.events)")
    }

    func testSlowGroupStartWithTheOldFollowerRuleStaysOnTheSoftwareClock() {
        let (_, loop) = makeLoop(startDelay: 0.060)
        loop.legacyCeiling = true
        let r = measure(loop, seconds: 30)
        print("PACER old rule: frames=\(r.frames) timeouts=\(r.timeouts) software=\(r.software)")
        XCTAssertEqual(r.timeouts, r.frames)              // the defect: every wait times out
        XCTAssertEqual(r.software, r.frames)
    }

    func testStartupWaitsForAnOutputThatHasNotStartedAreNotMisses() {
        var options = OverloadOptions()
        options.startupGrace = 3.0
        let (_, loop) = makeLoop(startDelay: 0.5, options: options)    // half a second to start playback
        loop.run(seconds: 2)
        XCTAssertTrue(loop.events.isEmpty, "\(loop.events)")
        XCTAssertEqual(loop.supervisor.pacerCounts.timeouts, 0)
    }

    // MARK: Stuck outputs

    func testStuckLeadIsPassedOverQuicklyAndAnotherOutputPaces() {
        let (world, loop) = makeLoop()
        loop.run(seconds: 5)
        loop.resetStatistics()
        let stuckAt = world.now + 1.0
        loop.sinks[0].stuckAt = stuckAt
        loop.run(seconds: 10)
        let handOver = loop.events.first { $0.text.contains("[screen 1] -> [screen 2]") }
        XCTAssertNotNil(handOver, "\(loop.events)")
        // Two misses of (one frame + 8 ms) each, plus the frames the queue still held.
        let queued = Double(loop.sinks[0].targetDepth) / 59.94
        XCTAssertLessThan((handOver?.time ?? .infinity) - stuckAt, queued + 0.2)
        // Afterwards screen 2 paces. The stuck output is tried again once a second and passed over
        // again after two missed deadlines: at most 3 software frames per retry in the 10 s.
        XCTAssertLessThanOrEqual(loop.supervisor.pacerCounts.softwareFrames, 3 * 10 + 3)
        XCTAssertLessThanOrEqual(loop.supervisor.pacerCounts.timeouts, 3 * 10 + 3)
        XCTAssertEqual(Double(loop.frames), 10 * 59.94, accuracy: 10 * 59.94 * 0.01)
    }

    func testAllOutputsStuckFallsBackToTheSoftwareClockAtTheFrameRate() {
        let (world, loop) = makeLoop(outputs: 3)
        loop.run(seconds: 5)
        loop.resetStatistics()
        let t = world.now + 0.5
        loop.sinks.forEach { $0.stuckAt = t }
        loop.run(seconds: 3)                        // let every output be passed over
        let frames = loop.run(seconds: 20)
        XCTAssertEqual(Double(frames), 20 * 59.94, accuracy: 20 * 59.94 * 0.01)
        XCTAssertGreaterThan(loop.supervisor.pacerCounts.softwareFrames, frames / 2)
    }

    // MARK: Other output rates

    /// Eight outputs paced by cards at 29.97 and at 30: the loop holds the card rate (60 s, within 0.5%),
    /// the pacer never leaves the cards and no event is logged. At 59.94 the same check is the existing result.
    func testHealthyCardsHoldTheLoopAtEveryOutputRate() {
        for rate in OutputFrameRate.allCases {
            let (_, loop) = makeLoop(outputs: 8, rate: rate)
            let r = measure(loop, seconds: 60)
            XCTAssertEqual(Double(r.frames), 60 * rate.framesPerSecond, accuracy: 60 * rate.framesPerSecond * 0.005, "\(rate)")
            XCTAssertEqual(r.software, 0, "\(rate)")
            XCTAssertLessThan(r.timeouts, r.frames / 1000 + 1, "\(rate)")
            XCTAssertTrue(loop.events.isEmpty, "\(rate): \(loop.events)")
        }
    }

    /// With nobody fit to pace, the software clock runs at the output's frame time, not at 16.683 ms.
    func testSoftwareClockFollowsTheOutputRate() {
        for rate in [OutputFrameRate.fps2997, .fps30] {
            let (world, loop) = makeLoop(outputs: 3, rate: rate)
            loop.run(seconds: 5)
            loop.resetStatistics()
            let t = world.now + 0.5
            loop.sinks.forEach { $0.stuckAt = t }
            loop.run(seconds: 3)
            let frames = loop.run(seconds: 20)
            XCTAssertEqual(Double(frames), 20 * rate.framesPerSecond, accuracy: 20 * rate.framesPerSecond * 0.01, "\(rate)")
        }
    }

    // MARK: Software clock against skewed cards

    /// Cards that never report room, so every frame runs on the software clock, with clocks 100 ppm fast
    /// and slow: 20 simulated minutes would drift the queue by 7 frames if the clock free-ran.
    private func softwareClockRun(skew: Double, servo: Bool, seconds: Double = 1200) -> (late: UInt64, skips: Int, high: Int, low: Int, trim: Double) {
        var options = OverloadOptions()
        options.softwareServo = servo
        let (_, loop) = makeLoop(outputs: 2, skew: [skew, skew], options: options)
        loop.sinks.forEach { $0.refuseRoom = true }
        loop.run(seconds: 3)
        loop.resetStatistics()
        loop.run(seconds: seconds)
        let s = loop.sinks[0]
        return (s.late, loop.skips, s.highest, s.lowest, loop.supervisor.softwareTrimPPM)
    }

    func testFreeRunningSoftwareClockDriftsAgainstSkewedCards() {
        // One hour: 100 ppm is 21 frames, more than the queue holds.
        let fast = softwareClockRun(skew: 100, servo: false, seconds: 3600)    // cards consume faster than the loop produces
        let slow = softwareClockRun(skew: -100, servo: false, seconds: 3600)
        print("PACER no servo: +100ppm \(fast), -100ppm \(slow)")
        XCTAssertGreaterThan(fast.late, 0)
        XCTAssertGreaterThan(slow.skips, 0)
    }

    func testServoedSoftwareClockFollowsSkewedCards() {
        for skew in [100.0, -100.0, 50.0, -50.0] {
            let r = softwareClockRun(skew: skew, servo: true, seconds: 3600)
            print("PACER servo \(skew) ppm: \(r)")
            XCTAssertEqual(r.late, 0, "underruns at \(skew) ppm")
            XCTAssertLessThanOrEqual(r.skips, 2, "skipped frames at \(skew) ppm")
            XCTAssertEqual(r.trim, -skew, accuracy: 15, "trim should settle near the card skew (\(skew) ppm)")
        }
    }

    // MARK: Handling off

    func testHandlingOffIsThePlainFirstOutputPacer() {
        var options = OverloadOptions()
        options.enabled = false
        let (_, loop) = makeLoop(options: options)
        let r = measure(loop, seconds: 30)
        XCTAssertEqual(r.software, 0)
        XCTAssertEqual(r.timeouts, 0)
        XCTAssertTrue(loop.events.isEmpty)
        XCTAssertEqual(Double(r.frames), 30 * 59.94, accuracy: 30 * 59.94 * 0.01)
        XCTAssertEqual(loop.supervisor.queueCeiling(forOutput: 0), 7)    // depth + 1, as before
    }
}
