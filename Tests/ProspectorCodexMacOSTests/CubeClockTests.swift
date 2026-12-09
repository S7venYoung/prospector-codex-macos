import XCTest
@testable import ProspectorCodexMacOS

final class CubeClockTests: XCTestCase {
    func testSystemClockAndTimezone() {
        let date = Date(timeIntervalSince1970: 1704067200)
        XCTAssertEqual(CubeProtocol.clockFrame(now: date, timeZone: TimeZone(secondsFromGMT: 28800)!),
                       "CLOCK1 1704067200 28800\n")
        let zone = TimeZone(identifier: "America/New_York")!
        XCTAssertEqual(CubeProtocol.clockFrame(now: date, timeZone: zone), "CLOCK1 1704067200 -18000\n")
        let summer = Date(timeIntervalSince1970: 1719792000)
        XCTAssertEqual(CubeProtocol.clockFrame(now: summer, timeZone: zone), "CLOCK1 1719792000 -14400\n")
    }
}
