import XCTest
@testable import ProspectorCodexMacOS

final class CubeWeatherTests: XCTestCase {
    func testSharedWeatherKeepsObservationAge() {
        let value = WindowWeather(kind: 4, temperatureDeciC: -70, isDay: false,
                                  observedAt: Date(timeIntervalSince1970: 1000))
        XCTAssertEqual(value.cubeFrame(now: Date(timeIntervalSince1970: 4600)),
                       "WEATHER1 4 930 0 3600\n")
        XCTAssertNil(value.cubeFrame(now: Date(timeIntervalSince1970: 699)))
        XCTAssertNil(value.cubeFrame(now: Date(timeIntervalSince1970: 606000)))
    }
    func testDisableAndInvalidWeather() {
        XCTAssertTrue(WindowWeather.disabled.cubeFrame()!.hasPrefix("WEATHER1 0 1000 1 "))
        XCTAssertNil(WindowWeather(kind: 7, temperatureDeciC: 0, isDay: true,
                                  observedAt: Date()).cubeFrame())
        XCTAssertNil(WindowWeather(kind: 1, temperatureDeciC: 601, isDay: true,
                                  observedAt: Date()).cubeFrame())
    }
}
