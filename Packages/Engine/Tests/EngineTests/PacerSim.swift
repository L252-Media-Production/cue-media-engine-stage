import CoreVideo
import Foundation
@testable import Engine

/// A single-threaded discrete-event world with a simulated clock, so tests can run hours of "card"
/// time in milliseconds. Blocking calls (`waitForRoom`, `sleep`) advance the clock by running events.
final class SimWorld {
    private(set) var now = 0.0
    private var events: [(time: Double, seq: Int, action: () -> Void)] = []
    private var seq = 0

    func schedule(after delay: Double, _ action: @escaping () -> Void) {
        seq += 1
        let t = now + delay
        let i = events.firstIndex { $0.time > t || ($0.time == t && $0.seq > seq) } ?? events.count
        events.insert((t, seq, action), at: i)
    }

    /// Run events until `condition` holds or `deadline` (absolute seconds) passes. True if the condition held.
    func run(until deadline: Double, condition: () -> Bool) -> Bool {
        while true {
            if condition() { return true }
            guard let next = events.first, next.time <= deadline else {
                now = max(now, deadline)
                return false
            }
            events.removeFirst()
            now = max(now, next.time)
            next.action()
        }
    }

    func sleep(_ seconds: Double) { _ = run(until: now + seconds) { false } }
}

/// Starts every member's clock together once all of them are pre-rolled (the bridge's start group).
final class SimStartGroup {
    var members: [SimSink] = []
    /// Time the tight start loop takes before the clocks run (seconds).
    var startDelay = 0.0
    private var starting = false
    func ready(world: SimWorld) {
        guard !starting, members.allSatisfy({ $0.queue >= $0.targetDepth || $0.playing }) else { return }
        starting = true
        world.schedule(after: startDelay) { [self] in
            for m in members where !m.playing { m.startClock() }
        }
    }
}

/// A card-like output: after `depth` frames are queued its clock completes one frame per period,
/// whatever the render thread does (the first completion lands `phase` of a period after the start),
/// and `waitForRoom` is released by completions, like `DeckLinkOutputBridge`.
final class SimSink: PacedOutputSink {
    let name: String
    let frameRate: Double
    let targetDepth: Int
    var preferredFormat: OutputPixelFormat { .yuv8 }
    let world: SimWorld
    let period: Double
    let phase: Double
    /// Seconds after which the card stops completing frames (nil: never).
    var stuckAt: Double?
    /// The card never reports room (its waits always run to the timeout) though it keeps completing frames.
    var refuseRoom = false
    /// When set, playback starts only once every member of the group has pre-rolled.
    var group: SimStartGroup?
    private(set) var queue = 0
    private(set) var started = false
    private(set) var playing = false
    private(set) var scheduled: UInt64 = 0
    private(set) var completed: UInt64 = 0
    private(set) var late: UInt64 = 0
    private(set) var lowest = Int.max
    private(set) var highest = 0

    /// - Parameter skewPPM: the card's clock runs this many ppm fast (positive) or slow (negative).
    init(index: Int, world: SimWorld, depth: Int = 3, skewPPM: Double = 0, phase: Double = 0.5,
         rate: OutputFrameRate = .default) {
        frameRate = rate.framesPerSecond
        name = "sim \(index)"
        self.world = world
        targetDepth = depth
        self.phase = phase
        period = rate.frameSeconds / (1.0 + skewPPM * 1e-6)
    }

    var bufferedFrames: Int { queue }
    func start() throws { started = true }
    func stop() { started = false; playing = false }
    func submit(_ frame: CVPixelBuffer) { submitFrame() }

    func submitFrame() {
        guard started else { return }
        queue += 1
        highest = max(highest, queue)
        scheduled += 1
        if !playing && queue >= targetDepth {
            if let group { group.ready(world: world) } else { startClock() }
        }
    }

    func startClock() {
        playing = true
        world.schedule(after: period * phase) { [self] in tick() }
    }

    private func tick() {
        guard playing else { return }
        if let stuckAt, world.now >= stuckAt { return }       // the card stops: nothing completes again
        if queue > 0 { queue -= 1; completed += 1 } else { late += 1 }
        lowest = min(lowest, queue)
        world.schedule(after: period) { [self] in tick() }
    }

    func waitForRoom(timeoutMs: Int) -> Bool {
        if refuseRoom { world.sleep(Double(timeoutMs) / 1000.0); return false }
        return world.run(until: world.now + Double(timeoutMs) / 1000.0) { !started || queue < targetDepth } && started
    }

    func resetStatistics() { scheduled = 0; completed = 0; late = 0; lowest = Int.max; highest = queue }
    func statusSummary() -> String { "sim" }
    func healthSample() -> OutputHealthSample? {
        OutputHealthSample(scheduled: scheduled, completed: completed, late: late, dropped: 0,
                           buffered: queue, latenessMs: nil, playbackStarts: playing || completed > 0 ? 1 : 0)
    }
}

/// The render loop of `CanvasRunner.renderLoopIteration`, on the simulated clock: wait for the pacer,
/// skip while a frame is in flight, "encode" for `encodeMs`, finish on the GPU `gpuMs` later and then
/// submit with the follower rules.
final class SimLoop {
    let world: SimWorld
    let sinks: [SimSink]
    let supervisor: OutputSupervisor
    var encodeMs = 3.0
    var gpuMs = 4.0
    private(set) var frames = 0
    private var inFlight = false
    private(set) var events: [(time: Double, text: String)] = []
    /// Frames a follower skipped because it was at its ceiling.
    private(set) var skips = 0
    /// Old follower rule (every non-pacing output may reach depth + 1), to show the defect.
    var legacyCeiling = false

    init(world: SimWorld, sinks: [SimSink], options: OverloadOptions = OverloadOptions(), groupStart: Bool = false, startDelay: Double = 0) {
        if groupStart {
            let g = SimStartGroup()
            g.members = sinks
            g.startDelay = startDelay
            sinks.forEach { $0.group = g }
        }
        self.world = world
        self.sinks = sinks
        var log: ((String) -> Void)?
        supervisor = OutputSupervisor(sinks: sinks, labels: sinks.indices.map { "screen \($0 + 1)" }, options: options,
                                      log: { log?($0) }, clock: { world.now })
        log = { [unowned self] in events.append((world.now, $0)) }
        for s in sinks { try? s.start() }
    }

    /// Run for `seconds` of simulated time. Returns the frames rendered.
    @discardableResult
    func run(seconds: Double) -> Int {
        let end = world.now + seconds
        let before = frames
        while world.now < end { iterate() }
        return frames - before
    }

    private func iterate() {
        let pacer: Int?
        switch supervisor.waitForPacer() {
        case .retry: return
        case .sleep(let s): world.sleep(s); return
        case .render(let p): pacer = p
        }
        if inFlight { world.sleep(0.0005); return }
        inFlight = true
        world.sleep(encodeMs / 1000)
        frames += 1
        supervisor.noteRendered(pacer: pacer)
        world.schedule(after: gpuMs / 1000) { [self] in
            for (i, sink) in sinks.enumerated() {
                if i == pacer { sink.submitFrame(); continue }
                let buffered = sink.bufferedFrames
                if buffered >= (legacyCeiling ? sink.targetDepth + 1 : supervisor.queueCeiling(forOutput: i)) {
                    skips += 1
                    continue
                }
                sink.submitFrame()
                if buffered <= 1 && sink.targetDepth > 2 { sink.submitFrame() }
            }
            inFlight = false
        }
        supervisor.check()
    }

    func resetStatistics() {
        supervisor.resetStatistics()
        sinks.forEach { $0.resetStatistics() }
        frames = 0
        skips = 0
    }
}
