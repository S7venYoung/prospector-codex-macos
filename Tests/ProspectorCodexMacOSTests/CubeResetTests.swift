import XCTest
@testable import ProspectorCodexMacOS
final class CubeResetTests: XCTestCase {
    func testBothResetWindowsAndLegacyCompatibility() {
        var metrics = CodexMetrics(usedPercent: 87, weekUsedPercent: 77, totalTokens: 123,
                                  resetInMinutes: 10, updatedAt: 1704060000)
        metrics.quotaAgeSeconds = 0
        metrics.primaryResetAt = 1704067200
        metrics.secondaryResetAt = 1704672000
        let zone = TimeZone(secondsFromGMT: 28800)!
        XCTAssertEqual(CubeProtocol.frame(metrics, version: 4, timeZone: zone),
                       "CODEX4 13 23 123 0 120 1704067200 28800 1704672000 28800\n")
        XCTAssertEqual(CubeProtocol.frame(metrics, version: 3, timeZone: zone),
                       "CODEX3 13 23 123 0 120 1704067200 28800\n")
        var unknownWeekly = CodexMetrics(usedPercent: 87, weekUsedPercent: nil, totalTokens: 123,
                                        resetInMinutes: 10, updatedAt: 1704060000)
        unknownWeekly.secondaryResetAt = 1704672000
        XCTAssertTrue(CubeProtocol.frame(unknownWeekly, version: 4, timeZone: zone).hasSuffix(" -1 0\n"))
    }
}
