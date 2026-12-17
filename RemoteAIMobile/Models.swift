import Foundation

enum RuntimeKind: String, Codable, CaseIterable, Identifiable {
    case web = "Web"
    case codex = "Codex"
    case cloudcode = "CloudCode"
    case antigravity = "Antigravity"

    var id: String { rawValue }
    var displayName: String { self == .cloudcode ? "Claude Code" : rawValue }
}

enum MachineConnectionState: String, Codable { case online = "Online", offline = "Offline", connecting = "Connecting" }

enum ConnectionDiagnosticPhase: String, Codable, Equatable {
    case idle
    case relayConnecting
    case relayConnected
    case authenticating
    case loadingRuntimes
    case online
    case reconnecting
    case windowsReconnecting
    case windowsOffline
    case pairingExpired
    case relayError
    case timedOut

    var displayName: String {
        switch self {
        case .idle: return "Idle"
        case .relayConnecting: return "Relay connecting"
        case .relayConnected: return "Relay connected"
        case .authenticating: return "Authenticating"
        case .loadingRuntimes: return "Loading runtimes"
        case .online: return "Online"
        case .reconnecting: return "Relay reconnecting"
        case .windowsReconnecting: return "Windows Agent reconnecting"
        case .windowsOffline: return "Windows Agent offline"
        case .pairingExpired: return "Pairing expired"
        case .relayError: return "Relay error"
        case .timedOut: return "Connection timed out"
        }
    }
}
enum SessionState: String, Codable { case idle = "Idle", busy = "Busy", waiting = "Waiting", sleeping = "Sleeping", error = "Error", unknown = "Unknown" }
enum CommandState: String, Codable { case pending = "Pending", acknowledged = "Acknowledged", executing = "Executing", queued = "Queued", completed = "Completed", failed = "Failed", unknown = "Unknown" }
enum WebState: String, Codable { case registered = "Registered", browserClosed = "BrowserClosed", attached = "Attached", unsupported = "Unsupported" }
enum MessageRole: String, Codable { case user, assistant, system, tool }
enum MessageKind: String, Codable { case text, toolEvent, error }

struct MachineMetadata: Codable, Identifiable, Hashable { let id: String; var name: String; var state: MachineConnectionState }
struct RuntimeDescriptor: Codable, Identifiable, Hashable { let id: String; let machineId: String; let kind: RuntimeKind; let name: String; var status: String? = nil }
struct InstanceDescriptor: Codable, Identifiable, Hashable {
    let id: String
    let runtimeId: String
    let name: String
    let subtitle: String?
    var status: String? = nil
    var config: [String: JSONValue] = [:]
}

struct CodexModelOption: Codable, Identifiable, Hashable {
    let id: String
    let label: String
    let reasoningLevels: [String]?

    init(id: String, label: String, reasoningLevels: [String]? = nil) {
        self.id = id
        self.label = label
        self.reasoningLevels = reasoningLevels
    }

    var supportedReasoningLevels: [String] {
        let allowed = Set(["low", "medium", "high", "xhigh", "max", "ultra"])
        return (reasoningLevels ?? []).filter { allowed.contains($0) }
    }

    static func reasoningLabel(_ level: String) -> String {
        switch level {
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        case "xhigh": return "超高"
        case "max": return "Max"
        case "ultra": return "Ultra"
        default: return level
        }
    }
}

struct CodexCatalog: Codable, Hashable {
    let models: [CodexModelOption]
    let defaultModel: String?
}

extension InstanceDescriptor {
    var codexCatalog: CodexCatalog? {
        try? config["codexCatalog"]?.decode(CodexCatalog.self)
    }

    var modelCatalog: CodexCatalog? {
        if let value = config["modelCatalog"], let generic = try? value.decode(CodexCatalog.self) {
            return generic
        }
        return codexCatalog
    }

    var configuredModel: String? {
        config["model"]?.stringValue
    }
}
struct SessionDescriptor: Codable, Identifiable, Hashable {
    let id: String
    let instanceId: String
    var title: String
    var state: SessionState
    var updatedAt: Date
    var projectAlias: String? = nil
    var canonicalUrl: String? = nil
    var lastActivityAt: Date? = nil
    var lastProgressStatus: String? = nil
    var lastProgressAt: Date? = nil
    var backgroundTaskStatus: BackgroundTaskStatusSnapshot? = nil
    var backgroundTaskStatusReceivedAt: Date? = nil
    var workingDirectory: String? = nil
    var threadId: String? = nil
    var modelId: String? = nil
    var cliMetadata: [String: JSONValue]? = nil

    var orderingDate: Date { max(updatedAt, lastActivityAt ?? updatedAt) }

    // Group only provider-recorded working directories. Titles are never identity.
    var codexDirectoryKey: String? {
        guard var path = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        if path.hasPrefix("\\\\?\\") { path.removeFirst(4) }
        let isWindows = path.contains("\\") || (path.count > 1 && path.dropFirst().first == ":")
        path = path.replacingOccurrences(of: "\\", with: "/")
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }
        return isWindows ? path.lowercased() : path
    }
}

struct CodexDirectoryGroup: Identifiable {
    let id: String
    let path: String
    let sessions: [SessionDescriptor]
    var latestActivity: Date { sessions.first?.orderingDate ?? .distantPast }

    static func make(_ sessions: [SessionDescriptor]) -> [CodexDirectoryGroup] {
        let grouped = Dictionary(grouping: sessions.filter { $0.codexDirectoryKey != nil },
                                 by: { $0.codexDirectoryKey! })
        return grouped.map { key, rows in
            let ordered = rows.sorted { $0.orderingDate == $1.orderingDate ? $0.id < $1.id : $0.orderingDate > $1.orderingDate }
            return CodexDirectoryGroup(id: key, path: ordered.first?.workingDirectory ?? key, sessions: ordered)
        }.sorted { $0.latestActivity == $1.latestActivity ? $0.id < $1.id : $0.latestActivity > $1.latestActivity }
    }
}

enum BackgroundTaskAvailability: String, Codable, Hashable {
    case available
    case unavailable
}

enum BackgroundTaskState: String, Codable, Hashable {
    case running
    case waiting
    case queued
    case completed
    case canceled
    case failed
    case unknown
}

struct BackgroundTaskDescriptor: Codable, Hashable, Identifiable {
    let id: String
    let title: String
    let status: BackgroundTaskState
    let progress: String?
}

struct BackgroundTaskStatusSnapshot: Codable, Hashable {
    let state: BackgroundTaskAvailability
    let observedAt: Date
    let tasks: [BackgroundTaskDescriptor]
    let error: String?

    init(
        state: BackgroundTaskAvailability,
        observedAt: Date,
        tasks: [BackgroundTaskDescriptor] = [],
        error: String? = nil
    ) {
        self.state = state
        self.observedAt = observedAt
        self.tasks = tasks
        self.error = error
    }
}

struct AttachmentTransferProgress: Equatable {
    let completed: Int
    let total: Int
    let name: String

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(completed) / Double(total)))
    }
}

struct PendingAttachment: Identifiable, Hashable {
    let id: UUID
    let name: String
    let contentType: String
    let data: Data

    init(id: UUID = UUID(), name: String, contentType: String, data: Data) {
        self.id = id
        self.name = name
        self.contentType = contentType
        self.data = data
    }

    var sizeBytes: Int { data.count }
}

struct AttachmentUploadTicket: Codable, Hashable {
    let uploadId: String
    let chunkBytes: Int
    let maxAttachmentBytes: Int
}

struct RemoteAttachmentDescriptor: Codable, Identifiable, Hashable {
    var id: String { attachmentId }
    let attachmentId: String
    let name: String
    let contentType: String
    let sizeBytes: Int
    let sha256: String
}

enum MessageAttachmentTransferPolicy {
    static let previewCacheBytes = 20 * 1024 * 1024
    static let maxDownloadBytes = 128 * 1024 * 1024
    static let maxDownloadChunks = 2048
}

struct DownloadedMessageAttachmentFile: Hashable {
    let attachmentId: String
    let name: String
    let contentType: String
    let sizeBytes: Int
    let url: URL
}

struct DownloadedMessageAttachment: Hashable {
    let attachmentId: String
    let name: String
    let contentType: String
    let data: Data
}

struct MessageAttachmentChunk: Codable, Hashable {
    let attachmentId: String
    let name: String
    let contentType: String
    let sizeBytes: Int
    let sha256: String?
    let index: Int
    let chunkBytes: Int
    let dataBase64: String
    let hasMore: Bool
}

struct MessageAttachment: Codable, Identifiable, Hashable {
    let attachmentId: String?
    let name: String
    let contentType: String?
    let sizeBytes: Int?
    let previewURL: String?
    let downloadURL: String?

    var id: String {
        attachmentId ?? "\(name)|\(previewURL ?? downloadURL ?? "")"
    }

    var isImage: Bool {
        if contentType?.lowercased().hasPrefix("image/") == true { return true }
        let lower = name.lowercased()
        return [".png", ".jpg", ".jpeg", ".webp", ".gif", ".heic"].contains { lower.hasSuffix($0) }
    }

    var isReferencePreviewImage: Bool {
        guard isImage else { return false }
        for raw in [previewURL, downloadURL].compactMap({ $0 }) {
            guard let url = URL(string: raw) else { continue }
            let host = url.host?.lowercased() ?? ""
            let path = url.path.lowercased()
            if host == "www.google.com", path == "/s2/favicons" { return true }
            if path.contains("favicon") || path.contains("apple-touch-icon") || path.contains("site-icon") { return true }
        }
        return false
    }
}

struct WebProjectDescriptor: Codable, Identifiable, Hashable {
    var id: String { projectAlias }
    let projectAlias: String
    let projectId: String?
    let displayName: String
    let canonicalUrl: String
    let lastSeenAt: Date?
    let lastOpenedAt: Date?
}

struct WebConversationDescriptor: Codable, Identifiable, Hashable {
    var id: String { localConversationId }
    let localConversationId: String
    let canonicalUrl: String
    let projectId: String?
    let displayTitle: String
    let projectAlias: String?
    let conversationAlias: String?
    let lastVisited: Date?
    let updatedAt: Date

    var session: SessionDescriptor {
        SessionDescriptor(
            id: localConversationId,
            instanceId: "web.chatgpt",
            title: displayTitle,
            state: .idle,
            updatedAt: updatedAt,
            projectAlias: projectAlias,
            canonicalUrl: canonicalUrl,
            // lastVisited is discovery/navigation metadata, not conversation activity.
            // Treating a sidebar scan as activity silently reorders Project chats.
            lastActivityAt: nil
        )
    }
}

enum WebSnapshotState: String, Codable, Hashable {
    case authoritativeLiveDOM = "authoritative-live-dom"
    case partialDOM = "partial-dom"
    case staleCache = "stale-cache"
    case providerUnavailable = "provider-unavailable"
    case localConfirmed = "local-confirmed"
}

struct WebProjectListResponse: Codable {
    let items: [WebProjectDescriptor]
    let observedAt: Date?
    let source: String?
    let stale: Bool?
    let state: WebSnapshotState?
    let snapshotId: String?
    let unavailable: Bool?

    init(items: [WebProjectDescriptor], observedAt: Date?, source: String? = nil, stale: Bool? = nil, state: WebSnapshotState? = nil, snapshotId: String? = nil, unavailable: Bool? = nil) {
        self.items = items
        self.observedAt = observedAt
        self.source = source
        self.stale = stale
        self.state = state
        self.snapshotId = snapshotId
        self.unavailable = unavailable
    }

    var isAuthoritativeLiveDOM: Bool {
        state == .authoritativeLiveDOM && stale != true
    }
}

struct WebProjectConversationPage: Codable {
    let project: WebProjectDescriptor
    let items: [WebConversationDescriptor]
    let cursor: String?
    let nextCursor: String?
    let hasMore: Bool
    let observedAt: Date?
    let source: String?
    let stale: Bool?
    let state: WebSnapshotState?
    let snapshotId: String?

    init(project: WebProjectDescriptor, items: [WebConversationDescriptor], cursor: String?, nextCursor: String?, hasMore: Bool, observedAt: Date?, source: String? = nil, stale: Bool? = nil, state: WebSnapshotState? = nil, snapshotId: String? = nil) {
        self.project = project
        self.items = items
        self.cursor = cursor
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.observedAt = observedAt
        self.source = source
        self.stale = stale
        self.state = state
        self.snapshotId = snapshotId
    }

    var isAuthoritativeLiveDOM: Bool {
        state == .authoritativeLiveDOM && stale != true
    }
}

struct MessageCursor: Codable, Hashable {
    let createdAt: Date
    let messageId: String
}

struct ChatMessage: Codable, Identifiable, Hashable {
    let id: String
    let sessionId: String
    let sequence: Int64?
    let role: MessageRole
    let kind: MessageKind
    var text: String
    var toolName: String?
    var toolStatus: String?
    var detail: String?
    var attachments: [MessageAttachment]? = nil
    let createdAt: Date
    var providerMessageId: String? = nil

    var cursor: MessageCursor { MessageCursor(createdAt: createdAt, messageId: id) }

    var resolvedAttachments: [MessageAttachment] {
        if let attachments, !attachments.isEmpty {
            return Self.deduplicatedAttachments(attachments)
        }
        return Self.legacyAttachments(in: text)
    }

    var displayText: String {
        guard !resolvedAttachments.isEmpty else { return text }
        return Self.strippingLegacyAttachmentMarkers(from: text)
    }

    var toolCardCopyText: String {
        guard kind == .toolEvent else { return displayText }
        var parts: [String] = []
        let name = toolName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let status = toolStatus?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawDetail = detail ?? ""
        parts.append(name.isEmpty ? "Tool" : name)
        if !status.isEmpty { parts.append(status) }
        if !rawDetail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { parts.append(rawDetail) }
        return parts.joined(separator: "\n")
    }

    private static func legacyAttachments(in text: String) -> [MessageAttachment] {
        guard let regex = try? NSRegularExpression(pattern: #"(?is)\[Attachments:\s*([^\]]+)\]"#) else { return [] }
        let nsText = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        var attachments: [MessageAttachment] = []
        for match in matches where match.numberOfRanges > 1 {
            let raw = nsText.substring(with: match.range(at: 1))
            for part in raw.split(separator: ",") {
                let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                attachments.append(MessageAttachment(
                    attachmentId: nil,
                    name: name,
                    contentType: nil,
                    sizeBytes: nil,
                    previewURL: nil,
                    downloadURL: nil
                ))
            }
        }
        return deduplicatedAttachments(attachments)
    }

    private static func strippingLegacyAttachmentMarkers(from text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(?is)\s*\[Attachments:\s*[^\]]+\]"#) else { return text }
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func deduplicatedAttachments(_ attachments: [MessageAttachment]) -> [MessageAttachment] {
        var seen = Set<String>()
        return attachments.filter { attachment in
            guard !attachment.isReferencePreviewImage else { return false }
            let key = "\(attachment.attachmentId ?? "")|\(attachment.name.lowercased())|\(attachment.previewURL ?? "")|\(attachment.downloadURL ?? "")"
            return seen.insert(key).inserted
        }
    }
}

enum JSONValue: Codable, Hashable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .array(try c.decode([JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    var stringValue: String? { if case .string(let v) = self { return v }; return nil }
    var boolValue: Bool? { if case .bool(let v) = self { return v }; return nil }
    var intValue: Int64? {
        guard case .number(let value) = self,
              value.isFinite,
              value.rounded(.towardZero) == value,
              value >= -9_223_372_036_854_775_808.0,
              value < 9_223_372_036_854_775_808.0 else { return nil }
        return Int64(value)
    }
    var objectValue: [String: JSONValue]? { if case .object(let v) = self { return v }; return nil }
    var arrayValue: [JSONValue]? { if case .array(let v) = self { return v }; return nil }

    func decode<T: Decodable>(_ type: T.Type) throws -> T {
        let data = try JSONEncoder.remoteAI.encode(self)
        return try JSONDecoder.remoteAI.decode(T.self, from: data)
    }

    static func encode<T: Encodable>(_ value: T) throws -> JSONValue {
        let data = try JSONEncoder.remoteAI.encode(value)
        return try JSONDecoder.remoteAI.decode(JSONValue.self, from: data)
    }
}

struct RemoteCommand: Codable, Identifiable, Hashable {
    let protocolVersion: Int
    let commandId: UUID
    let machineId: String
    let runtimeId: String
    let instanceId: String
    let sessionId: String?
    let action: String
    let payload: [String: JSONValue]
    let createdAt: Date
    var id: UUID { commandId }
}

struct RemoteEvent: Codable, Identifiable, Hashable {
    let protocolVersion: Int
    let eventId: UUID
    let sequence: Int64
    let machineId: String
    let runtimeId: String
    let instanceId: String
    let sessionId: String?
    let type: String
    let payload: [String: JSONValue]
    let createdAt: Date
    var id: UUID { eventId }
}

struct DeltaSyncResult: Codable {
    let events: [RemoteEvent]
    let nextCursor: Int64
    let hasMore: Bool
}

struct Page<T: Codable>: Codable {
    let items: [T]
    let beforeCursor: MessageCursor?
    let hasMore: Bool
    // Only an authenticated Provider oldest-page proof may set this true.
    // Nil means a legacy/local/unverified response, never a certified archive end.
    var serverStartProven: Bool? = nil
}

struct SequenceDecision: Equatable { let duplicate: Bool; let gap: Bool }
struct SequenceTracker {
    private(set) var lastSequence: Int64
    init(lastSequence: Int64 = 0) { self.lastSequence = max(0, lastSequence) }

    func decision(for sequence: Int64) -> SequenceDecision {
        if sequence <= lastSequence { return .init(duplicate: true, gap: false) }
        if lastSequence > 0 && sequence - lastSequence > 1 {
            return .init(duplicate: false, gap: true)
        }
        return .init(duplicate: false, gap: false)
    }

    @discardableResult
    mutating func advanceMonotonically(to sequence: Int64) -> Bool {
        let candidate = max(0, sequence)
        guard candidate > lastSequence else { return false }
        lastSequence = candidate
        return true
    }

    mutating func ingest(_ sequence: Int64) -> SequenceDecision {
        let decision = decision(for: sequence)
        if !decision.duplicate && !decision.gap {
            advanceMonotonically(to: sequence)
        }
        return decision
    }
}

struct RelayFrame: Codable {
    let v: Int
    let kind: String
    let machineId: String
    let deviceId: String?
    let messageId: String
    let body: [String: JSONValue]
}

struct EncryptedRelayBody: Codable, Equatable {
    let alg: String
    let nonce: String
    let ciphertext: String
    let tag: String
}

struct RemoteErrorPayload: Codable, Error, Equatable {
    let code: String
    let message: String
    let retryable: Bool?
    let details: [String: JSONValue]?
}

struct CommandResponseEnvelope: Codable {
    let ok: Bool
    let result: JSONValue?
    let error: RemoteErrorPayload?
    let idempotentReplay: Bool?
}

struct DecryptedRelayPayload: Codable {
    let kind: String
    let commandId: String?
    let response: CommandResponseEnvelope?
    let event: RemoteEvent?
    let error: RemoteErrorPayload?
}

struct ServerRuntime: Codable {
    let runtimeId: String
    let kind: String
    let label: String
    let capabilities: [String]
    let status: String
    let updatedAt: Date
}

struct ServerInstance: Codable {
    let instanceId: String
    let runtimeId: String
    let label: String
    let kind: String
    let config: [String: JSONValue]
    let status: String
    let updatedAt: Date
}

struct ServerSession: Codable {
    let sessionId: String
    var liveNext: String? = nil
    let runtimeId: String
    let instanceId: String
    let externalId: String?
    let title: String
    let canonicalUrl: String?
    let status: String
    let metadata: [String: JSONValue]
    let createdAt: Date
    let updatedAt: Date
    let lastVisited: Date?
}

struct ServerMessage: Codable {
    let messageId: String
    let sessionId: String
    let role: String
    let content: String
    let externalId: String?
    var attachments: [MessageAttachment]? = nil
    let createdAt: Date
}

extension SessionState {
    static func server(_ raw: String) -> SessionState {
        switch raw.lowercased() {
        case "idle", "ready", "configured", "detected": return .idle
        case "running", "busy", "generating": return .busy
        case "waiting": return .waiting
        case "sleeping": return .sleeping
        case "unknown": return .unknown
        // "interrupted" is an Agent-lifecycle recovery marker, not a current
        // provider failure. Rendering every historical restart marker as a red Error
        // makes healthy old chats look broken until each one is opened and reconciled.
        // The server-side loadRecentMessages path still sees the raw interrupted state
        // and performs authoritative recovery when that chat is opened.
        case "interrupted": return .idle
        default: return raw.lowercased().contains("error") || raw.lowercased().contains("fail") ? .error : .idle
        }
    }

    var chineseStatusName: String {
        switch self {
        case .idle: return "空闲"
        case .busy: return "生成中"
        case .waiting: return "等待中"
        case .sleeping: return "暂停"
        case .error: return "错误"
        case .unknown: return "未知"
        }
    }
}

extension RemoteProviderSurfaceIssue {
    var chineseStateName: String {
        switch state.lowercased() {
        case "connection-lost": return "网页连接中断"
        case "response-incomplete": return "回复未完成"
        case "delivery-unknown": return "消息是否送达尚未确认"
        case "response-network-error": return "网页回复出现网络错误"
        case "response-unavailable": return "网页回复无法加载"
        case "retry-visible": return "网页显示 Retry，回复可能失败"
        case "provider-error": return "网页报告错误"
        case "rate-limited": return "网页请求受限"
        case "verification-required": return "网页需要安全验证"
        case "auth-required": return "网页登录状态失效"
        case "conversation-unavailable": return "当前对话无法加载"
        case "service-error": return "网页服务异常"
        case "page-translated": return "网页被浏览器翻译"
        default: return "网页状态：\(state)"
        }
    }
}

extension ServerRuntime {
    func descriptor(machineId: String) -> RuntimeDescriptor? {
        guard let kind = RuntimeKind(rawValue: kind) else { return nil }
        return RuntimeDescriptor(id: runtimeId, machineId: machineId, kind: kind, name: label, status: status)
    }
}

extension ServerInstance {
    var descriptor: InstanceDescriptor {
        InstanceDescriptor(id: instanceId, runtimeId: runtimeId, name: label, subtitle: kind, status: status, config: config)
    }
}

extension ServerSession {
    var descriptor: SessionDescriptor {
        let persistedActivity = metadata["lastActivityAt"]?.stringValue.flatMap(RemoteAIDate.parse)
        let backgroundTaskStatus = metadata["backgroundTaskStatus"].flatMap {
            try? $0.decode(BackgroundTaskStatusSnapshot.self)
        }
        return SessionDescriptor(
            id: sessionId,
            instanceId: instanceId,
            title: title,
            state: .server(status),
            updatedAt: updatedAt,
            projectAlias: metadata["projectAlias"]?.stringValue,
            canonicalUrl: canonicalUrl,
            // Only semantic activity published by the Agent may drive recent-chat
            // ordering. lastVisited can be refreshed by DOM discovery alone.
            lastActivityAt: persistedActivity,
            lastProgressStatus: metadata["lastProgressStatus"]?.stringValue,
            lastProgressAt: metadata["lastProgressAt"]?.stringValue.flatMap(RemoteAIDate.parse),
            backgroundTaskStatus: backgroundTaskStatus,
            backgroundTaskStatusReceivedAt: backgroundTaskStatus == nil ? nil : Date(),
            workingDirectory: metadata["cwd"]?.stringValue,
            threadId: externalId,
            modelId: metadata["model"]?.stringValue,
            cliMetadata: metadata["cliMobile"]?.boolValue == true ? metadata : nil
        )
    }
}

extension ServerMessage {
    static func cliToolEvent(_ event: RemoteEvent) -> ServerMessage? {
        guard let sessionId = event.sessionId,
              ["runtime.codex", "runtime.cloudcode"].contains(event.runtimeId),
              ["TOOL_STARTED", "TOOL_FINISHED"].contains(event.type) else { return nil }
        var tool = event.payload["tool"]?.objectValue ?? ["name": .string(event.payload["tool"]?.stringValue ?? "Tool")]
        guard tool["name"]?.stringValue != "reasoning" else { return nil }
        tool["summary"] = event.payload["summary"] ?? tool["summary"] ?? .string("")
        tool["eventType"] = .string(event.type)
        tool["eventId"] = .string(event.eventId.uuidString.lowercased())
        tool["eventSequence"] = .number(Double(event.sequence))
        guard let data = try? JSONEncoder().encode(tool), let content = String(data: data, encoding: .utf8) else { return nil }
        return ServerMessage(messageId: "cli-tool-event-\(event.eventId.uuidString.lowercased())", sessionId: sessionId,
                             role: "tool", content: content, externalId: nil, createdAt: event.createdAt)
    }

    var chatMessage: ChatMessage {
        let mappedRole = MessageRole(rawValue: role.lowercased()) ?? .system
        let isCLITool = mappedRole == .tool && messageId.hasPrefix("cli-tool-")
        var message = ChatMessage(id: messageId, sessionId: sessionId, sequence: nil, role: mappedRole, kind: isCLITool ? .toolEvent : .text, text: content, toolName: nil, toolStatus: nil, detail: nil, attachments: attachments, createdAt: createdAt)
        if isCLITool {
            let tool = (try? JSONSerialization.jsonObject(with: Data(content.utf8))) as? [String: Any]
            let rawName = tool?["name"] as? String ?? tool?["type"] as? String ?? "工具记录"
            message.toolName = Self.localizedCLIToolTitle(rawName)
            message.detail = content
            let isError = (tool?["is_error"] as? Bool) == true
            // A historical invocation alone does not prove completion or activity.
            message.toolStatus = isError ? "Failed" : "Recorded"
            if tool?["eventType"] as? String == "TOOL_FINISHED" {
                message.toolStatus = isError ? "Failed" : "Completed"
            }
        }
        message.providerMessageId = externalId
        return message
    }

    static func localizedCLIToolTitle(_ raw: String) -> String {
        switch raw.lowercased() {
        case "bash", "exec_command", "shell_command", "commandexecution", "command_execution":
            return "命令行执行"
        case "read", "read_file", "view_file":
            return "读取文件"
        case "edit", "write", "apply_patch", "filechange":
            return "修改文件"
        case "grep", "glob", "find_by_name", "grep_search":
            return "检索代码"
        case "tool_result", "function_call_output", "custom_tool_call_output":
            return "工具输出"
        case "function_call", "custom_tool_call":
            return "工具调用"
        default:
            return raw
        }
    }
}

struct CLIErrorRecord: Codable, Identifiable, Hashable {
    let id: String
    let code: String
    let message: String
    let at: Date?
    let atString: String
    let sessionId: String?
    let model: String?
    let upstreamHost: String?
    let upstreamLabel: String?
    let source: String
    let retryAfterSeconds: Int?
    var retryAttempt: Int? = nil
    var maxRetries: Int? = nil
    var retryKind: String? = nil
    var retryProgress: String? {
        guard let retryAttempt, let maxRetries else { return nil }
        return "\(retryKind == "reconnect" ? "重连" : "重试") \(retryAttempt)/\(maxRetries)"
    }
    var retrying: Bool
    var recovered: Bool
    var recoveredAt: String?
    let needsManualAction: Bool

    var sourceDisplayName: String {
        switch source {
        case "model-api": return "模型 API"
        case "cli": return "CLI 本身"
        case "windows-agent": return "Windows Agent"
        case "relay": return "Relay"
        case "phone-network": return "手机网络"
        default: return source
        }
    }

    static func redactSensitiveText(_ raw: String) -> String {
        var text = raw
        let patterns = [
            (#"(?i)(?:sk-[A-Za-z0-9._-]{8,}|Bearer\s+[A-Za-z0-9._-]{8,})"#, "[redacted]"),
            (#"(?i)local-[A-Za-z0-9._-]+-session-[A-Za-z0-9_-]+-slot-\d+"#, "[redacted-session-lease]"),
            (#"(?i)((?:api[_-]?key|auth[_-]?token|authorization|cookie)\s*[=:]\s*)[^\s,}"';]+"#, "$1[redacted]")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(location: 0, length: (text as NSString).length)
                text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: replacement)
            }
        }
        return text
    }

    static func make(
        code: String,
        message: String,
        at: Date? = Date(),
        atString: String? = nil,
        sessionId: String?,
        model: String? = nil,
        upstreamHost: String? = nil,
        upstreamLabel: String? = nil,
        source: String,
        retryAfterSeconds: Int? = nil,
        retrying: Bool = false,
        recovered: Bool = false,
        recoveredAt: String? = nil,
        needsManualAction: Bool = false
    ) -> CLIErrorRecord {
        let cleaned = redactSensitiveText(message)
        let timestamp = atString ?? (at ?? Date()).formatted(.iso8601)
        let id = "\(sessionId ?? "global")|\(code)|\(timestamp)|\(cleaned.prefix(80))"
        return CLIErrorRecord(
            id: id,
            code: code,
            message: cleaned,
            at: at ?? RemoteAIDate.parse(timestamp),
            atString: timestamp,
            sessionId: sessionId,
            model: model,
            upstreamHost: upstreamHost,
            upstreamLabel: upstreamLabel,
            source: source,
            retryAfterSeconds: retryAfterSeconds,
            retrying: retrying,
            recovered: recovered,
            recoveredAt: recoveredAt,
            needsManualAction: needsManualAction
        )
    }

    static func fromJSON(_ object: [String: JSONValue], fallbackSessionId: String?, fallbackModel: String? = nil, fallbackHost: String? = nil, fallbackLabel: String? = nil) -> CLIErrorRecord {
        let code = object["code"]?.stringValue ?? "PROVIDER_ERROR"
        let msg = object["message"]?.stringValue ?? "未知错误"
        let atStr = object["at"]?.stringValue ?? "未知时间"
        let parsedDate = RemoteAIDate.parse(atStr)
        let source = object["source"]?.stringValue ?? (code.hasPrefix("HTTP_") || code.hasPrefix("PROVIDER_") ? "model-api" : (code.hasPrefix("AGENT_") ? "windows-agent" : "cli"))
        let retrySec = object["retryAfterSeconds"]?.intValue.map { Int($0) }
        var record = make(
            code: code,
            message: msg,
            at: parsedDate,
            atString: atStr,
            sessionId: object["sessionId"]?.stringValue ?? fallbackSessionId,
            model: object["model"]?.stringValue ?? fallbackModel,
            upstreamHost: object["upstreamHost"]?.stringValue ?? fallbackHost,
            upstreamLabel: object["upstreamLabel"]?.stringValue ?? fallbackLabel,
            source: source,
            retryAfterSeconds: retrySec,
            retrying: object["retrying"]?.boolValue == true,
            recovered: object["recovered"]?.boolValue == true,
            recoveredAt: object["recoveredAt"]?.stringValue,
            needsManualAction: object["needsManualAction"]?.boolValue == true
        )
        record.retryAttempt = object["retryAttempt"]?.intValue.map { Int($0) }
        record.maxRetries = object["maxRetries"]?.intValue.map { Int($0) }
        record.retryKind = object["retryKind"]?.stringValue
        return record
    }
}

extension String {
    func strippingANSIControlSequences() -> String {
        guard contains("\u{001B}") || contains("\u{009B}") else { return self }
        let patterns = [
            "\u{001B}\\[[0-9;?]*[ -/]*[@-~]",
            "\u{001B}\\][^\u{0007}\u{001B}]*(?:\u{0007}|\u{001B}\\\\)",
            "\u{009B}[0-9;?]*[ -/]*[@-~]"
        ]
        var result = self
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(location: 0, length: (result as NSString).length)
                result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: "")
            }
        }
        return result
    }
}
