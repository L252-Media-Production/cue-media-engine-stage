// Lock-free bookkeeping for the DeckLink output bridge (StageEngine), kept in plain C so it can be
// unit-tested with `swift test` on a machine without DeckLink hardware or the SDK.
//
// - DLHistogram: fixed-bucket timing histogram (mean, percentile, max) with no allocation per sample.
// - DLStat: running count / mean / min / max of signed values (queue levels, lateness).
// - DLSlotPool: up to 64 slots handed out and returned from different threads (frame rings, in-flight tables).
// - DLBufferPool: fixed set of page-aligned buffers that are allocated once and never freed while the
//   pool lives (backs the custom IDeckLinkMemoryAllocator).
//
// All objects are created once at setup time. Recording, acquiring and releasing never allocate and
// never take a lock (relaxed atomics), so they are safe on the render thread and in driver callbacks.
// Summaries read the counters without stopping writers, so a summary taken while samples arrive can be
// off by a sample or two; that is fine for reports.

#ifndef OUTPUT_DIAGNOSTICS_H
#define OUTPUT_DIAGNOSTICS_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// MARK: - Timing histogram

/// Number of buckets. Widths: 5 us below 1 ms, 50 us below 10 ms, 500 us below 100 ms, 5 ms below 1 s,
/// then one overflow bucket. A percentile is reported as its bucket's upper edge (capped at the max),
/// so it is never below the true value and at most one bucket width above it.
#define DL_HISTOGRAM_BUCKETS 741

typedef struct DLHistogram DLHistogram;

typedef struct {
    uint64_t count;
    double meanMs;
    double maxMs;
    double minMs;
    /// The requested percentile (see dl_histogram_summary); 0 when empty.
    double percentileMs;
} DLHistogramSummary;

DLHistogram *dl_histogram_create(void);
void dl_histogram_destroy(DLHistogram *h);
void dl_histogram_record_ns(DLHistogram *h, uint64_t ns);
void dl_histogram_reset(DLHistogram *h);
/// `percentile` is a fraction, for example 0.99.
DLHistogramSummary dl_histogram_summary(const DLHistogram *h, double percentile);
/// Bucket for a duration and the bucket's upper edge in ns (exposed for tests).
int dl_histogram_bucket_index(uint64_t ns);
uint64_t dl_histogram_bucket_upper_ns(int index);

// MARK: - Running statistic (signed)

typedef struct DLStat DLStat;

typedef struct {
    uint64_t count;
    double mean;
    int64_t min;
    int64_t max;
} DLStatSummary;

DLStat *dl_stat_create(void);
void dl_stat_destroy(DLStat *s);
void dl_stat_record(DLStat *s, int64_t value);
void dl_stat_reset(DLStat *s);
DLStatSummary dl_stat_summary(const DLStat *s);

// MARK: - Slot pool

#define DL_SLOT_POOL_MAX 64

/// `capacity` slots (1...64). Each slot carries a pointer key and a 64-bit value.
typedef struct DLSlotPool DLSlotPool;

/// NULL if `capacity` is outside 1...64.
DLSlotPool *dl_slots_create(int capacity);
void dl_slots_destroy(DLSlotPool *p);
int dl_slots_capacity(const DLSlotPool *p);
/// Claim a free slot (lowest index first). -1 when every slot is in use.
int dl_slots_acquire(DLSlotPool *p);
/// Return a slot. false if the index is out of range or the slot was not in use.
bool dl_slots_release(DLSlotPool *p, int index);
bool dl_slots_is_in_use(const DLSlotPool *p, int index);
int dl_slots_in_use_count(const DLSlotPool *p);
void dl_slots_set_key(DLSlotPool *p, int index, void *key);
void *dl_slots_key(const DLSlotPool *p, int index);
void dl_slots_set_value(DLSlotPool *p, int index, int64_t value);
int64_t dl_slots_value(const DLSlotPool *p, int index);
/// Index of the in-use slot whose key is `key`, or -1.
int dl_slots_find_in_use(const DLSlotPool *p, const void *key);
/// Index of any slot (in use or not) whose key is `key`, or -1.
int dl_slots_find(const DLSlotPool *p, const void *key);

// MARK: - Buffer pool

typedef struct DLBufferPool DLBufferPool;

typedef struct {
    int count;
    size_t bufferSize;
    int inUse;
    int peakInUse;
    uint64_t allocations;
    uint64_t releases;
    /// Requests refused: larger than bufferSize, or every buffer in use.
    uint64_t failedAllocations;
    /// Releases of a pointer the pool does not own or that was not in use.
    uint64_t badReleases;
} DLBufferPoolStats;

/// `count` buffers (1...64) of at least `bufferSize` bytes, each page-aligned and touched once so the
/// pages are resident. NULL on failure.
DLBufferPool *dl_buffers_create(int count, size_t bufferSize);
/// Unmaps every buffer. Only call when nothing can still use them.
void dl_buffers_destroy(DLBufferPool *p);
/// A free buffer of at least `size` bytes, or NULL (counted in failedAllocations).
void *dl_buffers_allocate(DLBufferPool *p, size_t size);
/// false (counted in badReleases) if the pool does not own `buffer` or it was not in use.
bool dl_buffers_release(DLBufferPool *p, void *buffer);
bool dl_buffers_owns(const DLBufferPool *p, const void *buffer);
DLBufferPoolStats dl_buffers_stats(const DLBufferPool *p);

// MARK: - Bare output test (StageEngine --bare-outputs): test pattern and pacing helpers

/// Pixel formats, as the DeckLink four-character codes (no SDK dependency here).
#define DL_PIXEL_FORMAT_2VUY 0x32767579u   /* '2vuy': 8-bit 4:2:2, Cb Y0 Cr Y1 bytes */
#define DL_PIXEL_FORMAT_V210 0x76323130u   /* 'v210': 10-bit 4:2:2, 6 pixels in 4 little-endian words */

/// Bytes per row: width x 2 for 2vuy; for v210, groups of 48 pixels in 128 bytes (rows padded to 128).
/// 0 for an unknown format or width < 2.
size_t dl_pattern_row_bytes(uint32_t format, int width);

/// Pack one row of 10-bit 4:2:2 into v210. `y` has `width` values, `cb` and `cr` one per pixel pair
/// ((width + 1) / 2 values). Each group of 6 pixels becomes four 32-bit little-endian words:
///   w0 = Cb0 | Y0 << 10 | Cr0 << 20     w1 = Y1 | Cb1 << 10 | Y2 << 20
///   w2 = Cr1 | Y3 << 10 | Cb2 << 20     w3 = Y4 | Cr2 << 10 | Y5 << 20
/// (Cb1/Cr1 belong to pixels 2-3, Cb2/Cr2 to pixels 4-5). Components past `width`, and the row's padding
/// up to `rowBytes`, are written as 0. Values are masked to 10 bits. Returns false if `rowBytes` is too small.
bool dl_v210_pack_row(const uint16_t *y, const uint16_t *cb, const uint16_t *cr, int width,
                      void *row, size_t rowBytes);

/// Fill a frame with the bare test pattern: black (Y 64, chroma 512 in 10-bit; 16/128 in 8-bit), a
/// white vertical bar at position `barIndex` of `barCount` equal steps across the width, and `markers`
/// white 40x40 squares in a row at the top left (the output number, to tell connectors apart on a
/// monitor). Returns false on bad arguments or an unknown format.
bool dl_pattern_fill(uint32_t format, void *buffer, size_t rowBytes, int width, int height,
                     int barIndex, int barCount, int markers);

/// Ring frame for frame number `frame` (frames are reused cyclically).
int dl_ring_slot(int64_t frame, int ringSize);

/// Expected completion of the `sequence`-th frame (0-based, in schedule order) on the hardware clock in
/// ns: the clock at playback start plus the end of that frame's display slot.
int64_t dl_expected_completion_ns(int64_t startHardwareNs, int64_t sequence, int64_t frameDuration,
                                  int64_t timeScale);

/// Frames per second from a DLStat of completion host times in ns: (count - 1) / (max - min).
/// 0 with fewer than two samples.
double dl_rate_fps(DLStatSummary completionTimes);

#ifdef __cplusplus
}
#endif

#endif
