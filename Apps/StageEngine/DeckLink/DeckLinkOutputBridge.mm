// Objective-C++ wrapper around the Blackmagic DeckLink API (SDK 16.0): scheduled 1080p output (59.94, 29.97, 30)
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
@property (nonatomic, readwrite) BOOL supports1080p2997;
@property (nonatomic, readwrite) BOOL supports1080p30;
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
@property (nonatomic, readwrite) uint64_t recovered;
@property (nonatomic, readwrite) uint64_t recoveries;
@property (nonatomic, readwrite) double lastLatenessMs;
@property (nonatomic, readwrite) BOOL hasLateness;
@property (nonatomic, readwrite) uint64_t playbackStarts;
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
#include <vector>
#import "DeckLinkAPI.h"
#import "DeckLinkAPI_v14_2_1.h"
#import "DeckLinkAPI_v15_3_1.h"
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

/// A four-character code ('Hp59', '2vuy') as text, or hex if it is not printable.
static NSString *FourCC(uint32_t code) {
    char c[5] = {(char)(code >> 24), (char)(code >> 16), (char)(code >> 8), (char)code, 0};
    for (int i = 0; i < 4; i++) {
        if (c[i] < 32 || c[i] > 126) return [NSString stringWithFormat:@"0x%08X", code];
    }
    return [NSString stringWithUTF8String:c];
}

/// Read-only status and attribute queries for one device, for the start-up log. A 15.x driver answers
/// the *_v15_3_1 interfaces and a 16.x driver the current ones; both are tried and every query is
/// optional (a failed query prints "n/a", never an error).
class DeviceQueries {
public:
    explicit DeviceQueries(IDeckLink *device) {
        if (!device) return;
        if (device->QueryInterface(IID_IDeckLinkStatus_v15_3_1, (void **)&mStatusOld) != S_OK) mStatusOld = nullptr;
        if (!mStatusOld && device->QueryInterface(IID_IDeckLinkStatus, (void **)&mStatus) != S_OK) mStatus = nullptr;
        if (device->QueryInterface(IID_IDeckLinkProfileAttributes_v15_3_1, (void **)&mAttrOld) != S_OK) mAttrOld = nullptr;
        if (!mAttrOld && device->QueryInterface(IID_IDeckLinkProfileAttributes, (void **)&mAttr) != S_OK) mAttr = nullptr;
    }
    ~DeviceQueries() {
        if (mStatusOld) mStatusOld->Release();
        if (mStatus) mStatus->Release();
        if (mAttrOld) mAttrOld->Release();
        if (mAttr) mAttr->Release();
    }
    bool hasStatus() const { return mStatusOld || mStatus; }
    bool statusInt(BMDDeckLinkStatusID id, int64_t *value) {
        if (mStatusOld) return mStatusOld->GetInt(id, value) == S_OK;
        if (mStatus) return mStatus->GetInt(id, value) == S_OK;
        return false;
    }
    bool attributeInt(BMDDeckLinkAttributeID id, int64_t *value) {
        if (mAttrOld) return mAttrOld->GetInt(id, value) == S_OK;
        if (mAttr) return mAttr->GetInt(id, value) == S_OK;
        return false;
    }
    NSString *statusText(BMDDeckLinkStatusID id, bool fourCC) {
        int64_t v = 0;
        if (!statusInt(id, &v)) return @"n/a";
        return fourCC ? FourCC((uint32_t)v) : [NSString stringWithFormat:@"%lld", (long long)v];
    }
    NSString *attributeHex(BMDDeckLinkAttributeID id) {
        int64_t v = 0;
        if (!attributeInt(id, &v)) return @"n/a";
        return [NSString stringWithFormat:@"0x%llX", (unsigned long long)v];
    }
    NSString *attributeText(BMDDeckLinkAttributeID id) {
        int64_t v = 0;
        if (!attributeInt(id, &v)) return @"n/a";
        return [NSString stringWithFormat:@"%lld", (long long)v];
    }

private:
    IDeckLinkStatus_v15_3_1 *mStatusOld = nullptr;
    IDeckLinkStatus *mStatus = nullptr;
    IDeckLinkProfileAttributes_v15_3_1 *mAttrOld = nullptr;
    IDeckLinkProfileAttributes *mAttr = nullptr;
};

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

/// `--decklink-frames alloc`: serves the driver's frame buffers from a fixed set of page-aligned buffers
/// (a DLBufferPool) that are allocated once, before output starts, and never freed while the output
/// exists. The driver therefore sees the same addresses for every frame of the run.
///
/// Thread safety: AllocateBuffer and ReleaseBuffer may be called from any driver thread; the pool is
/// lock-free. Commit and Decommit only count calls: the memory stays allocated either way (that is the
/// point of the experiment). The pool is unmapped when the last reference is released.
class PoolAllocator final : public IDeckLinkMemoryAllocator_v14_2_1 {
public:
    PoolAllocator(DLBufferPool *pool) : mPool(pool), mRefCount(1) {}

    HRESULT AllocateBuffer(uint32_t bufferSize, void **allocatedBuffer) override {
        if (!allocatedBuffer) return E_INVALIDARG;
        uint32_t seen = mLargestRequest.load();
        while (bufferSize > seen && !mLargestRequest.compare_exchange_weak(seen, bufferSize)) {}
        *allocatedBuffer = dl_buffers_allocate(mPool, bufferSize);
        return *allocatedBuffer ? S_OK : E_OUTOFMEMORY;
    }
    HRESULT ReleaseBuffer(void *buffer) override {
        return dl_buffers_release(mPool, buffer) ? S_OK : E_INVALIDARG;
    }
    HRESULT Commit() override { mCommits++; return S_OK; }
    HRESULT Decommit() override { mDecommits++; return S_OK; }

    HRESULT QueryInterface(REFIID iid, LPVOID *ppv) override {
        CFUUIDBytes iunknown = CFUUIDGetUUIDBytes(IUnknownUUID);
        if (SameIID(iid, iunknown) || SameIID(iid, IID_IDeckLinkMemoryAllocator_v14_2_1)) {
            *ppv = static_cast<IDeckLinkMemoryAllocator_v14_2_1 *>(this);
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

    DLBufferPool *pool() const { return mPool; }
    uint32_t largestRequest() const { return mLargestRequest.load(); }
    uint64_t commits() const { return mCommits.load(); }
    uint64_t decommits() const { return mDecommits.load(); }

private:
    ~PoolAllocator() { dl_buffers_destroy(mPool); }
    DLBufferPool *mPool;
    std::atomic<ULONG> mRefCount;
    std::atomic<uint32_t> mLargestRequest{0};
    std::atomic<uint64_t> mCommits{0}, mDecommits{0};
};

@class DeckLinkOutputBridge;

@interface DeckLinkOutputBridge ()
- (void)frameCompleted:(IDeckLinkVideoFrame_v14_2_1 *)frame result:(BMDOutputFrameCompletionResult)result;
- (void)playbackStopped;
- (bool)startPlaybackForGroupWithHostTime:(uint64_t *)hostNs;
- (void)afterPlaybackStarted;
- (NSString *)startSummary;
@end

// MARK: - --decklink-start together

@interface DLStartGroup () {
    std::mutex _lock;
    NSPointerArray *_members;     // weak, in join order
    NSHashTable *_ready;          // weak
    bool _started;
    uint64_t _firstReadyNs;
}
- (void)addMember:(DeckLinkOutputBridge *)member;
- (bool)hasStarted;
- (void)memberReady:(DeckLinkOutputBridge *)member;
- (void)startIfStuck;
@end

@implementation DLStartGroup

- (instancetype)init {
    self = [super init];
    if (self) {
        _members = [NSPointerArray weakObjectsPointerArray];
        _ready = [NSHashTable weakObjectsHashTable];
        _started = false;
        _firstReadyNs = 0;
    }
    return self;
}

- (void)addMember:(DeckLinkOutputBridge *)member {
    std::lock_guard<std::mutex> guard(_lock);
    [_members addPointer:(__bridge void *)member];
}

- (bool)hasStarted {
    std::lock_guard<std::mutex> guard(_lock);
    return _started;
}

/// Called (outside the member's submit lock) every time a pre-rolled member gets another frame.
- (void)memberReady:(DeckLinkOutputBridge *)member {
    NSArray<DeckLinkOutputBridge *> *toStart = nil;
    {
        std::lock_guard<std::mutex> guard(_lock);
        if (_started) return;
        if (_ready.count == 0) _firstReadyNs = NowNs();
        [_ready addObject:member];
        NSMutableArray<DeckLinkOutputBridge *> *all = [NSMutableArray array];
        for (DeckLinkOutputBridge *m in _members) if (m) [all addObject:m];
        for (DeckLinkOutputBridge *m in all) if (![_ready containsObject:m]) return;
        _started = true;
        toStart = all;
    }
    [self startAll:toStart reason:@"every output pre-rolled"];
}

/// Safety net, called from waitForRoom while a member waits: start whoever is ready after 2 s.
- (void)startIfStuck {
    NSMutableArray<DeckLinkOutputBridge *> *toStart = [NSMutableArray array];
    {
        std::lock_guard<std::mutex> guard(_lock);
        if (_started || _ready.count == 0 || NowNs() - _firstReadyNs < 2000000000ULL) return;
        _started = true;
        for (DeckLinkOutputBridge *m in _members) if (m && [_ready containsObject:m]) [toStart addObject:m];
    }
    [self startAll:toStart reason:@"TIMEOUT: not every output pre-rolled within 2 s; starting the ready ones, the rest start on their own"];
}

/// The tight loop: StartScheduledPlayback on every output back to back, on this thread, then the logs.
- (void)startAll:(NSArray<DeckLinkOutputBridge *> *)members reason:(NSString *)reason {
    size_t n = members.count;
    std::vector<uint64_t> host(n, 0);
    std::vector<bool> ok(n, false);
    uint64_t t0 = NowNs();
    for (size_t i = 0; i < n; i++) ok[i] = [members[i] startPlaybackForGroupWithHostTime:&host[i]];
    uint64_t t1 = NowNs();
    printf("decklink start together: %zu outputs (%s), StartScheduledPlayback back to back on one thread in %.3f ms\n",
           n, reason.UTF8String, (double)(t1 - t0) / 1e6);
    for (size_t i = 0; i < n; i++) {
        DeckLinkOutputBridge *m = members[i];
        printf("  #%zu %s  start call at %+.3fms  %s\n", i + 1, [m startSummary].UTF8String,
               (double)(host[i] - t0) / 1e6, ok[i] ? "playing" : "NOT playing (retries on its next frame)");
    }
    for (size_t i = 0; i < n; i++) if (ok[i]) [members[i] afterPlaybackStarted];
}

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
    HRESULT ScheduledPlaybackHasStopped() override {
        [mOwner playbackStopped];
        return S_OK;
    }

private:
    ~OutputCallback() {}
    __unsafe_unretained DeckLinkOutputBridge *mOwner;
    std::atomic<ULONG> mRefCount;
};

static BMDDisplayMode DLModeForRate(DLOutputRate rate) {
    switch (rate) {
        case DLOutputRate2997: return bmdModeHD1080p2997;
        case DLOutputRate30: return bmdModeHD1080p30;
        case DLOutputRate5994: default: return bmdModeHD1080p5994;
    }
}

static NSString *DLRateName(DLOutputRate rate) {
    switch (rate) {
        case DLOutputRate2997: return @"1080p29.97";
        case DLOutputRate30: return @"1080p30";
        case DLOutputRate5994: default: return @"1080p59.94";
    }
}

@interface DeckLinkOutputBridge () {
    DLOutputRate _rate;
    IDeckLink *_deckLink;
    IDeckLinkOutput_v14_2_1 *_output;
    OutputCallback *_callback;

    BMDTimeValue _frameDuration;
    BMDTimeScale _timeScale;
    NSInteger _depth;
    dispatch_semaphore_t _roomSignal;

    std::mutex _submitLock;       // serialises submitFrame and the playback start
    int64_t _nextFrame;
    std::atomic<bool> _playing;   // read by other outputs for the side-by-side clock table
    std::atomic<bool> _started;

    std::atomic<uint64_t> _scheduled, _completed, _late, _dropped, _flushed;
    std::atomic<uint32_t> _minBuffered;

    // Overload recovery (recoverFromOverload).
    std::atomic<uint64_t> _recovered, _recoveries;
    std::atomic<bool> _awaitingStop;        // StopScheduledPlayback called, ScheduledPlaybackHasStopped not seen yet
    uint64_t _stopRequestedNs;              // when (guarded by _submitLock)
    std::atomic<int64_t> _lastLatenessNs;   // lateness of the newest displayed frame
    std::atomic<bool> _haveLastLateness;
    std::atomic<uint64_t> _playbackStarts;  // StartScheduledPlayback successes (first start + restarts)
    std::atomic<int64_t> _latenessBaselineNs; // lateness of the first displayed frame after the latest start
    std::atomic<bool> _haveLatenessBaseline;

    // Driver-call timing (task: why four outputs on one card fail). Preallocated, lock-free.
    DLHistogram *_scheduleTime;   // time inside ScheduleVideoFrame
    DLHistogram *_waitTime;       // time inside waitForRoomWithTimeout (lead output only)
    DLStat *_bufferedAtSubmit;    // GetBufferedVideoFrameCount just before each ScheduleVideoFrame
    DLStat *_lateness;            // completion timestamp minus expected completion, ns (displayed frames)
    DLStat *_relLateness;         // the same minus the baseline of the current playback start, ns
    // Frames on the card: key = the frame object we scheduled, value = the end of its display slot in
    // stream time (ns), so the completion callback can compute lateness.
    DLSlotPool *_inFlight;
    std::atomic<uint64_t> _untracked;     // completions whose frame was not in _inFlight
    std::atomic<int64_t> _startHardwareNs; // hardware clock right after StartScheduledPlayback
    std::atomic<bool> _haveStartClock;

    // Start-up log (printed once per output).
    NSInteger _deviceIndex;
    HRESULT _startResult;
    uint64_t _startFailures;
    BMDTimeValue _startTimeInFrame, _startTicksPerFrame;
    HRESULT _startClockResult;
    NSString *_cardID;            // topological ID: same value = same physical card

    // --decklink-frames create|alloc: a ring of driver-made frames, filled by copying each submit.
    DLFrameMode _frameMode;
    long _frameWidth, _frameHeight;
    std::vector<IDeckLinkMutableVideoFrame_v14_2_1 *> _ringFrames;
    DLSlotPool *_ring;            // key = ring frame, in use while it is queued on the card
    PoolAllocator *_allocator;    // alloc mode only
    DLHistogram *_copyTime;       // CVPixelBuffer -> ring frame copy
    std::atomic<uint64_t> _ringEmpty;  // submits refused because every ring frame was still queued

    DLStartGroup *_startGroup;    // --decklink-start together; nil = start on our own (default)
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
                if (f.format == bmdFormat8BitYUV) {
                    // The other two rates, 8-bit YUV only (the engine sends nothing else).
                    for (DLOutputRate r : {DLOutputRate2997, DLOutputRate30}) {
                        BMDDisplayMode a2 = bmdModeUnknown;
                        bool ok = false;
                        HRESULT hr2 = output->DoesSupportVideoMode(bmdVideoConnectionUnspecified, DLModeForRate(r),
                                                                   bmdFormat8BitYUV, bmdNoVideoOutputConversion,
                                                                   bmdSupportedVideoModeDefault, &a2, &ok);
                        if (hr2 != S_OK) ok = false;
                        if (r == DLOutputRate2997) info.supports1080p2997 = ok; else info.supports1080p30 = ok;
                    }
                }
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
    return [self initWithDeviceIndex:index depth:depth frameMode:DLFrameModeWrap error:error];
}

- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                   frameMode:(DLFrameMode)frameMode
                                       error:(NSError **)error {
    return [self initWithDeviceIndex:index depth:depth frameMode:frameMode rate:DLOutputRate5994 error:error];
}

- (DLOutputRate)rate { return _rate; }

- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                   frameMode:(DLFrameMode)frameMode
                                        rate:(DLOutputRate)rate
                                       error:(NSError **)error {
    self = [super init];
    if (!self) return nil;

    _rate = rate;

    _depth = MAX((NSInteger)2, depth);
    _frameMode = frameMode;
    _ring = nullptr;
    _allocator = nullptr;
    _copyTime = dl_histogram_create();
    _ringEmpty = 0;
    _roomSignal = dispatch_semaphore_create(0);
    _started = false;
    _playing = false;
    _nextFrame = 0;
    _scheduled = _completed = _late = _dropped = _flushed = 0;
    _minBuffered = UINT32_MAX;
    _recovered = _recoveries = 0;
    _awaitingStop = false;
    _stopRequestedNs = 0;
    _lastLatenessNs = 0;
    _haveLastLateness = false;
    _playbackStarts = 0;
    _latenessBaselineNs = 0;
    _haveLatenessBaseline = false;
    _scheduleTime = dl_histogram_create();
    _waitTime = dl_histogram_create();
    _bufferedAtSubmit = dl_stat_create();
    _lateness = dl_stat_create();
    _relLateness = dl_stat_create();
    _inFlight = dl_slots_create(DL_SLOT_POOL_MAX);
    _untracked = 0;
    _startHardwareNs = 0;
    _haveStartClock = false;

    _deviceIndex = index;
    _startResult = S_OK;
    _startFailures = 0;
    _startClockResult = E_FAIL;
    _cardID = @"n/a";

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
    HRESULT hr = _output->DoesSupportVideoMode(bmdVideoConnectionUnspecified, DLModeForRate(_rate),
                                               bmdFormat8BitYUV, bmdNoVideoOutputConversion,
                                               bmdSupportedVideoModeDefault, &actual, &supported);
    if (hr != S_OK || !supported) {
        if (error) *error = DLMakeError(4, [NSString stringWithFormat:
            @"%@ does not support %@ 8-bit YUV output (result 0x%08X, supported=%d). Run --list-decklink to see which rates and pixel formats it accepts.",
            _deviceName, DLRateName(_rate), (unsigned)hr, (int)supported]);
        return nil;
    }

    IDeckLinkDisplayMode *mode = nullptr;
    if (_output->GetDisplayMode(DLModeForRate(_rate), &mode) != S_OK || !mode) {
        if (error) *error = DLMakeError(5, [NSString stringWithFormat:@"Could not read the %@ display mode.", DLRateName(_rate)]);
        return nil;
    }
    mode->GetFrameRate(&_frameDuration, &_timeScale);
    _frameWidth = mode->GetWidth();
    _frameHeight = mode->GetHeight();
    mode->Release();
    if (_frameMode != DLFrameModeWrap && _depth + 2 > DL_SLOT_POOL_MAX) {
        if (error) *error = DLMakeError(6, [NSString stringWithFormat:
            @"--decklink-frames create/alloc supports a depth of at most %d.", DL_SLOT_POOL_MAX - 2]);
        return nil;
    }
    _frameRate = (double)_timeScale / (double)_frameDuration;
    return self;
}

- (BOOL)startOutputAndReturnError:(NSError **)error {
    if (_started) return YES;
    if (_frameMode == DLFrameModeAlloc && ![self installAllocatorAndReturnError:error]) return NO;
    HRESULT enableResult = _output->EnableVideoOutput(DLModeForRate(_rate), bmdVideoOutputFlagDefault);
    [self logOutputEnabled:enableResult];
    if (enableResult != S_OK) {
        if (error) *error = DLMakeError(10, [NSString stringWithFormat:
            @"EnableVideoOutput failed on %@. Is another application using this connector?", _deviceName]);
        return NO;
    }
    if (_frameMode != DLFrameModeWrap && ![self createRingAndReturnError:error]) {
        _output->DisableVideoOutput();
        return NO;
    }
    _callback = new OutputCallback(self);
    _output->SetScheduledFrameCompletionCallback(_callback);
    _nextFrame = 0;
    _playing = false;
    _started = true;
    [DeckLinkOutputBridge registerStartedOutput:self];
    return YES;
}

/// One line per output when its video output is enabled: what was asked for, what the driver reports,
/// which physical card it is on, and the PCIe link as the driver sees it.
- (void)logOutputEnabled:(HRESULT)enableResult {
    DeviceQueries q(_deckLink);
    _cardID = q.attributeHex(BMDDeckLinkTopologicalID);
    printf("decklink output [index %ld] %s: EnableVideoOutput(%s, flags=default)=0x%08X  status: mode=%s flags=%s  "
           "pcie: width=%s speed=%s (raw driver values)  card: topologicalID=%s groupID=%s persistentID=%s "
           "subDevice=%s of %s%s\n",
           (long)_deviceIndex, _deviceName.UTF8String, FourCC(DLModeForRate(_rate)).UTF8String, (unsigned)enableResult,
           q.statusText(bmdDeckLinkStatusCurrentVideoOutputMode, true).UTF8String,
           q.statusText(bmdDeckLinkStatusCurrentVideoOutputFlags, false).UTF8String,
           q.statusText(bmdDeckLinkStatusPCIExpressLinkWidth, false).UTF8String,
           q.statusText(bmdDeckLinkStatusPCIExpressLinkSpeed, false).UTF8String,
           _cardID.UTF8String,
           q.attributeHex(BMDDeckLinkDeviceGroupID).UTF8String,
           q.attributeHex(BMDDeckLinkPersistentID).UTF8String,
           q.attributeText(BMDDeckLinkSubDeviceIndex).UTF8String,
           q.attributeText(BMDDeckLinkNumberOfSubDevices).UTF8String,
           q.hasStatus() ? "" : "  (no IDeckLinkStatus interface)");
}

/// One line per output when its scheduled playback starts. Called without _submitLock held.
- (void)logPlaybackStarted {
    DeviceQueries q(_deckLink);
    NSString *clock = _startClockResult == S_OK
        ? [NSString stringWithFormat:@"%.9f s (timeInFrame=%.3fms ticksPerFrame=%.3fms)", (double)_startHardwareNs / 1e9,
           (double)_startTimeInFrame / 1e6, (double)_startTicksPerFrame / 1e6]
        : [NSString stringWithFormat:@"n/a (0x%08X)", (unsigned)_startClockResult];
    printf("decklink start  [index %ld] %s: StartScheduledPlayback(0, %lld, 1.0)=0x%08X after %llu failed tries  "
           "hardwareClock=%s  status: mode=%s pixelFormat=%s (frames: %s)  card=%s\n",
           (long)_deviceIndex, _deviceName.UTF8String, (long long)_timeScale, (unsigned)_startResult,
           (unsigned long long)_startFailures, clock.UTF8String,
           q.statusText(bmdDeckLinkStatusCurrentVideoOutputMode, true).UTF8String,
           q.statusText(bmdDeckLinkStatusLastVideoOutputPixelFormat, true).UTF8String,
           FourCC(bmdFormat8BitYUV).UTF8String, _cardID.UTF8String);
}

// MARK: - --decklink-frames create|alloc

static NSString *FrameModeName(DLFrameMode mode) {
    switch (mode) {
        case DLFrameModeWrap: return @"wrap";
        case DLFrameModeCreate: return @"create";
        case DLFrameModeAlloc: return @"alloc";
    }
    return @"?";
}

/// alloc mode: hand the driver our never-freed buffers. Must happen before EnableVideoOutput.
- (BOOL)installAllocatorAndReturnError:(NSError **)error {
    if (_allocator) return YES;
    // One buffer per ring frame. The driver may ask for a little more than width x height x 2 (alignment),
    // so leave 64 KB of headroom; the pool also rounds up to whole pages.
    size_t frameBytes = (size_t)(_frameWidth * 2) * (size_t)_frameHeight + 65536;
    DLBufferPool *pool = dl_buffers_create((int)(_depth + 2), frameBytes);
    if (!pool) {
        if (error) *error = DLMakeError(11, @"Could not allocate the frame buffer pool for --decklink-frames alloc.");
        return NO;
    }
    _allocator = new PoolAllocator(pool);
    HRESULT hr = _output->SetVideoOutputFrameMemoryAllocator(_allocator);
    DLBufferPoolStats st = dl_buffers_stats(pool);
    printf("decklink frames [index %ld] %s: alloc: SetVideoOutputFrameMemoryAllocator=0x%08X, %d buffers of %zu bytes\n",
           (long)_deviceIndex, _deviceName.UTF8String, (unsigned)hr, st.count, st.bufferSize);
    if (hr != S_OK) {
        if (error) *error = DLMakeError(12, [NSString stringWithFormat:
            @"SetVideoOutputFrameMemoryAllocator failed on %@ (0x%08X).", _deviceName, (unsigned)hr]);
        return NO;
    }
    return YES;
}

/// create/alloc: depth + 2 frames from CreateVideoFrame, owned by this output for the whole run.
- (BOOL)createRingAndReturnError:(NSError **)error {
    int count = (int)(_depth + 2);
    _ring = dl_slots_create(count);
    if (!_ring) {
        if (error) *error = DLMakeError(13, @"Could not create the frame ring.");
        return NO;
    }
    int32_t rowBytes = (int32_t)(_frameWidth * 2);   // 8-bit 4:2:2: 2 bytes per pixel
    int fromPool = 0;
    for (int i = 0; i < count; i++) {
        IDeckLinkMutableVideoFrame_v14_2_1 *frame = nullptr;
        HRESULT hr = _output->CreateVideoFrame((int32_t)_frameWidth, (int32_t)_frameHeight, rowBytes,
                                               bmdFormat8BitYUV, bmdFrameFlagDefault, &frame);
        if (hr != S_OK || !frame) {
            if (error) *error = DLMakeError(14, [NSString stringWithFormat:
                @"CreateVideoFrame %d of %d failed on %@ (0x%08X).", i + 1, count, _deviceName, (unsigned)hr]);
            [self releaseRing];
            return NO;
        }
        void *bytes = nullptr;
        if (frame->GetBytes(&bytes) == S_OK && bytes) {
            memset(bytes, 0, (size_t)frame->GetRowBytes() * (size_t)_frameHeight);
            if (_allocator && dl_buffers_owns(_allocator->pool(), bytes)) fromPool++;
        }
        _ringFrames.push_back(frame);
        dl_slots_set_key(_ring, i, static_cast<IDeckLinkVideoFrame_v14_2_1 *>(frame));
    }
    NSString *where = _allocator
        ? [NSString stringWithFormat:@"%d of them in our allocator's buffers (largest request %u bytes, commits %llu)",
           fromPool, _allocator->largestRequest(), (unsigned long long)_allocator->commits()]
        : @"driver-allocated memory";
    printf("decklink frames [index %ld] %s: %s: ring of %d frames %ldx%ld rowBytes=%d 2vuy, %s\n",
           (long)_deviceIndex, _deviceName.UTF8String, FrameModeName(_frameMode).UTF8String, count,
           _frameWidth, _frameHeight, rowBytes, where.UTF8String);
    return YES;
}

/// Drop our references to the ring frames. The slot pool itself stays until dealloc, so a completion
/// callback still in flight during stop only compares pointers against it.
- (void)releaseRing {
    for (auto *frame : _ringFrames) frame->Release();
    _ringFrames.clear();
}

/// create/alloc submit: copy the packed 2vuy bytes into a free ring frame and schedule it.
/// Called with _submitLock held. Returns the ScheduleVideoFrame result, or E_FAIL with no free frame.
- (HRESULT)scheduleCopyOf:(CVPixelBufferRef)pixelBuffer {
    int slot = dl_slots_acquire(_ring);
    if (slot < 0) {
        _ringEmpty++;
        return E_FAIL;
    }
    IDeckLinkMutableVideoFrame_v14_2_1 *frame = _ringFrames[(size_t)slot];

    uint64_t t0 = NowNs();
    void *dst = nullptr;
    bool copied = false;
    if (frame->GetBytes(&dst) == S_OK && dst &&
        CVPixelBufferLockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly) == kCVReturnSuccess) {
        const uint8_t *src = (const uint8_t *)CVPixelBufferGetBaseAddress(pixelBuffer);
        size_t srcRowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer);
        size_t dstRowBytes = (size_t)frame->GetRowBytes();
        // The compositor's buffer is BGRA at half the width, so each row holds width x 2 bytes of 2vuy.
        size_t rowLength = MIN((size_t)CVPixelBufferGetWidth(pixelBuffer) * 4, dstRowBytes);
        size_t rows = MIN((size_t)CVPixelBufferGetHeight(pixelBuffer), (size_t)_frameHeight);
        if (src) {
            if (srcRowBytes == dstRowBytes) {
                memcpy(dst, src, dstRowBytes * rows);
            } else {
                for (size_t y = 0; y < rows; y++) memcpy((uint8_t *)dst + y * dstRowBytes, src + y * srcRowBytes, rowLength);
            }
            copied = true;
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, kCVPixelBufferLock_ReadOnly);
    }
    dl_histogram_record_ns(_copyTime, NowNs() - t0);
    if (!copied) {
        dl_slots_release(_ring, slot);
        return E_FAIL;
    }

    HRESULT hr = [self scheduleFrame:frame];
    if (hr != S_OK) dl_slots_release(_ring, slot);
    return hr;
}

// MARK: - Every output's hardware clock side by side

static std::mutex gRegistryLock;
static NSPointerArray *gRegistry;   // weak: outputs started in this process
static bool gClockTablePrinted = false;

+ (void)registerStartedOutput:(DeckLinkOutputBridge *)output {
    std::lock_guard<std::mutex> guard(gRegistryLock);
    if (!gRegistry) gRegistry = [NSPointerArray weakObjectsPointerArray];
    [gRegistry compact];
    for (DeckLinkOutputBridge *o in gRegistry) if (o == output) return;
    [gRegistry addPointer:(__bridge void *)output];
    gClockTablePrinted = false;
}

/// Once every started output is playing, read all their hardware clocks back to back and print them
/// side by side. Outputs that share a clock show the same reading (after removing the time between
/// reads); independent clocks show unrelated values. Called without any output's _submitLock held.
+ (void)printClockTableIfAllPlaying {
    NSMutableArray<DeckLinkOutputBridge *> *outputs = [NSMutableArray array];
    {
        std::lock_guard<std::mutex> guard(gRegistryLock);
        if (gClockTablePrinted || !gRegistry) return;
        for (DeckLinkOutputBridge *o in gRegistry) {
            if (!o) continue;
            if (!o->_playing) return;
            [outputs addObject:o];
        }
        if (outputs.count == 0) return;
        gClockTablePrinted = true;
    }
    size_t n = outputs.count;
    std::vector<BMDTimeValue> hw(n, 0), inFrame(n, 0), perFrame(n, 0);
    std::vector<HRESULT> hr(n, E_FAIL);
    std::vector<uint64_t> host(n, 0);
    for (size_t i = 0; i < n; i++) {
        DeckLinkOutputBridge *o = outputs[i];
        host[i] = NowNs();
        hr[i] = o->_output->GetHardwareReferenceClock(kNanoseconds, &hw[i], &inFrame[i], &perFrame[i]);
    }
    printf("decklink clocks (read back to back once every output was playing; \"vs first\" removes the host time between reads):\n");
    for (size_t i = 0; i < n; i++) {
        DeckLinkOutputBridge *o = outputs[i];
        if (hr[i] != S_OK) {
            printf("  [index %ld] %-24s card=%s  clock n/a (0x%08X)\n", (long)o->_deviceIndex, o->_deviceName.UTF8String,
                   o->_cardID.UTF8String, (unsigned)hr[i]);
            continue;
        }
        double vsFirst = hr[0] == S_OK
            ? ((double)(hw[i] - hw[0]) - (double)(host[i] - host[0])) / 1e6 : 0;
        double startVsFirst = (o->_haveStartClock && outputs[0]->_haveStartClock)
            ? (double)(o->_startHardwareNs - outputs[0]->_startHardwareNs) / 1e6 : 0;
        printf("  [index %ld] %-24s card=%s  clock=%.9f s  vs first=%+.3fms  timeInFrame=%.3fms  "
               "started at clock %.9f s (%+.3fms vs first output's start)\n",
               (long)o->_deviceIndex, o->_deviceName.UTF8String, o->_cardID.UTF8String, (double)hw[i] / 1e9, vsFirst,
               (double)inFrame[i] / 1e6, (double)o->_startHardwareNs / 1e9, startVsFirst);
    }
}

- (BOOL)submitFrame:(CVPixelBufferRef)pixelBuffer {
    if (!_started) return NO;
    bool justStarted = false;
    bool wantsGroupStart = false;
    {
        std::lock_guard<std::mutex> guard(_submitLock);

        if (_awaitingStop) {
            // Recovering: the driver has not reported ScheduledPlaybackHasStopped yet. Scheduling now
            // could land in the old stream, so skip this frame. Give up waiting after 500 ms (logged).
            if (NowNs() - _stopRequestedNs < 500 * NSEC_PER_MSEC) {
                _recovered++;
                return NO;
            }
            _awaitingStop = false;
            printf("decklink overload [index %ld] %s: no ScheduledPlaybackHasStopped 500 ms after "
                   "StopScheduledPlayback; scheduling again anyway\n", (long)_deviceIndex, _deviceName.UTF8String);
        }

        HRESULT hr;
        if (_frameMode == DLFrameModeWrap) {
            PixelBufferFrame *frame = new PixelBufferFrame(pixelBuffer);
            hr = [self scheduleFrame:frame];
            frame->Release(); // on success the card holds its own reference until the frame completes
        } else {
            hr = [self scheduleCopyOf:pixelBuffer];
        }
        if (hr != S_OK) return NO;

        _nextFrame++;
        _scheduled++;
        if (!_playing && _nextFrame >= _depth) {
            if (_startGroup && ![_startGroup hasStarted]) {
                wantsGroupStart = true;   // pre-rolled: wait for the others instead of starting now
            } else {
                justStarted = [self startPlaybackLocked];
            }
        }
    }
    if (justStarted) [self afterPlaybackStarted];
    if (wantsGroupStart) [_startGroup memberReady:self];
    return YES;
}

- (void)joinStartGroup:(DLStartGroup *)group {
    _startGroup = group;
    [group addMember:self];
}

/// The group's start of this output. Takes _submitLock, so it must be called without it held.
- (bool)startPlaybackForGroupWithHostTime:(uint64_t *)hostNs {
    std::lock_guard<std::mutex> guard(_submitLock);
    *hostNs = NowNs();
    if (_playing) return true;
    return [self startPlaybackLocked];
}

- (NSString *)startSummary {
    NSString *clock = _startClockResult == S_OK
        ? [NSString stringWithFormat:@"clock=%.9f s timeInFrame=%.3fms", (double)_startHardwareNs / 1e9,
           (double)_startTimeInFrame / 1e6]
        : [NSString stringWithFormat:@"clock n/a (0x%08X)", (unsigned)_startClockResult];
    return [NSString stringWithFormat:@"[index %ld] %@ card=%@ queued=%lld StartScheduledPlayback=0x%08X %@",
            (long)_deviceIndex, _deviceName, _cardID, (long long)_nextFrame, (unsigned)_startResult, clock];
}

/// StartScheduledPlayback(0, ...) and the clock reading right after it. Called with _submitLock held.
- (bool)startPlaybackLocked {
    _startResult = _output->StartScheduledPlayback(0, _timeScale, 1.0);
    if (_startResult != S_OK) {
        if (_startFailures++ == 0) {
            printf("decklink start  [index %ld] %s: StartScheduledPlayback failed (0x%08X); retrying on the next frame\n",
                   (long)_deviceIndex, _deviceName.UTF8String, (unsigned)_startResult);
        }
        return false;
    }
    _playing = true;
    _haveLatenessBaseline = false;   // new start clock, new offset: the next displayed frame is the baseline
    _playbackStarts++;
    [self noteStartClock];
    return true;
}

/// Start-up logging, outside every lock (printing must not hold up another output's submit).
- (void)afterPlaybackStarted {
    [self logPlaybackStarted];
    [DeckLinkOutputBridge printClockTableIfAllPlaying];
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
    _startClockResult = _output->GetHardwareReferenceClock(kNanoseconds, &hw, &inFrame, &perFrame);
    if (_startClockResult == S_OK) {
        _startHardwareNs = hw;
        _startTimeInFrame = inFrame;
        _startTicksPerFrame = perFrame;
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
        if (_startGroup && !_playing) [_startGroup startIfStuck];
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
            int64_t lateness = doneNs - (_startHardwareNs + dl_slots_value(_inFlight, slot));
            dl_stat_record(_lateness, lateness);
            if (!_haveLatenessBaseline) {
                _latenessBaselineNs = lateness;
                _haveLatenessBaseline = true;
            }
            dl_stat_record(_relLateness, lateness - _latenessBaselineNs.load());
            _lastLatenessNs = lateness;
            _haveLastLateness = true;
        }
        dl_slots_set_key(_inFlight, slot, nullptr);
        dl_slots_release(_inFlight, slot);
    } else {
        _untracked++;
    }
    if (_ring) {
        int ringSlot = dl_slots_find_in_use(_ring, frame);
        if (ringSlot >= 0) dl_slots_release(_ring, ringSlot);   // free for the next submit
    }
    switch (result) {
        case bmdOutputFrameCompleted: _completed++; break;
        case bmdOutputFrameDisplayedLate: _late++; break;
        case bmdOutputFrameDropped: _dropped++; break;
        case bmdOutputFrameFlushed:
            // While the output runs, only a recovery flushes; stop() clears _started before it stops playback.
            if (_started) _recovered++; else _flushed++;
            break;
        default: break;
    }
    dispatch_semaphore_signal(_roomSignal);
}

- (void)playbackStopped {
    _awaitingStop = false;
    dispatch_semaphore_signal(_roomSignal);
}

- (NSInteger)recoverFromOverload {
    if (!_started) return -1;
    std::lock_guard<std::mutex> guard(_submitLock);
    if (!_playing || _awaitingStop) return -1;
    uint32_t buffered = 0;
    _output->GetBufferedVideoFrameCount(&buffered);
    _awaitingStop = true;
    _stopRequestedNs = NowNs();
    BMDTimeValue actualStop = 0;
    HRESULT hr = _output->StopScheduledPlayback(0, &actualStop, _timeScale);
    if (hr != S_OK) {
        _awaitingStop = false;
        printf("decklink overload [index %ld] %s: StopScheduledPlayback failed (0x%08X); not recovered\n",
               (long)_deviceIndex, _deviceName.UTF8String, (unsigned)hr);
        return -1;
    }
    // Same state as before the first start: the next `depth` submits pre-roll from stream time 0 and
    // submitFrame starts playback again (startPlaybackLocked also takes a new start clock for lateness).
    _playing = false;
    _haveStartClock = false;
    _haveLastLateness = false;
    _nextFrame = 0;
    _recoveries++;
    return (NSInteger)buffered;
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
    [self releaseRing];   // the driver drops its own references when it flushes; the allocator outlives this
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
    c.recovered = _recovered;
    c.recoveries = _recoveries;
    c.hasLateness = _haveLastLateness;
    c.lastLatenessMs = (double)_lastLatenessNs.load() / 1e6;
    c.playbackStarts = _playbackStarts;
    return c;
}

- (void)resetStatistics {
    _scheduled = _completed = _late = _dropped = _flushed = 0;
    _recovered = _recoveries = 0;
    _minBuffered = UINT32_MAX;
    dl_histogram_reset(_scheduleTime);
    dl_histogram_reset(_waitTime);
    dl_stat_reset(_bufferedAtSubmit);
    dl_stat_reset(_lateness);
    dl_stat_reset(_relLateness);
    dl_histogram_reset(_copyTime);
    _ringEmpty = 0;
    _untracked = 0;
}

- (NSString *)driverSummary {
    DLHistogramSummary sched = dl_histogram_summary(_scheduleTime, 0.99);
    DLHistogramSummary wait = dl_histogram_summary(_waitTime, 0.99);
    DLStatSummary buffered = dl_stat_summary(_bufferedAtSubmit);
    DLStatSummary late = dl_stat_summary(_lateness);
    DLStatSummary rel = dl_stat_summary(_relLateness);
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
    // Relative to the first displayed frame after the latest playback start (the absolute figure carries a
    // constant clock offset of hours on the Studio); the absolute mean follows for clock diagnostics only.
    if (rel.count > 0) {
        [line appendFormat:@" lateness rel mean=%+.3fms min=%+.3fms max=%+.3fms (n=%llu) abs mean=%+.3fms",
         rel.mean / 1e6, (double)rel.min / 1e6, (double)rel.max / 1e6, (unsigned long long)rel.count, late.mean / 1e6];
    } else {
        [line appendString:@" lateness rel n/a"];
    }
    if (_frameMode != DLFrameModeWrap) {
        DLHistogramSummary copy = dl_histogram_summary(_copyTime, 0.99);
        [line appendFormat:@" copy mean=%.3fms p99=%.3fms max=%.3fms ringEmpty=%llu", copy.meanMs, copy.percentileMs,
         copy.maxMs, (unsigned long long)_ringEmpty.load()];
    }
    if (_allocator) {
        DLBufferPoolStats st = dl_buffers_stats(_allocator->pool());
        [line appendFormat:@" pool inUse=%d/%d failed=%llu", st.inUse, st.count, (unsigned long long)st.failedAllocations];
    }
    [line appendFormat:@" frames=%@", FrameModeName(_frameMode)];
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
    dl_stat_destroy(_relLateness);
    dl_slots_destroy(_inFlight);
    dl_histogram_destroy(_copyTime);
    [self releaseRing];
    dl_slots_destroy(_ring);
    if (_allocator) _allocator->Release();   // after the output: the driver may still return buffers until then
}

@end

#else // SDK headers not present: stub that explains what is missing

@implementation DLStartGroup
@end

@implementation DeckLinkOutputBridge

+ (NSArray<DLDeviceInfo *> *)listDevices {
    return @[];
}

- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                       error:(NSError **)error {
    return [self initWithDeviceIndex:index depth:depth frameMode:DLFrameModeWrap error:error];
}

- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                   frameMode:(DLFrameMode)frameMode
                                       error:(NSError **)error {
    return [self initWithDeviceIndex:index depth:depth frameMode:frameMode rate:DLOutputRate5994 error:error];
}

- (nullable instancetype)initWithDeviceIndex:(NSInteger)index
                                       depth:(NSInteger)depth
                                   frameMode:(DLFrameMode)frameMode
                                        rate:(DLOutputRate)rate
                                       error:(NSError **)error {
    if (error) *error = DLMakeError(100, @"Built without the DeckLink SDK. See docs/sdk-setup.md.");
    return nil;
}

- (DLOutputRate)rate { return DLOutputRate5994; }

- (BOOL)startOutputAndReturnError:(NSError **)error { return NO; }
- (BOOL)submitFrame:(CVPixelBufferRef)pixelBuffer { return NO; }
- (BOOL)waitForRoomWithTimeout:(NSInteger)milliseconds { return NO; }
- (void)stop {}
- (NSInteger)recoverFromOverload { return -1; }
- (DLOutputCounters *)counters { return [[DLOutputCounters alloc] init]; }
- (void)resetStatistics {}
- (NSString *)driverSummary { return @"driver: n/a (built without the DeckLink SDK)"; }
- (void)joinStartGroup:(DLStartGroup *)group {}

@end

#endif
