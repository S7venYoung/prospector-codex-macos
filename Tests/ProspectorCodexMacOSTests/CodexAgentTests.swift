import XCTest
@testable import ProspectorCodexMacOS

final class CodexAgentTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func record(_ type: String, _ payload: [String: Any], at time: Date) -> Data {
        var data = try! JSONSerialization.data(withJSONObject: ["type": type, "payload": payload,
            "timestamp": ISO8601DateFormatter().string(from: time)])
        data.append(10); return data
    }
    func testLifecycleMappingAndPrivacy() {
        let reader = CodexAgentReader()
        for (type, payload, expected) in [
            ("event_msg", ["type": "task_started"], CodexAgentState.thinking),
            ("response_item", ["type": "reasoning"], .thinking),
            ("response_item", ["type": "function_call", "name": "functions.exec"], .working),
            ("response_item", ["type": "function_call", "name": "request_user_input_async"], .waiting),
            ("event_msg", ["type": "task_complete"], .done),
            ("event_msg", ["type": "task_failed"], .error),
            ("event_msg", ["type": "turn_aborted"], .idle)
        ] {
            XCTAssertEqual(reader.summarize(record(type, payload, at: now), now: now).state, expected)
        }
        let secret = record("response_item", ["type": "message", "role": "user", "content": "PRIVATE_TEXT"], at: now)
        XCTAssertEqual(reader.summarize(secret, now: now).state, .idle)
        XCTAssertFalse(String(describing: reader.summarize(secret, now: now)).contains("PRIVATE_TEXT"))
    }
    func testPartialFutureHeartbeatAndExpiry() {
        let reader = CodexAgentReader()
        let active = reader.summarize(record("event_msg", ["type": "task_started"], at: now), now: now)
        XCTAssertEqual(reader.summarize(Data("{\"unfinished\"".utf8), previous: active, now: now).state, .thinking)
        let heartbeat = reader.summarize(record("event_msg", ["type": "token_count"], at: now.addingTimeInterval(100)), previous: active, now: now.addingTimeInterval(100))
        XCTAssertEqual(heartbeat.expiring(at: now.addingTimeInterval(200)).state, .thinking)
        XCTAssertEqual(heartbeat.expiring(at: now.addingTimeInterval(221)).state, .idle)
        XCTAssertEqual(reader.summarize(record("event_msg", ["type": "task_started"], at: now.addingTimeInterval(3600)), now: now).state, .idle)
        for (state, limit) in [(CodexAgentState.done, 8.0), (.error, 15), (.waiting, 1800)] {
            let value = CodexAgentSnapshot(state: state, changedAt: now, observedAt: now)
            XCTAssertEqual(value.expiring(at: now.addingTimeInterval(limit - 1)).state, state)
            XCTAssertEqual(value.expiring(at: now.addingTimeInterval(limit + 1)).state, .idle)
        }
    }
    func testActiveAndWaitingBeatCompletedSessions() {
        let working = CodexAgentSnapshot(state: .working, changedAt: now, observedAt: now)
        let done = CodexAgentSnapshot(state: .done, changedAt: now.addingTimeInterval(1), observedAt: now)
        let waiting = CodexAgentSnapshot(state: .waiting, changedAt: now.addingTimeInterval(-1), observedAt: now)
        XCTAssertEqual(CodexAgentSnapshot.choose([working, done]).state, .working)
        XCTAssertEqual(CodexAgentSnapshot.choose([waiting, done, working]).state, .waiting)
    }
    func testFileAppendPartialReplacementAndUnchangedRead() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("session.jsonl"), reader = CodexAgentReader(root: root)
        try record("event_msg", ["type": "task_started"], at: now).write(to: file)
        XCTAssertEqual(reader.read(now: now).state, .thinking)
        XCTAssertEqual(reader.read(now: now).state, .thinking); XCTAssertEqual(reader.bytesReadLastCycle, 0)
        let done = record("event_msg", ["type": "task_complete"], at: now.addingTimeInterval(1))
        let handle = try FileHandle(forWritingTo: file); try handle.seekToEnd()
        try handle.write(contentsOf: done.prefix(20))
        XCTAssertEqual(reader.read(now: now.addingTimeInterval(1)).state, .thinking)
        try handle.write(contentsOf: done.dropFirst(20)); try handle.close()
        XCTAssertEqual(reader.read(now: now.addingTimeInterval(2)).state, .done)
        try record("event_msg", ["type": "turn_aborted"], at: now.addingTimeInterval(3)).write(to: file, options: .atomic)
        XCTAssertEqual(reader.read(now: now.addingTimeInterval(3)).state, .idle)
    }
    func testBoundedTailFindsLatestActivity() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var large = Data(repeating: 120, count: 512 * 1024); large.append(10)
        large.append(record("event_msg", ["type": "task_started"], at: now))
        try large.write(to: root.appendingPathComponent("large.jsonl"))
        let reader = CodexAgentReader(root: root)
        XCTAssertEqual(reader.read(now: now).state, .thinking)
        XCTAssertLessThanOrEqual(reader.bytesReadLastCycle, 128 * 1024)
    }
}

private final class AgentTestTransport: ProspectorTransport {
    var scannerProtocolVersion = 2
    var legacy = false
    var subsystems: [String: UInt32] = [AgentStatusProtocol.identifier: 0]
    var accepted = true
    var nestedStatus = false
    var payloads: [[UInt8]] = []
    var text: [String] = []
    var responses: [[UInt8]] = []
    func isScanner() throws -> Bool { legacy }
    func writeText(_ value: String) throws { text.append(value) }
    func readTextLine(timeout: TimeInterval) throws -> String { "OK" }
    func readFrame(timeout: TimeInterval) throws -> [UInt8] {
        guard !responses.isEmpty else { throw BridgeError.invalidResponse }; return responses.removeFirst()
    }
    func write(_ frame: [UInt8]) throws {
        var raw: [UInt8] = [], escape = false
        for byte in frame.dropFirst().dropLast() {
            if escape { raw.append(byte); escape = false }
            else if byte == 0xac { escape = true } else { raw.append(byte) }
        }
        let id = try Proto.unsigned(field: 1, in: raw)
        let custom = try Proto.child(field: 100, in: raw)
        let answer: [UInt8]
        if let call = try? Proto.child(field: 2, in: custom) {
            payloads.append(try Proto.child(field: 2, in: call))
            let ack: [UInt8] = accepted ? [8, 1] : [8, 0]
            answer = Proto.field(2, bytes: Proto.field(2, bytes: nestedStatus ? Proto.field(1, bytes: ack) : ack))
        } else {
            let entries = subsystems.sorted { $0.key < $1.key }.flatMap { name, index -> [UInt8] in
                let info = (index == 0 ? [] : Proto.field(1, value: UInt64(index))) + Proto.field(2, bytes: Array(name.utf8))
                return Proto.field(1, bytes: info)
            }
            answer = Proto.field(1, bytes: entries)
        }
        // A notification preceding a reply must never count as acceptance.
        responses.append(Proto.field(2, bytes: []))
        responses.append(Proto.field(1, bytes: Proto.field(1, value: id) + Proto.field(100, bytes: answer)))
    }
}

final class AgentTransportTests: XCTestCase {
    private let path = "/dev/cu.kurocat-fixture"
    private var metrics: CodexMetrics { CodexMetrics(usedPercent: nil, weekUsedPercent: nil, totalTokens: nil, resetInMinutes: nil, updatedAt: 0) }
    func testIndexZeroAllStatesAndConnectionReuse() throws {
        var opens = 0; let transport = AgentTestTransport()
        let bridge = ProspectorSerialBridge(availablePorts: { [self.path] }, makePort: { _ in opens += 1; return transport })
        defer { bridge.disconnect() }
        for state in CodexAgentState.allCases {
            XCTAssertEqual(try bridge.syncAgent(state, selectedPath: path), .sent)
            XCTAssertEqual(transport.payloads.last, [8, state.rawValue, 16, 240, 46])
        }
        XCTAssertEqual(opens, 1)
        XCTAssertEqual(try bridge.connectAndSync(metrics, selectedPath: path, keepAlive: true), "USB · AI 通道就绪")
        XCTAssertEqual(opens, 1)
    }
    func testLegacyScannerKeepsOriginalProtocolWithoutAgentPackets() throws {
        let transport = AgentTestTransport(); transport.legacy = true
        let bridge = ProspectorSerialBridge(availablePorts: { [self.path] }, makePort: { _ in transport })
        XCTAssertEqual(try bridge.syncAgent(.working, selectedPath: path), .unsupported)
        XCTAssertEqual(try bridge.connectAndSync(metrics, selectedPath: path), "USB")
        XCTAssertEqual(transport.text, ["CODEX2 -1 -1 -1\n"])
        XCTAssertTrue(transport.payloads.isEmpty)
    }
    func testRejectedStatusDisconnectsAndExcludedPortNeverOpens() throws {
        let transport = AgentTestTransport(); transport.accepted = false
        var opens = 0
        let bridge = ProspectorSerialBridge(availablePorts: { [self.path] }, makePort: { _ in opens += 1; return transport })
        XCTAssertThrowsError(try bridge.syncAgent(.working, selectedPath: path))
        XCTAssertNil(bridge.identifiedSerialPath)
        XCTAssertThrowsError(try bridge.syncAgent(.working, selectedPath: path, excludingPaths: [path]))
        XCTAssertEqual(opens, 1)
    }
    func testHeartbeatDisableAndLegacyBackoff() {
        let transport = AgentTestTransport(); var opens = 0
        let bridge = ProspectorSerialBridge(availablePorts: { [self.path] }, makePort: { _ in opens += 1; return transport })
        let reader = CodexAgentReader(root: URL(fileURLWithPath: "/nonexistent/kurocat"))
        let service = AgentActivityService(bridge: bridge, reader: reader)
        let config = AgentSyncConfiguration(enabled: true, selectedPath: path, excludingPaths: [])
        let now = Date()
        _ = service.poll(config, now: now); _ = service.poll(config, now: now.addingTimeInterval(1))
        XCTAssertEqual(transport.payloads.count, 1)
        _ = service.poll(config, now: now.addingTimeInterval(2)); XCTAssertEqual(transport.payloads.count, 2)
        _ = service.poll(.init(enabled: false, selectedPath: path, excludingPaths: []), now: now.addingTimeInterval(3))
        XCTAssertEqual(transport.payloads.last, AgentStatusProtocol.payload(.idle)); XCTAssertNil(bridge.identifiedSerialPath)
        transport.legacy = true
        _ = service.poll(config, now: now.addingTimeInterval(4)); let before = opens
        _ = service.poll(config, now: now.addingTimeInterval(5)); XCTAssertEqual(opens, before)
    }
    func testExistingQuotaChannelCarriesWeeklyResetWithoutNewSubsystem() throws {
        let transport = AgentTestTransport()
        transport.subsystems = ["s7venyoung__codex_metrics": 0]
        let bridge = ProspectorSerialBridge(availablePorts: { [self.path] }, makePort: { _ in transport })
        var value = CodexMetrics(usedPercent: 28, weekUsedPercent: 59, totalTokens: 123,
            resetInMinutes: 138, updatedAt: 1_800_000_000)
        value.secondaryResetAt = 1_800_280_800
        XCTAssertEqual(try bridge.connectAndSync(value, selectedPath: path), "USB")
        let body = try Proto.child(field: 1, in: XCTUnwrap(transport.payloads.first))
        XCTAssertEqual(try Proto.unsigned(field: 1, in: body), 28)
        XCTAssertEqual(try Proto.unsigned(field: 4, in: body), 138)
        XCTAssertEqual(try Proto.unsigned(field: 5, in: body), 59)
        XCTAssertEqual(try Proto.unsigned(field: 6, in: body), 280_800)
        XCTAssertNil(bridge.identifiedSerialPath)
    }
    func testWeatherUsesSeparateMessageAndHonorsRejection() throws {
        let transport = AgentTestTransport()
        transport.subsystems = ["s7venyoung__codex_metrics": 0]
        // Metrics and weather both return Response.status, which wraps bool ok.
        transport.accepted = true
        let bridge = ProspectorSerialBridge(availablePorts: { [self.path] }, makePort: { _ in transport })
        // This fixture uses the agent's flat acknowledgement, so it must be rejected.
        XCTAssertThrowsError(try bridge.syncWeather(.init(kind: 4, temperatureDeciC: -70,
            isDay: true, observedAt: Date()), selectedPath: path))
        let body = try Proto.child(field: 2, in: XCTUnwrap(transport.payloads.first))
        XCTAssertEqual(try Proto.unsigned(field: 1, in: body), 4)
        XCTAssertEqual(try Proto.unsigned(field: 2, in: body), 930)
        XCTAssertNil(bridge.identifiedSerialPath)
        transport.nestedStatus = true
        XCTAssertNoThrow(try bridge.syncWeather(.init(kind: 4, temperatureDeciC: -70, isDay: true, observedAt: Date()), selectedPath: path))
        transport.accepted = false
        XCTAssertThrowsError(try bridge.syncWeather(.disabled, selectedPath: path))
    }
    func testMalformedProtobufDoesNotHangOrOverflow() {
        XCTAssertTrue(Proto.children(field: 1, in: [15]).isEmpty)
        XCTAssertTrue(Proto.children(field: 1, in: [10] + [UInt8](repeating: 255, count: 10)).isEmpty)
        XCTAssertThrowsError(try Proto.child(field: 1, in: [10, 10, 1]))
        XCTAssertThrowsError(try Proto.subsystems(from: []))
        XCTAssertFalse(AgentStatusProtocol.accepted([]))
    }
}
