// Objective-C++ wrapper around the Blackmagic DeckLink API (SDK 16.0): scheduled 1080p59.94 output
// of BGRA CVPixelBuffers on one connector.
//
// The SDK headers live in vendor/DeckLinkSDK/include (not committed, see docs/sdk-setup.md). Without
// them this file builds a stub that reports "SDK not installed".

#import "DeckLinkOutputBridge.h"

static NSString *const kDLErrorDomain = @"DeckLinkOutputBridge";

static NSError *DLMakeError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:kDLErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey : message}];
}

@interface DLDeviceInfo ()
@property (nonatomic, readwrite) NSInteger index;
@property (nonatomic, copy, readwrite) NSString *displayName;
@property (nonatomic, copy, readwrite) NSString *modelName;
@property (nonatomic, readwrite) BOOL canOutput;
@property (nonatomic, readwrite) BOOL canInput;
@property (nonatomic, readwrite) BOOL supports1080p5994;
@property (nonatomic, copy, readwrite) NSString *ioSupport;
@property (nonatomic, readwrite) int32_t outputQueryResult;
@property (nonatomic, readwrite) NSInteger subDeviceIndex;
@end
@implementation DLDeviceInfo
@end

@interface DLOutputCounters ()
@property (nonatomic, readwrite) uint64_t scheduled;
@property (nonatomic, readwrite) uint64_t completed;
@property (nonatomic, readwrite) uint64_t displayedLate;
@property (nonatomic, readwrite) uint64_t dropped;
@property (nonatomic, readwrite) uint64_t flushed;
@property (nonatomic, readwrite) uint32_t buffered;
@property (nonatomic, readwrite) uint32_t minBuffered;
@end
@implementation DLOutputCounters
@end

#if __has_include("DeckLinkAPI.h")

// This bridge speaks the DeckLink API 14.2.1 interfaces (the *_v14_2_1 headers in the SDK). They are
// understood by Desktop Video 14.x through 16.x drivers, so one build works on a 15.1 driver (the
// L252 Mac Studio) and on newer ones. The SDK 16.0 interfaces are not used because a 15.1 driver
// rejects them (E_NOINTERFACE).

#include <atomic>
#include <mutex>
#include <time.h>
#import "DeckLinkAPI.h"
#import "DeckLinkAPI_v14_2_1.h"
#include "OutputDiagnostics.h"

/// Hardware clock and completion timestamps are read in nanoseconds.
static const BMDTimeScale kNanoseconds = 1000000000LL;

static inline uint64_t NowNs() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static NSString *StringFromCF(CFStringRef s) {
    if (!s) return @"";
    return (__bridge_transfer NSString *)s;
}

static bool SameIID(REFIID a, REFIID b) {
    return memcmp(&a, &b, sizeof(REFIID)) == 0;
}

/// The Nth device the driver lists, or null. The caller releases it.
static IDeckLink *DeviceAtIndex(NSInteger index) {
    IDeckLinkIterator *iterator = CreateDeckLinkIteratorInstance_v14_2_1();
    if (!iterator) return nullptr;
    IDeckLink *found = nullptr;
    IDeckLink *device = nullptr;
    NSInteger i = 0;
    while (iterator->Next(&device) == S_OK) {
        if (i == index) {
            found = device;
            break;
        }
        device->Release();
        i++;
    }
    iterator->Release();
    return found;
}

/// A video frame that points straight at a CVPixelBuffer (no copy). The buffer holds packed 8-bit
/// 4:2:2 YUV ("2vuy": Cb Y0 Cr Y1) written by the compositor into a BGRA buffer half the frame's
/// width, so the frame is twice as wide as the buffer. The buffer stays locked and retained until
/// the card releases the frame.
class PixelBufferFrame : public IDeckLinkVideoFrame_v14_2_1 {
public:
    explicit PixelBufferFrame(CVPixelBufferRef buffer) : mBuffer((CVPixelBufferRef)CFRetain(buffer)), mRefCount(1) {
        CVPixelBufferLockBaseAddress(mBuffer, kCVPixelBufferLock_ReadOnly);
    }

    long GetWidth() override { return (long)CVPixelBufferGetWidth(mBuffer) * 2; }
    long GetHeight() override { return (long)CVPixelBufferGetHeight(mBuffer); }
    long GetRowBytes() override { return (long)CVPixelBufferGetBytesPerRow(mBuffer); }
    BMDPixelFormat GetPixelFormat() override { return bmdFormat8BitYUV; }
    BMDFrameFlags GetFlags() override { return bmdFrameFlagDefault; }
    HRESULT GetBytes(void **buffer) override {
        *buffer = CVPixelBufferGetBaseAddress(mBuffer);
        return *buffer ? S_OK : E_FAIL;
    }
    HRESULT GetTimecode(BMDTimecodeFormat, IDeckLinkTimecode **timecode) override {
        if (timecode) *timecode = nullptr;
        return S_FALSE;
    }
    HRESULT GetAncillaryData(IDeckLinkVideoFrameAncillary **ancillary) override {
        if (ancillary) *ancillary = nullptr;
        return S_FALSE;
    }

    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        CFUUIDBytes iunknown = CFUUIDGetUUIDBytes(IUnknownUUID);
        if (SameIID(iid, iunknown) || SameIID(iid, IID_IDeckLinkVideoFrame_v14_2_1)) {
            *ppv = static_cast<IDeckLinkVideoFrame_v14_2_1 *>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return ++mRefCount; }
    ULONG Release() override {
        ULONG n = --mRefCount;
        if (n == 0) delete this;
        return n;
    }

private:
    ~PixelBufferFrame() {
        CVPixelBufferUnlockBaseAddress(mBuffer, kCVPixelBufferLock_ReadOnly);
        CFRelease(mBuffer);
    }
    CVPixelBufferRef mBuffer;
    std::atomic<ULONG> mRefCount;
};

@class DeckLinkOutputBridge;

@interface DeckLinkOutputBridge ()
- (void)frameCompleted:(IDeckLinkVideoFrame_v14_2_1 *)frame result:(BMDOutputFrameCompletionResult)result;
@end

/// Receives frame-completion events from the card.
class OutputCallback : public IDeckLinkVideoOutputCallback_v14_2_1 {
public:
    explicit OutputCallback(DeckLinkOutputBridge *owner) : mOwner(owner), mRefCount(1) {}

    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        CFUUIDBytes iunknown = CFUUIDGetUUIDBytes(IUnknownUUID);
        if (SameIID(iid, iunknown) || SameIID(iid, IID_IDeckLinkVideoOutputCallback_v14_2_1)) {
            *ppv = static_cast<IDeckLinkVideoOutputCallback_v14_2_1 *>(this);
            AddRef();
            return S_OK;
        }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    ULONG AddRef() override { return ++mRefCount; }
    ULONG Release() override {
        ULONG n = --mRefCount;
        if (n == 0) delete this;
        return n;
    }

    HRESULT ScheduledFrameCompleted(IDeckLinkVideoFrame_v14_2_1 *frame, BMDOutputFrameCompletionResult result) override {
        [mOwner frameCompleted:frame result:result];
        return S_OK;
    }
    HRESULT ScheduledPlaybackHasStopped() override { return S_OK; }

private:
    ~OutputCallback() {}
    __unsafe_unretained DeckLinkOutputBridge *mOwner;
    std::atomic<ULONG> mRefCount;
};

@interface DeckLinkOutputBridge () {
    IDeckLink *_deckLink;
    IDeckLinkOutput_v14_2_1 *_output;
    OutputCallback *_callback;

    BMDTimeValue _frameDuration;
    BMDTimeScale _timeScale;
    NSInteger _depth;
    dispatch_semaphore_t _roomSignal;

    std::mutex _submitLock;       // serialises submitFrame and the playback start
    int64_t _nextFrame;
    bool _playing;
    std::atomic<bool> _started;

    std::atomic<uint64_t> _scheduled, _completed, _late, _dropped, _flushed;
    std::atomic<uint32_t> _minBuffered;

    // Driver-call timing (task: why four outputs on one card fail). Preallocated, lock-free.
    DLHistogram *_scheduleTime;   // time inside ScheduleVideoFrame
    DLHistogram *_waitTime;       // time inside waitForRoomWithTimeout (lead output only)
    DLStat *_bufferedAtSubmit;    // GetBufferedVideoFrameCount just before each ScheduleVideoFrame
    DLStat *_lateness;            // completion timestamp minus expected completion, ns (displayed frames)
    // Frames on the card: key = the frame object we scheduled, value = the end of its display slot in
    // stream time (ns), so the completion callback can compute lateness.
    DLSlotPool *_inFlight;
    std::atomic<uint64_t> _untracked;     // completions whose frame was not in _inFlight
    std::atomic<int64_t> _startHardwareNs; // hardware clock right after StartScheduledPlayback
    std::atomic<bool> _haveStartClock;
}
@end

@implementation DeckLinkOutputBridge

+ (NSArray<DLDeviceInfo *> *)listDevices {
    NSMutableArray<DLDeviceInfo *> *result = [NSMutableArray array];
    IDeckLinkIterator *iterator = CreateDeckLinkIteratorInstance_v14_2_1();
    if (!iterator) return result;

    IDeckLink *device = nullptr;
    NSInteger i = 0;
    while (iterator->Next(&device) == S_OK) {
        DLDeviceInfo *info = [[DLDeviceInfo alloc] init];
        info.index = i;

        CFStringRef name = nullptr;
        info.displayName = (device->GetDisplayName(&name) == S_OK) ? StringFromCF(name) : @"";
        name = nullptr;
        info.modelName = (device->GetModelName(&name) == S_OK) ? StringFromCF(name) : @"";
        info.ioSupport = @"n/a";
        info.subDeviceIndex = -1;

        IDeckLinkOutput_v14_2_1 *output = nullptr;
        HRESULT qhr = device->QueryInterface(IID_IDeckLinkOutput_v14_2_1, (void **)&output);
        info.outputQueryResult = (int32_t)qhr;
        if (qhr == S_OK && output) {
            info.canOutput = YES;
            struct { BMDPixelFormat format; const char *name; } formats[] = {
                {bmdFormat8BitYUV, "8bitYUV"}, {bmdFormat10BitYUV, "10bitYUV"},
                {bmdFormat8BitARGB, "ARGB"}, {bmdFormat8BitBGRA, "BGRA"}, {bmdFormat10BitRGB, "10bitRGB"},
            };
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            for (auto &f : formats) {
                BMDDisplayMode actual = bmdModeUnknown;
                bool supported = false;
                HRESULT hr = output->DoesSupportVideoMode(bmdVideoConnectionUnspecified, bmdModeHD1080p5994,
                                                          f.format, bmdNoVideoOutputConversion,
                                                          bmdSupportedVideoModeDefault, &actual, &supported);
                [parts addObject:[NSString stringWithFormat:@"%s=%@", f.name,
                                  hr == S_OK ? (supported ? @"yes" : @"no") : [NSString stringWithFormat:@"err%08X", (unsigned)hr]]];
                if (f.format == bmdFormat8BitYUV && hr == S_OK) info.supports1080p5994 = supported;
            }
            info.ioSupport = [parts componentsJoinedByString:@","];
            output->Release();
        }
        IDeckLinkInput_v14_2_1 *input = nullptr;
        if (device->QueryInterface(IID_IDeckLinkInput_v14_2_1, (void **)&input) == S_OK && input) {
            info.canInput = YES;
            input->Release();
        }
        [result addObject:info];
        device->Release();
        i++;
    }
    iterator->Release();
    return result;
}

- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                       error:(NSError **)error {
    self = [super init];
    if (!self) return nil;

    _depth = MAX((NSInteger)2, depth);
    _roomSignal = dispatch_semaphore_create(0);
    _started = false;
    _playing = false;
    _nextFrame = 0;
    _scheduled = _completed = _late = _dropped = _flushed = 0;
    _minBuffered = UINT32_MAX;
    _scheduleTime = dl_histogram_create();
    _waitTime = dl_histogram_create();
    _bufferedAtSubmit = dl_stat_create();
    _lateness = dl_stat_create();
    _inFlight = dl_slots_create(DL_SLOT_POOL_MAX);
    _untracked = 0;
    _startHardwareNs = 0;
    _haveStartClock = false;

    _deckLink = DeviceAtIndex(index);
    if (!_deckLink) {
        if (error) *error = DLMakeError(1, [NSString stringWithFormat:
            @"No DeckLink device at index %ld. Is Blackmagic Desktop Video installed? Try --list-decklink.", (long)index]);
        return nil;
    }

    CFStringRef name = nullptr;
    _deviceName = (_deckLink->GetDisplayName(&name) == S_OK) ? StringFromCF(name) : @"DeckLink";

    HRESULT qhr = _deckLink->QueryInterface(IID_IDeckLinkOutput_v14_2_1, (void **)&_output);
    if (qhr != S_OK || !_output) {
        if (error) *error = DLMakeError(2, [NSString stringWithFormat:
            @"%@ has no video output (result 0x%08X). Check that the connector is set to output in Desktop Video Setup.",
            _deviceName, (unsigned)qhr]);
        return nil;
    }

    BMDDisplayMode actual = bmdModeUnknown;
    bool supported = false;
    HRESULT hr = _output->DoesSupportVideoMode(bmdVideoConnectionUnspecified, bmdModeHD1080p5994,
                                               bmdFormat8BitYUV, bmdNoVideoOutputConversion,
                                               bmdSupportedVideoModeDefault, &actual, &supported);
    if (hr != S_OK || !supported) {
        if (error) *error = DLMakeError(4, [NSString stringWithFormat:
            @"%@ does not support 1080p59.94 8-bit YUV output (result 0x%08X, supported=%d). Run --list-decklink to see which pixel formats it accepts.",
            _deviceName, (unsigned)hr, (int)supported]);
        return nil;
    }

    IDeckLinkDisplayMode *mode = nullptr;
    if (_output->GetDisplayMode(bmdModeHD1080p5994, &mode) != S_OK || !mode) {
        if (error) *error = DLMakeError(5, @"Could not read the 1080p59.94 display mode.");
        return nil;
    }
    mode->GetFrameRate(&_frameDuration, &_timeScale);
    mode->Release();
    _frameRate = (double)_timeScale / (double)_frameDuration;
    return self;
}

- (BOOL)startOutputAndReturnError:(NSError **)error {
    if (_started) return YES;
    if (_output->EnableVideoOutput(bmdModeHD1080p5994, bmdVideoOutputFlagDefault) != S_OK) {
        if (error) *error = DLMakeError(10, [NSString stringWithFormat:
            @"EnableVideoOutput failed on %@. Is another application using this connector?", _deviceName]);
        return NO;
    }
    _callback = new OutputCallback(self);
    _output->SetScheduledFrameCompletionCallback(_callback);
    _nextFrame = 0;
    _playing = false;
    _started = true;
    return YES;
}

- (BOOL)submitFrame:(CVPixelBufferRef)pixelBuffer {
    if (!_started) return NO;
    std::lock_guard<std::mutex> guard(_submitLock);

    PixelBufferFrame *frame = new PixelBufferFrame(pixelBuffer);
    HRESULT hr = [self scheduleFrame:frame];
    frame->Release(); // on success the card holds its own reference until the frame completes
    if (hr != S_OK) return NO;

    _nextFrame++;
    _scheduled++;
    if (!_playing && _nextFrame >= _depth) {
        if (_output->StartScheduledPlayback(0, _timeScale, 1.0) == S_OK) {
            _playing = true;
            [self noteStartClock];
        }
    }
    return YES;
}

/// ScheduleVideoFrame at the next display time, with the driver-call measurements around it.
/// Called with _submitLock held.
- (HRESULT)scheduleFrame:(IDeckLinkVideoFrame_v14_2_1 *)frame {
    uint32_t buffered = 0;
    if (_output->GetBufferedVideoFrameCount(&buffered) == S_OK) dl_stat_record(_bufferedAtSubmit, buffered);

    BMDTimeValue displayTime = _nextFrame * _frameDuration;
    int slot = dl_slots_acquire(_inFlight);
    if (slot >= 0) {
        __int128 endNs = (__int128)(displayTime + _frameDuration) * kNanoseconds / _timeScale;
        dl_slots_set_value(_inFlight, slot, (int64_t)endNs);
        dl_slots_set_key(_inFlight, slot, frame);
    }
    uint64_t t0 = NowNs();
    HRESULT hr = _output->ScheduleVideoFrame(frame, displayTime, _frameDuration, _timeScale);
    dl_histogram_record_ns(_scheduleTime, NowNs() - t0);
    if (hr != S_OK && slot >= 0) {
        dl_slots_set_key(_inFlight, slot, nullptr);
        dl_slots_release(_inFlight, slot);
    }
    return hr;
}

/// Remember the hardware clock at playback start: stream time 0 is about here, so a frame's expected
/// completion is this plus the end of its display slot.
- (void)noteStartClock {
    BMDTimeValue hw = 0, inFrame = 0, perFrame = 0;
    if (_output->GetHardwareReferenceClock(kNanoseconds, &hw, &inFrame, &perFrame) == S_OK) {
        _startHardwareNs = hw;
        _haveStartClock = true;
    }
}

- (BOOL)waitForRoomWithTimeout:(NSInteger)milliseconds {
    uint64_t t0 = NowNs();
    BOOL room = [self waitForRoomUntimed:milliseconds];
    dl_histogram_record_ns(_waitTime, NowNs() - t0);
    return room;
}

- (BOOL)waitForRoomUntimed:(NSInteger)milliseconds {
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)milliseconds * NSEC_PER_MSEC);
    for (;;) {
        if (!_started) return NO;
        uint32_t buffered = 0;
        if (_output->GetBufferedVideoFrameCount(&buffered) == S_OK) {
            uint32_t seen = _minBuffered.load();
            while (buffered < seen && !_minBuffered.compare_exchange_weak(seen, buffered)) {}
            if (buffered < (uint32_t)_depth) return YES;
        }
        // No room yet. The completion callback can arrive just before the card's queue count drops,
        // so do not wait for another callback (that loses a whole frame): look again in 1 ms.
        // The semaphore also wakes this early when a frame completes.
        dispatch_time_t now = dispatch_time(DISPATCH_TIME_NOW, 0);
        if (now >= deadline) return NO;
        dispatch_time_t next = dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_MSEC);
        dispatch_semaphore_wait(_roomSignal, next < deadline ? next : deadline);
    }
}

- (void)frameCompleted:(IDeckLinkVideoFrame_v14_2_1 *)frame result:(BMDOutputFrameCompletionResult)result {
    int slot = dl_slots_find_in_use(_inFlight, frame);
    if (slot >= 0) {
        bool displayed = result == bmdOutputFrameCompleted || result == bmdOutputFrameDisplayedLate;
        BMDTimeValue doneNs = 0;
        if (displayed && _haveStartClock &&
            _output->GetFrameCompletionReferenceTimestamp(frame, kNanoseconds, &doneNs) == S_OK) {
            dl_stat_record(_lateness, doneNs - (_startHardwareNs + dl_slots_value(_inFlight, slot)));
        }
        dl_slots_set_key(_inFlight, slot, nullptr);
        dl_slots_release(_inFlight, slot);
    } else {
        _untracked++;
    }
    switch (result) {
        case bmdOutputFrameCompleted: _completed++; break;
        case bmdOutputFrameDisplayedLate: _late++; break;
        case bmdOutputFrameDropped: _dropped++; break;
        case bmdOutputFrameFlushed: _flushed++; break;
        default: break;
    }
    dispatch_semaphore_signal(_roomSignal);
}

- (void)stop {
    if (!_started.exchange(false)) return;
    if (_playing) {
        BMDTimeValue actualStop = 0;
        _output->StopScheduledPlayback(0, &actualStop, _timeScale);
        _playing = false;
    }
    _output->SetScheduledFrameCompletionCallback(nullptr);
    _output->DisableVideoOutput();
    if (_callback) {
        _callback->Release();
        _callback = nullptr;
    }
    dispatch_semaphore_signal(_roomSignal); // wake anyone waiting for room
}

- (DLOutputCounters *)counters {
    DLOutputCounters *c = [[DLOutputCounters alloc] init];
    c.scheduled = _scheduled;
    c.completed = _completed;
    c.displayedLate = _late;
    c.dropped = _dropped;
    c.flushed = _flushed;
    uint32_t buffered = 0;
    if (_output && _started && _output->GetBufferedVideoFrameCount(&buffered) == S_OK) {
        // Followers are only sampled here (the lead output is also sampled while waiting for room).
        uint32_t seen = _minBuffered.load();
        while (buffered < seen && !_minBuffered.compare_exchange_weak(seen, buffered)) {}
    }
    c.buffered = buffered;
    c.minBuffered = _minBuffered;
    return c;
}

- (void)resetStatistics {
    _scheduled = _completed = _late = _dropped = _flushed = 0;
    _minBuffered = UINT32_MAX;
    dl_histogram_reset(_scheduleTime);
    dl_histogram_reset(_waitTime);
    dl_stat_reset(_bufferedAtSubmit);
    dl_stat_reset(_lateness);
    _untracked = 0;
}

- (NSString *)driverSummary {
    DLHistogramSummary sched = dl_histogram_summary(_scheduleTime, 0.99);
    DLHistogramSummary wait = dl_histogram_summary(_waitTime, 0.99);
    DLStatSummary buffered = dl_stat_summary(_bufferedAtSubmit);
    DLStatSummary late = dl_stat_summary(_lateness);
    NSMutableString *line = [NSMutableString stringWithFormat:
        @"driver: schedule mean=%.3fms p99=%.3fms max=%.3fms", sched.meanMs, sched.percentileMs, sched.maxMs];
    if (wait.count > 0) {
        [line appendFormat:@" wait mean=%.3fms p99=%.3fms max=%.3fms", wait.meanMs, wait.percentileMs, wait.maxMs];
    } else {
        [line appendString:@" wait n/a"];
    }
    if (buffered.count > 0) {
        [line appendFormat:@" buffered mean=%.1f min=%lld", buffered.mean, (long long)buffered.min];
    } else {
        [line appendString:@" buffered n/a"];
    }
    if (late.count > 0) {
        [line appendFormat:@" lateness mean=%+.3fms min=%+.3fms max=%+.3fms (n=%llu)",
         late.mean / 1e6, (double)late.min / 1e6, (double)late.max / 1e6, (unsigned long long)late.count];
    } else {
        [line appendString:@" lateness n/a"];
    }
    uint64_t untracked = _untracked;
    if (untracked > 0) [line appendFormat:@" untracked=%llu", (unsigned long long)untracked];
    return line;
}

- (void)dealloc {
    [self stop];
    if (_output) _output->Release();
    if (_deckLink) _deckLink->Release();
    dl_histogram_destroy(_scheduleTime);
    dl_histogram_destroy(_waitTime);
    dl_stat_destroy(_bufferedAtSubmit);
    dl_stat_destroy(_lateness);
    dl_slots_destroy(_inFlight);
}

@end

#else // SDK headers not present: stub that explains what is missing

@implementation DeckLinkOutputBridge

+ (NSArray<DLDeviceInfo *> *)listDevices {
    return @[];
}

- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                       error:(NSError **)error {
    if (error) *error = DLMakeError(100, @"Built without the DeckLink SDK. See docs/sdk-setup.md.");
    return nil;
}

- (BOOL)startOutputAndReturnError:(NSError **)error { return NO; }
- (BOOL)submitFrame:(CVPixelBufferRef)pixelBuffer { return NO; }
- (BOOL)waitForRoomWithTimeout:(NSInteger)milliseconds { return NO; }
- (void)stop {}
- (DLOutputCounters *)counters { return [[DLOutputCounters alloc] init]; }
- (void)resetStatistics {}
- (NSString *)driverSummary { return @"driver: n/a (built without the DeckLink SDK)"; }

@end

#endif
