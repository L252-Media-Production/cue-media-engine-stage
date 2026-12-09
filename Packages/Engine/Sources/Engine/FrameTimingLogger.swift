import Foundation

/// Summary of frame-to-frame timing over a run.
public struct FrameTimingSummary: Sendable, Equatable, CustomStringConvertible {
    public var frames: Int
    public var targetMs: Double
    public var meanMs: Double
    public var p99Ms: Double
    public var maxMs: Double
    /// Frames whose interval exceeded the late threshold (1.5x the target).
    public var lateFrames: Int

    public var description: String {
        func f(_ v: Double) -> String { String(format: "%.3f", v) }
        return "frames=\(frames) target=\(f(targetMs))ms mean=\(f(meanMs))ms "
            + "p99=\(f(p99Ms))ms max=\(f(maxMs))ms late=\(lateFrames)"
    }
}

/// Fixed-size histogram of frame intervals in milliseconds. Count, mean, min and max are exact;
/// percentiles come from log-spaced buckets 0.5% wide (so within about 0.25% of the exact value).
/// Memory stays the same however long the run: an 8-hour soak used to keep 1.7 million Doubles.
struct IntervalHistogram {
    /// Bucket 0 holds everything below `lowestMs`; the last bucket holds everything above `highestMs`.
    static let lowestMs = 0.001
    static let highestMs = 100_000.0
    static let growth = 1.005
    static let bucketCount = Int((log(highestMs / lowestMs) / log(growth)).rounded(.up)) + 2

    private(set) var counts = [Int](repeating: 0, count: IntervalHistogram.bucketCount)
    private(set) var count = 0
    private(set) var sum = 0.0
    private(set) var minValue = Double.infinity
    private(set) var maxValue = 0.0

    var mean: Double { count == 0 ? 0 : sum / Double(count) }

    mutating func add(_ ms: Double) {
        counts[Self.bucket(for: ms)] += 1
        count += 1
        sum += ms
        if ms < minValue { minValue = ms }
        if ms > maxValue { maxValue = ms }
    }

    mutating func reset() {
        for i in counts.indices { counts[i] = 0 }
        count = 0
        sum = 0
        minValue = .infinity
        maxValue = 0
    }

    /// The value at fraction `p` (0...1), ranked like the sorted-array percentile the logger used before:
    /// the element at index min(n - 1, floor(n * p)) of the sorted intervals.
    func percentile(_ p: Double) -> Double {
        guard count > 0 else { return 0 }
        let rank = min(count - 1, Int((Double(count) * p).rounded(.down))) + 1
        var seen = 0
        for (i, n) in counts.enumerated() where n > 0 {
            seen += n
            if seen >= rank { return min(max(Self.representative(of: i), minValue), maxValue) }
        }
        return maxValue
    }

    static func bucket(for ms: Double) -> Int {
        guard ms >= lowestMs else { return 0 }
        let i = 1 + Int(log(ms / lowestMs) / log(growth))
        return min(i, bucketCount - 1)
    }

    /// Geometric middle of a bucket (bucket i >= 1 covers [lowest * g^(i-1), lowest * g^i)).
    /// The two end buckets have no middle: callers clamp to the exact min and max.
    static func representative(of bucket: Int) -> Double {
        if bucket == 0 { return 0 }
        if bucket == bucketCount - 1 { return .infinity }
        return lowestMs * pow(growth, Double(bucket) - 0.5)
    }
}

/// Records the time between frames so we can see jitter and late frames.
/// Thread-safe: `recordFrame` may be called from a render or output callback.
public final class FrameTimingLogger: @unchecked Sendable {
    private let lock = NSLock()
    private let targetMs: Double
    private let lateThresholdMs: Double
    private var intervals = IntervalHistogram()
    private var lateCount = 0
    private var lastNanos: UInt64?
    private var firstNanos: UInt64?
    private var lateList: [(atMs: Double, intervalMs: Double)] = []
    private let maxLateEvents = 200

    public init(targetFPS: Double) {
        precondition(targetFPS > 0, "targetFPS must be positive")
        self.targetMs = 1000.0 / targetFPS
        self.lateThresholdMs = targetMs * 1.5
    }

    /// Call once per frame. `nanos` defaults to the current monotonic time.
    public func recordFrame(at nanos: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        lock.lock()
        defer { lock.unlock() }
        if firstNanos == nil { firstNanos = nanos }
        if let last = lastNanos {
            let interval = Double(nanos &- last) / 1_000_000.0
            intervals.add(interval)
            if interval > lateThresholdMs {
                lateCount += 1
                if lateList.count < maxLateEvents {
                    lateList.append((Double(nanos &- firstNanos!) / 1_000_000.0, interval))
                }
            }
        }
        lastNanos = nanos
    }

    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        intervals.reset()
        lateCount = 0
        lastNanos = nil
        firstNanos = nil
        lateList.removeAll()
    }

    /// When late frames happened: milliseconds since the first recorded frame, and the interval.
    /// Capped at 200 entries.
    public func lateEvents() -> [(atMs: Double, intervalMs: Double)] {
        lock.lock()
        defer { lock.unlock() }
        return lateList
    }

    public func summary() -> FrameTimingSummary {
        // Computed under the lock (a walk over a few thousand buckets, only when a report is printed),
        // so the render thread's next `recordFrame` never has to copy the histogram.
        lock.lock()
        defer { lock.unlock() }
        guard intervals.count > 0 else {
            return FrameTimingSummary(frames: 0, targetMs: targetMs, meanMs: 0,
                                      p99Ms: 0, maxMs: 0, lateFrames: 0)
        }
        return FrameTimingSummary(
            frames: intervals.count + 1,
            targetMs: targetMs,
            meanMs: intervals.mean,
            p99Ms: intervals.percentile(0.99),
            maxMs: intervals.maxValue,
            lateFrames: lateCount
        )
    }
}
