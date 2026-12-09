import Foundation
import SwiftUI

struct WeatherCity: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
    let latitude: Double
    let longitude: Double
    let admin1: String?
    let country: String?
    var title: String { [name, admin1, country].compactMap { $0 }.joined(separator: " · ") }
}
struct WindowWeather: Equatable, Sendable {
    let kind: UInt32
    let temperatureDeciC: Int
    let isDay: Bool
    let observedAt: Date
    var attributions: [String] = []
    static func category(_ code: Int) -> UInt32? {
        switch code {
        case 100: return 1
        case 101...104: return 2
        case 302...304: return 6
        case 300, 301, 305...318, 399: return 3
        case 400...410, 499: return 4
        case 500...515: return 5
        default: return nil
        }
    }
    func payload(now: Date = Date()) -> [UInt8] {
        let age = UInt64(min(604800, max(0, now.timeIntervalSince(observedAt))))
        let body = Proto.field(1, value: UInt64(kind))
            + Proto.field(2, value: UInt64(temperatureDeciC + 1000))
            + Proto.field(3, value: isDay ? 1 : 0) + Proto.field(4, value: age)
        return Proto.field(2, bytes: body)
    }
    func cubeFrame(now: Date = Date()) -> String? {
        let age = now.timeIntervalSince(observedAt)
        guard kind <= 6, (-800...600).contains(temperatureDeciC), age.isFinite,
              age >= -300, age <= 604800 else { return nil }
        return "WEATHER1 \(kind) \(temperatureDeciC + 1000) \(isDay ? 1 : 0) \(max(0, Int(age)))\n"
    }
    static let disabled = WindowWeather(kind: 0, temperatureDeciC: 0, isDay: true, observedAt: Date())
}
@MainActor final class WeatherModel: ObservableObject {
    @Published var query = ""
    @Published var apiHost = UserDefaults.standard.string(forKey: "prospector.qweatherHost") ?? ""
    @Published var apiKey = ""
    @Published var results: [WeatherCity] = []
    @Published var searching = false
    @Published var status = "未启用"
    @Published var city: WeatherCity?
    @Published var attributions: [String] = []
    private let bridge: ProspectorSerialBridge
    private var task: Task<Void, Never>?
    private var cached: WindowWeather?
    private var fetchedAt = Date.distantPast
    private var retryAt = Date.distantPast
    private var generation = 0
    private var wasActive = false
    init(bridge: ProspectorSerialBridge) {
        self.bridge = bridge
        if let data = UserDefaults.standard.data(forKey: "prospector.weatherCity") { city = try? JSONDecoder().decode(WeatherCity.self, from: data) }
    }
    func saveProvider() {
        do {
            let config = try QWeatherConfiguration(host: apiHost, key: apiKey.isEmpty ? (WeatherCredential.read() ?? "") : apiKey)
            try WeatherCredential.save(config.key)
            UserDefaults.standard.set(config.host, forKey: "prospector.qweatherHost")
            apiHost = config.host; apiKey = ""; cached = nil; fetchedAt = .distantPast; retryAt = .distantPast
            results = []; status = "和风天气配置已保存"; configure()
        } catch { status = error.localizedDescription }
    }
    func search() {
        let name = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count >= 2, !searching else { return }
        searching = true
        Task {
            defer { searching = false }
            do { results = try await WeatherAPI.search(name); if results.isEmpty { status = "未找到城市，可尝试拼音或英文" } }
            catch { status = "城市搜索失败：\(error.localizedDescription)" }
        }
    }
    func select(_ value: WeatherCity) {
        city = value; cached = nil; fetchedAt = .distantPast; retryAt = .distantPast; results = []
        UserDefaults.standard.set(try? JSONEncoder().encode(value), forKey: "prospector.weatherCity")
        configure()
    }
    func cubeFrame() -> String? {
        let d = UserDefaults.standard
        guard d.bool(forKey: "prospector.weatherSync"), city != nil else {
            return WindowWeather.disabled.cubeFrame()
        }
        return cached?.cubeFrame()
    }
    private var enabled: Bool {
        let d = UserDefaults.standard
        return d.bool(forKey: "prospector.weatherSync") && (d.object(forKey: "prospector.autoSync") == nil || d.bool(forKey: "prospector.autoSync")) &&
            ((d.object(forKey: "prospector.deviceEnabled") == nil || d.bool(forKey: "prospector.deviceEnabled")) ||
             (d.object(forKey: "cube.deviceEnabled") == nil || d.bool(forKey: "cube.deviceEnabled")))
    }
    func configure() {
        generation += 1; let version = generation
        task?.cancel(); task = nil
        guard enabled, city != nil else {
            status = enabled ? "请搜索并选择城市" : "已关闭"
            if wasActive {
                let bridge = bridge, d = UserDefaults.standard
                let path = d.string(forKey: "prospector.serialPath") ?? ""
                let cubePath = d.string(forKey: "cube.serialPath") ?? ""
                let excluded: Set<String> = cubePath.isEmpty ? [] : [cubePath]
                Task.detached { try? bridge.syncWeather(.disabled, selectedPath: path, excludingPaths: excluded) }
            }
            wasActive = false
            return
        }
        wasActive = true
        task = Task {
            while !Task.isCancelled, self.generation == version {
                await self.poll(version: version)
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }
    private func poll(version: Int) async {
        guard let city, enabled else { return }
        var failure: String?
        if Date() >= retryAt && Date().timeIntervalSince(fetchedAt) >= 900 {
            do {
                let value = try await WeatherAPI.current(city)
                guard !Task.isCancelled, version == generation else { return }
                cached = value; attributions = value.attributions; fetchedAt = Date(); retryAt = .distantPast
            } catch {
                guard !Task.isCancelled, version == generation else { return }
                retryAt = Date().addingTimeInterval(60); failure = "天气更新失败：\(error.localizedDescription)"
            }
        }
        guard !Task.isCancelled, version == generation, enabled else { return }
        guard let value = cached else { status = failure ?? "等待天气数据"; return }
        let d = UserDefaults.standard, bridge = bridge
        let path = d.string(forKey: "prospector.serialPath") ?? ""
        let cubeEnabled = d.object(forKey: "cube.deviceEnabled") == nil || d.bool(forKey: "cube.deviceEnabled")
        let cubePath = d.string(forKey: "cube.serialPath") ?? ""
        let excluded: Set<String> = cubeEnabled && !cubePath.isEmpty ? [cubePath] : []
        let outcome = await Task.detached { () -> String in
            do {
                guard UserDefaults.standard.bool(forKey: "prospector.weatherSync") else { return "已关闭" }
                let d = UserDefaults.standard
                guard d.object(forKey: "prospector.deviceEnabled") == nil || d.bool(forKey: "prospector.deviceEnabled") else { return "Cube 随后台同步发送" }
                try bridge.syncWeather(value, selectedPath: path, excludingPaths: excluded)
                return "USB · 天气已同步"
            } catch { return error.localizedDescription }
        }.value
        guard !Task.isCancelled, version == generation else { return }
        let stale = Date().timeIntervalSince(value.observedAt) >= 3600
        status = "\(value.temperatureDeciC / 10)°C · \(stale ? "未更新" : (failure ?? outcome))"
    }
}

struct WeatherSettingsView: View {
    @ObservedObject private var model = SyncModel.shared.weather
    @AppStorage("prospector.weatherSync") private var enabled = false
    var body: some View {
        Form {
            Section("和风天气") {
                TextField("专属 API Host（不含 https://）", text: $model.apiHost)
                SecureField("API Key（留空保留已保存凭据）", text: $model.apiKey)
                Button("保存天气服务配置") { model.saveProvider() }
                Link("打开和风天气控制台", destination: URL(string: "https://console.qweather.com/")!)
                Text("API Key 保存在 macOS 钥匙串中。城市搜索与实时天气均使用和风天气，不再请求原天气服务。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("小猫窗外天气") {
                Toggle("同步真实天气到扫描仪 / Cube 小猫主题", isOn: $enabled).onChange(of: enabled) { _ in model.configure() }
                if let city = model.city { LabeledContent("当前城市", value: city.title) }
                HStack {
                    TextField("搜索城市（中文、拼音或英文）", text: $model.query).onSubmit { model.search() }
                    Button(model.searching ? "搜索中…" : "搜索") { model.search() }.disabled(model.searching)
                }
                ForEach(model.results) { city in Button(city.title) { model.select(city) } }
                LabeledContent("天气同步", value: model.status)
                Text("每15分钟更新天气。窗景跟随当地昼夜，室内保留主题配色；超过1小时标记未更新。无需定位权限。后台同步与对应设备开关需开启。使用 DYA 时请关闭天气与 AI 同步。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("数据来源") {
                ForEach(model.attributions, id: \.self) { source in
                    if let url = URL(string: source), url.scheme == "https" { Link(source, destination: url) }
                }
                Link("天气数据由和风天气提供", destination: URL(string: "https://www.qweather.com/")!)
                Text("天气为服务商提供的当地实况分析，非屏幕传感器实测。城市坐标只发送给和风天气；费用与额度以你的开发者账号为准。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).padding(22).navigationTitle("天气窗景")
    }
}
