import Foundation

// One dedicated queue: slow quota/weather work cannot delay AI event detection.
final class CubeAgentActivityService: @unchecked Sendable {
    private let reader: CodexAgentReader
    private let send: (CodexAgentState) throws -> String
    private var lastSent: CodexAgentState?
    private var sentAt = Date.distantPast
    private var retryAt = Date.distantPast
    private var active = false
    private var connection = "等待同步"
    init(reader: CodexAgentReader = CodexAgentReader(),
         send: @escaping (CodexAgentState) throws -> String = { try CubeBridge.shared.syncAgent($0) }) {
        self.reader = reader; self.send = send
    }
    func poll(enabled: Bool, now: Date = Date()) -> AgentActivityResult {
        guard enabled else {
            if active { _ = try? send(.idle) }
            active = false; lastSent = nil; retryAt = .distantPast
            return AgentActivityResult(state: .idle, connection: "已关闭")
        }
        active = true
        let state = reader.read(now: now).state
        if now >= retryAt && (state != lastSent || now.timeIntervalSince(sentAt) >= 2) {
            do {
                connection = try send(state); lastSent = state; sentAt = now
            } catch {
                connection = error.localizedDescription; lastSent = nil
                retryAt = now.addingTimeInterval(5)
            }
        }
        return AgentActivityResult(state: state, connection: connection)
    }
}
