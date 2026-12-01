// Objective-C interface to the Blackmagic DeckLink API (SDK 16.0).
// The implementation is Objective-C++ in DeckLinkOutputBridge.mm. This header is plain Objective-C
// so Swift can import it through the bridging header.

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// The output frame rate (1080p only), one per run. Matches `OutputFrameRate` in the Engine package.
typedef NS_ENUM(NSInteger, DLOutputRate) {
    DLOutputRate5994 = 0,   // bmdModeHD1080p5994
    DLOutputRate2997 = 1,   // bmdModeHD1080p2997
    DLOutputRate30 = 2,     // bmdModeHD1080p30
};

/// One DeckLink device as the driver lists it. On a Duo 2 each SDI connector is its own device.
@interface DLDeviceInfo : NSObject
@property (nonatomic, readonly) NSInteger index;
@property (nonatomic, copy, readonly) NSString *displayName;
@property (nonatomic, copy, readonly) NSString *modelName;
/// The device can currently be used for video output.
@property (nonatomic, readonly) BOOL canOutput;
/// The device can currently be used for video capture (its connector is set to input).
@property (nonatomic, readonly) BOOL canInput;
/// The device accepts 1080p59.94 output with 8-bit YUV frames.
@property (nonatomic, readonly) BOOL supports1080p5994;
/// The same for 1080p29.97 and 1080p30 (8-bit YUV).
@property (nonatomic, readonly) BOOL supports1080p2997;
@property (nonatomic, readonly) BOOL supports1080p30;
/// What the hardware can do on this connector: "capture", "playback", both, or "unknown".
@property (nonatomic, copy, readonly) NSString *ioSupport;
/// Result code from asking the device for its output interface (0 = success).
@property (nonatomic, readonly) int32_t outputQueryResult;
/// Sub-device index reported by the driver, or -1.
@property (nonatomic, readonly) NSInteger subDeviceIndex;
@end

/// Counters from the card's scheduled playback.
@interface DLOutputCounters : NSObject
@property (nonatomic, readonly) uint64_t scheduled;
@property (nonatomic, readonly) uint64_t completed;
@property (nonatomic, readonly) uint64_t displayedLate;
@property (nonatomic, readonly) uint64_t dropped;
@property (nonatomic, readonly) uint64_t flushed;
/// Frames currently queued on the card.
@property (nonatomic, readonly) uint32_t buffered;
/// Lowest queue level seen since the last reset (UINT32_MAX if never sampled). The closer to 0, the
/// closer the output came to running dry.
@property (nonatomic, readonly) uint32_t minBuffered;
/// Frames skipped by overload recoveries: flushed by StopScheduledPlayback while the output was running,
/// plus submits refused while playback was stopping. Not included in `flushed`.
@property (nonatomic, readonly) uint64_t recovered;
/// Overload recoveries (`recoverFromOverload`) since the last reset.
@property (nonatomic, readonly) uint64_t recoveries;
/// Lateness of the most recently displayed frame, in ms (see `driverSummary`); valid when `hasLateness`.
/// ABSOLUTE: it carries a constant offset between the sub-device's clocks (about 1.25e8 ms on the Studio),
/// so only its change within one playback start means anything. Never compare it with a threshold.
@property (nonatomic, readonly) double lastLatenessMs;
@property (nonatomic, readonly) BOOL hasLateness;
/// Times scheduled playback started (first start plus every restart after a recovery). Each start takes a
/// new start clock, so the lateness offset changes with it.
@property (nonatomic, readonly) uint64_t playbackStarts;
@end

/// How frames reach the card (`--decklink-frames`). An experiment for the four-outputs-per-card limit;
/// queue depth, pacing and counters are the same in every mode.
typedef NS_ENUM(NSInteger, DLFrameMode) {
    /// Today's behaviour: every submit wraps the compositor's CVPixelBuffer in a new frame object that
    /// points at its memory (no copy). The driver sees a different buffer each frame.
    DLFrameModeWrap = 0,
    /// The output pre-creates a ring of depth + 2 frames with IDeckLinkOutput::CreateVideoFrame (memory
    /// the driver allocates itself), and each submit copies the YUV bytes into a free ring frame.
    DLFrameModeCreate = 1,
    /// As `create`, but the ring's memory comes from our IDeckLinkMemoryAllocator: depth + 2 page-aligned
    /// buffers allocated once and never freed, so the driver sees the same addresses for the whole run.
    DLFrameModeAlloc = 2,
};

@class DeckLinkOutputBridge;

/// `--decklink-start together`: the outputs in a group do not start playback on their own when their
/// queue reaches `depth`. Each one reports ready instead; when the last one is ready, that thread calls
/// StartScheduledPlayback(0, ...) on every output back to back (each in its own device's clock) and
/// logs the clock reading taken right after each start. If some output is still not ready 2 s after
/// the first one was, the ready ones are started anyway (logged) so the run cannot hang.
@interface DLStartGroup : NSObject
@end

/// Scheduled 1080p video output (59.94, 29.97 or 30) on one DeckLink connector.
///
/// Frames are scheduled ahead of time on the card's own clock. `depth` frames are queued before
/// playback starts, and `waitForRoomWithTimeout:` blocks until the card has consumed one, which
/// is how the render loop gets paced by the hardware.
@interface DeckLinkOutputBridge : NSObject

+ (NSArray<DLDeviceInfo *> *)listDevices;

- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                       error:(NSError * _Nullable * _Nullable)error;

- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                   frameMode:(DLFrameMode)frameMode
                                       error:(NSError * _Nullable * _Nullable)error;

/// As above, at the given output rate (the other initialisers use 1080p59.94). Fails with a message that
/// names the rate and the card when the card does not support it in 8-bit YUV.
- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                   frameMode:(DLFrameMode)frameMode
                                        rate:(DLOutputRate)rate
                                       error:(NSError * _Nullable * _Nullable)error;

@property (nonatomic, readonly) DLOutputRate rate;

@property (nonatomic, readonly) DLFrameMode frameMode;

/// Join a start group (`--decklink-start together`). Call before `startOutputAndReturnError:`.
- (void)joinStartGroup:(DLStartGroup *)group;

@property (nonatomic, readonly) double frameRate;
@property (nonatomic, copy, readonly) NSString *deviceName;

- (BOOL)startOutputAndReturnError:(NSError * _Nullable * _Nullable)error;

/// Schedule one frame at the next display time. The buffer holds packed 8-bit 4:2:2 YUV ("2vuy") in
/// a BGRA buffer half the frame width (see `OutputPixelFormat.yuv8`). Playback starts once `depth` frames are queued.
/// Returns NO if the frame could not be scheduled.
- (BOOL)submitFrame:(CVPixelBufferRef)pixelBuffer;

/// Block until fewer than `depth` frames are queued, or the timeout passes. NO on timeout or stop.
- (BOOL)waitForRoomWithTimeout:(NSInteger)milliseconds;

- (void)stop;

/// Overload recovery: StopScheduledPlayback(0) (the driver flushes every queued frame, reported as
/// `recovered`), then the next `depth` submits pre-roll again from stream time 0 and playback restarts,
/// exactly as at the first start. Submits made before the driver reports ScheduledPlaybackHasStopped
/// are refused and counted as `recovered`. Returns the frames that were queued, or -1 if the output was
/// not playing.
- (NSInteger)recoverFromOverload;

- (DLOutputCounters *)counters;

/// Zero the counters and the low-water mark (call after warm-up).
- (void)resetStatistics;

/// One report line of driver-call timing since the last reset: time inside ScheduleVideoFrame and
/// waitForRoomWithTimeout (mean, p99, max), the card's queue level at each submit (mean, min), and the
/// lateness of displayed frames (completion timestamp from GetFrameCompletionReferenceTimestamp minus
/// the hardware clock at playback start plus the end of the frame's display slot). The lateness is printed
/// relative to the first displayed frame after the latest playback start (`lateness rel ...`, near 0 on a
/// healthy output); the absolute mean follows as `abs mean=` for clock diagnostics only (on the Studio it
/// is a constant of about 1.25e8 ms per sub-device and means nothing as "how late").
- (NSString *)driverSummary;

@end

NS_ASSUME_NONNULL_END
