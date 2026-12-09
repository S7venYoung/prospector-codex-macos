import XCTest
@testable import ProspectorCodexMacOS
final class CubeAgentTests: XCTestCase {
    func testHeartbeatDisableAndBackoff() {
        let reader = CodexAgentReader(root: URL(fileURLWithPath: "/nonexistent/cube-agent-test"))
        var sent: [CodexAgentState] = []
        var fail = false
        let service = CubeAgentActivityService(reader: reader) {
            sent.append($0)
            if fail { throw BridgeError.invalidResponse }
            return "Wi-Fi · AI 已同步"
        }
        let now = Date()
        _ = service.poll(enabled: true, now: now)
        _ = service.poll(enabled: true, now: now.addingTimeInterval(1))
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(service.poll(enabled: true, now: now.addingTimeInterval(2)).connection, "Wi-Fi · AI 已同步")
        XCTAssertEqual(sent.count, 2)
        _ = service.poll(enabled: false, now: now.addingTimeInterval(3))
        XCTAssertEqual(sent.last, .idle)
        fail = true
        _ = service.poll(enabled: true, now: now.addingTimeInterval(4))
        let count = sent.count
        _ = service.poll(enabled: true, now: now.addingTimeInterval(5))
        XCTAssertEqual(sent.count, count)
        for state in CodexAgentState.allCases {
            XCTAssertEqual(CubeProtocol.agentFrame(state), "AGENT1 \(state.rawValue)\n")
        }
    }
}
