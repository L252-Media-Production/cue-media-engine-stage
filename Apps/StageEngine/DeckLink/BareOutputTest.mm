// `StageEngine --bare-outputs`: compositor-free DeckLink output test. See BareOutputTest.h.
//
// Drive modes:
// - callbacks (default): the Blackmagic SDK sample pattern. Each output pre-rolls `depth` frames, calls
//   StartScheduledPlayback, and from then on schedules its next frame from inside its own
//   ScheduledFrameCompleted callback. No polling and no shared thread.
// - leader: the shape of our engine without the compositor. One scheduler thread waits until output 1's
//   queue drops below `depth` (GetBufferedVideoFrameCount, looking again every 1 ms and waking early on
//   output 1's completions, like DeckLinkOutputBridge's waitForRoom) and then submits one frame to every
//   output.
//
// Frames: 24 per output from CreateVideoFrame, filled once (a white bar stepping across the frame, one
// position per ring frame, plus N squares at the top left for output N), reused cyclically and never
// copied or freed during the run.
//
// The start-up log mirrors DeckLinkOutputBridge's (that file is deliberately left untouched), so the small
// device-query helpers below are a copy of the bridge's.

#import "BareOutputTest.h"

@implementation BareOutputOptions
@end

#if __has_include("DeckLinkAPI.h")

#include <atomic>
#include <mutex>
#include <pthread.h>
#include <time.h>
#include <vector>
#import "DeckLinkAPI.h"
#import "DeckLinkAPI_v14_2_1.h"
#import "DeckLinkAPI_v15_3_1.h"
#include "OutputDiagnostics.h"

static const BMDTimeScale kNs = 1000000000LL;
static const int kRingSize = 24;
static const int kMaxDepth = 20;     // keeps a ring frame from being queued twice at once

static inline uint64_t NowNs() { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static NSString *StringFromCF(CFStringRef s) {
    if (!s) return @"";
    return (__bridge_transfer NSString *)s;
}

static bool SameIID(REFIID a, REFIID b) { return memcmp(&a, &b, sizeof(REFIID)) == 0; }

static NSString *FourCC(uint32_t code) {
    char c[5] = {(char)(code >> 24), (char)(code >> 16), (char)(code >> 8), (char)code, 0};
    for (int i = 0; i < 4; i++) {
        if (c[i] < 32 || c[i] > 126) return [NSString stringWithFormat:@"0x%08X", code];
    }
    return [NSString stringWithUTF8String:c];
}

static IDeckLink *DeviceAtIndex(NSInteger index) {
    IDeckLinkIterator *iterator = CreateDeckLinkIteratorInstance_v14_2_1();
    if (!iterator) return nullptr;
    IDeckLink *found = nullptr, *device = nullptr;
    NSInteger i = 0;
    while (iterator->Next(&device) == S_OK) {
        if (i == index) { found = device; break; }
        device->Release();
        i++;
    }
    iterator->Release();
    return found;
}

/// Status and attribute queries (copy of DeckLinkOutputBridge's): *_v15_3_1 interfaces first (15.x
/// drivers), then the current ones; every query is optional.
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
    NSString *status(BMDDeckLinkStatusID id, bool fourCC) {
        int64_t v = 0;
        bool ok = mStatusOld ? mStatusOld->GetInt(id, &v) == S_OK : (mStatus && mStatus->GetInt(id, &v) == S_OK);
        if (!ok) return @"n/a";
        return fourCC ? FourCC((uint32_t)v) : [NSString stringWithFormat:@"%lld", (long long)v];
    }
    NSString *attribute(BMDDeckLinkAttributeID id, bool hex) {
        int64_t v = 0;
        bool ok = mAttrOld ? mAttrOld->GetInt(id, &v) == S_OK : (mAttr && mAttr->GetInt(id, &v) == S_OK);
        if (!ok) return @"n/a";
        return hex ? [NSString stringWithFormat:@"0x%llX", (unsigned long long)v] : [NSString stringWithFormat:@"%lld", (long long)v];
    }

private:
    IDeckLinkStatus_v15_3_1 *mStatusOld = nullptr;
    IDeckLinkStatus *mStatus = nullptr;
    IDeckLinkProfileAttributes_v15_3_1 *mAttrOld = nullptr;
    IDeckLinkProfileAttributes *mAttr = nullptr;
};

class BareOutput;

class BareCallback final : public IDeckLinkVideoOutputCallback_v14_2_1 {
public:
    explicit BareCallback(BareOutput *owner) : mOwner(owner) {}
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
    HRESULT ScheduledFrameCompleted(IDeckLinkVideoFrame_v14_2_1 *frame, BMDOutputFrameCompletionResult result) override;
    HRESULT ScheduledPlaybackHasStopped() override { return S_OK; }

private:
    BareOutput *mOwner;
    std::atomic<ULONG> mRefCount{1};
};

/// One DeckLink output under test. Counters are atomics or lock-free OutputDiagnostics objects; the
/// only lock is `mScheduleLock` around the next frame number (uncontended: one scheduling thread at a time).
class BareOutput {
public:
    int number = 0;                // 1-based, as printed
    NSInteger index = 0;
    NSString *name = @"DeckLink";
    NSString *cardID = @"n/a";
    IDeckLink *deckLink = nullptr;
    IDeckLinkOutput_v14_2_1 *output = nullptr;
    BareCallback *callback = nullptr;
    std::vector<IDeckLinkMutableVideoFrame_v14_2_1 *> ring;
    BMDDisplayMode mode = bmdModeUnknown;
    BMDPixelFormat format = bmdFormat8BitYUV;
    BMDTimeValue frameDuration = 0;
    BMDTimeScale timeScale = 0;
    long width = 0, height = 0;
    int depth = 6;
    bool driveFromCallbacks = true;

    std::atomic<bool> running{false};
    std::atomic<bool> playing{false};
    std::atomic<int64_t> completionSequence{0};
    std::atomic<uint64_t> scheduled{0}, completed{0}, late{0}, dropped{0}, flushed{0}, scheduleFailed{0};
    DLStat *buffered = dl_stat_create();         // queue level at each schedule
    DLStat *lateness = dl_stat_create();         // ns, displayed frames
    DLStat *completionTimes = dl_stat_create();  // host ns of every non-flushed completion (rate)
    DLHistogram *scheduleTime = dl_histogram_create();
    dispatch_semaphore_t roomSignal = dispatch_semaphore_create(0);

    HRESULT startResult = E_FAIL;
    HRESULT startClockResult = E_FAIL;
    std::atomic<int64_t> startHardwareNs{0};
    std::atomic<bool> haveStartClock{false};
    BMDTimeValue startTimeInFrame = 0, startTicksPerFrame = 0;

    /// Schedule the next ring frame at the next display time.
    HRESULT scheduleNext() {
        std::lock_guard<std::mutex> guard(mScheduleLock);
        uint32_t queued = 0;
        if (output->GetBufferedVideoFrameCount(&queued) == S_OK) dl_stat_record(buffered, queued);
        IDeckLinkMutableVideoFrame_v14_2_1 *frame = ring[(size_t)dl_ring_slot(mNextFrame, kRingSize)];
        uint64_t t0 = NowNs();
        HRESULT hr = output->ScheduleVideoFrame(frame, mNextFrame * frameDuration, frameDuration, timeScale);
        dl_histogram_record_ns(scheduleTime, NowNs() - t0);
        if (hr == S_OK) {
            mNextFrame++;
            scheduled++;
        } else {
            scheduleFailed++;
        }
        return hr;
    }

    /// Completion callback. Frames complete in schedule order, so the n-th completion is the n-th frame.
    void completed_(IDeckLinkVideoFrame_v14_2_1 *frame, BMDOutputFrameCompletionResult result) {
        if (result == bmdOutputFrameFlushed) {
            flushed++;
            dispatch_semaphore_signal(roomSignal);
            return;
        }
        int64_t sequence = completionSequence++;
        dl_stat_record(completionTimes, (int64_t)NowNs());
        bool displayed = result == bmdOutputFrameCompleted || result == bmdOutputFrameDisplayedLate;
        BMDTimeValue doneNs = 0;
        if (displayed && haveStartClock && output->GetFrameCompletionReferenceTimestamp(frame, kNs, &doneNs) == S_OK) {
            dl_stat_record(lateness, doneNs - dl_expected_completion_ns(startHardwareNs, sequence, frameDuration, timeScale));
        }
        switch (result) {
            case bmdOutputFrameCompleted: completed++; break;
            case bmdOutputFrameDisplayedLate: late++; break;
            case bmdOutputFrameDropped: dropped++; break;
            default: break;
        }
        if (driveFromCallbacks && running) scheduleNext();
        dispatch_semaphore_signal(roomSignal);
    }

    void resetStatistics() {
        scheduled = completed = late = dropped = flushed = scheduleFailed = 0;
        dl_stat_reset(buffered);
        dl_stat_reset(lateness);
        dl_stat_reset(completionTimes);
        dl_histogram_reset(scheduleTime);
    }

    bool passed() const {
        return late == 0 && dropped == 0 && flushed == 0 && completed > 0;
    }

    NSString *statusLine() {
        uint32_t queued = 0;
        bool haveQueued = output->GetBufferedVideoFrameCount(&queued) == S_OK;
        DLStatSummary b = dl_stat_summary(buffered);
        DLStatSummary l = dl_stat_summary(lateness);
        DLHistogramSummary s = dl_histogram_summary(scheduleTime, 0.99);
        NSMutableString *line = [NSMutableString stringWithFormat:
            @"[output %d: %@ (index %ld)] bare: scheduled=%llu completed=%llu late=%llu dropped=%llu flushed=%llu",
            number, name, (long)index, (unsigned long long)scheduled.load(), (unsigned long long)completed.load(),
            (unsigned long long)late.load(), (unsigned long long)dropped.load(), (unsigned long long)flushed.load()];
        [line appendFormat:@" buffered=%@", haveQueued ? [NSString stringWithFormat:@"%u", queued] : @"n/a"];
        if (b.count > 0) {
            [line appendFormat:@" lowestBuffered=%lld/%d meanBuffered=%.2f", (long long)b.min, depth, b.mean];
        } else {
            [line appendFormat:@" lowestBuffered=n/a/%d meanBuffered=n/a", depth];
        }
        [line appendFormat:@" rate=%.3ffps", dl_rate_fps(dl_stat_summary(completionTimes))];
        if (l.count > 0) {
            [line appendFormat:@" lateness mean=%+.3fms min=%+.3fms max=%+.3fms spread=%.3fms",
             l.mean / 1e6, (double)l.min / 1e6, (double)l.max / 1e6, (double)(l.max - l.min) / 1e6];
        } else {
            [line appendString:@" lateness n/a spread=n/a"];
        }
        [line appendFormat:@" schedule mean=%.3fms p99=%.3fms max=%.3fms scheduleFailed=%llu",
         s.meanMs, s.percentileMs, s.maxMs, (unsigned long long)scheduleFailed.load()];
        return line;
    }

private:
    std::mutex mScheduleLock;
    int64_t mNextFrame = 0;
};

HRESULT BareCallback::ScheduledFrameCompleted(IDeckLinkVideoFrame_v14_2_1 *frame, BMDOutputFrameCompletionResult result) {
    mOwner->completed_(frame, result);
    return S_OK;
}

// MARK: - Leader drive

struct LeaderContext {
    std::vector<BareOutput *> outputs;
    std::atomic<bool> stop{false};
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
};

/// Wait until output 1 has fewer than `depth` frames queued (or 100 ms pass), like the engine's waitForRoom.
static bool WaitForRoom(BareOutput *lead, LeaderContext *ctx) {
    uint64_t deadline = NowNs() + 100000000ULL;
    while (!ctx->stop) {
        uint32_t queued = 0;
        if (lead->output->GetBufferedVideoFrameCount(&queued) == S_OK && queued < (uint32_t)lead->depth) return true;
        if (NowNs() >= deadline) return false;
        dispatch_semaphore_wait(lead->roomSignal, dispatch_time(DISPATCH_TIME_NOW, 1 * NSEC_PER_MSEC));
    }
    return false;
}

static void *LeaderThread(void *arg) {
    LeaderContext *ctx = (LeaderContext *)arg;
    pthread_setname_np("stage.bare.leader");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    BareOutput *lead = ctx->outputs[0];
    while (!ctx->stop) {
        if (!WaitForRoom(lead, ctx)) continue;
        for (BareOutput *o : ctx->outputs) o->scheduleNext();   // one frame to every output per tick
    }
    dispatch_semaphore_signal(ctx->finished);
    return nullptr;
}

// MARK: - The test

@implementation BareOutputTest

+ (int)runWithOptions:(BareOutputOptions *)options {
    BMDPixelFormat format = [options.format isEqualToString:@"v210"] ? bmdFormat10BitYUV : bmdFormat8BitYUV;
    BMDDisplayMode mode = bmdModeHD1080p5994;
    if ([options.rate isEqualToString:@"2997"]) mode = bmdModeHD1080p2997;
    if ([options.rate isEqualToString:@"30"]) mode = bmdModeHD1080p30;
    int depth = (int)options.depth;
    bool callbacks = !options.leaderDrive;

    printf("StageEngine bare output test (no compositor): NOT engine numbers. outputs=%s format=%s mode=%s drive=%s depth=%d\n",
           [[options.indexes componentsJoinedByString:@","] UTF8String], FourCC(format).UTF8String,
           FourCC(mode).UTF8String, callbacks ? "callbacks" : "leader", depth);
    printf("  %.0f s after %.0f s warm-up; %d CreateVideoFrame frames per output, reused cyclically, never copied\n",
           options.seconds, options.warmup, kRingSize);
    if (depth < 2 || depth > kMaxDepth) {
        printf("bare: ERROR --depth must be 2...%d for the bare test (ring of %d frames)\n", kMaxDepth, kRingSize);
        return 1;
    }

    // Open every output and check the mode before enabling any of them.
    std::vector<BareOutput *> outputs;
    int number = 0;
    for (NSNumber *n in options.indexes) {
        BareOutput *o = new BareOutput();
        o->number = ++number;
        o->index = n.integerValue;
        o->mode = mode;
        o->format = format;
        o->depth = depth;
        o->driveFromCallbacks = callbacks;
        o->deckLink = DeviceAtIndex(o->index);
        if (!o->deckLink) {
            printf("bare: ERROR no DeckLink device at index %ld (see --list-decklink)\n", (long)o->index);
            return 1;
        }
        CFStringRef cfName = nullptr;
        if (o->deckLink->GetDisplayName(&cfName) == S_OK) o->name = StringFromCF(cfName);
        HRESULT hr = o->deckLink->QueryInterface(IID_IDeckLinkOutput_v14_2_1, (void **)&o->output);
        if (hr != S_OK || !o->output) {
            printf("bare: ERROR %s (index %ld) has no video output (0x%08X); is the connector set to output?\n",
                   o->name.UTF8String, (long)o->index, (unsigned)hr);
            return 1;
        }
        BMDDisplayMode actual = bmdModeUnknown;
        bool supported = false;
        hr = o->output->DoesSupportVideoMode(bmdVideoConnectionUnspecified, mode, format, bmdNoVideoOutputConversion,
                                             bmdSupportedVideoModeDefault, &actual, &supported);
        if (hr != S_OK || !supported) {
            printf("SKIP: %s (index %ld) does not support %s with %s (DoesSupportVideoMode=0x%08X supported=%d actual=%s)\n",
                   o->name.UTF8String, (long)o->index, FourCC(mode).UTF8String, FourCC(format).UTF8String,
                   (unsigned)hr, (int)supported, FourCC(actual).UTF8String);
            return 0;
        }
        IDeckLinkDisplayMode *displayMode = nullptr;
        if (o->output->GetDisplayMode(mode, &displayMode) != S_OK || !displayMode) {
            printf("bare: ERROR could not read display mode %s on %s\n", FourCC(mode).UTF8String, o->name.UTF8String);
            return 1;
        }
        displayMode->GetFrameRate(&o->frameDuration, &o->timeScale);
        o->width = displayMode->GetWidth();
        o->height = displayMode->GetHeight();
        displayMode->Release();
        outputs.push_back(o);
    }

    // Enable, build the rings, attach callbacks.
    for (BareOutput *o : outputs) {
        HRESULT hr = o->output->EnableVideoOutput(mode, bmdVideoOutputFlagDefault);
        DeviceQueries q(o->deckLink);
        o->cardID = q.attribute(BMDDeckLinkTopologicalID, true);
        printf("decklink output [index %ld] %s: EnableVideoOutput(%s, flags=default)=0x%08X  status: mode=%s flags=%s  "
               "pcie: width=%s speed=%s (raw driver values)  card: topologicalID=%s groupID=%s persistentID=%s subDevice=%s of %s%s\n",
               (long)o->index, o->name.UTF8String, FourCC(mode).UTF8String, (unsigned)hr,
               q.status(bmdDeckLinkStatusCurrentVideoOutputMode, true).UTF8String,
               q.status(bmdDeckLinkStatusCurrentVideoOutputFlags, false).UTF8String,
               q.status(bmdDeckLinkStatusPCIExpressLinkWidth, false).UTF8String,
               q.status(bmdDeckLinkStatusPCIExpressLinkSpeed, false).UTF8String, o->cardID.UTF8String,
               q.attribute(BMDDeckLinkDeviceGroupID, true).UTF8String, q.attribute(BMDDeckLinkPersistentID, true).UTF8String,
               q.attribute(BMDDeckLinkSubDeviceIndex, false).UTF8String,
               q.attribute(BMDDeckLinkNumberOfSubDevices, false).UTF8String,
               q.hasStatus() ? "" : "  (no IDeckLinkStatus interface)");
        if (hr != S_OK) {
            printf("bare: ERROR EnableVideoOutput failed on %s (0x%08X); is another application using it?\n",
                   o->name.UTF8String, (unsigned)hr);
            return 1;
        }
        size_t rowBytes = dl_pattern_row_bytes(format, (int)o->width);
        for (int k = 0; k < kRingSize; k++) {
            IDeckLinkMutableVideoFrame_v14_2_1 *frame = nullptr;
            hr = o->output->CreateVideoFrame((int32_t)o->width, (int32_t)o->height, (int32_t)rowBytes, format,
                                             bmdFrameFlagDefault, &frame);
            void *bytes = nullptr;
            if (hr != S_OK || !frame || frame->GetBytes(&bytes) != S_OK || !bytes ||
                !dl_pattern_fill(format, bytes, (size_t)frame->GetRowBytes(), (int)o->width, (int)o->height, k,
                                 kRingSize, o->number)) {
                printf("bare: ERROR CreateVideoFrame/fill %d of %d failed on %s (0x%08X)\n", k + 1, kRingSize,
                       o->name.UTF8String, (unsigned)hr);
                return 1;
            }
            o->ring.push_back(frame);
        }
        o->callback = new BareCallback(o);
        o->output->SetScheduledFrameCompletionCallback(o->callback);
        printf("decklink frames [index %ld] %s: ring of %d frames %ldx%ld rowBytes=%zu %s, pattern filled once\n",
               (long)o->index, o->name.UTF8String, kRingSize, o->width, o->height, rowBytes, FourCC(format).UTF8String);
    }

    // Pre-roll and start, one output after another (each on its own, as in the SDK samples).
    for (BareOutput *o : outputs) {
        o->running = true;
        for (int i = 0; i < depth; i++) o->scheduleNext();
        o->startResult = o->output->StartScheduledPlayback(0, o->timeScale, 1.0);
        BMDTimeValue hw = 0;
        o->startClockResult = o->output->GetHardwareReferenceClock(kNs, &hw, &o->startTimeInFrame, &o->startTicksPerFrame);
        if (o->startClockResult == S_OK) {
            o->startHardwareNs = hw;
            o->haveStartClock = true;
        }
        o->playing = o->startResult == S_OK;
        DeviceQueries q(o->deckLink);
        printf("decklink start  [index %ld] %s: StartScheduledPlayback(0, %lld, 1.0)=0x%08X after %d pre-rolled  "
               "hardwareClock=%.9f s (timeInFrame=%.3fms ticksPerFrame=%.3fms, clock result 0x%08X)  "
               "status: mode=%s pixelFormat=%s (frames: %s)  card=%s\n",
               (long)o->index, o->name.UTF8String, (long long)o->timeScale, (unsigned)o->startResult, depth,
               (double)hw / 1e9, (double)o->startTimeInFrame / 1e6, (double)o->startTicksPerFrame / 1e6,
               (unsigned)o->startClockResult, q.status(bmdDeckLinkStatusCurrentVideoOutputMode, true).UTF8String,
               q.status(bmdDeckLinkStatusLastVideoOutputPixelFormat, true).UTF8String, FourCC(format).UTF8String,
               o->cardID.UTF8String);
        if (o->startResult != S_OK) {
            printf("bare: ERROR StartScheduledPlayback failed on %s\n", o->name.UTF8String);
            [self stopAll:outputs leader:nullptr];
            return 1;
        }
    }

    // Every hardware clock, read back to back.
    {
        size_t n = outputs.size();
        std::vector<BMDTimeValue> hw(n), inFrame(n), perFrame(n);
        std::vector<HRESULT> hr(n);
        std::vector<uint64_t> host(n);
        for (size_t i = 0; i < n; i++) {
            host[i] = NowNs();
            hr[i] = outputs[i]->output->GetHardwareReferenceClock(kNs, &hw[i], &inFrame[i], &perFrame[i]);
        }
        printf("decklink clocks (read back to back once every output was playing; \"vs first\" removes the host time between reads):\n");
        for (size_t i = 0; i < n; i++) {
            BareOutput *o = outputs[i];
            if (hr[i] != S_OK) {
                printf("  [index %ld] %-24s card=%s  clock n/a (0x%08X)\n", (long)o->index, o->name.UTF8String,
                       o->cardID.UTF8String, (unsigned)hr[i]);
                continue;
            }
            double vsFirst = hr[0] == S_OK ? ((double)(hw[i] - hw[0]) - (double)(host[i] - host[0])) / 1e6 : 0;
            printf("  [index %ld] %-24s card=%s  clock=%.9f s  vs first=%+.3fms  timeInFrame=%.3fms  "
                   "started at clock %.9f s (%+.3fms vs first output's start)\n",
                   (long)o->index, o->name.UTF8String, o->cardID.UTF8String, (double)hw[i] / 1e9, vsFirst,
                   (double)inFrame[i] / 1e6, (double)o->startHardwareNs / 1e9,
                   (double)(o->startHardwareNs - outputs[0]->startHardwareNs) / 1e6);
        }
    }

    LeaderContext *leader = nullptr;
    if (!callbacks) {
        leader = new LeaderContext();
        leader->outputs = outputs;
        pthread_t thread;
        pthread_create(&thread, nullptr, LeaderThread, leader);
        pthread_detach(thread);
    }

    if (options.warmup > 0) {
        [NSThread sleepForTimeInterval:options.warmup];
        for (BareOutput *o : outputs) o->resetStatistics();
    }
    double elapsed = 0;
    while (elapsed < options.seconds) {
        double step = options.reportEvery > 0 ? MIN(options.reportEvery, options.seconds - elapsed) : options.seconds - elapsed;
        [NSThread sleepForTimeInterval:step];
        elapsed += step;
        if (elapsed < options.seconds) {
            printf("--- progress %d s / %d s ---\n", (int)elapsed, (int)options.seconds);
            for (BareOutput *o : outputs) printf("%s\n", o->statusLine().UTF8String);
        }
    }

    // Final report, read before stopping so the stop's flushed frames are not counted.
    bool pass = true;
    printf("bare output test (no compositor): final report after %.0f s (counted after warm-up)\n", options.seconds);
    for (BareOutput *o : outputs) {
        printf("%s\n", o->statusLine().UTF8String);
        pass = pass && o->passed();
    }
    printf("bare: %s\n", pass ? "PASS" : "FAIL");
    [self stopAll:outputs leader:leader];
    return 0;
}

/// Stop scheduling, stop playback, detach callbacks and release the frames. The BareOutput objects are
/// left alive (the process exits next), so a callback still in flight never touches freed memory.
+ (void)stopAll:(std::vector<BareOutput *> &)outputs leader:(LeaderContext *)leader {
    for (BareOutput *o : outputs) o->running = false;
    if (leader) {
        leader->stop = true;
        dispatch_semaphore_wait(leader->finished, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    }
    for (BareOutput *o : outputs) {
        if (o->playing) {
            BMDTimeValue actualStop = 0;
            o->output->StopScheduledPlayback(0, &actualStop, o->timeScale);
            o->playing = false;
        }
        o->output->SetScheduledFrameCompletionCallback(nullptr);
        o->output->DisableVideoOutput();
        for (auto *frame : o->ring) frame->Release();
        o->ring.clear();
    }
}

@end

#else // SDK headers not present

@implementation BareOutputTest
+ (int)runWithOptions:(BareOutputOptions *)options {
    printf("StageEngine bare output test (no compositor): built without the DeckLink SDK. See docs/sdk-setup.md.\n");
    printf("bare: ERROR no DeckLink SDK\n");
    return 1;
}
@end

#endif
