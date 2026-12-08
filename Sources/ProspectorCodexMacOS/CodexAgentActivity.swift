import Foundation

enum CodexAgentState: UInt8, CaseIterable {
    case idle, thinking, working, waiting, done, error
    var title: String {
        switch self {
        case .idle: return "空闲"
        case .thinking: return "思考中"
        case .working: return "编码 / 执行"
        case .waiting: return "等待确认"
        case .done: return "任务完成"
        case .error: return "任务出错"
        }
    }
    var priority: Int {
        switch self { case .idle: return 0; case .done: return 1; case .error: return 2
        case .thinking, .working: return 3; case .waiting: return 4 }
    }
}

struct CodexAgentSnapshot: Equatable {
    var state: CodexAgentState = .idle
    var changedAt = Date.distantPast
    var observedAt = Date.distantPast
    func expiring(at now: Date) -> Self {
        var result = self
        let age = now.timeIntervalSince(changedAt)
        if (state == .done && age > 8) || (state == .error && age > 15) ||
            (state == .waiting && age > 1800) ||
            ((state == .thinking || state == .working) && now.timeIntervalSince(observedAt) > 120) {
            result.state = .idle
        }
        return result
    }
    static func choose(_ snapshots: [Self]) -> Self {
        snapshots.max { a, b in a.state.priority == b.state.priority ? a.changedAt < b.changedAt : a.state.priority < b.state.priority } ?? Self()
    }
}

/// Local event metadata only. Raw JSON and conversation strings are never retained or sent.
final class CodexAgentReader {
    private struct Entry {
        var inode: UInt64
        var size: UInt64
        var modified: Date
        var snapshot: CodexAgentSnapshot
    }
    private let root: URL
    private var candidates: [URL] = []
    private var scannedAt = Date.distantPast
    private var cache: [URL: Entry] = [:]
    private let fractional = ISO8601DateFormatter()
    private let plain = ISO8601DateFormatter()
    private(set) var bytesReadLastCycle = 0
    init(root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions")) {
        self.root = root
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }
    static func classify(_ json: [String: Any]) -> CodexAgentState? {
        guard let payload = json["payload"] as? [String: Any], let type = payload["type"] as? String else { return nil }
        if json["type"] as? String == "event_msg" {
            switch type {
            case "task_started", "turn_started", "agent_reasoning": return .thinking
            case "task_complete", "turn_complete": return .done
            case "turn_aborted": return .idle
            case "error", "task_failed": return .error
            default: return nil
            }
        }
        if json["type"] as? String == "response_item" {
            switch type {
            case "reasoning": return .thinking
            case "function_call", "custom_tool_call", "web_search_call":
                return (payload["name"] as? String ?? "").contains("request_user_input") ? .waiting : .working
            case "message" where payload["role"] as? String == "assistant" && payload["phase"] as? String == "final": return .done
            default: return nil
            }
        }
        return nil
    }
    func summarize(_ data: Data, previous: CodexAgentSnapshot = .init(), now: Date) -> CodexAgentSnapshot {
        var result = previous
        var offset = data.startIndex
        // Only complete JSONL records: retry a partial final line after the next write.
        while offset < data.endIndex, let end = data[offset...].firstIndex(of: 10) {
            let line = data[offset..<end]; offset = end + 1
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let stamp = json["timestamp"] as? String,
                  let time = fractional.date(from: stamp) ?? plain.date(from: stamp),
                  time <= now.addingTimeInterval(60) else { continue }
            result.observedAt = max(result.observedAt, time)
            if let state = Self.classify(json), time >= result.changedAt {
                result.state = state; result.changedAt = time
            }
        }
        return result.expiring(at: now)
    }
    func read(now: Date = Date()) -> CodexAgentSnapshot {
        if now.timeIntervalSince(scannedAt) >= 5 {
            let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey], options: [.skipsHiddenFiles])
            var files: [(URL, Date)] = []
            while let url = all?.nextObject() as? URL {
                guard url.pathExtension == "jsonl", let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]), values.isRegularFile == true else { continue }
                files.append((url, values.contentModificationDate ?? .distantPast))
            }
            candidates = files.sorted { $0.1 > $1.1 }.prefix(32).map { $0.0 }
            cache = cache.filter { candidates.contains($0.key) }
            scannedAt = now
        }
        bytesReadLastCycle = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        for file in candidates {
            guard ProcessInfo.processInfo.systemUptime < deadline, bytesReadLastCycle < 2 * 1024 * 1024 else { break }
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let size = (attrs[.size] as? NSNumber)?.uint64Value,
                  let modified = attrs[.modificationDate] as? Date else { cache[file] = nil; continue }
            let old = cache[file]
            if old?.inode == inode && old?.size == size && old?.modified == modified { continue }
            let previous = old.flatMap { $0.inode == inode && size >= $0.size && !(size == $0.size && modified != $0.modified) ? $0.snapshot : nil } ?? .init()
            do {
                let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
                let start = size > 128 * 1024 ? size - 128 * 1024 : 0
                try handle.seek(toOffset: start)
                var data = try handle.read(upToCount: Int(size - start)) ?? Data()
                bytesReadLastCycle += data.count
                if start > 0 { data = data.firstIndex(of: 10).map { Data(data[($0 + 1)...]) } ?? Data() }
                cache[file] = Entry(inode: inode, size: size, modified: modified, snapshot: summarize(data, previous: previous, now: now))
            } catch { cache[file] = nil }
        }
        return .choose(cache.values.map { $0.snapshot.expiring(at: now) })
    }
}

/// Same nanopb request as the shipped scanner firmware; no prompt or tool arguments.
enum AgentStatusProtocol {
    static let identifier = "s7venyoung__agent_status"
    static func payload(_ state: CodexAgentState) -> [UInt8] {
        [8, state.rawValue, 16, 240, 46] // uint32 ttl_ms = 6000
    }
    static func accepted(_ payload: [UInt8]) -> Bool { payload == [8, 1] }
}

/// Serial opens/probes/writes stay serialized; Cube HTTP never holds this gate.
enum SerialTransportGate {
    private static let lock = NSRecursiveLock()
    private static var activeProspectorPath: String?
    private static var activeCubePath: String?
    static func access<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }; return try body()
    }
    private static let pathLock = NSLock()
    static var cubePath: String? { pathLock.lock(); defer { pathLock.unlock() }; return activeCubePath }
    static func setCubePath(_ path: String?) { pathLock.lock(); defer { pathLock.unlock() }; activeCubePath = path }
    static var prospectorPath: String? { pathLock.lock(); defer { pathLock.unlock() }; return activeProspectorPath }
    static func setProspectorPath(_ path: String?) { pathLock.lock(); defer { pathLock.unlock() }; activeProspectorPath = path }
}
