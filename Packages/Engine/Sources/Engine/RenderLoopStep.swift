import Foundation

/// What a render loop does after one iteration. The iteration's work runs inside its own
/// `autoreleasepool` (a raw `Thread` only drains its pool when the thread exits, so a loop that runs
/// for hours would otherwise keep every autoreleased Metal encoder and descriptor alive); the sleep
/// happens after the pool has drained.
enum RenderLoopStep {
    /// Go straight round the loop again.
    case next
    /// Sleep this many seconds, then go round again.
    case sleep(TimeInterval)
}
