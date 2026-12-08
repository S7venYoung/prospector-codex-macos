import Foundation

struct AgentSyncConfiguration: Equatable {
    var enabled: Bool
    var selectedPath: String
    var excludingPaths: Set<String>
}
struct AgentActivityResult {
    var state: CodexAgentState
    var connection: String
}

/// Used on one background queue. Quota reads and Cube HTTP cannot delay local event reads.
// Mutable reader/throttle state is confined to SyncModel.agentQueue.
final class AgentActivityService: @unchecked Sendable {
    private let reader: CodexAgentReader
    private let bridge: ProspectorSerialBridge
    private var configuration: AgentSyncConfiguration?
    private var lastSent: CodexAgentState?
    private var sentAt = Date.distantPast
    private var retryAt = Date.distantPast
    private var connection = "等待连接"
    init(bridge: ProspectorSerialBridge, reader: CodexAgentReader = CodexAgentReader()) {
        self.bridge = bridge; self.reader = reader
    }
    func poll(_ config: AgentSyncConfiguration, now: Date = Date()) -> AgentActivityResult {
        if config != configuration {
            if configuration?.enabled == true { bridge.stopAgent() }
            configuration = config; lastSent = nil; retryAt = .distantPast
        }
        guard config.enabled else { return AgentActivityResult(state: .idle, connection: "已关闭") }
        let state = reader.read(now: now).state
        guard now >= retryAt else { return AgentActivityResult(state: state, connection: connection) }
        if state != lastSent || now.timeIntervalSince(sentAt) >= 2 {
            do {
                switch try bridge.syncAgent(state, selectedPath: config.selectedPath, excludingPaths: config.excludingPaths) {
                case .sent: lastSent = state; sentAt = now; connection = "USB · AI 已同步"
                case .unsupported:
                    lastSent = nil; retryAt = now.addingTimeInterval(30)
                    connection = "此固件不支持 KuroCat AI；原有同步继续可用"
                }
            } catch {
                lastSent = nil; retryAt = now.addingTimeInterval(5)
                connection = error.localizedDescription
            }
        }
        return AgentActivityResult(state: state, connection: connection)
    }
}
