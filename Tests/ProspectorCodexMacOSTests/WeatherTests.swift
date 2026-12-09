import XCTest
@testable import ProspectorCodexMacOS

final class WeatherTests: XCTestCase {
    private var city: WeatherCity { .init(id: 101010100, name: "北京", latitude: 39.9, longitude: 116.4, admin1: "北京", country: "中国") }
    func testWeatherCategoriesAndUnknown() {
        XCTAssertEqual(WindowWeather.category(100), 1)
        XCTAssertEqual(WindowWeather.category(104), 2)
        XCTAssertEqual(WindowWeather.category(509), 5)
        XCTAssertEqual(WindowWeather.category(313), 3)
        XCTAssertEqual(WindowWeather.category(407), 4)
        XCTAssertEqual(WindowWeather.category(304), 6)
        XCTAssertNil(WindowWeather.category(999))
        XCTAssertNil(WindowWeather.category(0))
    }
    func testProviderValidationAndObservationAge() throws {
        let now = ISO8601DateFormatter().date(from: "2026-12-09T20:00:00Z")!
        let data = Data(#"{"validTime":"2026-12-09T19:30Z","condition":{"code":"401"},"temperature":{"value":-7.4,"unit":"°C"}}"#.utf8)
        let weather = try WeatherAPI.decode(data, city: city, now: now)
        XCTAssertEqual(weather.temperatureDeciC, -74)
        XCTAssertFalse(weather.isDay)
        XCTAssertEqual(weather.kind, 4)
        let body = try Proto.child(field: 2, in: weather.payload(now: now))
        XCTAssertEqual(try Proto.unsigned(field: 2, in: body), 926)
        XCTAssertEqual(try Proto.unsigned(field: 4, in: body), 1800)
        for invalid in ["null", "100", "-100"] {
            let b = Data("{\"validTime\":\"2026-12-09T19:30Z\",\"condition\":{\"code\":\"401\"},\"temperature\":{\"value\":\(invalid),\"unit\":\"°C\"}}".utf8)
            XCTAssertThrowsError(try WeatherAPI.decode(b, city: city, now: now))
        }
        XCTAssertThrowsError(try WeatherAPI.decode(data, city: city, now: now.addingTimeInterval(604800)))
        XCTAssertThrowsError(try WeatherAPI.decode(data, city: city, now: now.addingTimeInterval(-3600)))
    }
    func testCredentialsCannotSendKeyToOtherHosts() throws {
        for host in ["evil.example", "abc.qweatherapi.com.evil.example", "https://abc.qweatherapi.com", "abc.qweatherapi.com/path"] {
            XCTAssertThrowsError(try QWeatherConfiguration(host: host, key: "fixture-key"))
        }
        let config = try QWeatherConfiguration(host: "abc.qweatherapi.com", key: "fixture-key")
        let request = config.request(path: "/geo/v2/city/lookup", query: [.init(name: "location", value: "北京")])
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-QW-Api-Key"), "fixture-key")
        XCTAssertFalse(request.url!.absoluteString.contains("fixture-key"))
    }
    func testCitySearchAndSolarDay() throws {
        let data = Data(#"{"code":"200","location":[{"id":"101010100","name":"北京","lat":"39.90","lon":"116.40","adm1":"北京市","adm2":"北京市","country":"中国"}]}"#.utf8)
        XCTAssertEqual(try WeatherAPI.decodeCities(data).first?.latitude, 39.9)
        XCTAssertTrue(try WeatherAPI.decodeCities(Data(#"{"code":"404"}"#.utf8)).isEmpty)
        XCTAssertThrowsError(try WeatherAPI.decodeCities(Data(#"{"code":"401"}"#.utf8)))
        let noon = ISO8601DateFormatter().date(from: "2026-12-09T04:00:00Z")!
        XCTAssertTrue(WeatherAPI.isDay(at: noon, latitude: 39.9, longitude: 116.4))
        XCTAssertFalse(WeatherAPI.isDay(at: noon.addingTimeInterval(43200), latitude: 39.9, longitude: 116.4))
    }
}
