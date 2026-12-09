import XCTest
@testable import ProspectorCodexMacOS

final class CubeWeatherTests: XCTestCase {
    func testCategoriesAndRealObservationAge() {
        for (code, kind) in [(0,1),(3,2),(61,3),(75,4),(45,5),(99,6)] {
            XCTAssertEqual(CubeWeatherReading.category(code), kind)
        }
        XCTAssertNil(CubeWeatherReading.category(255))
        let reading = CubeWeatherReading(kind: 4, temperatureDeciC: -70, isDay: false, observedAt: 1000)
        XCTAssertEqual(reading.frame(now: 4600), "WEATHER1 4 930 0 3600\n")
        XCTAssertNil(reading.frame(now: 699))
        XCTAssertNil(reading.frame(now: 606000))
        XCTAssertNil(CubeWeatherReading(kind: 8, temperatureDeciC: 0, isDay: true, observedAt: 1000).frame(now: 1000))
    }
    func testExplicitDisableClearsWeather() {
        let suite = "CubeWeatherTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(CubeWeatherReader.shared.frame(settings: defaults), "WEATHER1 0 1000 1 0\n")
        defaults.set(true, forKey: "cube.syncWeather")
        XCTAssertEqual(CubeWeatherReader.shared.frame(settings: defaults), "WEATHER1 0 1000 1 0\n")
    }
}
