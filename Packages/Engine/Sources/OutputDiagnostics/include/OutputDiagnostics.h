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

#ifdef __cplusplus
}
#endif

#endif
