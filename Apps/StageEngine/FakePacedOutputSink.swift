import CoreVideo
import Dispatch
import Engine
import Foundation

/// A software stand-in for one DeckLink SDI output, for running the paced render loops with no hardware
/// (`--fake-outputs N`). It is NOT a model of the card's timing or failure modes: it exists so the
/// same render thread that real cards drive can run for hours on a laptop (memory soaks, CPU profiles),
/// and so overload handling can be tested with a deliberately slow output (`--fake-slow-factor`).
///
/// Behaves like `DeckLinkOutputSink` as far as the runners can see:
/// - frames are queued; "playback" starts once `depth` frames are queued, as in `DeckLinkOutputBridge`;
/// - from then on a GCD timer takes one frame off the queue per tick and releases its pixel buffer, as
///   the card does when a frame completes. The tick is one frame (1/59.94, 1/29.97 or 1/30 s), times `slowFactor` for a slow output;
/// - every queued frame has a display slot (frame k of the stream ends at playback start + (k+1) frames),
///   and its lateness is the time it is taken off the queue minus the end of its slot, as the bridge
///   measures it on the card;
/// - `waitForRoom` returns once fewer than `depth` frames are queued, looking again every 1 ms and
///   waking early when a frame completes (same loop as the bridge);
/// - counters: `completed` per frame shown, `late` when a tick finds the queue empty (the card would
///   repeat a frame; the stream then moves on by one slot), `flushed` for frames still queued at stop.
///   A slow output (slowFactor != 1) also counts a shown frame as `late` instead of `completed` when it
///   is more than half a frame late: that reproduces the Studio overload signature (completed=0, late for
///   every frame, lateness growing, queue full). `dropped` stays 0;
/// - `recoverFromOverload` drops the queue (counted as `recovered`) and stops the clock; the next `depth`
///   submits pre-roll from slot 0 and the clock restarts, as the bridge restarts scheduled playback.
final class FakePacedOutputSink: PacedOutputSink {
    let name: String
    let frameRate: Double
    let rate: OutputFrameRate
    let targetDepth: Int
    /// 1.0 = real time; 1.2 = the fake card shows a frame every 1.2 frame times.
    let slowFactor: Double
    var preferredFormat: OutputPixelFormat { .yuv8 }

    private struct Queued {
        let frame: CVPixelBuffer
        let slot: Int64
    }

    private let lock = NSLock()
    private var queue: [Queued] = []
    private var started = false
    private var playing = false
    private var scheduled: UInt64 = 0
    private var completed: UInt64 = 0
    private var late: UInt64 = 0
    private var flushed: UInt64 = 0
    private var recovered: UInt64 = 0
    private var recoveries: UInt64 = 0
    private var minBuffered = Int.max
    private var nextSlot: Int64 = 0
    /// Uptime (ns) of slot 0's start: when the clock started.
    private var playStartNs: UInt64 = 0
    private var lastLatenessMs: Double?
    /// Clock starts (first start plus restarts after recoveries), reported as `playbackStarts`.
    private var playbackStarts: UInt64 = 0
    /// Bumped on every clock start, so a tick from a cancelled timer is ignored.
    private var generation: UInt64 = 0
    private let frameNs: UInt64
    private let roomSignal = DispatchSemaphore(value: 0)
    private let clockQueue: DispatchQueue
    private var clock: DispatchSourceTimer?

    init(index: Int, depth: Int, slowFactor: Double = 1.0, rate: OutputFrameRate = .default) {
        targetDepth = depth
        self.rate = rate
        frameRate = rate.framesPerSecond
        self.slowFactor = slowFactor
        frameNs = UInt64((1_000_000_000.0 / frameRate).rounded())
        let slow = slowFactor == 1.0 ? "" : String(format: ", slow x%.2f", slowFactor)
        name = "fake output \(index) (no hardware, depth \(depth)\(slow))"
        clockQueue = DispatchQueue(label: "stage.fake-output.\(index)", qos: .userInteractive)
    }

    var bufferedFrames: Int {
        lock.lock()
        defer { lock.unlock() }
        return queue.count
    }

    func start() throws {
        lock.lock()
        started = true
        lock.unlock()
    }

    func submit(_ frame: CVPixelBuffer) {
        lock.lock()
        guard started else { lock.unlock(); return }
        queue.append(Queued(frame: frame, slot: nextSlot))
        nextSlot += 1
        scheduled += 1
        let startPlayback = !playing && queue.count >= targetDepth
        if startPlayback { playing = true }
        lock.unlock()
        if startPlayback { startClock() }
    }

    func waitForRoom(timeoutMs: Int) -> Bool {
        let deadline = DispatchTime.now() + .milliseconds(timeoutMs)
        while true {
            lock.lock()
            guard started else { lock.unlock(); return false }
            let buffered = queue.count
            if buffered < minBuffered { minBuffered = buffered }
            lock.unlock()
            if buffered < targetDepth { return true }
            let now = DispatchTime.now()
            if now >= deadline { return false }
            let next = now + .milliseconds(1)
            _ = roomSignal.wait(timeout: next < deadline ? next : deadline)
        }
    }

    func stop() {
        lock.lock()
        guard started else { lock.unlock(); return }
        started = false
        playing = false
        flushed += UInt64(queue.count)
        queue.removeAll()
        let timer = clock
        clock = nil
        lock.unlock()
        timer?.cancel()
        roomSignal.signal()
    }

    func resetStatistics() {
        lock.lock()
        defer { lock.unlock() }
        scheduled = 0
        completed = 0
        late = 0
        flushed = 0
        recovered = 0
        recoveries = 0
        minBuffered = Int.max
    }

    func statusSummary() -> String {
        lock.lock()
        defer { lock.unlock() }
        let buffered = queue.count
        if started && buffered < minBuffered { minBuffered = buffered }
        let low = minBuffered == Int.max ? "n/a" : "\(minBuffered)"
        return "fake: scheduled=\(scheduled) completed=\(completed) late=\(late) "
            + "dropped=0 flushed=\(flushed) buffered=\(buffered) lowestBuffered=\(low)/\(targetDepth)"
    }

    func healthSample() -> OutputHealthSample? {
        lock.lock()
        defer { lock.unlock() }
        return OutputHealthSample(scheduled: scheduled, completed: completed, late: late, dropped: 0,
                                  buffered: queue.count, latenessMs: lastLatenessMs, playbackStarts: playbackStarts)
    }

    func recoverFromOverload() -> Int? {
        lock.lock()
        guard started, playing else { lock.unlock(); return nil }
        let queued = queue.count
        recovered += UInt64(queued)
        recoveries += 1
        queue.removeAll()
        playing = false
        nextSlot = 0
        lastLatenessMs = nil
        let timer = clock
        clock = nil
        lock.unlock()
        timer?.cancel()
        roomSignal.signal()
        return queued
    }

    var recoveredFrames: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return recovered
    }

    /// The fake card's clock: one frame shown (and released) every frame time times `slowFactor`.
    private func startClock() {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: clockQueue)
        let interval = Int((Double(frameNs) * slowFactor).rounded())
        lock.lock()
        guard started else { lock.unlock(); return }
        generation &+= 1
        let gen = generation
        playStartNs = DispatchTime.now().uptimeNanoseconds
        playbackStarts += 1
        clock = timer
        lock.unlock()
        timer.schedule(deadline: .now() + .nanoseconds(interval), repeating: .nanoseconds(interval),
                       leeway: .nanoseconds(0))
        // GCD merges timer fires that were delivered late into one event (`data` > 1). A card's clock
        // does not skip slots, so show one frame per fire.
        timer.setEventHandler { [weak self, weak timer] in
            let fires = max(1, Int(timer?.data ?? 1))
            for _ in 0..<fires { self?.tick(generation: gen) }
        }
        timer.resume()
    }

    /// Show the next frame: its pixel buffer is released back to the compositor's pool, as the card
    /// releases a frame when it completes.
    private func tick(generation gen: UInt64) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard gen == generation, playing else { lock.unlock(); return }
        if !queue.isEmpty {
            let shown = queue.removeFirst()
            let slotEnd = playStartNs &+ UInt64(shown.slot + 1) &* frameNs
            let latenessMs = (Double(now) - Double(slotEnd)) / 1_000_000.0
            lastLatenessMs = latenessMs
            if slowFactor != 1.0 && latenessMs > Double(frameNs) / 2_000_000.0 {
                late += 1
            } else {
                completed += 1
            }
        } else if started {
            late += 1
            playStartNs &+= frameNs   // the card repeated a frame: the stream moves on by one slot
        }
        lock.unlock()
        roomSignal.signal()
    }
}
