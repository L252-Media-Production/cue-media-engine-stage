import Foundation
import OutputDiagnostics
import XCTest

/// `StageEngine --bare-outputs`: test-pattern fills, v210 packing and the small pacing helpers.
final class V210PackingTests: XCTestCase {
    private func words(_ bytes: [UInt8]) -> [UInt32] {
        stride(from: 0, to: bytes.count, by: 4).map { i in
            UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24
        }
    }

    private func pack(y: [UInt16], cb: [UInt16], cr: [UInt16], width: Int, rowBytes: Int) -> [UInt8]? {
        var row = [UInt8](repeating: 0xEE, count: rowBytes)
        let ok = row.withUnsafeMutableBytes { dl_v210_pack_row(y, cb, cr, Int32(width), $0.baseAddress, rowBytes) }
        return ok ? row : nil
    }

    func testRowBytes() {
        XCTAssertEqual(dl_pattern_row_bytes(DL_PIXEL_FORMAT_V210, 1920), 5120)   // 40 groups of 48 pixels
        XCTAssertEqual(dl_pattern_row_bytes(DL_PIXEL_FORMAT_V210, 1280), 3456)   // 26.67 -> 27 x 128
        XCTAssertEqual(dl_pattern_row_bytes(DL_PIXEL_FORMAT_V210, 6), 128)       // padded to 128
        XCTAssertEqual(dl_pattern_row_bytes(DL_PIXEL_FORMAT_V210, 48), 128)
        XCTAssertEqual(dl_pattern_row_bytes(DL_PIXEL_FORMAT_V210, 49), 256)
        XCTAssertEqual(dl_pattern_row_bytes(DL_PIXEL_FORMAT_2VUY, 1920), 3840)
        XCTAssertEqual(dl_pattern_row_bytes(0x1234, 1920), 0)
        XCTAssertEqual(dl_pattern_row_bytes(DL_PIXEL_FORMAT_V210, 1), 0)
    }

    func testKnownPixelsPackToHandComputedWords() {
        // Y0..Y5 = 100..600, (Cb, Cr) = (10, 11), (20, 21), (30, 31):
        //   w0 = Cb0 | Y0<<10 | Cr0<<20 = 10 | 100<<10 | 11<<20  = 0x00B1900A
        //   w1 = Y1 | Cb1<<10 | Y2<<20  = 200 | 20<<10 | 300<<20 = 0x12C050C8
        //   w2 = Cr1 | Y3<<10 | Cb2<<20 = 21 | 400<<10 | 30<<20  = 0x01E64015
        //   w3 = Y4 | Cr2<<10 | Y5<<20  = 500 | 31<<10 | 600<<20 = 0x25807DF4
        let row = pack(y: [100, 200, 300, 400, 500, 600], cb: [10, 20, 30], cr: [11, 21, 31], width: 6, rowBytes: 128)!
        XCTAssertEqual(Array(words(row).prefix(4)), [0x00B1_900A, 0x12C0_50C8, 0x01E6_4015, 0x2580_7DF4])
        XCTAssertEqual(Array(row.prefix(4)), [0x0A, 0x90, 0xB1, 0x00])   // little-endian bytes
        XCTAssertTrue(row[16...].allSatisfy { $0 == 0 })                // padding to 128 is zeroed
    }

    func testBlackPacksToTheStandardV210Words() {
        // Video black (Y 64, Cb = Cr = 512) is the familiar 0x20010200 0x04080040 repeating pattern.
        let width = 1920
        let rowBytes = dl_pattern_row_bytes(DL_PIXEL_FORMAT_V210, Int32(width))
        let row = pack(y: Array(repeating: 64, count: width), cb: Array(repeating: 512, count: width / 2),
                       cr: Array(repeating: 512, count: width / 2), width: width, rowBytes: rowBytes)!
        let w = words(row)
        XCTAssertEqual(w.count, 1280)
        for i in stride(from: 0, to: w.count, by: 4) {
            XCTAssertEqual(Array(w[i..<i + 4]), [0x2001_0200, 0x0408_0040, 0x2001_0200, 0x0408_0040])
        }
    }

    func testPartialGroupAndMasking() {
        // 4 pixels: components of pixels 4 and 5 (and chroma pair 2) are written as 0; values masked to 10 bits.
        let row = pack(y: [0xFFFF, 1, 2, 3], cb: [5, 6], cr: [7, 8], width: 4, rowBytes: 128)!
        let w = words(row)
        XCTAssertEqual(w[0], 5 | 0x3FF << 10 | 7 << 20)
        XCTAssertEqual(w[1], 1 | 6 << 10 | 2 << 20)
        XCTAssertEqual(w[2], 8 | 3 << 10 | 0 << 20)
        XCTAssertEqual(w[3], 0)
    }

    func testRefusesShortRow() {
        XCTAssertNil(pack(y: Array(repeating: 64, count: 1920), cb: Array(repeating: 512, count: 960),
                          cr: Array(repeating: 512, count: 960), width: 1920, rowBytes: 5119))
    }
}

final class PatternFillTests: XCTestCase {
    let width = 1920, height = 1080

    private func fill(_ format: UInt32, bar: Int, markers: Int = 0) -> (bytes: [UInt8], rowBytes: Int) {
        let rowBytes = dl_pattern_row_bytes(format, Int32(width))
        var frame = [UInt8](repeating: 0xEE, count: rowBytes * height)
        let ok = frame.withUnsafeMutableBytes {
            dl_pattern_fill(format, $0.baseAddress, rowBytes, Int32(width), Int32(height), Int32(bar), 24, Int32(markers))
        }
        XCTAssertTrue(ok)
        return (frame, rowBytes)
    }

    /// Luma of pixel x in row r of a 2vuy frame (8-bit).
    private func luma2vuy(_ f: (bytes: [UInt8], rowBytes: Int), x: Int, row: Int) -> UInt8 {
        f.bytes[row * f.rowBytes + (x / 2) * 4 + 1 + (x % 2) * 2]
    }

    /// Luma of pixel x in row r of a v210 frame (10-bit).
    private func lumaV210(_ f: (bytes: [UInt8], rowBytes: Int), x: Int, row: Int) -> UInt16 {
        // Position of Y within a 6-pixel group: (word, shift).
        let place: [(Int, Int)] = [(0, 10), (1, 0), (1, 20), (2, 10), (3, 0), (3, 20)]
        let (word, shift) = place[x % 6]
        let o = row * f.rowBytes + (x / 6) * 16 + word * 4
        let w = UInt32(f.bytes[o]) | UInt32(f.bytes[o + 1]) << 8 | UInt32(f.bytes[o + 2]) << 16 | UInt32(f.bytes[o + 3]) << 24
        return UInt16((w >> UInt32(shift)) & 0x3FF)
    }

    func test2vuyBarPositionAndLevels() {
        // Bar 3 of 24 on 1920 px: x = 240..319 white (235), the rest black (16); chroma neutral (128).
        let f = fill(DL_PIXEL_FORMAT_2VUY, bar: 3)
        for row in [0, 539, 1079] {
            XCTAssertEqual(luma2vuy(f, x: 239, row: row), 16)
            XCTAssertEqual(luma2vuy(f, x: 240, row: row), 235)
            XCTAssertEqual(luma2vuy(f, x: 319, row: row), 235)
            XCTAssertEqual(luma2vuy(f, x: 320, row: row), 16)
            XCTAssertEqual(f.bytes[row * f.rowBytes], 128)        // Cb
            XCTAssertEqual(f.bytes[row * f.rowBytes + 2], 128)    // Cr
        }
    }

    func testV210BarPositionAndLevels() {
        let f = fill(DL_PIXEL_FORMAT_V210, bar: 23)                // last step: x = 1840..1919
        XCTAssertEqual(f.rowBytes, 5120)
        XCTAssertEqual(lumaV210(f, x: 1839, row: 10), 64)
        XCTAssertEqual(lumaV210(f, x: 1840, row: 10), 940)
        XCTAssertEqual(lumaV210(f, x: 1919, row: 10), 940)
        XCTAssertEqual(lumaV210(f, x: 0, row: 10), 64)
    }

    func testEveryRingFrameMovesTheBarOneStep() {
        for bar in 0..<24 {
            let f = fill(DL_PIXEL_FORMAT_2VUY, bar: bar)
            let lit = (0..<width).filter { luma2vuy(f, x: $0, row: 500) == 235 }
            XCTAssertEqual(lit.first, bar * 80)
            XCTAssertEqual(lit.count, 80)
        }
        // Bar index wraps like the ring.
        let wrapped = fill(DL_PIXEL_FORMAT_2VUY, bar: 25)
        XCTAssertEqual(luma2vuy(wrapped, x: 80, row: 500), 235)
    }

    func testMarkersShowTheOutputNumber() {
        // 3 markers: 40x40 squares at x = 40, 120, 200, rows 40..79. Bar 23 keeps them clear of the bar.
        for format in [DL_PIXEL_FORMAT_2VUY, DL_PIXEL_FORMAT_V210] {
            let f = fill(format, bar: 23, markers: 3)
            func lit(_ x: Int, _ row: Int) -> Bool {
                format == DL_PIXEL_FORMAT_2VUY ? luma2vuy(f, x: x, row: row) == 235 : lumaV210(f, x: x, row: row) == 940
            }
            XCTAssertTrue(lit(40, 40))
            XCTAssertTrue(lit(79, 79))
            XCTAssertFalse(lit(80, 60))
            XCTAssertTrue(lit(120, 60))
            XCTAssertTrue(lit(200, 60))
            XCTAssertFalse(lit(280, 60))     // no 4th marker
            XCTAssertFalse(lit(40, 39))      // above the squares
            XCTAssertFalse(lit(40, 80))      // below the squares
        }
    }

    func testRejectsBadArguments() {
        var buffer = [UInt8](repeating: 0, count: 16)
        buffer.withUnsafeMutableBytes { b in
            XCTAssertFalse(dl_pattern_fill(0x1234, b.baseAddress, 16, 4, 1, 0, 24, 0))          // format
            XCTAssertFalse(dl_pattern_fill(DL_PIXEL_FORMAT_2VUY, b.baseAddress, 4, 4, 1, 0, 24, 0)) // short row
            XCTAssertFalse(dl_pattern_fill(DL_PIXEL_FORMAT_2VUY, b.baseAddress, 8, 4, 1, 0, 0, 0))  // bar count
            XCTAssertFalse(dl_pattern_fill(DL_PIXEL_FORMAT_2VUY, nil, 8, 4, 1, 0, 24, 0))
        }
    }
}

final class BarePacingTests: XCTestCase {
    func testRingSlotsCycle() {
        XCTAssertEqual((0..<50).map { dl_ring_slot(Int64($0), 24) }, (0..<50).map { Int32($0 % 24) })
        XCTAssertEqual(dl_ring_slot(-1, 24), 23)
        XCTAssertEqual(dl_ring_slot(5, 0), 0)
    }

    func testExpectedCompletionAt5994() {
        // 1080p59.94: duration 1001 / 60000. Frame 0 ends one frame after start; frame 59,999 ends 1001 s after.
        XCTAssertEqual(dl_expected_completion_ns(1_000, 0, 1001, 60000), 1_000 + 16_683_333)
        XCTAssertEqual(dl_expected_completion_ns(0, 59_999, 1001, 60000), 1_001_000_000_000)
        // No overflow after days of frames.
        XCTAssertEqual(dl_expected_completion_ns(0, 59_999_999, 1001, 60000), 1_001_000_000_000_000)
    }

    func testRateFromCompletionTimes() {
        let s = dl_stat_create()!
        defer { dl_stat_destroy(s) }
        XCTAssertEqual(dl_rate_fps(dl_stat_summary(s)), 0)
        // 601 completions 1001/60 ms apart: 600 intervals in 10.01 s = 59.94 fps.
        for i in 0...600 { dl_stat_record(s, Int64((Double(i) * 1_001_000_000_000.0 / 60_000.0).rounded())) }
        XCTAssertEqual(dl_rate_fps(dl_stat_summary(s)), 60_000.0 / 1001.0, accuracy: 0.001)
        dl_stat_reset(s)
        dl_stat_record(s, 5)
        XCTAssertEqual(dl_rate_fps(dl_stat_summary(s)), 0)
    }
}
