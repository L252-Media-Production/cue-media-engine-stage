#include "OutputDiagnostics.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>

#define LOAD(p) __atomic_load_n((p), __ATOMIC_RELAXED)
#define STORE(p, v) __atomic_store_n((p), (v), __ATOMIC_RELAXED)
#define ADD(p, v) __atomic_fetch_add((p), (v), __ATOMIC_RELAXED)

static void store_max_u64(uint64_t *slot, uint64_t value) {
    uint64_t seen = LOAD(slot);
    while (value > seen && !__atomic_compare_exchange_n(slot, &seen, value, true, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
}

static void store_min_u64(uint64_t *slot, uint64_t value) {
    uint64_t seen = LOAD(slot);
    while (value < seen && !__atomic_compare_exchange_n(slot, &seen, value, true, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
}

static void store_max_i64(int64_t *slot, int64_t value) {
    int64_t seen = LOAD(slot);
    while (value > seen && !__atomic_compare_exchange_n(slot, &seen, value, true, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
}

static void store_min_i64(int64_t *slot, int64_t value) {
    int64_t seen = LOAD(slot);
    while (value < seen && !__atomic_compare_exchange_n(slot, &seen, value, true, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
}

// MARK: - Timing histogram

struct DLHistogram {
    uint64_t buckets[DL_HISTOGRAM_BUCKETS];
    uint64_t count;
    uint64_t sumNs;
    uint64_t maxNs;
    uint64_t minNs;
};

int dl_histogram_bucket_index(uint64_t ns) {
    if (ns < 1000000ULL) return (int)(ns / 5000ULL);
    if (ns < 10000000ULL) return 200 + (int)((ns - 1000000ULL) / 50000ULL);
    if (ns < 100000000ULL) return 380 + (int)((ns - 10000000ULL) / 500000ULL);
    if (ns < 1000000000ULL) return 560 + (int)((ns - 100000000ULL) / 5000000ULL);
    return DL_HISTOGRAM_BUCKETS - 1;
}

uint64_t dl_histogram_bucket_upper_ns(int index) {
    if (index < 0) return 0;
    if (index < 200) return (uint64_t)(index + 1) * 5000ULL;
    if (index < 380) return 1000000ULL + (uint64_t)(index - 199) * 50000ULL;
    if (index < 560) return 10000000ULL + (uint64_t)(index - 379) * 500000ULL;
    if (index < 740) return 100000000ULL + (uint64_t)(index - 559) * 5000000ULL;
    return UINT64_MAX;
}

DLHistogram *dl_histogram_create(void) {
    DLHistogram *h = calloc(1, sizeof(DLHistogram));
    if (h) h->minNs = UINT64_MAX;
    return h;
}

void dl_histogram_destroy(DLHistogram *h) { free(h); }

void dl_histogram_record_ns(DLHistogram *h, uint64_t ns) {
    if (!h) return;
    ADD(&h->buckets[dl_histogram_bucket_index(ns)], 1);
    ADD(&h->sumNs, ns);
    ADD(&h->count, 1);
    store_max_u64(&h->maxNs, ns);
    store_min_u64(&h->minNs, ns);
}

void dl_histogram_reset(DLHistogram *h) {
    if (!h) return;
    for (int i = 0; i < DL_HISTOGRAM_BUCKETS; i++) STORE(&h->buckets[i], 0);
    STORE(&h->count, 0);
    STORE(&h->sumNs, 0);
    STORE(&h->maxNs, 0);
    STORE(&h->minNs, UINT64_MAX);
}

DLHistogramSummary dl_histogram_summary(const DLHistogram *h, double percentile) {
    DLHistogramSummary s = {0, 0, 0, 0, 0};
    if (!h) return s;
    uint64_t count = LOAD(&h->count);
    if (count == 0) return s;
    uint64_t maxNs = LOAD(&h->maxNs);
    uint64_t minNs = LOAD(&h->minNs);
    s.count = count;
    s.meanMs = (double)LOAD(&h->sumNs) / (double)count / 1e6;
    s.maxMs = (double)maxNs / 1e6;
    s.minMs = minNs == UINT64_MAX ? 0 : (double)minNs / 1e6;

    // Walk the buckets' own total (not `count`) so a sample landing mid-walk cannot push the target
    // past the end.
    uint64_t total = 0;
    for (int i = 0; i < DL_HISTOGRAM_BUCKETS; i++) total += LOAD(&h->buckets[i]);
    if (total == 0) return s;
    if (percentile < 0) percentile = 0;
    if (percentile > 1) percentile = 1;
    uint64_t target = (uint64_t)ceil(percentile * (double)total);
    if (target < 1) target = 1;
    uint64_t seen = 0;
    for (int i = 0; i < DL_HISTOGRAM_BUCKETS; i++) {
        seen += LOAD(&h->buckets[i]);
        if (seen >= target) {
            uint64_t upper = dl_histogram_bucket_upper_ns(i);
            if (upper > maxNs) upper = maxNs;
            s.percentileMs = (double)upper / 1e6;
            break;
        }
    }
    return s;
}

// MARK: - Running statistic

struct DLStat {
    uint64_t count;
    int64_t sum;
    int64_t min;
    int64_t max;
};

DLStat *dl_stat_create(void) {
    DLStat *s = calloc(1, sizeof(DLStat));
    if (s) dl_stat_reset(s);
    return s;
}

void dl_stat_destroy(DLStat *s) { free(s); }

void dl_stat_record(DLStat *s, int64_t value) {
    if (!s) return;
    ADD(&s->sum, value);
    ADD(&s->count, 1);
    store_min_i64(&s->min, value);
    store_max_i64(&s->max, value);
}

void dl_stat_reset(DLStat *s) {
    if (!s) return;
    STORE(&s->count, 0);
    STORE(&s->sum, 0);
    STORE(&s->min, INT64_MAX);
    STORE(&s->max, INT64_MIN);
}

DLStatSummary dl_stat_summary(const DLStat *s) {
    DLStatSummary r = {0, 0, 0, 0};
    if (!s) return r;
    uint64_t count = LOAD(&s->count);
    if (count == 0) return r;
    r.count = count;
    r.mean = (double)LOAD(&s->sum) / (double)count;
    r.min = LOAD(&s->min);
    r.max = LOAD(&s->max);
    return r;
}

// MARK: - Slot pool

struct DLSlotPool {
    int capacity;
    uint64_t allMask;
    uint64_t used;                    // bit i set = slot i in use
    void *keys[DL_SLOT_POOL_MAX];
    int64_t values[DL_SLOT_POOL_MAX];
};

DLSlotPool *dl_slots_create(int capacity) {
    if (capacity < 1 || capacity > DL_SLOT_POOL_MAX) return NULL;
    DLSlotPool *p = calloc(1, sizeof(DLSlotPool));
    if (!p) return NULL;
    p->capacity = capacity;
    p->allMask = capacity == 64 ? UINT64_MAX : ((1ULL << capacity) - 1);
    return p;
}

void dl_slots_destroy(DLSlotPool *p) { free(p); }

int dl_slots_capacity(const DLSlotPool *p) { return p ? p->capacity : 0; }

int dl_slots_acquire(DLSlotPool *p) {
    if (!p) return -1;
    uint64_t used = __atomic_load_n(&p->used, __ATOMIC_ACQUIRE);
    for (;;) {
        uint64_t free = ~used & p->allMask;
        if (free == 0) return -1;
        int index = __builtin_ctzll(free);
        if (__atomic_compare_exchange_n(&p->used, &used, used | (1ULL << index), true,
                                        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            return index;
        }
    }
}

bool dl_slots_release(DLSlotPool *p, int index) {
    if (!p || index < 0 || index >= p->capacity) return false;
    uint64_t bit = 1ULL << index;
    uint64_t used = __atomic_load_n(&p->used, __ATOMIC_ACQUIRE);
    for (;;) {
        if (!(used & bit)) return false;
        if (__atomic_compare_exchange_n(&p->used, &used, used & ~bit, true,
                                        __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
            return true;
        }
    }
}

bool dl_slots_is_in_use(const DLSlotPool *p, int index) {
    if (!p || index < 0 || index >= p->capacity) return false;
    return (__atomic_load_n(&p->used, __ATOMIC_ACQUIRE) >> index) & 1;
}

int dl_slots_in_use_count(const DLSlotPool *p) {
    if (!p) return 0;
    return __builtin_popcountll(__atomic_load_n(&p->used, __ATOMIC_ACQUIRE));
}

void dl_slots_set_key(DLSlotPool *p, int index, void *key) {
    if (!p || index < 0 || index >= p->capacity) return;
    __atomic_store_n(&p->keys[index], key, __ATOMIC_RELEASE);
}

void *dl_slots_key(const DLSlotPool *p, int index) {
    if (!p || index < 0 || index >= p->capacity) return NULL;
    return __atomic_load_n(&p->keys[index], __ATOMIC_ACQUIRE);
}

void dl_slots_set_value(DLSlotPool *p, int index, int64_t value) {
    if (!p || index < 0 || index >= p->capacity) return;
    __atomic_store_n(&p->values[index], value, __ATOMIC_RELEASE);
}

int64_t dl_slots_value(const DLSlotPool *p, int index) {
    if (!p || index < 0 || index >= p->capacity) return 0;
    return __atomic_load_n(&p->values[index], __ATOMIC_ACQUIRE);
}

int dl_slots_find_in_use(const DLSlotPool *p, const void *key) {
    if (!p || !key) return -1;
    uint64_t used = __atomic_load_n(&p->used, __ATOMIC_ACQUIRE);
    while (used) {
        int index = __builtin_ctzll(used);
        used &= used - 1;
        if (__atomic_load_n(&p->keys[index], __ATOMIC_ACQUIRE) == key) return index;
    }
    return -1;
}

int dl_slots_find(const DLSlotPool *p, const void *key) {
    if (!p || !key) return -1;
    for (int i = 0; i < p->capacity; i++) {
        if (__atomic_load_n(&p->keys[i], __ATOMIC_ACQUIRE) == key) return i;
    }
    return -1;
}

// MARK: - Buffer pool

struct DLBufferPool {
    DLSlotPool *slots;                // key = buffer address (fixed for the pool's life)
    size_t bufferSize;                // rounded up to whole pages
    int peakInUse;
    uint64_t allocations;
    uint64_t releases;
    uint64_t failedAllocations;
    uint64_t badReleases;
};

DLBufferPool *dl_buffers_create(int count, size_t bufferSize) {
    if (count < 1 || count > DL_SLOT_POOL_MAX || bufferSize == 0) return NULL;
    DLBufferPool *p = calloc(1, sizeof(DLBufferPool));
    if (!p) return NULL;
    p->slots = dl_slots_create(count);
    if (!p->slots) { free(p); return NULL; }
    size_t page = (size_t)getpagesize();
    p->bufferSize = (bufferSize + page - 1) / page * page;
    for (int i = 0; i < count; i++) {
        void *buffer = mmap(NULL, p->bufferSize, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (buffer == MAP_FAILED) {
            dl_buffers_destroy(p);
            return NULL;
        }
        memset(buffer, 0, p->bufferSize); // fault every page in now, not on the first frame
        dl_slots_set_key(p->slots, i, buffer);
    }
    return p;
}

void dl_buffers_destroy(DLBufferPool *p) {
    if (!p) return;
    for (int i = 0; i < dl_slots_capacity(p->slots); i++) {
        void *buffer = dl_slots_key(p->slots, i);
        if (buffer) munmap(buffer, p->bufferSize);
    }
    dl_slots_destroy(p->slots);
    free(p);
}

void *dl_buffers_allocate(DLBufferPool *p, size_t size) {
    if (!p) return NULL;
    if (size > p->bufferSize) {
        ADD(&p->failedAllocations, 1);
        return NULL;
    }
    int index = dl_slots_acquire(p->slots);
    if (index < 0) {
        ADD(&p->failedAllocations, 1);
        return NULL;
    }
    ADD(&p->allocations, 1);
    int inUse = dl_slots_in_use_count(p->slots);
    int seen = LOAD(&p->peakInUse);
    while (inUse > seen && !__atomic_compare_exchange_n(&p->peakInUse, &seen, inUse, true, __ATOMIC_RELAXED, __ATOMIC_RELAXED)) {}
    return dl_slots_key(p->slots, index);
}

bool dl_buffers_release(DLBufferPool *p, void *buffer) {
    if (!p) return false;
    int index = dl_slots_find(p->slots, buffer);
    if (index < 0 || !dl_slots_release(p->slots, index)) {
        ADD(&p->badReleases, 1);
        return false;
    }
    ADD(&p->releases, 1);
    return true;
}

bool dl_buffers_owns(const DLBufferPool *p, const void *buffer) {
    return p && dl_slots_find(p->slots, buffer) >= 0;
}

DLBufferPoolStats dl_buffers_stats(const DLBufferPool *p) {
    DLBufferPoolStats s;
    memset(&s, 0, sizeof(s));
    if (!p) return s;
    s.count = dl_slots_capacity(p->slots);
    s.bufferSize = p->bufferSize;
    s.inUse = dl_slots_in_use_count(p->slots);
    s.peakInUse = LOAD(&p->peakInUse);
    s.allocations = LOAD(&p->allocations);
    s.releases = LOAD(&p->releases);
    s.failedAllocations = LOAD(&p->failedAllocations);
    s.badReleases = LOAD(&p->badReleases);
    return s;
}
