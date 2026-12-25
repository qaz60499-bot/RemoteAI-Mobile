import Foundation
import CryptoKit

struct RemoteAIConfig: Codable, Equatable {
    var relayBaseURL: URL
    var machineId: String

    static let placeholder = RemoteAIConfig(relayBaseURL: URL(string: "https://relay.example.invalid")!, machineId: "my-pc")
    static let preferredRelayBaseURL = URL(string: "https://remote.guessyy.ccwu.cc")!
    private static let legacyRelayHosts: Set<String> = ["remoteai-relay.qaz60499.workers.dev"]
    private static let relayKey = "remoteai.relayBaseURL"
    private static let machineKey = "remoteai.machineId"

    static func migratedRelayURL(_ url: URL) -> URL {
        guard let host = url.host?.lowercased(), legacyRelayHosts.contains(host) else { return url }
        return preferredRelayBaseURL
    }

    static func loadMetadata() -> RemoteAIConfig {
        let defaults = UserDefaults.standard
        guard let raw = defaults.string(forKey: relayKey), let storedURL = URL(string: raw) else { return .placeholder }
        let url = migratedRelayURL(storedURL)
        if url != storedURL { defaults.set(url.absoluteString, forKey: relayKey) }
        return RemoteAIConfig(relayBaseURL: url, machineId: defaults.string(forKey: machineKey) ?? "my-pc")
    }

    func saveMetadata() {
        UserDefaults.standard.set(relayBaseURL.absoluteString, forKey: Self.relayKey)
        UserDefaults.standard.set(machineId, forKey: Self.machineKey)
    }

    static func validateSecureRelay(_ baseURL: URL) throws {
        guard baseURL.scheme?.lowercased() == "https",
              baseURL.host?.isEmpty == false,
              baseURL.user == nil,
              baseURL.password == nil else { throw TransportError.insecureRelay }
    }

    static func deviceWebSocketURL(baseURL: URL, machineId: String, deviceId: String) throws -> URL {
        try validateSecureRelay(baseURL)
        try ProtocolSecurity.validateIdentifier(machineId)
        try ProtocolSecurity.validateIdentifier(deviceId)
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        components?.scheme = "wss"
        components?.path = "/connect"
        components?.queryItems = [
            URLQueryItem(name: "machineId", value: machineId),
            URLQueryItem(name: "role", value: "device"),
            URLQueryItem(name: "deviceId", value: deviceId)
        ]
        guard let url = components?.url else { throw TransportError.malformedData }
        return url
    }
}

protocol Transport: AnyObject {
    var isConnected: Bool { get async }
    func connect() async throws
    func disconnect() async
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope
    func execute(_ command: RemoteCommand, timeoutNanoseconds: UInt64) async throws -> CommandResponseEnvelope
    func eventStream() async -> AsyncStream<RemoteEvent>
    func healthStream() async -> AsyncStream<TransportHealthEvent>
}

extension Transport {
    func execute(_ command: RemoteCommand, timeoutNanoseconds: UInt64) async throws -> CommandResponseEnvelope {
        try await execute(command)
    }
}

enum TransportHealthChannel: String, Equatable {
    case relay
    case agent
}

enum TransportHealthState: String, Equatable {
    case connecting
    case online
    case reconnecting
    case offline
}

struct TransportHealthEvent: Equatable {
    let channel: TransportHealthChannel
    let state: TransportHealthState
    let at: Date
    let detail: String?
}

struct AgentStatusSnapshot: Equatable {
    let latestSequence: Int64
    let browserConnected: Bool?
    let relayOnline: Bool?
    let relayLastConnectedAt: Date?
    let relayLastDisconnectedAt: Date?
}

struct RemoteProviderSurfaceIssue: Equatable {
    let code: String
    let state: String
    let message: String
    let originalMessage: String?
    let retryable: Bool
    let at: Date?

    init(code: String, state: String, message: String, retryable: Bool, at: Date?, originalMessage: String? = nil) {
        self.code = code
        self.state = state
        self.message = message
        self.originalMessage = originalMessage
        self.retryable = retryable
        self.at = at
    }
}

struct RemoteSessionStatusSnapshot: Equatable {
    let sessionId: String
    let state: SessionState
    let browserConnected: Bool?
    var updatedAt: Date? = nil
    let lastActivityAt: Date?
    let lastProgressStatus: String?
    let lastProgressAt: Date?
    let providerSurfaceIssue: RemoteProviderSurfaceIssue?
    let providerSurfaceState: String?
    let providerSurfaceObservedAt: Date?
    var backgroundTaskStatus: BackgroundTaskStatusSnapshot? = nil
    var cliMetadata: [String: JSONValue]? = nil
}

enum TransportError: LocalizedError, Equatable {
    case offline
    case badResponse(Int)
    case malformedData
    case pairingRequired
    case disconnected
    case timeout
    case insecureRelay
    case frameTooLarge
    case replayDetected
    case remote(String, String)

    var errorDescription: String? {
        switch self {
        case .offline: return "PC is offline"
        case .badResponse(let code): return "Relay returned HTTP \(code)"
        case .malformedData: return "Malformed relay data"
        case .pairingRequired: return "Pairing is required"
        case .disconnected: return "Connection closed"
        case .timeout: return "RemoteAI request timed out"
        case .insecureRelay: return "RemoteAI Relay must use HTTPS/WSS"
        case .frameTooLarge: return "RemoteAI relay frame exceeds the protocol size limit"
        case .replayDetected: return "RemoteAI rejected a replayed relay message"
        case .remote(let code, let message): return "\(code): \(message)"
        }
    }

    var diagnosticFields: [String: String] {
        switch self {
        case .offline: return ["transportKind": "offline"]
        case .badResponse(let status): return ["transportKind": "badResponse", "httpStatus": String(status)]
        case .malformedData: return ["transportKind": "malformedData"]
        case .pairingRequired: return ["transportKind": "pairingRequired"]
        case .disconnected: return ["transportKind": "disconnected"]
        case .timeout: return ["transportKind": "timeout"]
        case .insecureRelay: return ["transportKind": "insecureRelay"]
        case .frameTooLarge: return ["transportKind": "frameTooLarge"]
        case .replayDetected: return ["transportKind": "replayDetected"]
        case .remote(let code, _): return ["transportKind": "remote", "remoteCode": code]
        }
    }
}

extension RemoteCommand {
    static func make(machineId: String, runtimeId: String, instanceId: String, sessionId: String? = nil, action: String, payload: [String: JSONValue] = [:], commandId: UUID = UUID()) -> RemoteCommand {
        RemoteCommand(protocolVersion: 1, commandId: commandId, machineId: machineId, runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId, action: action, payload: payload, createdAt: Date())
    }

    /// Stable child command IDs let a multi-step operation be replayed safely after a
    /// timeout/disconnect without creating a second remote side effect.
    static func derivedCommandId(namespace: UUID, label: String) -> UUID {
        let seed = Data((namespace.uuidString.lowercased() + "|" + label).utf8)
        let digest = SHA256.hash(data: seed)
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0f) | 0x50
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let text = "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20).prefix(12))"
        return UUID(uuidString: text)!
    }
}

// The Windows adapter's "enter" action validates the selected live tab
// before returning an existing Chat or Project identity. This restores the
// original tap-to-open workflow without creating an extra browser tab.
struct EnteredOpenWebTab: Decodable {
    let tabId: Int
    let conversation: WebConversationDescriptor?
    let project: WebProjectDescriptor?
}

struct WebDocumentProofInvalidation: Decodable {
    let source: String?
    let navigationType: String?
    let destinationSameDocument: Bool?
    let destinationExactInitialUrl: Bool?
    let at: String?
}

struct WebTabDiagnosis: Decodable {
    let tabId: Int
    let state: String
    let issueCode: String?
    let issueMessage: String?
    let observedAt: String?
    let generating: Bool?
    let composerReady: Bool?
    let draftPresent: Bool?
    let pendingUploads: Bool?
    let busy: Bool?
    let freshDocumentProofPresent: Bool?
    let freshDocumentProofValid: Bool?
    let proofValidityFailure: String?
    let firstProofInvalidation: WebDocumentProofInvalidation?

    // A readable Chrome page (ready) is not proof that its Provider history
    // was authenticated. Keep this distinct from a live Provider outage.
    var sourceProofReason: String? {
        guard freshDocumentProofValid == true else {
            if firstProofInvalidation?.navigationType == "replace"
                && firstProofInvalidation?.destinationSameDocument == true
                && firstProofInvalidation?.destinationExactInitialUrl == true {
                return "相同 URL 的同文档 replace 导航使来源证明失效"
            }
            if let proofValidityFailure, !proofValidityFailure.isEmpty {
                return "文档来源证明校验失败（\(proofValidityFailure)）"
            }
            return "当前 Chrome 网页未提供有效的历史来源证明"
        }
        return nil
    }
}

struct OpenWebTab: Decodable, Identifiable {
    let tabId: Int
    let title: String
    let canonicalUrl: String
    let active: Bool
    let loading: Bool
    let kind: String
    let sessionId: String?
    let busy: Bool
    var executionState: String? = nil
    var lastActivityAt: String? = nil
    var lastProgressAt: String? = nil
    var lastProgressSummary: String? = nil

    var id: Int { tabId }
    var isChat: Bool { kind.contains("conversation") || sessionId != nil }
}

struct StopExecutionReceipt: Equatable {
    let stopped: Bool
    let alreadyIdle: Bool
    let settled: Bool
    let staleGeneration: Bool
    let agentConfirmedIdle: Bool

    var confirmed: Bool { settled && !staleGeneration && (stopped || alreadyIdle) && agentConfirmedIdle }
}


enum OlderHistoryProofCodec {
    // A short page of locally cached Web messages is not a trustworthy
    // Provider archive boundary. Keep legacy Windows replies readable, but
    // never silently mark an unproven Web archive as fully loaded.
    static func decode(_ raw: JSONValue, runtimeId: String, limit: Int) throws -> Page<ChatMessage> {
        let safeLimit = max(1, min(limit, 100))
        if runtimeId == "runtime.web", let envelope = raw.objectValue {
            guard envelope["historyProofVersion"]?.intValue == 1,
                  let serverStartProven = envelope["serverStartProven"]?.boolValue,
                  let hasMore = envelope["hasMore"]?.boolValue,
                  hasMore != serverStartProven,
                  let encodedItems = envelope["items"] else {
                throw TransportError.malformedData
            }
            let items = try encodedItems.decode([ServerMessage].self).map { $0.chatMessage }
            guard items.count <= safeLimit else { throw TransportError.malformedData }
            if items.isEmpty && !serverStartProven {
                throw TransportError.remote(
                    "WEB_SELECTOR_FAILED",
                    "Older Chat history remains unverified by the Windows Provider source"
                )
            }
            return Page(items: items, beforeCursor: items.first?.cursor, hasMore: hasMore,
                        serverStartProven: serverStartProven)
        }
        let items = try raw.decode([ServerMessage].self).map { $0.chatMessage }
        guard items.count <= safeLimit else { throw TransportError.malformedData }
        if runtimeId == "runtime.web" {
            guard !items.isEmpty else {
                throw TransportError.remote(
                    "WEB_SELECTOR_FAILED",
                    "Windows returned an unverified empty Web history page; original history may be missing"
                )
            }
            return Page(items: items, beforeCursor: items.first?.cursor, hasMore: true)
        }
        return Page(items: items, beforeCursor: items.first?.cursor, hasMore: items.count == safeLimit)
    }
}

extension Transport {
    // COMMAND completed means the Router returned an envelope; it does not
    // mean the remote renderer or Codex task actually stopped. Keep that proof
    // separate from transport delivery, especially for Web Stop requests.
    func requestStop(_ command: RemoteCommand) async throws -> StopExecutionReceipt {
        let result = try await requireSuccess(execute(command))
        guard let object = result.objectValue else { throw TransportError.malformedData }
        let stopped = object["stopped"]?.boolValue == true
        let alreadyIdle = object["alreadyIdle"]?.boolValue == true
        return StopExecutionReceipt(
            stopped: stopped,
            alreadyIdle: alreadyIdle,
            settled: object["settled"]?.boolValue ?? (command.runtimeId != "runtime.web" && stopped),
            staleGeneration: object["staleGeneration"]?.boolValue == true,
            // The DOM's `alreadyIdle` is not proof that Windows retired its
            // registry generation. Require the Agent's explicit reconciliation.
            agentConfirmedIdle: command.runtimeId != "runtime.web"
                || object["confirmedIdle"]?.boolValue == true
        )
    }

    func healthStream() async -> AsyncStream<TransportHealthEvent> {
        AsyncStream { _ in }
    }

    func send(_ command: RemoteCommand) async throws -> CommandState {
        let response = try await execute(command)
        return try sendState(response, command: command)
    }

    private func sendState(_ response: CommandResponseEnvelope, command: RemoteCommand) throws -> CommandState {
        if response.ok {
            if command.action == "sendMessage",
               command.runtimeId == "runtime.codex" || command.runtimeId == "runtime.cloudcode",
               response.result?.objectValue?["queued"]?.boolValue == true { return .queued }
            return .completed
        }
        if let error = response.error { throw TransportError.remote(error.code, error.message) }
        return .failed
    }

    // Resolve the durable receipt before a CLI send retry. A missing receipt may
    // be submitted once with its original identity; pending/unknown is read-only.
    func reconcileCLISend(_ command: RemoteCommand, allowSubmissionIfMissing: Bool = true,
                          submissionStillCurrent: @MainActor () -> Bool = { true }) async throws -> CommandState {
        let query = RemoteCommand.make(machineId: command.machineId, runtimeId: command.runtimeId,
            instanceId: command.instanceId, sessionId: command.sessionId, action: "getCommandOutcome",
            payload: ["targetCommandId": .string(command.commandId.uuidString)])
        let response: CommandResponseEnvelope
        do { response = try await execute(query) }
        catch { throw TransportError.remote("CLI_RECEIPT_UNKNOWN", "无法核对原指令回执：\(error.localizedDescription)") }
        guard response.ok else {
            throw TransportError.remote("CLI_RECEIPT_UNKNOWN", response.error?.message ?? "无法核对发送回执")
        }
        guard let result = response.result?.objectValue, let status = result["status"]?.stringValue else {
            throw TransportError.remote("CLI_RECEIPT_UNKNOWN", "Windows 未返回可核对的发送回执")
        }
        if status == "NOT_FOUND" {
            guard allowSubmissionIfMissing, !Task.isCancelled, await submissionStillCurrent() else { return .unknown }
            return try await send(command)
        }
        if ["RUNNING", "UNKNOWN", "UNKNOWN_DELIVERY"].contains(status) { return .unknown }
        guard ["COMPLETED", "FAILED"].contains(status),
              let outcome = try? result["outcome"]?.decode(CommandResponseEnvelope.self),
              (status == "COMPLETED" && outcome.ok) || (status == "FAILED" && !outcome.ok && outcome.error != nil) else {
            throw TransportError.remote("CLI_RECEIPT_UNKNOWN", "Windows 未返回完整的发送回执")
        }
        return try sendState(outcome, command: command)
    }

    func agentStatusSnapshot(machineId: String) async throws -> AgentStatusSnapshot {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "agent", action: "getStatus", payload: ["assistantDeltaVersion": .number(1)])
        let response = try await requireSuccess(execute(command))
        guard let object = response.objectValue,
              let sequence = object["latestSequence"]?.intValue else { throw TransportError.malformedData }
        let browser = object["browser"]?.objectValue
        let relay = object["relay"]?.objectValue
        return AgentStatusSnapshot(
            latestSequence: max(0, sequence),
            browserConnected: browser?["connected"]?.boolValue,
            relayOnline: relay?["online"]?.boolValue,
            relayLastConnectedAt: relay?["lastConnectedAt"]?.stringValue.flatMap(RemoteAIDate.parse),
            relayLastDisconnectedAt: relay?["lastDisconnectedAt"]?.stringValue.flatMap(RemoteAIDate.parse)
        )
    }

    func latestSequence(machineId: String) async throws -> Int64 {
        try await agentStatusSnapshot(machineId: machineId).latestSequence
    }

    func diagnosticsSnapshot(machineId: String) async throws -> JSONValue {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "agent", action: "getDiagnostics")
        return try await requireSuccess(execute(command))
    }

    func listRuntimes(machineId: String) async throws -> [RuntimeDescriptor] {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "agent", action: "listRuntimes")
        let response = try await requireSuccess(execute(command))
        let rows = try response.decode([ServerRuntime].self)
        return rows
            .compactMap { $0.descriptor(machineId: machineId) }
    }

    func listInstances(machineId: String, runtimeId: String) async throws -> [InstanceDescriptor] {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: runtimeId, instanceId: "agent", action: "listInstances")
        let response = try await requireSuccess(execute(command))
        return try response.decode([ServerInstance].self).map(\.descriptor)
    }

    func listSessions(machineId: String, runtimeId: String, instanceId: String, limit: Int? = nil, liveOnly: Bool = false) async throws -> [SessionDescriptor] {
        var payload: [String: JSONValue] = limit.map { ["limit": .number(Double($0))] } ?? [:]
        if liveOnly {
            payload["liveOnly"] = .bool(true)
            payload["limit"] = .number(50)
            payload["liveAfter"] = .string("")
        }
        var result: [SessionDescriptor] = []
        var seen = Set<String>()
        while true {
            try Task.checkCancellation()
            let command = RemoteCommand.make(machineId: machineId, runtimeId: runtimeId, instanceId: instanceId, action: "listSessions", payload: payload)
            let response = try await requireSuccess(execute(command))
            let page = try response.decode([ServerSession].self)
            guard liveOnly, let last = page.last else { return result + page.map(\.descriptor) }
            if last.liveNext == nil, page.count == 50, payload["liveAfter"]?.stringValue == "" {
                payload.removeValue(forKey: "liveAfter")
                payload["limit"] = .number(100)
                continue
            }
            for row in page {
                guard row.instanceId == instanceId, row.runtimeId == runtimeId,
                      seen.insert(row.sessionId).inserted else { throw TransportError.malformedData }
                result.append(row.descriptor)
            }
            guard let next = last.liveNext, !next.isEmpty else { return result }
            guard next == last.sessionId, result.count < 5000 else { throw TransportError.malformedData }
            payload["liveAfter"] = .string(next)
        }
    }

    func sessionStatus(machineId: String, runtimeId: String, instanceId: String, sessionId: String) async throws -> RemoteSessionStatusSnapshot {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId, action: "getSessionStatus")
        let response = try await requireSuccess(execute(command))
        guard let object = response.objectValue,
              object["sessionId"]?.stringValue == sessionId,
              let status = object["status"]?.stringValue else { throw TransportError.malformedData }
        let isCLI = runtimeId == "runtime.codex" || runtimeId == "runtime.cloudcode"
        // Native CLI status is flat; Web status carries a metadata object.
        let metadata = object["metadata"]?.objectValue ?? (isCLI ? object : [:])
        let backgroundTaskStatus: BackgroundTaskStatusSnapshot? = {
            guard let value = metadata["backgroundTaskStatus"] else { return nil }
            return try? value.decode(BackgroundTaskStatusSnapshot.self)
        }()
        let providerIssueObject = metadata["providerSurfaceIssue"]?.objectValue
        let providerIssue: RemoteProviderSurfaceIssue? = {
            guard let providerIssueObject,
                  let code = providerIssueObject["code"]?.stringValue,
                  let state = providerIssueObject["state"]?.stringValue,
                  let message = providerIssueObject["message"]?.stringValue else { return nil }
            return RemoteProviderSurfaceIssue(
                code: code,
                state: state,
                message: message,
                retryable: providerIssueObject["retryable"]?.boolValue == true,
                at: providerIssueObject["at"]?.stringValue.flatMap(RemoteAIDate.parse),
                originalMessage: providerIssueObject["originalMessage"]?.stringValue
            )
        }()
        return RemoteSessionStatusSnapshot(
            sessionId: sessionId,
            state: .server(status),
            browserConnected: object["browserConnected"]?.boolValue,
            updatedAt: (object["updatedAt"]?.stringValue
                ?? (isCLI ? metadata["lastProgressAt"]?.stringValue : nil)).flatMap(RemoteAIDate.parse),
            lastActivityAt: metadata["lastActivityAt"]?.stringValue.flatMap(RemoteAIDate.parse),
            lastProgressStatus: metadata["lastProgressStatus"]?.stringValue,
            lastProgressAt: metadata["lastProgressAt"]?.stringValue.flatMap(RemoteAIDate.parse),
            providerSurfaceIssue: providerIssue,
            providerSurfaceState: metadata["providerSurfaceState"]?.stringValue,
            providerSurfaceObservedAt: metadata["providerSurfaceObservedAt"]?.stringValue.flatMap(RemoteAIDate.parse),
            backgroundTaskStatus: backgroundTaskStatus,
            cliMetadata: isCLI ? metadata : nil
        )
    }

    func createSession(machineId: String, runtimeId: String, instanceId: String, payload: [String: JSONValue], commandId: UUID = UUID()) async throws -> SessionDescriptor? {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: runtimeId, instanceId: instanceId, action: "createSession", payload: payload, commandId: commandId)
        let response = try await requireSuccess(execute(command))
        // A successful command envelope without a decodable Session identity
        // is an unknown create outcome, not a successful mobile Chat creation.
        // Preserve its command ID so an explicit retry can reconcile the same
        // operation instead of silently creating another Chat.
        guard let serverSession = try? response.decode(ServerSession.self),
              !serverSession.sessionId.isEmpty,
              serverSession.runtimeId == runtimeId,
              serverSession.instanceId == instanceId else {
            throw TransportError.remote("CREATE_SESSION_RESULT_UNVERIFIED",
                "Server acknowledged creation but returned no matching Chat identity; retry must reuse the original command ID.")
        }
        return serverSession.descriptor
    }

    func listAntigravityProjects(machineId: String) async throws -> [WebProjectDescriptor] {
        let command = RemoteCommand.make(
            machineId: machineId,
            runtimeId: "runtime.antigravity",
            instanceId: "antigravity.desktop",
            action: "listProjects"
        )
        let response = try await requireSuccess(execute(command))
        return try response.decode([WebProjectDescriptor].self)
    }

    func deleteSession(machineId: String, runtimeId: String, instanceId: String, sessionId: String, commandId: UUID = UUID()) async throws {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId, action: "deleteSession", commandId: commandId)
        _ = try await requireSuccess(execute(command))
    }

    func listOpenWebTabs(machineId: String, commandId: UUID = UUID()) async throws -> [OpenWebTab] {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "web.chatgpt", action: "listOpenWebTabs", commandId: commandId)
        let response = try await requireSuccess(execute(command))
        return try response.decode([OpenWebTab].self)
    }

    func enterOpenWebTab(machineId: String, tab: OpenWebTab) async throws -> EnteredOpenWebTab {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web",
            instanceId: "web.chatgpt", action: "manageOpenWebTab", payload: [
                "tabId": .number(Double(tab.tabId)),
                "expectedUrl": .string(tab.canonicalUrl),
                "operation": .string("enter"),
                "sessionId": tab.sessionId.map(JSONValue.string) ?? .null
            ])
        let result = try await requireSuccess(execute(command)).decode(EnteredOpenWebTab.self)
        guard result.tabId == tab.tabId,
              result.conversation != nil || result.project != nil else {
            throw TransportError.malformedData
        }
        return result
    }

    func inspectOpenWebTab(machineId: String, tab: OpenWebTab) async throws -> WebTabDiagnosis {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "web.chatgpt",
            action: "inspectOpenWebTab", payload: [
                "tabId": .number(Double(tab.tabId)),
                "expectedUrl": .string(tab.canonicalUrl)
            ])
        return try await requireSuccess(execute(command)).decode(WebTabDiagnosis.self)
    }

    func reopenVerifiedWebConversation(machineId: String, sessionId: String) async throws {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web",
            instanceId: "web.chatgpt", sessionId: sessionId, action: "resumeSession")
        _ = try await requireSuccess(execute(command))
    }

    func manageOpenWebTab(machineId: String, tab: OpenWebTab, operation: String, userConfirmedDisruptive: Bool = false, commandId: UUID = UUID()) async throws {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "web.chatgpt", action: "manageOpenWebTab", payload: [
            "tabId": .number(Double(tab.tabId)),
            "expectedUrl": .string(tab.canonicalUrl),
            "operation": .string(operation),
            "sessionId": tab.sessionId.map(JSONValue.string) ?? .null,
            "userConfirmedDisruptive": .bool(userConfirmedDisruptive)
        ], commandId: commandId)
        _ = try await requireSuccess(execute(command))
    }

    func listProjectsResponse(machineId: String, forceRefresh: Bool = false) async throws -> WebProjectListResponse {
        let command = RemoteCommand.make(
            machineId: machineId,
            runtimeId: "runtime.web",
            instanceId: "web.chatgpt",
            action: "listProjects",
            payload: ["preferCache": .bool(!forceRefresh)]
        )
        let response = try await requireSuccess(execute(command))
        return try response.decode(WebProjectListResponse.self)
    }

    func listProjects(machineId: String, forceRefresh: Bool = false) async throws -> [WebProjectDescriptor] {
        try await listProjectsResponse(machineId: machineId, forceRefresh: forceRefresh).items
    }

    func listProjectConversations(machineId: String, projectAlias: String, limit: Int = 30, cursor: String? = nil, forceRefresh: Bool = false) async throws -> WebProjectConversationPage {
        let safeLimit = max(1, min(limit, 50))
        var payload: [String: JSONValue] = [
            "projectAlias": .string(projectAlias),
            "limit": .number(Double(safeLimit)),
            "preferCache": .bool(!forceRefresh)
        ]
        if let cursor, !cursor.isEmpty { payload["cursor"] = .string(cursor) }
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "web.chatgpt", action: "listProjectConversations", payload: payload)
        let response = try await requireSuccess(execute(command))
        return try response.decode(WebProjectConversationPage.self)
    }

    func createWebProject(machineId: String, projectName: String, commandId: UUID = UUID()) async throws -> WebProjectDescriptor {
        let command = RemoteCommand.make(
            machineId: machineId,
            runtimeId: "runtime.web",
            instanceId: "web.chatgpt",
            action: "createProject",
            payload: ["projectName": .string(projectName)],
            commandId: commandId
        )
        let response = try await requireSuccess(execute(command))
        return try response.decode(WebProjectDescriptor.self)
    }

    func createWebConversation(machineId: String, projectAlias: String? = nil, commandId: UUID = UUID()) async throws -> WebConversationDescriptor {
        var payload: [String: JSONValue] = [:]
        if let projectAlias { payload["projectAlias"] = .string(projectAlias) }
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "web.chatgpt", action: "createConversation", payload: payload, commandId: commandId)
        let response = try await requireSuccess(execute(command))
        return try response.decode(WebConversationDescriptor.self)
    }

    func openProject(machineId: String, projectAlias: String) async throws {
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "web.chatgpt", action: "openProject", payload: ["projectAlias": .string(projectAlias)])
        _ = try await requireSuccess(execute(command))
    }

    func uploadAttachment(machineId: String, runtimeId: String, instanceId: String, sessionId: String, attachment: PendingAttachment, operationId: UUID = UUID(), attachmentIndex: Int = 0) async throws -> RemoteAttachmentDescriptor {
        let begin = RemoteCommand.make(
            machineId: machineId,
            runtimeId: runtimeId,
            instanceId: instanceId,
            sessionId: sessionId,
            action: "beginAttachmentUpload",
            payload: [
                "name": .string(attachment.name),
                "contentType": .string(attachment.contentType),
                "sizeBytes": .number(Double(attachment.sizeBytes))
            ],
            commandId: RemoteCommand.derivedCommandId(namespace: operationId, label: "attachment:\(attachmentIndex):begin")
        )
        let ticket = try await requireSuccess(execute(begin)).decode(AttachmentUploadTicket.self)
        let chunkSize = max(16 * 1024, min(ticket.chunkBytes, 128 * 1024))
        var index = 0
        var offset = 0
        do {
            while offset < attachment.data.count {
                try Task.checkCancellation()
                let end = min(attachment.data.count, offset + chunkSize)
                let chunk = attachment.data.subdata(in: offset..<end)
                let command = RemoteCommand.make(
                    machineId: machineId,
                    runtimeId: runtimeId,
                    instanceId: instanceId,
                    sessionId: sessionId,
                    action: "uploadAttachmentChunk",
                    payload: [
                        "uploadId": .string(ticket.uploadId),
                        "index": .number(Double(index)),
                        "dataBase64": .string(chunk.base64EncodedString())
                    ],
                    commandId: RemoteCommand.derivedCommandId(namespace: operationId, label: "attachment:\(attachmentIndex):chunk:\(index)")
                )
                _ = try await requireSuccess(execute(command))
                index += 1
                offset = end
            }
            let finish = RemoteCommand.make(
                machineId: machineId,
                runtimeId: runtimeId,
                instanceId: instanceId,
                sessionId: sessionId,
                action: "finishAttachmentUpload",
                payload: ["uploadId": .string(ticket.uploadId)],
                commandId: RemoteCommand.derivedCommandId(namespace: operationId, label: "attachment:\(attachmentIndex):finish")
            )
            return try await requireSuccess(execute(finish)).decode(RemoteAttachmentDescriptor.self)
        } catch {
            let keepForReplay: Bool = {
                guard let transportError = error as? TransportError else { return false }
                return transportError == .timeout || transportError == .disconnected || transportError == .offline
            }()
            if !keepForReplay {
                let discard = RemoteCommand.make(
                    machineId: machineId,
                    runtimeId: runtimeId,
                    instanceId: instanceId,
                    sessionId: sessionId,
                    action: "discardAttachmentUpload",
                    payload: ["uploadId": .string(ticket.uploadId)],
                    commandId: RemoteCommand.derivedCommandId(namespace: operationId, label: "attachment:\(attachmentIndex):discard")
                )
                _ = try? await execute(discard)
            }
            throw error
        }
    }

    func downloadMessageAttachment(machineId: String, runtimeId: String, instanceId: String, sessionId: String, attachmentId: String, attachmentName: String? = nil) async throws -> DownloadedMessageAttachment {
        try ProtocolSecurity.validateIdentifier(attachmentId)

        let first = try await readMessageAttachmentChunk(
            machineId: machineId,
            runtimeId: runtimeId,
            instanceId: instanceId,
            sessionId: sessionId,
            attachmentId: attachmentId,
            attachmentName: attachmentName,
            index: 0
        )
        let totalChunks = (first.chunk.sizeBytes + first.chunk.chunkBytes - 1) / first.chunk.chunkBytes
        guard totalChunks >= 1, totalChunks <= MessageAttachmentTransferPolicy.maxDownloadChunks else { throw TransportError.frameTooLarge }
        if totalChunks == 1 {
            return DownloadedMessageAttachment(
                attachmentId: attachmentId,
                name: first.chunk.name,
                contentType: first.chunk.contentType,
                data: first.data
            )
        }

        let expectedSize = first.chunk.sizeBytes
        let expectedChunkBytes = first.chunk.chunkBytes
        let expectedName = first.chunk.name
        let expectedContentType = first.chunk.contentType
        var parts = Array<Data?>(repeating: nil, count: totalChunks)
        parts[0] = first.data

        // Relay responses are independent protocol frames, so several read-only chunks can
        // safely be in flight together. Keep the window deliberately small to reduce a
        // multi-megabyte image from dozens of serial relay round-trips without flooding the
        // WebSocket/Durable Object or increasing any individual frame beyond its existing cap.
        let maxConcurrentChunks = 6
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var nextIndex = 1
            for _ in 0..<min(maxConcurrentChunks, totalChunks - 1) {
                let index = nextIndex
                nextIndex += 1
                group.addTask {
                    let item = try await self.readMessageAttachmentChunk(
                        machineId: machineId,
                        runtimeId: runtimeId,
                        instanceId: instanceId,
                        sessionId: sessionId,
                        attachmentId: attachmentId,
                        attachmentName: attachmentName,
                        index: index
                    )
                    guard item.chunk.sizeBytes == expectedSize,
                          item.chunk.chunkBytes == expectedChunkBytes,
                          item.chunk.name == expectedName,
                          item.chunk.contentType == expectedContentType else { throw TransportError.malformedData }
                    return (index, item.data)
                }
            }

            while let (index, data) = try await group.next() {
                parts[index] = data
                if nextIndex < totalChunks {
                    let index = nextIndex
                    nextIndex += 1
                    group.addTask {
                        let item = try await self.readMessageAttachmentChunk(
                            machineId: machineId,
                            runtimeId: runtimeId,
                            instanceId: instanceId,
                            sessionId: sessionId,
                            attachmentId: attachmentId,
                            attachmentName: attachmentName,
                            index: index
                        )
                        guard item.chunk.sizeBytes == expectedSize,
                              item.chunk.chunkBytes == expectedChunkBytes,
                              item.chunk.name == expectedName,
                              item.chunk.contentType == expectedContentType else { throw TransportError.malformedData }
                        return (index, item.data)
                    }
                }
            }
        }

        var data = Data()
        data.reserveCapacity(expectedSize)
        for part in parts {
            guard let part else { throw TransportError.malformedData }
            data.append(part)
        }
        guard data.count == expectedSize else { throw TransportError.malformedData }
        return DownloadedMessageAttachment(attachmentId: attachmentId, name: expectedName, contentType: expectedContentType, data: data)
    }

    func downloadMessageAttachmentFile(machineId: String, runtimeId: String, instanceId: String, sessionId: String, attachmentId: String, attachmentName: String? = nil, destinationDirectory: URL) async throws -> DownloadedMessageAttachmentFile {
        try ProtocolSecurity.validateIdentifier(attachmentId)
        let first = try await readMessageAttachmentChunk(
            machineId: machineId,
            runtimeId: runtimeId,
            instanceId: instanceId,
            sessionId: sessionId,
            attachmentId: attachmentId,
            attachmentName: attachmentName,
            index: 0
        )
        let expectedSize = first.chunk.sizeBytes
        let expectedChunkBytes = first.chunk.chunkBytes
        let expectedName = first.chunk.name
        let expectedContentType = first.chunk.contentType
        let totalChunks = (expectedSize + expectedChunkBytes - 1) / expectedChunkBytes
        guard totalChunks >= 1, totalChunks <= MessageAttachmentTransferPolicy.maxDownloadChunks else { throw TransportError.frameTooLarge }

        let rawName = URL(fileURLWithPath: expectedName).lastPathComponent
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        let sanitized = rawName
            .components(separatedBy: forbidden)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        let safeName = sanitized.isEmpty ? "attachment" : String(sanitized.prefix(180))
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let originalURL = destinationDirectory.appendingPathComponent(safeName)
        let base = originalURL.deletingPathExtension().lastPathComponent
        let ext = originalURL.pathExtension
        var fileURL = originalURL
        var suffix = 2
        while FileManager.default.fileExists(atPath: fileURL.path), suffix <= 999 {
            let candidateName = ext.isEmpty ? "\(base) (\(suffix))" : "\(base) (\(suffix)).\(ext)"
            fileURL = destinationDirectory.appendingPathComponent(candidateName)
            suffix += 1
        }
        guard !FileManager.default.fileExists(atPath: fileURL.path),
              FileManager.default.createFile(atPath: fileURL.path, contents: nil) else { throw TransportError.malformedData }
        let handle = try FileHandle(forWritingTo: fileURL)

        do {
            try handle.write(contentsOf: first.data)
            let maxConcurrentChunks = 6
            try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                var nextIndex = 1
                for _ in 0..<min(maxConcurrentChunks, totalChunks - 1) {
                    let index = nextIndex
                    nextIndex += 1
                    group.addTask {
                        let item = try await self.readMessageAttachmentChunk(
                            machineId: machineId,
                            runtimeId: runtimeId,
                            instanceId: instanceId,
                            sessionId: sessionId,
                            attachmentId: attachmentId,
                            attachmentName: attachmentName,
                            index: index
                        )
                        guard item.chunk.sizeBytes == expectedSize,
                              item.chunk.chunkBytes == expectedChunkBytes,
                              item.chunk.name == expectedName,
                              item.chunk.contentType == expectedContentType else { throw TransportError.malformedData }
                        return (index, item.data)
                    }
                }
                while let (index, data) = try await group.next() {
                    try handle.seek(toOffset: UInt64(index * expectedChunkBytes))
                    try handle.write(contentsOf: data)
                    if nextIndex < totalChunks {
                        let index = nextIndex
                        nextIndex += 1
                        group.addTask {
                            let item = try await self.readMessageAttachmentChunk(
                                machineId: machineId,
                                runtimeId: runtimeId,
                                instanceId: instanceId,
                                sessionId: sessionId,
                                attachmentId: attachmentId,
                                attachmentName: attachmentName,
                                index: index
                            )
                            guard item.chunk.sizeBytes == expectedSize,
                                  item.chunk.chunkBytes == expectedChunkBytes,
                                  item.chunk.name == expectedName,
                                  item.chunk.contentType == expectedContentType else { throw TransportError.malformedData }
                            return (index, item.data)
                        }
                    }
                }
            }
            try handle.synchronize()
            try handle.close()
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            guard size == expectedSize else {
                try? FileManager.default.removeItem(at: fileURL)
                throw TransportError.malformedData
            }
            return DownloadedMessageAttachmentFile(
                attachmentId: attachmentId,
                name: safeName,
                contentType: expectedContentType,
                sizeBytes: expectedSize,
                url: fileURL
            )
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: fileURL)
            throw error
        }
    }

    private func readMessageAttachmentChunk(machineId: String, runtimeId: String, instanceId: String, sessionId: String, attachmentId: String, attachmentName: String?, index: Int) async throws -> (chunk: MessageAttachmentChunk, data: Data) {
        guard index >= 0 && index < MessageAttachmentTransferPolicy.maxDownloadChunks else { throw TransportError.frameTooLarge }
        var payload: [String: JSONValue] = [
            "attachmentId": .string(attachmentId),
            "index": .number(Double(index))
        ]
        if let attachmentName {
            let normalized = attachmentName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalized.isEmpty { payload["attachmentName"] = .string(String(normalized.prefix(220))) }
        }
        let command = RemoteCommand.make(
            machineId: machineId,
            runtimeId: runtimeId,
            instanceId: instanceId,
            sessionId: sessionId,
            action: "readMessageAttachmentChunk",
            payload: payload
        )
        let chunk = try await requireSuccess(execute(command)).decode(MessageAttachmentChunk.self)
        guard chunk.attachmentId == attachmentId,
              chunk.index == index,
              chunk.sizeBytes > 0,
              chunk.sizeBytes <= MessageAttachmentTransferPolicy.maxDownloadBytes,
              chunk.chunkBytes >= 16 * 1024,
              chunk.chunkBytes <= 96 * 1024,
              let data = Data(base64Encoded: chunk.dataBase64) else { throw TransportError.malformedData }
        let offset = index * chunk.chunkBytes
        guard offset < chunk.sizeBytes else { throw TransportError.malformedData }
        let expectedLength = min(chunk.chunkBytes, chunk.sizeBytes - offset)
        guard data.count == expectedLength,
              chunk.hasMore == (offset + data.count < chunk.sizeBytes) else { throw TransportError.malformedData }
        return (chunk, data)
    }

    func loadRecent(machineId: String, runtimeId: String, instanceId: String, sessionId: String, limit: Int, preferCache: Bool = true) async throws -> Page<ChatMessage> {
        let safeLimit = max(1, min(limit, 100))
        var payload: [String: JSONValue] = ["limit": .number(Double(safeLimit))]
        if runtimeId == "runtime.web" && !preferCache { payload["preferCache"] = .bool(false) }
        let (response, pageLimit) = try await executeHistoryRead(machineId: machineId, runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId, action: "loadRecentMessages", payload: payload, limit: safeLimit)
        let items = try response.decode([ServerMessage].self).map(\.chatMessage)
        guard items.count <= pageLimit else { throw TransportError.malformedData }
        return Page(items: items, beforeCursor: items.first?.cursor, hasMore: items.count == pageLimit)
    }

    func loadBefore(machineId: String, runtimeId: String, instanceId: String, sessionId: String, before: MessageCursor, limit: Int) async throws -> Page<ChatMessage> {
        let safeLimit = max(1, min(limit, 100))
        try ProtocolSecurity.validateCursor(before)
        let beforeValue = try JSONValue.encode(before)
        var payload: [String: JSONValue] = ["before": beforeValue, "limit": .number(Double(safeLimit))]
        if runtimeId == "runtime.web" { payload["historyProofV1"] = .bool(true) }
        let (response, pageLimit) = try await executeHistoryRead(machineId: machineId, runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId, action: "loadMessagesBefore", payload: payload, limit: safeLimit)
        return try OlderHistoryProofCodec.decode(response, runtimeId: runtimeId, limit: pageLimit)
    }

    private func executeHistoryRead(machineId: String, runtimeId: String, instanceId: String, sessionId: String, action: String, payload: [String: JSONValue], limit: Int) async throws -> (JSONValue, Int) {
        let cliRead = (runtimeId == "runtime.codex" || runtimeId == "runtime.cloudcode")
            && (action == "loadRecentMessages" || action == "loadMessagesBefore")
        var pageLimit = limit
        while true {
            try Task.checkCancellation()
            var request = payload
            request["limit"] = .number(Double(pageLimit))
            let command = RemoteCommand.make(machineId: machineId, runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId, action: action, payload: request)
            do {
                return (try await requireSuccess(execute(command)), pageLimit)
            } catch {
                // Build93's Agent reports an oversized encrypted response as
                // INTERNAL_ERROR. A 219 KB tool page exceeds its 256 KiB frame
                // after base64 encoding. Retry only this read, with the same
                // cursor and a strictly smaller page; never retry a write or
                // a timeout/disconnection. At most seven attempts (100 -> 1).
                guard cliRead, pageLimit > 1, let transportError = error as? TransportError else { throw error }
                switch transportError {
                case .frameTooLarge, .remote("INTERNAL_ERROR", _):
                    pageLimit = max(1, pageLimit / 2)
                default:
                    throw error
                }
            }
        }
    }

    func delta(machineId: String, after sequence: Int64, limit: Int = 100) async throws -> DeltaSyncResult {
        let safeLimit = max(1, min(limit, 1000))
        let safeCursor = max(0, sequence)
        let command = RemoteCommand.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "agent", action: "getChangesAfterCursor", payload: [
            "cursor": .number(Double(safeCursor)),
            "limit": .number(Double(safeLimit))
        ])
        let response = try await requireSuccess(execute(command))
        return try ProtocolSecurity.decodeDelta(response, after: safeCursor, expectedMachineId: machineId)
    }

    private func requireSuccess(_ response: CommandResponseEnvelope) throws -> JSONValue {
        guard response.ok else {
            if let error = response.error { throw TransportError.remote(error.code, error.message) }
            throw TransportError.malformedData
        }
        return response.result ?? .null
    }
}
