import Foundation

struct CubeWeatherReading {
    let kind: Int
    let temperatureDeciC: Int
    let isDay: Bool
    let observedAt: TimeInterval

    func frame(now: TimeInterval) -> String? {
        guard (1...6).contains(kind), (-800...600).contains(temperatureDeciC),
              observedAt.isFinite, observedAt <= now + 300 else { return nil }
        let age = max(0, Int(now - observedAt))
        guard age <= 604800 else { return nil }
        return "WEATHER1 \(kind) \(temperatureDeciC + 1000) \(isDay ? 1 : 0) \(age)\n"
    }

    static func category(_ code: Int) -> Int? {
        switch code {
        case 0: return 1
        case 1...3: return 2
        case 45, 48: return 5
        case 51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80...82: return 3
        case 71, 73, 75, 77, 85, 86: return 4
        case 95, 96, 99: return 6
        default: return nil
        }
    }
}

// Called on SyncModel's serial utility queue, before parallel device sends.
final class CubeWeatherReader {
    static let shared = CubeWeatherReader()
    private var city = ""
    private var coordinates: (Double, Double)?
    private var cached: CubeWeatherReading?
    private var nextFetch: TimeInterval = 0

    func frame(settings: UserDefaults = .standard, now: Date = Date()) -> String? {
        let selected = (settings.string(forKey: "cube.weatherCity") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard settings.bool(forKey: "cube.syncWeather"), !selected.isEmpty else {
            city = ""; coordinates = nil; cached = nil; nextFetch = 0
            return "WEATHER1 0 1000 1 0\n"
        }
        if city != selected {
            city = selected; coordinates = nil; cached = nil; nextFetch = 0
        }
        let timestamp = now.timeIntervalSince1970
        if timestamp >= nextFetch {
            nextFetch = timestamp + 60
            if let reading = fetch(city: selected) {
                cached = reading
                nextFetch = timestamp + 900
            }
        }
        return cached?.frame(now: max(timestamp, Date().timeIntervalSince1970))
    }

    private func fetch(city: String) -> CubeWeatherReading? {
        if coordinates == nil {
            guard let result = json(host: "geocoding-api.open-meteo.com", path: "/v1/search",
                query: [URLQueryItem(name: "name", value: city), URLQueryItem(name: "count", value: "1"),
                        URLQueryItem(name: "language", value: "zh")]),
                  let place = (result["results"] as? [[String: Any]])?.first,
                  let latitude = place["latitude"] as? Double,
                  let longitude = place["longitude"] as? Double else { return nil }
            coordinates = (latitude, longitude)
        }
        guard let coordinates,
              let result = json(host: "api.open-meteo.com", path: "/v1/forecast", query: [
                URLQueryItem(name: "latitude", value: String(coordinates.0)),
                URLQueryItem(name: "longitude", value: String(coordinates.1)),
                URLQueryItem(name: "current", value: "temperature_2m,weather_code,is_day"),
                URLQueryItem(name: "timeformat", value: "unixtime")]),
              let current = result["current"] as? [String: Any],
              let temperature = current["temperature_2m"] as? Double,
              temperature.isFinite, (-80...60).contains(temperature),
              let code = current["weather_code"] as? Int,
              let kind = CubeWeatherReading.category(code),
              let day = current["is_day"] as? Int, (0...1).contains(day),
              let observedAt = current["time"] as? Double else { return nil }
        return CubeWeatherReading(kind: kind, temperatureDeciC: Int((temperature * 10).rounded()),
                                  isDay: day == 1, observedAt: observedAt)
    }

    private func json(host: String, path: String, query: [URLQueryItem]) -> [String: Any]? {
        var components = URLComponents()
        components.scheme = "https"; components.host = host; components.path = path
        components.queryItems = query
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        let done = DispatchSemaphore(value: 0)
        let reply = CubeWeatherReply()
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data {
                reply.set((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
            }
            done.signal()
        }
        task.resume()
        guard done.wait(timeout: .now() + 6) == .success else { task.cancel(); return nil }
        return reply.get()
    }
}

private final class CubeWeatherReply {
    private let lock = NSLock()
    private var result: [String: Any]?
    func set(_ value: [String: Any]?) { lock.lock(); result = value; lock.unlock() }
    func get() -> [String: Any]? { lock.lock(); defer { lock.unlock() }; return result }
}
