import Foundation
import Darwin

// IOKit/serial/ioss.h: IOSSIOSPEED, expanded for 64-bit macOS speed_t.
// Web Serial opens the Prospector CDC endpoint at exactly 12500 baud.
private let iosSerialSpeed: UInt = 0x8008_5402

struct CodexMetrics {
    let usedPercent: Int?
    let weekUsedPercent: Int?
    let totalTokens: UInt32?
    let resetInMinutes: UInt32?
    let updatedAt: UInt32
    var quotaAgeSeconds: UInt32 = 86_400
    var primaryResetAt: UInt32? = nil
    var secondaryResetAt: UInt32? = nil
}

enum BridgeError: LocalizedError {
    case noReceiver
    case invalidResponse
    case subsystemMissing
    case serial(String)

    var errorDescription: String? {
        switch self {
        case .noReceiver: return "未发现 Prospector 接收器；请确认 USB 已连接"
        case .invalidResponse: return "接收器响应无效"
        case .subsystemMissing: return "当前固件没有支持的同步通道"
        case .serial(let message): return message
        }
    }
}

enum CodexMetricsReader {
    private static let lock = NSLock()
    private static var reader: IncrementalMetricsReader?
    private static var cachedRoot: URL?
    static func read(root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions"), now: Date = Date()) -> CodexMetrics {
        lock.lock()
        defer { lock.unlock() }
        if cachedRoot != root || reader == nil {
            reader = IncrementalMetricsReader(root: root)
            cachedRoot = root
        }
        return reader!.read(now: now)
    }
}

protocol ProspectorTransport: AnyObject {
    var scannerProtocolVersion: Int { get }
    func isScanner() throws -> Bool
    func write(_ bytes: [UInt8]) throws
    func writeText(_ text: String) throws
    func readTextLine(timeout: TimeInterval) throws -> String
    func readFrame(timeout: TimeInterval) throws -> [UInt8]
}

enum AgentSyncResult: Equatable { case sent, unsupported }

// Every mutable field is protected by SerialTransportGate, including both sync callers.
final class ProspectorSerialBridge: @unchecked Sendable {
    private let subsystemIdentifier = "s7venyoung__codex_metrics"
    private var port: ProspectorTransport?
    private var connectedPath: String?
    private var capabilities: [String: UInt32] = [:]
    private var scanner = false
    private var nextRequestID: UInt32 = 1
    private let availablePorts: () -> [String]
    private let makePort: (String) throws -> ProspectorTransport

    init(availablePorts: @escaping () -> [String] = SerialDeviceRouting.availablePorts,
         makePort: @escaping (String) throws -> ProspectorTransport = { try SerialPort(path: $0) }) {
        self.availablePorts = availablePorts; self.makePort = makePort
    }
    var identifiedSerialPath: String? { SerialTransportGate.access { connectedPath } }
    func disconnect() { SerialTransportGate.access {
        port = nil; connectedPath = nil; capabilities = [:]; scanner = false
        SerialTransportGate.setProspectorPath(nil)
    } }
    private func connection(selectedPath: String, excludingPaths: Set<String>) throws {
        var excluded = excludingPaths
        if let path = SerialTransportGate.cubePath { excluded.insert(path) }
        let candidates = try SerialDeviceRouting.candidates(for: .prospector, selected: selectedPath,
            available: availablePorts(), excluding: excluded)
        if port != nil, let connectedPath, candidates.contains(connectedPath), availablePorts().contains(connectedPath) { return }
        disconnect()
        var lastError: Error = BridgeError.noReceiver
        for device in candidates {
            do {
                port = try makePort(device)
                scanner = try port!.isScanner()
                capabilities = scanner ? [:] : try requestList()
                guard scanner || capabilities[subsystemIdentifier] != nil || capabilities["velvet_display"] != nil ||
                    capabilities[AgentStatusProtocol.identifier] != nil else { throw BridgeError.subsystemMissing }
                connectedPath = device
                SerialTransportGate.setProspectorPath(device)
                return
            } catch {
                disconnect(); lastError = error
                if !selectedPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw error }
            }
        }
        throw lastError
    }
    func connectAndSync(_ metrics: CodexMetrics, system: SystemMetrics? = nil,
                        selectedPath: String = "", excludingPaths: Set<String> = [], keepAlive: Bool = false) throws -> String {
        try SerialTransportGate.access {
            do {
                try connection(selectedPath: selectedPath, excludingPaths: excludingPaths)
                defer { if !keepAlive || capabilities[AgentStatusProtocol.identifier] == nil { disconnect() } }
                if scanner { try syncScanner(port!, metrics: metrics) }
                else { try syncStudio(metrics, system: system, list: capabilities) }
                let agentOnly = !scanner && capabilities[subsystemIdentifier] == nil && capabilities["velvet_display"] == nil
                return agentOnly ? (keepAlive ? "USB · AI 通道就绪" : "USB · 仅支持 AI（未启用）") : "USB"
            } catch { disconnect(); throw error }
        }
    }
    func syncAgent(_ state: CodexAgentState, selectedPath: String = "",
                   excludingPaths: Set<String> = []) throws -> AgentSyncResult {
        try SerialTransportGate.access {
            do {
                try connection(selectedPath: selectedPath, excludingPaths: excludingPaths)
                guard let index = capabilities[AgentStatusProtocol.identifier] else {
                    disconnect(); return .unsupported
                }
                try requestAgent(state, index: index)
                return .sent
            } catch { disconnect(); throw error }
        }
    }

    func syncWeather(_ weather: WindowWeather, selectedPath: String = "", excludingPaths: Set<String> = []) throws {
        try SerialTransportGate.access {
            do {
                try connection(selectedPath: selectedPath, excludingPaths: excludingPaths)
                defer { if !UserDefaults.standard.bool(forKey: "prospector.agentSync") { disconnect() } }
                guard let index = capabilities[subsystemIdentifier], !scanner else {
                    throw BridgeError.serial("此固件不支持天气窗景，请更新扫描仪固件")
                }
                try? requestClock(index: index)
                try requestWeather(weather, index: index)
            } catch { disconnect(); throw error }
        }
    }
    static func clockPayload(now: Date = Date(), timeZone: TimeZone = .current) -> [UInt8] {
        let localEpoch = Int64(now.timeIntervalSince1970) + Int64(timeZone.secondsFromGMT(for: now))
        let seconds = (localEpoch % 86400 + 86400) % 86400
        return Proto.field(3, bytes: Proto.field(1, value: UInt64(seconds)))
    }
    private func requestClock(index: UInt32) throws {
        let request = Proto.field(1, value: UInt64(index)) + Proto.field(2, bytes: Self.clockPayload())
        _ = try call(custom: Proto.field(2, bytes: request))
    }
    private func requestWeather(_ weather: WindowWeather, index: UInt32) throws {
        let request = Proto.field(1, value: UInt64(index)) + Proto.field(2, bytes: weather.payload())
        let response = try call(custom: Proto.field(2, bytes: request))
        let body = try Proto.child(field: 1, in: response)
        let custom = try Proto.child(field: 100, in: body)
        let result = try Proto.child(field: 2, in: custom)
        let payload = try Proto.child(field: 2, in: result)
        let status = try Proto.child(field: 1, in: payload)
        guard (try? Proto.unsigned(field: 1, in: status)) == 1 else {
            throw BridgeError.serial("此固件未接受天气数据，请更新扫描仪固件")
        }
    }

    func stopAgent() {
        SerialTransportGate.access {
            if port != nil, let index = capabilities[AgentStatusProtocol.identifier] {
                try? requestAgent(.idle, index: index)
            }
            disconnect()
        }
    }
    private func requestAgent(_ state: CodexAgentState, index: UInt32) throws {
        let call = Proto.field(1, value: UInt64(index)) + Proto.field(2, bytes: AgentStatusProtocol.payload(state))
        let response = try self.call(custom: Proto.field(2, bytes: call))
        let body = try Proto.child(field: 1, in: response)
        let custom = try Proto.child(field: 100, in: body)
        let result = try Proto.child(field: 2, in: custom)
        let payload = try Proto.child(field: 2, in: result)
        guard AgentStatusProtocol.accepted(payload) else { throw BridgeError.serial("接收器未接受 KuroCat AI 状态") }
    }

    private func syncScanner(_ serial: ProspectorTransport, metrics: CodexMetrics) throws {
        // Scanner v2 can update each field independently, including unknowns.
        try serial.writeText(ScannerProtocol.frame(metrics, version: serial.scannerProtocolVersion))
        guard try serial.readTextLine(timeout: 2).trimmingCharacters(in: .whitespacesAndNewlines) == "OK" else {
            throw BridgeError.serial("Scanner did not confirm Codex data")
        }
    }

    private func syncStudio(_ metrics: CodexMetrics, system: SystemMetrics?, list: [String: UInt32]) throws {
        var sent = false
        if let namespace = list["velvet_display"], let settings = list["cormoran_custom_settings"] {
            try requestKeyboardDashboard(settingsIndex: settings, namespaceIndex: namespace, metrics: metrics, system: system ?? SystemMetricsReader.read())
            sent = true
        }
        if let index = list[subsystemIdentifier] {
            try? requestClock(index: index)
            try requestMetrics(subsystemIndex: index, metrics: metrics)
            sent = true
        }
        guard sent || list[AgentStatusProtocol.identifier] != nil else { throw BridgeError.subsystemMissing }
    }

    private func requestKeyboardDashboard(settingsIndex: UInt32, namespaceIndex: UInt32, metrics: CodexMetrics, system: SystemMetrics) throws {
        let sequence = UInt8(truncatingIfNeeded: UInt64(Date().timeIntervalSince1970))
        let data = KeyboardDashboard.payload(metrics, system: system, sequence: sequence)
        let reference = Proto.field(1, value: UInt64(namespaceIndex))
            + Proto.field(2, bytes: Array("host_metrics".utf8))
        let value = Proto.field(1, bytes: data)
        // Custom Settings WriteSetting (field 3), MEMORY mode = 0: never write
        // live telemetry to flash. Theme preferences remain managed by DYA.
        let request = Proto.field(3, bytes: Proto.field(1, bytes: reference) + Proto.field(2, bytes: value))
        let call = Proto.field(1, value: UInt64(settingsIndex)) + Proto.field(2, bytes: request)
        let response = try self.call(custom: Proto.field(2, bytes: call))
        let body = try Proto.child(field: 1, in: response)
        let custom = try Proto.child(field: 100, in: body)
        let result = try Proto.child(field: 2, in: custom)
        let payload = try Proto.child(field: 2, in: result)
        if let error = try? Proto.child(field: 1, in: payload) {
            let message = (try? Proto.child(field: 1, in: error)).flatMap { String(bytes: $0, encoding: .utf8) } ?? "Keyboard dashboard update rejected"
            throw BridgeError.serial(message)
        }
        _ = try Proto.child(field: 2, in: payload)
    }

    private func requestList() throws -> [String: UInt32] {
        let custom = Proto.field(1, bytes: [])
        let response = try call(custom: custom)
        return try Proto.subsystems(from: response)
    }

    private func requestMetrics(subsystemIndex: UInt32, metrics: CodexMetrics) throws {
        guard metrics.usedPercent != nil else {
            throw BridgeError.serial("Codex 额度不可用或已超过 15 分钟；未发送虚假的 100% 额度")
        }
        let body = Proto.field(1, value: UInt64(metrics.usedPercent ?? 0))
            + Proto.field(2, value: UInt64(metrics.totalTokens ?? 0))
            + Proto.field(3, value: UInt64(metrics.updatedAt))
            + Proto.field(4, value: UInt64(metrics.resetInMinutes ?? 0))
            // 255 is the firmware's explicit "weekly quota unavailable" marker.
            + Proto.field(5, value: UInt64(metrics.weekUsedPercent ?? 255))
            // Optional additive field on the same channel; legacy firmware ignores it.
            + Proto.field(6, value: UInt64(metrics.secondaryResetAt.map { $0 > metrics.updatedAt ? $0 - metrics.updatedAt : 0 } ?? 0))
        // CallRequest.payload is the custom Request message itself. Its first
        // field is UpdateRequest, so body needs exactly one enclosing field.
        let payload = Proto.field(1, bytes: body)
        let call = Proto.field(1, value: UInt64(subsystemIndex)) + Proto.field(2, bytes: payload)
        _ = try self.call(custom: Proto.field(2, bytes: call))
    }

    private func call(custom: [UInt8]) throws -> [UInt8] {
        guard let port else { throw BridgeError.serial("串口未打开") }
        let id = nextRequestID
        nextRequestID &+= 1
        if nextRequestID == 0 { nextRequestID = 1 }
        let request = Proto.field(1, value: UInt64(id)) + Proto.field(100, bytes: custom)
        try port.write(Framing.encode(request))
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            do {
                let response = try port.readFrame(timeout: 0.5)
                if Proto.requestID(in: response) == id { return response }
            } catch {
                if Date() >= deadline { throw error }
            }
        }
        throw BridgeError.serial("接收器响应超时；请退出 DYA 后重试")
    }
}

private final class SerialPort: ProspectorTransport {
    private(set) var scannerProtocolVersion = 1
    private let fd: Int32
    private var frame: [UInt8] = []
    private var started = false
    private var escaped = false
    private var textBytes: [UInt8] = []
    private var receivedFrames: [[UInt8]] = []

    init(path: String) throws {
        fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw BridgeError.serial("无法打开 \(path)：\(String(cString: strerror(errno)))") }
        var options = termios()
        guard tcgetattr(fd, &options) == 0 else { close(fd); throw BridgeError.serial("无法读取串口设置") }
        cfmakeraw(&options)
        // Match ZMK Studio / Chromium Web Serial exactly. The receiver's CDC
        // endpoint expects line coding 12500; B115200 causes its RPC replies
        // to time out even though the device node opens successfully.
        cfsetspeed(&options, speed_t(B9600))
        options.c_cflag |= tcflag_t(CLOCAL | CREAD)
        guard tcsetattr(fd, TCSANOW, &options) == 0 else { close(fd); throw BridgeError.serial("无法配置串口") }
        var requestedSpeed: speed_t = 12_500
        guard ioctl(fd, iosSerialSpeed, &requestedSpeed) != -1 else {
            close(fd)
            throw BridgeError.serial("无法将 Prospector 串口设为 12500 波特率")
        }
    }

    deinit { close(fd) }

    func write(_ bytes: [UInt8]) throws {
        let written = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, bytes.count) }
        guard written == bytes.count else { throw BridgeError.serial("串口写入失败") }
    }

    func writeText(_ text: String) throws {
        try write(Array(text.utf8))
    }

    func isScanner() throws -> Bool {
        try writeText("PING\n")
        let deadline = Date().addingTimeInterval(1)
        while Date() < deadline {
            // Regular ZMK Studio receivers deliberately do not reply to the
            // Scanner text probe. A short read timeout therefore means "not a
            // scanner", not a failed serial connection; continue into the
            // framed Studio RPC path below.
            if let line = try? readTextLine(timeout: 0.2)
                .trimmingCharacters(in: .whitespacesAndNewlines),
               line == "PROSPECTOR-SCANNER/1" || line == "PROSPECTOR-SCANNER/2" {
                scannerProtocolVersion = line.hasSuffix("/2") ? 2 : 1
                return true
            }
        }
        return false
    }

    func readTextLine(timeout: TimeInterval) throws -> String {
        let end = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 128)
        let bufferLength = buffer.count
        while Date() < end {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, bufferLength) }
            if count > 0 {
                for byte in buffer.prefix(Int(count)) {
                    if byte == 0x0A {
                        let line = String(bytes: textBytes, encoding: .utf8) ?? ""
                        textBytes.removeAll(keepingCapacity: true)
                        return line
                    }
                    if byte != 0x0D && textBytes.count < 256 { textBytes.append(byte) }
                }
            } else {
                usleep(10_000)
            }
        }
        throw BridgeError.serial("Scanner response timed out")
    }

    func readFrame(timeout: TimeInterval) throws -> [UInt8] {
        if !receivedFrames.isEmpty { return receivedFrames.removeFirst() }
        let end = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 256)
        let bufferLength = buffer.count
        while Date() < end {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, bufferLength) }
            if count > 0 {
                for byte in buffer.prefix(Int(count)) {
                    if let complete = receive(byte) { receivedFrames.append(complete) }
                }
                if !receivedFrames.isEmpty { return receivedFrames.removeFirst() }
            } else {
                usleep(10_000)
            }
        }
        throw BridgeError.serial("接收器响应超时；请退出 DYA 后重试")
    }

    private func receive(_ byte: UInt8) -> [UInt8]? {
        if !started { if byte == 0xAB { started = true; frame.removeAll(); escaped = false }; return nil }
        if frame.count >= 64 * 1024 { started = false; frame.removeAll(keepingCapacity: true); return nil }
        if escaped { frame.append(byte); escaped = false; return nil }
        if byte == 0xAC { escaped = true; return nil }
        if byte == 0xAD { started = false; return frame }
        if byte == 0xAB { frame.removeAll(); return nil }
        frame.append(byte)
        return nil
    }
}

private enum Framing {
    static func encode(_ input: [UInt8]) -> [UInt8] {
        var output: [UInt8] = [0xAB]
        for byte in input {
            if byte == 0xAB || byte == 0xAC || byte == 0xAD { output.append(0xAC) }
            output.append(byte)
        }
        output.append(0xAD)
        return output
    }
}

enum Proto {
    static func field(_ number: UInt64, value: UInt64) -> [UInt8] { var out = varint(number << 3); out += varint(value); return out }
    static func field(_ number: UInt64, bytes: [UInt8]) -> [UInt8] { var out = varint((number << 3) | 2); out += varint(UInt64(bytes.count)); out += bytes; return out }
    static func varint(_ value: UInt64) -> [UInt8] { var n = value; var out: [UInt8] = []; repeat { var b = UInt8(n & 0x7F); n >>= 7; if n != 0 { b |= 0x80 }; out.append(b) } while n != 0; return out }
    static func zigZag(_ value: Int32) -> UInt64 {
        UInt64(UInt32(bitPattern: (value << 1) ^ (value >> 31)))
    }

    static func subsystems(from response: [UInt8]) throws -> [String: UInt32] {
        let responseBody = try child(field: 1, in: response)
        let requestResponse = try child(field: 100, in: responseBody)
        let custom = try child(field: 1, in: requestResponse)
        var result: [String: UInt32] = [:]
        for info in children(field: 1, in: custom) {
            // The first registered subsystem uses protobuf's default index 0;
            // proto3 omits that scalar entirely rather than encoding a zero.
            let index = (try? unsigned(field: 1, in: info)) ?? 0
            let identifier = String(bytes: try child(field: 2, in: info), encoding: .utf8) ?? ""
            guard let value = UInt32(exactly: index) else { throw BridgeError.invalidResponse }
            result[identifier] = value
        }
        return result
    }

    static func requestID(in response: [UInt8]) -> UInt32? {
        guard let requestResponse = try? child(field: 1, in: response) else { return nil }
        guard let id = try? unsigned(field: 1, in: requestResponse) else { return nil }
        return UInt32(exactly: id)
    }

    static func child(field target: UInt64, in data: [UInt8]) throws -> [UInt8] {
        guard let value = children(field: target, in: data).first else { throw BridgeError.invalidResponse }
        return value
    }
    static func unsigned(field target: UInt64, in data: [UInt8]) throws -> UInt64 {
        var index = 0
        while index < data.count { let tag = try readVarint(data, &index); let wire = tag & 7; let field = tag >> 3; if field == target && wire == 0 { return try readVarint(data, &index) }; try skip(wire, data, &index) }
        throw BridgeError.invalidResponse
    }
    static func children(field target: UInt64, in data: [UInt8]) -> [[UInt8]] {
        var index = 0; var result: [[UInt8]] = []
        while index < data.count {
            guard let tag = try? readVarint(data, &index), tag >> 3 != 0 else { break }
            let wire = tag & 7
            if wire == 2 {
                guard let length = try? readVarint(data, &index), length <= UInt64(data.count - index) else { break }
                let end = index + Int(length)
                if tag >> 3 == target { result.append(Array(data[index..<end])) }
                index = end
            } else { do { try skip(wire, data, &index) } catch { break } }
        }
        return result
    }
    static func readVarint(_ bytes: [UInt8], _ index: inout Int) throws -> UInt64 {
        var value: UInt64 = 0; var shift: UInt64 = 0
        while index < bytes.count && shift < 64 {
            let byte = bytes[index]; index += 1
            if shift == 63 && byte > 1 { throw BridgeError.invalidResponse }
            value |= UInt64(byte & 127) << shift
            if byte & 128 == 0 { return value }; shift += 7
        }
        throw BridgeError.invalidResponse
    }
    static func skip(_ wire: UInt64, _ data: [UInt8], _ index: inout Int) throws {
        let count: UInt64
        switch wire {
        case 0: _ = try readVarint(data, &index); return
        case 2: count = try readVarint(data, &index)
        case 5: count = 4
        case 1: count = 8
        default: throw BridgeError.invalidResponse
        }
        guard count <= UInt64(data.count - index) else { throw BridgeError.invalidResponse }
        index += Int(count)
    }
}
