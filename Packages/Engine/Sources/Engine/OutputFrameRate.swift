import Foundation

/// The output frame rate of a run. One rate applies to every output of a run (all screens share it).
///
/// 1080p only: 59.94, 29.97 and 30. The DeckLink display mode each one maps to lives in the DeckLink
/// bridge, not here, so the Engine package has no vendor constants.
public enum OutputFrameRate: String, Equatable, Hashable, Sendable, CaseIterable {
    case fps5994 = "5994"
    case fps2997 = "2997"
    case fps30 = "30"

    /// The rate every run uses when no `--frame-rate` is given.
    public static let `default` = OutputFrameRate.fps5994

    /// The `--frame-rate` token: `5994`, `2997` or `30`.
    public var token: String { rawValue }

    public init?(token: String) { self.init(rawValue: token) }

    /// Ticks per second of the DeckLink schedule clock: `frameDuration` is in these units.
    public var timeScale: Int64 {
        switch self {
        case .fps5994: return 60000
        case .fps2997: return 30000
        case .fps30: return 30
        }
    }

    /// Length of one frame in `timeScale` units (1001/60000 s, 1001/30000 s, 1/30 s).
    public var frameDuration: Int64 {
        switch self {
        case .fps5994, .fps2997: return 1001
        case .fps30: return 1
        }
    }

    /// Exact rate: `timeScale / frameDuration`.
    public var framesPerSecond: Double { Double(timeScale) / Double(frameDuration) }

    /// Length of one frame in seconds.
    public var frameSeconds: Double { Double(frameDuration) / Double(timeScale) }

    /// Length of one frame in milliseconds (16.683, 33.367, 33.333).
    public var frameMs: Double { frameSeconds * 1000.0 }

    /// For logs and reports: "1080p59.94", "1080p29.97", "1080p30".
    public var displayName: String {
        switch self {
        case .fps5994: return "1080p59.94"
        case .fps2997: return "1080p29.97"
        case .fps30: return "1080p30"
        }
    }

    /// The rate part only: "59.94", "29.97", "30".
    public var shortName: String {
        switch self {
        case .fps5994: return "59.94"
        case .fps2997: return "29.97"
        case .fps30: return "30"
        }
    }

    /// Output capacity cost of one output at this rate, in units of a 1080p59.94 output (1.0, 0.5, 0.5).
    public var capacityUnits: Double { framesPerSecond > 45 ? 1.0 : 0.5 }

    /// The rate closest to `fps` (a sink's reported frame rate), for tests and diagnostics.
    public static func nearest(to fps: Double) -> OutputFrameRate {
        allCases.min { abs($0.framesPerSecond - fps) < abs($1.framesPerSecond - fps) }!
    }
}
