import Foundation
import OutputDiagnostics
import XCTest

final class HistogramTests: XCTestCase {
    func testBucketEdgesAreContinuous() {
        // Every bucket's upper edge is the next bucket's lower edge.
        XCTAssertEqual(dl_histogram_bucket_index(0), 0)
        XCTAssertEqual(dl_histogram_bucket_index(4_999), 0)
        XCTAssertEqual(dl_histogram_bucket_index(5_000), 1)
        XCTAssertEqual(dl_histogram_bucket_index(999_999), 199)
        XCTAssertEqual(dl_histogram_bucket_index(1_000_000), 200)
        XCTAssertEqual(dl_histogram_bucket_index(9_999_999), 379)
        XCTAssertEqual(dl_histogram_bucket_index(10_000_000), 380)
        XCTAssertEqual(dl_histogram_bucket_index(99_999_999), 559)
        XCTAssertEqual(dl_histogram_bucket_index(100_000_000), 560)
        XCTAssertEqual(dl_histogram_bucket_index(999_999_999), 739)
        XCTAssertEqual(dl_histogram_bucket_index(1_000_000_000), 740)
        XCTAssertEqual(dl_histogram_bucket_index(UInt64.max), Int32(DL_HISTOGRAM_BUCKETS - 1))
        for i in 0..<Int32(DL_HISTOGRAM_BUCKETS - 1) {
            let upper = dl_histogram_bucket_upper_ns(i)
            XCTAssertEqual(dl_histogram_bucket_index(upper), i + 1, "bucket \(i)")
            XCTAssertEqual(dl_histogram_bucket_index(upper - 1), i, "bucket \(i)")
        }
    }

    func testEmptySummaryIsZero() {
        let h = dl_histogram_create()!
        defer { dl_histogram_destroy(h) }
        let s = dl_histogram_summary(h, 0.99)
        XCTAssertEqual(s.count, 0)
        XCTAssertEqual(s.meanMs, 0)
        XCTAssertEqual(s.maxMs, 0)
        XCTAssertEqual(s.percentileMs, 0)
    }

    func testMeanMaxAndP99() {
        let h = dl_histogram_create()!
        defer { dl_histogram_destroy(h) }
        // 990 samples at 0.4 ms, 10 at 6 ms: p99 lands in the 0.4 ms bucket, max is 6 ms.
        for _ in 0..<990 { dl_histogram_record_ns(h, 400_000) }
        for _ in 0..<10 { dl_histogram_record_ns(h, 6_000_000) }
        let s = dl_histogram_summary(h, 0.99)
        XCTAssertEqual(s.count, 1000)
        XCTAssertEqual(s.meanMs, (990 * 0.4 + 10 * 6.0) / 1000, accuracy: 1e-9)
        XCTAssertEqual(s.maxMs, 6.0, accuracy: 1e-9)
        XCTAssertEqual(s.minMs, 0.4, accuracy: 1e-9)
        XCTAssertGreaterThanOrEqual(s.percentileMs, 0.4)
        XCTAssertLessThanOrEqual(s.percentileMs, 0.405)
        // One more slow sample pushes the 99th percentile into the slow bucket (capped at the max).
        for _ in 0..<1 { dl_histogram_record_ns(h, 6_000_000) }
        let p999 = dl_histogram_summary(h, 0.999)
        XCTAssertEqual(p999.percentileMs, 6.0, accuracy: 0.05)
    }

    func testPercentileIsWithinOneBucketOfTruth() {
        let h = dl_histogram_create()!
        defer { dl_histogram_destroy(h) }
        // Uniform 0...20 ms in 1 us steps: true p99 is 19.8 ms; buckets there are 0.5 ms wide.
        var ns: UInt64 = 0
        while ns <= 20_000_000 { dl_histogram_record_ns(h, ns); ns += 1_000 }
        let s = dl_histogram_summary(h, 0.99)
        XCTAssertGreaterThanOrEqual(s.percentileMs, 19.8 - 1e-6)
        XCTAssertLessThanOrEqual(s.percentileMs, 19.8 + 0.5)
        XCTAssertEqual(s.meanMs, 10.0, accuracy: 0.001)
        XCTAssertEqual(s.maxMs, 20.0, accuracy: 1e-9)
    }

    func testPercentileNeverExceedsMax() {
        let h = dl_histogram_create()!
        defer { dl_histogram_destroy(h) }
        dl_histogram_record_ns(h, 2_000_000_000)  // overflow bucket
        let s = dl_histogram_summary(h, 0.99)
        XCTAssertEqual(s.percentileMs, 2000, accuracy: 1e-9)
        XCTAssertEqual(s.maxMs, 2000, accuracy: 1e-9)
    }

    func testResetClearsEverything() {
        let h = dl_histogram_create()!
        defer { dl_histogram_destroy(h) }
        for _ in 0..<100 { dl_histogram_record_ns(h, 3_000_000) }
        dl_histogram_reset(h)
        XCTAssertEqual(dl_histogram_summary(h, 0.99).count, 0)
        dl_histogram_record_ns(h, 1_000)
        let s = dl_histogram_summary(h, 0.99)
        XCTAssertEqual(s.count, 1)
        XCTAssertEqual(s.maxMs, 0.001, accuracy: 1e-9)
        XCTAssertEqual(s.minMs, 0.001, accuracy: 1e-9)
    }

    func testConcurrentWritersLoseNothing() {
        let h = dl_histogram_create()!
        defer { dl_histogram_destroy(h) }
        DispatchQueue.concurrentPerform(iterations: 4) { i in
            for n in 0..<10_000 { dl_histogram_record_ns(h, UInt64(i * 10_000 + n) * 100) }
        }
        let s = dl_histogram_summary(h, 1.0)
        XCTAssertEqual(s.count, 40_000)
        XCTAssertEqual(s.maxMs, 3.9999, accuracy: 1e-9)
    }
}

final class StatTests: XCTestCase {
    func testSignedMeanMinMax() {
        let s = dl_stat_create()!
        defer { dl_stat_destroy(s) }
        XCTAssertEqual(dl_stat_summary(s).count, 0)
        for v: Int64 in [-3, 5, 1, 6] { dl_stat_record(s, v) }
        let r = dl_stat_summary(s)
        XCTAssertEqual(r.count, 4)
        XCTAssertEqual(r.mean, 2.25, accuracy: 1e-12)
        XCTAssertEqual(r.min, -3)
        XCTAssertEqual(r.max, 6)
        dl_stat_reset(s)
        dl_stat_record(s, 7)
        let after = dl_stat_summary(s)
        XCTAssertEqual(after.min, 7)
        XCTAssertEqual(after.max, 7)
    }
}

/// The frame ring (`--decklink-frames create|alloc`) and the in-flight table (`wrap`) in the bridge
/// are both a DLSlotPool: a free slot is claimed at submit and returned when the card completes it.
final class SlotPoolTests: XCTestCase {
    func testCapacityLimits() {
        XCTAssertNil(dl_slots_create(0))
        XCTAssertNil(dl_slots_create(65))
        let p = dl_slots_create(64)!
        defer { dl_slots_destroy(p) }
        for i in 0..<64 { XCTAssertEqual(dl_slots_acquire(p), Int32(i)) }
        XCTAssertEqual(dl_slots_acquire(p), -1)
        XCTAssertEqual(dl_slots_in_use_count(p), 64)
    }

    func testRingReuseAsCompletionsArrive() {
        // depth 6 -> ring of 8 frames, as in the bridge.
        let depth = 6
        let p = dl_slots_create(Int32(depth + 2))!
        defer { dl_slots_destroy(p) }
        var frames: [UnsafeMutableRawPointer] = []
        for i in 0..<(depth + 2) {
            let frame = UnsafeMutableRawPointer(bitPattern: 0x1000 * (i + 1))!
            frames.append(frame)
            dl_slots_set_key(p, Int32(i), frame)
        }
        // Pre-roll: depth frames queued.
        var queued: [Int32] = []
        for n in 0..<depth {
            let slot = dl_slots_acquire(p)
            XCTAssertGreaterThanOrEqual(slot, 0)
            dl_slots_set_value(p, slot, Int64(n) * 1001)
            queued.append(slot)
        }
        // Steady state: one completion (oldest first), one submit, for many frames. The ring never runs dry
        // and every completed frame is found by its pointer with the display time it was scheduled for.
        for n in depth..<(depth + 1000) {
            let done = queued.removeFirst()
            let found = dl_slots_find_in_use(p, frames[Int(done)])
            XCTAssertEqual(found, done)
            XCTAssertEqual(dl_slots_value(p, found), Int64(n - depth) * 1001)
            XCTAssertTrue(dl_slots_release(p, found))
            let slot = dl_slots_acquire(p)
            XCTAssertGreaterThanOrEqual(slot, 0)
            dl_slots_set_value(p, slot, Int64(n) * 1001)
            queued.append(slot)
            XCTAssertEqual(dl_slots_in_use_count(p), Int32(depth))
        }
        // A completed frame is not found again, and cannot be released twice.
        let done = queued.removeFirst()
        XCTAssertTrue(dl_slots_release(p, done))
        XCTAssertEqual(dl_slots_find_in_use(p, frames[Int(done)]), -1)
        XCTAssertEqual(dl_slots_find(p, frames[Int(done)]), done)
        XCTAssertFalse(dl_slots_release(p, done))
        XCTAssertFalse(dl_slots_release(p, -1))
        XCTAssertFalse(dl_slots_release(p, 99))
    }

    func testRingReportsEmptyWhenEveryFrameIsQueued() {
        let p = dl_slots_create(3)!
        defer { dl_slots_destroy(p) }
        XCTAssertEqual(dl_slots_acquire(p), 0)
        XCTAssertEqual(dl_slots_acquire(p), 1)
        XCTAssertEqual(dl_slots_acquire(p), 2)
        XCTAssertEqual(dl_slots_acquire(p), -1)
        XCTAssertTrue(dl_slots_release(p, 1))
        XCTAssertEqual(dl_slots_acquire(p), 1)
    }

    func testInFlightTableClearsKeyBeforeRelease() {
        // wrap mode: key = the frame object, cleared when it completes so a reused address is not matched.
        let p = dl_slots_create(8)!
        defer { dl_slots_destroy(p) }
        let frame = UnsafeMutableRawPointer(bitPattern: 0xABC0)!
        let slot = dl_slots_acquire(p)
        dl_slots_set_key(p, slot, frame)
        dl_slots_set_value(p, slot, 42)
        XCTAssertEqual(dl_slots_find_in_use(p, frame), slot)
        dl_slots_set_key(p, slot, nil)
        XCTAssertTrue(dl_slots_release(p, slot))
        XCTAssertEqual(dl_slots_find_in_use(p, frame), -1)
        XCTAssertEqual(dl_slots_find(p, frame), -1)
    }

    func testProducerAndConsumerThreads() {
        // Render thread acquires, callback thread releases, as in the bridge. No slot is ever handed out twice.
        let p = dl_slots_create(8)!
        defer { dl_slots_destroy(p) }
        let handoff = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var queue: [Int32] = []
        var doubleIssue = false
        let total = 20_000
        let consumer = Thread {
            for _ in 0..<total {
                handoff.wait()
                lock.lock(); let slot = queue.removeFirst(); lock.unlock()
                if !dl_slots_release(p, slot) { doubleIssue = true }
            }
        }
        consumer.start()
        var produced = 0
        while produced < total {
            let slot = dl_slots_acquire(p)
            if slot < 0 { Thread.sleep(forTimeInterval: 0.00001); continue }
            lock.lock(); queue.append(slot); lock.unlock()
            handoff.signal()
            produced += 1
        }
        while dl_slots_in_use_count(p) > 0 { Thread.sleep(forTimeInterval: 0.001) }
        XCTAssertFalse(doubleIssue)
    }
}

/// `--decklink-frames alloc`: the bridge's IDeckLinkMemoryAllocator is a thin COM shell over DLBufferPool.
/// These tests drive the pool the way the driver drives the allocator.
final class BufferPoolTests: XCTestCase {
    let frameBytes = 1920 * 2 * 1080   // 1080p 8-bit 4:2:2

    func testBuffersArePageAlignedAndRoundedUp() {
        let pool = dl_buffers_create(4, frameBytes)!
        defer { dl_buffers_destroy(pool) }
        let page = Int(getpagesize())
        let stats = dl_buffers_stats(pool)
        XCTAssertEqual(stats.count, 4)
        XCTAssertGreaterThanOrEqual(stats.bufferSize, frameBytes)
        XCTAssertEqual(Int(stats.bufferSize) % page, 0)
        var seen = Set<Int>()
        for _ in 0..<4 {
            let buffer = dl_buffers_allocate(pool, frameBytes)!
            XCTAssertEqual(Int(bitPattern: buffer) % page, 0)
            seen.insert(Int(bitPattern: buffer))
            // Writable over the whole requested size.
            buffer.storeBytes(of: 0xAB, toByteOffset: frameBytes - 1, as: UInt8.self)
        }
        XCTAssertEqual(seen.count, 4)
    }

    func testFakeDriverSeesTheSameAddressesForever() {
        // A fake driver: creates depth+2 frames (one AllocateBuffer each), destroys them on stop
        // (ReleaseBuffer), and does it again on the next start. The addresses never change.
        let depth = 6
        let pool = dl_buffers_create(Int32(depth + 2), frameBytes)!
        defer { dl_buffers_destroy(pool) }
        var first = Set<Int>()
        for _ in 0..<(depth + 2) { first.insert(Int(bitPattern: dl_buffers_allocate(pool, frameBytes)!)) }
        for address in first { XCTAssertTrue(dl_buffers_release(pool, UnsafeMutableRawPointer(bitPattern: address)!)) }
        var second = Set<Int>()
        for _ in 0..<(depth + 2) { second.insert(Int(bitPattern: dl_buffers_allocate(pool, frameBytes)!)) }
        XCTAssertEqual(first, second)
        let stats = dl_buffers_stats(pool)
        XCTAssertEqual(stats.allocations, UInt64(2 * (depth + 2)))
        XCTAssertEqual(stats.releases, UInt64(depth + 2))
        XCTAssertEqual(stats.inUse, Int32(depth + 2))
        XCTAssertEqual(stats.peakInUse, Int32(depth + 2))
        XCTAssertEqual(stats.failedAllocations, 0)
    }

    func testRefusesOversizeAndExhaustion() {
        let pool = dl_buffers_create(2, frameBytes)!
        defer { dl_buffers_destroy(pool) }
        let size = Int(dl_buffers_stats(pool).bufferSize)
        XCTAssertNil(dl_buffers_allocate(pool, size + 1))
        XCTAssertNotNil(dl_buffers_allocate(pool, size))
        XCTAssertNotNil(dl_buffers_allocate(pool, 16))
        XCTAssertNil(dl_buffers_allocate(pool, 16))
        XCTAssertEqual(dl_buffers_stats(pool).failedAllocations, 2)
    }

    func testBadReleasesAreCountedNotFatal() {
        let pool = dl_buffers_create(2, 4096)!
        defer { dl_buffers_destroy(pool) }
        let buffer = dl_buffers_allocate(pool, 4096)!
        XCTAssertTrue(dl_buffers_owns(pool, buffer))
        XCTAssertTrue(dl_buffers_release(pool, buffer))
        XCTAssertFalse(dl_buffers_release(pool, buffer))                       // twice
        var local = 0
        XCTAssertFalse(withUnsafeMutablePointer(to: &local) { dl_buffers_release(pool, $0) }) // not ours
        XCTAssertFalse(dl_buffers_owns(pool, UnsafeRawPointer(bitPattern: 0x10)!))
        XCTAssertEqual(dl_buffers_stats(pool).badReleases, 2)
    }

    func testRejectsBadSizes() {
        XCTAssertNil(dl_buffers_create(0, 4096))
        XCTAssertNil(dl_buffers_create(65, 4096))
        XCTAssertNil(dl_buffers_create(2, 0))
    }

    func testConcurrentAllocateRelease() {
        let pool = dl_buffers_create(8, 4096)!
        defer { dl_buffers_destroy(pool) }
        DispatchQueue.concurrentPerform(iterations: 4) { _ in
            for _ in 0..<5_000 {
                if let buffer = dl_buffers_allocate(pool, 4096) {
                    XCTAssertTrue(dl_buffers_release(pool, buffer))
                }
            }
        }
        let stats = dl_buffers_stats(pool)
        XCTAssertEqual(stats.inUse, 0)
        XCTAssertEqual(stats.badReleases, 0)
        XCTAssertEqual(stats.allocations, stats.releases)
        XCTAssertLessThanOrEqual(stats.peakInUse, 8)
    }
}
