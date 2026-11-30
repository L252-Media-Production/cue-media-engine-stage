import CoreVideo
import Dispatch
import Engine
import Foundation

/// A software stand-in for one DeckLink SDI output, for running the paced render loops with no hardware
/// (`--fake-outputs N`). It is NOT a model of the card's timing or failure modes: it exists so the
/// same render thread that real cards drive can run for hours on a laptop (memory soaks, CPU profiles).
///
/// Behaves like `DeckLinkOutputSink` as far as the runners can see:
/// - frames are queued; "playback" starts once `depth` frames are queued, as in `DeckLinkOutputBridge`;
/// - from then on a 59.94 Hz GCD timer takes one frame off the queue per tick and releases its pixel
///   buffer, as the card does when a frame completes;
/// - `waitForRoom` returns once fewer than `depth` frames are queued, looking again every 1 ms and
///   waking early when a frame completes (same loop as the bridge);
/// - counters: `completed` per frame shown, `late` when a tick finds the queue empty (the card would
///   repeat a frame), `flushed` for frames still queued at stop. `dropped` stays 0.
final class FakePacedOutputSink: PacedOutputSink {
    let name: String
    let frameRate = 60000.0 / 1001.0
    let targetDepth: Int
    var preferredFormat: OutputPixelFormat { .yuv8 }

    private let lock = NSLock()
    private var queue: [CVPixelBuffer] = []
    private var started = false
    private var playing = false
    private var scheduled: UInt64 = 0
    private var completed: UInt64 = 0
    private var late: UInt64 = 0
    private var flushed: UInt64 = 0
    private var minBuffered = Int.max
    private let roomSignal = DispatchSemaphore(value: 0)
    private let clockQueue: DispatchQueue
    private var clock: DispatchSourceTimer?

    init(index: Int, depth: Int) {
        targetDepth = depth
        name = "fake output \(index) (no hardware, depth \(depth))"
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
        queue.append(frame)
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

    /// The fake card's clock: one frame shown (and released) every 1/59.94 s.
    private func startClock() {
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: clockQueue)
        let interval = Int((1_000_000_000.0 / frameRate).rounded())
        timer.schedule(deadline: .now() + .nanoseconds(interval), repeating: .nanoseconds(interval),
                       leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in self?.tick() }
        lock.lock()
        if started { clock = timer } else { lock.unlock(); return }
        lock.unlock()
        timer.resume()
    }

    /// Show the next frame: its pixel buffer is released back to the compositor's pool, as the card
    /// releases a frame when it completes.
    private func tick() {
        lock.lock()
        if !queue.isEmpty {
            queue.removeFirst()
            completed += 1
        } else if started {
            late += 1
        }
        lock.unlock()
        roomSignal.signal()
    }
}
