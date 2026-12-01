import Foundation

/// How well one output is keeping up with real time.
public enum OutputHealth: String, Codable, Sendable, CaseIterable {
    /// Late and dropped frames are below the degraded threshold.
    case healthy
    /// Some frames are late or dropped (above `degradedFraction` of the window), but the output keeps up.
    case degraded
    /// The output cannot keep up: most frames are late or dropped, or its lateness is large and growing.
    case overloaded
}

/// One output's counters, as the sink reports them. Counts are cumulative since the sink's last
/// `resetStatistics()`; the monitor works on their change over its window.
public struct OutputHealthSample: Equatable, Sendable {
    public var scheduled: UInt64
    public var completed: UInt64
    public var late: UInt64
    public var dropped: UInt64
    /// Frames queued on the output right now.
    public var buffered: Int
    /// Lateness of the most recently displayed frame in milliseconds, as the sink measures it (nil if
    /// the output does not measure it or has not displayed a frame yet).
    ///
    /// This is an ABSOLUTE figure with an unknown, constant offset: on DeckLink it compares the frame's
    /// completion timestamp with the sub-device's clock at playback start, and those clocks are offset
    /// from each other by hours on the Studio (about 1.25e8 ms). Only its change within one playback
    /// start (`playbackStarts`) means anything; `OutputHealthMonitor` never compares it to a threshold.
    public var latenessMs: Double?
    /// Times the output (re)started playback. A new start changes the lateness reference (new start
    /// clock), so the monitor takes a new lateness baseline whenever this changes.
    public var playbackStarts: UInt64

    public init(scheduled: UInt64 = 0, completed: UInt64 = 0, late: UInt64 = 0, dropped: UInt64 = 0,
                buffered: Int = 0, latenessMs: Double? = nil, playbackStarts: UInt64 = 0) {
        self.scheduled = scheduled
        self.completed = completed
        self.late = late
        self.dropped = dropped
        self.buffered = buffered
        self.latenessMs = latenessMs
        self.playbackStarts = playbackStarts
    }
}

/// Output status for the operator UI (read later; nothing in the UI uses it yet).
public struct OutputHealthStatus: Codable, Sendable, Equatable {
    public var name: String
    public var health: OutputHealth
    public var late: UInt64
    public var dropped: UInt64
    /// Frames skipped by overload recoveries (flushed from the queue or not scheduled while restarting).
    public var recovered: UInt64
    /// Overload recoveries since the last reset.
    public var recoveries: Int
    /// Lateness of the most recently displayed frame in milliseconds, relative to the output's own
    /// baseline (its first lateness reading after the latest playback start), so a healthy output reads
    /// near 0. Nil until a baseline exists.
    public var latenessMs: Double?
    /// True when recoveries are paused because the output kept overloading (see `RecoveryLimiter`).
    public var recoveryPaused: Bool
    /// True when this output currently sets the render loop's pace.
    public var isPacer: Bool

    public init(name: String, health: OutputHealth, late: UInt64, dropped: UInt64, recovered: UInt64,
                recoveries: Int, latenessMs: Double?, recoveryPaused: Bool, isPacer: Bool) {
        self.name = name
        self.health = health
        self.late = late
        self.dropped = dropped
        self.recovered = recovered
        self.recoveries = recoveries
        self.latenessMs = latenessMs
        self.recoveryPaused = recoveryPaused
        self.isPacer = isPacer
    }
}

/// Thresholds for `OutputHealthMonitor`. The defaults are the ones documented in
/// docs/engine-spike-results.md ("Overload handling").
public struct OutputHealthThresholds: Equatable, Sendable {
    /// Length of the rolling window in seconds.
    public var window: Double = 2.0
    /// Late + dropped share of the frames finished in the window at which an output becomes `degraded`.
    public var degradedFraction: Double = 0.05
    /// A degraded output becomes healthy again only below this share (hysteresis).
    public var degradedExitFraction: Double = 0.025
    /// Late + dropped share at which an output becomes `overloaded`.
    public var overloadedFraction: Double = 0.5
    /// Growth of the lateness over the window (ms, newest minus oldest reading within one playback
    /// start) above which an output counts as sliding behind. Only ever used together with a non-zero
    /// late + dropped count in the same window; never compared with an absolute lateness.
    public var overloadedLatenessMs: Double = 100
    /// Fewer frames than this in the window are not enough to judge a fraction.
    public var minimumFrames: UInt64 = 10

    public init() {}
}

/// Classifies one output as healthy, degraded or overloaded from its counters over a rolling window.
///
/// Pure value type: it never reads a clock (every update carries its own timestamp in seconds) and
/// does no I/O, so tests can script exact sequences.
///
/// - The late fraction is (late + dropped) / (completed + late + dropped) over the window. These are the
///   SDK's own completion results and are the primary signal.
/// - Lateness is only used RELATIVELY: the monitor keeps a per-output baseline (the first lateness it
///   sees after each playback start; a new `playbackStarts` value rebaselines) and looks only at how much
///   the lateness grew over the window within the current start. An absolute lateness is never compared
///   with a threshold: on DeckLink it carries a constant clock offset of hours.
/// - `overloaded`: the fraction is at least `overloadedFraction`; or the lateness grew by more than
///   `overloadedLatenessMs` over the window AND the window has at least one late or dropped frame.
///   Growth alone never marks an output overloaded, and an output with late = 0 and dropped = 0 over
///   the window never enters `overloaded`.
/// - `degraded`: the fraction is at least `degradedFraction`.
/// - Hysteresis: once overloaded, the output stays overloaded until a full window passes with a
///   fraction below `degradedExitFraction` and without the growth-plus-late signal above; it then
///   goes straight to healthy. A degraded output returns to healthy below `degradedExitFraction`.
/// - Counters that go backwards (the sink was reset) restart the window; the state is kept.
public struct OutputHealthMonitor: Sendable {
    public let thresholds: OutputHealthThresholds
    public private(set) var health: OutputHealth = .healthy
    /// Late + dropped share over the current window (nil until enough frames).
    public private(set) var lateFraction: Double?
    /// Growth of the lateness over the current window within the current playback start (ms), or nil
    /// before a baseline exists.
    public private(set) var latenessGrowthMs: Double?
    /// The newest lateness relative to the baseline (ms), or nil before a baseline exists.
    public private(set) var relativeLatenessMs: Double?

    private struct Point: Sendable {
        var time: Double
        var sample: OutputHealthSample
    }
    private var points: [Point] = []
    /// When the window last restarted (reset, recovery, or first sample).
    private var windowStart: Double?
    /// The lateness baseline (absolute ms) and the playback start it belongs to.
    private var baseline: (starts: UInt64, ms: Double)?

    public init(thresholds: OutputHealthThresholds = OutputHealthThresholds()) {
        self.thresholds = thresholds
    }

    /// Forget the window (after a recovery or a counter reset). The state is kept, so an overloaded
    /// output has to show a full clean window before it counts as healthy again. The lateness baseline
    /// is kept too; it changes only when the output starts playback again.
    public mutating func restartWindow() {
        points.removeAll()
        windowStart = nil
        lateFraction = nil
        latenessGrowthMs = nil
    }

    /// `sample`'s lateness relative to this output's baseline, or nil if the sample has no lateness or
    /// belongs to a playback start the monitor has no baseline for yet. For reports.
    public func relativeLateness(of sample: OutputHealthSample) -> Double? {
        guard let ms = sample.latenessMs, let b = baseline, b.starts == sample.playbackStarts else { return nil }
        return ms - b.ms
    }

    /// Feed the output's counters at `time` (seconds, any monotonic origin) and get its state.
    @discardableResult
    public mutating func update(_ sample: OutputHealthSample, at time: Double) -> OutputHealth {
        if let last = points.last {
            let wentBack = sample.scheduled < last.sample.scheduled || sample.completed < last.sample.completed
                || sample.late < last.sample.late || sample.dropped < last.sample.dropped
            if wentBack || time < last.time { restartWindow() }
        }
        // Baseline per playback start: the first lateness reading after a (re)start.
        if let ms = sample.latenessMs, baseline?.starts != sample.playbackStarts {
            baseline = (sample.playbackStarts, ms)
        }
        relativeLatenessMs = relativeLateness(of: sample)

        if windowStart == nil { windowStart = time }
        points.append(Point(time: time, sample: sample))
        // Keep one point at or before the window start as the baseline.
        while points.count >= 2 && points[1].time <= time - thresholds.window { points.removeFirst() }

        let base = points[0].sample
        let finished = (sample.completed &- base.completed) + (sample.late &- base.late) + (sample.dropped &- base.dropped)
        let bad = (sample.late &- base.late) + (sample.dropped &- base.dropped)
        lateFraction = finished >= thresholds.minimumFrames ? Double(bad) / Double(finished) : nil

        // Lateness growth over the window, only between readings of the current playback start.
        latenessGrowthMs = nil
        if let now = relativeLatenessMs,
           let oldest = points.first(where: { relativeLateness(of: $0.sample) != nil }).flatMap({ relativeLateness(of: $0.sample) }) {
            latenessGrowthMs = now - oldest
        }
        let growing = (latenessGrowthMs ?? 0) > thresholds.overloadedLatenessMs
        // Growth counts only when the card itself reports late or dropped frames in the same window.
        let slidingBehind = growing && bad > 0
        let fullWindow = time - (windowStart ?? time) >= thresholds.window - 1e-9

        switch health {
        case .overloaded:
            // No finished frames is not clean: a stuck output stays overloaded.
            let clean = fullWindow && !slidingBehind && (lateFraction.map { $0 < thresholds.degradedExitFraction } ?? false)
            if clean { health = .healthy }
        case .degraded, .healthy:
            if let f = lateFraction, f >= thresholds.overloadedFraction {
                health = .overloaded
            } else if slidingBehind {
                health = .overloaded
            } else if let f = lateFraction, f >= thresholds.degradedFraction {
                health = .degraded
            } else if health == .degraded {
                if let f = lateFraction, f < thresholds.degradedExitFraction { health = .healthy }
            }
        }
        return health
    }
}

/// Decides when an overloaded output may be recovered, so a card that cannot keep up does not spend
/// its life restarting. Pure value type: time comes in as an argument (seconds).
///
/// - At most one recovery per `minimumInterval` seconds.
/// - When `maximumPerMinute` recoveries already happened in the last 60 s and the output is still
///   overloaded, recoveries pause until the output is reported healthy again (which the monitor only
///   does after a full clean window).
public struct RecoveryLimiter: Equatable, Sendable {
    public var minimumInterval: Double = 5.0
    public var maximumPerMinute: Int = 3
    public private(set) var paused = false
    public private(set) var count = 0
    private var recent: [Double] = []

    public init(minimumInterval: Double = 5.0, maximumPerMinute: Int = 3) {
        self.minimumInterval = minimumInterval
        self.maximumPerMinute = maximumPerMinute
    }

    /// Whether to recover now, given the output's current state.
    public mutating func shouldRecover(health: OutputHealth, at time: Double) -> Bool {
        if health == .healthy { paused = false }
        guard health == .overloaded, !paused else { return false }
        recent.removeAll { $0 <= time - 60 }
        if recent.count >= maximumPerMinute {
            paused = true
            return false
        }
        if let last = recent.last, time - last < minimumInterval { return false }
        return true
    }

    /// Record a recovery made at `time`.
    public mutating func noteRecovery(at time: Double) {
        recent.append(time)
        count += 1
    }

    /// Zero the reported count (after warm-up). The rate-limit history and pause are kept.
    public mutating func resetCount() { count = 0 }
}
