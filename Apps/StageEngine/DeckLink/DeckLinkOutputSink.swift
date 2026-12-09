import CoreVideo
import Engine
import Foundation

/// SDI output through one DeckLink connector, paced by the card's own clock (1080p59.94, 29.97 or 30).
final class DeckLinkOutputSink: PacedOutputSink {
    let name: String
    let frameRate: Double
    let rate: OutputFrameRate

    private let bridge: DeckLinkOutputBridge
    let targetDepth: Int
    var bufferedFrames: Int { Int(bridge.counters().buffered) }

    /// DeckLink SDI outputs take YUV, not BGRA.
    var preferredFormat: OutputPixelFormat { .yuv8 }

    /// - Parameters:
    ///   - deviceIndex: position in the driver's device list (see `--list-decklink`).
    ///   - depth: frames queued on the card before playback starts and kept ahead of it.
    ///   - frameMode: how frames reach the card (`--decklink-frames`, see `DLFrameMode`); `.wrap` is the default.
    ///   - startGroup: `--decklink-start together` (all outputs in the group start back to back); nil starts
    ///     this output on its own once its queue is full, as before.
    ///   - rate: the run's output frame rate (`--frame-rate`); fails with a message naming the card if it
    ///     does not support it in 8-bit YUV.
    init(deviceIndex: Int, depth: Int, frameMode: DLFrameMode = .wrap, startGroup: DLStartGroup? = nil,
         rate: OutputFrameRate = .default) throws {
        bridge = try DeckLinkOutputBridge(deviceIndex: deviceIndex, depth: depth, frameMode: frameMode,
                                          rate: rate.dlRate)
        self.rate = rate
        if let startGroup { bridge.join(startGroup) }
        targetDepth = depth
        name = "\(bridge.deviceName) (index \(deviceIndex), depth \(depth))"
        frameRate = bridge.frameRate
    }

    func start() throws {
        try bridge.startOutput()
    }

    func submit(_ frame: CVPixelBuffer) {
        _ = bridge.submitFrame(frame)
    }

    func stop() {
        bridge.stop()
    }

    func waitForRoom(timeoutMs: Int) -> Bool {
        bridge.waitForRoom(withTimeout: timeoutMs)
    }

    func resetStatistics() {
        bridge.resetStatistics()
    }

    func statusSummary() -> String {
        let c = bridge.counters()
        let low = c.minBuffered == UInt32.max ? "n/a" : "\(c.minBuffered)"
        return "card: scheduled=\(c.scheduled) completed=\(c.completed) late=\(c.displayedLate) "
            + "dropped=\(c.dropped) flushed=\(c.flushed) buffered=\(c.buffered) lowestBuffered=\(low)/\(targetDepth)"
    }

    func diagnosticLines() -> [String] {
        [bridge.driverSummary()]
    }

    func healthSample() -> OutputHealthSample? {
        let c = bridge.counters()
        return OutputHealthSample(scheduled: c.scheduled, completed: c.completed, late: c.displayedLate,
                                  dropped: c.dropped, buffered: Int(c.buffered),
                                  latenessMs: c.hasLateness ? c.lastLatenessMs : nil,
                                  playbackStarts: c.playbackStarts)
    }

    func recoverFromOverload() -> Int? {
        let queued = bridge.recoverFromOverload()
        return queued < 0 ? nil : queued
    }

    var recoveredFrames: UInt64 { bridge.counters().recovered }
}

extension OutputFrameRate {
    /// The DeckLink display mode this rate maps to (the constants stay in the bridge).
    var dlRate: DLOutputRate {
        switch self {
        case .fps5994: return .rate5994
        case .fps2997: return .rate2997
        case .fps30: return .rate30
        }
    }
}
