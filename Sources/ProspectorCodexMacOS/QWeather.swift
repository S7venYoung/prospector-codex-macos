import Foundation
import Security

struct QWeatherConfiguration: Sendable {
    let host: String
    let key: String
    init(host: String, key: String) throws {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard host.hasSuffix(".qweatherapi.com"), host.count > 16,
              host.utf8.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 45 || $0 == 46 }),
              !host.contains(".."), !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !key.contains("\r"), !key.contains("\n") else {
            throw BridgeError.serial("请填写和风天气专属 API Host（不含 https://）和 API Key")
        }
        self.host = host; self.key = key.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func request(path: String, query: [URLQueryItem] = []) -> URLRequest {
        var url = URLComponents(); url.scheme = "https"; url.host = host; url.path = path; url.queryItems = query.isEmpty ? nil : query
        var request = URLRequest(url: url.url!); request.timeoutInterval = 15
        request.setValue(key, forHTTPHeaderField: "X-QW-Api-Key")
        return request
    }
    static func load() throws -> Self {
        try Self(host: UserDefaults.standard.string(forKey: "prospector.qweatherHost") ?? "", key: WeatherCredential.read() ?? "")
    }
}
enum WeatherCredential {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "dev.s7venyoung.prospector.weather", kSecAttrAccount as String: "qweather-api-key"]
    }
    static func read() -> String? {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func save(_ key: String) throws {
        let data = Data(key.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query; q[kSecValueData as String] = data; q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(q as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw BridgeError.serial("无法保存天气凭据到钥匙串（\(status)）") }
    }
}
enum WeatherAPI {
    private struct Search: Decodable {
        struct Location: Decodable { let id: String; let name: String; let lat: String; let lon: String; let adm1: String?; let adm2: String?; let country: String? }
        let code: String; let location: [Location]?
    }
    private struct Forecast: Decodable {
        struct Condition: Decodable { let code: String }
        struct Temperature: Decodable { let value: Double; let unit: String }
        struct Metadata: Decodable { let attributions: [String]? }
        let metadata: Metadata?
        let validTime: String; let condition: Condition; let temperature: Temperature
    }
    private static func get(_ request: URLRequest) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BridgeError.serial("和风天气响应无效") }
        guard http.statusCode == 200, data.count < 1_000_000 else {
            throw BridgeError.serial("和风天气请求失败（HTTP \(http.statusCode)）；请检查凭据、权限或额度")
        }
        return data
    }
    static func search(_ name: String) async throws -> [WeatherCity] {
        let config = try QWeatherConfiguration.load()
        let request = config.request(path: "/geo/v2/city/lookup", query: [.init(name: "location", value: name), .init(name: "range", value: "cn"), .init(name: "number", value: "10"), .init(name: "lang", value: "zh")])
        return try decodeCities(await get(request))
    }
    static func decodeCities(_ data: Data) throws -> [WeatherCity] {
        let result = try JSONDecoder().decode(Search.self, from: data)
        if result.code == "404" { return [] }
        guard result.code == "200" else { throw BridgeError.serial("和风城市搜索失败（\(result.code)）") }
        return (result.location ?? []).compactMap { city in
            guard let id = Int(city.id), let lat = Double(city.lat), let lon = Double(city.lon), lat.isFinite, lon.isFinite,
                  (-90...90).contains(lat), (-180...180).contains(lon) else { return nil }
            return WeatherCity(id: id, name: city.name, latitude: lat, longitude: lon,
                admin1: [city.adm2, city.adm1].compactMap { $0 }.filter { $0 != city.name }.joined(separator: " · "), country: city.country)
        }
    }
    static func decode(_ data: Data, city: WeatherCity, now: Date = Date()) throws -> WindowWeather {
        let v = try JSONDecoder().decode(Forecast.self, from: data)
        let formatter = ISO8601DateFormatter(); formatter.formatOptions = [.withInternetDateTime]
        // v1 can omit the seconds component in validTime.
        var timestamp = v.validTime
        if timestamp.count == 17 && timestamp.hasSuffix("Z") { timestamp = String(timestamp.dropLast()) + ":00Z" }
        let parsed = formatter.date(from: timestamp)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let observed = parsed ?? formatter.date(from: timestamp), observed <= now.addingTimeInterval(300), observed >= now.addingTimeInterval(-604800),
              v.temperature.unit == "°C", v.temperature.value.isFinite, (-80...60).contains(v.temperature.value),
              let code = Int(v.condition.code), let kind = WindowWeather.category(code) else {
            throw BridgeError.serial("和风天气数据无效；保留最近天气")
        }
        return WindowWeather(kind: kind, temperatureDeciC: Int((v.temperature.value * 10).rounded()),
            isDay: isDay(at: now, latitude: city.latitude, longitude: city.longitude), observedAt: observed, attributions: Array(Set(v.metadata?.attributions ?? [])).sorted())
    }
    // NOAA solar equations: https://gml.noaa.gov/grad/solcalc/solareqns.PDF
    // Solar elevation at the selected coordinates; does not use the Mac's time zone.
    static func isDay(at date: Date, latitude: Double, longitude: Double) -> Bool {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let day = Double(calendar.ordinality(of: .day, in: .year, for: date) ?? 1)
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        let hour = Double(parts.hour ?? 0) + Double(parts.minute ?? 0)/60 + Double(parts.second ?? 0)/3600
        let yearDays = Double(calendar.range(of: .day, in: .year, for: date)?.count ?? 365)
        let gamma = 2 * Double.pi / yearDays * (day - 1 + (hour - 12)/24)
        let eq = 229.18 * (0.000075 + 0.001868*cos(gamma) - 0.032077*sin(gamma) - 0.014615*cos(2*gamma) - 0.040849*sin(2*gamma))
        let dec = 0.006918 - 0.399912*cos(gamma) + 0.070257*sin(gamma) - 0.006758*cos(2*gamma) + 0.000907*sin(2*gamma) - 0.002697*cos(3*gamma) + 0.00148*sin(3*gamma)
        let angle = (hour*60 + eq + 4*longitude)/4 - 180
        let rad = latitude * .pi / 180
        let elevation = sin(rad)*sin(dec) + cos(rad)*cos(dec)*cos(angle * .pi / 180)
        return elevation > sin(-0.833 * .pi / 180)
    }
    static func current(_ city: WeatherCity) async throws -> WindowWeather {
        guard city.latitude.isFinite, city.longitude.isFinite, (-90...90).contains(city.latitude), (-180...180).contains(city.longitude) else { throw BridgeError.invalidResponse }
        let config = try QWeatherConfiguration.load()
        let lat = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), city.latitude)
        let lon = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), city.longitude)
        return try decode(await get(config.request(path: "/weather/v1/current/\(lat)/\(lon)", query: [.init(name: "lang", value: "zh")])), city: city)
    }
}
