import XCTest
@testable import ProspectorCodexMacOS

final class WeatherTests: XCTestCase {
    func testWeatherCategoriesAndUnknown() {
        XCTAssertEqual(WindowWeather.category(0), 1)
        XCTAssertEqual(WindowWeather.category(3), 2)
        XCTAssertEqual(WindowWeather.category(45), 5)
        XCTAssertEqual(WindowWeather.category(67), 3)
        XCTAssertEqual(WindowWeather.category(86), 4)
        XCTAssertEqual(WindowWeather.category(99), 6)
        XCTAssertNil(WindowWeather.category(123))
    }
    func testProviderValidationAndObservationAge() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let data = Data(#"{"current":{"time":1799998200,"temperature_2m":-7.4,"weather_code":73,"is_day":0}}"#.utf8)
        let weather = try WeatherAPI.decode(data, now: now)
        XCTAssertEqual(weather.temperatureDeciC, -74)
        XCTAssertFalse(weather.isDay)
        XCTAssertEqual(weather.kind, 4)
        let body = try Proto.child(field: 2, in: weather.payload(now: now))
        XCTAssertEqual(try Proto.unsigned(field: 2, in: body), 926)
        XCTAssertEqual(try Proto.unsigned(field: 4, in: body), 1800)
        for invalid in ["null", "100", "-100"] {
            let b = Data("{\"current\":{\"time\":1799998200,\"temperature_2m\":\(invalid),\"weather_code\":73,\"is_day\":0}}".utf8)
            XCTAssertThrowsError(try WeatherAPI.decode(b, now: now))
        }
        XCTAssertThrowsError(try WeatherAPI.decode(data, now: now.addingTimeInterval(604800)))
    }
}
