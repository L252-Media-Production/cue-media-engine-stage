import Dispatch
import Foundation

/// Settings for overload handling (`--overload-handling on|off`). The defaults are documented in
/// docs/engine-spike-results.md ("Overload handling").
public struct OverloadOptions: Sendable {
    /// Off: the render loop is paced by the first output only, as before this change (it waits up to
    /// 100 ms for room and renders nothing on a timeout), and nothing is recovered. Health is still
    /// measured and reported.
    public var enabled = true
    public var thresholds = OutputHealthThresholds()
    public var minimumRecoveryInterval = 5.0
    public var maximumRecoveriesPerMinute = 3
    /// How often the outputs' counters are sampled (seconds).
    public var checkInterval = 0.1
    /// The pacing output may hold the loop back for one frame time plus this (ms) before the loop
    /// renders without it.
    public var pacerMarginMs = 8.0
    /// A pacing output that misses that deadline twice in a row without finishing a single frame in
    /// between (it is not consuming at all) is passed over for this long (s).
    public var stalledPacerRetry = 1.0

    public init() {}
}

/// What the render loop should do next.
public enum PacerDecision: Equatable {
    /// Render one frame now. `pacer` is the output that gave room (it gets the frame without the
    /// follower skip/repeat rules); nil when the loop is paced by its own clock this frame.
    case render(pacer: Int?)
    /// Sleep this long, then ask again (software pacing, nothing due yet).
    case sleep(Double)
    /// Nothing to render (the legacy pacer timed out); go round again.
    case retry
}

/// Watches every paced output of a render loop, recovers outputs that fall behind, and decides which
/// output paces the loop.
///
/// Pacing (when enabled): the loop is paced by the first output that is not `overloaded` and has not
/// stalled. Each wait for room is bounded to one frame time plus `pacerMarginMs` after the previous
/// render; on a miss the frame is rendered anyway and the pacing output gets it under the follower
/// rules. An output that misses twice in a row without finishing a frame in between (stuck, not just
/// a frame ahead after taking over the pace) is passed over for `stalledPacerRetry`. With no output fit to pace, the loop runs
/// from the monotonic clock at the outputs' frame rate. Only outputs that report a `healthSample`
/// (hardware-clocked SDI outputs and the fakes) can pace; if the first output does not (NDI on its own),
/// the supervisor keeps the legacy pacing.
///
/// Monitoring runs on the render thread every `checkInterval`; the report methods may be called from
/// any thread.
public final class OutputSupervisor: @unchecked Sendable {
    public let options: OverloadOptions
    private let sinks: [PacedOutputSink]
    private let labels: [String]
    private let frameDuration: Double
    private let log: (String) -> Void
    /// Legacy pacing: options off, or the first output is not monitored.
    private let legacy: Bool

    private let lock = NSLock()
    private var monitors: [OutputHealthMonitor]
    private var limiters: [RecoveryLimiter]
    private var monitored: [Bool]
    private var lastSample: [OutputHealthSample?]
    private var stalledUntil: [Double]
    private var missedDeadlines: [Int]
    /// Frames finished (completed + late + dropped) by each output at its last missed deadline.
    private var progressAtMiss: [UInt64?]
    private var pacer: Int?
    private var lastRender: Double?
    private var lastCheck = -Double.infinity
    private var pacerTimeouts = 0
    private var softwareFrames = 0

    /// - Parameters:
    ///   - labels: one short name per output for log lines (for example "screen 2: DL 103 (index 2)").
    ///   - log: where recovery and pacing events go (stdout by default).
    public init(sinks: [PacedOutputSink], labels: [String], options: OverloadOptions = OverloadOptions(),
                log: @escaping (String) -> Void = { print($0) }) {
        precondition(!sinks.isEmpty && sinks.count == labels.count)
        self.sinks = sinks
        self.labels = labels
        self.options = options
        self.log = log
        frameDuration = 1.0 / sinks[0].frameRate
        monitors = Array(repeating: OutputHealthMonitor(thresholds: options.thresholds), count: sinks.count)
        limiters = Array(repeating: RecoveryLimiter(minimumInterval: options.minimumRecoveryInterval,
                                                    maximumPerMinute: options.maximumRecoveriesPerMinute),
                         count: sinks.count)
        monitored = sinks.map { $0.healthSample() != nil }
        lastSample = Array(repeating: nil, count: sinks.count)
        stalledUntil = Array(repeating: -Double.infinity, count: sinks.count)
        missedDeadlines = Array(repeating: 0, count: sinks.count)
        progressAtMiss = Array(repeating: nil, count: sinks.count)
        legacy = !options.enabled || !monitored[0]
        pacer = 0
    }

    public static func now() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000.0 }

    // MARK: Render thread

    /// Wait for the pacing output (bounded), or for the software clock. Call once per loop pass.
    public func waitForPacer() -> PacerDecision {
        if legacy {
            return sinks[0].waitForRoom(timeoutMs: 100) ? .render(pacer: 0) : .retry
        }
        let now = Self.now()
        lock.lock()
        let (chosen, change) = choosePacerLocked(now: now)
        let previous = lastRender
        lock.unlock()
        if let change { log(change) }

        guard let p = chosen else {
            // Nobody fit to pace: run from the monotonic clock.
            let due = (previous ?? now - frameDuration) + frameDuration
            if now < due { return .sleep(due - now) }
            return .render(pacer: nil)
        }
        // Before the first render there is no deadline yet: outputs pre-roll without waiting.
        let deadline = (previous ?? now) + frameDuration + options.pacerMarginMs / 1000.0
        let timeoutMs = max(0, Int(((deadline - now) * 1000).rounded(.up)))
        if sinks[p].waitForRoom(timeoutMs: timeoutMs) {
            lock.lock()
            missedDeadlines[p] = 0
            progressAtMiss[p] = nil
            lock.unlock()
            return .render(pacer: p)
        }
        let progress = sinks[p].healthSample().map { $0.completed + $0.late + $0.dropped }
        lock.lock()
        pacerTimeouts += 1
        // A miss counts towards "stalled" only if the output finished nothing since its previous miss.
        if let progress, let before = progressAtMiss[p], progress == before {
            missedDeadlines[p] += 1
        } else {
            missedDeadlines[p] = 1
        }
        progressAtMiss[p] = progress
        let stalled = missedDeadlines[p] >= 2
        if stalled {
            stalledUntil[p] = now + options.stalledPacerRetry
            missedDeadlines[p] = 0
            progressAtMiss[p] = nil
        }
        lock.unlock()
        if stalled {
            log("pacer: [\(labels[p])] finished no frame across two missed deadlines (one frame + "
                + "\(options.pacerMarginMs) ms each); passed over for \(options.stalledPacerRetry) s")
        }
        return .render(pacer: nil)
    }

    /// Call after a frame was rendered and handed to the outputs. `pacer` is what `waitForPacer` returned.
    public func noteRendered(pacer: Int?) {
        let now = Self.now()
        lock.lock()
        if pacer != nil || lastRender == nil {
            lastRender = now                                   // locked to the pacing output's clock
        } else if let last = lastRender {
            // Software-paced frame: keep the average at the frame rate, but never more than a frame behind.
            lastRender = max(last + frameDuration, now - frameDuration)
            softwareFrames += 1
        }
        lock.unlock()
    }

    /// Sample every output, update its health and recover overloaded ones. Cheap when called more
    /// often than `checkInterval` (it returns at once).
    public func check() {
        let now = Self.now()
        lock.lock()
        if now - lastCheck < options.checkInterval { lock.unlock(); return }
        lastCheck = now
        lock.unlock()

        for i in sinks.indices {
            guard let sample = sinks[i].healthSample() else { continue }
            lock.lock()
            let before = monitors[i].health
            let health = monitors[i].update(sample, at: now)
            let relative = monitors[i].relativeLatenessMs
            let growth = monitors[i].latenessGrowthMs
            lastSample[i] = sample
            let recover = !legacy && limiters[i].shouldRecover(health: health, at: now)
            let pausedNow = limiters[i].paused
            lock.unlock()

            if health != before {
                log("health: [\(labels[i])] \(before.rawValue) -> \(health.rawValue) "
                    + "(late+dropped \(Self.percent(monitorFraction(i))) of the last \(options.thresholds.window) s, "
                    + "lateness rel \(Self.ms(relative)), growth \(Self.ms(growth)) over the window)")
            }
            if recover {
                let queued = sinks[i].recoverFromOverload()
                lock.lock()
                if queued != nil {
                    limiters[i].noteRecovery(at: now)
                    monitors[i].restartWindow()
                }
                let count = limiters[i].count
                lock.unlock()
                if let queued {
                    log("overload: [\(labels[i])] recovered (\(count)): lateness rel \(Self.ms(relative)), "
                        + "late=\(sample.late) dropped=\(sample.dropped), flushed \(queued) queued frames and restarted playback")
                }
            } else if pausedNow, !legacy {
                lock.lock()
                let announce = !pauseAnnounced.contains(i)
                if announce { pauseAnnounced.insert(i) }
                lock.unlock()
                if announce {
                    log("overload: [\(labels[i])] \(options.maximumRecoveriesPerMinute) recoveries within a minute; "
                        + "recovery paused until it is healthy for \(options.thresholds.window) s")
                }
            }
            if !pausedNow {
                lock.lock(); pauseAnnounced.remove(i); lock.unlock()
            }
        }
    }

    private var pauseAnnounced = Set<Int>()

    private func monitorFraction(_ i: Int) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        return monitors[i].lateFraction
    }

    /// First output fit to pace (or nil), and a log line if that changed. Called with `lock` held.
    private func choosePacerLocked(now: Double) -> (Int?, String?) {
        let next = sinks.indices.first { i in
            monitored[i] && monitors[i].health != .overloaded && stalledUntil[i] <= now
        }
        guard next != pacer else { return (next, nil) }
        let from = pacer.map { "[\(labels[$0])]" } ?? "the software clock"
        let to = next.map { "[\(labels[$0])]" } ?? "the software clock (no output fit to pace)"
        pacer = next
        return (next, "pacer: \(from) -> \(to)")
    }

    // MARK: Reports (any thread)

    /// Zero the counts kept here (after warm-up). Health states and the recovery rate limit are kept.
    public func resetStatistics() {
        lock.lock()
        defer { lock.unlock() }
        pacerTimeouts = 0
        softwareFrames = 0
        for i in limiters.indices {
            limiters[i].resetCount()
            monitors[i].restartWindow()
        }
    }

    public func statuses() -> [OutputHealthStatus] {
        lock.lock()
        defer { lock.unlock() }
        return sinks.indices.compactMap { i in
            guard monitored[i] else { return nil }
            let s = lastSample[i] ?? OutputHealthSample()
            return OutputHealthStatus(name: sinks[i].name, health: monitors[i].health, late: s.late,
                                      dropped: s.dropped, recovered: sinks[i].recoveredFrames,
                                      recoveries: limiters[i].count, latenessMs: monitors[i].relativeLateness(of: s),
                                      recoveryPaused: limiters[i].paused, isPacer: !legacy && pacer == i)
        }
    }

    /// One line, one entry per output: `[1] healthy late=0 dropped=0 recovered=0 recoveries=0 relLateness=+0.4ms pacer | ...`.
    /// `relLateness` is the newest lateness relative to the output's own baseline (its first reading after
    /// the latest playback start): near 0 when healthy, growing when the output slides behind. The sink's
    /// absolute lateness is not printed here (it carries a constant clock offset; see `OutputHealthSample`).
    public func healthLine() -> String {
        // Fresh counters for the line (the check may be up to checkInterval old).
        let fresh = sinks.map { $0.healthSample() }
        let recovered = sinks.map { $0.recoveredFrames }
        lock.lock()
        defer { lock.unlock() }
        var parts: [String] = []
        for i in sinks.indices {
            guard monitored[i], let s = fresh[i] else {
                parts.append("[\(i + 1)] n/a")
                continue
            }
            var entry = "[\(i + 1)] \(monitors[i].health.rawValue) late=\(s.late) dropped=\(s.dropped) "
                + "recovered=\(recovered[i]) recoveries=\(limiters[i].count) "
                + "relLateness=\(Self.ms(monitors[i].relativeLateness(of: s)))"
            if limiters[i].paused { entry += " recovery-paused" }
            if !legacy && pacer == i { entry += " pacer" }
            parts.append(entry)
        }
        var line = parts.joined(separator: " | ")
        if legacy {
            line += options.enabled ? " (first output not monitored: legacy pacing)" : " (overload handling off)"
        } else {
            line += " | pacerTimeouts=\(pacerTimeouts) softwarePacedFrames=\(softwareFrames)"
        }
        return line
    }

    static func ms(_ value: Double?) -> String {
        guard let value else { return "n/a" }
        return String(format: "%+.1fms", value)
    }

    static func percent(_ value: Double?) -> String {
        guard let value else { return "n/a" }
        return String(format: "%.0f%%", value * 100)
    }
}
