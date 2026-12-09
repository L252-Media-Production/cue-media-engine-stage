import XCTest
@testable import Engine

final class OutputFrameRateTests: XCTestCase {
    func testDurationTimesRateIsOne() {
        for rate in OutputFrameRate.allCases {
            XCTAssertEqual(rate.frameSeconds * rate.framesPerSecond, 1.0, accuracy: 1e-12, "\(rate)")
            XCTAssertEqual(Double(rate.frameDuration) * rate.framesPerSecond, Double(rate.timeScale), accuracy: 1e-9)
        }
    }

    func testExactRates() {
        XCTAssertEqual(OutputFrameRate.fps5994.framesPerSecond, 60000.0 / 1001.0)
        XCTAssertEqual(OutputFrameRate.fps2997.framesPerSecond, 30000.0 / 1001.0)
        XCTAssertEqual(OutputFrameRate.fps30.framesPerSecond, 30.0)
        XCTAssertEqual(OutputFrameRate.fps5994.timeScale, 60000)
        XCTAssertEqual(OutputFrameRate.fps5994.frameDuration, 1001)
        XCTAssertEqual(OutputFrameRate.fps2997.timeScale, 30000)
        XCTAssertEqual(OutputFrameRate.fps2997.frameDuration, 1001)
        XCTAssertEqual(OutputFrameRate.fps30.timeScale, 30)
        XCTAssertEqual(OutputFrameRate.fps30.frameDuration, 1)
    }

    func test5994IsExactlyTwice2997() {
        XCTAssertEqual(OutputFrameRate.fps5994.framesPerSecond, 2 * OutputFrameRate.fps2997.framesPerSecond)
        XCTAssertEqual(OutputFrameRate.fps2997.frameSeconds, 2 * OutputFrameRate.fps5994.frameSeconds, accuracy: 1e-15)
    }

    func testFrameMilliseconds() {
        XCTAssertEqual(OutputFrameRate.fps5994.frameMs, 16.683, accuracy: 0.001)
        XCTAssertEqual(OutputFrameRate.fps2997.frameMs, 33.367, accuracy: 0.001)
        XCTAssertEqual(OutputFrameRate.fps30.frameMs, 33.333, accuracy: 0.001)
    }

    func testTokensAndNames() {
        XCTAssertEqual(OutputFrameRate.default, .fps5994)
        XCTAssertEqual(OutputFrameRate.allCases.map(\.token), ["5994", "2997", "30"])
        for rate in OutputFrameRate.allCases { XCTAssertEqual(OutputFrameRate(token: rate.token), rate) }
        XCTAssertNil(OutputFrameRate(token: "60"))
        XCTAssertEqual(OutputFrameRate.fps2997.displayName, "1080p29.97")
        XCTAssertEqual(OutputFrameRate.fps30.shortName, "30")
    }

    func testCapacityAndNearest() {
        XCTAssertEqual(OutputFrameRate.fps5994.capacityUnits, 1.0)
        XCTAssertEqual(OutputFrameRate.fps2997.capacityUnits, 0.5)
        XCTAssertEqual(OutputFrameRate.fps30.capacityUnits, 0.5)
        XCTAssertEqual(OutputFrameRate.nearest(to: 59.94), .fps5994)
        XCTAssertEqual(OutputFrameRate.nearest(to: 29.97), .fps2997)
        XCTAssertEqual(OutputFrameRate.nearest(to: 30.0), .fps30)
    }
}
