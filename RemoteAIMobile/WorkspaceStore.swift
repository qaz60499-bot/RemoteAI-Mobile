import Foundation
import SwiftUI

private enum GenerationTerminalOutcome: Equatable {
    case canceled
    case interrupted
    case unknown
    case failed
}

// Timestamp when the iPhone confirms a manual recovery result. This is NOT
// the original Windows/Provider fault timestamp, which has its own channel.
struct WebChatRecoveryFailureObservation {
    let message: String
    let observedAt: Date
}

enum OpenWebTabDestination {
    case chat(SessionDescriptor)
    case project(WebProjectDescriptor)
}

struct CLIUpstreamActionOutcome {
    let result: JSONValue?
    let errorMessage: String?
    let deliveryUnknown: Bool

    var succeeded: Bool { errorMessage == nil }
}

enum CLIWorkbenchInventory: Equatable {
    case unverified
    case checking
    case unavailable
    case verified([String: Set<String>])
}

@MainActor
final class WorkspaceStore: ObservableObject {
    @Published var desktopNetwork: [String: JSONValue] = [:]
    @Published var desktopNetworkBusy = false
    @Published var desktopNetworkMessage: String?
    @Published var desktopNetworkPending = false
    var desktopNetworkContext = UUID()
    @Published var machine = MachineMetadata(id: "my-pc", name: "My PC", state: .connecting) {
        didSet {
            if machine.id != oldValue.id || (oldValue.state == .online && machine.state != .online) {
                invalidateCLIWorkbench()
            }
            if machine.id != oldValue.id { resetDesktopNetworkState(); cliSendRecords.removeAll() }
        }
    }
    @Published var runtimes: [RuntimeDescriptor] = [] {
        didSet {
            let previous = Self.workbenchRuntimes(oldValue).map { "\($0.id):\($0.kind.rawValue):\($0.machineId)" }
            let current = cliWorkbenchRuntimes.map { "\($0.id):\($0.kind.rawValue):\($0.machineId)" }
            if previous != current {
                invalidateCLIWorkbench()
            }
        }
    }
    @Published var instances: [InstanceDescriptor] = []
    @Published var sessions: [SessionDescriptor] = []
    @Published private(set) var cliWorkbenchInventory: CLIWorkbenchInventory = .unverified
    @Published var focusedCLISessionId: String?
    @Published private(set) var codexSessionLimits: [String: Int] = [:]
    @Published private(set) var codexSessionsMayHaveMore: [String: Bool] = [:]
    @Published var messagesBySession: [String: [ChatMessage]] = [:]
    @Published var webProjects: [WebProjectDescriptor] = []
    @Published var openWebTabs: [OpenWebTab] = []
    @Published var hasLoadedOpenWebTabs = false
    @Published private(set) var openWebTabsInventoryUnverified = true
    @Published private(set) var openWebTabsLastVerifiedAt: Date?
    private var webTabsRefreshNeedsConnectivityRetry = false
    @Published private(set) var managingWebTabIds = Set<Int>()
    @Published var webTabDiagnosesById: [Int: WebTabDiagnosis] = [:]
    @Published var webTabActionNotesById: [Int: String] = [:]
    @Published private(set) var webChatRecoveryNotesBySession: [String: String] = [:]
    @Published private(set) var webChatRecoveryFailureObservedBySession: [String: WebChatRecoveryFailureObservation] = [:]
    @Published private(set) var webChatBindingFaultAtBySession: [String: Date] = [:]
    @Published var recentWebTabNotices: [String] = []
    private var explicitlyClosedWebTabIDs = Set<Int>()
    @Published var antigravityProjects: [WebProjectDescriptor] = []
    @Published var hasLoadedAntigravityProjects = false
    @Published var projectConversationsByAlias: [String: [WebConversationDescriptor]] = [:]
    @Published var projectNextCursorByAlias: [String: String] = [:]
    @Published var projectHasMoreByAlias: [String: Bool] = [:]
    @Published var webProjectsSnapshotState: WebSnapshotState?
    @Published var projectConversationSnapshotStateByAlias: [String: WebSnapshotState] = [:]
    @Published var projectConversationLoadingByAlias: [String: Bool] = [:]
    @Published var liveRunStatusBySession: [String: String] = [:]
    @Published private(set) var deltaRecoveryDisplayMessagesBySession: [String: [ChatMessage]]? = nil
    // A late delta page must never re-freeze a chat after a newer live reply
    // has already been applied during the same catch-up pass.
    private var recoveryLivePresentationSessions = Set<String>()
    private var liveRunActivityAtBySession: [String: Date] = [:]
    private var terminalWebRuns = Set<String>()
    @Published var hasLoadedWebProjects = false
    @Published var attachmentTransferBySession: [String: AttachmentTransferProgress] = [:]
    @Published var commandStates: [UUID: CommandState] = [:]
    @Published var errors: [String: String] = [:]
    @Published var webProviderIssuesBySession: [String: RemoteProviderSurfaceIssue] = [:]
    @Published var webProviderSurfaceStateBySession: [String: String] = [:]
    @Published var webProviderSurfaceObservedAtBySession: [String: Date] = [:]
    @Published var webProviderRecoveryObservedAtBySession: [String: Date] = [:]
    @Published var hasMoreBySession: [String: Bool] = [:]
    private struct CLIHistoryPaging {
        var before: MessageCursor
        var hasMore: Bool
        var recentIDs: Set<String>
        var visitedBeforeIDs: Set<String>
    }

    // Live and cached rows can be sparse. Keep the server's paging position separately.
    private var cliHistoryPaging: [String: CLIHistoryPaging] = [:]
    private var cliHistoryPagingRevisionBySession: [String: UInt64] = [:]
    // A short Windows cache page cannot certify the Provider archive beginning.
    // After one empty/failed older-page attempt, require explicit user recheck
    // instead of repeatedly querying the same unverified source on scroll.
    private var webOlderPageNeedsExplicitRetry = Set<String>()
    @Published var isPaired = false
    @Published var pairingStage: PairingStage?
    @Published var connectionPhase: ConnectionDiagnosticPhase = .relayConnecting
    @Published var recentSystemNotice: String?
    @Published var desktopBrowserConnected: Bool?
    @Published var desktopRelayConnected: Bool?
    @Published var desktopAgentConnected: Bool?
    var desktopStatusUpdatedAt: Date?
    @Published private(set) var deferringTransientConnectionPresentation = false

    // UI-only grace: command gating and diagnostics still use authoritative state.
    var displayedMachineState: MachineConnectionState {
        deferringTransientConnectionPresentation && isPaired ? .online : machine.state
    }
    var shouldDisplayConnectionBanner: Bool {
        guard !deferringTransientConnectionPresentation else { return false }
        // An authenticated Agent is already usable. Refreshing slow runtime metadata
        // is not a transport failure and should not flash a reconnect banner.
        if machine.state == .online && (connectionPhase == .online || connectionPhase == .loadingRuntimes) {
            return false
        }
        return true
    }

    static let connectingStateMaxDuration: TimeInterval = 45
    private static let cliSendRecordPersistenceFailureMessage = "本机发送记录未能保存；请先核对远端状态，避免重复提交。"

    @Published var cliStatus: [String: [String: JSONValue]] = [:]
    @Published var cliReceipts: [String: String] = [:]
    @Published private(set) var cliSendRecords: [String: [CLISendRecord]] = [:]
    @Published var cliErrorHistoryBySession: [String: [CLIErrorRecord]] = [:]
    @Published var globalTransportErrors: [CLIErrorRecord] = []
    @Published var upstreamCatalogRevision: Int = 0
    var transport: Transport
    let cache: SQLiteStore
#if DEBUG
    var cachedTranscriptReadBarrierForTesting: (() async -> Void)?
    var metadataPersistenceBarrierForTesting: (() async -> Void)?
    var cliSendRecordPersistenceBarrierForTesting: (() async -> Void)?
    var cacheWriteFailureForTesting: ((String) -> Error?)?
#endif
    private var cliSendRecordPersistenceTask: Task<Bool, Never>?
    private var suspensionPersistenceSucceeded: Bool?
    private var tracker = SequenceTracker()
    private var eventReplayGuard = BoundedReplayGuard(capacity: 8192)
    private var eventTask: Task<Void, Never>?
    private var healthTask: Task<Void, Never>?
    private var connectionMonitorTask: Task<Void, Never>?
    private var connectionMonitorWakeContinuation: AsyncStream<Void>.Continuation?
    private var connectionMonitorIdentity: UUID?
    private var streamingBuffers: [String: (id: String, text: String, sequence: Int64, attachments: [MessageAttachment])] = [:]
    @Published private(set) var assistantStreams: [String: AssistantStream] = [:]
    private var incompleteAssistantStreams: [String: RemoteEvent] = [:]
    private var lastOnlineHeadProbe = Date.distantPast
    @Published private(set) var syncState = "unknown"
    private let messageAttachmentCache = NSCache<NSString, NSData>()
    private var flushTask: Task<Void, Never>?
    private var metadataPersistenceTask: Task<Bool, Never>?
    private var metadataPersistenceRevision: UInt64 = 0
    private var startInProgress = false
    private var restartAfterStart = false
    private var pairingInProgress = false
    private var lifecycleGeneration: UInt64 = 0
    private(set) var isSuspended = false
    private var wasOnlineBeforeBackground = false
    private var connectionPresentationTask: Task<Void, Never>?
    private static let relayPresentationGraceNanoseconds: UInt64 = 2_500_000_000
    private static let foregroundPresentationGraceNanoseconds: UInt64 = 5_500_000_000

    private func deferTransientConnectionPresentation(graceNanoseconds: UInt64) {
        connectionPresentationTask?.cancel()
        deferringTransientConnectionPresentation = true
        connectionPresentationTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: graceNanoseconds)
            guard !Task.isCancelled else { return }
            self?.endTransientConnectionPresentation()
        }
    }

    private func endTransientConnectionPresentation() {
        connectionPresentationTask?.cancel()
        connectionPresentationTask = nil
        deferringTransientConnectionPresentation = false
    }

    // MainActor reentrancy means a second UI task can enter while the first request is
    // awaiting I/O. Keep per-operation gates at the Store boundary, not only in Views.
    private var refreshWebProjectsInFlight = false
    private var refreshWebProjectsQueued = false
    private var webProjectsRefreshDeferredForActiveChat = false
    private var webProjectsRefreshNeedsConnectivityRetry = false
    private var lastWebProjectsRefreshAt: Date?
    private static let webProjectsAutomaticRefreshMinimumInterval: TimeInterval = 20
    private var projectConversationRefreshes = Set<String>()
    private var projectConversationRefreshQueued = Set<String>()
    private var projectConversationLastRefreshAttemptAt: [String: Date] = [:]
    private static let projectConversationAutomaticRefreshMinimumInterval: TimeInterval = 8
    private var projectConversationPageLoads = Set<String>()
    private var runtimeRefreshes: [String: (id: UUID, task: Task<Bool, Never>)] = [:]
    private var cliWorkbenchRefreshTask: Task<Void, Never>?
    private var cliWorkbenchRequestID: UUID?
    private(set) var cliWorkbenchRefreshRequested = false
    private var sessionRefreshes = Set<String>()
    private var pendingFullSessionRefreshes = Set<String>()
    private var sessionLoads = Set<String>()
    private var visibleSessionSyncAt: [String: Date] = [:]
    private var visibleSessionHistorySyncAt: [String: Date] = [:]
    // Only a successfully decoded remote history page may update these counts.
    // Local cached messages are not evidence that the manual resync read them.
    private var visibleSessionLastRemoteHistoryRoles: [String: (user: Int, assistant: Int)] = [:]
    private var visibleSessionHistoryRemoteRevision: [String: Date] = [:]
    // Only sparse active Web histories need bounded re-reads after a successful empty page.
    private var sparseWebHistoryRetryAt: [String: Date] = [:]
    private var sparseWebHistoryRetryCounts: [String: Int] = [:]
    // Only a user-requested reopen that passed the exact-tab/renderer checks may
    // unlock bounded idle-empty history retries. A generic binding event cannot.
    private var verifiedReopenEmptyWebHistorySessions = Set<String>()
    private var systemTransportOfflineChannels = Set<String>()
    private var webProviderStatusReceivedAtBySession: [String: Date] = [:]
    private var webBindingDetachedSessions = Set<String>()
    // Single-flight passive recovery for an exact Chat when its tab reappears.
    private var passiveOriginalHistoryRecoverySessions = Set<String>()
    func isWebBindingDetached(_ sessionId: String) -> Bool { webBindingDetachedSessions.contains(sessionId) }

    // Reuse the existing protected SQLite cache; no new local storage or source fetch.
    // The event sequence cursor survives cold starts, so a detached Chat must also
    // survive until an explicitly verified exact-session rebind clears its marker.
    struct StoredWebBindingFault: Codable, Equatable {
        let machineId: String
        let sessionId: String
        let observedAt: Date
        let note: String
        // Event-authenticated scope allows cold-start restore even if the session
        // catalog has not yet been hydrated. Legacy cached faults omit this field.
        let instanceId: String?
        init(machineId: String, sessionId: String, observedAt: Date, note: String, instanceId: String? = nil) {
            self.machineId = machineId
            self.sessionId = sessionId
            self.observedAt = observedAt
            self.note = note
            self.instanceId = instanceId
        }
    }
    static func webBindingFaultKey(_ sessionId: String) -> String {
        "web.binding.fault.\(sessionId)"
    }
    func restorePersistedWebBindingFaults() async {
        guard let saved = try? await cache.values(StoredWebBindingFault.self, keyPrefix: "web.binding.fault.") else { return }
        for fault in saved where fault.machineId == machine.id {
            let catalogInstance = sessions.first(where: { $0.id == fault.sessionId })?.instanceId
            // Fail closed if a known Session or the saved event belongs to another
            // runtime; a scoped exact-Web event can outlive a missing catalog row.
            guard fault.instanceId == nil || fault.instanceId == "web.chatgpt",
                  catalogInstance == nil || catalogInstance == "web.chatgpt",
                  catalogInstance == "web.chatgpt" || fault.instanceId == "web.chatgpt",
                  !fault.note.isEmpty, fault.note.count <= 500 else { continue }
            webBindingDetachedSessions.insert(fault.sessionId)
            webChatBindingFaultAtBySession[fault.sessionId] = fault.observedAt
            webChatRecoveryNotesBySession[fault.sessionId] = fault.note
        }
    }
    private static let activeVisibleSessionSyncMinimumInterval: TimeInterval = 2.5
    private static let idleVisibleSessionSyncMinimumInterval: TimeInterval = 20
    private static let connectionMonitorIntervalNanoseconds: UInt64 = 500_000_000
    static func streamingFlushDelayNanoseconds(forByteCount bytes: Int) -> UInt64 {
        // Keep Build 27 visibly faster than Build 26 without forcing the main thread
        // to re-render long tails at the most aggressive cadence. CI performance
        // sampling showed 45/60/75 ms improved visible latency but increased >100 ms
        // stalls for 30k and 100k streams, so taper large replies back toward 90 ms.
        if bytes < 16 * 1024 { return 55_000_000 }
        if bytes < 64 * 1024 { return 70_000_000 }
        return 90_000_000
    }
    private static let sendRecoveryBackoffNanoseconds: [UInt64] = [0, 500_000_000, 1_500_000_000]
    private var olderMessageLoads = Set<String>()
    private var creatingWebProjects = Set<String>()
    private var creatingWebConversations = Set<String>()
    private var reopeningWebConversations = Set<String>()
    private var creatingSessions = Set<String>()
    private var stopTasksBySession: [String: Task<Bool, Never>] = [:]
    @Published private(set) var stopRequestsPending = Set<String>()
    private var commandSendsInFlight = Set<UUID>()
    @Published private(set) var dispatchedCLISends: [String: UUID] = [:]
    private(set) var interruptedCLIUploads: [String: UUID] = [:]
    // Distinct command UUIDs from a rapid second tap must not send twice to the same chat.
    private var sessionSendsInFlight = Set<String>()
    private var metadataRefreshInFlight = false
    private var metadataRefreshQueued = false
    private var metadataRefreshDeferredForDelta = false
    private var deltaRecoveryInFlight = false
    private var deltaRecoveryQueued = false
    private var authoritativeResyncAfterDelta = false
    private var authoritativeResyncProjectAliases = Set<String>()
    private var deltaRecoveryFailureCount = 0
    private var deltaRecoveryRetryNotBefore: Date?
    private static let deltaRecoveryFailureBackoffSeconds: [TimeInterval] = [1, 2, 4, 8]
    private static let deltaRecoveryPresentationCoalescingThreshold = 12
    private static let deltaRecoveryHistoricalPresentationAge: TimeInterval = 2
    private static let maxHistoricalDeltaReplayEvents: Int64 = 2_000
    private var webProjectsRevision: UInt64 = 0
    private var webProjectsSnapshotId: String?
    private var projectConversationRevisions: [String: UInt64] = [:]
    private var projectConversationSnapshotIds: [String: String] = [:]
    private var sessionRevisions: [String: UInt64] = [:]
    private var cliReceiptRefreshes: Set<String> = []
    private var cliDirectoryChanges: [String: Date] = [:]
    private var cliDirectoryTombstones: [String: Date] = [:]
    private var cliMissingDirectoryRows: Set<String> = []
    private var cliDirectoryRefreshRequests: Set<String> = []
    private var cliDirectoryRefreshTasks: [String: Task<Void, Never>] = [:]
    // Builds before the selection-v2 key could leave an unscoped create pending
    // without recording its upstream. Hold those exact legacy keys until an
    // authenticated CLI directory refresh reconciles the unknown outcome.
    private var legacyCreateKeysAwaitingDirectoryRefresh: [String: Set<String>] = [:]
    // Live events carry authoritative runtime/instance routing even when the mobile
    // catalog is still intentionally lazy. Keep that route so opening a conversation
    // can recover its history before the instance/session list has been expanded.
    private var sessionRouteHints: [String: (machineId: String, runtimeId: String, instanceId: String)] = [:]

    // A successful loadRecent of 0/1 rows does not prove an active ChatGPT
    // transcript is hydrated. Likewise, an idle Web Chat whose last durable turn
    // is the user can still be missing its completed Assistant reply: a cached
    // success must not permanently suppress a few bounded reconciliation reads.
    static func sparseWebHistoryRetryDue(
        isWeb: Bool, isActive: Bool, transcriptCount: Int,
        lastTranscriptRoleIsUser: Bool = false, hasAssistantGap: Bool = false,
        allowVerifiedIdleEmptyRetry: Bool = false,
        lastSuccessfulHistoryAt: Date?, lastRetryAt: Date?, retryCount: Int,
        now: Date
    ) -> Bool {
        let incompleteRunningHistory = isActive && transcriptCount <= 1
        let missingIdleAssistant = !isActive && (lastTranscriptRoleIsUser || hasAssistantGap)
        let verifiedIdleEmpty = !isActive && transcriptCount == 0 && allowVerifiedIdleEmptyRetry
        guard isWeb, (incompleteRunningHistory || missingIdleAssistant || verifiedIdleEmpty),
              let lastSuccessfulHistoryAt, (0..<3).contains(retryCount) else { return false }
        let delay: [TimeInterval] = [15, 30, 60]
        let reference = max(lastSuccessfulHistoryAt, lastRetryAt ?? lastSuccessfulHistoryAt)
        return now.timeIntervalSince(reference) >= delay[retryCount]
    }

    static func visibleHistoryReloadDue(
        force: Bool,
        hasSuccessfulHistory: Bool,
        terminalTransition: Bool,
        remoteStatusIsTerminal: Bool,
        remoteRevision: Date?,
        lastSuccessfulRemoteRevision: Date?
    ) -> Bool {
        force
            || !hasSuccessfulHistory
            || terminalTransition
            || (remoteStatusIsTerminal && remoteRevision != nil && remoteRevision != lastSuccessfulRemoteRevision)
    }

    private static func pendingCommandPrefix(machineId: String) -> String {
        "pending.command.\(machineId)."
    }

    private static func pendingCommandKey(_ id: UUID, machineId: String) -> String {
        pendingCommandPrefix(machineId: machineId) + id.uuidString.lowercased()
    }

    private static func durationMilliseconds(since start: Date) -> String {
        String(max(0, Int(Date().timeIntervalSince(start) * 1000)))
    }

    private static func diagnosticFields(for error: Error, adding extra: [String: String] = [:]) -> [String: String] {
        var fields = extra
        fields["errorType"] = String(describing: type(of: error))
        if let transportError = error as? TransportError {
            for (key, value) in transportError.diagnosticFields { fields[key] = value }
        }
        return fields
    }

    private static func isRecoverableCommandTransportError(_ error: TransportError) -> Bool {
        if error == .disconnected || error == .timeout || error == .offline { return true }
        if case .remote(let code, _) = error { return code == "ALREADY_EXECUTED" }
        return false
    }

    private static func shouldRetryWebProjectsAfterConnectivityRecovery(_ error: Error) -> Bool {
        guard let transportError = error as? TransportError else { return false }
        if transportError == .disconnected || transportError == .timeout || transportError == .offline { return true }
        if case .remote(let code, _) = transportError { return code == "BROWSER_NOT_CONNECTED" }
        return false
    }

    // A ChatGPT SPA shell can be visible before the exact conversation transcript
    // mounts. This one history-read error is retryable; other selector failures,
    // login/identity failures and failed sends must retain their normal errors.
    static func isTransientUnreadableWebHistory(_ error: Error, runtimeId: String?) -> Bool {
        guard runtimeId == "runtime.web",
              let transportError = error as? TransportError,
              case .remote(let code, let message) = transportError else { return false }
        return code == "WEB_SELECTOR_FAILED"
            && message.contains("ChatGPT conversation exposed no readable messages")
    }

    // An older completed Assistant imported into an already-Running Web Chat
    // is history, not the terminal event of the current generation. Windows
    // emits this exact source only from its guarded bound-tab history path.
    static func isRunningWebHistoricalAssistantEvent(runtimeId: String, source: String?) -> Bool {
        runtimeId == "runtime.web" && source == "chatgpt-web-bound-running-historical-sync"
    }

    // Delta replay may coalesce historical events while another Web generation
    // is still live. A previous Assistant imported during that generation must
    // not overwrite the current busy overlay with a terminal idle state.
    static func shouldCoalesceAssistantAsTerminal(runtimeId: String, role: String?, source: String?) -> Bool {
        role == "assistant" && !isRunningWebHistoricalAssistantEvent(runtimeId: runtimeId, source: source)
    }

    static func verifiedRunActivityAt(lastProgressAt: Date?, lastActivityAt: Date?) -> Date? {
        // Never synthesize Date() from a status poll: doing so can make a later
        // terminal status look older than a fictitious new generation event.
        lastProgressAt ?? lastActivityAt
    }

    private static let waitingForWebTranscriptNote = "电脑端历史读取暂不可用 [WEB_SELECTOR_FAILED]：未找到可验证的 ChatGPT 消息正文；已保留旧缓存，等待原会话恢复。"
    private static let emptyBusyWebTranscriptNote = "当前只收到 Running 状态，电脑端尚未返回可验证的历史消息。不会把空历史误判为同步完成。"
    private static let readingEmptyBusyWebTranscriptNote = "正在读取本 Chat 的历史正文；当前只有 Running 并不代表消息已同步."
    private static let offlineWebTranscriptNote = "Windows Agent 当前未连接，无法读取原 Chat 历史正文；已保留手机中的消息，Running 不是同步完成。"
    private static let missingWebHistoryRouteNote = "此 Chat 的 Windows 同步路由尚未建立，无法确认原历史；已保留本地消息，请检查原 Project/会话连接。"
    private static let missingIdleWebReplyNote = "已取得部分历史，但最后一条是 User，尚未确认对应 Assistant 回复；已保留现有消息并继续核验。"

    init(transport: Transport, cache: SQLiteStore) {
        self.transport = transport
        self.cache = cache
        DiagnosticsLog.shared.record("store_initialized", fields: ["transport": String(describing: type(of: transport))])
    }

    func exportDiagnosticsBundle() async throws -> URL {
        DiagnosticsLog.shared.record("diagnostics_export_begin", fields: [
            "machineState": machine.state.rawValue,
            "connectionPhase": connectionPhase.rawValue,
            "browserConnected": String(describing: desktopBrowserConnected),
            "relayConnected": String(describing: desktopRelayConnected),
            "agentConnected": String(describing: desktopAgentConnected)
        ])
        var agentSnapshot: JSONValue?
        if isPaired && machine.state != .offline {
            do {
                agentSnapshot = try await transport.diagnosticsSnapshot(machineId: machine.id)
            } catch {
                DiagnosticsLog.shared.record("diagnostics_agent_snapshot_failed", fields: Self.diagnosticFields(for: error), level: "WARN")
            }
        }
        let state = [
            "machineState": machine.state.rawValue,
            "connectionPhase": connectionPhase.rawValue,
            "browserConnected": String(describing: desktopBrowserConnected),
            "relayConnected": String(describing: desktopRelayConnected),
            "agentConnected": String(describing: desktopAgentConnected),
            "projectCount": String(webProjects.count),
            "sessionCount": String(sessions.count),
            "runtimeCount": String(runtimes.count)
        ]
        let url = try DiagnosticsLog.shared.exportDiagnosticBundle(agentSnapshot: agentSnapshot, state: state)
        DiagnosticsLog.shared.record("diagnostics_export_ok", fields: ["filename": url.lastPathComponent])
        return url
    }

    static func makeDefault() -> WorkspaceStore {
        // Fail closed for persistence: if the protected Application Support store cannot open,
        // keep cache data in memory instead of writing it to an unprotected temporary file.
        let config = RemoteAIConfig.loadMetadata()
        // MockTransport is test-only. Require both an explicit UI-test argument and a
        // UI-test-only environment marker so an installed IPA can never fall into Mock.
        let process = ProcessInfo.processInfo
        let useMock = process.arguments.contains("-UITestMockMode")
            && process.environment["REMOTEAI_UI_TEST_MOCK"] == "1"
        let cache = useMock ? (try! SQLiteStore.inMemory())
            : ((try? SQLiteStore.appStore()) ?? (try! SQLiteStore.inMemory()))
        let stressChars = Int(process.environment["REMOTEAI_UI_STRESS_CHARS"] ?? "") ?? 0
        let stressChunkDelayMilliseconds = Int(process.environment["REMOTEAI_UI_STRESS_CHUNK_MS"] ?? "") ?? 50
        let transport: Transport = useMock
            ? MockTransport(stressChars: stressChars, stressChunkDelayMilliseconds: stressChunkDelayMilliseconds,
                            cliMobile: process.environment["REMOTEAI_UI_CLI"] == "1")
            : CloudflareTransport(config: config)
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine = MachineMetadata(id: useMock ? "my-pc" : config.machineId, name: "My PC", state: .connecting)
        return store
    }

    @discardableResult
    func start(pairingProgress: ((PairingStage) -> Void)? = nil) async -> Bool {
        guard !isSuspended, !pairingInProgress else { return false }
        if startInProgress { return false }
        startInProgress = true
        let generation = lifecycleGeneration
        var authenticatedRoundTrip = false
        defer {
            startInProgress = false
            if restartAfterStart && !isSuspended {
                restartAfterStart = false
                Task { [weak self] in await self?.start() }
            }
        }

        await loadCachedFirst()
        guard generation == lifecycleGeneration, !isSuspended else { return false }
        if let remembered = UserDefaults.standard.string(forKey: "remoteai.focusedCLI.\(machine.id)"),
           sessions.contains(where: { $0.id == remembered && $0.cliMetadata != nil }) {
            focusedCLISessionId = remembered
        }
        await normalizeCachedTransientState()
        if !(transport is MockTransport) {
            await removeLegacyMockFixtures()
        }
        isPaired = PairingKeyStore.isPaired(machineId: machine.id)
        if !isPaired && !(transport is MockTransport) {
            // A locked/unavailable Keychain and an explicitly revoked pairing both
            // report no usable key here. Neither is proof that cached conversations
            // or drafts may be destroyed. Keep the disk cache intact; only hide its
            // contents in this unpaired UI lifecycle. Re-pairing an actual different
            // machine still follows the explicit cache reset in savePairing().
            DiagnosticsLog.shared.record("pairing_key_unavailable_cache_preserved", level: "WARN")
            runtimes.removeAll()
            instances.removeAll()
            sessions.removeAll()
            focusedCLISessionId = nil
            messagesBySession.removeAll()
            cliSendRecords.removeAll()
            webProjects.removeAll()
            projectConversationsByAlias.removeAll()
            projectNextCursorByAlias.removeAll()
            projectHasMoreByAlias.removeAll()
            webProjectsSnapshotState = nil
            projectConversationSnapshotStateByAlias.removeAll()
            projectConversationLoadingByAlias.removeAll()
            liveRunStatusBySession.removeAll()
            liveRunActivityAtBySession.removeAll()
            terminalWebRuns.removeAll()
            webProjectsSnapshotId = nil
            projectConversationSnapshotIds.removeAll()
            lastWebProjectsRefreshAt = nil
            hasLoadedWebProjects = false
            attachmentTransferBySession.removeAll()
            hasMoreBySession.removeAll()
            cliHistoryPaging.removeAll()
            webOlderPageNeedsExplicitRetry.removeAll()
            machine.state = .offline
            connectionPhase = .pairingExpired
            errors["connection"] = "Not paired — scan the Windows pairing code to load your real runtimes and ChatGPT Projects."
            return false
        }
        let activeTransport = transport
        installEventConsumer()
        installHealthConsumer()
        machine.state = .connecting
        connectionPhase = .relayConnecting
        DiagnosticsLog.shared.record("connection_start")
        do {
            pairingProgress?(.connectingRemoteAI)
            try await activeTransport.connect()
            guard !Task.isCancelled, generation == lifecycleGeneration, !isSuspended, transport === activeTransport else {
                await activeTransport.disconnect()
                return authenticatedRoundTrip
            }
            connectionPhase = .relayConnected

            // Relay connectivity alone is not enough to call the PC online. Require one
            // authenticated encrypted command to round-trip through the Windows Agent.
            connectionPhase = .authenticating
            let agentStatus = try await activeTransport.agentStatusSnapshot(machineId: machine.id)
            authenticatedRoundTrip = true
            guard !Task.isCancelled,
                  generation == lifecycleGeneration,
                  !isSuspended,
                  transport === activeTransport else {
                await activeTransport.disconnect()
                return authenticatedRoundTrip
            }
            let authenticatedSequence = agentStatus.latestSequence
            applyAgentStatusSnapshot(agentStatus)
            // This authenticated encrypted round-trip is the durable proof that the
            // newly paired key works. UI/health state may legitimately change a moment
            // later during a Relay or Agent reconnect, but that must not retroactively
            // turn a successful pairing into PAIR_CONNECTED_BUT_OFFLINE.
            machine.state = .online
            errors["connection"] = nil
            endTransientConnectionPresentation()
            DiagnosticsLog.shared.record("connection_online", fields: ["sequence": String(authenticatedSequence)])
            scheduleWebTabsRefreshAfterConnectivityRecovery(reason: "initial-online")
            startConnectionMonitor()
            scheduleWebProjectsRefreshAfterConnectivityRecovery(reason: "initial-online")

            // Metadata is deliberately downstream of the online transition. A slow or
            // failed catalog refresh must never leave the UI stuck in Connecting.
            pairingProgress?(.loadingRuntimes)
            connectionPhase = .loadingRuntimes
            await recoverDelta(freshLatestSequence: authenticatedSequence)
            guard !Task.isCancelled, generation == lifecycleGeneration, !isSuspended else { return authenticatedRoundTrip }
            await refreshMetadata()
            guard !Task.isCancelled, generation == lifecycleGeneration, !isSuspended else { return authenticatedRoundTrip }
            if machine.state == .online { connectionPhase = .online }
            return authenticatedRoundTrip
        } catch {
            guard !Task.isCancelled, generation == lifecycleGeneration, !isSuspended else { return authenticatedRoundTrip }
            applyConnectionFailure(error)
            if (error as? TransportError) != .pairingRequired { startConnectionMonitor() }
            return authenticatedRoundTrip
        }
    }

    @discardableResult
    func suspend() async -> Bool {
        guard !isSuspended else { return suspensionPersistenceSucceeded ?? false }
        wasOnlineBeforeBackground = machine.state == .online
        isSuspended = true
        suspensionPersistenceSucceeded = nil
        lifecycleGeneration &+= 1
        let suspensionGeneration = lifecycleGeneration
        restartAfterStart = false
        let monitorTask = stopConnectionMonitor()
        let pendingEventTask = eventTask
        pendingEventTask?.cancel()
        eventTask = nil
        healthTask?.cancel()
        healthTask = nil
        cancelRuntimeRefreshes()
        await pendingEventTask?.value
        cancelRuntimeRefreshes()
        let metadataPersisted = await waitForPendingMetadataPersistence()
        let cliSendRecordsPersisted = await cliSendRecordPersistenceTask?.value ?? true
        let persistenceSucceeded = metadataPersisted && cliSendRecordsPersisted
        suspensionPersistenceSucceeded = persistenceSucceeded
        if !persistenceSucceeded {
            DiagnosticsLog.shared.record("connection_suspend_persistence_failed", fields: [
                "metadata": String(metadataPersisted),
                "cliSendRecords": String(cliSendRecordsPersisted)
            ], level: "ERROR")
        }
        for commandId in dispatchedCLISends.values where commandStates[commandId] == .executing {
            commandStates[commandId] = .unknown
        }
        invalidateCLIWorkbench()
        endTransientConnectionPresentation()
        flushAllStreaming()
        await transport.disconnect()
        await monitorTask?.value
        guard lifecycleGeneration == suspensionGeneration else { return false }
        machine.state = .offline
        connectionPhase = .idle
        DiagnosticsLog.shared.record("connection_suspended")
        return persistenceSucceeded
    }

    func resumeFromForeground() async {
        // No preceding background: do not tear down a healthy cold-launch socket.
        guard isSuspended else { return }
        suspensionPersistenceSucceeded = nil
        isSuspended = false
        if wasOnlineBeforeBackground {
            deferTransientConnectionPresentation(graceNanoseconds: Self.foregroundPresentationGraceNanoseconds)
        }
        wasOnlineBeforeBackground = false
        // Pairing owns a separate relay websocket. Foreground callbacks must not
        // reopen the normal transport with the same stable deviceId while that
        // websocket is waiting for PAIR_CHALLENGE / PAIR_ACCEPT.
        guard !pairingInProgress else { return }
        lifecycleGeneration &+= 1
        let resumeGeneration = lifecycleGeneration
        machine.state = .connecting
        connectionPhase = .reconnecting
        let monitorTask = connectionMonitorTask
        await monitorTask?.value
        guard lifecycleGeneration == resumeGeneration, !isSuspended else { return }
        await transport.disconnect()
        guard lifecycleGeneration == resumeGeneration, !isSuspended else { return }
        if startInProgress {
            restartAfterStart = true
            return
        }
        await start()
    }

    func refreshAntigravityProjects() async {
        guard machine.state == .online, !isSuspended else { return }
        let generation = lifecycleGeneration
        do {
            let projects = try await transport.listAntigravityProjects(machineId: machine.id)
            guard generation == lifecycleGeneration, !isSuspended, machine.state == .online else { return }
            antigravityProjects = projects
            hasLoadedAntigravityProjects = true
            errors["antigravity.projects"] = nil
        } catch {
            if generation == lifecycleGeneration, !isSuspended {
                errors["antigravity.projects"] = error.localizedDescription
            }
        }
    }

    func refreshOpenWebTabs() async {
        guard machine.state == .online, !isSuspended else {
            webTabsRefreshNeedsConnectivityRetry = true
            // A visible refresh control must not silently leave a stale spinner
            // when the phone is offline or the app's transport is suspended.
            openWebTabsInventoryUnverified = true
            errors["web.tabs"] = machine.state != .online
                ? "Windows Agent 未连接，当前 Chrome 标签数无法确认。请在连接恢复后更新列表。"
                : "手机连接已暂停，当前 Chrome 标签数无法确认。请恢复应用连接后更新列表。"
            DiagnosticsLog.shared.record("web_tabs_request_skipped", fields: [
                "machineState": String(describing: machine.state),
                "suspended": String(isSuspended),
            ], level: "WARN")
            return
        }
        let generation = lifecycleGeneration
        let commandId = UUID()
        DiagnosticsLog.shared.record("web_tabs_request_begin", fields: ["commandId": commandId.uuidString])
        do {
            let tabs = try await transport.listOpenWebTabs(machineId: machine.id, commandId: commandId)
            guard generation == lifecycleGeneration, machine.state == .online, !isSuspended else { return }
            // Only an authoritative Chrome inventory may establish disappearance.
            // A network/bridge error never means a tab was closed.
            if hasLoadedOpenWebTabs {
                let currentIDs = Set(tabs.map(\.id))
                for old in openWebTabs where !currentIDs.contains(old.id) {
                    let intentional = explicitlyClosedWebTabIDs.remove(old.id) != nil
                    let text = intentional
                        ? "已关闭：\(old.title)（只关闭网页，未删除历史）"
                        : "标签页已消失：\(old.title)；未收到本手机关闭确认，可能在电脑端关闭或被自动回收"
                    recentWebTabNotices.insert(text, at: 0)
                }
                recentWebTabNotices = Array(recentWebTabNotices.prefix(5))
            }
            openWebTabs = tabs
            hasLoadedOpenWebTabs = true
            openWebTabsInventoryUnverified = false
            openWebTabsLastVerifiedAt = Date()
            webTabsRefreshNeedsConnectivityRetry = false
            errors["web.tabs"] = nil
            DiagnosticsLog.shared.record("web_tabs_request_verified", fields: ["commandId": commandId.uuidString, "count": String(tabs.count)])
        } catch {
            if generation == lifecycleGeneration, !isSuspended {
                // Keep the last verified inventory, but do not present its counts as current.
                openWebTabsInventoryUnverified = true
                errors["web.tabs"] = error.localizedDescription
                if let transportError = error as? TransportError {
                    switch transportError {
                    case .offline, .disconnected, .timeout:
                        webTabsRefreshNeedsConnectivityRetry = true
                    default:
                        break
                    }
                }
                DiagnosticsLog.shared.record("web_tabs_request_failed", fields: Self.diagnosticFields(for: error, adding: ["commandId": commandId.uuidString]), level: "WARN")
            }
        }
    }

    func enterOpenWebTab(_ tab: OpenWebTab) async -> OpenWebTabDestination? {
        guard machine.state == .online, !isSuspended else {
            errors["web.tabs"] = "Windows 未连接，无法打开当前 Chrome 网页。"
            return nil
        }
        let generation = lifecycleGeneration
        let activeTransport = transport
        let activeMachineId = machine.id
        do {
            let entered = try await activeTransport.enterOpenWebTab(machineId: activeMachineId, tab: tab)
            guard generation == lifecycleGeneration, transport === activeTransport,
                  machine.id == activeMachineId, machine.state == .online, !isSuspended else { return nil }
            errors["web.tabs"] = nil
            if let conversation = entered.conversation {
                // For a previously known durable Project Chat, compare the
                // returned BrowserHost registration against its established
                // membership before reusing a cached SessionDescriptor.
                // A stale root/foreign-tab registration must not become proof
                // of successful reconnect in the phone UI.
                if let prior = sessions.first(where: { $0.id == conversation.localConversationId }),
                   let establishedAlias = webConversationAlias(from: prior.canonicalUrl),
                   UUID(uuidString: establishedAlias) != nil {
                    // Both nil Projects are valid for an existing root /c/UUID
                    // Chat. A foreign Project must still be rejected.
                    guard sameWebProjectAlias(conversation.projectAlias, prior.projectAlias),
                          let returnedAlias = webConversationAlias(from: conversation.canonicalUrl),
                          returnedAlias.lowercased() == establishedAlias.lowercased() else {
                        errors["web.tabs"] = "当前标签无法证实属于原 Chat 和 Project；未重新绑定或读取其他 Chat。"
                        return nil
                    }
                }
                // Enter returns a verified existing provider identity, not a
                // new chat. Keep the live Agent status when already available.
                let session = sessions.first(where: { $0.id == conversation.localConversationId })
                    ?? conversation.session
                if !sessions.contains(where: { $0.id == session.id }) {
                    sessions.insert(session, at: 0)
                    await persistMetadata()
                }
                return .chat(session)
            }
            if let project = entered.project {
                return .project(project)
            }
            errors["web.tabs"] = "Chrome 已响应，但没有返回可打开的 Chat 或 Project。"
        } catch {
            if generation == lifecycleGeneration, !isSuspended {
                errors["web.tabs"] = "打开当前网页失败：\(error.localizedDescription)"
                DiagnosticsLog.shared.record("web_tab_enter_failed",
                    fields: Self.diagnosticFields(for: error, adding: ["tabId": String(tab.tabId)]),
                    level: "WARN")
            }
        }
        return nil
    }

    func inspectOpenWebTab(_ tab: OpenWebTab) async {
        // A former same-tab diagnosis must not be shown as the result of a
        // new failed or offline inspection. Preserve no false Ready outcome.
        webTabDiagnosesById.removeValue(forKey: tab.id)
        guard machine.state == .online, !isSuspended else {
            errors["web.tabs"] = "Windows 未连接，无法验证 Chrome 网页是否正常。"
            return
        }
        do {
            let diagnosis = try await transport.inspectOpenWebTab(machineId: machine.id, tab: tab)
            webTabDiagnosesById[tab.id] = diagnosis
            errors["web.tabs"] = nil
        } catch {
            // This is a failed status check, not proof of a failed page load.
            errors["web.tabs"] = "网页状态无法确认：\(error.localizedDescription)"
        }
    }

    // Opening a Chat may passively read an already-bound exact tab, but must
    // never create or navigate Chrome tabs just to fill older history. A
    // user-requested reopen is a separate explicit, guarded operation.
    func recoverArchivedWebHistoryOnVisibleOpen(_ sessionId: String) async {
        guard machine.state == .online, !isSuspended,
              routeForSession(sessionId)?.runtimeId == "runtime.web",
              let session = sessions.first(where: { $0.id == sessionId }),
              let canonical = session.canonicalUrl,
              let url = URL(string: canonical),
              url.scheme == "https", url.host == "chatgpt.com",
              let projectAlias = session.projectAlias,
              let providerAlias = webConversationAlias(from: canonical),
              UUID(uuidString: providerAlias) != nil else { return }
        let path = url.path.split(separator: "/").map(String.init)
        guard path.count == 4, path[0] == "g", path[2] == "c",
              sameWebProjectAlias(path[1], projectAlias),
              path[3].lowercased() == providerAlias.lowercased() else { return }
        // A cached User-only transcript or an unanswered old User is *not*
        // complete history: the missing Assistant is the exact reported bug.
        // Do not reopen a healthy complete pair or an actively generating Chat.
        let transcript = messagesBySession[sessionId, default: []]
            .filter { $0.role == .user || $0.role == .assistant }
        let needsOriginalHistory = transcript.isEmpty
            || !transcript.contains(where: { $0.role == .assistant })
            || transcript.last?.role == .user
            || zip(transcript, transcript.dropFirst()).contains {
                $0.0.role == .user && $0.1.role == .user
            }
        guard needsOriginalHistory, !Task.isCancelled,
              !sessionSendsInFlight.contains(sessionId),
              !reopeningWebConversations.contains(sessionId) else { return }
        // A reopened archived Chat can be stuck on a stale phone-side Running
        // snapshot. Do not treat that as a new live generation, but require a
        // fresh authoritative idle status from the exact Windows session before
        // attempting a page recovery. A real Busy/Waiting run remains untouched.
        if session.state == .busy || session.state == .waiting
            || liveRunStatusBySession[sessionId] != nil {
            guard let fresh = await refreshVisibleSessionStatus(sessionId, rejectEvidencePoorIdle: true),
                  fresh.state == .idle else { return }
        }
        // Passive inspection is safe to repeat on a later explicit Chat open:
        // a one-time reopen latch would permanently block recovery after the
        // user later restores the exact Provider tab.
        guard !Task.isCancelled, machine.state == .online, !isSuspended,
              !sessionSendsInFlight.contains(sessionId) else { return }

        let generation = lifecycleGeneration
        await refreshOpenWebTabs()
        guard !Task.isCancelled, generation == lifecycleGeneration,
              machine.state == .online, !isSuspended else { return }
        // A failed tab inventory is not authority to navigate any page, but
        // it must not prevent a separate authenticated no-tab Provider GET.
        // The Windows endpoint still verifies the durable user UUID/body.
        let providerTabs = openWebTabsInventoryUnverified ? [] : openWebTabs.filter {
            webConversationAlias(from: $0.canonicalUrl)?.lowercased()
                == providerAlias.lowercased()
        }
        if providerTabs.count == 1,
           let tab = providerTabs.first,
           tab.isChat, tab.sessionId == sessionId,
           let observed = URL(string: tab.canonicalUrl),
           observed.scheme == "https", observed.host == "chatgpt.com" {
            let observedParts = observed.path.split(separator: "/").map(String.init)
            if observedParts.count == 4, observedParts[0] == "g",
               observedParts[2] == "c",
               sameWebProjectAlias(observedParts[1], projectAlias),
               observedParts[3].lowercased() == providerAlias.lowercased() {
                // A reappearing original Chat is verified without any user
                // tap, tab allocation, navigation, Stop or message send.
                // Only a successful strict Provider read, NOT a cache page or
                // WEB_PAGE_REGISTERED metadata, can discharge a tabClosed fault.
                let originalFaultAt = webChatBindingFaultAtBySession[sessionId]
                let strictReadStartedAt = Date()
                await loadSession(sessionId, preferCache: false)
                guard !Task.isCancelled, generation == lifecycleGeneration,
                      machine.state == .online, !isSuspended,
                      let readAt = visibleSessionHistorySyncAt[sessionId],
                      readAt >= strictReadStartedAt,
                      webChatBindingFaultAtBySession[sessionId] == originalFaultAt else {
                    webChatRecoveryNotesBySession[sessionId] =
                        "原 Chat 新标签已发现，但 Provider 来源核验尚未通过；缓存保留，等待下次自动同步。"
                    return
                }
                // An existing tab can move to another Chat during the awaited
                // read. Check the exact tab/session/UUID again before clearing
                // a detached marker or reading older pages.
                await refreshOpenWebTabs()
                guard !Task.isCancelled, generation == lifecycleGeneration,
                      machine.state == .online, !isSuspended,
                      !openWebTabsInventoryUnverified,
                      openWebTabs.filter({ $0.sessionId == sessionId && $0.isChat
                          && $0.tabId == tab.tabId
                          && webConversationAlias(from: $0.canonicalUrl)?.lowercased()
                              == providerAlias.lowercased() }).count == 1,
                      webChatBindingFaultAtBySession[sessionId] == originalFaultAt else { return }
                if webBindingDetachedSessions.contains(sessionId) {
                    webBindingDetachedSessions.remove(sessionId)
                    webChatBindingFaultAtBySession.removeValue(forKey: sessionId)
                    try? await cache.remove(key: Self.webBindingFaultKey(sessionId))
                }
                webOlderPageNeedsExplicitRetry.remove(sessionId)
                if !messagesBySession[sessionId, default: []].isEmpty {
                    hasMoreBySession[sessionId] = true
                }
                webChatRecoveryNotesBySession[sessionId] =
                    "已自动核验原 Chat 并同步正文；历史起点仍待 Provider 分页证明。"
                // At most one certified older-page read after the exact
                // source has independently passed strict Provider validation.
                guard !Task.isCancelled, generation == lifecycleGeneration,
                      machine.state == .online, !isSuspended,
                      !webOlderPageNeedsExplicitRetry.contains(sessionId),
                      hasMoreBySession[sessionId] == true,
                      !olderMessageLoads.contains(sessionId),
                      !sessionSendsInFlight.contains(sessionId),
                      let fresh = await refreshVisibleSessionStatus(sessionId, rejectEvidencePoorIdle: true),
                      fresh.state == .idle else { return }
                let previouslyKnownMessageIDs = Set(messagesBySession[sessionId, default: []].map(\.id))
                await loadOlder(sessionId)
                guard !Task.isCancelled, generation == lifecycleGeneration,
                      machine.state == .online, !isSuspended else { return }
                let newHistoryRows = messagesBySession[sessionId, default: []].filter {
                    !previouslyKnownMessageIDs.contains($0.id)
                        && ($0.role == .user || $0.role == .assistant)
                }.count
                if newHistoryRows > 0 {
                    webChatRecoveryNotesBySession[sessionId] =
                        "已从原 Chat 自动补入较早消息 \(newHistoryRows) 条；全历史仍须核实 Provider 起点。"
                }
                return
            }
        }
        guard providerTabs.isEmpty else {
            webChatRecoveryNotesBySession[sessionId] =
                "原 Chat 网页已存在但身份未核实；没有另开标签或合并历史。"
            return
        }
        // No matching Chrome tab is ordinary usage, not a request to open one.
        // The Windows extension can independently verify the exact durable
        // Provider UUID and user-body anchor in a read-only background GET.
        // This is a strict source read, never a cached 3U1A success.
        webBindingDetachedSessions.insert(sessionId)
        let beforeMessageIDs = Set(messagesBySession[sessionId, default: []].map(\.id))
        // A parallel initial/cache history request must finish before this
        // strict one; otherwise sessionLoads silently coalesces it into the
        // weaker cache request and the automatic recovery never runs.
        for _ in 0..<8 {
            if !sessionLoads.contains(sessionId) { break }
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, generation == lifecycleGeneration,
                  machine.state == .online, !isSuspended else { return }
        }
        guard !sessionLoads.contains(sessionId) else {
            webChatRecoveryNotesBySession[sessionId] =
                "本 Chat 正在读取缓存，后台认证历史读取尚未开始；保留现有正文等待自动同步。"
            return
        }
        let readStartedAt = Date()
        await loadSession(sessionId, preferCache: false)
        guard !Task.isCancelled, generation == lifecycleGeneration,
              machine.state == .online, !isSuspended else { return }
        let newRows = messagesBySession[sessionId, default: []].filter {
            !beforeMessageIDs.contains($0.id) && ($0.role == .user || $0.role == .assistant)
        }.count
        if let verifiedAt = visibleSessionHistorySyncAt[sessionId],
           verifiedAt >= readStartedAt {
            // Only this exact authenticated strict read may request a single
            // versioned older-page proof while the original tab remains shut.
            // The Windows adapter independently proves oldest Provider page.
            webOlderPageNeedsExplicitRetry.remove(sessionId)
            hasMoreBySession[sessionId] = !messagesBySession[sessionId, default: []].isEmpty
            if hasMoreBySession[sessionId] == true,
               sessions.first(where: { $0.id == sessionId })?.state == .idle,
               !olderMessageLoads.contains(sessionId),
               !sessionSendsInFlight.contains(sessionId) {
                await loadOlder(sessionId, authenticatedDetachedRead: true)
                guard !Task.isCancelled, generation == lifecycleGeneration,
                      machine.state == .online, !isSuspended else { return }
            }
            if hasMoreBySession[sessionId] == false
                && !webOlderPageNeedsExplicitRetry.contains(sessionId) {
                webChatRecoveryNotesBySession[sessionId] =
                    "已认证核验原 Chat 全历史起点，补入 \(newRows) 条正文；网页标签状态仍独立待核验。"
            } else if webOlderPageNeedsExplicitRetry.contains(sessionId) {
                // Keep the precise failed oldest-page reason set by loadOlder.
            } else {
                webChatRecoveryNotesBySession[sessionId] = newRows > 0
                    ? "无需打开 Chrome 标签：已从认证的原 Chat 来源补入 \(newRows) 条正文；最早历史页仍待核验。"
                    : "已认证核对原 Chat 正文，暂无新增；最早历史页仍待核验。"
            }
        } else if webChatRecoveryNotesBySession[sessionId] == nil {
            webChatRecoveryNotesBySession[sessionId] =
                "原 Chat 当前没有打开标签，认证后台历史来源尚未连通；旧正文已保留，下次打开将继续核验。"
        }
    }

    func reopenClosedWebConversation(sessionId: String) async {
        guard machine.state == .online, !isSuspended else {
            errors[sessionId] = "Windows 未连接，不能重新打开原 Chat；本地历史已保留。"
            return
        }
        // A slow Chrome startup must not turn repeated taps into new tab allocations.
        guard reopeningWebConversations.insert(sessionId).inserted else { return }
        defer { reopeningWebConversations.remove(sessionId) }
        let generation = lifecycleGeneration
        let activeTransport = transport
        let activeMachineId = machine.id
        webChatRecoveryNotesBySession[sessionId] = "正在按原会话身份重新打开网页，不会创建新 Chat…"
        do {
            // resumeSession is an explicit, identity-scoped open command. Never
            // substitute a title, Project home, or the active Chrome tab.
            try await activeTransport.reopenVerifiedWebConversation(machineId: activeMachineId, sessionId: sessionId)
            guard generation == lifecycleGeneration, transport === activeTransport,
                  machine.id == activeMachineId, machine.state == .online, !isSuspended else { return }
            await refreshOpenWebTabs()
            guard generation == lifecycleGeneration, transport === activeTransport,
                  machine.id == activeMachineId, machine.state == .online, !isSuspended else { return }
            let matches = openWebTabsInventoryUnverified ? [] :
                openWebTabs.filter { $0.sessionId == sessionId && $0.isChat }
            guard matches.count == 1, let tab = matches.first else {
                webChatRecoveryNotesBySession[sessionId] = "网页打开请求已返回，但原 Chat 标签身份尚未核实；历史保留，未再次重开。"
                recordWebChatRecoveryFailure(sessionId: sessionId,
                    message: "无法确认原 Chat 已在 Chrome 打开；请先检查标签，再决定是否再次操作。")
                return
            }
            // A returned inventory binding is not proof that the renderer is ready.
            // Forget any earlier diagnosis so a failed fresh probe cannot look successful.
            webTabDiagnosesById.removeValue(forKey: tab.id)
            await inspectOpenWebTab(tab)
            guard generation == lifecycleGeneration, !isSuspended else { return }
            if let diagnosis = webTabDiagnosesById[tab.id],
               ["ready", "generating", "retry-visible"].contains(diagnosis.state) {
                webChatRecoveryNotesBySession[sessionId] = "已验证原 Chat 的网页身份与状态，正在同步消息。"
                errors[sessionId] = nil
                await synchronizeVisibleSession(sessionId, force: true)
                // The old Windows Agent could acknowledge an empty history page.
                // Only this explicit, verified same-Chat reopen gets up to three
                // further passive reads, without any additional resume/navigation.
                guard generation == lifecycleGeneration, transport === activeTransport,
                      machine.id == activeMachineId, machine.state == .online, !isSuspended else { return }
                let hasTranscript = messagesBySession[sessionId, default: []].contains {
                    $0.role == .user || $0.role == .assistant
                }
                if !hasTranscript {
                    verifiedReopenEmptyWebHistorySessions.insert(sessionId)
                    sparseWebHistoryRetryAt[sessionId] = Date()
                    sparseWebHistoryRetryCounts[sessionId] = 0
                    webChatRecoveryNotesBySession[sessionId] = Self.waitingForWebTranscriptNote
                }
            } else {
                webChatRecoveryNotesBySession[sessionId] = "已找到原 Chat 标签，但网页仍未就绪；不会刷新或操作其他 Chat。"
            }
        } catch {
            guard generation == lifecycleGeneration, !isSuspended else { return }
            recordWebChatRecoveryFailure(sessionId: sessionId,
                message: "重新打开原 Chat 未确认：\(error.localizedDescription)")
            webChatRecoveryNotesBySession[sessionId] = "当前操作未确认，保留历史；不会自动再次打开或发送消息。"
        }
    }

    func manageOpenWebTab(_ tab: OpenWebTab, operation: String) async {
        guard machine.state == .online, !isSuspended, ["close", "reload", "hardReload", "reopen"].contains(operation) else { return }
        guard managingWebTabIds.insert(tab.id).inserted else { return }
        defer { managingWebTabIds.remove(tab.id) }
        guard !tab.busy else {
            errors["web.tabs"] = "该 Chat 正在生成回复，不能关闭或刷新。"
            return
        }
        do {
            webTabDiagnosesById.removeValue(forKey: tab.id)
            webTabActionNotesById[tab.id] = "正在执行操作，等待 Chrome 确认…"
            try await transport.manageOpenWebTab(machineId: machine.id, tab: tab, operation: operation)
            if operation == "close" {
                explicitlyClosedWebTabIDs.insert(tab.id)
                webTabActionNotesById[tab.id] = "Chrome 已接受关闭请求"
            } else {
                webTabActionNotesById[tab.id] = "Chrome 已接受页面操作；尚未验证加载完成"
            }
            await refreshOpenWebTabs()
            if operation != "close" {
                // A browser navigation acknowledgement is NOT health proof.
                // Check only the selected page after a short settle period.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                await inspectOpenWebTab(tab)
            }
        } catch {
            errors["web.tabs"] = "网页操作未确认：\(error.localizedDescription)"
            webTabActionNotesById[tab.id] = "操作未确认；不能判定页面已经刷新或关闭"
            // Do not remove a tab from the UI on an unconfirmed browser action.
        }
    }

    // Report the actual post-pagination canonical transcript, never stale
    // counts captured before the authenticated detached older-page read.
    // Restrict the summary to the exact requested Chat even if a caller
    // accidentally supplies a mixed replay collection.
    static func detachedWebResyncCounts(
        sessionId: String, priorIDs: Set<String>, rows: [ChatMessage]
    ) -> (added: Int, user: Int, assistant: Int) {
        let turns = rows.filter {
            $0.sessionId == sessionId && ($0.role == .user || $0.role == .assistant)
        }
        return (
            added: turns.filter { !priorIDs.contains($0.id) }.count,
            user: turns.filter { $0.role == .user }.count,
            assistant: turns.filter { $0.role == .assistant }.count
        )
    }

    // Store the phone-side *observation* time together with the exact failure
    // text. A later unrelated error must not inherit an earlier UTC timestamp.
    private func recordWebChatRecoveryFailure(sessionId: String, message: String) {
        errors[sessionId] = message
        webChatRecoveryFailureObservedBySession[sessionId] = .init(message: message, observedAt: Date())
    }

    // End a stale manual-read spinner only if the original pending notice remains.
    // Never overwrite a newer same-Chat source diagnosis.
    private static let pendingWebChatResyncNote = "正在重新读取此 Chat 的最近历史，不会刷新或停止电脑网页。"
    private func finishInterruptedWebChatResyncIfPending(_ sessionId: String) {
        guard webChatRecoveryNotesBySession[sessionId] == Self.pendingWebChatResyncNote else { return }
        webChatRecoveryNotesBySession[sessionId] = "连接状态发生变化，本次历史同步未完成；原消息已保留。"
    }

    // Chat-level recovery never infers a target from the current Chrome window.
    // A fresh, unique tab/session binding is required before any navigation.
    func recoverWebChat(_ sessionId: String, operation: String) async {
        webChatRecoveryFailureObservedBySession.removeValue(forKey: sessionId)
        guard machine.state == .online, !isSuspended else {
            recordWebChatRecoveryFailure(sessionId: sessionId,
                message: "Windows 未连接，无法完成网页恢复；已保留本地历史。")
            return
        }
        if operation == "resync" {
            // A user-triggered resync must attempt a real history page read.
            // The periodic reconciler can return without reading while delta
            // recovery or another session load is in progress.
            let generation = lifecycleGeneration
            let activeTransport = transport
            let activeMachineId = machine.id
            webChatRecoveryNotesBySession[sessionId] = Self.pendingWebChatResyncNote
            await recoverDelta()
            guard generation == lifecycleGeneration, transport === activeTransport,
                  machine.id == activeMachineId, machine.state == .online, !isSuspended else {
                finishInterruptedWebChatResyncIfPending(sessionId)
                return
            }
            for _ in 0..<8 {
                if !sessionLoads.contains(sessionId) { break }
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard generation == lifecycleGeneration, transport === activeTransport,
                      machine.id == activeMachineId, machine.state == .online, !isSuspended else {
                    finishInterruptedWebChatResyncIfPending(sessionId)
                    return
                }
            }
            guard !sessionLoads.contains(sessionId) else {
                webChatRecoveryNotesBySession[sessionId] = "本 Chat 已有历史读取任务正在执行；尚未确认同步完成。"
                return
            }
            // Explicit resync re-arms one safe older-page attempt after the
            // current-document/Project guard has a chance to recover. This
            // still uses the guarded older-page read below without navigation.
            webOlderPageNeedsExplicitRetry.remove(sessionId)
            let priorIds = Set(messagesBySession[sessionId, default: []].map(\.id))
            let readStartedAt = Date()
            // A strict exact-Chat Provider read is allowed even when its
            // Chrome tab has closed. The source must authenticate the cached
            // User UUID/body and reconcile without creating any browser tab.
            await loadSession(sessionId, preferCache: false)
            guard generation == lifecycleGeneration, transport === activeTransport,
                  machine.id == activeMachineId, machine.state == .online, !isSuspended else {
                finishInterruptedWebChatResyncIfPending(sessionId)
                return
            }
            // A failed recent read cannot be hidden by an older-page attempt or
            // by role counts left over from an earlier successful cache read.
            guard let readAt = visibleSessionHistorySyncAt[sessionId], readAt >= readStartedAt else {
                // Delta recovery may finish without a fresh Provider/history page.
                // Leaving the earlier '正在读取' notice here would misreport progress.
                let failure = errors[sessionId]
                    ?? "本次未收到此 Chat 的新历史读取确认；旧消息已保留，不能判定同步完成。"
                recordWebChatRecoveryFailure(sessionId: sessionId, message: failure)
                webChatRecoveryNotesBySession[sessionId] = "重新同步未完成：\(failure)"
                return
            }
            let remoteRoles = visibleSessionLastRemoteHistoryRoles[sessionId]
            let fetchedUser = remoteRoles?.user ?? 0
            let fetchedAssistant = remoteRoles?.assistant ?? 0
            let providerWarning = webProviderIssuesBySession[sessionId].map {
                " · 当前网页异常 [\($0.code)]：\($0.message)"
            } ?? ""
            // Manual resync means more than re-reading the same short local
            // recent window. Ask for AT MOST one older page, only for an idle,
            // still-bound Web Chat with a real cached cursor. Windows must
            // independently authorize Project/Session/current-document/User
            // UUID before reading Provider content; this never opens Chrome,
            // sends a message, stops a generation or retries a delivery.
            if webBindingDetachedSessions.contains(sessionId) {
                if !messagesBySession[sessionId, default: []].isEmpty,
                   sessions.first(where: { $0.id == sessionId })?.state == .idle,
                   !olderMessageLoads.contains(sessionId),
                   !sessionSendsInFlight.contains(sessionId) {
                    hasMoreBySession[sessionId] = true
                    // Only after the strict read above succeeded; still no
                    // Chrome tab actions. A failed Provider archive response
                    // cannot certify completion or erase the cached transcript.
                    await loadOlder(sessionId, authenticatedDetachedRead: true)
                    guard generation == lifecycleGeneration, transport === activeTransport,
                          machine.id == activeMachineId, machine.state == .online, !isSuspended else {
                        finishInterruptedWebChatResyncIfPending(sessionId)
                        return
                    }
                }
                let counts = Self.detachedWebResyncCounts(
                    sessionId: sessionId, priorIDs: priorIds,
                    rows: messagesBySession[sessionId, default: []]
                )
                if hasMoreBySession[sessionId] == false
                    && !webOlderPageNeedsExplicitRetry.contains(sessionId) {
                    webChatRecoveryNotesBySession[sessionId] =
                        "原 Chat 无需固定标签：已认证核对最早历史页，本次补入 \(counts.added) 条；当前缓存 User \(counts.user) 条、Assistant \(counts.assistant) 条。网页异常状态另行核验。"
                } else if !webOlderPageNeedsExplicitRetry.contains(sessionId) {
                    webChatRecoveryNotesBySession[sessionId] =
                        "原 Chat 后台正文同步本次补入 \(counts.added) 条；当前缓存 User \(counts.user) 条、Assistant \(counts.assistant) 条；最早页仍待核验。"
                }
                return
            }
            var verifiedOlderNewRows = 0
            if routeForSession(sessionId)?.runtimeId == "runtime.web",
               hasMoreBySession[sessionId] == true,
               sessions.first(where: { $0.id == sessionId })?.state == .idle,
               !sessionSendsInFlight.contains(sessionId),
               !olderMessageLoads.contains(sessionId) {
                let earlierIds = Set(messagesBySession[sessionId, default: []].map(\.id))
                await loadOlder(sessionId)
                guard generation == lifecycleGeneration, transport === activeTransport,
                      machine.id == activeMachineId, machine.state == .online, !isSuspended else {
                    finishInterruptedWebChatResyncIfPending(sessionId)
                    return
                }
                verifiedOlderNewRows = messagesBySession[sessionId, default: []].filter {
                    !earlierIds.contains($0.id) && ($0.role == .user || $0.role == .assistant)
                }.count
                if webChatRecoveryNotesBySession[sessionId]?.hasPrefix("旧历史") == true {
                    // Preserve exact failed/empty Provider source diagnosis.
                    if let error = errors[sessionId] {
                        recordWebChatRecoveryFailure(sessionId: sessionId, message: error)
                    }
                    return
                }
            }
            if verifiedOlderNewRows > 0 {
                webChatRecoveryNotesBySession[sessionId] =
                    "本次补入较早消息 \(verifiedOlderNewRows) 条；原 Assistant 全历史是否完整仍待 Provider 起点核验。"
                return
            }
            if let readAt = visibleSessionHistorySyncAt[sessionId], readAt >= readStartedAt,
               fetchedUser + fetchedAssistant > 0 {
                if fetchedAssistant == 0 {
                    webChatRecoveryNotesBySession[sessionId] =
                        "本次仅从电脑端读取到 \(fetchedUser) 条 User 消息，Assistant 回复尚未取回；历史不完整。\(providerWarning)"
                } else {
                    webChatRecoveryNotesBySession[sessionId] =
                        "本次从电脑端读取到 User \(fetchedUser) 条、Assistant \(fetchedAssistant) 条；较早历史是否完整尚未验证。\(providerWarning)"
                }
            } else if let providerIssue = webProviderIssuesBySession[sessionId] {
                // Reuse the existing per-Chat provider status/error channel; a
                // page failure is not proof of a completed/empty transcript.
                webChatRecoveryNotesBySession[sessionId] =
                    "历史未补齐 · 网页异常 [\(providerIssue.code)]：\(providerIssue.message)"
            } else if webChatRecoveryNotesBySession[sessionId] == Self.waitingForWebTranscriptNote {
                // Preserve the existing specific unreadable-source diagnosis.
            } else if let error = errors[sessionId] {
                recordWebChatRecoveryFailure(sessionId: sessionId, message: error)
                webChatRecoveryNotesBySession[sessionId] = "重新同步未完成：\(error)"
            } else {
                webChatRecoveryNotesBySession[sessionId] =
                    "本次未取得可验证的历史正文；保留本地消息，等待电脑端原 Chat 可读取。"
            }
            return
        }
        guard ["inspect", "rebind", "reload", "hardReload"].contains(operation) else { return }
        webChatRecoveryNotesBySession[sessionId] = "正在核验当前 Chat 的 Chrome 标签身份…"
        await refreshOpenWebTabs()
        guard !openWebTabsInventoryUnverified else {
            recordWebChatRecoveryFailure(sessionId: sessionId,
                message: "无法验证当前 Chrome 标签身份，未执行网页操作。")
            return
        }
        let candidates = openWebTabs.filter { $0.sessionId == sessionId && $0.isChat }
        guard candidates.count == 1, let tab = candidates.first else {
            if candidates.isEmpty {
                // A historical Chat need not have an open desktop tab. This is not
                // evidence of a broken identity or a failed message synchronization.
                // Do not guess another tab from its title, Project, or Chrome focus.
                recordWebChatRecoveryFailure(sessionId: sessionId,
                    message: "此 Chat 当前没有已验证的打开标签；历史仍可查看和同步。未操作其他网页，也未自动新建标签。")
            } else {
                recordWebChatRecoveryFailure(sessionId: sessionId,
                    message: "此 Chat 对应多个打开标签，无法安全确定操作目标。未操作任何网页，请先核对电脑端标签。")
            }
            if operation == "inspect", let earlierIssue = webProviderIssuesBySession[sessionId] {
                webChatRecoveryNotesBySession[sessionId] =
                    "当前没有可验证的原 Chat 标签，无法进行新的网页检查；此前本 Chat 报告 [\(earlierIssue.code)]：\(earlierIssue.message)。此错误可能已过期。"
            } else {
                webChatRecoveryNotesBySession[sessionId] = "网页身份尚未验证；不会操作其他 Chat。"
            }
            return
        }
        // Registry sessionId association is necessary but not sufficient while
        // Windows A01 still permits stale root/foreign Project tab ownership.
        // This is a read-only URL consistency fence; BrowserHost must separately
        // authenticate the live document before any Provider body read.
        if let known = sessions.first(where: { $0.id == sessionId }),
           let expectedProject = known.projectAlias,
           let expectedAlias = webConversationAlias(from: known.canonicalUrl),
           UUID(uuidString: expectedAlias) != nil {
            guard let url = URL(string: tab.canonicalUrl),
                  url.scheme == "https", url.host == "chatgpt.com" else {
                recordWebChatRecoveryFailure(sessionId: sessionId,
                    message: "本 Chat 当前标签缺少可验证的 Project 网页身份，未执行网页操作。")
                return
            }
            let path = url.path.split(separator: "/").map(String.init)
            guard path.count == 4, path[0] == "g", path[2] == "c",
                  sameWebProjectAlias(path[1], expectedProject),
                  path[3].lowercased() == expectedAlias.lowercased() else {
                recordWebChatRecoveryFailure(sessionId: sessionId,
                    message: "当前标签的 Project/Chat 路由与本 Chat 不一致；未检查、重新绑定或刷新其他 Chat。")
                webChatRecoveryNotesBySession[sessionId] = errors[sessionId]
                return
            }
        }
        if operation == "rebind" {
            if let destination = await enterOpenWebTab(tab),
               case .chat(let verifiedSession) = destination,
               verifiedSession.id == sessionId,
               let expectedSession = sessions.first(where: { $0.id == sessionId }),
               sameWebProjectAlias(verifiedSession.projectAlias, expectedSession.projectAlias) {
                // Only an explicit, identity-checked existing-tab enter may
                // clear a detached marker. A delayed binding event alone cannot
                // authorize this Chat's older Provider archive.
                webBindingDetachedSessions.remove(sessionId)
                webChatBindingFaultAtBySession.removeValue(forKey: sessionId)
                try? await cache.remove(key: Self.webBindingFaultKey(sessionId))
                webChatRecoveryNotesBySession[sessionId] = "已核验原 Chat 的现有标签绑定；当前文档和旧历史来源仍须独立验证，正在同步历史与执行状态。"
                await synchronizeVisibleSession(sessionId, force: true)
            } else {
                recordWebChatRecoveryFailure(sessionId: sessionId,
                    message: "当前 Chrome 标签无法确认属于这个 Chat，未创建新标签或改变其他会话。")
            }
            return
        }
        if operation == "inspect" {
            await inspectOpenWebTab(tab)
            if let diagnosis = webTabDiagnosesById[tab.tabId],
               diagnosis.tabId == tab.tabId {
                // The explicit status check is bound to this exact known tab.
                // Surface specific source errors (including unverified identity)
                // without treating Unknown as Idle or dropping earlier messages.
                let issueCode = diagnosis.issueCode.map { " [\($0)]" } ?? ""
                let issueText = diagnosis.issueMessage.map { " · \($0)" } ?? ""
                if let proofReason = diagnosis.sourceProofReason {
                    // A ready-looking BrowserHost document may be unable to
                    // authenticate original Provider text (e.g. same-document
                    // replace on Build88). Never tell the phone "ready" alone.
                    // This is an unverified source, not a fabricated live error.
                    recordWebChatRecoveryFailure(sessionId: sessionId,
                        message: "WEB_DOCUMENT_PROOF_UNVERIFIED: \(proofReason)")
                    webChatRecoveryNotesBySession[sessionId] =
                        "网页外观状态：\(diagnosis.state)\(issueCode)\(issueText)；历史来源待核验：\(proofReason)。网页能显示并不代表原 Assistant 正文已同步。"
                } else {
                    if errors[sessionId]?.hasPrefix("WEB_DOCUMENT_PROOF_UNVERIFIED:") == true {
                        errors.removeValue(forKey: sessionId)
                    }
                    webChatRecoveryNotesBySession[sessionId] =
                        "网页状态：\(diagnosis.state)\(issueCode)\(issueText)；当前文档来源证明已验证，完整历史起点仍需独立核验。"
                }
            } else {
                recordWebChatRecoveryFailure(sessionId: sessionId,
                    message: errors["web.tabs"] ?? "当前网页状态无法验证。")
                webChatRecoveryNotesBySession[sessionId] = "本 Chat 网页诊断未完成，不能证明状态正常。"
            }
            return
        }
        guard managingWebTabIds.insert(tab.id).inserted else {
            recordWebChatRecoveryFailure(sessionId: sessionId,
                message: "当前网页已有操作正在执行；请等该操作返回后再处理。")
            return
        }
        defer { managingWebTabIds.remove(tab.id) }
        do {
            webChatRecoveryNotesBySession[sessionId] = "已确认风险，正在刷新所选网页…"
            try await transport.manageOpenWebTab(machineId: machine.id, tab: tab,
                operation: operation, userConfirmedDisruptive: true)
            // Browser navigation acceptance is not proof of page readiness.
            webChatRecoveryNotesBySession[sessionId] = "已发起刷新，正在恢复原会话绑定和历史…"
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await refreshOpenWebTabs()
            await synchronizeVisibleSession(sessionId, force: true)
            if let after = openWebTabs.first(where: { $0.tabId == tab.id && $0.sessionId == sessionId }) {
                await inspectOpenWebTab(after)
                let diagnosis = webTabDiagnosesById[tab.id]
                webChatRecoveryNotesBySession[sessionId] = "已请求同步原 Chat · 网页状态：\(diagnosis?.state ?? "待确认")"
            } else {
                webChatRecoveryNotesBySession[sessionId] = "刷新后尚未验证原会话绑定；历史已保留，请重新检测。"
            }
        } catch {
            recordWebChatRecoveryFailure(sessionId: sessionId,
                message: "当前网页刷新未确认：\(error.localizedDescription)；没有操作其他 Chat。")
            webChatRecoveryNotesBySession[sessionId] = "网页操作未确认；保留本地历史，等待重新检测。"
        }
    }

    private var hasActiveChatGPTWebRun: Bool {
        sessions.contains { $0.instanceId == "web.chatgpt" && ($0.state == .busy || $0.state == .waiting) }
            || liveRunStatusBySession.keys.contains { id in
                sessions.contains { $0.id == id && $0.instanceId == "web.chatgpt" }
            }
    }

    private func resumeDeferredWebProjectsRefreshIfIdle() {
        guard webProjectsRefreshDeferredForActiveChat, !hasActiveChatGPTWebRun,
              machine.state == .online, !isSuspended else { return }
        // Reserve the deferred refresh synchronously. Several terminal/status
        // callbacks can arrive before an asynchronous Task starts; without this
        // reservation they each queue a refresh, and a later cache-first result
        // can regress an already authoritative Project list back to stale.
        // refreshWebProjects(force: false) will restore the deferred flag itself
        // if another Chat begins before the scheduled read executes.
        webProjectsRefreshDeferredForActiveChat = false
        Task { @MainActor [weak self] in
            await self?.refreshWebProjects(force: false)
        }
    }

    func refreshWebProjects(force: Bool = true) async {
        if refreshWebProjectsInFlight {
            refreshWebProjectsQueued = true
            return
        }
        if !force {
            if hasActiveChatGPTWebRun {
                // Yield to the active web page, but never silently forget the
                // requested catalog refresh. A later terminal/session-status
                // transition must recheck the cached Projects.
                webProjectsRefreshDeferredForActiveChat = true
                if webProjectsSnapshotState == .authoritativeLiveDOM {
                    webProjectsSnapshotState = .staleCache
                }
                DiagnosticsLog.shared.record("projects_refresh_deferred_active_chat", fields: ["cachedCount": String(webProjects.count)])
                return
            }
            let wasDeferred = webProjectsRefreshDeferredForActiveChat
            webProjectsRefreshDeferredForActiveChat = false
            if !wasDeferred, let lastWebProjectsRefreshAt,
               Date().timeIntervalSince(lastWebProjectsRefreshAt) < Self.webProjectsAutomaticRefreshMinimumInterval,
               webProjectsSnapshotState == .authoritativeLiveDOM {
                DiagnosticsLog.shared.record("projects_refresh_skipped_fresh", fields: ["cachedCount": String(webProjects.count)])
                return
            }
        }
        refreshWebProjectsInFlight = true
        let refreshStartedAt = Date()
        defer {
            refreshWebProjectsInFlight = false
            if refreshWebProjectsQueued {
                refreshWebProjectsQueued = false
                // Preserve the prior coalescing contract: a request that arrived while
                // discovery was in flight gets one authoritative rerun even if the first
                // request just refreshed the TTL.
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.refreshWebProjects(force: !self.hasActiveChatGPTWebRun)
                }
            }
        }
        let generation = lifecycleGeneration
        let revision = webProjectsRevision
        if webProjects.isEmpty,
           let cached: [WebProjectDescriptor] = try? await cache.get([WebProjectDescriptor].self, key: "web.projects") {
            // Cache is last-known-good because degraded snapshots are never persisted.
            // Re-check the resource epoch after the await so a concurrent create cannot
            // be erased by a late cache hydration.
            if generation == lifecycleGeneration,
               revision == webProjectsRevision,
               webProjects.isEmpty,
               !isSuspended {
                webProjects = cached
                webProjectsSnapshotState = .staleCache
            }
        }
        guard machine.state == .online else {
            hasLoadedWebProjects = !webProjects.isEmpty
            webProjectsRefreshNeedsConnectivityRetry = true
            DiagnosticsLog.shared.record("projects_refresh_skipped_offline", fields: ["cachedCount": String(webProjects.count)], level: "WARN")
            return
        }
        do {
            let response = try await transport.listProjectsResponse(machineId: machine.id, forceRefresh: force)
            guard generation == lifecycleGeneration, revision == webProjectsRevision, machine.state == .online, !isSuspended else { return }
            guard response.isAuthoritativeLiveDOM else {
                if response.state == .staleCache,
                   response.source == "windows-verified-cache" {
                    if webProjects.isEmpty, !response.items.isEmpty {
                        webProjects = response.items
                    }
                    webProjectsSnapshotState = .staleCache
                    hasLoadedWebProjects = !webProjects.isEmpty
                    errors["web.projects"] = nil
                    DiagnosticsLog.shared.record("projects_refresh_cache_fast", fields: ["count": String(response.items.count), "durationMs": Self.durationMilliseconds(since: refreshStartedAt)])
                    if !force {
                        // Reuse the Store's existing coalescing queue for the live DOM
                        // follow-up. This guarantees at most one authoritative rerun even
                        // when another UI refresh arrives while the cache response is in flight.
                        refreshWebProjectsQueued = true
                    }
                    return
                }
                if response.state == .staleCache,
                   webProjects.isEmpty,
                   !response.items.isEmpty {
                    // A fresh install may have no iOS-side cache even though Windows has
                    // a previously verified live-DOM Project snapshot. Bootstrap from
                    // that explicit stale snapshot only when there is no local truth;
                    // never persist it or let it replace a non-empty local list.
                    webProjects = response.items
                    webProjectsSnapshotState = .staleCache
                    hasLoadedWebProjects = true
                    errors["web.projects"] = "Showing the last verified Windows Project list while ChatGPT refreshes."
                    DiagnosticsLog.shared.record("projects_refresh_stale", fields: ["count": String(response.items.count)], level: "WARN")
                    return
                }
                webProjectsSnapshotState = response.state ?? .providerUnavailable
                hasLoadedWebProjects = !webProjects.isEmpty
                errors["web.projects"] = "ChatGPT Projects are temporarily incomplete; keeping the last verified Project list."
                DiagnosticsLog.shared.record("projects_refresh_incomplete", fields: ["cachedCount": String(webProjects.count), "state": String(describing: response.state)], level: "WARN")
                return
            }
            // Preserve the authoritative DOM order from Windows. Sorting by cached
            // timestamps can make a complete Project list look random or incomplete.
            webProjects = response.items
            webProjectsSnapshotState = .authoritativeLiveDOM
            webProjectsSnapshotId = response.snapshotId
            webProjectsRefreshNeedsConnectivityRetry = false
            lastWebProjectsRefreshAt = Date()
            hasLoadedWebProjects = true
            try? await cache.put(webProjects, key: "web.projects")
            guard generation == lifecycleGeneration, revision == webProjectsRevision, !isSuspended else { return }
            errors["web.projects"] = nil
            DiagnosticsLog.shared.record("projects_refresh_ok", fields: ["count": String(webProjects.count), "durationMs": Self.durationMilliseconds(since: refreshStartedAt)])
        } catch {
            if generation == lifecycleGeneration, revision == webProjectsRevision, !isSuspended {
                webProjectsSnapshotState = .providerUnavailable
                hasLoadedWebProjects = !webProjects.isEmpty
                webProjectsRefreshNeedsConnectivityRetry = Self.shouldRetryWebProjectsAfterConnectivityRecovery(error)
                errors["web.projects"] = error.localizedDescription
                DiagnosticsLog.shared.record("projects_refresh_failed", fields: Self.diagnosticFields(for: error, adding: ["durationMs": Self.durationMilliseconds(since: refreshStartedAt)]), level: "ERROR")
            }
        }
    }

    func createWebProject(name: String) async -> WebProjectDescriptor? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let normalizedOperationKey = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        guard creatingWebProjects.insert(normalizedOperationKey).inserted else { return nil }
        defer { creatingWebProjects.remove(normalizedOperationKey) }
        let generation = lifecycleGeneration
        let activeTransport = transport
        let activeMachineId = machine.id
        DiagnosticsLog.shared.record("project_create_attempt", fields: [
            "machineState": machine.state.rawValue,
            "connectionPhase": connectionPhase.rawValue,
        ])
        webProjectsRevision &+= 1
        let pendingKey = "createProject.\(normalizedOperationKey)"
        do {
            let commandId = await pendingOperationCommandId(key: pendingKey, machineId: activeMachineId)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }

            // machine.state is a presentation snapshot and can briefly lag behind a
            // healthy Relay/Agent connection after foregrounding. Do not silently drop
            // the create before Transport gets a chance to prove the real state. Reuse
            // the same command id across one reconnect retry so an ACK-loss cannot create
            // a duplicate ChatGPT Project.
            let created: WebProjectDescriptor
            do {
                created = try await activeTransport.createWebProject(machineId: activeMachineId, projectName: trimmed, commandId: commandId)
            } catch let transportError as TransportError where Self.isRecoverableCommandTransportError(transportError) {
                DiagnosticsLog.shared.record("project_create_retry", fields: Self.diagnosticFields(for: transportError, adding: ["commandId": commandId.uuidString]), level: "WARN")
                if !(await activeTransport.isConnected) { try await activeTransport.connect() }
                let latest = try await activeTransport.latestSequence(machineId: activeMachineId)
                guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }
                machine.state = .online
                connectionPhase = .online
                errors["connection"] = nil
                await recoverDelta(freshLatestSequence: latest)
                created = try await activeTransport.createWebProject(machineId: activeMachineId, projectName: trimmed, commandId: commandId)
            }
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }
            machine.state = .online
            connectionPhase = .online
            desktopAgentConnected = true
            desktopBrowserConnected = true
            // Commit a second epoch bump after the remote mutation succeeds. Any refresh
            // that began while createProject was in flight must not overwrite this row.
            webProjectsRevision &+= 1
            await finishPendingOperation(key: pendingKey, machineId: activeMachineId, expectedCommandId: commandId)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }
            webProjects.removeAll { $0.projectAlias == created.projectAlias }
            webProjects.insert(created, at: 0)
            webProjectsSnapshotState = .localConfirmed
            webProjectsSnapshotId = nil
            hasLoadedWebProjects = true
            try? await cache.put(webProjects, key: "web.projects")
            errors["web.projects"] = nil
            DiagnosticsLog.shared.record("project_create_ok", fields: ["projectAlias": created.projectAlias, "commandId": commandId.uuidString])
            return created
        } catch {
            if generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended {
                if !isUnknownDelivery(error) { await finishPendingOperation(key: pendingKey, machineId: activeMachineId) }
                errors["web.projects"] = error.localizedDescription
                DiagnosticsLog.shared.record("project_create_failed", fields: Self.diagnosticFields(for: error), level: "ERROR")
            }
            return nil
        }
    }

    func loadProjectConversations(projectAlias: String, refresh: Bool = true, force: Bool = true) async {
        if refresh {
            if !force,
               !projectConversationsByAlias[projectAlias, default: []].isEmpty,
               let lastAttempt = projectConversationLastRefreshAttemptAt[projectAlias],
               Date().timeIntervalSince(lastAttempt) < Self.projectConversationAutomaticRefreshMinimumInterval {
                return
            }
            guard projectConversationRefreshes.insert(projectAlias).inserted else {
                // Automatic view/task churn should coalesce into the request already in
                // flight. Only an explicit user refresh asks for one rerun afterwards.
                if force { projectConversationRefreshQueued.insert(projectAlias) }
                return
            }
            projectConversationLastRefreshAttemptAt[projectAlias] = Date()
            projectConversationLoadingByAlias[projectAlias] = true
            // A full refresh supersedes any page-load already in flight for this Project.
            projectConversationRevisions[projectAlias, default: 0] &+= 1
        }
        defer {
            if refresh {
                projectConversationRefreshes.remove(projectAlias)
                projectConversationLoadingByAlias[projectAlias] = false
                if projectConversationRefreshQueued.remove(projectAlias) != nil {
                    Task { @MainActor [weak self] in await self?.loadProjectConversations(projectAlias: projectAlias, refresh: true, force: true) }
                }
            }
        }
        let generation = lifecycleGeneration
        let revision = projectConversationRevisions[projectAlias, default: 0]
        if projectConversationsByAlias[projectAlias] == nil,
           let cached: [WebConversationDescriptor] = try? await cache.get([WebConversationDescriptor].self, key: "web.project.\(projectAlias).conversations") {
            // This cache contains only previously accepted authoritative snapshots.
            // Check the epoch after the await so a create/refresh cannot be erased.
            if generation == lifecycleGeneration,
               revision == projectConversationRevisions[projectAlias, default: 0],
               projectConversationsByAlias[projectAlias] == nil,
               !isSuspended {
                projectConversationsByAlias[projectAlias] = cached
                projectConversationSnapshotStateByAlias[projectAlias] = .staleCache
            }
        }
        guard refresh else { return }
        let projectLoadStartedAt = Date()
        guard machine.state == .online else {
            if projectConversationsByAlias[projectAlias, default: []].isEmpty {
                errors["web.project.\(projectAlias)"] = "PC Offline — connect to Windows to load this Project's conversations."
            }
            DiagnosticsLog.shared.record("project_load_offline", fields: ["project": projectAlias, "cachedCount": String(projectConversationsByAlias[projectAlias, default: []].count)], level: "WARN")
            return
        }
        let previouslyAcceptedItems = projectConversationsByAlias[projectAlias, default: []]
        do {
            var page = try await transport.listProjectConversations(machineId: machine.id, projectAlias: projectAlias, limit: 50, forceRefresh: force)
            guard generation == lifecycleGeneration, revision == projectConversationRevisions[projectAlias, default: 0], machine.state == .online, !isSuspended else { return }
            // The ChatGPT sidebar lazily mounts Project conversation panels, and a live
            // scan can transiently return partial/stale data even when the phone already
            // has an older verified list. An explicit/foreground refresh must therefore
            // make one bounded second live read instead of treating that old list as a
            // reason to stop. Automatic background refreshes keep the cheaper bootstrap
            // behavior unless the Project has no verified rows at all.
            let shouldRetryIncompleteLiveRead = !page.isAuthoritativeLiveDOM
                && (force || projectConversationsByAlias[projectAlias, default: []].isEmpty)
            if shouldRetryIncompleteLiveRead {
                try? await Task.sleep(nanoseconds: 650_000_000)
                if generation == lifecycleGeneration,
                   revision == projectConversationRevisions[projectAlias, default: 0],
                   machine.state == .online,
                   !isSuspended,
                   let retry = try? await transport.listProjectConversations(machineId: machine.id, projectAlias: projectAlias, limit: 50, forceRefresh: force) {
                    // Prefer any fresher retry. Authoritative live DOM is final; a partial
                    // retry may still contain a safe newest-head merge that the logic
                    // below can apply without deleting the verified tail.
                    if retry.isAuthoritativeLiveDOM || retry.source == "browser-dom-partial-head-merge" {
                        page = retry
                    }
                }
            }
            guard page.isAuthoritativeLiveDOM else {
                // Windows can already hold a complete last-known Project catalog while
                // the live ChatGPT sidebar is still mounting or unavailable. Drain that
                // stable cache generation across every page instead of returning after
                // the first 50 rows. A page-local snapshot id used to make large
                // Projects look complete on the phone even though Windows had more.
                if page.state == .staleCache,
                   let staleSnapshotId = page.snapshotId,
                   !page.items.isEmpty {
                    var staleItems = page.items
                    var seenIds = Set(staleItems.map(\.id))
                    var nextCursor = page.nextCursor
                    var hasMore = page.hasMore
                    var seenCursors = Set<String>()
                    var pagingStoppedEarly = false

                    while hasMore, let cursor = nextCursor {
                        guard seenCursors.insert(cursor).inserted else {
                            pagingStoppedEarly = true
                            break
                        }
                        do {
                            let nextPage = try await transport.listProjectConversations(
                                machineId: machine.id,
                                projectAlias: projectAlias,
                                limit: 50,
                                cursor: cursor,
                                forceRefresh: false
                            )
                            guard generation == lifecycleGeneration,
                                  revision == projectConversationRevisions[projectAlias, default: 0],
                                  machine.state == .online,
                                  !isSuspended else { return }
                            guard nextPage.state == .staleCache,
                                  nextPage.snapshotId == staleSnapshotId else {
                                pagingStoppedEarly = true
                                break
                            }
                            for item in nextPage.items where seenIds.insert(item.id).inserted {
                                staleItems.append(item)
                            }
                            nextCursor = nextPage.nextCursor
                            hasMore = nextPage.hasMore
                        } catch {
                            pagingStoppedEarly = true
                            break
                        }
                    }

                    if !previouslyAcceptedItems.isEmpty {
                        // A stale Windows catalog is recovery evidence, never deletion
                        // authority. Preserve every row and the relative order the phone
                        // already accepted, but do not let that protection freeze an old
                        // truncated cache forever: verified Windows identities may be
                        // inserted into the gaps/tail without deleting or reordering any
                        // existing phone rows.
                        projectConversationsByAlias[projectAlias] = previouslyAcceptedItems
                        let addedVerifiedRows = mergeConversationVerifiedStaleCatalog(staleItems, projectAlias: projectAlias)
                        let repairedTitles = mergeConversationTitleHints(staleItems, projectAlias: projectAlias)
                        projectConversationSnapshotStateByAlias[projectAlias] = .staleCache
                        let preservedItems = projectConversationsByAlias[projectAlias] ?? previouslyAcceptedItems
                        if addedVerifiedRows > 0 || repairedTitles {
                            try? await cache.put(preservedItems, key: "web.project.\(projectAlias).conversations")
                        }
                        mergeProjectSessions(preservedItems)
                        errors["web.project.\(projectAlias)"] = nil
                        DiagnosticsLog.shared.record("project_load_stale_preserved", fields: [
                            "project": projectAlias,
                            "acceptedCount": String(previouslyAcceptedItems.count),
                            "staleCount": String(staleItems.count),
                            "visibleCount": String(preservedItems.count),
                            "addedVerifiedRows": String(addedVerifiedRows),
                            "repairedTitles": String(repairedTitles),
                            "pagingStoppedEarly": String(pagingStoppedEarly),
                        ], level: "WARN")
                        return
                    }

                    // Fresh-phone bootstrap: there is no accepted local list to protect,
                    // so expose the complete stable Windows cache generation in memory.
                    // It remains non-authoritative and is not written into the durable
                    // phone cache.
                    projectConversationsByAlias[projectAlias] = staleItems
                    projectConversationSnapshotStateByAlias[projectAlias] = .staleCache
                    projectConversationSnapshotIds[projectAlias] = staleSnapshotId
                    if let cursor = nextCursor { projectNextCursorByAlias[projectAlias] = cursor }
                    else { projectNextCursorByAlias.removeValue(forKey: projectAlias) }
                    projectHasMoreByAlias[projectAlias] = hasMore
                    mergeProjectSessions(staleItems)
                    errors["web.project.\(projectAlias)"] = nil
                    DiagnosticsLog.shared.record("project_load_stale", fields: [
                        "project": projectAlias,
                        "count": String(staleItems.count),
                        "source": page.source ?? "unknown",
                        "hasMore": String(hasMore),
                        "pagingStoppedEarly": String(pagingStoppedEarly),
                    ], level: "WARN")
                    return
                }

                let verifiedWindowsBootstrap = ["browser-dom-partial-title-hints", "browser-dom-partial-head-merge"].contains(page.source ?? "")
                    && projectConversationsByAlias[projectAlias, default: []].isEmpty
                    && !page.items.isEmpty
                if (page.state == .staleCache || verifiedWindowsBootstrap),
                   projectConversationsByAlias[projectAlias, default: []].isEmpty,
                   !page.items.isEmpty {
                    // Windows may already hold a verified conversation identity/order
                    // snapshot even while the current ChatGPT sidebar DOM is only
                    // partially mounted. Show those verified rows immediately instead
                    // of presenting an empty/error screen, but keep the state non-
                    // authoritative so a later live DOM pass can replace it.
                    projectConversationsByAlias[projectAlias] = page.items
                    projectConversationSnapshotStateByAlias[projectAlias] = page.state ?? .staleCache
                    projectNextCursorByAlias[projectAlias] = page.nextCursor
                    projectHasMoreByAlias[projectAlias] = page.hasMore
                    mergeProjectSessions(page.items)
                    errors["web.project.\(projectAlias)"] = nil
                    DiagnosticsLog.shared.record("project_load_stale", fields: ["project": projectAlias, "count": String(page.items.count), "source": page.source ?? "unknown"], level: "WARN")
                    return
                }
                projectConversationSnapshotStateByAlias[projectAlias] = page.state ?? .providerUnavailable
                // A partial live DOM may prove a monotonic newest-first head before it
                // intersects our verified list. Accept only that safe prefix; never use
                // a partial snapshot to delete/reorder the verified tail. Matching known
                // identities may still repair placeholder titles.
                let mergedHead = page.source == "browser-dom-partial-head-merge"
                    && mergeConversationPartialHead(page.items, projectAlias: projectAlias)
                // A provider/rate-limit failure can leave the browser DOM unavailable even
                // though Windows has already registered an exact new Project conversation
                // from an opened tab. Never let a non-empty phone cache hide that verified
                // identity. Accept only a monotonic unknown prefix before the first known
                // anchor, preserving the entire verified phone tail and never treating the
                // stale response as deletion/reorder authority.
                let mergedVerifiedStaleHead = page.state == .staleCache
                    && mergeConversationVerifiedStaleHead(page.items, projectAlias: projectAlias)
                let repairedTitles = mergeConversationTitleHints(page.items, projectAlias: projectAlias)
                if mergedHead || mergedVerifiedStaleHead || repairedTitles {
                    if mergedHead || repairedTitles {
                        // Preserve the existing title-repair persistence contract and
                        // persist monotonic partial live-DOM head proof. A stale Windows
                        // identity-only head merge remains in-memory and will be re-proved
                        // on the next refresh before it can replace cache truth.
                        try? await cache.put(projectConversationsByAlias[projectAlias] ?? [], key: "web.project.\(projectAlias).conversations")
                    }
                    mergeProjectSessions(projectConversationsByAlias[projectAlias] ?? [])
                }
                if mergedHead {
                    DiagnosticsLog.shared.record("project_load_partial_head_merged", fields: ["project": projectAlias, "count": String(projectConversationsByAlias[projectAlias, default: []].count)])
                }
                if mergedVerifiedStaleHead {
                    DiagnosticsLog.shared.record("project_load_verified_stale_head_merged", fields: ["project": projectAlias, "count": String(projectConversationsByAlias[projectAlias, default: []].count)], level: "WARN")
                }
                // A partial DOM is a freshness condition, not a confirmed provider
                // failure. Keep any verified rows interactive and avoid flashing a red
                // error banner while the background refresh converges.
                if !projectConversationsByAlias[projectAlias, default: []].isEmpty {
                    errors["web.project.\(projectAlias)"] = nil
                } else {
                    errors["web.project.\(projectAlias)"] = "ChatGPT conversations are still loading."
                }
                DiagnosticsLog.shared.record("project_load_incomplete", fields: ["project": projectAlias, "state": String(describing: page.state), "observedCount": String(page.items.count)], level: "WARN")
                return
            }
            // A Project refresh mirrors the complete ChatGPT left-sidebar list,
            // not only its first lazy page. Follow a stable authoritative snapshot until
            // exhausted; never mix pages from different sidebar revisions.
            var authoritativeItems = page.items
            var nextCursor = page.nextCursor
            var hasMore = page.hasMore
            let authoritativeSnapshotId = page.snapshotId
            var seenIds = Set(authoritativeItems.map(\.id))
            var seenCursors = Set<String>()
            var pagingStoppedEarly = false

            while hasMore, let cursor = nextCursor {
                guard seenCursors.insert(cursor).inserted,
                      let expectedSnapshotId = authoritativeSnapshotId else {
                    pagingStoppedEarly = true
                    break
                }
                do {
                    let nextPage = try await transport.listProjectConversations(
                        machineId: machine.id,
                        projectAlias: projectAlias,
                        limit: 50,
                        cursor: cursor,
                        forceRefresh: true
                    )
                    guard generation == lifecycleGeneration,
                          revision == projectConversationRevisions[projectAlias, default: 0],
                          machine.state == .online,
                          !isSuspended else { return }
                    guard nextPage.isAuthoritativeLiveDOM,
                          nextPage.snapshotId == expectedSnapshotId else {
                        pagingStoppedEarly = true
                        break
                    }
                    for item in nextPage.items where seenIds.insert(item.id).inserted {
                        authoritativeItems.append(item)
                    }
                    nextCursor = nextPage.nextCursor
                    hasMore = nextPage.hasMore
                } catch {
                    pagingStoppedEarly = true
                    break
                }
            }

            if pagingStoppedEarly {
                // Never promote a half-paged snapshot to authoritative truth. A Project
                // can change while page 2/3 is loading, or the browser bridge can drop a
                // later page. Preserve the last accepted complete list when available;
                // on first load show the verified prefix only as partial, without caching
                // it as a final Project catalog.
                if previouslyAcceptedItems.isEmpty {
                    projectConversationsByAlias[projectAlias] = authoritativeItems
                    projectConversationSnapshotStateByAlias[projectAlias] = .partialDOM
                    if let cursor = nextCursor { projectNextCursorByAlias[projectAlias] = cursor }
                    else { projectNextCursorByAlias.removeValue(forKey: projectAlias) }
                    projectHasMoreByAlias[projectAlias] = hasMore
                    mergeProjectSessions(authoritativeItems)
                } else {
                    projectConversationSnapshotStateByAlias[projectAlias] = .partialDOM
                }
                errors["web.project.\(projectAlias)"] = nil
                DiagnosticsLog.shared.record("project_load_paging_incomplete", fields: [
                    "project": projectAlias,
                    "acceptedCount": String(previouslyAcceptedItems.count),
                    "observedCount": String(authoritativeItems.count),
                    "hasMore": String(hasMore),
                    "durationMs": Self.durationMilliseconds(since: projectLoadStartedAt),
                ], level: "WARN")
                return
            }

            projectConversationsByAlias[projectAlias] = authoritativeItems
            projectConversationSnapshotStateByAlias[projectAlias] = .authoritativeLiveDOM
            if let snapshotId = authoritativeSnapshotId { projectConversationSnapshotIds[projectAlias] = snapshotId }
            else { projectConversationSnapshotIds.removeValue(forKey: projectAlias) }
            if let cursor = nextCursor { projectNextCursorByAlias[projectAlias] = cursor }
            else { projectNextCursorByAlias.removeValue(forKey: projectAlias) }
            projectHasMoreByAlias[projectAlias] = hasMore
            try? await cache.put(authoritativeItems, key: "web.project.\(projectAlias).conversations")
            guard generation == lifecycleGeneration, revision == projectConversationRevisions[projectAlias, default: 0], !isSuspended else { return }
            mergeProjectSessions(authoritativeItems)
            errors["web.project.\(projectAlias)"] = nil
            let catalogDigests = DiagnosticsLog.catalogDigests(authoritativeItems.map(\.localConversationId))
            DiagnosticsLog.shared.record("project_load_ok", fields: [
                "project": projectAlias,
                "count": String(authoritativeItems.count),
                "hasMore": String(hasMore),
                "pagingStoppedEarly": String(pagingStoppedEarly),
                "identityDigest": catalogDigests.identity,
                "orderDigest": catalogDigests.order,
                "durationMs": Self.durationMilliseconds(since: projectLoadStartedAt),
            ])
        } catch {
            if generation == lifecycleGeneration, revision == projectConversationRevisions[projectAlias, default: 0], !isSuspended {
                projectConversationSnapshotStateByAlias[projectAlias] = .providerUnavailable
                errors["web.project.\(projectAlias)"] = error.localizedDescription
                DiagnosticsLog.shared.record("project_load_failed", fields: Self.diagnosticFields(for: error, adding: ["project": projectAlias, "durationMs": Self.durationMilliseconds(since: projectLoadStartedAt)]), level: "ERROR")
            }
        }
    }

    func loadMoreProjectConversations(projectAlias: String) async {
        guard !projectConversationRefreshes.contains(projectAlias) else { return }
        guard projectConversationPageLoads.insert(projectAlias).inserted else { return }
        defer { projectConversationPageLoads.remove(projectAlias) }
        let generation = lifecycleGeneration
        let revision = projectConversationRevisions[projectAlias, default: 0]
        guard machine.state == .online,
              projectHasMoreByAlias[projectAlias] == true,
              let cursor = projectNextCursorByAlias[projectAlias],
              let expectedSnapshotId = projectConversationSnapshotIds[projectAlias] else { return }
        do {
            let page = try await transport.listProjectConversations(machineId: machine.id, projectAlias: projectAlias, limit: 50, cursor: cursor, forceRefresh: true)
            guard generation == lifecycleGeneration, revision == projectConversationRevisions[projectAlias, default: 0], machine.state == .online, !isSuspended else { return }
            guard page.isAuthoritativeLiveDOM else {
                projectConversationSnapshotStateByAlias[projectAlias] = page.state ?? .providerUnavailable
                if mergeConversationTitleHints(page.items, projectAlias: projectAlias) {
                    try? await cache.put(projectConversationsByAlias[projectAlias] ?? [], key: "web.project.\(projectAlias).conversations")
                    mergeProjectSessions(projectConversationsByAlias[projectAlias] ?? [])
                }
                errors["web.project.\(projectAlias)"] = "ChatGPT conversations are temporarily incomplete; keeping the last verified list."
                return
            }
            guard page.snapshotId == expectedSnapshotId else {
                errors["web.project.\(projectAlias)"] = "ChatGPT conversation list changed while loading more; refresh to keep ordering consistent."
                return
            }
            var merged = projectConversationsByAlias[projectAlias, default: []]
            for item in page.items where !merged.contains(where: { $0.id == item.id }) { merged.append(item) }
            // Preserve the authoritative newest-first order supplied by ChatGPT.
            // Registry update timestamps reflect our scan time, not conversation age.
            projectConversationsByAlias[projectAlias] = merged
            projectConversationSnapshotStateByAlias[projectAlias] = .authoritativeLiveDOM
            if let next = page.nextCursor { projectNextCursorByAlias[projectAlias] = next }
            else { projectNextCursorByAlias.removeValue(forKey: projectAlias) }
            projectHasMoreByAlias[projectAlias] = page.hasMore
            try? await cache.put(projectConversationsByAlias[projectAlias] ?? [], key: "web.project.\(projectAlias).conversations")
            guard generation == lifecycleGeneration, revision == projectConversationRevisions[projectAlias, default: 0], !isSuspended else { return }
            mergeProjectSessions(page.items)
            errors["web.project.\(projectAlias)"] = nil
        } catch {
            if generation == lifecycleGeneration, revision == projectConversationRevisions[projectAlias, default: 0], !isSuspended {
                projectConversationSnapshotStateByAlias[projectAlias] = .providerUnavailable
                errors["web.project.\(projectAlias)"] = error.localizedDescription
            }
        }
    }

    func createWebConversation(projectAlias: String? = nil) async -> SessionDescriptor? {
        let scope = projectAlias ?? "__root__"
        guard creatingWebConversations.insert(scope).inserted else { return nil }
        defer { creatingWebConversations.remove(scope) }
        let generation = lifecycleGeneration
        guard machine.state == .online else {
            errors[projectAlias.map { "web.project.\($0)" } ?? "web.root"] = "PC Offline — new conversations require the Windows browser runtime."
            return nil
        }
        let activeTransport = transport
        let activeMachineId = machine.id
        sessionRevisions["web.chatgpt", default: 0] &+= 1
        if let projectAlias { projectConversationRevisions[projectAlias, default: 0] &+= 1 }
        do {
            let operationKey = "createConversation.\(scope)"
            let commandId = await pendingOperationCommandId(key: operationKey, machineId: activeMachineId)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }
            let created = try await activeTransport.createWebConversation(machineId: activeMachineId, projectAlias: projectAlias, commandId: commandId)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, machine.state == .online, !isSuspended else { return nil }
            // Successful remote create is a new commit epoch. Refresh/page responses
            // started during the mutation must not erase or reorder this conversation.
            sessionRevisions["web.chatgpt", default: 0] &+= 1
            if let projectAlias { projectConversationRevisions[projectAlias, default: 0] &+= 1 }
            await finishPendingOperation(key: operationKey, machineId: activeMachineId, expectedCommandId: commandId)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }
            var session = created.session
            // Creation is real user activity. Keep that semantic timestamp on the
            // session catalog for run recovery, but do not use it to reorder an already
            // discovered Project list; the sidebar refresh below owns durable ordering.
            session.lastActivityAt = created.updatedAt
            sessions.removeAll { $0.id == session.id }
            sessions.insert(session, at: 0)
            if let alias = projectAlias {
                if projectConversationRefreshes.contains(alias) {
                    projectConversationRefreshQueued.insert(alias)
                } else {
                    Task { @MainActor [weak self] in
                        await self?.loadProjectConversations(projectAlias: alias, refresh: true, force: true)
                    }
                }
            }
            await persistMetadata()
            errors[projectAlias.map { "web.project.\($0)" } ?? "web.root"] = nil
            return session
        } catch {
            let operationKey = "createConversation.\(scope)"
            if generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended {
                if !isUnknownDelivery(error) { await finishPendingOperation(key: operationKey, machineId: activeMachineId) }
                errors[projectAlias.map { "web.project.\($0)" } ?? "web.root"] = error.localizedDescription
            }
            return nil
        }
    }

    func deleteSession(runtime: RuntimeDescriptor, instance: InstanceDescriptor, session: SessionDescriptor) async -> Bool {
        // Only provider-backed Antigravity deletion and native Codex archiving
        // are supported. Web must not be silently unregistered as if deleted.
        guard (runtime.kind == .antigravity || runtime.kind == .codex), session.instanceId == instance.id else { return false }
        guard machine.state == .online else {
            errors["instance.\(instance.id)"] = "PC Offline — cannot confirm upstream deletion."
            return false
        }
        let generation = lifecycleGeneration
        let activeTransport = transport
        let activeMachineId = machine.id
        let operationKey = "deleteSession.\(runtime.id).\(session.id)"
        do {
            let commandId = await pendingOperationCommandId(key: operationKey, machineId: activeMachineId)
            try await activeTransport.deleteSession(machineId: activeMachineId, runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id, commandId: commandId)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            sessionRevisions[instance.id, default: 0] &+= 1
            if runtime.kind == .codex, cliDirectoryTombstones[session.id] == nil {
                cliDirectoryTombstones[session.id] = Date()
            }
            removeDeletedSessionState(session.id)
            await persistMetadata()
            await finishPendingOperation(key: operationKey, machineId: activeMachineId, expectedCommandId: commandId)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            errors["instance.\(instance.id)"] = nil
            return true
        } catch {
            if generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended {
                if !isUnknownDelivery(error) { await finishPendingOperation(key: operationKey, machineId: activeMachineId) }
                errors["instance.\(instance.id)"] = error.localizedDescription
            }
            return false
        }
    }

    private func removeDeletedSessionState(_ sessionId: String) {
        cliHistoryPaging.removeValue(forKey: sessionId)
        cliHistoryPagingRevisionBySession[sessionId, default: 0] &+= 1
        sessions.removeAll { $0.id == sessionId }
        sessionRouteHints.removeValue(forKey: sessionId)
        messagesBySession.removeValue(forKey: sessionId)
        hasMoreBySession.removeValue(forKey: sessionId)
        liveRunStatusBySession.removeValue(forKey: sessionId)
    }

    func loadMoreCodexSessions(runtime: RuntimeDescriptor, instance: InstanceDescriptor) async {
        guard runtime.kind == .codex else { return }
        codexSessionLimits[instance.id] = min(instance.config["cliMobile"]?.boolValue == true ? CLIDirectoryMerge.historyLimit : 5000, codexSessionLimits[instance.id, default: 100] + 100)
        await refreshSessions(runtime: runtime, instance: instance, liveOnly: false)
    }

    func focusCLISession(_ id: String) {
        focusedCLISessionId = id
        UserDefaults.standard.set(id, forKey: "remoteai.focusedCLI.\(machine.id)")
    }

    private static func workbenchRuntimes(_ runtimes: [RuntimeDescriptor]) -> [RuntimeDescriptor] {
        runtimes.filter { $0.kind == .cloudcode || $0.kind == .codex }
    }

    var cliWorkbenchRuntimes: [RuntimeDescriptor] { Self.workbenchRuntimes(runtimes) }

    func confirmedCLISection(_ category: CLISessionSection, for row: SessionDescriptor) -> CLISessionSection {
        guard category == .current || category == .related || category == .subtask else { return category }
        guard machine.state == .online, case let .verified(confirmed) = cliWorkbenchInventory,
              confirmed[row.instanceId]?.contains(row.id) == true else { return .history }
        return category
    }

    var currentCLIWorkbenchSessions: [SessionDescriptor] {
        guard machine.state == .online, case .verified = cliWorkbenchInventory else { return [] }
        let processCounts = Dictionary(instances.compactMap { instance in
            instance.config["activeProcessCount"]?.intValue.map { (instance.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        return CLISessionDirectory.ordered(sessions.filter { row in
            confirmedCLISection(.current, for: row) == .current && CLISessionDirectory.isVisibleOnHome(
                CLISessionDirectory.latestMetadata(row.cliMetadata ?? [:], cached: cliStatus[row.id]),
                activeProcessCount: processCounts[row.instanceId])
        }, category: .current)
    }

    private func invalidateCLIWorkbench() {
        let preservePendingRefresh = cliWorkbenchRefreshRequested && machine.state == .online && !isSuspended
        cliWorkbenchRefreshTask?.cancel()
        cliWorkbenchRefreshTask = nil
        cliWorkbenchRequestID = nil
        cliWorkbenchRefreshRequested = preservePendingRefresh
        cliMissingDirectoryRows.removeAll()
        if cliWorkbenchInventory != .unverified { cliWorkbenchInventory = .unverified }
    }

    func refreshCLIWorkbench() async {
        guard machine.state == .online, !isSuspended else { return }
        if let task = cliWorkbenchRefreshTask {
            cliWorkbenchRefreshRequested = true
            await task.value
            await awaitPendingCLIWorkbenchRefreshes()
            return
        }
        let targets = cliWorkbenchRuntimes
        // An empty cached runtime catalog during startup cannot prove there are no CLI windows.
        guard !targets.isEmpty || connectionPhase == .online else { return }
        cliWorkbenchRefreshRequested = false
        let requestID = UUID()
        cliWorkbenchRequestID = requestID
        switch cliWorkbenchInventory {
        case .unverified, .unavailable: cliWorkbenchInventory = .checking
        case .checking, .verified: break
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.loadCLIWorkbench(runtimes: targets, requestID: requestID)
        }
        cliWorkbenchRefreshTask = task
        await task.value
        await awaitPendingCLIWorkbenchRefreshes()
    }

    private func awaitPendingCLIWorkbenchRefreshes() async {
        while machine.state == .online, !isSuspended {
            if cliWorkbenchRefreshRequested {
                cliWorkbenchRefreshRequested = false
                await refreshCLIWorkbench()
                return
            }
            guard let task = cliWorkbenchRefreshTask else { return }
            await task.value
        }
        cliWorkbenchRefreshRequested = false
    }

    private func loadCLIWorkbench(runtimes: [RuntimeDescriptor], requestID: UUID) async {
        let generation = lifecycleGeneration
        let activeTransport = transport
        let activeMachineId = machine.id
        func isCurrent() -> Bool {
            !Task.isCancelled && cliWorkbenchRequestID == requestID && generation == lifecycleGeneration
                && transport === activeTransport && machine.id == activeMachineId && machine.state == .online && !isSuspended
        }
        defer {
            if cliWorkbenchRequestID == requestID {
                cliWorkbenchRefreshTask = nil
                cliWorkbenchRequestID = nil
            }
        }

        let instancesVerified = await withTaskGroup(of: Bool.self) { group in
            for runtime in runtimes {
                group.addTask { @MainActor in await self.refreshRuntime(runtime) }
            }
            var verified = true
            for await result in group { if !result { verified = false } }
            return verified
        }
        guard isCurrent() else { return }
        guard instancesVerified else { cliWorkbenchInventory = .unavailable; return }

        let runtimeIDs = Set(runtimes.map(\.id))
        let targets = instances.filter {
            runtimeIDs.contains($0.runtimeId) && CLISessionDirectory.needsLiveRefresh($0.config, managed: $0.isManagedCLI)
        }
        var lockedInstanceIDs: [String] = []
        defer {
            for instanceID in lockedInstanceIDs {
                sessionRefreshes.remove(instanceID)
                if let instance = targets.first(where: { $0.id == instanceID }),
                   let runtime = runtimes.first(where: { $0.id == instance.runtimeId }),
                   schedulePendingFullSessionRefresh(runtime: runtime, instance: instance) {
                    continue
                }
                scheduleCLIDirectoryRefresh(instanceID)
            }
        }
        for instance in targets {
            while !sessionRefreshes.insert(instance.id).inserted {
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
                guard isCurrent() else { return }
            }
            lockedInstanceIDs.append(instance.id)
        }
        do {
            // Read only the live slices and wait for all runtimes before publishing the count.
            let directories = try await withThrowingTaskGroup(of: (String, Date, [SessionDescriptor]).self) { group in
                for instance in targets {
                    group.addTask { @MainActor in
                        let startedAt = Date()
                        let rows = try await activeTransport.listSessions(machineId: activeMachineId,
                            runtimeId: instance.runtimeId, instanceId: instance.id, limit: 50, liveOnly: true)
                        return (instance.id, startedAt, rows.filter { $0.instanceId == instance.id })
                    }
                }
                var result: [(String, Date, [SessionDescriptor])] = []
                for try await directory in group { result.append(directory) }
                return result
            }
            guard isCurrent() else { return }
            var confirmed: [String: Set<String>] = [:]
            var updated = sessions
            var changedStatuses: [String: [String: JSONValue]] = [:]
            var rowsWithErrors: [SessionDescriptor] = []
            let tombstones = Set(cliDirectoryTombstones.keys)
            for (instanceID, startedAt, rows) in directories {
                let current = updated.filter { $0.instanceId == instanceID }
                var merged = CLIDirectoryMerge.rows(rows, current: current, statuses: cliStatus,
                    tombstones: tombstones,
                    changedDuringRequest: Set(cliDirectoryChanges.filter { $0.value >= startedAt }.keys), liveOnly: true)
                let remoteIDs = Set(rows.map(\.id)).subtracting(tombstones)
                confirmed[instanceID] = remoteIDs
                cliMissingDirectoryRows.subtract(remoteIDs)
                for index in merged.indices where remoteIDs.contains(merged[index].id) {
                    let id = merged[index].id
                    guard let metadata = merged[index].cliMetadata else { continue }
                    if metadata["errorHistory"]?.arrayValue?.isEmpty == false || cliErrorHistoryBySession[id]?.contains(where: { !$0.recovered }) == true {
                        rowsWithErrors.append(merged[index])
                    }
                    let status = (cliStatus[id] ?? [:]).merging(metadata) { _, incoming in incoming }
                    merged[index].cliMetadata = status
                    if cliStatus[id] != status { changedStatuses[id] = status }
                }
                if merged != current {
                    updated.removeAll { $0.instanceId == instanceID }
                    updated.append(contentsOf: merged)
                }
            }
            updated.sort(by: Self.sessionOrdersBefore)
            let catalogChanged = updated != sessions
            if catalogChanged { sessions = updated }
            if !changedStatuses.isEmpty { cliStatus.merge(changedStatuses) { _, incoming in incoming } }
            let inventory = CLIWorkbenchInventory.verified(confirmed)
            if cliWorkbenchInventory != inventory { cliWorkbenchInventory = inventory }
            if !changedStatuses.isEmpty { try? await cache.putCLIStatuses(changedStatuses) }
            for row in rowsWithErrors {
                guard isCurrent() else { return }
                if let metadata = row.cliMetadata { await syncCLIStatusMetadata(metadata, for: row.id) }
            }
            guard isCurrent() else { return }
            if catalogChanged { await persistMetadata() }
        } catch {
            guard isCurrent() else { return }
            cliWorkbenchInventory = .unavailable
            DiagnosticsLog.shared.record("cli_workbench_refresh_failed", fields: Self.diagnosticFields(for: error), level: "WARN")
        }
    }

    private func scheduleCLIDirectoryRefresh(_ instanceId: String) {
        guard cliDirectoryRefreshRequests.contains(instanceId), !sessionRefreshes.contains(instanceId),
              cliDirectoryRefreshTasks[instanceId] == nil, !isSuspended else { return }
        let generation = lifecycleGeneration
        cliDirectoryRefreshTasks[instanceId] = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            guard let self else { return }
            defer {
                self.cliDirectoryRefreshTasks.removeValue(forKey: instanceId)
                self.scheduleCLIDirectoryRefresh(instanceId)
            }
            guard generation == self.lifecycleGeneration, !self.isSuspended,
                  self.machine.state == .online else {
                self.cliDirectoryRefreshRequests.remove(instanceId)
                return
            }
            if self.sessionRefreshes.contains(instanceId) { return }
            self.cliDirectoryRefreshRequests.remove(instanceId)
            if !self.instances.contains(where: { $0.id == instanceId }),
               let route = self.sessionRouteHints.values.first(where: { $0.instanceId == instanceId }),
               let runtime = self.runtimes.first(where: { $0.id == route.runtimeId }) {
                await self.refreshRuntime(runtime)
            }
            guard let instance = self.instances.first(where: { $0.id == instanceId }),
                  let runtime = self.runtimes.first(where: { $0.id == instance.runtimeId }) else { return }
            await self.refreshSessions(runtime: runtime, instance: instance, liveOnly: true)
        }
    }

    private func schedulePendingFullSessionRefresh(runtime: RuntimeDescriptor, instance: InstanceDescriptor) -> Bool {
        guard pendingFullSessionRefreshes.remove(instance.id) != nil else { return false }
        Task { await self.refreshSessions(runtime: runtime, instance: instance, liveOnly: false) }
        return true
    }

    func refreshSessions(runtime: RuntimeDescriptor, instance: InstanceDescriptor, liveOnly: Bool = false) async {
        guard !isSuspended else { return }
        guard sessionRefreshes.insert(instance.id).inserted else {
            if !liveOnly { pendingFullSessionRefreshes.insert(instance.id) }
            return
        }
        defer {
            sessionRefreshes.remove(instance.id)
            if !schedulePendingFullSessionRefresh(runtime: runtime, instance: instance) {
                scheduleCLIDirectoryRefresh(instance.id)
            }
        }
        let requestStartedAt = Date()
        let isCLI = instance.config["cliMobile"]?.boolValue == true
        let activeTransport = transport
        let activeMachineId = machine.id
        let generation = lifecycleGeneration
        let revision = sessionRevisions[instance.id, default: 0]
        guard machine.state == .online else { return }
        do {
            let limit = runtime.kind == .codex ? codexSessionLimits[instance.id, default: 100] : nil
            let remote = try await activeTransport.listSessions(machineId: activeMachineId, runtimeId: runtime.id,
                instanceId: instance.id, limit: limit, liveOnly: liveOnly)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId,
                  isCLI || revision == sessionRevisions[instance.id, default: 0], machine.state == .online, !isSuspended else { return }
            if let limit, !liveOnly {
                codexSessionsMayHaveMore[instance.id] = remote.count >= limit && limit < (isCLI ? CLIDirectoryMerge.historyLimit : 5000)
            }
            // An unchanged authoritative catalog must not invalidate every Chat row,
            // disturb scroll position, or write the same SQLite metadata again.
            // Non-CLI catalogs retain the revision guard; CLI membership is
            // merged below with newer observations and durable deletion markers.
            let currentRows = sessions.filter { $0.instanceId == instance.id }
            let currentById = Dictionary(uniqueKeysWithValues: currentRows.map { ($0.id, $0) })
            var remoteRows = remote.filter { cliDirectoryTombstones[$0.id] == nil }.map { row in
                var updated = row
                if let incoming = row.cliMetadata,
                   let known = cliStatus[row.id],
                   Self.cliObservationDate(known) > Self.cliObservationDate(incoming) {
                    updated.cliMetadata = known
                }
                if let current = currentById[row.id],
                   let known = current.backgroundTaskStatus,
                   known.observedAt >= (row.backgroundTaskStatus?.observedAt ?? .distantPast) {
                    updated.backgroundTaskStatus = known
                    updated.backgroundTaskStatusReceivedAt = current.backgroundTaskStatusReceivedAt
                }
                return updated
            }.sorted(by: Self.sessionOrdersBefore)
            if isCLI {
                remoteRows = CLIDirectoryMerge.rows(remote.filter { $0.instanceId == instance.id }, current: currentRows,
                    statuses: cliStatus, tombstones: Set(cliDirectoryTombstones.keys),
                    changedDuringRequest: Set(cliDirectoryChanges.filter { $0.value >= requestStartedAt }.keys),
                    liveOnly: liveOnly)
                cliMissingDirectoryRows.subtract(remote.map(\.id))
                DiagnosticsLog.shared.record("cli_directory_merged", fields: [
                    "instance": instance.id, "received": String(remote.count), "merged": String(remoteRows.count),
                    "streamRevisionChanged": String(revision != sessionRevisions[instance.id, default: 0]),
                    "tombstones": String(cliDirectoryTombstones.count)
                ])
            }
            let catalogChanged = currentRows != remoteRows
            if catalogChanged {
                var merged = sessions.filter { $0.instanceId != instance.id }
                merged.append(contentsOf: remoteRows)
                merged.sort(by: Self.sessionOrdersBefore)
                sessions = merged
            }
            // An authenticated directory refresh after a desktop session event can
            // update an already verified home. It cannot certify a cold inventory.
            if isCLI, case var .verified(confirmed) = cliWorkbenchInventory {
                let fresh = Set(remote.filter { row in
                    guard row.instanceId == instance.id, cliDirectoryTombstones[row.id] == nil else { return false }
                    let section = CLISessionDirectory.section(row.cliMetadata ?? [:], managed: instance.isManagedCLI)
                    return section == .current || section == .related || section == .subtask
                }.map(\.id))
                if confirmed[instance.id] != fresh {
                    confirmed[instance.id] = fresh
                    cliWorkbenchInventory = .verified(confirmed)
                }
            }

            // CLI rows render cliStatus before descriptor metadata. Reconcile that
            // cache too, or a fresh list keeps displaying pre-restart PIDs/control.
            var changedStatuses: [String: [String: JSONValue]] = [:]
            for row in remoteRows {
                if let metadata = row.cliMetadata, cliStatus[row.id] != metadata {
                    changedStatuses[row.id] = metadata
                }
            }
            if !changedStatuses.isEmpty {
                cliStatus.merge(changedStatuses) { _, incoming in incoming }
                try? await cache.putCLIStatuses(changedStatuses)
            }

            // listSessions carries durable Agent-side Project identity and titles.
            // Repair safe metadata in already-loaded rows without reordering them.
            // Busy rows missing from ChatGPT's lazy sidebar are overlaid only at render
            // time by displayedProjectConversations.
            let reconciledProjects = reconcileProjectConversationActivityFromSessions(remote)
            for alias in reconciledProjects {
                try? await cache.put(
                    projectConversationsByAlias[alias] ?? [],
                    key: "web.project.\(alias).conversations"
                )
            }
            if catalogChanged || !reconciledProjects.isEmpty { await persistMetadata() }
            if isCLI { await reconcileLegacyCreatePendingKeys(instanceID: instance.id) }
            if errors["instance.\(instance.id)"] != nil { errors["instance.\(instance.id)"] = nil }
            if instance.id == "web.chatgpt" { resumeDeferredWebProjectsRefreshIfIdle() }
        } catch {
            if generation == lifecycleGeneration, !isSuspended { errors["instance.\(instance.id)"] = error.localizedDescription }
        }
    }

    func loadCLIConversation(_ sessionId: String, preferCache: Bool = true) async {
        let generation = lifecycleGeneration
        // A connection change cancels the view task, but an already dispatched
        // read can still be completing. The new online task must follow that
        // read instead of being silently dropped by loadSession's coalescing.
        while sessionLoads.contains(sessionId) {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
            guard generation == lifecycleGeneration, !isSuspended else { return }
        }
        guard !Task.isCancelled, generation == lifecycleGeneration, !isSuspended else { return }
        await loadSession(sessionId, preferCache: preferCache)
    }

    func loadSession(_ sessionId: String, remoteRevision: Date? = nil, preferCache: Bool = true) async {
        guard cliDirectoryTombstones[sessionId] == nil, sessionLoads.insert(sessionId).inserted else { return }
        defer { sessionLoads.remove(sessionId) }
        let generation = lifecycleGeneration
        let historyRevision = cliHistoryPagingRevisionBySession[sessionId, default: 0]
        func historyReadIsCurrent() -> Bool {
            generation == lifecycleGeneration && !isSuspended
                && cliHistoryPagingRevisionBySession[sessionId, default: 0] == historyRevision
        }
        await loadCLISendRecords(sessionId)
        guard historyReadIsCurrent() else { return }

        // Pending commands are authoritative recovery state in their own right. Do not
        // depend on an optimistic message row surviving the previous lifecycle: the
        // server echo may already have replaced/removed that row before the app exited.
        let pendingPrefix = Self.pendingCommandPrefix(machineId: machine.id)
        let persistedPending = (try? await cache.values(RemoteCommand.self, keyPrefix: pendingPrefix)) ?? []
        for command in persistedPending where command.action == "sendMessage" && command.sessionId == sessionId {
            if commandStates[command.commandId] == nil { commandStates[command.commandId] = .unknown }
        }

        if cliStatus[sessionId] == nil,
           let savedStatus = try? await cache.get([String: JSONValue].self, key: "cli.status.\(sessionId)") {
            cliStatus[sessionId] = savedStatus
        }
        if cliErrorHistoryBySession[sessionId] == nil,
           let savedErrors = try? await cache.get([CLIErrorRecord].self, key: "cli.errors.\(sessionId)") {
            cliErrorHistoryBySession[sessionId] = savedErrors
        }
        if globalTransportErrors.isEmpty,
           let savedGlobal = try? await cache.get([CLIErrorRecord].self, key: "cli.global.errors") {
            globalTransportErrors = savedGlobal
        }
        if messagesBySession[sessionId] == nil {
            var local = (try? await cache.recentMessages(sessionId: sessionId, limit: 50)) ?? []
#if DEBUG
            await cachedTranscriptReadBarrierForTesting?()
#endif
            var normalizedCachedAssistantMessages: [ChatMessage] = []
            if routeForSession(sessionId)?.runtimeId == "runtime.web" {
                for index in local.indices where local[index].role == .assistant && local[index].kind == .text {
                    let normalized = Self.normalizedWebAssistantMessage(local[index])
                    if normalized.text != local[index].text {
                        local[index] = normalized
                        normalizedCachedAssistantMessages.append(normalized)
                    }
                }
            }
            // ChatGPT Web process transitions are transient status signals, not transcript
            // messages. Older builds persisted every Thinking/Reading/Generating transition
            // as a tool row, which can flood the conversation after an upgrade. Hide those
            // legacy rows while preserving real external tool rows such as DevSpace/MCP.
            local.removeAll {
                $0.kind == .toolEvent
                    && $0.toolName == "ChatGPT Web"
                    && isTransientWebProcessDetail($0.detail)
            }
            if !normalizedCachedAssistantMessages.isEmpty {
                await persistTranscriptMessages(normalizedCachedAssistantMessages)
            }
            if sessions.first(where: { $0.id == sessionId })?.state != .busy {
                var changed = false
                for index in local.indices where local[index].kind == .toolEvent && local[index].toolStatus == "Running" {
                    local[index].toolStatus = "Interrupted"
                    if local[index].detail == nil { local[index].detail = "Previous app/connection lifecycle ended before a terminal tool event." }
                    changed = true
                }
                if changed { await persistTranscriptMessages(local) }
            }
            guard historyReadIsCurrent() else { return }
            let currentMessages = messagesBySession[sessionId, default: []]
            let currentMessageIDs = Set(currentMessages.map(\.id))
            local.removeAll { currentMessageIDs.contains($0.id) }
            local.append(contentsOf: currentMessages)
            messagesBySession[sessionId] = sortedMessages(local)
        }
        let cachedMessages = messagesBySession[sessionId, default: []]
        // Never let a cached optimistic user bubble prove its own delivery. Unknown
        // sends are resolved only against a fresh authoritative remote history page
        // below; otherwise a frame that died before reaching the Agent can be marked
        // completed solely because the phone still has its local optimistic row.
        // A cached final assistant after the latest user turn is enough to clear a
        // stale .error/.busy navigation snapshot immediately. Do not make the user
        // wait for the network read just to discover that the conversation already
        // completed successfully on the PC.
        await settleRunStateIfAuthoritativeFinalExists(cachedMessages, sessionId: sessionId)
        // Opening a busy Chat with no durable turns must not look like a
        // successful Running-only sync while the initial remote read is pending.
        if routeForSession(sessionId)?.runtimeId == "runtime.web",
           !cachedMessages.contains(where: { $0.role == .user || $0.role == .assistant }),
           let currentState = sessions.first(where: { $0.id == sessionId })?.state,
           currentState == .busy || currentState == .waiting,
           webChatRecoveryNotesBySession[sessionId] == nil {
            webChatRecoveryNotesBySession[sessionId] = Self.readingEmptyBusyWebTranscriptNote
        }
        let isWebHistory = routeForSession(sessionId)?.runtimeId == "runtime.web"
            || sessions.contains(where: { $0.id == sessionId && $0.instanceId == "web.chatgpt" })
        guard machine.state == .online else {
            if isWebHistory { webChatRecoveryNotesBySession[sessionId] = Self.offlineWebTranscriptNote }
            return
        }
        guard let route = routeForSession(sessionId) else {
            if isWebHistory { webChatRecoveryNotesBySession[sessionId] = Self.missingWebHistoryRouteNote }
            return
        }
        guard historyReadIsCurrent() else { return }
        await hydrateSessionDescriptorIfNeeded(sessionId: sessionId, route: route, generation: generation, historyRevision: historyRevision)
        guard historyReadIsCurrent(), machine.state == .online else { return }
        do {
            let page = try await transport.loadRecent(machineId: machine.id, runtimeId: route.runtimeId, instanceId: route.instanceId, sessionId: sessionId, limit: 50, preferCache: preferCache)
            guard historyReadIsCurrent(), machine.state == .online else { return }
            let authoritativeItems = route.runtimeId == "runtime.web"
                ? page.items.map(Self.normalizedWebAssistantMessage)
                : page.items
            let isCLIHistory = route.runtimeId == "runtime.codex" || route.runtimeId == "runtime.cloudcode"
            await reconcilePendingUnknownCommands(with: authoritativeItems, sessionId: sessionId)
            if route.runtimeId == "runtime.codex" || route.runtimeId == "runtime.cloudcode" {
                await reconcilePendingCLISends(persistedPending, sessionId: sessionId, generation: generation)
                await refreshCLISendReceipts(sessionId)
            }
            for remoteUser in authoritativeItems where remoteUser.role == .user {
                await reconcileOptimisticUserEcho(remoteUser, sessionId: sessionId)
            }
            if route.runtimeId == "runtime.antigravity",
               sessions.first(where: { $0.id == sessionId })?.state != .busy {
                await reconcileAntigravityAuthoritativeAssistantWindow(authoritativeItems, sessionId: sessionId)
            }
            guard historyReadIsCurrent(), machine.state == .online else { return }
            await persistTranscriptMessages(authoritativeItems, runtimeId: route.runtimeId)
            guard historyReadIsCurrent(), machine.state == .online else { return }
            if isCLIHistory {
                await mergeCLIHistory(authoritativeItems, sessionId: sessionId)
            } else {
                merge(authoritativeItems, into: sessionId)
            }
            // A user-requested Provider resync has now reconciled actual history.
            // Discard any older coalesced delta display for this exact Chat,
            // otherwise a stale 3U1A snapshot can hide the newly fetched reply.
            if route.runtimeId == "runtime.web", !preferCache, !authoritativeItems.isEmpty {
                releaseRecoveryDisplaySnapshot(for: sessionId)
            }
            if route.runtimeId == "runtime.web" {
                // A genuine nonempty remote page supersedes any previously
                // armed idle-empty recovery window for this exact session.
                if authoritativeItems.contains(where: { $0.role == .user || $0.role == .assistant }) {
                    verifiedReopenEmptyWebHistorySessions.remove(sessionId)
                }
                // A verified history page is sufficient to clean legacy visual
                // transcript artifacts. This load path has no status snapshot;
                // provider issue observations are reconciled separately by
                // refreshVisibleSessionStatus, not invented from this history read.
                await collapseWebTranscriptArtifacts(sessionId: sessionId)
                // loadRecent can return durable Windows cache while the actual
                // Chrome tab is still closed or belongs to another Chat. It is
                // NOT a current-document or Provider archive identity proof.
                // Only an exact tab-binding event below may clear the detached
                // marker; a cached 3 User + 1 Assistant page must not claim
                // the original Assistant history or binding is recovered.
            }
            guard historyReadIsCurrent(), machine.state == .online else { return }
            ensureSessionDescriptorExists(sessionId: sessionId, instanceId: route.instanceId, updatedAt: authoritativeItems.last?.createdAt ?? Date())
            if route.runtimeId == "runtime.web", webBindingDetachedSessions.contains(sessionId) {
                // A successful local-cache page cannot erase the more precise
                // same-Chat tabClosed/project-navigation diagnosis.
            } else if route.runtimeId == "runtime.web",
                      webOlderPageNeedsExplicitRetry.contains(sessionId),
                      webChatRecoveryNotesBySession[sessionId]?.hasPrefix("旧历史") == true {
                // Keep the last failed/empty older-page reason until an explicit
                // scoped retry. A later 4-row recent-cache read is not recovery.
            } else if route.runtimeId == "runtime.web", authoritativeItems.isEmpty,
               let sessionState = sessions.first(where: { $0.id == sessionId })?.state,
               sessionState == .busy || sessionState == .waiting {
                // Running + an empty remote page is not an authenticated empty
                // transcript. Retain cached turns, tell the user the source is
                // incomplete, and allow the existing bounded sparse rechecks.
                webChatRecoveryNotesBySession[sessionId] = Self.emptyBusyWebTranscriptNote
            } else if route.runtimeId == "runtime.web",
                      authoritativeItems.last?.role == .user,
                      sessions.first(where: { $0.id == sessionId })?.state == .idle {
                // A successful partial User-only page is not proof that an
                // archived Assistant reply was restored. This is a warning,
                // not an invented provider error or terminal result.
                webChatRecoveryNotesBySession[sessionId] = Self.missingIdleWebReplyNote
            } else if webChatRecoveryNotesBySession[sessionId] == Self.waitingForWebTranscriptNote
                || webChatRecoveryNotesBySession[sessionId] == Self.emptyBusyWebTranscriptNote
                || webChatRecoveryNotesBySession[sessionId] == Self.readingEmptyBusyWebTranscriptNote
                || webChatRecoveryNotesBySession[sessionId] == Self.offlineWebTranscriptNote
                || webChatRecoveryNotesBySession[sessionId] == Self.missingWebHistoryRouteNote
                || webChatRecoveryNotesBySession[sessionId] == Self.missingIdleWebReplyNote {
                webChatRecoveryNotesBySession.removeValue(forKey: sessionId)
            }
            await settleRunStateIfAuthoritativeFinalExists(authoritativeItems, sessionId: sessionId)
            guard historyReadIsCurrent(), machine.state == .online else { return }
            // The transport sets hasMore=false whenever the Windows cache
            // returns fewer than 50 messages. For durable Web Chats that is
            // NOT evidence that the Provider's older Assistant archive ends.
            // Permit one explicit top-scroll older-page request, still gated
            // on the exact existing Chat+Project+document in BrowserHost.
            let mayHaveUnverifiedWebOlder = route.runtimeId == "runtime.web"
                && !authoritativeItems.isEmpty
                && !webOlderPageNeedsExplicitRetry.contains(sessionId)
            // A previous older-page failure blocks automatic retries even
            // when a new recent page is saturated and claims hasMore=true.
            let historyHasMore = (route.runtimeId == "runtime.web"
                && webOlderPageNeedsExplicitRetry.contains(sessionId))
                ? false : (page.hasMore || mayHaveUnverifiedWebOlder)
            if isCLIHistory {
                reconcileCLIRecentPaging(page, sessionId: sessionId)
            } else if hasMoreBySession[sessionId] != historyHasMore {
                hasMoreBySession[sessionId] = historyHasMore
            }
            // A successful history read must not erase a provider terminal failure that
            // was delivered as GENERATION_STOPPED. Keeping the error while the session
            // is explicitly .error lets ChatView continue showing rate-limit / unusual-
            // activity evidence even while periodic reconciliation polls are running.
            if !(route.runtimeId == "runtime.web"
                    && (webOlderPageNeedsExplicitRetry.contains(sessionId)
                        || webProviderIssuesBySession[sessionId] != nil)),
               sessions.first(where: { $0.id == sessionId })?.state != .error,
               errors[sessionId] != nil {
                // A cache page is not a fresh Web Provider recovery signal.
                // Only a scoped, observed online event may clear an actual
                // same-Chat web fault retained in webProviderIssuesBySession.
                errors.removeValue(forKey: sessionId)
            }
            // A successful authoritative history read is the recovery watermark for
            // this visible conversation. Periodic status probes must not immediately
            // reload the same long transcript again unless later evidence invalidates it.
            visibleSessionLastRemoteHistoryRoles[sessionId] = (
                user: authoritativeItems.filter { $0.role == .user }.count,
                assistant: authoritativeItems.filter { $0.role == .assistant }.count
            )
            visibleSessionHistorySyncAt[sessionId] = Date()
            if let remoteRevision {
                // This is a remote revision token, not a wall-clock freshness comparison.
                // Advance it only after loadRecent succeeded so failures remain retryable.
                visibleSessionHistoryRemoteRevision[sessionId] = remoteRevision
            }
        } catch {
            guard historyReadIsCurrent() else { return }
            if error is CancellationError, ["runtime.codex", "runtime.cloudcode"].contains(route.runtimeId) { return }
            if route.runtimeId == "runtime.web", !preferCache {
                errors[sessionId] = error.localizedDescription
                webChatRecoveryNotesBySession[sessionId] = "历史正文同步失败：\(error.localizedDescription)。本地缓存已保留。"
                return
            }
            let hasUsableLocalHistory = !messagesBySession[sessionId, default: []].isEmpty
            if Self.isTransientUnreadableWebHistory(error, runtimeId: routeForSession(sessionId)?.runtimeId) {
                // Keep cached messages and the failed-read revision retryable. The
                // visible-session poll will re-read after the SPA mounts; it must
                // not mistake this for an empty authoritative conversation.
                if errors[sessionId]?.hasPrefix("WEB_SELECTOR_FAILED: ChatGPT conversation exposed no readable messages") == true {
                    errors[sessionId] = nil
                }
                webChatRecoveryNotesBySession[sessionId] = Self.waitingForWebTranscriptNote
                DiagnosticsLog.shared.record("session_history_not_ready", fields: [
                    "session": sessionId,
                    "code": "WEB_SELECTOR_FAILED",
                    "cachedRows": String(messagesBySession[sessionId, default: []].count)
                ], level: "WARN")
                return
            }
            if let transportError = error as? TransportError,
               hasUsableLocalHistory,
               transportError == .timeout || transportError == .disconnected || transportError == .offline {
                // This is a refresh failure, not a conversation failure. Preserve the
                // cached transcript and let the visible-session reconciler retry instead
                // of flashing a red error that disappears on the next successful poll.
                DiagnosticsLog.shared.record("session_refresh_deferred", fields: ["session": sessionId, "reason": transportError.localizedDescription], level: "WARN")
                return
            }
            errors[sessionId] = error.localizedDescription
            if route.runtimeId == "runtime.web" {
                webChatRecoveryNotesBySession[sessionId] = "历史正文同步失败：\(error.localizedDescription)。本地缓存已保留。"
            }
        }
    }

    private func refreshVisibleSessionStatus(_ sessionId: String, rejectEvidencePoorIdle: Bool = false) async -> RemoteSessionStatusSnapshot? {
        guard let route = routeForSession(sessionId), machine.state == .online, !isSuspended else { return nil }
        let requestStartedAt = Date()
        do {
            let snapshot = try await transport.sessionStatus(
                machineId: machine.id,
                runtimeId: route.runtimeId,
                instanceId: route.instanceId,
                sessionId: sessionId
            )
            guard machine.state == .online, !isSuspended else { return nil }
            if let metadata = snapshot.cliMetadata {
                await syncCLIStatusMetadata(metadata, for: sessionId)
            }
            let liveActivityAt = liveRunActivityAtBySession[sessionId]
            let remoteEvidenceAt = [snapshot.lastProgressAt, snapshot.lastActivityAt].compactMap { $0 }.max()
            let staleIdleSnapshot: Bool
            if snapshot.state == .idle, let liveActivityAt {
                // A poll that began before a newer live frame, or whose explicit remote
                // activity evidence predates that frame, cannot end the newer run.
                staleIdleSnapshot = liveActivityAt > requestStartedAt
                    || (remoteEvidenceAt.map { $0 < liveActivityAt } ?? rejectEvidencePoorIdle)
            } else {
                staleIdleSnapshot = false
            }
            if let index = sessions.firstIndex(where: { $0.id == sessionId }) {
                let current = sessions[index]
                var updated = current
                if let receivedBackgroundTaskStatus = snapshot.backgroundTaskStatus {
                    if current.backgroundTaskStatus == nil
                        || receivedBackgroundTaskStatus.observedAt > (current.backgroundTaskStatus?.observedAt ?? .distantPast) {
                        updated.backgroundTaskStatus = receivedBackgroundTaskStatus
                        updated.backgroundTaskStatusReceivedAt = Date()
                    }
                } else if (current.instanceId == "antigravity.desktop" || current.backgroundTaskStatus != nil),
                          requestStartedAt >= (current.backgroundTaskStatusReceivedAt ?? .distantPast) {
                    updated.backgroundTaskStatus = BackgroundTaskStatusSnapshot(
                        state: .unavailable,
                        observedAt: current.backgroundTaskStatus?.observedAt ?? .distantPast,
                        error: "后台任务状态未提供"
                    )
                    updated.backgroundTaskStatusReceivedAt = Date()
                }
                if !staleIdleSnapshot {
                    updated.state = snapshot.state
                    updated.lastProgressStatus = snapshot.lastProgressStatus
                    updated.lastProgressAt = snapshot.lastProgressAt
                }
                if let activity = snapshot.lastActivityAt {
                    updated.lastActivityAt = max(updated.lastActivityAt ?? updated.updatedAt, activity)
                }
                if updated != current {
                    sessions[index] = updated
                }
            }
            if route.runtimeId == "runtime.web", let browserConnected = snapshot.browserConnected {
                let previous = desktopBrowserConnected
                if previous != browserConnected { desktopBrowserConnected = browserConnected }
                desktopStatusUpdatedAt = Date()
                if !browserConnected {
                    systemTransportOfflineChannels.insert("browser-bridge")
                    recentSystemNotice = "电脑端 Agent 在线，但 Browser Bridge 已断开；RemoteAI 正在等待浏览器控制恢复。"
                } else {
                    let recovered = systemTransportOfflineChannels.remove("browser-bridge") != nil || previous == false
                    if recovered { recentSystemNotice = "电脑端 Browser Bridge 已恢复，当前会话正在补同步。" }
                }
            }
            if staleIdleSnapshot {
                DiagnosticsLog.shared.record("stale_session_idle_ignored", fields: [
                    "session": sessionId,
                    "liveActivityAt": liveActivityAt?.ISO8601Format() ?? "unknown",
                    "remoteEvidenceAt": remoteEvidenceAt?.ISO8601Format() ?? "missing",
                ], level: "WARN")
                // This poll is provably older than newer live activity. Ignore it
                // completely so it cannot create a false terminal transition or trigger
                // repeated authoritative history recovery while the newer run is active.
                return nil
            }
            if snapshot.state == .busy || snapshot.state == .waiting {
                if route.runtimeId == "runtime.web" { terminalWebRuns.remove(sessionId) }
                if let activeAt = Self.verifiedRunActivityAt(
                    lastProgressAt: snapshot.lastProgressAt,
                    lastActivityAt: snapshot.lastActivityAt
                ) {
                    markLiveRunActivity(sessionId: sessionId, at: activeAt)
                    // Run-state and lastActivityAt are already overlaid by
                    // displayedProjectConversations; polling must not rescan membership.
                }
                if let raw = snapshot.lastProgressStatus, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let label = route.runtimeId == "runtime.web" ? webProcessStatusLabel(raw) : processStatusLabel(for: raw)
                    if liveRunStatusBySession[sessionId] != label { liveRunStatusBySession[sessionId] = label }
                } else if liveRunStatusBySession[sessionId] == nil {
                    liveRunStatusBySession[sessionId] = route.runtimeId == "runtime.web"
                        ? "电脑端 ChatGPT 仍在运行…"
                        : "电脑端任务仍在运行…"
                }
            } else if snapshot.state == .idle || snapshot.state == .error {
                if route.runtimeId == "runtime.web" { terminalWebRuns.insert(sessionId) }
                // getSessionStatus is authoritative recovery evidence. If the live
                // GENERATION_STOPPED / MESSAGE_ADDED push was lost, do not leave the
                // old streaming placeholder or "正在生成回答" banner pinned forever.
                discardStreamingPlaceholder(sessionId: sessionId)
                if liveRunStatusBySession[sessionId] != nil { liveRunStatusBySession.removeValue(forKey: sessionId) }
                clearLiveRunActivity(sessionId: sessionId)
                await settleRunningToolRows(sessionId: sessionId)
            }
            if route.runtimeId == "runtime.web" {
                // SESSION_STATUS push is the fast path. The authoritative session-status
                // poll carries the same providerSurfaceIssue metadata so a phone that
                // was backgrounded or briefly disconnected still converges to the real
                // ChatGPT page state after reconnect.
                applyWebProviderSurfaceIssue(
                    sessionId: sessionId,
                    issue: snapshot.providerSurfaceIssue,
                    surfaceState: snapshot.providerSurfaceState
                        ?? "degraded",
                    statusObservedAt: snapshot.providerSurfaceObservedAt ?? snapshot.providerSurfaceIssue?.at,
                    requestStartedAt: requestStartedAt
                )
            }
            return snapshot
        } catch let error as TransportError where error == .disconnected || error == .timeout || error == .offline {
            markBackgroundTaskStatusUnavailable(sessionId, requestStartedAt: requestStartedAt)
            DiagnosticsLog.shared.record("session_status_deferred", fields: Self.diagnosticFields(for: error, adding: ["session": sessionId]), level: "WARN")
            return nil
        } catch {
            markBackgroundTaskStatusUnavailable(sessionId, requestStartedAt: requestStartedAt)
            DiagnosticsLog.shared.record("session_status_failed", fields: Self.diagnosticFields(for: error, adding: ["session": sessionId]), level: "WARN")
            return nil
        }
    }

    private func markBackgroundTaskStatusUnavailable(_ sessionId: String, requestStartedAt: Date) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        let currentSession = sessions[index]
        guard currentSession.instanceId == "antigravity.desktop" || currentSession.backgroundTaskStatus != nil else { return }
        guard requestStartedAt >= (currentSession.backgroundTaskStatusReceivedAt ?? .distantPast) else { return }
        sessions[index].backgroundTaskStatus = BackgroundTaskStatusSnapshot(
            state: .unavailable,
            observedAt: currentSession.backgroundTaskStatus?.observedAt ?? .distantPast,
            error: "后台任务状态暂不可用"
        )
        sessions[index].backgroundTaskStatusReceivedAt = Date()
    }

    /// Catch up a conversation that is currently visible on the phone. Websocket push
    /// remains the fast path; this bounded reconciliation is the safety net for a live
    /// event that was lost while the relay socket still looked connected. Active runs
    /// poll more frequently so a provider final/progress state appears without requiring
    /// the user to leave and reopen the chat.
    func synchronizeVisibleSession(_ sessionId: String, force: Bool = false) async {
        guard machine.state == .online, !isSuspended else { return }
        guard !sessionLoads.contains(sessionId) else { return }

        let sessionBeforeStatus = sessions.first(where: { $0.id == sessionId })
        let active = sessionBeforeStatus.map { $0.state == .busy || $0.state == .waiting } == true
            || liveRunStatusBySession[sessionId] != nil
        let knownActivityBeforeStatus = [
            sessionBeforeStatus?.lastActivityAt,
            sessionBeforeStatus?.updatedAt,
            liveRunActivityAtBySession[sessionId],
        ].compactMap { $0 }.max()
        let minimumInterval = active
            ? Self.activeVisibleSessionSyncMinimumInterval
            : Self.idleVisibleSessionSyncMinimumInterval
        let now = Date()
        if !force,
           let last = visibleSessionSyncAt[sessionId],
           now.timeIntervalSince(last) < minimumInterval {
            return
        }
        visibleSessionSyncAt[sessionId] = now

        // WebSocket push is the primary event path and the global 15-second sync-head
        // probe already detects a quiet cursor gap. Do not issue getChangesAfterCursor
        // on every 2.5-second visible-chat tick; only repair when lifecycle/stream state
        // says recovery is actually needed.
        let liveActivityBeforeRecovery = liveRunActivityAtBySession[sessionId]
        if force || syncState == "stale" || !incompleteAssistantStreams.isEmpty {
            await recoverDelta()
            guard machine.state == .online, !isSuspended, !deltaRecoveryInFlight else { return }
        }
        let recoveredLiveActivityDuringSync: Bool
        if let after = liveRunActivityAtBySession[sessionId] {
            recoveredLiveActivityDuringSync = liveActivityBeforeRecovery.map { after > $0 } ?? true
        } else {
            recoveredLiveActivityDuringSync = false
        }

        let remoteStatus = await refreshVisibleSessionStatus(sessionId, rejectEvidencePoorIdle: recoveredLiveActivityDuringSync)
        guard machine.state == .online, !isSuspended else { return }

        let terminalTransition = active
            && remoteStatus.map { $0.state == .idle || $0.state == .error } == true
        let stillActive = remoteStatus.map { $0.state == .busy || $0.state == .waiting } ?? active
        let remoteEvidenceAt = remoteStatus.flatMap { snapshot in
            [snapshot.lastProgressAt, snapshot.lastActivityAt].compactMap { $0 }.max()
        }
        // Older Agents omit updatedAt. Keep their existing terminal evidence as a
        // fallback so a newer final/activity timestamp can still recover history.
        // Current Agents use the exact remote revision path below and never compare
        // that server timestamp with the phone's catalog Date.
        let missedTerminalActivity = remoteStatus?.updatedAt == nil
            && !stillActive
            && remoteEvidenceAt.map { remoteAt in
                knownActivityBeforeStatus.map { remoteAt > $0 } ?? true
            } == true
        // Full history/DOM reconciliation is intentionally evidence-driven. Re-reading
        // and re-merging the latest 50 messages on a fixed 10/30-second timer makes long
        // contexts stutter even though push/cursor state is healthy. Reload only when:
        // - the user/lifecycle explicitly forces reconciliation,
        // - the prior authoritative history watermark was invalidated (for example a
        //   large cursor fast-forward clears it),
        // - an active run became terminal, so a missed final must be recovered, or
        // - status reports a different remote session revision than the last successful
        //   history read, including an ordinary idle catalog/message update.
        // updatedAt is a server revision token. The decision compares exact equality
        // with the revision last covered by a successful loadRecent; the phone and PC
        // clocks may be skewed, so their Date values are never ordered here.
        // An active Web chat can report a successful EMPTY history page before the
        // provider-identified older turns have reached the Agent. Without a bounded
        // retry this success watermark suppresses recovery until leaving/re-entering.
        let transcriptRows = messagesBySession[sessionId, default: []]
            .filter { $0.role == .user || $0.role == .assistant }
        let transcriptCount = transcriptRows.count
        let verifiedIdle = remoteStatus?.state == .idle
        let lastTranscriptRoleIsUser = verifiedIdle && transcriptRows.last?.role == .user
        // Missing historical Assistant turns also appear as adjacent user rows
        // even if the newest user already has a completed reply. A successful
        // cached read must not permanently suppress those older gaps.
        let hasAssistantGap = verifiedIdle && zip(transcriptRows, transcriptRows.dropFirst()).contains {
            $0.0.role == .user && $0.1.role == .user
        }
        let verifiedIdleEmptyRetry = !stillActive && transcriptCount == 0
            && verifiedReopenEmptyWebHistorySessions.contains(sessionId)
        let sparseCandidate = stillActive ? transcriptCount <= 1 : (lastTranscriptRoleIsUser || hasAssistantGap || verifiedIdleEmptyRetry)
        if !sparseCandidate || force {
            sparseWebHistoryRetryAt.removeValue(forKey: sessionId)
            sparseWebHistoryRetryCounts.removeValue(forKey: sessionId)
        }
        let sparseRetry = Self.sparseWebHistoryRetryDue(
            isWeb: routeForSession(sessionId)?.runtimeId == "runtime.web",
            isActive: stillActive,
            transcriptCount: transcriptCount,
            lastTranscriptRoleIsUser: lastTranscriptRoleIsUser,
            hasAssistantGap: hasAssistantGap,
            allowVerifiedIdleEmptyRetry: verifiedIdleEmptyRetry,
            lastSuccessfulHistoryAt: visibleSessionHistorySyncAt[sessionId],
            lastRetryAt: sparseWebHistoryRetryAt[sessionId],
            retryCount: sparseWebHistoryRetryCounts[sessionId] ?? 0,
            now: Date()
        )
        let historyDue = Self.visibleHistoryReloadDue(
            force: force,
            hasSuccessfulHistory: visibleSessionHistorySyncAt[sessionId] != nil,
            terminalTransition: terminalTransition,
            remoteStatusIsTerminal: remoteStatus.map { $0.state == .idle || $0.state == .error } ?? false,
            remoteRevision: remoteStatus?.updatedAt,
            lastSuccessfulRemoteRevision: visibleSessionHistoryRemoteRevision[sessionId]
        ) || missedTerminalActivity || sparseRetry
        if historyDue {
            if sparseRetry {
                sparseWebHistoryRetryAt[sessionId] = Date()
                sparseWebHistoryRetryCounts[sessionId, default: 0] += 1
            }
            await loadSession(sessionId, remoteRevision: remoteStatus?.updatedAt)
        }
    }

    func downloadMessageAttachmentFile(sessionId: String, attachment: MessageAttachment) async -> URL? {
        guard let attachmentId = attachment.attachmentId, attachmentId.hasPrefix("webasset-") else { return nil }
        guard machine.state == .online, !isSuspended, let route = routeForSession(sessionId) else { return nil }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let directory = documents.appendingPathComponent("Downloads", isDirectory: true)
        do {
            let downloaded = try await transport.downloadMessageAttachmentFile(
                machineId: machine.id,
                runtimeId: route.runtimeId,
                instanceId: route.instanceId,
                sessionId: sessionId,
                attachmentId: attachmentId,
                attachmentName: attachment.name,
                destinationDirectory: directory
            )
            DiagnosticsLog.shared.record("attachment_download_ready", fields: [
                "session": sessionId,
                "attachmentId": attachmentId,
                "sizeBytes": String(downloaded.sizeBytes),
            ])
            return downloaded.url
        } catch {
            var fields: [String: String] = [
                "session": sessionId,
                "attachmentId": attachmentId,
                "errorType": String(describing: type(of: error)),
            ]
            if let transportError = error as? TransportError {
                fields.merge(transportError.diagnosticFields) { _, new in new }
            }
            DiagnosticsLog.shared.record("attachment_download_failed", fields: fields, level: "WARN")
            return nil
        }
    }

    func loadMessageAttachmentData(sessionId: String, attachment: MessageAttachment) async -> Data? {
        guard let attachmentId = attachment.attachmentId, attachmentId.hasPrefix("webasset-") else { return nil }
        let cacheKey = "\(sessionId)|\(attachmentId)" as NSString
        if let cached = messageAttachmentCache.object(forKey: cacheKey) { return cached as Data }
        guard machine.state == .online, !isSuspended, let route = routeForSession(sessionId) else { return nil }
        do {
            let downloaded = try await transport.downloadMessageAttachment(
                machineId: machine.id,
                runtimeId: route.runtimeId,
                instanceId: route.instanceId,
                sessionId: sessionId,
                attachmentId: attachmentId,
                attachmentName: attachment.name
            )
            guard downloaded.data.count <= MessageAttachmentTransferPolicy.maxDownloadBytes else { return nil }
            if downloaded.data.count <= MessageAttachmentTransferPolicy.previewCacheBytes {
                messageAttachmentCache.setObject(downloaded.data as NSData, forKey: cacheKey, cost: downloaded.data.count)
                messageAttachmentCache.totalCostLimit = 40 * 1024 * 1024
            }
            return downloaded.data
        } catch {
            var fields: [String: String] = [
                "session": sessionId,
                "attachmentId": attachmentId,
                "errorType": String(describing: type(of: error)),
            ]
            if let transportError = error as? TransportError {
                fields.merge(transportError.diagnosticFields) { _, new in new }
            }
            DiagnosticsLog.shared.record("attachment_preview_failed", fields: fields, level: "WARN")
            return nil
        }
    }

    private func reconcileCLIRecentPaging(_ page: Page<ChatMessage>, sessionId: String) {
        if let before = page.beforeCursor {
            let recentIDs = Set(page.items.map(\.id))
            if var paging = cliHistoryPaging[sessionId],
               recentIDs.contains(paging.before.messageId) || !paging.recentIDs.isDisjoint(with: recentIDs) {
                // Only the server's row order can establish an earlier anchor.
                // A reread of the same tail cannot rewind a cursor below that tail.
                if before.messageId == paging.before.messageId {
                    if !page.hasMore { paging.hasMore = false }
                } else if recentIDs.contains(paging.before.messageId),
                          paging.visitedBeforeIDs.insert(before.messageId).inserted {
                    paging.before = before
                    paging.hasMore = page.hasMore
                }
                paging.recentIDs = recentIDs
                cliHistoryPaging[sessionId] = paging
            } else {
                // This is the first tail or it moved past the last observed one.
                // Page from here to fill the gap before continuing into cached rows.
                cliHistoryPaging[sessionId] = CLIHistoryPaging(before: before, hasMore: page.hasMore,
                    recentIDs: recentIDs, visitedBeforeIDs: [before.messageId])
            }
        }
        let hasMore = cliHistoryPaging[sessionId]?.hasMore ?? false
        if hasMoreBySession[sessionId] != hasMore { hasMoreBySession[sessionId] = hasMore }
    }

    func loadOlder(_ sessionId: String, authenticatedDetachedRead: Bool = false) async {
        guard olderMessageLoads.insert(sessionId).inserted else { return }
        defer { olderMessageLoads.remove(sessionId) }
        let generation = lifecycleGeneration
        guard let firstVisible = messagesBySession[sessionId]?.first else { return }
        let route = routeForSession(sessionId)
        let isCLIHistory = route?.runtimeId == "runtime.codex" || route?.runtimeId == "runtime.cloudcode"
        let isCLIRemoteRead = machine.state == .online && isCLIHistory
        let cliHistoryPagingRevision = cliHistoryPagingRevisionBySession[sessionId, default: 0]
        guard isCLIRemoteRead || hasMoreBySession[sessionId] != false else { return }
        let isWebRemoteRead = machine.state == .online && route?.runtimeId == "runtime.web"
        if isWebRemoteRead && (webOlderPageNeedsExplicitRetry.contains(sessionId)
                             || (webBindingDetachedSessions.contains(sessionId)
                                 && !authenticatedDetachedRead)) {
            // A detached Chat or a failed Provider page cannot be retried by
            // passive top-scroll; only the explicit resync path may re-arm it.
            hasMoreBySession[sessionId] = false
            if webBindingDetachedSessions.contains(sessionId) {
                webChatRecoveryNotesBySession[sessionId] =
                    "原 Chat 当前标签已断开；不能仅凭缓存游标读取更早消息。请先人工核验同 Project/Session 的网页身份。"
            }
            return
        }
        // Web cold-history pagination must begin at the oldest actual cached
        // Provider USER UUID, not an optimistic bubble, tool status, synthetic
        // Assistant prefix or historical local ID. The Windows adapter still
        // independently checks the matching durable message ID + timestamp.
        let before: MessageCursor
        if isWebRemoteRead {
            guard let providerUserAnchor = messagesBySession[sessionId]?.first(where: { message in
                message.sessionId == sessionId
                    && message.kind == .text && message.role == .user
                    && message.providerMessageId.flatMap { UUID(uuidString: $0) } != nil
            }) else {
                webOlderPageNeedsExplicitRetry.insert(sessionId)
                hasMoreBySession[sessionId] = false
                webChatRecoveryNotesBySession[sessionId] =
                    "旧历史读取缺少本 Chat 的可信 Provider User UUID 游标；不会用工具状态或本地消息冒充来源。请人工核验原 Chat 后重试。"
                return
            }
            before = providerUserAnchor.cursor
        } else if isCLIRemoteRead {
            // An optimistic or sparse cached row cannot anchor a remote page.
            guard let paging = cliHistoryPaging[sessionId], paging.hasMore else { return }
            before = paging.before
        } else {
            before = firstVisible.cursor
        }
        do {
            let previousMessageIDs: Set<String>
            if isWebRemoteRead {
                previousMessageIDs = Set(messagesBySession[sessionId, default: []].map(\.id))
            } else {
                previousMessageIDs = []
            }
            let page: Page<ChatMessage>
            if machine.state == .online, let route {
                page = try await transport.loadBefore(machineId: machine.id, runtimeId: route.runtimeId, instanceId: route.instanceId, sessionId: sessionId, before: before, limit: 40)
                guard generation == lifecycleGeneration, machine.state == .online, !isSuspended,
                      !isCLIHistory || cliHistoryPagingRevisionBySession[sessionId, default: 0] == cliHistoryPagingRevision
                else { return }
            } else {
                let local = try await cache.messagesBefore(sessionId: sessionId, before: firstVisible.cursor, limit: 40)
                page = Page(items: local, beforeCursor: local.first?.cursor, hasMore: local.count == 40)
            }
            await persistTranscriptMessages(page.items)
            if isCLIRemoteRead {
                guard generation == lifecycleGeneration, machine.state == .online, !isSuspended,
                      cliHistoryPagingRevisionBySession[sessionId, default: 0] == cliHistoryPagingRevision
                else { return }
            }
            if let route = routeForSession(sessionId), ["runtime.codex", "runtime.cloudcode"].contains(route.runtimeId) {
                await mergeCLIHistory(page.items, sessionId: sessionId)
            } else {
                merge(page.items, into: sessionId)
            }
            if isWebRemoteRead && !page.items.isEmpty
                && page.serverStartProven != true
                && page.items.allSatisfy({ previousMessageIDs.contains($0.id) }) {
                // Neither a replayed cached slice nor a stale server response
                // advances the oldest durable cursor. Stop passive retries.
                webOlderPageNeedsExplicitRetry.insert(sessionId)
                hasMoreBySession[sessionId] = false
                webChatRecoveryNotesBySession[sessionId] =
                    "旧历史分页未补入任何新的消息 ID；当前游标无法推进。原有缓存不丢弃，请核验原 Chat 后人工重试。"
                return
            }
            if isWebRemoteRead && page.serverStartProven == true {
                // The wire codec accepts this proof only from a versioned
                // authenticated Provider reply. A short Windows cache is not
                // enough to mark the original historical archive complete.
                webOlderPageNeedsExplicitRetry.remove(sessionId)
                if webChatRecoveryNotesBySession[sessionId]?.hasPrefix("旧历史") == true {
                    webChatRecoveryNotesBySession.removeValue(forKey: sessionId)
                }
                DiagnosticsLog.shared.record("web_history_provider_start_verified", fields: [
                    "session": sessionId, "rows": String(page.items.count)
                ])
            } else if isWebRemoteRead && page.items.isEmpty {
                webOlderPageNeedsExplicitRetry.insert(sessionId)
                webChatRecoveryNotesBySession[sessionId] = "旧历史分页返回空页，但尚无可核实的 Provider 历史起点证明；不能判定原 Assistant 已完整恢复。"
            }
            // Short cache pages remain nonterminal in the verified codec.
            // Only a true Provider start proof may terminate Web pagination.
            let historyHasMore = !webOlderPageNeedsExplicitRetry.contains(sessionId)
                && (page.hasMore || (isWebRemoteRead && page.serverStartProven != true && !page.items.isEmpty))
            if isCLIRemoteRead {
                // A new, disjoint recent page can reanchor history during this read.
                // Keep the merged rows but advance only the frontier we requested.
                if generation == lifecycleGeneration, machine.state == .online, !isSuspended,
                   cliHistoryPagingRevisionBySession[sessionId, default: 0] == cliHistoryPagingRevision,
                   var paging = cliHistoryPaging[sessionId], paging.before == before {
                    // Exact CLI cursors follow the server source order, even when
                    // the row's timestamp or ID sorts after the requested anchor.
                    if let next = page.beforeCursor,
                       paging.visitedBeforeIDs.insert(next.messageId).inserted {
                        paging.before = next
                        paging.hasMore = historyHasMore
                    } else {
                        paging.hasMore = false
                    }
                    cliHistoryPaging[sessionId] = paging
                    if hasMoreBySession[sessionId] != paging.hasMore { hasMoreBySession[sessionId] = paging.hasMore }
                }
            } else if !isCLIHistory || machine.state != .online {
                hasMoreBySession[sessionId] = historyHasMore
            }
            if sessions.first(where: { $0.id == sessionId })?.state != .error {
                errors[sessionId] = nil
            }
        } catch {
            if generation == lifecycleGeneration, !isSuspended {
                errors[sessionId] = error.localizedDescription
                if isWebRemoteRead {
                    webOlderPageNeedsExplicitRetry.insert(sessionId)
                    hasMoreBySession[sessionId] = false
                    webChatRecoveryNotesBySession[sessionId] = "旧历史读取失败：\(error.localizedDescription)。已保留缓存；请先核验原 Chat 网页身份，再由人工重新尝试。"
                }
            }
        }
    }

    private func cliSendRecordsKey(_ sessionId: String) -> String {
        "cli.sendRecords.\(machine.id).\(sessionId)"
    }

    func loadCLISendRecords(_ sessionId: String) async {
        guard cliSendRecords[sessionId] == nil else { return }
        let generation = lifecycleGeneration
        let machineId = machine.id
        let saved = (try? await cache.get([CLISendRecord].self, key: cliSendRecordsKey(sessionId))) ?? []
        guard generation == lifecycleGeneration, machine.id == machineId, cliSendRecords[sessionId] == nil else { return }
        // An interrupted app cannot certify an in-flight submission's outcome.
        cliSendRecords[sessionId] = saved.map { row in
            var row = row
            if row.state == .executing { row.state = .unknown }
            return row
        }
    }

    private func saveCLISendRecord(_ record: CLISendRecord, waitForPersistence: Bool = true) async {
        var rows = cliSendRecords[record.sessionId] ?? []
        if let index = rows.firstIndex(where: { $0.id == record.id }) { rows[index] = record }
        else { rows.append(record) }
        rows = Array(rows.sorted { $0.createdAt < $1.createdAt }.suffix(50))
        cliSendRecords[record.sessionId] = rows
        let key = cliSendRecordsKey(record.sessionId)
        let cache = self.cache
        let previous = cliSendRecordPersistenceTask
#if DEBUG
        let persistenceBarrier = waitForPersistence ? nil : cliSendRecordPersistenceBarrierForTesting
#endif
        let persistence = Task { @MainActor in
            await previous?.value
#if DEBUG
            if let persistenceBarrier { await persistenceBarrier() }
#endif
            do {
                try await self.putCachedValue(rows, key: key)
                if self.errors[record.sessionId]?.hasPrefix("本机发送记录未能保存") == true {
                    self.errors[record.sessionId] = nil
                }
                return true
            } catch {
                self.errors[record.sessionId] = Self.cliSendRecordPersistenceFailureMessage
                DiagnosticsLog.shared.record("cli_send_record_write_failed", fields: [
                    "key": key,
                    "errorType": String(describing: type(of: error))
                ], level: "WARN")
                return false
            }
        }
        cliSendRecordPersistenceTask = persistence
        if waitForPersistence { await persistence.value }
    }

    @discardableResult
    func send(text: String, runtimeId: String, instanceId: String, sessionId: String, attachments: [PendingAttachment] = [], model: String = "", reasoningEffort: String = "", commandId: UUID = UUID()) async -> Bool {
        let isCLI = runtimeId == "runtime.codex" || runtimeId == "runtime.cloudcode"
        let generation = lifecycleGeneration
        let machineId = machine.id
        var record: CLISendRecord?
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isCLI, (!trimmed.isEmpty || !attachments.isEmpty) {
            await loadCLISendRecords(sessionId)
            guard generation == lifecycleGeneration, machine.id == machineId, !isSuspended else { return false }
            let recordText = trimmed.isEmpty ? "附件（\(attachments.count) 个）" : trimmed
            record = cliSendRecords[sessionId]?.first { $0.id == commandId }
                ?? CLISendRecord(id: commandId, sessionId: sessionId, text: recordText, createdAt: Date(), nativeQueue: instanceId != "codex.remoteai" && instanceId != "cloudcode.remoteai", state: .executing)
            if record?.nativeQueue == true && runtimeId == "runtime.cloudcode" { record?.nativeInputMode = "native-inbox" }
            if let record { await saveCLISendRecord(record) }
        }
        guard generation == lifecycleGeneration, machine.id == machineId, !isSuspended else { return false }
        let accepted = await performSend(text: text, runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId, attachments: attachments, model: model, reasoningEffort: reasoningEffort, commandId: commandId)
        if var record, generation == lifecycleGeneration, machine.id == machineId, !isSuspended {
            record.state = commandStates[commandId] ?? .failed
            await saveCLISendRecord(record, waitForPersistence: !accepted)
            // Return the confirmed submission before reading native consumption
            // receipts. The composer's post-send status refresh and history load
            // already reconcile them; a slow read must not keep Send disabled.
        }
        return accepted
    }

    private func performSend(text: String, runtimeId: String, instanceId: String, sessionId: String, attachments: [PendingAttachment], model: String, reasoningEffort: String, commandId: UUID) async -> Bool {
        let isCLI = runtimeId == "runtime.codex" || runtimeId == "runtime.cloudcode"
        let nativeCLI = isCLI && instanceId != "codex.remoteai" && instanceId != "cloudcode.remoteai"
        if isCLI, let state = commandStates[commandId], state != .unknown {
            return state == .completed || state == .queued
        }
        if isCLI, commandStates[commandId] == .unknown {
            if interruptedCLIUploads[sessionId] != commandId || attachments.isEmpty {
                let draft = ChatMessage(id: commandId.uuidString, sessionId: sessionId, sequence: nil, role: .user, kind: .text, text: text, toolName: nil, toolStatus: nil, detail: nil, createdAt: Date())
                await retry(message: draft, runtimeId: runtimeId, instanceId: instanceId)
                return commandStates[commandId] == .completed || commandStates[commandId] == .queued
            }
            // No final send command was persisted. The interruption happened while
            // uploading the attachment, so replay the deterministic chunk IDs below
            // with this same commandId instead of reconciling a text-only draft.
            DiagnosticsLog.shared.record("cli_attachment_upload_replay_before_send", fields: [
                "runtime": runtimeId,
                "instance": instanceId,
                "session": sessionId,
                "commandId": commandId.uuidString,
                "attachmentCount": String(attachments.count),
            ])
        }
        guard commandSendsInFlight.insert(commandId).inserted else { return false }
        defer { commandSendsInFlight.remove(commandId) }
        guard sessionSendsInFlight.insert(sessionId).inserted else {
            DiagnosticsLog.shared.record("duplicate_send_in_flight_suppressed", fields: ["runtime": runtimeId, "session": sessionId])
            return false
        }
        defer { sessionSendsInFlight.remove(sessionId) }
        if isCLI { interruptedCLIUploads.removeValue(forKey: sessionId) }
        let generation = lifecycleGeneration
        let sendStartedAt = Date()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        DiagnosticsLog.shared.record("send_begin", fields: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "hasInput": String(!trimmed.isEmpty), "attachments": String(attachments.count), "commandId": commandId.uuidString])
        guard !trimmed.isEmpty || !attachments.isEmpty else { return false }
        guard attachments.count <= 8, attachments.allSatisfy({ $0.sizeBytes > 0 && $0.sizeBytes <= 20 * 1024 * 1024 }) else {
            errors[sessionId] = "最多一次发送 8 个附件，每个附件不能超过 20MB。"
            return false
        }
        let activeTransport = transport
        let activeMachineId = machine.id
        if machine.state != .online {
            // machine.state is a presentation snapshot and can lag a healthy socket by
            // one reconnect-monitor tick. Before rejecting an explicit user send, let an
            // already-connected Transport prove the authoritative Agent state. This is
            // especially important for attachment replay: the same operation/derived
            // chunk command IDs are idempotent, so a retry immediately after reconnect
            // must not be dropped merely because the UI still says Offline.
            var recoveredConnectedTransport = false
            if await activeTransport.isConnected {
                do {
                    let authenticatedSequence = try await activeTransport.latestSequence(machineId: activeMachineId)
                    guard generation == lifecycleGeneration,
                          transport === activeTransport,
                          machine.id == activeMachineId,
                          !isSuspended else { return false }
                    machine.state = .online
                    connectionPhase = .online
                    errors["connection"] = nil
                    await recoverDelta(freshLatestSequence: authenticatedSequence)
                    recoveredConnectedTransport = true
                    DiagnosticsLog.shared.record("send_stale_offline_recovered", fields: [
                        "runtime": runtimeId,
                        "instance": instanceId,
                        "session": sessionId,
                        "commandId": commandId.uuidString,
                    ])
                } catch {
                    DiagnosticsLog.shared.record("send_stale_offline_probe_failed", fields: Self.diagnosticFields(for: error, adding: [
                        "runtime": runtimeId,
                        "instance": instanceId,
                        "session": sessionId,
                        "commandId": commandId.uuidString,
                    ]), level: "WARN")
                }
            }
            guard recoveredConnectedTransport else {
                if !trimmed.isEmpty { try? await cache.saveDraft(trimmed, sessionId: sessionId) }
                errors[sessionId] = attachments.isEmpty
                    ? "PC Offline — draft saved. Tap Send after reconnecting."
                    : "PC Offline — 附件需要连接 Windows 后才能上传。"
                DiagnosticsLog.shared.record("send_offline", fields: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "commandId": commandId.uuidString], level: "WARN")
                return false
            }
        }

        commandStates[commandId] = .pending
        var messageCommandPersisted = false
        defer {
            if isCLI && dispatchedCLISends[sessionId] == commandId { dispatchedCLISends.removeValue(forKey: sessionId) }
        }
        do {
            var remoteAttachments: [RemoteAttachmentDescriptor] = []
            if !attachments.isEmpty {
                attachmentTransferBySession[sessionId] = AttachmentTransferProgress(completed: 0, total: attachments.count, name: attachments[0].name)
            }
            for (index, attachment) in attachments.enumerated() {
                try Task.checkCancellation()
                attachmentTransferBySession[sessionId] = AttachmentTransferProgress(completed: index, total: attachments.count, name: attachment.name)
                guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { throw CancellationError() }
                let remote = try await activeTransport.uploadAttachment(
                    machineId: activeMachineId,
                    runtimeId: runtimeId,
                    instanceId: instanceId,
                    sessionId: sessionId,
                    attachment: attachment,
                    operationId: commandId,
                    attachmentIndex: index
                )
                remoteAttachments.append(remote)
                attachmentTransferBySession[sessionId] = AttachmentTransferProgress(completed: index + 1, total: attachments.count, name: attachment.name)
            }
            try Task.checkCancellation()
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { throw CancellationError() }
            attachmentTransferBySession.removeValue(forKey: sessionId)

            let optimisticAttachments = remoteAttachments.map {
                MessageAttachment(
                    attachmentId: $0.attachmentId,
                    name: $0.name,
                    contentType: $0.contentType,
                    sizeBytes: $0.sizeBytes,
                    previewURL: nil,
                    downloadURL: nil
                )
            }
            // CLI instructions may wait in the original queue. Only authoritative
            // dispatch events/history should put them into the transcript.
            if !isCLI {
                let optimistic = ChatMessage(id: commandId.uuidString, sessionId: sessionId, sequence: nil, role: .user, kind: .text, text: trimmed, toolName: nil, toolStatus: nil, detail: nil, attachments: optimisticAttachments, createdAt: Date())
                merge([optimistic], into: sessionId)
                await persistTranscriptMessages([optimistic], runtimeId: runtimeId)
            }
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }

            var payload: [String: JSONValue] = ["text": .string(trimmed)]
            if !model.isEmpty { payload["model"] = .string(model) }
            if runtimeId == "runtime.codex", !reasoningEffort.isEmpty { payload["reasoningEffort"] = .string(reasoningEffort) }
            if !remoteAttachments.isEmpty { payload["attachmentIds"] = .array(remoteAttachments.map { .string($0.attachmentId) }) }
            let command = RemoteCommand.make(machineId: activeMachineId, runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId, action: "sendMessage", payload: payload, commandId: commandId)
            let pendingKey = Self.pendingCommandKey(commandId, machineId: activeMachineId)
            if isCLI {
                do { try await cache.put(command, key: pendingKey) }
                catch {
                    guard generation == lifecycleGeneration, machine.id == activeMachineId else { return false }
                    commandStates[commandId] = .failed
                    errors[sessionId] = "未能保存发送记录，消息尚未发出。请检查存储空间或缩短消息后再试。"
                    return false
                }
            } else {
                try? await cache.put(command, key: pendingKey)
            }
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else {
                if isCLI { try? await cache.remove(key: pendingKey) }
                return false
            }
            messageCommandPersisted = true
            if isCLI { dispatchedCLISends[sessionId] = commandId }
            commandStates[commandId] = .executing
            let finalState = try await activeTransport.send(command)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            commandStates[commandId] = finalState
            if finalState == .failed { throw TransportError.malformedData }
            if finalState == .queued {
                cliReceipts[sessionId] = "Windows 已将指令加入队列，尚未执行。"
            } else if nativeCLI {
                cliReceipts[sessionId] = CLISendRecord.pendingNativeLabel(runtimeId: runtimeId)
            } else {
                // A confirmed immediate send can be active before its start event
                // arrives. An enqueued instruction is not a new active turn.
                let confirmedSendAt = Date()
                setSessionState(sessionId, .busy)
                markLiveRunActivity(sessionId: sessionId, at: confirmedSendAt)
                liveRunStatusBySession[sessionId] = runtimeId == "runtime.web"
                    ? "已发送，等待 ChatGPT 响应…"
                    : "已发送，等待远端响应…"
                if runtimeId == "runtime.codex" || runtimeId == "runtime.cloudcode" {
                    cliReceipts[sessionId] = "Windows 已接收指令。"
                }
            }
            // A confirmed browser send is not the end of synchronization. Immediately
            // reconcile the authoritative event delta so a missed websocket user echo,
            // generation/progress event, or fast assistant final cannot leave the phone stale.
            if !isCLI {
                await recoverDelta()
            } else if !nativeCLI && finalState == .completed {
                Task { [weak self] in
                    guard let self,
                          generation == self.lifecycleGeneration,
                          self.transport === activeTransport,
                          self.machine.id == activeMachineId,
                          !self.isSuspended else { return }
                    await self.recoverDelta()
                    guard generation == self.lifecycleGeneration,
                          self.transport === activeTransport,
                          self.machine.id == activeMachineId,
                          !self.isSuspended else { return }
                    await self.loadCLIConversation(sessionId, preferCache: false)
                }
            }
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            if finalState != .queued { try? await cache.remove(key: Self.pendingCommandKey(commandId, machineId: activeMachineId)) }
            try? await cache.saveDraft("", sessionId: sessionId)
            if generation == lifecycleGeneration, !isSuspended { errors[sessionId] = nil }
            DiagnosticsLog.shared.record("send_ok", fields: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "commandId": commandId.uuidString, "state": finalState.rawValue, "durationMs": Self.durationMilliseconds(since: sendStartedAt)])
            return true
        } catch is CancellationError {
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            attachmentTransferBySession.removeValue(forKey: sessionId)
            if isCLI, messageCommandPersisted {
                commandStates[commandId] = .unknown
                cliReceipts[sessionId] = "发送等待已取消，原指令回执仍待确认；核对不会重复发送。"
                return false
            }
            commandStates[commandId] = .failed
            try? await cache.remove(key: Self.pendingCommandKey(commandId, machineId: activeMachineId))
            await removeOptimisticCommandMessage(commandId: commandId, sessionId: sessionId)
            errors[sessionId] = "Attachment upload cancelled before message delivery. The composer keeps your local text/files so you can send again."
            return false
        } catch let error as TransportError where Self.isRecoverableCommandTransportError(error) {
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            attachmentTransferBySession.removeValue(forKey: sessionId)
            if isCLI, !messageCommandPersisted, !attachments.isEmpty {
                interruptedCLIUploads[sessionId] = commandId
                commandStates[commandId] = .unknown
                errors[sessionId] = "附件上传中断，消息尚未发出。"
                return false
            }
            commandStates[commandId] = .unknown
            DiagnosticsLog.shared.record("send_transport_interrupted", fields: Self.diagnosticFields(for: error, adding: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "commandId": commandId.uuidString, "persisted": String(messageCommandPersisted)]), level: "WARN")

            // Once the exact send command has been persisted locally, replaying that same
            // commandId after a transport reconnect is safe: the Windows command registry
            // is idempotent, so a frame that reached the Agent before the 1006 cannot
            // create a duplicate provider turn. This also covers the opposite race where
            // the WebSocket died before the encrypted frame ever reached the Relay.
            if messageCommandPersisted,
               let persisted = try? await cache.get(RemoteCommand.self, key: Self.pendingCommandKey(commandId, machineId: activeMachineId)) {
                for (attempt, backoff) in Self.sendRecoveryBackoffNanoseconds.enumerated() {
                    if backoff > 0 { try? await Task.sleep(nanoseconds: backoff) }
                    guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
                    do {
                        if !(await activeTransport.isConnected) { try await activeTransport.connect() }
                        let authenticatedSequence = try await activeTransport.latestSequence(machineId: activeMachineId)
                        guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
                        machine.state = .online
                        connectionPhase = .online
                        errors["connection"] = nil
                        await recoverDelta(freshLatestSequence: authenticatedSequence)
                        guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
                        if isCLI, commandStates[commandId] == .completed || commandStates[commandId] == .queued { return true }
                        if isCLI, commandStates[commandId] == .failed { return false }
                        commandStates[commandId] = .executing
                        let replayedState: CommandState
                        if isCLI {
                            replayedState = try await activeTransport.reconcileCLISend(persisted) {
                                generation == self.lifecycleGeneration && self.transport === activeTransport
                                    && self.machine.id == activeMachineId && !self.isSuspended
                                    && self.commandStates[commandId] == .executing
                            }
                        } else { replayedState = try await activeTransport.send(persisted) }
                        guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
                        commandStates[commandId] = replayedState
                        if replayedState == .unknown { continue }
                        if replayedState == .failed { throw TransportError.malformedData }
                        if replayedState == .queued {
                            cliReceipts[sessionId] = "Windows 已将指令加入队列，尚未执行。"
                        } else if nativeCLI {
                            cliReceipts[sessionId] = CLISendRecord.pendingNativeLabel(runtimeId: runtimeId)
                        }
                        if !isCLI { await recoverDelta() }
                        if replayedState != .queued { try? await cache.remove(key: Self.pendingCommandKey(commandId, machineId: activeMachineId)) }
                        try? await cache.saveDraft("", sessionId: sessionId)
                        errors[sessionId] = nil
                        if !nativeCLI, replayedState != .queued, messagesBySession[sessionId, default: []].last?.role == .user {
                            let recoveredSendAt = Date()
                            setSessionState(sessionId, .busy)
                            markLiveRunActivity(sessionId: sessionId, at: recoveredSendAt)
                            liveRunStatusBySession[sessionId] = runtimeId == "runtime.web"
                                ? "连接已恢复，等待 ChatGPT 响应…"
                                : "连接已恢复，等待远端响应…"
                        }
                        DiagnosticsLog.shared.record("send_recovered_after_disconnect", fields: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "commandId": commandId.uuidString, "attempt": String(attempt + 1)])
                        return true
                    } catch let retryError as TransportError where Self.isRecoverableCommandTransportError(retryError) {
                        DiagnosticsLog.shared.record("send_reconnect_retry", fields: Self.diagnosticFields(for: retryError, adding: ["session": sessionId, "commandId": commandId.uuidString, "attempt": String(attempt + 1)]), level: "WARN")
                        continue
                    } catch {
                        guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
                        DiagnosticsLog.shared.record("send_reconnect_abort", fields: Self.diagnosticFields(for: error, adding: ["session": sessionId, "commandId": commandId.uuidString, "attempt": String(attempt + 1)]), level: "WARN")
                        if runtimeId == "runtime.codex" || runtimeId == "runtime.cloudcode" {
                            // Keep the actual receipt/submission error after status polling
                            // clears the transient banner. A failed reconciliation alone
                            // does not authorize a second submission or resolve delivery.
                            await recordCLIError(from: error, sessionId: sessionId, action: "sendMessage recovery", unknownDelivery: true)
                        }
                        break
                    }
                }
            }

            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            if isCLI {
                if commandStates[commandId] == .completed || commandStates[commandId] == .queued { return true }
                if commandStates[commandId] == .failed { return false }
                commandStates[commandId] = .unknown
            }
            errors[sessionId] = messageCommandPersisted
                ? "Connection dropped while sending. RemoteAI retried the same operation safely, but delivery is still unknown; Retry continues to use the same command ID."
                : "Attachment transfer was interrupted before message delivery was attempted. Retry from the composer reuses the same operation ID."
            DiagnosticsLog.shared.record("send_unknown_delivery", fields: Self.diagnosticFields(for: error, adding: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "commandId": commandId.uuidString, "persisted": String(messageCommandPersisted)]), level: "WARN")
            return false
        } catch let error as TransportError {
            if isCLI, isUnknownDelivery(error) || error == .malformedData {
                guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
                attachmentTransferBySession.removeValue(forKey: sessionId)
                commandStates[commandId] = .unknown
                errors[sessionId] = error.localizedDescription
                cliReceipts[sessionId] = "原指令的投递回执待确认；已保留编号，核对不会重复发送。"
                await recordCLIError(from: error, sessionId: sessionId, action: "sendMessage", unknownDelivery: true)
                return false
            }
            if Self.isUnknownWebSendOutcome(error, runtimeId: runtimeId) {
                guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
                attachmentTransferBySession.removeValue(forKey: sessionId)
                commandStates[commandId] = .unknown
                errors[sessionId] = "Delivery is unknown after the ChatGPT page changed. Retry replays the exact same command ID; RemoteAI will reconcile before any duplicate is allowed."
                DiagnosticsLog.shared.record("send_unknown_delivery", fields: Self.diagnosticFields(for: error, adding: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "commandId": commandId.uuidString]), level: "WARN")
                // Unknown delivery must never be resolved by blindly sending again. First
                // perform bounded read-only reconciliation: if the provider user turn is
                // already visible, loadSession matches it to the persisted command payload
                // and marks this exact command completed without another send side effect.
                await recoverDelta()
                for attempt in 0..<3 where commandStates[commandId] == .unknown {
                    do {
                        // The send path already knows the authoritative runtime/instance route.
                        // Do not depend on lazy session-route hydration here: a fresh phone can
                        // receive WEB_SEND_DELIVERY_UNKNOWN before that catalog has ever been
                        // expanded, and loadSession() would then return without issuing a remote
                        // history read. Read the exact session directly and reconcile only against
                        // that authoritative page, so a local optimistic bubble still cannot prove
                        // its own delivery.
                        let page = try await activeTransport.loadRecent(
                            machineId: activeMachineId,
                            runtimeId: runtimeId,
                            instanceId: instanceId,
                            sessionId: sessionId,
                            limit: 50
                        )
                        guard generation == lifecycleGeneration,
                              transport === activeTransport,
                              machine.id == activeMachineId,
                              !isSuspended else { return false }
                        await reconcilePendingUnknownCommands(with: page.items, sessionId: sessionId)
                        for remoteUser in page.items where remoteUser.role == .user {
                            await reconcileOptimisticUserEcho(remoteUser, sessionId: sessionId)
                        }
                        await persistTranscriptMessages(page.items, runtimeId: runtimeId)
                        merge(page.items, into: sessionId)
                        ensureSessionDescriptorExists(sessionId: sessionId, instanceId: instanceId, updatedAt: page.items.last?.createdAt ?? Date())
                        await settleRunStateIfAuthoritativeFinalExists(page.items, sessionId: sessionId)
                        hasMoreBySession[sessionId] = page.hasMore
                    } catch let reconcileError as TransportError where reconcileError == .disconnected || reconcileError == .timeout || reconcileError == .offline {
                        DiagnosticsLog.shared.record("send_reconcile_retry", fields: Self.diagnosticFields(for: reconcileError, adding: ["session": sessionId, "commandId": commandId.uuidString, "attempt": String(attempt + 1)]), level: "WARN")
                    } catch {
                        DiagnosticsLog.shared.record("send_reconcile_abort", fields: Self.diagnosticFields(for: error, adding: ["session": sessionId, "commandId": commandId.uuidString, "attempt": String(attempt + 1)]), level: "WARN")
                        break
                    }
                    if commandStates[commandId] == .completed { break }
                    if attempt < 2 { try? await Task.sleep(nanoseconds: 400_000_000) }
                }
                if commandStates[commandId] == .completed {
                    try? await cache.remove(key: Self.pendingCommandKey(commandId, machineId: activeMachineId))
                    try? await cache.saveDraft("", sessionId: sessionId)
                    errors[sessionId] = nil
                    // If reconciliation found only the committed provider user turn,
                    // keep the visible chat in active-poll mode until an authoritative
                    // assistant final arrives. If loadSession already found that final,
                    // its terminal state wins and must not be overwritten here.
                    if messagesBySession[sessionId, default: []].last?.role == .user {
                        setSessionState(sessionId, .busy)
                        markLiveRunActivity(sessionId: sessionId, at: Date())
                        liveRunStatusBySession[sessionId] = runtimeId == "runtime.web"
                            ? "已确认发送，等待 ChatGPT 响应…"
                            : "已确认发送，等待远端响应…"
                    }
                    DiagnosticsLog.shared.record("send_reconciled_delivery", fields: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "commandId": commandId.uuidString])
                    return true
                }
                return false
            }
            attachmentTransferBySession.removeValue(forKey: sessionId)
            commandStates[commandId] = .failed
            try? await cache.remove(key: Self.pendingCommandKey(commandId, machineId: activeMachineId))
            await removeOptimisticCommandMessage(commandId: commandId, sessionId: sessionId)
            if !trimmed.isEmpty { try? await cache.saveDraft(trimmed, sessionId: sessionId) }
            errors[sessionId] = error.localizedDescription
            await recordCLIError(from: error, sessionId: sessionId, action: "sendMessage", unknownDelivery: isUnknownDelivery(error))
            DiagnosticsLog.shared.record("send_failed", fields: Self.diagnosticFields(for: error, adding: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "commandId": commandId.uuidString]), level: "ERROR")
            return false
        } catch {
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            attachmentTransferBySession.removeValue(forKey: sessionId)
            commandStates[commandId] = .failed
            try? await cache.remove(key: Self.pendingCommandKey(commandId, machineId: activeMachineId))
            await removeOptimisticCommandMessage(commandId: commandId, sessionId: sessionId)
            if !trimmed.isEmpty { try? await cache.saveDraft(trimmed, sessionId: sessionId) }
            errors[sessionId] = error.localizedDescription
            await recordCLIError(from: error, sessionId: sessionId, action: "sendMessage", unknownDelivery: isUnknownDelivery(error))
            DiagnosticsLog.shared.record("send_failed", fields: Self.diagnosticFields(for: error, adding: ["runtime": runtimeId, "instance": instanceId, "session": sessionId, "commandId": commandId.uuidString]), level: "ERROR")
            return false
        }
    }

    func pendingCLIReceipt(runtimeId: String, instanceId: String, sessionId: String) async -> RemoteCommand? {
        let activeMachineId = machine.id
        let generation = lifecycleGeneration
        let commands = (try? await cache.values(RemoteCommand.self, keyPrefix: Self.pendingCommandPrefix(machineId: activeMachineId))) ?? []
        guard generation == lifecycleGeneration, machine.id == activeMachineId, !isSuspended else { return nil }
        let command = commands.filter {
            $0.action == "sendMessage" && $0.machineId == activeMachineId && $0.runtimeId == runtimeId
                && $0.instanceId == instanceId && $0.sessionId == sessionId
                && (runtimeId == "runtime.codex" || runtimeId == "runtime.cloudcode")
                && (commandStates[$0.commandId] == nil || commandStates[$0.commandId] == .unknown
                    || (commandStates[$0.commandId] == .executing && dispatchedCLISends[sessionId] == $0.commandId))
        }.sorted { $0.createdAt < $1.createdAt }.first
        if let command, commandStates[command.commandId] == nil { commandStates[command.commandId] = .unknown }
        return command
    }

    func retry(message: ChatMessage, runtimeId: String, instanceId: String, model: String = "") async {
        guard let commandId = UUID(uuidString: message.id) else { return }
        guard commandStates[commandId] == .unknown else { return }
        guard commandSendsInFlight.insert(commandId).inserted else { return }
        defer { commandSendsInFlight.remove(commandId) }
        guard machine.state == .online else {
            errors[message.sessionId] = "PC Offline — reconnect before retrying this unknown delivery."
            return
        }
        let generation = lifecycleGeneration
        let activeTransport = transport
        let activeMachineId = machine.id
        let isCLI = runtimeId == "runtime.codex" || runtimeId == "runtime.cloudcode"
        defer {
            if isCLI && dispatchedCLISends[message.sessionId] == commandId { dispatchedCLISends.removeValue(forKey: message.sessionId) }
        }
        do {
            let command: RemoteCommand
            if let stored = try? await cache.get(RemoteCommand.self, key: Self.pendingCommandKey(commandId, machineId: activeMachineId)) {
                command = stored
            } else {
                guard !message.text.contains("[Attachments:") else {
                    errors[message.sessionId] = "The saved attachment retry payload is unavailable. Refresh the conversation before sending anything again."
                    return
                }
                command = RemoteCommand.make(machineId: activeMachineId, runtimeId: runtimeId, instanceId: instanceId, sessionId: message.sessionId, action: "sendMessage", payload: ["text": .string(message.text)], commandId: commandId)
            }
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId,
                  !isSuspended, commandStates[commandId] == .unknown else { return }
            if isCLI {
                guard command.runtimeId == runtimeId, command.instanceId == instanceId,
                      command.sessionId == message.sessionId, command.machineId == activeMachineId else { return }
                dispatchedCLISends[message.sessionId] = commandId
            }
            commandStates[commandId] = .executing
            let finalState: CommandState
            if isCLI { finalState = try await activeTransport.reconcileCLISend(command, allowSubmissionIfMissing: false) }
            else { finalState = try await activeTransport.send(command) }
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return }
            commandStates[commandId] = finalState
            if finalState == .unknown {
                errors[message.sessionId] = "原指令的回执仍待确认，已查询 Windows；请同步历史后再核对，没有重复提交。"
                return
            }
            if finalState == .failed { throw TransportError.malformedData }
            if finalState == .queued {
                cliReceipts[message.sessionId] = "Windows 已将指令加入队列，尚未执行。"
            } else if isCLI && instanceId != "codex.remoteai" && instanceId != "cloudcode.remoteai" {
                cliReceipts[message.sessionId] = CLISendRecord.pendingNativeLabel(runtimeId: runtimeId)
            } else if isCLI {
                cliReceipts[message.sessionId] = "Windows 已接收指令。"
            }
            if finalState != .queued { try? await cache.remove(key: Self.pendingCommandKey(commandId, machineId: activeMachineId)) }
            errors[message.sessionId] = nil
            if isCLI {
                if let text = command.payload["text"]?.stringValue {
                    try? await cache.clearDraft(matching: text, sessionId: message.sessionId)
                }
                Task { @MainActor [weak self] in
                    guard let self, generation == self.lifecycleGeneration, self.transport === activeTransport,
                          self.machine.id == activeMachineId, !self.isSuspended else { return }
                    await self.loadSession(message.sessionId)
                }
                return
            }
            // A replayed command response proves the side effect result, but the replay
            // itself may not re-emit the original MESSAGE_ADDED event. Re-read the
            // authoritative session so optimistic UI/cache state converges as well.
            await loadSession(message.sessionId)
        } catch let error as TransportError where Self.isRecoverableCommandTransportError(error) {
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return }
            commandStates[commandId] = .unknown
            errors[message.sessionId] = "Windows 已接收或连接刚发生切换，RemoteAI 会继续使用同一个 command ID 查询最终结果，不会重复发送到 ChatGPT。"
        } catch {
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return }
            commandStates[commandId] = isUnknownDelivery(error) ? .unknown : .failed
            if !isUnknownDelivery(error) { try? await cache.remove(key: Self.pendingCommandKey(commandId, machineId: activeMachineId)) }
            errors[message.sessionId] = error.localizedDescription
        }
    }

    @discardableResult
    func stop(runtimeId: String, instanceId: String, sessionId: String) async -> Bool {
        if let inFlight = stopTasksBySession[sessionId] {
            return await inFlight.value
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performStop(runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId)
        }
        stopTasksBySession[sessionId] = task
        let result = await task.value
        stopTasksBySession.removeValue(forKey: sessionId)
        return result
    }

    private func performStop(runtimeId: String, instanceId: String, sessionId: String) async -> Bool {
        guard machine.state == .online else {
            errors[sessionId] = "PC Offline — stop will not be queued blindly."
            return false
        }
        let generation = lifecycleGeneration
        let activeTransport = transport
        let activeMachineId = machine.id
        stopRequestsPending.insert(sessionId)
        defer { stopRequestsPending.remove(sessionId) }
        let operationKey = "stop.\(runtimeId).\(instanceId).\(sessionId)"
        let commandId = await pendingOperationCommandId(key: operationKey, machineId: activeMachineId)
        guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
        let command = RemoteCommand.make(machineId: activeMachineId, runtimeId: runtimeId, instanceId: instanceId, sessionId: sessionId, action: "stopGeneration", commandId: commandId)
        commandStates[command.commandId] = .pending
        do {
            let receipt = try await activeTransport.requestStop(command)
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            // Receiving COMMAND_RESULT does not establish a terminal run state.
            // In particular, settled=false and stale-generation are not success.
            commandStates[command.commandId] = receipt.confirmed ? .completed : .acknowledged
            if !receipt.confirmed {
                // A definitive nonterminal reply is complete for this command.
                // Release its idempotency key so the next *user-initiated* Stop
                // can probe the current generation instead of replaying this
                // same acknowledged-but-unconfirmed response forever.
                // Transport-unknown delivery still retains its key in catch.
                await finishPendingOperation(key: operationKey, machineId: activeMachineId, expectedCommandId: commandId)
                errors[sessionId] = receipt.staleGeneration
                    ? "停止请求对应的生成已变化；没有停止新的生成。请核对当前网页状态。"
                    : "停止请求已送达，但执行端尚未确认停止。当前仍显示运行中；请检测网页状态后再操作。"
                DiagnosticsLog.shared.record("stop_unconfirmed", fields: [
                    "commandId": commandId.uuidString,
                    "session": sessionId,
                    "stopped": String(receipt.stopped),
                    "settled": String(receipt.settled),
                    "staleGeneration": String(receipt.staleGeneration),
                ], level: "WARN")
                return false
            }
            await finishPendingOperation(key: operationKey, machineId: activeMachineId, expectedCommandId: commandId)
            // A verified Stop is also an authoritative terminal recovery when
            // GENERATION_STOPPED was lost across Relay. Clear BOTH the session
            // state and the live-status marker or the UI continues to say Running.
            if runtimeId == "runtime.web" { terminalWebRuns.insert(sessionId) }
            setSessionState(sessionId, .idle)
            liveRunStatusBySession.removeValue(forKey: sessionId)
            clearLiveRunActivity(sessionId: sessionId)
            errors[sessionId] = nil
            DiagnosticsLog.shared.record("stop_confirmed", fields: [
                "commandId": commandId.uuidString,
                "session": sessionId,
                "runtime": runtimeId,
            ])
            return true
        } catch {
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return false }
            commandStates[command.commandId] = isUnknownDelivery(error) ? .unknown : .failed
            if !isUnknownDelivery(error) { await finishPendingOperation(key: operationKey, machineId: activeMachineId) }
            errors[sessionId] = error.localizedDescription
            return false
        }
    }

    func createSession(
        runtime: RuntimeDescriptor,
        instance: InstanceDescriptor,
        title: String,
        model: String = "",
        reasoningEffort: String = "",
        projectAlias: String? = nil,
        codexProjectPath: String? = nil,
        upstreamId: String? = nil,
        cliPermissionMode: String? = nil,
        cliAccountSlot: Int? = nil,
        cliAccountFingerprint: String? = nil
    ) async -> Bool {
        await createSessionWithResult(
            runtime: runtime, instance: instance, title: title, model: model,
            reasoningEffort: reasoningEffort, projectAlias: projectAlias, codexProjectPath: codexProjectPath,
            upstreamId: upstreamId, cliPermissionMode: cliPermissionMode,
            cliAccountSlot: cliAccountSlot, cliAccountFingerprint: cliAccountFingerprint
        ) != nil
    }

    func createSessionWithResult(
        runtime: RuntimeDescriptor,
        instance: InstanceDescriptor,
        title: String,
        model: String = "",
        reasoningEffort: String = "",
        projectAlias: String? = nil,
        codexProjectPath: String? = nil,
        upstreamId: String? = nil,
        cliPermissionMode: String? = nil,
        cliAccountSlot: Int? = nil,
        cliAccountFingerprint: String? = nil,
        cliApproveOnPhone: Bool = false
    ) async -> SessionDescriptor? {
        guard creatingSessions.insert(instance.id).inserted else { return nil }
        defer { creatingSessions.remove(instance.id) }
        let createStartedAt = Date()
        if instance.isManagedCLI && instance.runtimeId != runtime.id {
            errors[instance.id] = "会话类型与所选终端不匹配，请重新选择。"
            return nil
        }
        let cloudCodeCLI = runtime.kind == .cloudcode && runtime.id == "runtime.cloudcode" && instance.id == "cloudcode.remoteai"
        if cliApproveOnPhone && (!cloudCodeCLI || !["read-only", "workspace-write"].contains(cliPermissionMode ?? "")) {
            errors[instance.id] = "请为 Cloud Code 的手机审批选择项目权限。"
            return nil
        }
        let generation = lifecycleGeneration
        let effectiveTitle = title.isEmpty ? "New Session" : title
        var payload: [String: JSONValue] = [
            "title": .string(effectiveTitle)
        ]
        if let upstreamId { payload["upstreamId"] = .string(upstreamId) }
        if let cliAccountSlot, let cliAccountFingerprint {
            payload["accountSlot"] = .number(Double(cliAccountSlot))
            payload["accountFingerprint"] = .string(cliAccountFingerprint)
        }
        if instance.isManagedCLI {
            if cliApproveOnPhone {
                payload["nativeDesktop"] = .bool(false)
            } else if !reasoningEffort.isEmpty {
                payload["reasoningEffort"] = .string(reasoningEffort)
            }
            if let cliPermissionMode { payload["permissionMode"] = .string(cliPermissionMode) }
            if let codexProjectPath, !codexProjectPath.isEmpty { payload["projectPath"] = .string(codexProjectPath) }
        }
        if (runtime.kind == .codex || runtime.kind == .cloudcode || runtime.kind == .antigravity), !model.isEmpty {
            payload["model"] = .string(model)
        }
        if runtime.kind == .antigravity, let projectAlias, !projectAlias.isEmpty {
            payload["projectAlias"] = .string(projectAlias)
        }
        if runtime.kind == .codex {
            if !reasoningEffort.isEmpty { payload["reasoningEffort"] = .string(reasoningEffort) }
            // Explicitly use the existing CLI executor. Codex Desktop cannot
            // create an owner-bound native Thread through its follower IPC.
            payload["createMode"] = .string("cli")
            if let codexProjectPath, !codexProjectPath.isEmpty {
                payload["projectPath"] = .string(codexProjectPath)
            }
        }
        guard machine.state == .online else {
            errors[instance.id] = "PC Offline — new sessions are not queued automatically."
            return nil
        }
        let activeTransport = transport
        let activeMachineId = machine.id
        sessionRevisions[instance.id, default: 0] &+= 1
        // Keep the deployed account-slot key shape so an unresolved request with
        // an explicit account selection can still be retried after upgrade. For
        // unscoped CLI creates, upstream and permission mode also change the
        // actual request and therefore need their own intent key.
        let hasAccountSelection = cliAccountSlot != nil || cliAccountFingerprint != nil
        let operationBaseKey = "createSession.\(runtime.id).\(instance.id).\(effectiveTitle).\(model).\(reasoningEffort).\(projectAlias ?? codexProjectPath ?? "")"
        let needsUnscopedCLIIntentKey = !hasAccountSelection
            && (instance.isManagedCLI || upstreamId != nil || cliPermissionMode != nil)
        func selectionKey(for permission: String?) -> String {
            if hasAccountSelection {
                let fields = [upstreamId ?? "", cliAccountSlot.map { String($0) } ?? "",
                              cliAccountFingerprint ?? "", permission ?? ""]
                return operationBaseKey + ".selection." + fields.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
            }
            if needsUnscopedCLIIntentKey {
                let fields = [upstreamId ?? "", permission ?? ""]
                return operationBaseKey + ".selection-v2." + fields.map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
            }
            return operationBaseKey
        }
        let phonePermissions = ["read-only", "workspace-write"]
        let phoneSuffix = ".phone-approval"
        let operationKey = selectionKey(for: cliPermissionMode) + (cliApproveOnPhone ? phoneSuffix : "")
        do {
            if cloudCodeCLI {
                // An uncertain create cannot be replayed in another terminal mode.
                // Preserve the original desktop intent key for same-mode retries.
                let phoneKeys = phonePermissions.map { selectionKey(for: $0) + phoneSuffix }
                let desktopKeys = (["desktop", nil] + phonePermissions.map(Optional.some)).map { selectionKey(for: $0) }
                let alternatives = cliApproveOnPhone ? phoneKeys + desktopKeys : phoneKeys
                if try await cache.get(String.self, key: "pending.operation.\(activeMachineId).\(operationKey)") == nil {
                    for key in alternatives where key != operationKey {
                        if let pending = try await cache.get(String.self, key: "pending.operation.\(activeMachineId).\(key)"),
                           UUID(uuidString: pending) != nil {
                            errors[instance.id] = "上一次创建尚未确认。请先核对会话列表，或切回原来的确认方式重试。"
                            return nil
                        }
                    }
                }
            }
            if needsUnscopedCLIIntentKey {
                // Older builds did not persist which upstream was used for an
                // unscoped CLI create. Reusing that legacy key could replay a
                // different provider's result; minting a new one could duplicate
                // an already committed session. Stop and require directory
                // reconciliation instead of guessing either outcome.
                let legacyCacheKey = "pending.operation.\(activeMachineId).\(operationBaseKey)"
                let currentCacheKey = "pending.operation.\(activeMachineId).\(operationKey)"
                if let legacyPending = try? await cache.get(String.self, key: legacyCacheKey),
                   UUID(uuidString: legacyPending) != nil,
                   (try? await cache.get(String.self, key: currentCacheKey)) == nil {
                    legacyCreateKeysAwaitingDirectoryRefresh[instance.id, default: []].insert(legacyCacheKey)
                    errors[instance.id] = "An older CLI session creation is still unverified. Refresh the CLI session list and resolve it before creating another session; no new request was sent."
                    return nil
                }
            }
            let commandId: UUID
            if instance.isManagedCLI {
                do {
                    commandId = try await cache.pendingCLIKey("pending.operation.\(activeMachineId).\(operationKey)")
                } catch {
                    errors[instance.id] = "无法保存创建编号，尚未请求 Windows 创建会话。"
                    return nil
                }
            } else {
                commandId = await pendingOperationCommandId(key: operationKey, machineId: activeMachineId)
            }
            DiagnosticsLog.shared.record("cli_session_create_stage", fields: [
                "stage": "command_id_ready",
                "instance": instance.id,
                "elapsedMs": String(Int(Date().timeIntervalSince(createStartedAt) * 1000))
            ])
            guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }
            let createResult = try await activeTransport.createSession(machineId: activeMachineId, runtimeId: runtime.id, instanceId: instance.id, payload: payload, commandId: commandId)
            DiagnosticsLog.shared.record("cli_session_create_stage", fields: [
                "stage": "transport_returned",
                "instance": instance.id,
                "hasSession": String(createResult != nil),
                "elapsedMs": String(Int(Date().timeIntervalSince(createStartedAt) * 1000))
            ])
            if let created = createResult {
                guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }
                sessionRevisions[instance.id, default: 0] &+= 1
                if instance.isManagedCLI { cliDirectoryChanges[created.id] = Date() }
                sessions.removeAll { $0.id == created.id }
                sessions.insert(created, at: 0)
                if instance.isManagedCLI { focusCLISession(created.id) }
                errors[instance.id] = nil
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.finishPendingOperation(key: operationKey, machineId: activeMachineId, expectedCommandId: commandId)
                    DiagnosticsLog.shared.record("cli_session_create_stage", fields: [
                        "stage": "pending_operation_finished",
                        "instance": instance.id,
                        "elapsedMs": String(Int(Date().timeIntervalSince(createStartedAt) * 1000))
                    ])
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.persistMetadata()
                    DiagnosticsLog.shared.record("cli_session_create_stage", fields: [
                        "stage": "metadata_persisted",
                        "instance": instance.id,
                        "elapsedMs": String(Int(Date().timeIntervalSince(createStartedAt) * 1000))
                    ])
                }
                DiagnosticsLog.shared.record("cli_session_create_stage", fields: [
                    "stage": "metadata_persistence_scheduled",
                    "instance": instance.id,
                    "elapsedMs": String(Int(Date().timeIntervalSince(createStartedAt) * 1000))
                ])
                return created
            } else if activeTransport is MockTransport {
                guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }
                await finishPendingOperation(key: operationKey, machineId: activeMachineId, expectedCommandId: commandId)
                sessionRevisions[instance.id, default: 0] &+= 1
                let local = SessionDescriptor(id: UUID().uuidString, instanceId: instance.id, title: title.isEmpty ? (runtime.kind == .web || runtime.kind == .antigravity ? "New Chat" : "New Session") : title, state: .idle, updatedAt: Date())
                sessions.insert(local, at: 0)
                errors[instance.id] = nil
                await persistMetadata()
                return local
            } else {
                guard generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended else { return nil }
                // The command may have reached Windows even if the transport
                // cannot decode a Session. Do not claim success or discard the
                // original idempotency key; an explicit retry must reuse it.
                errors[instance.id] = "Chat creation outcome is unverified. No Chat identity returned; Retry uses the original command ID."
                return nil
            }
        } catch {
            DiagnosticsLog.shared.record("cli_session_create_stage", fields: [
                "stage": "failed",
                "instance": instance.id,
                "errorType": String(describing: type(of: error)),
                "elapsedMs": String(Int(Date().timeIntervalSince(createStartedAt) * 1000))
            ])
            if generation == lifecycleGeneration, transport === activeTransport, machine.id == activeMachineId, !isSuspended {
                let transportError = error as? TransportError
                if instance.isManagedCLI, isUnknownDelivery(error) || error is CancellationError
                    || transportError == .malformedData || transportError.map(Self.isRecoverableCommandTransportError) == true {
                    errors[instance.id] = "尚未确认 Windows 是否已创建会话。保持当前配置重试会沿用原编号。\n\(error.localizedDescription)"
                    return nil
                }
                if !isUnknownDelivery(error) { await finishPendingOperation(key: operationKey, machineId: activeMachineId) }
                errors[instance.id] = error.localizedDescription
            }
            return nil
        }
    }

    func savePairing(baseURL: URL, machineId: String, code: String) async throws {
        guard !pairingInProgress else {
            throw TransportError.remote("PAIRING_IN_PROGRESS", "A pairing attempt is already in progress.")
        }
        pairingInProgress = true
        defer { pairingInProgress = false }

        pairingStage = .preparing
        isSuspended = false
        lifecycleGeneration &+= 1
        restartAfterStart = false
        eventTask?.cancel()
        eventTask = nil
        healthTask?.cancel()
        healthTask = nil
        let monitorTask = stopConnectionMonitor()
        await transport.disconnect()
        await monitorTask?.value
        let previousMachineId = machine.id
        let result = try await RelayPairingClient().pair(baseURL: baseURL, machineId: machineId, pairingCode: code) { [weak self] stage in
            self?.pairingStage = stage
        }

        if previousMachineId != result.machineId {
            PairingKeyStore.deletePairing(machineId: previousMachineId)
        }

        // A successful pairing establishes a new authoritative machine identity.
        // Always clear connection-derived cache before reconnecting so an older cached
        // MachineMetadata cannot overwrite the just-paired machine during start().
        resetDesktopNetworkState()
        _ = await waitForPendingMetadataPersistence()
        try await cache.clearAll()
        visibleSessionLastRemoteHistoryRoles.removeAll()
        runtimes.removeAll()
        instances.removeAll()
        sessions.removeAll()
        focusedCLISessionId = nil
        messagesBySession.removeAll()
        cliSendRecords.removeAll()
        assistantStreams.removeAll()
        incompleteAssistantStreams.removeAll()
        streamingBuffers.removeAll()
        syncState = "unknown"
        lastOnlineHeadProbe = .distantPast
        webProjects.removeAll()
        projectConversationsByAlias.removeAll()
        projectNextCursorByAlias.removeAll()
        projectHasMoreByAlias.removeAll()
        webProjectsSnapshotState = nil
        projectConversationSnapshotStateByAlias.removeAll()
        projectConversationLoadingByAlias.removeAll()
        liveRunStatusBySession.removeAll()
        terminalWebRuns.removeAll()
        liveRunActivityAtBySession.removeAll()
        webProviderIssuesBySession.removeAll()
        webProviderSurfaceStateBySession.removeAll()
        webProviderSurfaceObservedAtBySession.removeAll()
        webProviderRecoveryObservedAtBySession.removeAll()
        webProviderStatusReceivedAtBySession.removeAll()
        webBindingDetachedSessions.removeAll()
        webChatBindingFaultAtBySession.removeAll()
        webOlderPageNeedsExplicitRetry.removeAll()
        verifiedReopenEmptyWebHistorySessions.removeAll()
        webProjectsSnapshotId = nil
        projectConversationSnapshotIds.removeAll()
        lastWebProjectsRefreshAt = nil
        hasLoadedWebProjects = false
        attachmentTransferBySession.removeAll()
        hasMoreBySession.removeAll()
        cliHistoryPaging.removeAll()
        commandStates.removeAll()
        errors.removeAll()
        tracker = SequenceTracker()
        eventReplayGuard = BoundedReplayGuard(capacity: 8192)
        refreshWebProjectsInFlight = false
        refreshWebProjectsQueued = false
        projectConversationRefreshes.removeAll()
        projectConversationRefreshQueued.removeAll()
        projectConversationPageLoads.removeAll()
        cancelRuntimeRefreshes()
        invalidateCLIWorkbench()
        sessionRefreshes.removeAll()
        pendingFullSessionRefreshes.removeAll()
        sessionLoads.removeAll()
        olderMessageLoads.removeAll()
        creatingWebProjects.removeAll()
        creatingWebConversations.removeAll()
        creatingSessions.removeAll()
        for task in stopTasksBySession.values { task.cancel() }
        stopTasksBySession.removeAll()
        commandSendsInFlight.removeAll()
        dispatchedCLISends.removeAll()
        interruptedCLIUploads.removeAll()
        metadataRefreshInFlight = false
        metadataRefreshQueued = false
        webProjectsRevision &+= 1
        projectConversationRevisions.removeAll()
        sessionRevisions.removeAll()
        cliDirectoryChanges.removeAll()
        cliDirectoryTombstones.removeAll()
        cliMissingDirectoryRows.removeAll()
        cliDirectoryRefreshRequests.removeAll()
        for task in cliDirectoryRefreshTasks.values { task.cancel() }
        cliDirectoryRefreshTasks.removeAll()

        let config = RemoteAIConfig(relayBaseURL: baseURL, machineId: result.machineId)
        config.saveMetadata()
        transport = CloudflareTransport(config: config)
        machine = MachineMetadata(id: result.machineId, name: machine.name, state: .connecting)
        isPaired = true
        errors["connection"] = nil

        // The normal transport may start only after the dedicated pairing socket has
        // completed and returned. Clear the gate before calling start(); otherwise
        // start() intentionally refuses to create a competing same-device websocket.
        pairingInProgress = false
        while startInProgress {
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        let authenticated = await start { [weak self] stage in
            self?.pairingStage = stage
        }
        guard authenticated else {
            throw TransportError.remote("PAIR_CONNECTED_BUT_OFFLINE", errors["connection"] ?? "Pairing succeeded, but the Windows service did not complete an authenticated connection.")
        }
        if machine.state != .online {
            DiagnosticsLog.shared.record("pairing_authenticated_reconnect_pending", fields: [
                "state": machine.state.rawValue,
                "phase": connectionPhase.rawValue,
            ], level: "WARN")
        }
        pairingStage = .completed
    }

    func draft(sessionId: String) async -> String { (try? await cache.draft(sessionId: sessionId)) ?? "" }
    func clearError(sessionId: String) {
        errors[sessionId] = nil
        webChatRecoveryFailureObservedBySession.removeValue(forKey: sessionId)
    }

    private func pendingOperationCommandId(key: String, machineId: String) async -> UUID {
        let cacheKey = "pending.operation.\(machineId).\(key)"
        if let raw = try? await cache.get(String.self, key: cacheKey), let id = UUID(uuidString: raw) { return id }
        let id = UUID()
        try? await cache.put(id.uuidString.lowercased(), key: cacheKey)
        return id
    }

    private func finishPendingOperation(key: String, machineId: String, expectedCommandId: UUID? = nil) async {
        let cacheKey = "pending.operation.\(machineId).\(key)"
        if let expectedCommandId {
            let raw = try? await cache.get(String.self, key: cacheKey)
            guard raw?.caseInsensitiveCompare(expectedCommandId.uuidString) == .orderedSame else { return }
        }
        try? await cache.remove(key: cacheKey)
    }

    private func reconcileLegacyCreatePendingKeys(instanceID: String) async {
        guard let keys = legacyCreateKeysAwaitingDirectoryRefresh.removeValue(forKey: instanceID) else { return }
        for key in keys { try? await cache.remove(key: key) }
    }

    private static func isUnknownWebSendOutcome(_ error: TransportError, runtimeId: String) -> Bool {
        guard case .remote(let code, let message) = error else { return false }
        if code == "WEB_SEND_DELIVERY_UNKNOWN" { return true }
        // Compatibility with the running pre-fix Windows Agent. Its Chrome async
        // listener can close after the provider accepted Send. The exact Chrome
        // signature is ambiguous, so read-only history reconciliation must win
        // over treating it as a definite failure or automatically replaying Send.
        guard runtimeId == "runtime.web", code == "WEB_SELECTOR_FAILED" else { return false }
        return message.range(of: "A listener indicated an asynchronous response by returning true", options: .caseInsensitive) != nil
            && message.range(of: "message channel closed before a response was received", options: .caseInsensitive) != nil
    }

    private func isUnknownDelivery(_ error: Error) -> Bool {
        guard let transportError = error as? TransportError else { return false }
        if transportError == .disconnected || transportError == .timeout { return true }
        if case .remote(let code, _) = transportError {
            return code == "WEB_SEND_DELIVERY_UNKNOWN" || code == "CREATE_SESSION_RESULT_UNVERIFIED" || code == "CLI_SEND_DELIVERY_UNKNOWN" || code == "CLI_RECEIPT_UNKNOWN"
        }
        return false
    }

    private func removeOptimisticCommandMessage(commandId: UUID, sessionId: String) async {
        let id = commandId.uuidString
        messagesBySession[sessionId]?.removeAll { $0.id.caseInsensitiveCompare(id) == .orderedSame && $0.sequence == nil }
        try? await cache.deleteMessage(id: id)
    }

    private func installEventConsumer() {
        eventTask?.cancel()
        let sourceTransport = transport
        let generation = lifecycleGeneration
        eventTask = Task { [weak self] in
            guard let self else { return }
            let stream = await sourceTransport.eventStream()
            for await event in stream {
                guard !Task.isCancelled,
                      generation == self.lifecycleGeneration,
                      !self.isSuspended,
                      self.transport === sourceTransport else { break }
                await self.ingest(event)
            }
        }
    }

    private func installHealthConsumer() {
        healthTask?.cancel()
        let sourceTransport = transport
        let generation = lifecycleGeneration
        healthTask = Task { [weak self] in
            guard let self else { return }
            let stream = await sourceTransport.healthStream()
            for await event in stream {
                guard !Task.isCancelled,
                      generation == self.lifecycleGeneration,
                      !self.isSuspended,
                      self.transport === sourceTransport else { break }
                self.applyTransportHealth(event)
            }
        }
    }

    private func startConnectionMonitor() {
        // This task is the sole owner of reconnect authentication probes. Never
        // replace it while a transport request may still be suspended in flight.
        guard connectionMonitorTask == nil else { return }
        let monitoredTransport = transport
        let generation = lifecycleGeneration
        let (wakeStream, wakeContinuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let monitorIdentity = UUID()
        connectionMonitorIdentity = monitorIdentity
        connectionMonitorWakeContinuation = wakeContinuation
        connectionMonitorTask = Task { [weak self] in
            defer {
                wakeContinuation.finish()
                if let self, self.connectionMonitorIdentity == monitorIdentity {
                    self.connectionMonitorIdentity = nil
                    self.connectionMonitorWakeContinuation = nil
                    self.connectionMonitorTask = nil
                }
            }
            var wakeIterator = wakeStream.makeAsyncIterator()
            var failures = 0
            while !Task.isCancelled {
                let delay = failures == 0 ? Self.connectionMonitorIntervalNanoseconds
                    : UInt64(min(30.0, pow(2.0, Double(min(failures, 5))))) * 1_000_000_000
                // Timer and health events share one newest-only buffer. An online
                // event during an authenticated request stays pending until that
                // request completes; a failure therefore retries without backoff.
                let timerTask = Task {
                    do { try await Task.sleep(nanoseconds: delay) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    _ = wakeContinuation.yield(())
                }
                let wake = await wakeIterator.next()
                timerTask.cancel()
                guard wake != nil,
                      !Task.isCancelled,
                      let self,
                      generation == self.lifecycleGeneration,
                      !self.isSuspended,
                      self.transport === monitoredTransport else { break }
                let isConnected = await monitoredTransport.isConnected
                guard !Task.isCancelled,
                      generation == self.lifecycleGeneration,
                      !self.isSuspended,
                      self.transport === monitoredTransport else { break }
                if !isConnected {
                    self.machine.state = .connecting
                    self.connectionPhase = .reconnecting
                    do {
                        try await monitoredTransport.connect()
                        guard !Task.isCancelled,
                              generation == self.lifecycleGeneration,
                              !self.isSuspended,
                              self.transport === monitoredTransport else {
                            await monitoredTransport.disconnect()
                            break
                        }
                        self.connectionPhase = .authenticating
                        let agentStatus = try await monitoredTransport.agentStatusSnapshot(machineId: self.machine.id)
                        guard !Task.isCancelled,
                              generation == self.lifecycleGeneration,
                              !self.isSuspended,
                              self.transport === monitoredTransport else {
                            await monitoredTransport.disconnect()
                            break
                        }
                        let authenticatedSequence = agentStatus.latestSequence
                        self.applyAgentStatusSnapshot(agentStatus)
                        self.machine.state = .online
                        failures = 0
                        self.connectionPhase = .online
                        self.errors["connection"] = nil
                        self.endTransientConnectionPresentation()
                        DiagnosticsLog.shared.record("connection_online", fields: ["sequence": String(authenticatedSequence), "source": "reconnect"])
                        self.scheduleWebProjectsRefreshAfterConnectivityRecovery(reason: "relay-reconnect")
                        // Reconcile the durable event gap before any catalog refresh. A
                        // reconnect must restore the active chat first; project/runtime
                        // metadata is lower priority and may be comparatively slow.
                        await self.recoverDelta(freshLatestSequence: authenticatedSequence)
                        guard !Task.isCancelled,
                              generation == self.lifecycleGeneration,
                              !self.isSuspended,
                              self.transport === monitoredTransport else { break }
                        await self.refreshMetadata()
                    } catch {
                        guard generation == self.lifecycleGeneration,
                              !self.isSuspended,
                              self.transport === monitoredTransport else { break }
                        self.applyConnectionFailure(error)
                        failures = min(failures + 1, 5)
                        if (error as? TransportError) == .pairingRequired { break }
                    }
                } else if self.machine.state != .online {
                    // The phone can remain connected to Relay while the Windows Agent
                    // reconnects. When Relay announces agent-online, authenticate over
                    // the retained socket instead of needlessly reopening WebSocket.
                    do {
                        self.connectionPhase = .authenticating
                        let agentStatus = try await monitoredTransport.agentStatusSnapshot(machineId: self.machine.id)
                        guard !Task.isCancelled,
                              generation == self.lifecycleGeneration,
                              !self.isSuspended,
                              self.transport === monitoredTransport else { break }
                        let authenticatedSequence = agentStatus.latestSequence
                        self.applyAgentStatusSnapshot(agentStatus)
                        self.machine.state = .online
                        failures = 0
                        self.connectionPhase = .online
                        self.errors["connection"] = nil
                        self.endTransientConnectionPresentation()
                        DiagnosticsLog.shared.record("connection_online", fields: ["sequence": String(authenticatedSequence), "source": "agent-recovered"])
                        self.scheduleWebProjectsRefreshAfterConnectivityRecovery(reason: "agent-recovered")
                        await self.recoverDelta(freshLatestSequence: authenticatedSequence)
                        guard !Task.isCancelled,
                              generation == self.lifecycleGeneration,
                              !self.isSuspended,
                              self.transport === monitoredTransport else { break }
                        await self.refreshMetadata()
                    } catch {
                        guard generation == self.lifecycleGeneration,
                              !self.isSuspended,
                              self.transport === monitoredTransport else { break }
                        self.applyConnectionFailure(error)
                        failures = min(failures + 1, 5)
                        if (error as? TransportError) == .pairingRequired { break }
                    }
                } else if self.machine.state == .online && Date().timeIntervalSince(self.lastOnlineHeadProbe) >= 15 {
                    await self.verifyOnlineSyncHead()
                }
            }
        }
    }

    @discardableResult
    private func stopConnectionMonitor() -> Task<Void, Never>? {
        connectionMonitorWakeContinuation?.finish()
        connectionMonitorWakeContinuation = nil
        let task = connectionMonitorTask
        task?.cancel()
        return task
    }

    private func applyConnectionFailure(_ error: Error) {
        syncState = "unknown"
        machine.state = .offline
        DiagnosticsLog.shared.record("connection_failure", fields: Self.diagnosticFields(for: error), level: "ERROR")
        if let transportError = error as? TransportError {
            switch transportError {
            case .pairingRequired:
                endTransientConnectionPresentation()
                isPaired = false
                connectionPhase = .pairingExpired
                errors["connection"] = "Pairing expired / Repair required — scan the current Windows pairing QR code."
                _ = stopConnectionMonitor()
            case .offline:
                desktopAgentConnected = false
                connectionPhase = .windowsOffline
                errors["connection"] = "Windows Agent offline — Relay is reachable but the RemoteAI Agent is not online."
            case .timeout:
                connectionPhase = .timedOut
                errors["connection"] = "Connection timed out — check Relay reachability and the Windows Agent."
            default:
                connectionPhase = .relayError
                errors["connection"] = transportError.localizedDescription
            }
        } else {
            connectionPhase = .relayError
            errors["connection"] = error.localizedDescription
        }
    }

    @discardableResult
    func cliAction(runtime: RuntimeDescriptor, instance: InstanceDescriptor, sessionId: String, action: String,
                   payload: [String: JSONValue] = [:], statusProbeTimeoutNanoseconds: UInt64? = nil) async -> Bool {
        guard machine.state == .online else { return false }
        let generation = lifecycleGeneration
        let activeTransport = transport
        let machineId = machine.id
        let key = "cli.\(sessionId).\(action).\(payload["requestId"]?.stringValue ?? "").\(payload["decision"]?.stringValue ?? "")"
        let isRead = action == "getSessionStatus"
        let commandId: UUID
        if isRead { commandId = UUID() }
        else { commandId = await pendingOperationCommandId(key: key, machineId: machineId) }
        do {
            let command = RemoteCommand.make(machineId: machineId, runtimeId: runtime.id, instanceId: instance.id,
                sessionId: sessionId, action: action, payload: payload, commandId: commandId)
            let statusTimeout = isRead ? statusProbeTimeoutNanoseconds : nil
            let response: CommandResponseEnvelope
            if let statusTimeout {
                response = try await activeTransport.execute(command, timeoutNanoseconds: statusTimeout)
            } else {
                response = try await activeTransport.execute(command)
            }
            guard generation == lifecycleGeneration, activeTransport === transport else { return false }
            guard response.ok else { throw TransportError.remote(response.error?.code ?? "CLI_ERROR", response.error?.message ?? "Command failed") }
            if statusTimeout != nil {
                guard let object = response.result?.objectValue else { throw TransportError.malformedData }
                await syncCLIStatusMetadata(object, for: sessionId)
                return true
            }
            if isRead, let object = response.result?.objectValue {
                await syncCLIStatusMetadata(object, for: sessionId)
                let pending = (try? await cache.values(RemoteCommand.self, keyPrefix: Self.pendingCommandPrefix(machineId: machineId))) ?? []
                await reconcilePendingCLISends(pending, sessionId: sessionId, generation: generation)
                await refreshCLISendReceipts(sessionId)
                // Cached global errors can load after the connection's online event.
                // This authenticated response proves transport recovery independently
                // of the CLI/provider state; cached event replay is not such proof.
                await markCLIErrorSourceRecovered("windows-agent")
                await markCLIErrorSourceRecovered("relay")
                // A successful status read resolves only that read's prior failure;
                // rejected sends/configuration and API failures retain their outcome.
                if var history = cliErrorHistoryBySession[sessionId] {
                    let at = Date().formatted(.iso8601)
                    for index in history.indices where history[index].source == "windows-agent"
                        && history[index].code == "INTERNAL_ERROR"
                        && history[index].message.hasPrefix("getSessionStatus:")
                        && !history[index].recovered {
                        history[index].recovered = true
                        history[index].recoveredAt = at
                        history[index].retrying = false
                    }
                    cliErrorHistoryBySession[sessionId] = history
                    try? await cache.put(history, key: "cli.errors.\(sessionId)")
                }
            }
            if !isRead {
                await finishPendingOperation(key: key, machineId: machineId, expectedCommandId: commandId)
                if action == "recoverCLISession" {
                    let result = response.result?.objectValue ?? [:]
                    if result["prepared"]?.boolValue == true {
                        let managedId = runtime.kind == .cloudcode ? "cloudcode.remoteai" : "codex.remoteai"
                        if let recoveredId = result["sessionId"]?.stringValue,
                           let summary = try? result["session"]?.decode(ServerSession.self),
                           summary.descriptor.id == recoveredId, summary.descriptor.instanceId == managedId {
                            let row = summary.descriptor
                            sessionRevisions[managedId, default: 0] &+= 1
                            sessions.removeAll { $0.id == row.id }
                            sessions.append(row)
                            sortSessionsCanonical()
                            if let metadata = row.cliMetadata { await syncCLIStatusMetadata(metadata, for: row.id) }
                            await persistMetadata()
                        } else {
                            // Legacy replies carried only the recovered ID; refresh the destination,
                            // not the original native instance or unrelated runtimes.
                            if !instances.contains(where: { $0.id == managedId && $0.runtimeId == runtime.id }) {
                                await refreshRuntime(runtime)
                            }
                            if let managed = instances.first(where: { $0.id == managedId && $0.runtimeId == runtime.id }) {
                                await refreshSessions(runtime: runtime, instance: managed, liveOnly: true)
                            }
                        }
                        cliReceipts[sessionId] = "恢复会话已准备，历史保留。请返回会话列表打开恢复会话，再明确发送新指令；尚未确认任务恢复。"
                    } else if result["connectionReset"]?.boolValue == true && result["processExitConfirmed"]?.boolValue == true {
                        cliReceipts[sessionId] = "旧受控进程退出已确认；历史与错误保留。请明确发送新指令验证恢复。"
                    } else {
                        cliReceipts[sessionId] = "Windows 已返回；恢复结果尚未确认，请刷新状态。"
                    }
                } else if action == "stopGeneration",
                          let cancelled = response.result?.objectValue?["cancelledInstructionCount"]?.intValue,
                          cancelled > 0 {
                    cliReceipts[sessionId] = "Windows 已丢弃 \(cancelled) 条排队指令；停止进度见任务状态。"
                } else { cliReceipts[sessionId] = "Windows 已接收操作；执行进度见上方任务状态。" }
            }
            errors[sessionId] = nil
            return true
        } catch {
            guard generation == lifecycleGeneration else { return false }
            let unknown = isUnknownDelivery(error)
            if !isRead && !unknown { await finishPendingOperation(key: key, machineId: machineId) }
            if !isRead { cliReceipts[sessionId] = unknown ? "回执未知；重试使用同一命令标识，不自动重发任务。" : "Windows 已明确拒绝本次操作；请查看错误原因。" }
            errors[sessionId] = error.localizedDescription
            await recordCLIError(from: error, sessionId: sessionId, action: action, unknownDelivery: unknown)
            return false
        }
    }

    func refreshCLIInputStatus(runtime: RuntimeDescriptor, instance: InstanceDescriptor, sessionId: String,
                               timeoutNanoseconds: UInt64 = 8_000_000_000) async -> Bool {
        guard !isSuspended, !Task.isCancelled else { return false }
        let generation = lifecycleGeneration
        let machineId = machine.id
        // Read the current route without waiting for earlier sends to be reconciled.
        guard await cliAction(runtime: runtime, instance: instance, sessionId: sessionId,
            action: "getSessionStatus", statusProbeTimeoutNanoseconds: timeoutNanoseconds) else { return false }
        return generation == lifecycleGeneration && machine.id == machineId
            && machine.state == .online && !isSuspended && !Task.isCancelled
    }

    func waitForNativeCLIInputReady(
        runtime: RuntimeDescriptor,
        instance: InstanceDescriptor,
        sessionId: String,
        maxPolls: Int = 12
    ) async -> Bool {
        let generation = lifecycleGeneration
        let machineId = machine.id
        let polls = max(1, min(maxPolls, 20))
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        for attempt in 0..<polls {
            guard generation == lifecycleGeneration, machine.id == machineId,
                  machine.state == .online, !isSuspended, !Task.isCancelled else { return false }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0,
                  await refreshCLIInputStatus(runtime: runtime, instance: instance, sessionId: sessionId,
                    timeoutNanoseconds: UInt64(remaining * 1_000_000_000)) else { return false }
            guard generation == lifecycleGeneration, machine.id == machineId,
                  machine.state == .online, !isSuspended, !Task.isCancelled else { return false }
            let directory = sessions.first(where: { $0.id == sessionId })?.cliMetadata ?? [:]
            let metadata = CLISessionDirectory.latestMetadata(directory, cached: cliStatus[sessionId])
            if metadata["controlMode"]?.stringValue == "managed" { return true }
            if CLIComposerPolicy.canSendNative(runtimeId: runtime.id, metadata: metadata) { return true }
            guard metadata["desktopNative"]?.boolValue == true,
                  metadata["controlMode"]?.stringValue == "native-starting",
                  metadata["providerError"]?.objectValue?["code"]?.stringValue != "NATIVE_LAUNCH_UNCONFIRMED" else { return false }
            if attempt + 1 < polls {
                let delay = min(0.75, deadline - ProcessInfo.processInfo.systemUptime)
                guard delay > 0 else { return false }
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return false }
            }
        }
        return false
    }

    private func recordCLIError(from error: Error, sessionId: String?, action: String, unknownDelivery: Bool = false) async {
        let meta = sessionId.flatMap { sid in cliStatus[sid] ?? sessions.first(where: { $0.id == sid })?.cliMetadata }
        let model = meta?["effectiveModel"]?.stringValue ?? meta?["model"]?.stringValue
        let host = meta?["upstreamHost"]?.stringValue
        let label = meta?["upstreamLabel"]?.stringValue
        var code = unknownDelivery ? "CLI_SEND_DELIVERY_UNKNOWN" : "CLI_ACTION_FAILED"
        var source = "windows-agent"
        var needsManual = unknownDelivery
        if let transportError = error as? TransportError {
            switch transportError {
            case .offline:
                code = "WINDOWS_AGENT_OFFLINE"; source = "windows-agent"
            case .disconnected:
                code = "RELAY_DISCONNECTED"; source = "relay"
            case .timeout:
                code = "REQUEST_TIMEOUT"; source = "relay"
            case .remote(let remoteCode, _):
                code = remoteCode
                if remoteCode.hasPrefix("HTTP_") || remoteCode == "PROVIDER_RATE_LIMITED" || remoteCode == "PROVIDER_UNAVAILABLE" {
                    source = "model-api"
                    needsManual = ["HTTP_401", "HTTP_402", "HTTP_403"].contains(remoteCode)
                } else if remoteCode.hasPrefix("CLI_") {
                    source = "cli"
                }
            default:
                break
            }
        }
        let record = CLIErrorRecord.make(
            code: code,
            message: "\(action): \(error.localizedDescription)",
            sessionId: sessionId,
            model: model,
            upstreamHost: host,
            upstreamLabel: label,
            source: source,
            needsManualAction: needsManual
        )
        await appendCLIErrorRecord(record, for: sessionId)
    }

    private func appendCLIErrorRecord(_ record: CLIErrorRecord, for sessionId: String?) async {
        if let sessionId {
            var rows = cliErrorHistoryBySession[sessionId] ?? []
            if let idx = rows.firstIndex(where: { $0.id == record.id }) {
                rows[idx] = record
            } else {
                rows.append(record)
            }
            rows = Array(rows.suffix(100))
            cliErrorHistoryBySession[sessionId] = rows
            try? await cache.put(rows, key: "cli.errors.\(sessionId)")
        } else {
            var rows = globalTransportErrors
            if let idx = rows.firstIndex(where: { $0.id == record.id }) {
                rows[idx] = record
            } else {
                rows.append(record)
            }
            rows = Array(rows.suffix(50))
            globalTransportErrors = rows
            try? await cache.put(rows, key: "cli.global.errors")
        }
    }

    private func markCLIErrorSourceRecovered(_ source: String) async {
        let nowStr = Date().formatted(.iso8601)
        var changed = false
        for idx in globalTransportErrors.indices where globalTransportErrors[idx].source == source && !globalTransportErrors[idx].recovered {
            globalTransportErrors[idx].recovered = true
            globalTransportErrors[idx].retrying = false
            globalTransportErrors[idx].recoveredAt = nowStr
            changed = true
        }
        if changed {
            try? await cache.put(globalTransportErrors, key: "cli.global.errors")
        }
    }

    private static func cliObservationDate(_ metadata: [String: JSONValue]) -> Date {
        CLIDirectoryMerge.observationDate(metadata)
    }

    private func syncCLIStatusMetadata(_ payload: [String: JSONValue], for sessionId: String) async {
        // Durable deltas may replay older CLI_STATUS after a current list/status.
        // Keep the newer process identity and task state in that case.
        let incomingDate = Self.cliObservationDate(payload)
        if let known = cliStatus[sessionId] ?? sessions.first(where: { $0.id == sessionId })?.cliMetadata,
           Self.cliObservationDate(known) > incomingDate { return }
        // A fresh authenticated status resolves this session's transport error,
        // independently of the provider errors retained below.
        if var errors = cliErrorHistoryBySession[sessionId] {
            let at = Date().formatted(.iso8601)
            for index in errors.indices where ["windows-agent", "relay", "phone-network"].contains(errors[index].source)
                && ["WINDOWS_AGENT_OFFLINE", "RELAY_DISCONNECTED", "NETWORK_DISCONNECTED", "REQUEST_TIMEOUT"].contains(errors[index].code)
                && !errors[index].recovered {
                errors[index].recovered = true
                errors[index].recoveredAt = at
                errors[index].retrying = false
            }
            cliErrorHistoryBySession[sessionId] = errors
            try? await cache.put(errors, key: "cli.errors.\(sessionId)")
        }
        var merged = cliStatus[sessionId] ?? sessions.first(where: { $0.id == sessionId })?.cliMetadata ?? [:]
        merged.merge(payload) { _, new in new }
        cliStatus[sessionId] = merged
        if let index = sessions.firstIndex(where: { $0.id == sessionId }) {
            sessions[index].cliMetadata = merged
            if let model = merged["effectiveModel"]?.stringValue ?? merged["model"]?.stringValue {
                sessions[index].modelId = model
            }
            if let stateStr = merged["cliState"]?.stringValue {
                let mapped: SessionState
                switch stateStr {
                case "running", "calling_tool", "initializing": mapped = .busy
                case "waiting_approval", "waiting_user": mapped = .waiting
                case "failed", "rate_limited": mapped = .error
                case "unknown": mapped = .unknown
                default: mapped = .idle
                }
                sessions[index].state = mapped
            }
        }
        try? await cache.put(merged, key: "cli.status.\(sessionId)")
        if let historyArray = merged["errorHistory"]?.arrayValue {
            let fallbackModel = merged["effectiveModel"]?.stringValue ?? merged["model"]?.stringValue
            let fallbackHost = merged["upstreamHost"]?.stringValue
            let fallbackLabel = merged["upstreamLabel"]?.stringValue
            var existing = cliErrorHistoryBySession[sessionId] ?? []
            for item in historyArray {
                guard let obj = item.objectValue else { continue }
                let parsed = CLIErrorRecord.fromJSON(obj, fallbackSessionId: sessionId, fallbackModel: fallbackModel, fallbackHost: fallbackHost, fallbackLabel: fallbackLabel)
                if let idx = existing.firstIndex(where: { $0.id == parsed.id }) {
                    existing[idx] = parsed
                } else {
                    existing.append(parsed)
                }
            }
            let capped = Array(existing.suffix(100))
            cliErrorHistoryBySession[sessionId] = capped
            try? await cache.put(capped, key: "cli.errors.\(sessionId)")
        }
    }

    @discardableResult
    func cliUpstreamAction(
        runtime: RuntimeDescriptor,
        instance: InstanceDescriptor,
        action: String,
        payload: [String: JSONValue] = [:],
        operationId: UUID? = nil
    ) async -> CLIUpstreamActionOutcome {
        let errorKey = "cliManagement.\(instance.id)"
        let allowedActions: Set<String> = [
            "listCLIUpstreams",
            "saveCLIUpstream",
            "deleteCLIUpstream",
            "testCLIUpstream",
            "refreshCLIUpstreamModels",
        ]
        guard allowedActions.contains(action), instance.isManagedCLI else {
            let message = "此 Windows CLI 实例不支持中转站管理。"
            errors[errorKey] = message
            return CLIUpstreamActionOutcome(result: nil, errorMessage: message, deliveryUnknown: false)
        }
        let matchingRuntime = (instance.id == "cloudcode.remoteai" && runtime.kind == .cloudcode)
            || (instance.id == "codex.remoteai" && runtime.kind == .codex)
        guard matchingRuntime else {
            let message = "CLI 实例与运行时不匹配。"
            errors[errorKey] = message
            return CLIUpstreamActionOutcome(result: nil, errorMessage: message, deliveryUnknown: false)
        }
        let isRead = action == "listCLIUpstreams"
        let outdatedCatalog = CLIUpstreamActionOutcome(result: nil,
            errorMessage: "电脑的模型配置状态已变化，请重新读取。", deliveryUnknown: false)
        if isRead, Task.isCancelled || pairingInProgress || isSuspended { return outdatedCatalog }
        let requiresOperationId = ["saveCLIUpstream", "deleteCLIUpstream"].contains(action)
        guard !requiresOperationId || operationId != nil else {
            let message = "操作标识缺失，未发送请求。"
            errors[errorKey] = message
            return CLIUpstreamActionOutcome(result: nil, errorMessage: message, deliveryUnknown: false)
        }
        guard machine.state == .online else {
            let message = "Windows Agent 当前离线；未发送操作。"
            errors[errorKey] = message
            return CLIUpstreamActionOutcome(result: nil, errorMessage: message, deliveryUnknown: false)
        }

        let generation = lifecycleGeneration
        let activeTransport = transport
        let machineId = machine.id
        let catalogRevision = instances.first(where: { $0.id == instance.id })?.config["upstreamCatalogRevision"]
        // Only the stable, random operation identifier is stored as a pending
        // key. The station URL and credential remain in the encrypted request.
        let operationKey = operationId.map {
            "cli-upstream.\(instance.id).\(action).\($0.uuidString.lowercased())"
        }
        let commandId: UUID
        if let operationKey {
            commandId = await pendingOperationCommandId(key: operationKey, machineId: machineId)
        } else {
            commandId = UUID()
        }

        do {
            let response = try await activeTransport.execute(.make(
                machineId: machineId,
                runtimeId: runtime.id,
                instanceId: instance.id,
                sessionId: nil,
                action: action,
                payload: payload,
                commandId: commandId
            ))
            guard generation == lifecycleGeneration, activeTransport === transport else {
                if isRead { return outdatedCatalog }
                let message = "连接状态已变化，操作结果未知。请使用相同内容重试。"
                errors[errorKey] = message
                return CLIUpstreamActionOutcome(result: nil, errorMessage: message, deliveryUnknown: true)
            }
            if isRead {
                guard !Task.isCancelled, !pairingInProgress, !isSuspended, machine.state == .online,
                      let current = instances.first(where: { $0.id == instance.id && $0.runtimeId == runtime.id }),
                      current.config["upstreamCatalogRevision"] == catalogRevision else { return outdatedCatalog }
            }
            guard response.ok else {
                throw TransportError.remote(response.error?.code ?? "CLI_ERROR", response.error?.message ?? "Command failed")
            }
            if let operationKey {
                await finishPendingOperation(key: operationKey, machineId: machineId, expectedCommandId: commandId)
            }
            errors[errorKey] = nil
            let upstreamsValue = response.result?.objectValue?["upstreams"]
                ?? (isRead && (try? response.result?.decode([CLIUpstream].self)) != nil ? response.result : nil)
            if let upstreamsValue, let idx = instances.firstIndex(where: { $0.id == instance.id }) {
                var updated = instances[idx]
                updated.config["upstreamCatalog"] = upstreamsValue
                instances[idx] = updated
                if isRead {
                    // The Windows response is ready to use. Drain this local
                    // cache write through the existing queue on suspension.
                    _ = scheduleMetadataPersistence()
                } else {
                    await persistMetadata()
                }
            }
            upstreamCatalogRevision &+= 1
            // A read already receives the authoritative catalog. Refresh the
            // runtime only after mutations that may change related metadata.
            if !isRead { await refreshRuntime(runtime) }
            return CLIUpstreamActionOutcome(result: response.result, errorMessage: nil, deliveryUnknown: false)
        } catch {
            if isRead, Task.isCancelled || generation != lifecycleGeneration || pairingInProgress || isSuspended {
                return outdatedCatalog
            }
            guard generation == lifecycleGeneration else {
                let message = "连接状态已变化，操作结果未知。请使用相同内容重试。"
                errors[errorKey] = message
                return CLIUpstreamActionOutcome(result: nil, errorMessage: message, deliveryUnknown: true)
            }
            let unknown = isUnknownDelivery(error)
            if !isRead, !unknown, let operationKey {
                await finishPendingOperation(key: operationKey, machineId: machineId)
            }
            let message: String
            if let transportError = error as? TransportError, case .remote(let code, let remoteMsg) = transportError {
                let safeMsg = CLIErrorRecord.redactSensitiveText(remoteMsg)
                message = safeMsg.isEmpty ? "Windows Agent 返回错误（\(code)）。" : "\(safeMsg)（\(code)）"
            } else if unknown {
                message = "连接中断，操作结果未知。请使用相同内容重试。"
            } else {
                message = "操作未完成，请检查连接和输入后重试。"
            }
            errors[errorKey] = message
            return CLIUpstreamActionOutcome(result: nil, errorMessage: message, deliveryUnknown: unknown)
        }
    }

    private func cancelRuntimeRefreshes() {
        for refresh in runtimeRefreshes.values { refresh.task.cancel() }
        runtimeRefreshes.removeAll()
    }

    @discardableResult
    func refreshRuntime(_ runtime: RuntimeDescriptor) async -> Bool {
        guard machine.state == .online, !isSuspended else { return false }
        if let refresh = runtimeRefreshes[runtime.id] { return await refresh.task.value }
        let id = UUID()
        let task = Task<Bool, Never> { [weak self] in
            guard let self else { return false }
            defer {
                if self.runtimeRefreshes[runtime.id]?.id == id { self.runtimeRefreshes.removeValue(forKey: runtime.id) }
            }
            return await self.loadRuntimeInstances(runtime)
        }
        runtimeRefreshes[runtime.id] = (id, task)
        return await task.value
    }

    private func loadRuntimeInstances(_ runtime: RuntimeDescriptor) async -> Bool {
        let generation = lifecycleGeneration
        let activeTransport = transport
        let activeMachineId = machine.id
        guard !Task.isCancelled, machine.state == .online, !isSuspended else { return false }
        do {
            let rows = try await activeTransport.listInstances(machineId: activeMachineId, runtimeId: runtime.id)
            guard !Task.isCancelled, generation == lifecycleGeneration, transport === activeTransport,
                  machine.id == activeMachineId, machine.state == .online, !isSuspended else { return false }
            let orderInstances: (InstanceDescriptor, InstanceDescriptor) -> Bool = { lhs, rhs in
                if lhs.runtimeId == rhs.runtimeId { return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
                return lhs.runtimeId < rhs.runtimeId
            }
            let currentRows = instances.filter { $0.runtimeId == runtime.id }
            let remoteRows = rows.map { row -> InstanceDescriptor in
                var merged = row
                // Sparse discovery must not erase a catalog loaded on demand.
                // A changed or missing revision invalidates the cached catalog.
                if row.config["cliMobile"]?.boolValue == true,
                   row.config["upstreamCatalog"] == nil,
                   let revision = row.config["upstreamCatalogRevision"],
                   let previous = currentRows.first(where: { $0.id == row.id }),
                   previous.config["upstreamCatalogRevision"] == revision {
                    merged.config["upstreamCatalog"] = previous.config["upstreamCatalog"]
                }
                return merged
            }.sorted(by: orderInstances)
            if currentRows != remoteRows {
                var merged = instances.filter { $0.runtimeId != runtime.id }
                merged.append(contentsOf: remoteRows)
                merged.sort(by: orderInstances)
                instances = merged
                await persistMetadata()
            }
            // Instance discovery stays cheap. Session history is loaded only after the
            // user opens one instance, otherwise Codex1...Codex11 would all scan their
            // JSONL stores just to render this list.
            if errors["runtime.\(runtime.id)"] != nil { errors["runtime.\(runtime.id)"] = nil }
            return true
        } catch {
            if generation == lifecycleGeneration, !isSuspended { errors["runtime.\(runtime.id)"] = error.localizedDescription }
            return false
        }
    }

    private func requestMetadataRefresh() async {
        if deltaRecoveryInFlight {
            metadataRefreshDeferredForDelta = true
            return
        }
        await refreshMetadata()
    }

    private func refreshMetadata() async {
        if metadataRefreshInFlight {
            metadataRefreshQueued = true
            return
        }
        metadataRefreshInFlight = true
        let generation = lifecycleGeneration
        defer {
            metadataRefreshInFlight = false
            if metadataRefreshQueued && !isSuspended {
                metadataRefreshQueued = false
                Task { [weak self] in await self?.refreshMetadata() }
            }
        }
        guard machine.state == .online else { return }
        do {
            let remoteRuntimes = try await transport.listRuntimes(machineId: machine.id)
            guard generation == lifecycleGeneration, machine.state == .online, !isSuspended else { return }
            if !remoteRuntimes.isEmpty, runtimes != remoteRuntimes {
                runtimes = remoteRuntimes
                await persistMetadata()
            }
            // Runtime instance discovery is intentionally lazy. Each RuntimeView
            // refreshes only the selected runtime, which keeps app launch and
            // reconnects from scanning every Codex workspace.
            if errors["sync"] != nil { errors["sync"] = nil }
        } catch {
            if generation == lifecycleGeneration, !isSuspended { errors["sync"] = error.localizedDescription }
        }
    }

    private func contextForSession(_ sessionId: String) -> (runtime: RuntimeDescriptor, instance: InstanceDescriptor)? {
        guard let session = sessions.first(where: { $0.id == sessionId }),
              let instance = instances.first(where: { $0.id == session.instanceId }),
              let runtime = runtimes.first(where: { $0.id == instance.runtimeId }) else { return nil }
        return (runtime, instance)
    }

    private func routeForSession(_ sessionId: String) -> (runtimeId: String, instanceId: String)? {
        if let context = contextForSession(sessionId) {
            return (context.runtime.id, context.instance.id)
        }
        guard let hint = sessionRouteHints[sessionId], hint.machineId == machine.id else { return nil }
        return (hint.runtimeId, hint.instanceId)
    }

    private func hydrateSessionDescriptorIfNeeded(
        sessionId: String,
        route: (runtimeId: String, instanceId: String),
        generation: UInt64,
        historyRevision: UInt64
    ) async {
        guard !sessions.contains(where: { $0.id == sessionId }),
              machine.state == .online,
              generation == lifecycleGeneration,
              !isSuspended else { return }
        do {
            let remote = try await transport.listSessions(machineId: machine.id, runtimeId: route.runtimeId, instanceId: route.instanceId)
            guard generation == lifecycleGeneration, machine.state == .online, !isSuspended,
                  cliHistoryPagingRevisionBySession[sessionId, default: 0] == historyRevision
            else { return }
            if let resolved = remote.first(where: { $0.id == sessionId }),
               !sessions.contains(where: { $0.id == sessionId }) {
                sessions.append(resolved)
                sortSessionsCanonical()
                await persistMetadata()
            }
        } catch {
            // The route hint is still sufficient for a read-only message fetch. Do not
            // fail loadSession merely because the lazy session catalog refresh failed.
        }
    }

    private func ensureSessionDescriptorExists(sessionId: String, instanceId: String, updatedAt: Date) {
        guard cliDirectoryTombstones[sessionId] == nil, !sessions.contains(where: { $0.id == sessionId }) else { return }
        if instances.first(where: { $0.id == instanceId })?.config["cliMobile"]?.boolValue == true {
            cliDirectoryChanges[sessionId] = Date()
        }
        sessions.append(SessionDescriptor(
            id: sessionId,
            instanceId: instanceId,
            title: "ChatGPT Conversation",
            state: .idle,
            updatedAt: updatedAt,
            lastActivityAt: updatedAt
        ))
        sortSessionsCanonical()
    }

    private static func sessionOrdersBefore(_ lhs: SessionDescriptor, _ rhs: SessionDescriptor) -> Bool {
        if lhs.orderingDate != rhs.orderingDate { return lhs.orderingDate > rhs.orderingDate }
        return lhs.id < rhs.id
    }

    private func sortSessionsCanonical() {
        sessions.sort(by: Self.sessionOrdersBefore)
    }

    private func markSessionActivity(_ sessionId: String, at: Date) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionId }) else { return }
        if let current = sessions[index].lastActivityAt, current >= at { return }
        var updated = sessions[index]
        updated.lastActivityAt = at
        // Activity can only move this one session toward the front. Usually the
        // streaming session is already first; a full catalog sort adds no value.
        if index == 0 || sessions[index - 1].orderingDate >= updated.orderingDate {
            sessions[index] = updated
        } else {
            var reordered = sessions
            reordered.remove(at: index)
            let destination = reordered.firstIndex { $0.orderingDate < updated.orderingDate } ?? reordered.endIndex
            reordered.insert(updated, at: destination)
            sessions = reordered
        }
    }

    private func loadCachedFirst() async {
        if let cached: MachineMetadata = try? await cache.get(MachineMetadata.self, key: "machine") {
            machine = MachineMetadata(id: cached.id, name: cached.name, state: .connecting)
        }
        if let value: [RuntimeDescriptor] = try? await cache.get([RuntimeDescriptor].self, key: "runtimes") { runtimes = value }
        if let value: [InstanceDescriptor] = try? await cache.get([InstanceDescriptor].self, key: "instances") { instances = value }
        if let value: [SessionDescriptor] = try? await cache.get([SessionDescriptor].self, key: "sessions") { sessions = value }
        if let value = try? await cache.get([String: Date].self, key: "cli.directory.tombstones.\(machine.id)") {
            cliDirectoryTombstones = value
            sessions.removeAll { value[$0.id] != nil }
        }
        await restorePersistedWebBindingFaults()
        if webProjects.isEmpty,
           let value: [WebProjectDescriptor] = try? await cache.get([WebProjectDescriptor].self, key: "web.projects") {
            webProjects = value
            // Render the last verified Project list immediately on cold launch. It is
            // still explicitly stale until refreshWebProjects() replaces it with live
            // DOM truth, but the user should never stare at an empty Projects surface
            // while Relay/Browser connectivity is being restored.
            webProjectsSnapshotState = .staleCache
            hasLoadedWebProjects = !value.isEmpty
        }
        tracker = SequenceTracker(lastSequence: (try? await cache.lastSequence()) ?? 0)
        let process = ProcessInfo.processInfo
        if runtimes.isEmpty,
           process.arguments.contains("-UITestMockMode"),
           process.environment["REMOTEAI_UI_TEST_MOCK"] == "1" {
            seedFixtureMetadata()
            await persistMetadata()
        }
    }

    private func normalizeCachedTransientState() async {
        var changed = false
        for index in sessions.indices where sessions[index].state == .busy || sessions[index].state == .waiting {
            let sessionId = sessions[index].id
            sessions[index].state = .idle
            errors[sessionId] = "Previous generation did not reach a terminal event before the app/connection ended. Its stale RUNNING state was reset."
            changed = true
        }
        if changed { try? await cache.put(sessions, key: "sessions") }
    }

    private func removeLegacyMockFixtures() async {
        let fixtureInstanceIds: Set<String> = ["photo", "excel", "cloud-photo"]
        let fixtureSessionIds: Set<String> = ["photo-upload", "photo-ios", "excel-permission", "cloud-photo-a", "codex6-a"]
        let fixtureProjectAliases: Set<String> = ["g-p-remoteai", "g-p-photo"]
        let hadFixture = instances.contains { fixtureInstanceIds.contains($0.id) }
            || sessions.contains { fixtureSessionIds.contains($0.id) }
            || webProjects.contains { fixtureProjectAliases.contains($0.projectAlias) }
        guard hadFixture else { return }

        instances.removeAll { fixtureInstanceIds.contains($0.id) }
        sessions.removeAll { fixtureSessionIds.contains($0.id) || fixtureInstanceIds.contains($0.instanceId) }
        webProjects.removeAll { fixtureProjectAliases.contains($0.projectAlias) }
        for alias in fixtureProjectAliases {
            projectConversationsByAlias.removeValue(forKey: alias)
            projectNextCursorByAlias.removeValue(forKey: alias)
            projectHasMoreByAlias.removeValue(forKey: alias)
        }
        for sessionId in fixtureSessionIds {
            messagesBySession.removeValue(forKey: sessionId)
            hasMoreBySession.removeValue(forKey: sessionId)
            cliHistoryPaging.removeValue(forKey: sessionId)
            cliHistoryPagingRevisionBySession[sessionId, default: 0] &+= 1
        }
        await persistMetadata()
        try? await cache.put(webProjects, key: "web.projects")
    }

    private func seedFixtureMetadata() {
        runtimes = [
            RuntimeDescriptor(id: "runtime.web", machineId: machine.id, kind: .web, name: "Web"),
            RuntimeDescriptor(id: "runtime.codex", machineId: machine.id, kind: .codex, name: "Codex")
        ]
        instances = [
            InstanceDescriptor(id: "web.chatgpt", runtimeId: "runtime.web", name: "ChatGPT", subtitle: "Web runtime"),
            InstanceDescriptor(id: "photo", runtimeId: "runtime.web", name: "Photo SaaS", subtitle: "2 conversations"),
            InstanceDescriptor(id: "excel", runtimeId: "runtime.web", name: "Excel SaaS", subtitle: "1 conversation")
        ] + (1...11).map {
            InstanceDescriptor(id: "codex.\($0)", runtimeId: "runtime.codex", name: "Codex\($0)", subtitle: nil)
        } + [
            InstanceDescriptor(id: "codex.kali", runtimeId: "runtime.codex", name: "Kali Codex", subtitle: nil),
            InstanceDescriptor(id: "codex.linux", runtimeId: "runtime.codex", name: "Linux Codex", subtitle: nil)
        ]
        sessions = [
            SessionDescriptor(id: "photo-upload", instanceId: "photo", title: "上传性能优化", state: .idle, updatedAt: Date()),
            SessionDescriptor(id: "photo-ios", instanceId: "photo", title: "手机 APP", state: .idle, updatedAt: Date()),
            SessionDescriptor(id: "excel-permission", instanceId: "excel", title: "权限测试", state: .idle, updatedAt: Date()),
            SessionDescriptor(id: "codex6-a", instanceId: "codex.6", title: "Session A", state: .idle, updatedAt: Date())
        ]
    }

    private func isSyntheticConversationTitle(_ title: String, conversationAlias: String?) -> Bool {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value.caseInsensitiveCompare("ChatGPT Conversation") == .orderedSame { return true }
        if value.range(of: #"^ChatGPT [0-9a-fA-F]{8}$"#, options: .regularExpression) != nil { return true }
        if let conversationAlias, value.caseInsensitiveCompare(conversationAlias) == .orderedSame { return true }
        return false
    }

    @discardableResult
    private func mergeConversationPartialHead(_ incoming: [WebConversationDescriptor], projectAlias: String) -> Bool {
        guard let current = projectConversationsByAlias[projectAlias], !current.isEmpty else { return false }
        let currentAliases = Set(current.compactMap(\.conversationAlias))
        guard !currentAliases.isEmpty else { return false }
        let validIncoming = incoming.filter { sameWebProjectAlias($0.projectAlias, projectAlias) && $0.conversationAlias != nil }
        guard let firstKnownIndex = validIncoming.firstIndex(where: { row in
            row.conversationAlias.map(currentAliases.contains) ?? false
        }), firstKnownIndex > 0 else { return false }

        var seenAliases = currentAliases
        var safeHead: [WebConversationDescriptor] = []
        for row in validIncoming[..<firstKnownIndex] {
            guard let alias = row.conversationAlias, !seenAliases.contains(alias) else { continue }
            seenAliases.insert(alias)
            safeHead.append(row)
        }
        guard !safeHead.isEmpty else { return false }

        let safeAliases = Set(safeHead.compactMap(\.conversationAlias))
        let merged = safeHead + current.filter { row in
            guard let alias = row.conversationAlias else { return true }
            return !safeAliases.contains(alias)
        }
        projectConversationsByAlias[projectAlias] = merged
        return true
    }

    @discardableResult
    private func mergeConversationVerifiedStaleHead(_ incoming: [WebConversationDescriptor], projectAlias: String) -> Bool {
        guard let current = projectConversationsByAlias[projectAlias], !current.isEmpty else { return false }
        let currentAliases = Set(current.compactMap(\.conversationAlias))
        guard !currentAliases.isEmpty else { return false }
        let validIncoming = incoming.filter { sameWebProjectAlias($0.projectAlias, projectAlias) && $0.conversationAlias != nil }
        guard let firstKnownIndex = validIncoming.firstIndex(where: { row in
            row.conversationAlias.map(currentAliases.contains) ?? false
        }), firstKnownIndex > 0 else { return false }

        var seenAliases = currentAliases
        var verifiedHead: [WebConversationDescriptor] = []
        for row in validIncoming[..<firstKnownIndex] {
            guard let alias = row.conversationAlias, !seenAliases.contains(alias) else { continue }
            seenAliases.insert(alias)
            verifiedHead.append(row)
        }
        guard !verifiedHead.isEmpty else { return false }

        let headAliases = Set(verifiedHead.compactMap(\.conversationAlias))
        projectConversationsByAlias[projectAlias] = verifiedHead + current.filter { row in
            guard let alias = row.conversationAlias else { return true }
            return !headAliases.contains(alias)
        }
        return true
    }

    /// Add positive membership evidence from a complete/stable Windows cache without
    /// granting stale data deletion or reorder authority. Existing phone rows keep their
    /// relative order; missing verified rows are inserted beside the closest stale-order
    /// anchor when possible, otherwise appended. Rows without a stable conversation alias
    /// are placeholders and never expand the phone catalog.
    @discardableResult
    private func mergeConversationVerifiedStaleCatalog(_ incoming: [WebConversationDescriptor], projectAlias: String) -> Int {
        guard var current = projectConversationsByAlias[projectAlias], !current.isEmpty else { return 0 }
        let validIncoming = incoming.filter { sameWebProjectAlias($0.projectAlias, projectAlias) && $0.conversationAlias != nil }
        guard !validIncoming.isEmpty else { return 0 }

        var knownAliases = Set(current.compactMap(\.conversationAlias))
        var added = 0

        for incomingIndex in validIncoming.indices {
            let row = validIncoming[incomingIndex]
            guard let alias = row.conversationAlias, !knownAliases.contains(alias) else { continue }

            var insertionIndex: Int?
            if incomingIndex > validIncoming.startIndex {
                var priorIndex = validIncoming.index(before: incomingIndex)
                while true {
                    if let priorAlias = validIncoming[priorIndex].conversationAlias,
                       let currentIndex = current.firstIndex(where: { $0.conversationAlias == priorAlias }) {
                        insertionIndex = current.index(after: currentIndex)
                        break
                    }
                    if priorIndex == validIncoming.startIndex { break }
                    priorIndex = validIncoming.index(before: priorIndex)
                }
            }

            if insertionIndex == nil {
                var nextIndex = validIncoming.index(after: incomingIndex)
                while nextIndex < validIncoming.endIndex {
                    if let nextAlias = validIncoming[nextIndex].conversationAlias,
                       let currentIndex = current.firstIndex(where: { $0.conversationAlias == nextAlias }) {
                        insertionIndex = currentIndex
                        break
                    }
                    nextIndex = validIncoming.index(after: nextIndex)
                }
            }

            current.insert(row, at: insertionIndex ?? current.endIndex)
            knownAliases.insert(alias)
            added += 1
        }

        if added > 0 { projectConversationsByAlias[projectAlias] = current }
        return added
    }

    @discardableResult
    private func mergeConversationTitleHints(_ hints: [WebConversationDescriptor], projectAlias: String) -> Bool {
        guard var current = projectConversationsByAlias[projectAlias], !current.isEmpty else { return false }
        let byAlias = Dictionary(uniqueKeysWithValues: hints.compactMap { hint -> (String, WebConversationDescriptor)? in
            guard let alias = hint.conversationAlias, sameWebProjectAlias(hint.projectAlias, projectAlias) else { return nil }
            return (alias, hint)
        })
        var changed = false
        for index in current.indices {
            guard let alias = current[index].conversationAlias,
                  let hint = byAlias[alias],
                  !isSyntheticConversationTitle(hint.displayTitle, conversationAlias: alias) else { continue }
            let prior = current[index]
            // A verified Windows stale catalog may carry fresher title metadata for the
            // exact same conversation even while its membership/order snapshot cannot
            // safely replace the phone's accepted Project list. Do not freeze an older
            // non-placeholder title (for example "test") across cold starts. Accept a
            // different provider-backed title only when it is at least as recent as the
            // cached row; placeholder titles remain repairable regardless of timestamp.
            let shouldRepairTitle = isSyntheticConversationTitle(prior.displayTitle, conversationAlias: alias)
                || (hint.displayTitle != prior.displayTitle && hint.updatedAt >= prior.updatedAt)
            guard shouldRepairTitle else { continue }
            current[index] = WebConversationDescriptor(
                localConversationId: prior.localConversationId,
                canonicalUrl: prior.canonicalUrl,
                projectId: prior.projectId,
                displayTitle: hint.displayTitle,
                projectAlias: prior.projectAlias,
                conversationAlias: prior.conversationAlias,
                lastVisited: prior.lastVisited,
                updatedAt: max(prior.updatedAt, hint.updatedAt)
            )
            changed = true
        }
        if changed { projectConversationsByAlias[projectAlias] = current }
        return changed
    }

    private func mergeProjectSessions(_ items: [WebConversationDescriptor]) {
        for item in items {
            var session = item.session
            // Project discovery itself proves that this conversation belongs to the
            // ChatGPT Web runtime. Instance catalog loading is intentionally lazy, so
            // remember the route here instead of requiring listInstances to have run
            // before status/history reconciliation can recover a desktop-only run.
            sessionRouteHints[session.id] = (machine.id, "runtime.web", session.instanceId)
            if let existing = sessions.first(where: { $0.id == session.id }) {
                // Project discovery is a navigation snapshot, not a run-state authority.
                // Do not let a sidebar refresh erase a live busy/error state or a newer
                // process timestamp that arrived through the event stream.
                session.state = existing.state
                let existingActivity = existing.lastActivityAt ?? existing.updatedAt
                let incomingActivity = session.lastActivityAt ?? session.updatedAt
                session.lastActivityAt = max(existingActivity, incomingActivity)
                if session.lastProgressStatus == nil { session.lastProgressStatus = existing.lastProgressStatus }
                if session.lastProgressAt == nil { session.lastProgressAt = existing.lastProgressAt }
            }
            sessions.removeAll { $0.id == session.id }
            sessions.append(session)
        }
        sortSessionsCanonical()
    }

    private func normalizedWebConversationAlias(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // ChatGPT can expose the same transient conversation identity both as
        // "local-chatgpt%3A..." and "local-chatgpt:...". URL/path decoding differs
        // depending on where the identity came from, so string equality alone can
        // render one provider chat multiple times. Decode repeatedly but boundedly,
        // then compare through one canonical case-insensitive identity.
        var value = trimmed
        for _ in 0..<2 {
            guard let decoded = value.removingPercentEncoding, decoded != value else { break }
            value = decoded
        }
        return value.lowercased()
    }

    private func isProvisionalWebConversationAlias(_ raw: String?) -> Bool {
        guard let value = normalizedWebConversationAlias(raw) else { return false }
        return value.hasPrefix("web:") || value.hasPrefix("local-chatgpt:")
    }

    private func webConversationAlias(from canonicalURL: String?) -> String? {
        guard let canonicalURL,
              let url = URL(string: canonicalURL) else { return nil }
        let parts = url.path.split(separator: "/").map(String.init)
        guard let marker = parts.lastIndex(of: "c"),
              parts.indices.contains(marker + 1) else { return nil }
        return normalizedWebConversationAlias(parts[marker + 1])
    }

    private func webProjectBaseId(from alias: String?) -> String? {
        guard let alias else { return nil }
        let value = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value.hasPrefix("g-p-"), value.count >= 36 else { return nil }
        let end = value.index(value.startIndex, offsetBy: 36)
        let prefix = String(value[..<end])
        let hex = prefix.dropFirst(4)
        guard hex.count == 32, hex.allSatisfy({ $0.isHexDigit }) else { return nil }
        if value.count > 36 {
            guard value[value.index(value.startIndex, offsetBy: 36)] == "-" else { return nil }
        }
        return String(hex)
    }

    private func sameWebProjectAlias(_ left: String?, _ right: String?) -> Bool {
        if left == right { return true }
        guard let leftBase = webProjectBaseId(from: left),
              let rightBase = webProjectBaseId(from: right) else { return false }
        return leftBase == rightBase
    }

    private func webConversationIdentity(
        localConversationId: String,
        conversationAlias: String?,
        canonicalURL: String?
    ) -> String {
        if let alias = normalizedWebConversationAlias(conversationAlias)
            ?? webConversationAlias(from: canonicalURL) {
            return "alias:\(alias)"
        }
        return "local:\(localConversationId.lowercased())"
    }

    private func webConversationIdentity(_ row: WebConversationDescriptor) -> String {
        webConversationIdentity(
            localConversationId: row.localConversationId,
            conversationAlias: row.conversationAlias,
            canonicalURL: row.canonicalUrl
        )
    }

    /// The complete ChatGPT sidebar snapshot owns membership and pagination, while
    /// durable Windows/phone activity owns the visible recent-activity head. Keep those
    /// authorities separate so reordering never truncates a large Project.
    func displayedProjectConversations(projectAlias: String) -> [WebConversationDescriptor] {
        let providerRows = projectConversationsByAlias[projectAlias, default: []].filter { row in
            let provisional = isProvisionalWebConversationAlias(row.conversationAlias)
                || isProvisionalWebConversationAlias(webConversationAlias(from: row.canonicalUrl))
            guard provisional else { return true }
            // Build 38 caches can contain detached local-chatgpt:/WEB: rows created
            // before provider ID promotion. They are not durable conversations. Keep a
            // provisional row visible only while an exact matching session is actively
            // running; otherwise hide it immediately, even before the live refresh.
            let rowAlias = normalizedWebConversationAlias(row.conversationAlias)
                ?? webConversationAlias(from: row.canonicalUrl)
            return sessions.contains { session in
                guard session.state == .busy || session.state == .waiting else { return false }
                if session.id == row.localConversationId { return true }
                guard sameWebProjectAlias(session.projectAlias, projectAlias), let rowAlias else { return false }
                return webConversationAlias(from: session.canonicalUrl) == rowAlias
            }
        }
        // Do not construct a unique-key Dictionary here. Historical provider snapshots
        // can legitimately contain two local IDs for the same ChatGPT conversation
        // identity during a SPA/local->provider ID transition.
        let providerById = providerRows.reduce(into: [String: WebConversationDescriptor]()) {
            if $0[$1.localConversationId] == nil { $0[$1.localConversationId] = $1 }
        }

        var activityRows: [(descriptor: WebConversationDescriptor, activityAt: Date)] = []
        var promotedIds = Set<String>()
        var promotedAliases = Set<String>()

        for session in sessions where sameWebProjectAlias(session.projectAlias, projectAlias) {
            guard let canonicalURL = session.canonicalUrl, !canonicalURL.isEmpty else { continue }
            let sessionAlias = webConversationAlias(from: canonicalURL)
            let active = session.state == .busy || session.state == .waiting
            if isProvisionalWebConversationAlias(sessionAlias), !active { continue }
            let prior = providerById[session.id]
                ?? providerRows.first(where: {
                    guard let sessionAlias else { return false }
                    return normalizedWebConversationAlias($0.conversationAlias) == sessionAlias
                        || webConversationAlias(from: $0.canonicalUrl) == sessionAlias
                })
            let activityAt = session.lastActivityAt ?? session.updatedAt

            if let prior {
                guard active || activityAt > prior.updatedAt else { continue }
                let title = isSyntheticConversationTitle(prior.displayTitle, conversationAlias: prior.conversationAlias)
                    && !isSyntheticConversationTitle(session.title, conversationAlias: sessionAlias)
                    ? session.title
                    : prior.displayTitle
                let row = WebConversationDescriptor(
                    localConversationId: prior.localConversationId,
                    canonicalUrl: canonicalURL,
                    projectId: prior.projectId,
                    displayTitle: title,
                    projectAlias: prior.projectAlias,
                    conversationAlias: prior.conversationAlias ?? sessionAlias,
                    lastVisited: max(prior.lastVisited ?? prior.updatedAt, activityAt),
                    updatedAt: max(prior.updatedAt, activityAt)
                )
                activityRows.append((row, activityAt))
                promotedIds.insert(prior.localConversationId)
                if let alias = normalizedWebConversationAlias(row.conversationAlias)
                    ?? webConversationAlias(from: row.canonicalUrl) {
                    promotedAliases.insert(alias)
                }
                continue
            }

            // A desktop Chat can start running before ChatGPT lazily mounts its sidebar
            // row. Session identity is enough to show it immediately without changing
            // the complete provider-backed list or its pagination state.
            let row = WebConversationDescriptor(
                localConversationId: session.id,
                canonicalUrl: canonicalURL,
                projectId: webProjects.first(where: { sameWebProjectAlias($0.projectAlias, projectAlias) })?.projectId,
                displayTitle: session.title,
                projectAlias: projectAlias,
                conversationAlias: sessionAlias,
                lastVisited: activityAt,
                updatedAt: activityAt
            )
            activityRows.append((row, activityAt))
            promotedIds.insert(session.id)
            if let alias = sessionAlias { promotedAliases.insert(alias) }
        }

        activityRows.sort { lhs, rhs in
            if lhs.activityAt == rhs.activityAt {
                return lhs.descriptor.localConversationId < rhs.descriptor.localConversationId
            }
            return lhs.activityAt > rhs.activityAt
        }

        let providerTail = providerRows.filter { row in
            if promotedIds.contains(row.localConversationId) { return false }
            if let alias = normalizedWebConversationAlias(row.conversationAlias)
                ?? webConversationAlias(from: row.canonicalUrl),
               promotedAliases.contains(alias) {
                return false
            }
            return true
        }

        // Final presentation-level identity collapse. This intentionally leaves the
        // provider backing snapshot untouched (pagination/order authority), but prevents
        // one chat from rendering several times when Windows and ChatGPT temporarily
        // disagree about localConversationId or percent-encoded conversationAlias.
        var seen = Set<String>()
        return (activityRows.map { $0.descriptor } + providerTail).filter { row in
            seen.insert(webConversationIdentity(row)).inserted
        }
    }

    @discardableResult
    private func reconcileProjectConversationActivityFromSessions(_ remote: [SessionDescriptor]) -> Set<String> {
        let projectSessions = remote.filter {
            $0.projectAlias?.isEmpty == false
                && $0.canonicalUrl?.isEmpty == false
        }
        guard !projectSessions.isEmpty else { return [] }

        var changedAliases = Set<String>()
        let grouped = Dictionary(grouping: projectSessions) { session -> String in
            let rawAlias = session.projectAlias!
            return projectConversationsByAlias.keys.first(where: { sameWebProjectAlias($0, rawAlias) })
                ?? webProjects.first(where: { sameWebProjectAlias($0.projectAlias, rawAlias) })?.projectAlias
                ?? rawAlias
        }

        for (projectAlias, sessionsForProject) in grouped {
            guard projectConversationsByAlias[projectAlias] != nil else { continue }
            var rows = projectConversationsByAlias[projectAlias, default: []]
            var changed = false

            for session in sessionsForProject {
                let sessionAlias = webConversationAlias(from: session.canonicalUrl)
                guard let index = rows.firstIndex(where: { row in
                    row.localConversationId == session.id
                        || (sessionAlias != nil
                            && (normalizedWebConversationAlias(row.conversationAlias) == sessionAlias
                                || webConversationAlias(from: row.canonicalUrl) == sessionAlias))
                }) else {
                    // Missing active rows are exposed by displayedProjectConversations.
                    // Do not mutate the provider-ordered backing snapshot merely because
                    // Agent activity arrived before ChatGPT mounted that sidebar row.
                    continue
                }

                let prior = rows[index]
                let repairedTitle = isSyntheticConversationTitle(prior.displayTitle, conversationAlias: prior.conversationAlias)
                    && !isSyntheticConversationTitle(session.title, conversationAlias: sessionAlias)
                    ? session.title
                    : prior.displayTitle
                let repairedCanonicalURL = session.canonicalUrl ?? prior.canonicalUrl
                let repairedAlias = prior.conversationAlias ?? sessionAlias

                guard repairedTitle != prior.displayTitle
                        || repairedCanonicalURL != prior.canonicalUrl
                        || repairedAlias != prior.conversationAlias else { continue }

                rows[index] = WebConversationDescriptor(
                    localConversationId: prior.localConversationId,
                    canonicalUrl: repairedCanonicalURL,
                    projectId: prior.projectId,
                    displayTitle: repairedTitle,
                    projectAlias: prior.projectAlias,
                    conversationAlias: repairedAlias,
                    lastVisited: prior.lastVisited,
                    updatedAt: prior.updatedAt
                )
                changed = true
            }

            guard changed else { continue }
            // Metadata repair is allowed in place; row position, snapshot identity,
            // pagination and hasMore remain owned by the ChatGPT sidebar snapshot.
            projectConversationsByAlias[projectAlias] = rows
            changedAliases.insert(projectAlias)
        }

        return changedAliases
    }

    // Run activity belongs to the in-memory Project overlay, not to an expensive
    // provider sidebar rescan. Membership scans remain owned by creation,
    // registration, foreground/periodic refresh, and explicit user refresh.

    private func applyWebPageRegistrationEvent(
        _ event: RemoteEvent,
        sessionId: String,
        suppressPresentation: Bool
    ) async {
        guard event.runtimeId == "runtime.web",
              let projectAlias = event.payload["projectAlias"]?.stringValue,
              !projectAlias.isEmpty,
              let canonicalUrl = event.payload["canonicalUrl"]?.stringValue,
              !canonicalUrl.isEmpty else { return }

        let localConversationId = event.payload["localConversationId"]?.stringValue ?? sessionId
        // Registration is metadata only, not authority to move an existing
        // phone Chat into another Project or accept a foreign local Session.
        guard localConversationId == sessionId else { return }
        let conversationAlias = event.payload["conversationAlias"]?.stringValue
        if let current = sessions.first(where: { $0.id == sessionId }) {
            if let existingProject = current.projectAlias,
               !sameWebProjectAlias(existingProject, projectAlias) { return }
            if let existingAlias = webConversationAlias(from: current.canonicalUrl),
               UUID(uuidString: existingAlias) != nil {
                // A registered durable Chat must never be demoted by an
                // alias-less root event or remapped to a different UUID.
                guard let newAlias = conversationAlias,
                      UUID(uuidString: newAlias) != nil,
                      existingAlias.lowercased() == newAlias.lowercased() else { return }
            }
        }
        // A generic /c/UUID root is not proof of Project membership. Require
        // a matching Project route when the event claims a durable UUID.
        if let conversationAlias, UUID(uuidString: conversationAlias) != nil {
            guard let url = URL(string: canonicalUrl),
                  url.scheme == "https", url.host == "chatgpt.com" else { return }
            let components = url.path.split(separator: "/").map(String.init)
            guard components.count == 4, components[0] == "g", components[2] == "c",
                  sameWebProjectAlias(components[1], projectAlias),
                  components[3].lowercased() == conversationAlias.lowercased() else { return }
        }
        let title = event.payload["displayTitle"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = title.flatMap { $0.isEmpty ? nil : $0 }
            ?? sessions.first(where: { $0.id == localConversationId })?.title
            ?? "ChatGPT Conversation"

        if let index = sessions.firstIndex(where: { $0.id == localConversationId }) {
            var session = sessions[index]
            session.title = effectiveTitle
            session.projectAlias = projectAlias
            session.canonicalUrl = canonicalUrl
            // Registration proves identity/binding, not new transcript content. Keep
            // the established ordering timestamp for an already-known conversation.
            sessions[index] = session
        } else {
            sessions.append(SessionDescriptor(
                id: localConversationId,
                instanceId: event.instanceId,
                title: effectiveTitle,
                state: .idle,
                updatedAt: event.createdAt,
                projectAlias: projectAlias,
                canonicalUrl: canonicalUrl,
                lastActivityAt: nil
            ))
            sortSessionsCanonical()
        }

        var rows = projectConversationsByAlias[projectAlias, default: []]
        let existingIndex = rows.firstIndex(where: {
            $0.localConversationId == localConversationId
                || (conversationAlias != nil && $0.conversationAlias == conversationAlias)
        })
        let prior = existingIndex.map { rows[$0] }
        let row = WebConversationDescriptor(
            localConversationId: localConversationId,
            canonicalUrl: canonicalUrl,
            projectId: prior?.projectId,
            displayTitle: effectiveTitle,
            projectAlias: projectAlias,
            conversationAlias: conversationAlias ?? prior?.conversationAlias,
            lastVisited: prior?.lastVisited ?? event.createdAt,
            updatedAt: prior?.updatedAt ?? event.createdAt
        )

        if let existingIndex {
            // Registration of an already-known tab is metadata evidence, not ordering
            // evidence. Keep the exact provider position and repair only row metadata.
            rows[existingIndex] = row
            projectConversationsByAlias[projectAlias] = rows
        } else {
            // Registration proves identity but not the ChatGPT sidebar position. Keep it
            // in the session catalog; once the run becomes Busy/Waiting the Project view
            // overlays it immediately. Ask for a fresh sidebar snapshot so the durable
            // backing array converges to ChatGPT's real order instead of inventing one.
            if projectConversationRefreshes.contains(projectAlias) {
                projectConversationRefreshQueued.insert(projectAlias)
            } else if !suppressPresentation, machine.state == .online {
                Task { @MainActor [weak self] in
                    await self?.loadProjectConversations(projectAlias: projectAlias, refresh: true, force: true)
                }
            }
        }

        if !suppressPresentation {
            if existingIndex != nil {
                try? await cache.put(projectConversationsByAlias[projectAlias] ?? [], key: "web.project.\(projectAlias).conversations")
            }
            await persistMetadata()
        }
    }

    @discardableResult
    private func persistMetadata() async -> Bool {
        await scheduleMetadataPersistence().value
    }

    private func scheduleMetadataPersistence() -> Task<Bool, Never> {
        let previousTask = metadataPersistenceTask
        metadataPersistenceRevision &+= 1
        let persistenceTask = Task { @MainActor [weak self] in
            if let previousTask {
                _ = await previousTask.value
            }
            guard let self else { return false }
            return await self.writeMetadataSnapshot()
        }
        metadataPersistenceTask = persistenceTask
        return persistenceTask
    }

    private func waitForPendingMetadataPersistence() async -> Bool {
        var awaitedRevision = metadataPersistenceRevision &- 1
        var succeeded = true
        while awaitedRevision != metadataPersistenceRevision {
            awaitedRevision = metadataPersistenceRevision
            if let persistenceTask = metadataPersistenceTask {
                succeeded = await persistenceTask.value
            }
        }
        return succeeded
    }

    private func putCachedValue<T: Encodable>(_ value: T, key: String) async throws {
#if DEBUG
        if let error = cacheWriteFailureForTesting?(key) { throw error }
#endif
        try await cache.put(value, key: key)
    }

    private func writeMetadataSnapshot() async -> Bool {
#if DEBUG
        if let metadataPersistenceBarrierForTesting { await metadataPersistenceBarrierForTesting() }
#endif
        let machineSnapshot = machine
        let runtimesSnapshot = runtimes
        let instancesSnapshot = instances
        let sessionsSnapshot = sessions
        let tombstonesSnapshot = cliDirectoryTombstones
        let tombstonesKey = "cli.directory.tombstones.\(machine.id)"
        var succeeded = true
        do {
            try await putCachedValue(machineSnapshot, key: "machine")
        } catch {
            succeeded = false
            recordMetadataPersistenceFailure(key: "machine", error: error)
        }
        do {
            try await putCachedValue(runtimesSnapshot, key: "runtimes")
        } catch {
            succeeded = false
            recordMetadataPersistenceFailure(key: "runtimes", error: error)
        }
        do {
            try await putCachedValue(instancesSnapshot, key: "instances")
        } catch {
            succeeded = false
            recordMetadataPersistenceFailure(key: "instances", error: error)
        }
        do {
            try await putCachedValue(sessionsSnapshot, key: "sessions")
        } catch {
            succeeded = false
            recordMetadataPersistenceFailure(key: "sessions", error: error)
        }
        do {
            try await putCachedValue(tombstonesSnapshot, key: tombstonesKey)
        } catch {
            succeeded = false
            recordMetadataPersistenceFailure(key: tombstonesKey, error: error)
        }
        return succeeded
    }

    private func recordMetadataPersistenceFailure(key: String, error: Error) {
        DiagnosticsLog.shared.record("metadata_write_failed", fields: [
            "key": key,
            "errorType": String(describing: type(of: error))
        ], level: "WARN")
    }

    private func ingest(_ event: RemoteEvent) async {
        do {
            try ProtocolSecurity.validate(event, expectedMachineId: machine.id)
        } catch {
            errors["sync"] = error.localizedDescription
            return
        }
        let decision = tracker.decision(for: event.sequence)
        if decision.duplicate { return }
        if decision.gap {
            await recoverDelta()
            return
        }
        guard eventReplayGuard.accept(event.eventId.uuidString.lowercased()) else {
            errors["sync"] = TransportError.replayDetected.localizedDescription
            return
        }
        tracker.advanceMonotonically(to: event.sequence)
        await applyEvent(event)
        if let sessionId = event.sessionId,
           ["MESSAGE_ADDED", "MESSAGE_UPDATED", "MESSAGE_REMOVED", "SESSION_DELETED"].contains(event.type) {
            releaseRecoveryDisplaySnapshot(for: sessionId)
        }
        try? await cache.setLastSequence(event.sequence)
    }

    // An open socket proves transport health, not that the final event arrived.
    // Reuse the authenticated status/cursor path even during otherwise quiet periods.
    func verifyOnlineSyncHead() async {
        let generation = lifecycleGeneration
        let activeTransport = transport
        guard !Task.isCancelled, !isSuspended, machine.state == .online, !deltaRecoveryInFlight else { return }
        lastOnlineHeadProbe = Date()
        let appliedBeforeProbe = (try? await cache.lastSequence()) ?? 0
        guard !Task.isCancelled,
              generation == lifecycleGeneration,
              transport === activeTransport,
              !isSuspended else { return }
        do {
            let head = try await activeTransport.latestSequence(machineId: machine.id)
            guard !Task.isCancelled, generation == lifecycleGeneration, transport === activeTransport, !isSuspended else { return }
            let applied = (try? await cache.lastSequence()) ?? 0
            guard !Task.isCancelled,
                  generation == lifecycleGeneration,
                  transport === activeTransport,
                  !isSuspended else { return }
            if head > applied || head < appliedBeforeProbe {
                if syncState != "stale" { syncState = "stale" }
                DiagnosticsLog.shared.record("online_sync_gap", fields: ["head": String(head), "applied": String(applied)])
                await recoverDelta(freshLatestSequence: head)
                guard !Task.isCancelled,
                      generation == lifecycleGeneration,
                      transport === activeTransport,
                      !isSuspended else { return }
            }
            let current = (try? await cache.lastSequence()) ?? 0
            guard !Task.isCancelled,
                  generation == lifecycleGeneration,
                  transport === activeTransport,
                  !isSuspended else { return }
            for event in Array(incompleteAssistantStreams.values) {
                _ = await restoreAssistantStream(through: event)
                guard !Task.isCancelled,
                      generation == lifecycleGeneration,
                      transport === activeTransport,
                      !isSuspended else { return }
            }
            let nextSyncState = current >= head && errors["sync"] == nil && incompleteAssistantStreams.isEmpty ? "synced" : "stale"
            if syncState != nextSyncState { syncState = nextSyncState }

            // A websocket cursor can be fully caught up even when the browser observer
            // missed one terminal Web event. Reconcile a bounded set of still-Busy Web
            // sessions through the Agent's authoritative bound-tab status probe so a
            // Project row cannot remain BUSY forever after desktop ChatGPT is already idle.
            let busyWebSessions = sessions.filter { session in
                guard session.state == .busy || session.state == .waiting,
                      let route = routeForSession(session.id) else { return false }
                return route.runtimeId == "runtime.web"
            }.prefix(3)
            for session in busyWebSessions {
                guard !Task.isCancelled, generation == lifecycleGeneration, transport === activeTransport, !isSuspended else { return }
                _ = await refreshVisibleSessionStatus(session.id)
            }
        } catch {
            guard !Task.isCancelled, generation == lifecycleGeneration, transport === activeTransport, !isSuspended else { return }
            if syncState != "stale" { syncState = "stale" }
            applyConnectionFailure(error)
        }
    }

    private func recoverDelta(freshLatestSequence: Int64? = nil) async {
        guard machine.state == .online else { return }
        if freshLatestSequence == nil,
           let retryNotBefore = deltaRecoveryRetryNotBefore,
           Date() < retryNotBefore {
            return
        }
        if deltaRecoveryInFlight {
            // Event ingestion and the reconnect monitor can both notice the same gap
            // while MainActor is suspended in network I/O. Coalesce them instead of
            // creating parallel getChangesAfterCursor loops. One queued pass runs after
            // the active pass so an event that arrived after its final page is not lost.
            deltaRecoveryQueued = true
            return
        }
        deltaRecoveryInFlight = true
        recoveryLivePresentationSessions.removeAll()
        let generation = lifecycleGeneration
        defer {
            deltaRecoveryInFlight = false
            let shouldRunQueuedRecovery = deltaRecoveryQueued
                && generation == lifecycleGeneration
                && machine.state == .online
                && !isSuspended
            if shouldRunQueuedRecovery {
                deltaRecoveryQueued = false
                Task { [weak self] in await self?.recoverDelta() }
            } else {
                deltaRecoveryQueued = false
                if deltaRecoveryDisplayMessagesBySession != nil {
                    deltaRecoveryDisplayMessagesBySession = nil
                }
                recoveryLivePresentationSessions.removeAll()
                if authoritativeResyncAfterDelta,
                   generation == lifecycleGeneration,
                   machine.state == .online,
                   !isSuspended {
                    let aliases = authoritativeResyncProjectAliases
                    authoritativeResyncAfterDelta = false
                    authoritativeResyncProjectAliases.removeAll()
                    metadataRefreshDeferredForDelta = false
                    Task { @MainActor [weak self] in
                        guard let self,
                              generation == self.lifecycleGeneration,
                              self.machine.state == .online,
                              !self.isSuspended else { return }
                        DiagnosticsLog.shared.record("delta_fast_forward_resync_begin", fields: ["projects": String(aliases.count)])
                        await self.refreshMetadata()
                        await self.refreshWebProjects(force: true)
                        for alias in aliases {
                            guard generation == self.lifecycleGeneration,
                                  self.machine.state == .online,
                                  !self.isSuspended else { return }
                            await self.loadProjectConversations(projectAlias: alias, refresh: true, force: true)
                        }
                        DiagnosticsLog.shared.record("delta_fast_forward_resync_ok", fields: ["projects": String(aliases.count)])
                    }
                } else if metadataRefreshDeferredForDelta,
                          generation == lifecycleGeneration,
                          machine.state == .online,
                          !isSuspended {
                    metadataRefreshDeferredForDelta = false
                    Task { [weak self] in await self?.refreshMetadata() }
                } else {
                    authoritativeResyncAfterDelta = false
                    authoritativeResyncProjectAliases.removeAll()
                    metadataRefreshDeferredForDelta = false
                }
            }
        }

        var cursor = (try? await cache.lastSequence()) ?? 0
        do {
            if let freshLatestSequence, cursor > 0 {
                let lag = freshLatestSequence - cursor
                if lag < 0 || lag > Self.maxHistoricalDeltaReplayEvents {
                    let previousCursor = cursor
                    cursor = max(0, freshLatestSequence)
                    try? await cache.setLastSequence(cursor)
                    tracker.advanceMonotonically(to: cursor)
                    deltaRecoveryFailureCount = 0
                    deltaRecoveryRetryNotBefore = nil
                    // Skipping tens of thousands of historical progress events is correct,
                    // but moving the cursor alone leaves cached Projects/sessions stale.
                    // Force a bounded authoritative rebuild after this recovery pass and
                    // let the currently visible ChatView immediately re-read its history.
                    authoritativeResyncAfterDelta = true
                    authoritativeResyncProjectAliases.formUnion(projectConversationsByAlias.keys)
                    visibleSessionSyncAt.removeAll()
                    visibleSessionHistorySyncAt.removeAll()
                    visibleSessionLastRemoteHistoryRoles.removeAll()
                    visibleSessionHistoryRemoteRevision.removeAll()
                    metadataRefreshDeferredForDelta = true
                    DiagnosticsLog.shared.record("delta_recovery_fast_forward", fields: [
                        "cursor": String(previousCursor),
                        "latestSequence": String(freshLatestSequence),
                        "skippedEvents": String(max(0, lag)),
                        "resyncProjects": String(authoritativeResyncProjectAliases.count),
                    ], level: "WARN")
                    return
                }
            }
            if cursor == 0 && instances.isEmpty && sessions.isEmpty && webProjects.isEmpty {
                // A fresh install has no local state to reconcile. Reuse the authenticated
                // getStatus sequence when startup/reconnect already fetched it, so one
                // initialization never issues a duplicate status request.
                if let freshLatestSequence {
                    cursor = freshLatestSequence
                } else {
                    cursor = try await transport.latestSequence(machineId: machine.id)
                }
                try? await cache.setLastSequence(cursor)
                tracker.advanceMonotonically(to: cursor)
                return
            }
            var deferredPresentationDuringRecovery = false
            while true {
                guard generation == lifecycleGeneration, machine.state == .online, !isSuspended else { return }
                let requestedCursor = cursor
                let result = try await transport.delta(machineId: machine.id, after: cursor)
                guard generation == lifecycleGeneration, machine.state == .online, !isSuspended else { return }
                let coalesceHistoricalPresentation = result.events.count >= Self.deltaRecoveryPresentationCoalescingThreshold
                var coalescedSessionPresentation: [String: (active: Bool, status: String?, at: Date)] = [:]
                if !result.events.isEmpty {
                    // Freeze only transcripts touched by this recovery page. Copying the
                    // entire messagesBySession dictionary scales with every Chat already
                    // loaded on the phone even though a delta burst usually belongs to
                    // one active conversation.
                    let affectedSessionIds = Set(result.events.compactMap { $0.sessionId })
                    if coalesceHistoricalPresentation && !affectedSessionIds.isEmpty {
                        var displaySnapshot = deltaRecoveryDisplayMessagesBySession ?? [:]
                        var snapshotChanged = deltaRecoveryDisplayMessagesBySession == nil
                        for sessionId in affectedSessionIds where displaySnapshot[sessionId] == nil && !recoveryLivePresentationSessions.contains(sessionId) {
                            displaySnapshot[sessionId] = messagesBySession[sessionId, default: []]
                            snapshotChanged = true
                        }
                        if snapshotChanged { deltaRecoveryDisplayMessagesBySession = displaySnapshot }
                    }
                    DiagnosticsLog.shared.record("delta_recovery_batch", fields: [
                        "cursor": String(requestedCursor),
                        "count": String(result.events.count),
                        "firstSequence": String(result.events.first?.sequence ?? requestedCursor),
                        "lastSequence": String(result.events.last?.sequence ?? requestedCursor),
                        "presentationCoalesced": String(coalesceHistoricalPresentation),
                    ])
                }
                for event in result.events where event.sequence > cursor {
                    try ProtocolSecurity.validate(event, expectedMachineId: machine.id)
                    let replayKey = event.eventId.uuidString.lowercased()
                    if !eventReplayGuard.accept(replayKey) {
                        // A live websocket event can legitimately arrive while an
                        // authenticated delta request containing that same event is in
                        // flight. Skip only when the sequence tracker proves this event
                        // has already been observed live. Reusing an old event id at a
                        // brand-new sequence remains a hard replay failure.
                        guard event.sequence <= tracker.lastSequence else { throw TransportError.replayDetected }
                        DiagnosticsLog.shared.record("delta_recovery_duplicate_skipped", fields: [
                            "sequence": String(event.sequence),
                            "eventId": replayKey,
                        ])
                        cursor = event.sequence
                        try? await cache.setLastSequence(cursor)
                        continue
                    }
                    tracker.advanceMonotonically(to: event.sequence)
                    // Only old replay progress is presentation-coalesced. A current stream
                    // can be caught inside the same large delta page after a short network
                    // gap; those fresh events must remain visibly live instead of waiting
                    // for the whole recovery pass to finish.
                    let eventAge = max(0, Date().timeIntervalSince(event.createdAt))
                    let suppressEventPresentation = coalesceHistoricalPresentation
                        && eventAge >= Self.deltaRecoveryHistoricalPresentationAge
                    if suppressEventPresentation,
                       event.type == "MESSAGE_UPDATED",
                       event.payload["partial"]?.boolValue != false {
                        deferredPresentationDuringRecovery = true
                    }
                    if let sessionId = event.sessionId {
                        if suppressEventPresentation {
                            switch event.type {
                            case "GENERATION_STARTED":
                                coalescedSessionPresentation[sessionId] = (true, generationStartedLabel(runtimeId: event.runtimeId), event.createdAt)
                            case "MESSAGE_UPDATED" where event.payload["partial"]?.boolValue != false:
                                coalescedSessionPresentation[sessionId] = (true, "正在生成回答…", event.createdAt)
                            case "TOOL_STARTED", "TOOL_FINISHED":
                                if coalescedSessionPresentation[sessionId]?.active != false {
                                    coalescedSessionPresentation[sessionId] = (true, generationStartedLabel(runtimeId: event.runtimeId), event.createdAt)
                                }
                            case "MESSAGE_ADDED" where Self.shouldCoalesceAssistantAsTerminal(
                                runtimeId: event.runtimeId,
                                role: event.payload["role"]?.stringValue,
                                source: event.payload["source"]?.stringValue
                            ):
                                coalescedSessionPresentation[sessionId] = (false, nil, event.createdAt)
                            case "GENERATION_STOPPED" where event.payload["ok"]?.boolValue != false:
                                coalescedSessionPresentation[sessionId] = (false, nil, event.createdAt)
                            default:
                                break
                            }
                        } else if ["GENERATION_STARTED", "MESSAGE_UPDATED", "TOOL_STARTED", "TOOL_FINISHED", "MESSAGE_ADDED", "GENERATION_STOPPED"].contains(event.type) {
                            // A fresh event for this session supersedes any older batched
                            // presentation state captured earlier in the same delta page.
                            coalescedSessionPresentation.removeValue(forKey: sessionId)
                        }
                    }
                    // TRANSPORT_STATUS in getChangesAfterCursor is historical replay evidence,
                    // not current connectivity. Re-applying it makes a healthy phone flash
                    // offline/recovered while catching up. Live websocket/health callbacks are
                    // the only authority allowed to mutate current transport presentation.
                    if event.type != "TRANSPORT_STATUS" {
                        await applyEvent(event, suppressTransientPresentation: suppressEventPresentation)
                        if !suppressEventPresentation,
                           let sessionId = event.sessionId,
                           ["MESSAGE_ADDED", "MESSAGE_UPDATED", "MESSAGE_REMOVED", "SESSION_DELETED"].contains(event.type) {
                            releaseRecoveryDisplaySnapshot(for: sessionId)
                        }
                    }
                    cursor = event.sequence
                    try? await cache.setLastSequence(cursor)
                }
                if coalesceHistoricalPresentation {
                    for (sessionId, presentation) in coalescedSessionPresentation {
                        markSessionActivity(sessionId, at: presentation.at)
                        if presentation.active {
                            markLiveRunActivity(sessionId: sessionId, at: presentation.at)
                            setSessionState(sessionId, .busy)
                            if routeForSession(sessionId)?.runtimeId == "runtime.web" {
                                // Historical catch-up updates the in-memory run overlay;
                                // it must not issue an expensive provider membership scan.
                            }
                            if let status = presentation.status, liveRunStatusBySession[sessionId] != status {
                                liveRunStatusBySession[sessionId] = status
                            }
                        } else if sessions.first(where: { $0.id == sessionId })?.state != .error {
                            setSessionState(sessionId, .idle)
                            if liveRunStatusBySession[sessionId] != nil { liveRunStatusBySession.removeValue(forKey: sessionId) }
                            clearLiveRunActivity(sessionId: sessionId)
                        }
                    }
                }
                cursor = max(cursor, result.nextCursor)
                try? await cache.setLastSequence(cursor)
                if !result.hasMore { break }
            }
            if deferredPresentationDuringRecovery {
                // If the catch-up ended mid-generation, publish only the latest assembled
                // stream tail once. A final MESSAGE_ADDED will already have discarded the
                // transient buffer, so this is a no-op for completed historical runs.
                flushAllStreaming()
            }
            tracker.advanceMonotonically(to: cursor)
            deltaRecoveryFailureCount = 0
            deltaRecoveryRetryNotBefore = nil
            if incompleteAssistantStreams.isEmpty {
                if errors["sync"] != nil { errors.removeValue(forKey: "sync") }
            } else {
                let message = "Streaming reconciliation is incomplete."
                if errors["sync"] != message { errors["sync"] = message }
            }
        } catch {
            if generation == lifecycleGeneration, !isSuspended {
                let index = min(deltaRecoveryFailureCount, Self.deltaRecoveryFailureBackoffSeconds.count - 1)
                let delay = Self.deltaRecoveryFailureBackoffSeconds[index]
                deltaRecoveryFailureCount += 1
                deltaRecoveryRetryNotBefore = Date().addingTimeInterval(delay)
                errors["sync"] = error.localizedDescription
                var fields = Self.diagnosticFields(for: error)
                fields["retryAfterSeconds"] = String(Int(delay))
                DiagnosticsLog.shared.record("delta_recovery_failed", fields: fields, level: "ERROR")
            }
        }
    }

    private func releaseRecoveryDisplaySnapshot(for sessionId: String) {
        guard deltaRecoveryInFlight else { return }
        recoveryLivePresentationSessions.insert(sessionId)
        // The canonical messagesBySession has already been updated by applyEvent.
        // Leaving the earlier copy here hides a real reply until every other
        // session's historical delta pages have completed.
        if deltaRecoveryDisplayMessagesBySession?[sessionId] != nil {
            deltaRecoveryDisplayMessagesBySession?.removeValue(forKey: sessionId)
        }
    }

    private func applyEvent(_ event: RemoteEvent, suppressTransientPresentation: Bool = false) async {
        let isCLI = instances.first(where: { $0.id == event.instanceId })?.config["cliMobile"]?.boolValue == true
            || event.type == "CLI_STATUS"
        if (isCLI || event.runtimeId == "runtime.codex"), let id = event.sessionId {
            if let deletedAt = cliDirectoryTombstones[id] {
                guard event.type == "SESSION_CREATED", event.createdAt > deletedAt else { return }
                cliDirectoryTombstones.removeValue(forKey: id)
            }
            if event.type == "SESSION_DELETED" { cliDirectoryTombstones[id] = event.createdAt }
            if isCLI, ["SESSION_CREATED", "SESSION_UPDATED", "SESSION_RENAMED", "SESSION_DELETED"].contains(event.type) {
                cliDirectoryChanges[id] = Date()
                if event.type == "SESSION_CREATED" {
                    cliDirectoryRefreshRequests.insert(event.instanceId)
                    scheduleCLIDirectoryRefresh(event.instanceId)
                }
            }
        }
        if event.type == "CLI_STATUS", let id = event.sessionId {
            sessionRouteHints[id] = (event.machineId, event.runtimeId, event.instanceId)
            await syncCLIStatusMetadata(event.payload, for: id)
            let missing = !sessions.contains(where: { $0.id == id })
            var needsConfirmation = false
            if case let .verified(confirmed) = cliWorkbenchInventory,
               confirmed[event.instanceId]?.contains(id) != true,
               event.payload["processAlive"]?.boolValue == true, let metadata = cliStatus[id] {
                let section = CLISessionDirectory.section(metadata)
                needsConfirmation = section == .current || section == .related || section == .subtask
            }
            if missing || needsConfirmation, cliMissingDirectoryRows.insert(id).inserted {
                cliDirectoryRefreshRequests.insert(event.instanceId)
                scheduleCLIDirectoryRefresh(event.instanceId)
            }
            return
        }
        if event.type == "CLI_ERROR", let id = event.sessionId {
            cliStatus[id, default: [:]]["providerError"] = event.payload["providerError"]
            if let obj = event.payload["providerError"]?.objectValue {
                let meta = cliStatus[id] ?? sessions.first(where: { $0.id == id })?.cliMetadata
                let record = CLIErrorRecord.fromJSON(
                    obj,
                    fallbackSessionId: id,
                    fallbackModel: meta?["effectiveModel"]?.stringValue ?? meta?["model"]?.stringValue,
                    fallbackHost: meta?["upstreamHost"]?.stringValue,
                    fallbackLabel: meta?["upstreamLabel"]?.stringValue
                )
                await appendCLIErrorRecord(record, for: id)
            }
            return
        }
        if event.type == "TRANSPORT_STATUS" {
            // Historical delta recovery can contain many old Relay/Browser status
            // transitions. Replaying them into live transport state makes the phone
            // oscillate offline/online even though the current socket is healthy.
            if !suppressTransientPresentation { applyTransportStatusEvent(event) }
            return
        }
        guard let sessionId = event.sessionId else {
            if event.type == "INSTANCE_UPDATED", event.payload["activeProcessCount"]?.intValue != nil,
               let instance = instances.first(where: { $0.id == event.instanceId && $0.config["cliMobile"]?.boolValue == true }),
               let runtime = cliWorkbenchRuntimes.first(where: { $0.id == instance.runtimeId && $0.id == event.runtimeId }) {
                cliDirectoryRefreshRequests.insert(instance.id)
                scheduleCLIDirectoryRefresh(instance.id)
                await refreshRuntime(runtime)
                return
            }
            if ["INSTANCE_UPDATED", "RUNTIME_STATUS", "SESSION_CREATED", "SESSION_UPDATED", "SESSION_RENAMED", "SESSION_STATUS", "WEB_PAGE_REGISTERED", "WEB_PAGE_UNREGISTERED"].contains(event.type) {
                await requestMetadataRefresh()
                if event.type == "INSTANCE_UPDATED",
                   event.runtimeId == "runtime.codex" || event.runtimeId == "runtime.cloudcode" {
                    let targetRuntime = runtimes.first(where: { $0.id == event.runtimeId })
                        ?? RuntimeDescriptor(
                            id: event.runtimeId,
                            machineId: event.machineId,
                            kind: event.runtimeId == "runtime.codex" ? .codex : .cloudcode,
                            name: event.runtimeId == "runtime.codex" ? "Codex" : "Claude Code"
                        )
                    await refreshRuntime(targetRuntime)
                    upstreamCatalogRevision &+= 1
                }
            }
            return
        }

        let runEventTypes = ["MESSAGE_UPDATED", "MESSAGE_ADDED", "TOOL_STARTED", "TOOL_FINISHED", "GENERATION_STARTED", "GENERATION_STOPPED"]
        let sessionCatalogMutatingEventTypes = Set(runEventTypes + [
            "SESSION_CREATED", "SESSION_UPDATED", "SESSION_RENAMED", "SESSION_STATUS", "SESSION_DELETED",
            "WEB_PAGE_REGISTERED", "WEB_PAGE_UNREGISTERED", "WEB_BINDING_CHANGED", "MESSAGE_REMOVED",
        ])
        if sessionCatalogMutatingEventTypes.contains(event.type) && (!isCLI || !runEventTypes.contains(event.type)) {
            // A listSessions request that started before this live event is stale by
            // definition. Without bumping the revision, its late response can delete a
            // newly registered desktop Chat or roll Busy/lastActivityAt back to idle.
            sessionRevisions[event.instanceId, default: 0] &+= 1
        }

        sessionRouteHints[sessionId] = (event.machineId, event.runtimeId, event.instanceId)
        if event.type == "WEB_BINDING_CHANGED"
            || (event.type == "SESSION_STATUS" && event.payload["providerSurface"]?.boolValue == true) {
            // Browser/provider state can arrive before lazy session catalog hydration.
            // Materialize a minimal row so the phone can show the real desktop state
            // immediately instead of dropping the status until a later listSessions.
            ensureSessionDescriptorExists(sessionId: sessionId, instanceId: event.instanceId, updatedAt: event.createdAt)
        }
        let applyBegan = StreamPerformance.now
        let previousStream = assistantStreams[sessionId]
        defer {
            if event.type == "MESSAGE_UPDATED" {
                (assistantStreams[sessionId] ?? previousStream)?.performance.apply.add((StreamPerformance.now - applyBegan) * 1000)
            }
        }
        let isAssistantDelta = event.type == "MESSAGE_UPDATED" && event.payload["contentDelta"]?.stringValue != nil
        let isHistoricalProgressEvent = isAssistantDelta
            || event.type == "TOOL_STARTED"
            || event.type == "TOOL_FINISHED"
            || event.type == "GENERATION_STARTED"
        if runEventTypes.contains(event.type) && !isAssistantDelta && !(suppressTransientPresentation && isHistoricalProgressEvent) {
            DiagnosticsLog.shared.record("event_applied", fields: [
                "type": event.type,
                "sequence": String(event.sequence),
                "session": sessionId,
            ])
        }
        if runEventTypes.contains(event.type) {
            // Live delivery can legitimately beat lazy instance/session catalog loading.
            // Materialize one in-memory row so busy/error/idle transitions are visible
            // immediately; a later authoritative listSessions refresh replaces its
            // generic title rather than losing the run state entirely.
            ensureSessionDescriptorExists(sessionId: sessionId, instanceId: event.instanceId, updatedAt: event.createdAt)
            // The Project display overlays the session's live activity without
            // requiring a sidebar membership scan on every stream/tool event.
            // Begin/final already order the session. Updating this @Published
            // catalog for every delta invalidates all history despite row isolation.
            if !isAssistantDelta && !(suppressTransientPresentation && isHistoricalProgressEvent) {
                markSessionActivity(sessionId, at: event.createdAt)
            }
        }

        switch event.type {
        case "SESSION_DELETED":
            removeDeletedSessionState(sessionId)
            webBindingDetachedSessions.remove(sessionId)
            webChatBindingFaultAtBySession.removeValue(forKey: sessionId)
            webChatRecoveryNotesBySession.removeValue(forKey: sessionId)
            try? await cache.remove(key: Self.webBindingFaultKey(sessionId))
            await persistMetadata()
        case "MESSAGE_REMOVED":
            if let messageID = event.payload["messageId"]?.stringValue {
                messagesBySession[sessionId]?.removeAll { $0.id == messageID }
                try? await cache.deleteMessage(id: messageID)
            }
        case "MESSAGE_UPDATED" where event.payload["partial"]?.boolValue != false || event.payload["messageId"]?.stringValue == nil:
            if event.runtimeId == "runtime.web", terminalWebRuns.contains(sessionId) { return }
            let content: String
            if let delta = event.payload["contentDelta"]?.stringValue {
                guard let streamId = event.payload["streamId"]?.stringValue,
                      let base = event.payload["baseRevision"]?.intValue,
                      let revision = event.payload["revision"]?.intValue else { return }
                if assistantStreams[sessionId]?.id == streamId,
                   let appliedRevision = assistantStreams[sessionId]?.revision, appliedRevision >= revision { return }
                let appended = assistantStreams[sessionId]?.append(id: streamId, baseRevision: base, revision: revision, delta: delta) == true
                var restored = appended
                if !restored { restored = await restoreAssistantStream(through: event) }
                if !restored {
                    incompleteAssistantStreams[sessionId] = event
                    syncState = "stale"
                    errors["sync"] = "Streaming revision gap; waiting for canonical reconciliation."
                    DiagnosticsLog.shared.record("stream_revision_gap", fields: ["session": sessionId], level: "WARN")
                    return
                }
                content = assistantStreams[sessionId]!.presentationText
            } else {
                let snapshot = event.payload["content"]?.stringValue ?? ""
                if let streamId = event.payload["streamId"]?.stringValue,
                   let revision = event.payload["revision"]?.intValue {
                    let stream = AssistantStream(id: streamId, revision: revision, text: snapshot)
                    assistantStreams[sessionId]?.performance.stopFrames()
                    assistantStreams[sessionId] = stream
                    incompleteAssistantStreams.removeValue(forKey: sessionId)
                    content = stream.presentationText
                } else {
                    assistantStreams.removeValue(forKey: sessionId)
                    content = snapshot
                }
            }
            let attachments = (try? event.payload["attachments"]?.decode([MessageAttachment].self)) ?? []
            let id = event.payload["messageId"]?.stringValue ?? streamingBuffers[sessionId]?.id ?? "stream-\(sessionId)"
            bufferStreaming(
                sessionId: sessionId,
                id: id,
                content: content,
                attachments: attachments,
                sequence: event.sequence,
                deferPresentation: suppressTransientPresentation
            )
            if event.payload["partial"]?.boolValue != false && !suppressTransientPresentation {
                markLiveRunActivity(sessionId: sessionId, at: event.createdAt)
                // A transient event can arrive even when GENERATION_STARTED was lost in
                // transit. Treat streaming content itself as proof that the run is busy
                // so the progress strip remains visible on the phone.
                setSessionState(sessionId, .busy)
                let status = processStatusLabel(for: content)
                if liveRunStatusBySession[sessionId] != status {
                    liveRunStatusBySession[sessionId] = status
                }
            }
        case "MESSAGE_ADDED", "MESSAGE_UPDATED":
            if let server = try? JSONValue.object(event.payload).decode(ServerMessage.self) {
                var base = server.chatMessage
                if event.runtimeId == "runtime.web" {
                    base = Self.normalizedWebAssistantMessage(base)
                    // Static ChatGPT chrome can occasionally arrive as an assistant
                    // event after accessibility fallback parsing. If normalization
                    // removes the entire body and there is no generated attachment,
                    // ignore it completely: it is neither a final answer nor a valid
                    // terminal boundary for the mobile run.
                    if base.role == .assistant,
                       base.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       (base.attachments ?? []).isEmpty {
                        return
                    }
                }
                if base.role == .assistant,
                   !Self.isRunningWebHistoricalAssistantEvent(
                       runtimeId: event.runtimeId,
                       source: event.payload["source"]?.stringValue
                   ) {
                    if event.runtimeId == "runtime.web" { terminalWebRuns.insert(sessionId) }
                    if let stream = assistantStreams[sessionId] {
                        let reconciledAt = StreamPerformance.now
                        let canonicalEqual = stream.text == base.text
                        var metrics = stream.performance.summary()
                        metrics["session"] = sessionId
                        metrics["finalBytes"] = String(base.text.utf8.count)
                        metrics["finalChars"] = String(base.text.count)
                        metrics["canonicalEqual"] = String(canonicalEqual)
                        metrics["canonicalCompareMs"] = String(format: "%.3f", (StreamPerformance.now - reconciledAt) * 1000)
                        metrics["finalEventAgeMs"] = String(format: "%.3f", Date().timeIntervalSince(event.createdAt) * 1000)
                        DiagnosticsLog.shared.record("stream_performance", fields: metrics)
                        stream.performance.stopFrames()
                        DiagnosticsLog.shared.record("stream_canonical_reconciled", fields: [
                            "session": sessionId,
                            "canonicalEqual": String(canonicalEqual),
                            "finalBytes": String(base.text.utf8.count),
                            "accumulatedBytes": String(stream.utf8Count),
                        ])
                    }
                    discardStreamingPlaceholder(sessionId: sessionId)
                    // MESSAGE_ADDED is the durable final boundary. Converge the visible
                    // run state even if the following GENERATION_STOPPED event is lost.
                    setSessionState(sessionId, .idle)
                    liveRunStatusBySession.removeValue(forKey: sessionId)
                    clearLiveRunActivity(sessionId: sessionId)
                }
                if base.role == .user { await reconcileOptimisticUserEcho(base, sessionId: sessionId) }
                let message = ChatMessage(id: base.id, sessionId: base.sessionId, sequence: event.sequence, role: base.role, kind: base.kind, text: base.text, toolName: nil, toolStatus: nil, detail: nil, attachments: base.attachments, createdAt: base.createdAt)
                if event.runtimeId == "runtime.codex" || event.runtimeId == "runtime.cloudcode" {
                    await mergeCLIHistory([message], sessionId: sessionId)
                } else {
                    merge([message], into: sessionId)
                }
                if !suppressTransientPresentation {
                    // An authenticated live final may arrive while delta page two
                    // is still in flight. Unfreeze after the canonical row is
                    // merged, BEFORE the asynchronous SQLite write yields the
                    // MainActor; otherwise the UI can render the new message
                    // under an obsolete frozen history snapshot.
                    releaseRecoveryDisplaySnapshot(for: sessionId)
                }
                await persistTranscriptMessages([message], runtimeId: event.runtimeId)
            }
        case "TOOL_STARTED", "TOOL_FINISHED":
            // Historical catch-up does not need to replay tool animation/status rows one
            // event at a time. The durable assistant message (or the next live event)
            // remains authoritative, while suppressing this UI-only work avoids dozens
            // of ObservableObject invalidations when reconnecting after a short gap.
            if suppressTransientPresentation { return }
            if event.runtimeId == "runtime.codex" || event.runtimeId == "runtime.cloudcode" {
                guard let canonical = ServerMessage.cliToolEvent(event) else { return }
                let message = canonical.chatMessage
                await mergeCLIHistory([message], sessionId: sessionId)
                await persistTranscriptMessages([message], runtimeId: event.runtimeId)
                markLiveRunActivity(sessionId: sessionId, at: event.createdAt)
                if event.type == "TOOL_STARTED" { setSessionState(sessionId, .busy) }
                liveRunStatusBySession[sessionId] = event.type == "TOOL_FINISHED"
                    ? "\(message.toolName ?? "工具") 已完成，继续处理中…" : "正在运行 \(message.toolName ?? "工具")…"
                return
            }
            let completed = event.type == "TOOL_FINISHED"
            let toolValue = event.payload["tool"]
            let toolObject = toolValue?.objectValue
            let rawToolName = toolValue?.stringValue ?? toolObject?["name"]?.stringValue ?? toolObject?["type"]?.stringValue ?? "Tool"
            let toolName: String
            switch rawToolName {
            case "command_execution": toolName = "Command"
            case "mcp_tool_call": toolName = "MCP Tool"
            case "web_search": toolName = "Web Search"
            default: toolName = rawToolName
            }
            let terminalWebRun = event.runtimeId == "runtime.web" && terminalWebRuns.contains(sessionId)
            if terminalWebRun && (!completed || rawToolName == "ChatGPT Web") {
                await settleRunningToolRows(sessionId: sessionId, toolName: toolName)
                return
            }
            if !terminalWebRun { markLiveRunActivity(sessionId: sessionId, at: event.createdAt) }
            if !completed { setSessionState(sessionId, .busy) }
            let detail = event.payload["summary"]?.stringValue
                ?? toolObject?["summary"]?.stringValue
                ?? event.payload["provider"]?.stringValue
            if rawToolName == "ChatGPT Web" {
                if isNonProcessWebChromeDetail(detail) { return }
                // Browser animation/status noise (Thinking, Reading, Generating...) is a
                // single live line. Substantive execution stages such as Executing tests,
                // Code Tool, DevSpace-style work, etc. remain visible as compact timeline
                // rows so the phone still mirrors real desktop work without flooding chat.
                let displayDetail = completed
                    ? "回答已生成"
                    : detail.map(webProcessStatusLabel) ?? "ChatGPT 正在处理…"
                liveRunStatusBySession[sessionId] = completed
                    ? "回答已生成，正在确认同步…"
                    : displayDetail

                if completed || isTransientWebProcessDetail(detail) {
                    await settleRunningToolRows(sessionId: sessionId, toolName: "ChatGPT Web")
                    return
                }
                if messagesBySession[sessionId, default: []].contains(where: {
                    $0.kind == .toolEvent
                        && $0.toolName == "ChatGPT Web"
                        && $0.toolStatus == "Running"
                        && $0.detail == displayDetail
                }) {
                    return
                }
                await settleRunningToolRows(sessionId: sessionId, toolName: "ChatGPT Web")
                let message = ChatMessage(
                    id: "tool-\(event.eventId.uuidString.lowercased())",
                    sessionId: sessionId,
                    sequence: event.sequence,
                    role: .tool,
                    kind: .toolEvent,
                    text: "",
                    toolName: "ChatGPT Web",
                    toolStatus: "Running",
                    detail: displayDetail,
                    createdAt: event.createdAt
                )
                merge([message], into: sessionId)
                await persistTranscriptMessages([message], runtimeId: event.runtimeId)
                return
            }
            let displayDetail = detail
            let stableToolId = toolObject?["id"]?.stringValue
            let messageId = stableToolId.map { "tool-\(sessionId)-\($0)" } ?? event.eventId.uuidString
            let message = ChatMessage(id: messageId, sessionId: sessionId, sequence: event.sequence, role: .tool, kind: .toolEvent, text: "", toolName: toolName, toolStatus: completed ? "Completed" : "Running", detail: displayDetail, createdAt: event.createdAt)
            merge([message], into: sessionId)
            await persistTranscriptMessages([message], runtimeId: event.runtimeId)
            if !terminalWebRun {
                liveRunStatusBySession[sessionId] = completed ? "\(toolName) 已完成，继续处理中…" : "正在运行 \(toolName)…"
            }
        case "GENERATION_STARTED":
            if event.runtimeId == "runtime.web" { terminalWebRuns.remove(sessionId) }
            if suppressTransientPresentation { return }
            markLiveRunActivity(sessionId: sessionId, at: event.createdAt)
            setSessionState(sessionId, .busy)
            liveRunStatusBySession[sessionId] = generationStartedLabel(runtimeId: event.runtimeId)
            DiagnosticsLog.shared.record("generation_state_applied", fields: [
                "state": SessionState.busy.rawValue,
                "sequence": String(event.sequence),
            ])
        case "GENERATION_STOPPED":
            if event.runtimeId == "runtime.web" { terminalWebRuns.insert(sessionId) }
            if event.payload["ok"]?.boolValue == false {
                let outcome = generationTerminalOutcome(for: event.payload)
                let isAntigravity = event.runtimeId == "runtime.antigravity"
                if outcome == .failed && !isAntigravity {
                    // Web DOM prefixes are transient and do not represent a durable reply.
                    // Antigravity publishes partial output as a durable MESSAGE_ADDED event.
                    discardStreamingPlaceholder(sessionId: sessionId)
                } else {
                    await preservePartialAssistantOutput(sessionId: sessionId)
                }
                await settleRunningToolRows(sessionId: sessionId, status: "Interrupted")
                let state: SessionState
                switch outcome {
                case .canceled, .interrupted:
                    state = .idle
                case .unknown:
                    state = .unknown
                case .failed:
                    state = .error
                }
                setSessionState(sessionId, state)
                DiagnosticsLog.shared.record("generation_state_applied", fields: [
                    "state": state.rawValue,
                    "sequence": String(event.sequence),
                ])
                liveRunStatusBySession.removeValue(forKey: sessionId)
                clearLiveRunActivity(sessionId: sessionId)
                let code = event.payload["errorCode"]?.stringValue ?? "GENERATION_FAILED"
                let message = event.payload["errorMessage"]?.stringValue
                if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    errors[sessionId] = message
                } else {
                    switch outcome {
                    case .canceled:
                        errors[sessionId] = "生成已取消；已保留当前可见的部分输出。"
                    case .interrupted:
                        errors[sessionId] = "生成已中断；已保留当前可见的部分输出，请核对原会话后再重试。"
                    case .unknown:
                        errors[sessionId] = "生成结果未知；已保留当前可见的部分输出，请核对原会话后再重试。"
                    case .failed:
                        if code == "PROVIDER_RATE_LIMITED" {
                            errors[sessionId] = "ChatGPT 请求过快，当前会话已被临时限流。本次回答未完成，RemoteAI 没有保存截断内容，请稍后重试。"
                        } else {
                            errors[sessionId] = "本次生成未完成（\(code)）。请核对原会话后再重试。"
                        }
                    }
                }
            } else {
                flushStreaming(sessionId: sessionId)
                setSessionState(sessionId, .idle)
                DiagnosticsLog.shared.record("generation_state_applied", fields: [
                    "state": SessionState.idle.rawValue,
                    "sequence": String(event.sequence),
                ])
                liveRunStatusBySession.removeValue(forKey: sessionId)
                clearLiveRunActivity(sessionId: sessionId)
                errors[sessionId] = nil
            }
        case "SESSION_STATUS":
            if event.payload["providerSurface"]?.boolValue == true {
                let degraded = event.payload["state"]?.stringValue == "degraded"
                let issue: RemoteProviderSurfaceIssue? = degraded ? RemoteProviderSurfaceIssue(
                    code: event.payload["code"]?.stringValue ?? "PROVIDER_UNAVAILABLE",
                    state: event.payload["issueState"]?.stringValue ?? event.payload["providerState"]?.stringValue ?? "degraded",
                    message: event.payload["message"]?.stringValue ?? "ChatGPT 网页当前不可用，RemoteAI 正在等待恢复。",
                    retryable: event.payload["retryable"]?.boolValue == true,
                    at: event.payload["at"]?.stringValue.flatMap(RemoteAIDate.parse),
                    originalMessage: event.payload["originalMessage"]?.stringValue
                ) : nil
                let surfaceState = event.payload["state"]?.stringValue ?? "unknown"
                let eventIssue: RemoteProviderSurfaceIssue?
                if degraded {
                    eventIssue = issue
                } else if surfaceState == "unknown",
                          let code = event.payload["code"]?.stringValue,
                          let message = event.payload["message"]?.stringValue {
                    eventIssue = RemoteProviderSurfaceIssue(
                        code: code,
                        state: event.payload["issueState"]?.stringValue ?? event.payload["providerState"]?.stringValue ?? "degraded",
                        message: message,
                        retryable: event.payload["retryable"]?.boolValue == true,
                        at: event.payload["at"]?.stringValue.flatMap(RemoteAIDate.parse),
                        originalMessage: event.payload["originalMessage"]?.stringValue
                    )
                } else {
                    eventIssue = nil
                }
                applyWebProviderSurfaceIssue(
                    sessionId: sessionId,
                    issue: eventIssue,
                    surfaceState: surfaceState,
                    statusObservedAt: event.payload["statusObservedAt"]?.stringValue.flatMap(RemoteAIDate.parse)
                        ?? event.payload["at"]?.stringValue.flatMap(RemoteAIDate.parse)
                        ?? event.createdAt
                )
                return
            }
            await requestMetadataRefresh()
        case "WEB_BINDING_CHANGED":
            let reason = event.payload["reason"]?.stringValue ?? "unknown"
            let activeTabId = event.payload["activeTabId"]?.intValue
            if activeTabId == nil && ["tabClosed", "conversationContextChanged", "projectContextChanged", "tabReassignedToRegisteredConversation"].contains(reason) {
                webBindingDetachedSessions.insert(sessionId)
                webChatBindingFaultAtBySession[sessionId] = event.createdAt
                // A binding fault belongs to this exact Chat, not a global
                // notice that could be shown while another Chat is selected.
                switch reason {
                case "tabClosed":
                    webChatRecoveryNotesBySession[sessionId] = "本 Chat 的电脑端 ChatGPT 标签页已关闭；原历史缓存保留，旧 Assistant 仍未证明完整。需人工核验原网页和绑定，不会自动重发未知结果消息。"
                case "conversationContextChanged":
                    webChatRecoveryNotesBySession[sessionId] = "本 Chat 的电脑端标签已切换到其他对话；保留原 Session/Project 及历史，当前网页不可作为旧历史来源。"
                case "projectContextChanged":
                    webChatRecoveryNotesBySession[sessionId] = "本 Chat 的电脑端标签已切换到其他 Project；保留原 Session/Project 及历史，禁止跨 Project 读取。"
                default:
                    webChatRecoveryNotesBySession[sessionId] = "本 Chat 的电脑端标签绑定发生变化；当前网页身份待核验，旧 Assistant 历史未证明完整。"
                }
                if let note = webChatRecoveryNotesBySession[sessionId] {
                    try? await cache.put(StoredWebBindingFault(machineId: machine.id, sessionId: sessionId,
                        observedAt: event.createdAt, note: note, instanceId: event.instanceId),
                        key: Self.webBindingFaultKey(sessionId))
                }
            } else if activeTabId != nil, webBindingDetachedSessions.contains(sessionId) {
                // Events can arrive after this tab was reassigned or navigated;
                // do not silently clear a real tabClosed failure.
                webChatRecoveryNotesBySession[sessionId] = "本 Chat 收到重新绑定事件，但旧标签断开状态尚未重新核验；请检查并重新连接当前 Chat。旧 Assistant 不自动判定为已恢复。"
            }
            await requestMetadataRefresh()
        case "WEB_PAGE_REGISTERED":
            // The Windows browser bridge publishes the stable Project/conversation
            // identity as soon as a desktop Chat becomes observable. Apply that exact
            // registration locally so a new in-progress desktop conversation appears
            // on the phone immediately instead of waiting for generation completion or
            // a later Project DOM scan.
            await applyWebPageRegistrationEvent(event, sessionId: sessionId, suppressPresentation: suppressTransientPresentation)
            if event.payload["activeTabId"]?.intValue != nil,
               webBindingDetachedSessions.contains(sessionId) {
                // Registration is only a trigger: the exact source remains
                // untrusted until an independent strict Provider read succeeds.
                webChatRecoveryNotesBySession[sessionId] =
                    "检测到原 Chat 重新出现，正在后台核验 Provider 身份；旧消息保留。"
                if !suppressTransientPresentation,
                   machine.state == .online, !isSuspended,
                   passiveOriginalHistoryRecoverySessions.insert(sessionId).inserted {
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        defer { self.passiveOriginalHistoryRecoverySessions.remove(sessionId) }
                        try? await Task.sleep(nanoseconds: 300_000_000)
                        await self.recoverArchivedWebHistoryOnVisibleOpen(sessionId)
                    }
                }
            }
            await requestMetadataRefresh()
        case "SESSION_CREATED", "SESSION_UPDATED", "SESSION_RENAMED", "WEB_PAGE_UNREGISTERED":
            await requestMetadataRefresh()
        case "COMMAND_RESULT", "COMMAND_REJECTED":
            if let raw = event.payload["commandId"]?.stringValue, let commandId = UUID(uuidString: raw) {
                if event.type == "COMMAND_RESULT" {
                    // This event acknowledges acceptance, including a queued CLI
                    // instruction. Only its send response/getCommandOutcome can
                    // settle delivery; otherwise receipt reconciliation is skipped.
                    if cliSendRecords.values.contains(where: { $0.contains(where: { $0.id == commandId }) }) { break }
                    let generation = lifecycleGeneration
                    let pending = try? await cache.get(RemoteCommand.self, key: Self.pendingCommandKey(commandId, machineId: machine.id))
                    guard generation == lifecycleGeneration, !isSuspended else { return }
                    if let pending, pending.action == "sendMessage",
                       pending.runtimeId == "runtime.codex" || pending.runtimeId == "runtime.cloudcode" { break }
                    commandStates[commandId] = .completed
                } else {
                    let errorCode = event.payload["errorCode"]?.stringValue ?? ""
                    let uncertainSend = ["WEB_SEND_DELIVERY_UNKNOWN", "SEND_DELIVERY_UNKNOWN", "CLI_SEND_DELIVERY_UNKNOWN", "CLI_RECEIPT_UNKNOWN"].contains(errorCode)
                    if uncertainSend {
                        // Dispatch was attempted but provider delivery was not verified.
                        // Preserve any confirmed completion; never downgrade uncertainty to a retryable failure.
                        if commandStates[commandId] != .completed && commandStates[commandId] != .queued { commandStates[commandId] = .unknown }
                    } else {
                        commandStates[commandId] = .failed
                    }
                }
            }
        default:
            break
        }
    }

    private func applyWebProviderSurfaceIssue(
        sessionId: String,
        issue: RemoteProviderSurfaceIssue?,
        surfaceState: String,
        statusObservedAt: Date?,
        requestStartedAt: Date? = nil
    ) {
        if let requestStartedAt,
           let lastReceivedAt = webProviderStatusReceivedAtBySession[sessionId],
           requestStartedAt < lastReceivedAt {
            DiagnosticsLog.shared.record("stale_web_provider_status_ignored", fields: ["session": sessionId], level: "WARN")
            return
        }
        // A delayed Relay event or earlier status RPC must not reintroduce a
        // resolved Try Again / connection error after a newer provider observation.
        // Compare source timestamps for this same Chat, not arrival order on iOS.
        if let statusObservedAt,
           let latest = webProviderSurfaceObservedAtBySession[sessionId],
           statusObservedAt < latest {
            DiagnosticsLog.shared.record("older_web_provider_observation_ignored", fields: ["session": sessionId], level: "WARN")
            return
        }
        webProviderStatusReceivedAtBySession[sessionId] = Date()
        webProviderSurfaceStateBySession[sessionId] = surfaceState
        if let statusObservedAt {
            webProviderSurfaceObservedAtBySession[sessionId] = statusObservedAt
        } else {
            webProviderSurfaceObservedAtBySession.removeValue(forKey: sessionId)
        }

        if surfaceState == "degraded", let issue {
            let message = issue.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "ChatGPT 网页当前不可用，RemoteAI 正在等待恢复。"
                : issue.message
            let normalizedIssue = RemoteProviderSurfaceIssue(
                code: issue.code,
                state: issue.state,
                message: message,
                retryable: issue.retryable,
                at: issue.at,
                originalMessage: issue.originalMessage
            )
            let previousIssue = webProviderIssuesBySession[sessionId]
            let previousMessage = previousIssue?.message
            let previousState = previousIssue?.state
            webProviderIssuesBySession[sessionId] = normalizedIssue
            webProviderRecoveryObservedAtBySession.removeValue(forKey: sessionId)
            errors[sessionId] = message

            let currentState = sessions.first(where: { $0.id == sessionId })?.state
            if currentState == .busy || currentState == .waiting {
                liveRunStatusBySession[sessionId] = message
            }
            if previousMessage != message || previousState != issue.state {
                DiagnosticsLog.shared.record("web_provider_surface_issue", fields: [
                    "session": sessionId,
                    "state": issue.state,
                    "code": issue.code,
                    "retryable": String(issue.retryable),
                ], level: "WARN")
            }
            return
        }

        if surfaceState == "unknown" {
            guard let issue else { return }
            let message = issue.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "ChatGPT 网页当前状态无法确认；保留最近一次异常信息。"
                : issue.message
            let retainedIssue = RemoteProviderSurfaceIssue(
                code: issue.code,
                state: issue.state,
                message: message,
                retryable: issue.retryable,
                at: issue.at,
                originalMessage: issue.originalMessage
            )
            let previousMessage = webProviderIssuesBySession[sessionId]?.message
            webProviderIssuesBySession[sessionId] = retainedIssue
            if errors[sessionId] == nil || errors[sessionId] == previousMessage {
                errors[sessionId] = message
            }
            return
        }

        guard surfaceState == "online",
              let previousIssue = webProviderIssuesBySession.removeValue(forKey: sessionId) else { return }
        let previousMessage = previousIssue.message
        if let statusObservedAt {
            webProviderRecoveryObservedAtBySession[sessionId] = statusObservedAt
        } else {
            webProviderRecoveryObservedAtBySession.removeValue(forKey: sessionId)
        }
        if errors[sessionId] == previousMessage { errors[sessionId] = nil }
        if liveRunStatusBySession[sessionId] == previousMessage {
            let currentState = sessions.first(where: { $0.id == sessionId })?.state
            if currentState == .busy || currentState == .waiting {
                liveRunStatusBySession[sessionId] = "ChatGPT 网页已恢复，正在继续处理…"
            } else {
                liveRunStatusBySession.removeValue(forKey: sessionId)
            }
        }
        DiagnosticsLog.shared.record("web_provider_surface_recovered", fields: [
            "session": sessionId,
            "previousState": previousIssue.state,
        ])
    }

    func clearRecentSystemNotice() {
        recentSystemNotice = nil
    }

    private func applyTransportHealth(_ event: TransportHealthEvent) {
        desktopStatusUpdatedAt = event.at
        switch event.channel {
        case .relay:
            let wasOnline = desktopRelayConnected == true
            desktopRelayConnected = event.state == .online
            if event.state == .online {
                let recovered = systemTransportOfflineChannels.remove("device-relay") != nil
                Task { await self.markCLIErrorSourceRecovered("relay") }
                if recovered && !wasOnline && !deferringTransientConnectionPresentation {
                    recentSystemNotice = "手机到 Cloudflare Relay 的连接已恢复；正在核对 Windows Agent 和当前会话。"
                }
                return
            }
            if event.state == .connecting { return }
            systemTransportOfflineChannels.insert("device-relay")
            if event.state == .offline {
                let relayMsg = event.detail ?? "WebSocket 1006 / Cloudflare Relay 连接中断，正在自动重连。"
                let is1006 = relayMsg.contains("1006") || (connectionPhase == .reconnecting)
                let record = CLIErrorRecord.make(
                    code: is1006 ? "WS_1006" : "RELAY_DISCONNECTED",
                    message: relayMsg,
                    at: event.at,
                    sessionId: nil,
                    source: "relay",
                    retrying: true,
                    needsManualAction: false
                )
                Task { await self.appendCLIErrorRecord(record, for: nil) }
            }
            if machine.state == .online && event.state == .offline {
                deferTransientConnectionPresentation(graceNanoseconds: Self.relayPresentationGraceNanoseconds)
            }
            if machine.state == .online || connectionPhase == .online {
                machine.state = .connecting
                connectionPhase = .reconnecting
            }
            if event.state == .offline {
                errors["connection"] = "Cloudflare Relay 连接已断开，RemoteAI 正在重连；已确认的命令和事件游标会保留。"
                // A short 1006 remains in diagnostics; it need not flash a notice.
            } else if connectionPhase == .reconnecting {
                errors["connection"] = "Cloudflare Relay 正在重连；Windows Agent 状态将于 Relay 恢复后重新核对。"
            }

        case .agent:
            switch event.state {
            case .online:
                // Health events may wake the existing monitor, but never start
                // authentication here. The monitor owns and serializes status probes.
                _ = connectionMonitorWakeContinuation?.yield(())
                desktopAgentConnected = true
                let recovered = systemTransportOfflineChannels.remove("windows-agent") != nil
                Task { await self.markCLIErrorSourceRecovered("windows-agent") }
                if machine.state != .online {
                    machine.state = .connecting
                    connectionPhase = .authenticating
                } else {
                    // A short 1006 recovered inside the grace window. The phone never
                    // left the durable Relay path, so restore the normal phase without
                    // forcing a second authentication/reconnect cycle.
                    connectionPhase = .online
                    errors["connection"] = nil
                    endTransientConnectionPresentation()
                }
                if recovered && !deferringTransientConnectionPresentation {
                    recentSystemNotice = "Windows Agent 已重新连上 Relay，正在补同步当前会话。"
                }
                scheduleWebTabsRefreshAfterConnectivityRecovery(reason: "agent-online")
            case .connecting, .reconnecting:
                if machine.state != .online {
                    // During initial connection there is no previously authenticated
                    // command-capable path to preserve, so surface the reconnect state.
                    desktopAgentConnected = false
                    systemTransportOfflineChannels.insert("windows-agent")
                    machine.state = .connecting
                    connectionPhase = .windowsReconnecting
                    errors["connection"] = "Windows Agent 正在重新连接 Relay；手机到 Relay 本身仍保持连接。"
                } else {
                    // The Relay keeps reliable device->Agent commands queued during the
                    // short Windows 1006 grace window, and CloudflareTransport deliberately
                    // keeps agentOnline command-capable until that grace expires. Do not
                    // turn a 1-4 second self-healing reconnect into a visible disconnect
                    // banner or an orange "Agent offline" line in an active chat.
                    desktopAgentConnected = true
                    connectionPhase = .online
                    errors["connection"] = nil
                }
            case .offline:
                endTransientConnectionPresentation()
                desktopAgentConnected = false
                systemTransportOfflineChannels.insert("windows-agent")
                machine.state = .offline
                connectionPhase = .windowsOffline
                errors["connection"] = "Windows Agent 离线 — 手机仍连接 Cloudflare Relay，将在电脑恢复后自动补同步。"
                recentSystemNotice = "Windows Agent 已确认离线；Cloudflare Relay 连接仍会保持，电脑恢复后会自动继续。"
                let agentRecord = CLIErrorRecord.make(
                    code: "AGENT_OFFLINE",
                    message: event.detail ?? "Windows Agent 当前离线，等待恢复后自动同步历史与状态。",
                    at: event.at,
                    sessionId: nil,
                    source: "windows-agent",
                    retrying: false,
                    needsManualAction: false
                )
                Task { await self.appendCLIErrorRecord(agentRecord, for: nil) }
            }
        }
    }

    private func scheduleWebTabsRefreshAfterConnectivityRecovery(reason: String) {
        guard webTabsRefreshNeedsConnectivityRetry else { return }
        let generation = lifecycleGeneration
        Task { @MainActor [weak self] in
            guard let self,
                  generation == self.lifecycleGeneration,
                  !self.isSuspended,
                  self.machine.state == .online,
                  self.webTabsRefreshNeedsConnectivityRetry else { return }
            // Claim the one pending read-only recovery before suspending for network IO.
            // Do not create a second polling loop or repeat any provider send.
            self.webTabsRefreshNeedsConnectivityRetry = false
            DiagnosticsLog.shared.record("web_tabs_connectivity_recovery", fields: ["reason": reason])
            await self.refreshOpenWebTabs()
        }
    }

    private func scheduleWebProjectsRefreshAfterConnectivityRecovery(reason: String) {
        let generation = lifecycleGeneration
        Task { @MainActor [weak self] in
            guard let self,
                  generation == self.lifecycleGeneration,
                  !self.isSuspended,
                  self.machine.state == .online,
                  self.desktopBrowserConnected != false,
                  self.webProjectsRefreshNeedsConnectivityRetry else { return }
            self.webProjectsRefreshNeedsConnectivityRetry = false
            DiagnosticsLog.shared.record("projects_refresh_connectivity_recovery", fields: [
                "reason": reason,
                "cachedCount": String(self.webProjects.count),
            ])
            await self.refreshWebProjects(force: false)
        }
    }

    private func applyAgentStatusSnapshot(_ snapshot: AgentStatusSnapshot) {
        lastOnlineHeadProbe = Date()
        let previousBrowser = desktopBrowserConnected
        desktopAgentConnected = true
        desktopBrowserConnected = snapshot.browserConnected
        if let relayOnline = snapshot.relayOnline { desktopRelayConnected = relayOnline }
        desktopStatusUpdatedAt = Date()

        if snapshot.browserConnected == false {
            systemTransportOfflineChannels.insert("browser-bridge")
            recentSystemNotice = "电脑端 Agent 已连接，但 Browser Bridge 当前离线；手机仍会保持连接并等待浏览器控制恢复。"
        } else if snapshot.browserConnected == true {
            let hadOfflineMarker = systemTransportOfflineChannels.remove("browser-bridge") != nil
            if previousBrowser == false || hadOfflineMarker {
                recentSystemNotice = "电脑端 Browser Bridge 已恢复，当前会话正在补同步。"
                scheduleWebProjectsRefreshAfterConnectivityRecovery(reason: "browser-status-recovered")
            }
        }
    }

    private func applyTransportStatusEvent(_ event: RemoteEvent) {
        let channel = event.payload["channel"]?.stringValue ?? "relay"
        let state = event.payload["state"]?.stringValue?.lowercased() ?? "unknown"
        let label: String
        switch channel {
        case "browser-bridge": label = "电脑端 Browser Bridge"
        default: label = "电脑端 Relay"
        }
        let time = event.createdAt.formatted(date: .omitted, time: .standard)

        if state == "offline" {
            systemTransportOfflineChannels.insert(channel)
            // Windows Relay status events are durable diagnostics. A brief Agent-side
            // 1006 cannot reach the phone until the Agent is already connected again,
            // while the live Relay health path separately applies a 12-second grace.
            // Recording the historical event as a user-visible banner therefore makes
            // successful self-healing look like a fresh disconnect.
            if channel != "relay" {
                recentSystemNotice = "\(label) 于 \(time) 断开，RemoteAI 正在自动恢复连接。"
            }
            DiagnosticsLog.shared.record("remote_transport_offline", fields: ["channel": channel, "at": time], level: "WARN")
            return
        }
        if state == "online", systemTransportOfflineChannels.remove(channel) != nil {
            if channel != "relay" {
                recentSystemNotice = "\(label) 已于 \(time) 恢复；刚刚发生过一次断连，当前会话正在补同步。"
            }
            DiagnosticsLog.shared.record("remote_transport_recovered", fields: ["channel": channel, "at": time])
            if channel == "browser-bridge" {
                desktopBrowserConnected = true
                scheduleWebProjectsRefreshAfterConnectivityRecovery(reason: "browser-transport-recovered")
            }
        }
    }

    private func processStatusLabel(for content: String) -> String {
        // This is a status label, not an answer classifier. Do not lowercase and
        // repeatedly scan an ever-growing answer on MainActor for every event.
        guard content.utf8.count <= 512 else { return "正在生成回答…" }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "正在生成回答…" }
        let lower = trimmed.lowercased()
        if lower == "thinking" || lower.hasPrefix("thinking ") { return "思考中…" }
        if lower.contains("analyzing image") || lower.contains("analysing image") { return "正在分析图片…" }
        if lower.contains("generated image ready") || lower.contains("image ready") { return "图片已生成，正在同步…" }
        if lower.contains("generating image") || lower.contains("creating image") || lower.contains("drawing image") { return "正在生成图片…" }
        if lower.contains("searching the web") || lower == "searching" { return "正在搜索网页…" }
        if lower.contains("reading") && trimmed.count < 120 { return trimmed }
        if !trimmed.contains("\n"), trimmed.count <= 80 { return trimmed }
        return "正在生成回答…"
    }

    private func generationStartedLabel(runtimeId: String) -> String {
        switch runtimeId {
        case "runtime.codex": return "Codex 正在处理…"
        case "runtime.antigravity": return "Antigravity 正在处理…"
        default: return "ChatGPT 正在处理…"
        }
    }

    func webProcessStatusLabel(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "ChatGPT 正在处理…" }
        let lower = trimmed.lowercased()
        if lower == "thinking" || lower == "thinking..." { return "思考中…" }
        // Translate only generic chrome labels. Preserve English stage details like
        // "Searching files and verifying the final reply" verbatim for the phone.
        if lower == "searching" || lower == "searching the web" || lower == "search the web" { return "正在搜索网页…" }
        if lower == "reading" || lower == "browsing" { return "正在读取网页内容…" }
        if lower == "analyzing image" || lower == "analysing image" { return "正在分析图片…" }
        if lower == "generated image ready" || lower == "image ready" { return "图片已生成，正在同步…" }
        if lower == "generating image" || lower == "creating image" || lower == "drawing image" { return "正在生成图片…" }
        if lower == "responding" || lower == "chatgpt is responding" { return "正在生成回答…" }
        if lower == "response complete" || lower == "response completed" || lower == "response finished" { return "回答已生成，正在确认同步…" }
        if lower == "writing" || lower == "generating" || lower == "generating answer" { return "正在生成回答…" }
        return trimmed
    }

    private func isNonProcessWebChromeDetail(_ raw: String?) -> Bool {
        guard let raw else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        if lower == "check important info" || lower == "check important info."
            || lower == "check improve info" || lower == "check improve info." { return true }
        let compact = lower.replacingOccurrences(of: "’", with: "'")
        return compact == "can make mistakes"
            || compact == "can make mistakes."
            || compact.hasPrefix("can make mistakes. check important info")
            || compact.hasPrefix("can make mistakes. check improve info")
            || compact == "ai can make mistakes"
            || compact == "ai can make mistakes."
            || compact == "it's ai and can make mistakes"
            || compact == "it's ai and can make mistakes."
            || compact.hasPrefix("ai can make mistakes. check important info")
            || compact.hasPrefix("ai can make mistakes. check improve info")
            || compact.hasPrefix("it's ai and can make mistakes. check important info")
            || compact.hasPrefix("it's ai and can make mistakes. check improve info")
            || compact.hasPrefix("chatgpt can make mistakes. check important info")
            || compact.hasPrefix("chatgpt can make mistakes. check improve info")
    }

    private static func normalizedWebAssistantChromeText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        // ChatGPT's accessibility transcript can append static browser chrome after the
        // actual assistant answer. Strip only an exact trailing footer boundary so an
        // answer that quotes the same sentence in its body is preserved.
        let footerPattern = #"(?:^|\r?\n)\s*(?:(?:ChatGPT said|ChatGPT 说)\s*[：:]?\s*(?:\r?\n)\s*)?(?:(?:(?:It['’]?s\s+)?AI|ChatGPT)(?:\s+and)?\s+)?can make mistakes(?:\.\s*Check\s+(?:important|improve)\s+info\.?)?\s*$"#
        guard let range = trimmed.range(
            of: footerPattern,
            options: [.regularExpression, .caseInsensitive]
        ) else { return trimmed }
        return String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizedWebAssistantMessage(_ message: ChatMessage) -> ChatMessage {
        guard message.role == .assistant, message.kind == .text else { return message }
        var normalized = message
        normalized.text = normalizedWebAssistantChromeText(message.text)
        return normalized
    }

    func isTransientWebProcessDetail(_ raw: String?) -> Bool {
        guard let raw else { return true }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let lower = trimmed.lowercased()
        if lower == "thinking" || lower == "thinking..." { return true }
        if lower.hasPrefix("loading older messages") || lower == "stopped thinking" { return true }
        // Do not mistake substantive execution summaries for UI-only chrome.
        if lower == "searching" || lower == "searching the web" || lower == "search the web" { return true }
        if lower == "reading" || lower == "browsing" { return true }
        if lower == "analyzing image" || lower == "analysing image" { return true }
        if lower == "generated image ready" || lower == "image ready" { return true }
        if lower == "generating image" || lower == "creating image" || lower == "drawing image" { return true }
        if lower == "generation finished" || lower == "generation complete" { return true }
        if lower == "response complete" || lower == "response completed" || lower == "response finished" { return true }
        if lower == "chatgpt is responding" || lower == "chatgpt responding" || lower == "responding" { return true }
        if lower == "writing" || lower == "generating" || lower == "generating answer" { return true }
        if trimmed.hasPrefix("思考中")
            || trimmed.hasPrefix("正在搜索网页")
            || trimmed.hasPrefix("正在读取网页内容")
            || trimmed.hasPrefix("正在分析图片")
            || trimmed.hasPrefix("图片已生成，正在同步")
            || trimmed.hasPrefix("正在生成图片")
            || trimmed.hasPrefix("正在生成回答")
            || trimmed.hasPrefix("ChatGPT 正在处理")
            || trimmed.hasPrefix("回答已生成") {
            return true
        }
        return false
    }

    private func generationTerminalOutcome(for payload: [String: JSONValue]) -> GenerationTerminalOutcome {
        let reason = payload["reason"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let delivery = payload["delivery"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let code = payload["errorCode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""

        if delivery == "unknown" || reason.contains("unknown") { return .unknown }
        if ["canceled", "cancelled"].contains(reason)
            || code == "GENERATION_CANCELED"
            || payload["stopped"]?.boolValue == true {
            return .canceled
        }
        if reason == "interrupted" || code == "GENERATION_INTERRUPTED" { return .interrupted }
        if ["failed", "error", "provider-error"].contains(reason) || !code.isEmpty {
            return .failed
        }
        // A negative terminal event without a classified provider outcome is not
        // proof of failure or cancellation. Keep the transcript recoverable.
        return .unknown
    }

    private func preservePartialAssistantOutput(sessionId: String) async {
        let streamedText = assistantStreams[sessionId]?.text
        flushStreaming(sessionId: sessionId)
        if let stream = assistantStreams[sessionId] {
            stream.performance.stopFrames()
            assistantStreams.removeValue(forKey: sessionId)
        }
        incompleteAssistantStreams.removeValue(forKey: sessionId)
        if incompleteAssistantStreams.isEmpty, errors["sync"]?.hasPrefix("Streaming") == true {
            errors.removeValue(forKey: "sync")
        }
        streamingBuffers.removeValue(forKey: sessionId)

        guard var local = messagesBySession[sessionId] else { return }
        var changed: [ChatMessage] = []
        for index in local.indices where local[index].role == .assistant
            && local[index].kind == .text
            && local[index].toolStatus == "Streaming" {
            if let streamedText { local[index].text = streamedText }
            local[index].toolStatus = nil
            changed.append(local[index])
        }
        if !changed.isEmpty {
            messagesBySession[sessionId] = local
            await persistTranscriptMessages(changed)
        }
    }

    private func setSessionState(_ sessionId: String, _ state: SessionState) {
        if let index = sessions.firstIndex(where: { $0.id == sessionId }), sessions[index].state != state {
            let webTerminal = sessions[index].instanceId == "web.chatgpt"
                && state != .busy && state != .waiting
            sessions[index].state = state
            if webTerminal {
                // The caller clears its live progress marker after setting the
                // terminal state; reconcile on the next MainActor turn.
                Task { @MainActor [weak self] in
                    self?.resumeDeferredWebProjectsRefreshIfIdle()
                }
            }
        }
    }

    private func markLiveRunActivity(sessionId: String, at: Date) {
        if let current = liveRunActivityAtBySession[sessionId], current >= at { return }
        liveRunActivityAtBySession[sessionId] = at
    }

    private func clearLiveRunActivity(sessionId: String) {
        liveRunActivityAtBySession.removeValue(forKey: sessionId)
    }

    private func bufferStreaming(sessionId: String, id: String, content: String, attachments: [MessageAttachment], sequence: Int64, deferPresentation: Bool = false) {
        streamingBuffers[sessionId] = (id, content, sequence, attachments)
        if deferPresentation { return }
        if flushTask == nil {
            let byteCount = assistantStreams[sessionId]?.utf8Count ?? content.utf8.count
            let delay = Self.streamingFlushDelayNanoseconds(forByteCount: byteCount)
            flushTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: delay)
                self?.flushAllStreaming()
            }
        }
    }

    private func flushStreaming(sessionId: String) {
        guard let item = streamingBuffers.removeValue(forKey: sessionId) else { return }
        let stream = assistantStreams[sessionId]
        stream?.flushPresentation()
        // Incremental streams publish through their own row, without copying the
        // message array or invalidating the ChatView on every presentation tick.
        if stream != nil,
           let existing = messagesBySession[sessionId]?.first(where: { $0.id == item.id }),
           existing.attachments == item.attachments { return }
        var list = messagesBySession[sessionId, default: []]
        if let index = list.firstIndex(where: { $0.id == item.id }) {
            guard list[index].text != item.text || list[index].attachments != item.attachments else { return }
            list[index].text = item.text
            list[index].attachments = item.attachments
            // Text/attachments do not change the established sort key.
            messagesBySession[sessionId] = list
        } else {
            list.append(ChatMessage(id: item.id, sessionId: sessionId, sequence: item.sequence, role: .assistant, kind: .text, text: item.text, toolName: nil, toolStatus: "Streaming", detail: nil, attachments: item.attachments, createdAt: Date()))
            messagesBySession[sessionId] = sortedMessages(list)
        }
    }

    private func flushAllStreaming() {
        for sessionId in Array(streamingBuffers.keys) { flushStreaming(sessionId: sessionId) }
        flushTask = nil
    }

    private func normalizedWebTranscriptUserText(_ value: String) -> String {
        var text = value.replacingOccurrences(
            of: #"\r?\n(?:Worked|Thought)\s+for\s+[^\r\n]+\s*$"#,
            with: "",
            options: .regularExpression
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = text.components(separatedBy: .newlines)
        guard lines.count > 1 else { return text }

        let processPattern = #"^(?:thinking|reasoning|deep thinking|investigat(?:ing|ed)\b|inspect(?:ing|ed)\b|clarif(?:ying|ied)\b|repair(?:ing|ed)\b|fix(?:ing|ed)\b|continu(?:ing|ed)\b|resum(?:ing|ed)\b|analy[sz](?:ing|ed)\b|review(?:ing|ed)\b|search(?:ing|ed)\b|read(?:ing)?\b|edit(?:ing|ed)\b|patch(?:ing|ed)\b|test(?:ing|ed)\b|verif(?:ying|ied)\b|validat(?:ing|ed)\b|build(?:ing|t)\b|packag(?:ing|ed)\b|explor(?:ing|ed)\b|assess(?:ing|ed)\b|using tool\b|tool call\b|web search\b|思考|深度思考|分析|检查|调查|澄清|修复|搜索|读取|编辑|测试|验证|构建|打包)(?:\s|$)"#
        var cut = lines.count
        for index in 1..<lines.count {
            let current = lines[index].trimmingCharacters(in: .whitespacesAndNewlines)
            if current.isEmpty { continue }
            let next = index + 1 < lines.count
                ? lines[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let previousBlank = lines[index - 1].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let repeatedStatus = !next.isEmpty && current.compare(next, options: .caseInsensitive) == .orderedSame
            let processLine = current.range(of: processPattern, options: [.regularExpression, .caseInsensitive]) != nil
            let networkError = current.range(
                of: #"^(?:A network error occurred\. Please check your connection and try again\.?|Our systems are thinking a bit more about this request before responding\.?|Resume stream unavailable|Stopped thinking|Loading older messages[.…]*|(?:Worked|Thought)\s+for\s+[.…]+)$"#,
                options: [.regularExpression, .caseInsensitive]
            ) != nil
            if (processLine && (repeatedStatus || previousBlank)) || networkError {
                cut = index
                break
            }
        }
        if cut < lines.count {
            text = lines[..<cut].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private func collapseWebTranscriptArtifacts(sessionId: String) async {
        guard var list = messagesBySession[sessionId], !list.isEmpty else { return }
        var removeIDs = Self.adjacentExactWebAssistantDuplicateIDs(list)

        // Accessibility-only ChatGPT transcripts can append reasoning duration and
        // live process labels underneath the user body. Normalize the first contaminated
        // copy in place, then remove only adjacent duplicates created by the same chrome.
        // Exact repeated user prompts without any chrome are intentionally preserved.
        var changedUsers: [ChatMessage] = []
        var lastKeptUserIndex: Int?
        var contaminatedUserIDs = Set<String>()
        for index in list.indices {
            guard list[index].role == .user else {
                lastKeptUserIndex = nil
                continue
            }
            let raw = list[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = normalizedWebTranscriptUserText(raw)
            let contaminated = !normalized.isEmpty && normalized != raw
            if contaminated {
                list[index].text = normalized
                contaminatedUserIDs.insert(list[index].id)
                changedUsers.append(list[index])
            }
            if let previousIndex = lastKeptUserIndex {
                let previous = list[previousIndex]
                let previousNormalized = normalizedWebTranscriptUserText(previous.text)
                if !normalized.isEmpty,
                   previousNormalized == normalized,
                   (previous.attachments ?? []).isEmpty,
                   (list[index].attachments ?? []).isEmpty,
                   (contaminated || contaminatedUserIDs.contains(previous.id)) {
                    removeIDs.insert(list[index].id)
                    continue
                }
            }
            lastKeptUserIndex = index
        }

        // A stale accessibility fallback could also surface another chat's short title
        // as a second adjacent assistant bubble. Restrict cleanup to a title that is
        // already known in the local session catalog and follows a substantial answer.
        let otherSessionTitles = Set(sessions
            .filter { $0.id != sessionId }
            .map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.count <= 80 })
        if list.count > 1 {
            for index in 1..<list.count {
                let previous = list[index - 1]
                let current = list[index]
                guard previous.role == .assistant,
                      current.role == .assistant,
                      previous.kind == .text,
                      current.kind == .text,
                      previous.toolStatus != "Streaming",
                      current.toolStatus != "Streaming" else { continue }
                let previousText = previous.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let currentText = current.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if currentText.count <= 80,
                   previousText.count >= 160,
                   otherSessionTitles.contains(currentText) {
                    removeIDs.insert(current.id)
                    continue
                }
                // Canonical DOM reconciliation can arrive as a longer adjacent row.
                // Keep only the complete version inside one assistant-only run window.
                if currentText.count > previousText.count, currentText.hasPrefix(previousText) {
                    removeIDs.insert(previous.id)
                } else if previousText.count > currentText.count, previousText.hasPrefix(currentText) {
                    removeIDs.insert(current.id)
                }
            }
        }

        let persistedUserChanges = changedUsers.filter { !removeIDs.contains($0.id) }
        if !removeIDs.isEmpty {
            list.removeAll { removeIDs.contains($0.id) }
        }
        guard !removeIDs.isEmpty || !persistedUserChanges.isEmpty else { return }
        messagesBySession[sessionId] = list
        if !persistedUserChanges.isEmpty {
            await persistTranscriptMessages(persistedUserChanges)
        }
        for messageID in removeIDs {
            try? await cache.deleteMessage(id: messageID)
        }
        DiagnosticsLog.shared.record("web_transcript_artifacts_collapsed", fields: [
            "session": sessionId,
            "removed": String(removeIDs.count),
            "normalizedUsers": String(persistedUserChanges.count),
        ])
    }

    private func discardStreamingPlaceholder(sessionId: String) {
        if let stream = assistantStreams[sessionId] {
            stream.performance.stopFrames()
            assistantStreams.removeValue(forKey: sessionId)
        }
        incompleteAssistantStreams.removeValue(forKey: sessionId)
        if incompleteAssistantStreams.isEmpty, errors["sync"]?.hasPrefix("Streaming") == true {
            errors.removeValue(forKey: "sync")
        }
        streamingBuffers.removeValue(forKey: sessionId)
        if let current = messagesBySession[sessionId],
           current.contains(where: { $0.role == .assistant && ($0.toolStatus == "Streaming" || $0.id == "stream-\(sessionId)") }) {
            var updated = current
            updated.removeAll { $0.role == .assistant && ($0.toolStatus == "Streaming" || $0.id == "stream-\(sessionId)") }
            messagesBySession[sessionId] = updated
        }
    }

    func streamingFullText(sessionId: String, fallback: String) -> String {
        assistantStreams[sessionId]?.text ?? fallback
    }

    // After a process restart the durable global cursor can outlive a transient
    // stream. Replay that one object from its reset using the existing events-since
    // API; never rewind the global cursor or reapply historical side effects.
    private func restoreAssistantStream(through target: RemoteEvent) async -> Bool {
        guard let sessionId = target.sessionId,
              let streamId = target.payload["streamId"]?.stringValue,
              let targetRevision = target.payload["revision"]?.intValue,
              let start = target.payload["streamStartSequence"]?.intValue,
              start > 0, start <= target.sequence else { return false }
        let generation = lifecycleGeneration
        let activeTransport = transport
        var cursor = start - 1
        var restored: AssistantStream?
        do {
            // Bound work even for a malicious/stale pointer. A canonical final or
            // later full reset can always replace this transient state.
            for _ in 0..<100 {
                let page = try await activeTransport.delta(machineId: machine.id, after: cursor)
                guard generation == lifecycleGeneration, transport === activeTransport, !isSuspended else { return false }
                for event in page.events where event.sequence <= target.sequence && event.sessionId == sessionId && event.type == "MESSAGE_UPDATED" {
                    guard event.payload["streamId"]?.stringValue == streamId,
                          let revision = event.payload["revision"]?.intValue else { continue }
                    if let snapshot = event.payload["content"]?.stringValue {
                        restored = AssistantStream(id: streamId, revision: revision, text: snapshot)
                    } else if let delta = event.payload["contentDelta"]?.stringValue,
                              let base = event.payload["baseRevision"]?.intValue {
                        guard restored?.append(id: streamId, baseRevision: base, revision: revision, delta: delta) == true else { return false }
                    }
                }
                if let restored, restored.revision == targetRevision {
                    if assistantStreams[sessionId]?.id != streamId || (assistantStreams[sessionId]?.revision ?? 0) < targetRevision {
                        assistantStreams[sessionId] = restored
                    }
                    incompleteAssistantStreams.removeValue(forKey: sessionId)
                    if incompleteAssistantStreams.isEmpty, errors["sync"]?.hasPrefix("Streaming") == true { errors["sync"] = nil }
                    let attachments = (try? target.payload["attachments"]?.decode([MessageAttachment].self)) ?? []
                    bufferStreaming(sessionId: sessionId, id: "stream-\(sessionId)", content: restored.presentationText, attachments: attachments, sequence: target.sequence)
                    DiagnosticsLog.shared.record("stream_revision_recovered", fields: ["session": sessionId, "revision": String(targetRevision)])
                    return true
                }
                guard page.hasMore, page.nextCursor > cursor, page.nextCursor < target.sequence else { return false }
                cursor = page.nextCursor
            }
        } catch {
            DiagnosticsLog.shared.record("stream_revision_recovery_failed", fields: Self.diagnosticFields(for: error), level: "WARN")
        }
        return false
    }

    private func settleRunStateIfAuthoritativeFinalExists(_ remote: [ChatMessage], sessionId: String) async {
        guard let latestUserIndex = remote.lastIndex(where: { $0.role == .user }) else { return }
        let suffixStart = remote.index(after: latestUserIndex)
        guard suffixStart < remote.endIndex else { return }
        let authoritativeFinal = remote[suffixStart...]
            .filter { $0.role == .assistant && $0.kind == .text && $0.toolStatus != "Streaming" }
            .max(by: { $0.createdAt < $1.createdAt })
        guard let authoritativeFinal else { return }

        if let liveActivityAt = liveRunActivityAtBySession[sessionId], authoritativeFinal.createdAt < liveActivityAt {
            DiagnosticsLog.shared.record("stale_final_ignored", fields: [
                "session": sessionId,
                "finalAt": authoritativeFinal.createdAt.ISO8601Format(),
                "liveActivityAt": liveActivityAt.ISO8601Format(),
            ], level: "WARN")
            return
        }

        discardStreamingPlaceholder(sessionId: sessionId)
        terminalWebRuns.insert(sessionId)
        if liveRunStatusBySession[sessionId] != nil { liveRunStatusBySession.removeValue(forKey: sessionId) }
        clearLiveRunActivity(sessionId: sessionId)
        setSessionState(sessionId, .idle)
        // The historical Assistant could be older than a newer Provider fault.
        // Settling this old turn is not proof the webpage recovered.
        if errors[sessionId] != nil && webProviderIssuesBySession[sessionId] == nil {
            errors.removeValue(forKey: sessionId)
        }

        await settleRunningToolRows(sessionId: sessionId)
    }

    private func settleRunningToolRows(sessionId: String, toolName: String? = nil, status: String = "Completed") async {
        var changed: [ChatMessage] = []
        if var local = messagesBySession[sessionId] {
            for index in local.indices where local[index].kind == .toolEvent
                && local[index].toolStatus == "Running"
                && (toolName == nil || local[index].toolName == toolName) {
                local[index].toolStatus = status
                changed.append(local[index])
            }
            if !changed.isEmpty { messagesBySession[sessionId] = local }
        }
        if !changed.isEmpty { await persistTranscriptMessages(changed) }
    }

    func refreshCLISendReceipts(_ sessionId: String) async {
        guard machine.state == .online, !isSuspended,
              let route = routeForSession(sessionId),
              cliReceiptRefreshes.insert(sessionId).inserted else { return }
        defer { cliReceiptRefreshes.remove(sessionId) }
        let generation = lifecycleGeneration
        let activeTransport = transport
        let machineId = machine.id
        await loadCLISendRecords(sessionId)
        let records = (cliSendRecords[sessionId] ?? []).filter {
            $0.nativeQueue && $0.state == .completed && $0.nativeReceipt?.isConsumed != true
        }.suffix(50)
        for record in records {
            do {
                let query = RemoteCommand.make(machineId: machineId, runtimeId: route.runtimeId,
                    instanceId: route.instanceId, sessionId: sessionId, action: "getCommandOutcome",
                    payload: ["targetCommandId": .string(record.id.uuidString)])
                let response = try await activeTransport.execute(query)
                guard generation == lifecycleGeneration, transport === activeTransport,
                      self.machine.id == machineId, !isSuspended else { return }
                guard response.ok, let result = response.result?.objectValue,
                      result["status"]?.stringValue == "COMPLETED",
                      let outcome = try result["outcome"]?.decode(CommandResponseEnvelope.self),
                      outcome.ok, let value = outcome.result?.objectValue,
                      var current = cliSendRecords[sessionId]?.first(where: { $0.id == record.id }) else { continue }
                let previous = current
                try current.applyNativeReceipt(value)
                if current != previous { await saveCLISendRecord(current) }
            } catch {
                // Read failure never changes delivery state or authorizes a resend.
            }
        }
    }

    private func reconcilePendingCLISends(_ pending: [RemoteCommand], sessionId: String, generation: UInt64) async {
        let activeTransport = transport
        let activeMachineId = machine.id
        for command in pending where command.action == "sendMessage" && command.sessionId == sessionId {
            guard command.runtimeId == "runtime.codex" || command.runtimeId == "runtime.cloudcode",
                  commandStates[command.commandId] == nil || commandStates[command.commandId] == .unknown || commandStates[command.commandId] == .queued else { continue }
            do {
                // Opening history is read-only, including when Windows has no receipt.
                let query = RemoteCommand.make(machineId: activeMachineId, runtimeId: command.runtimeId,
                    instanceId: command.instanceId, sessionId: sessionId, action: "getCommandOutcome",
                    payload: ["targetCommandId": .string(command.commandId.uuidString)])
                let response = try await activeTransport.execute(query)
                guard generation == lifecycleGeneration, transport === activeTransport,
                      machine.id == activeMachineId, !isSuspended else { return }
                // History and status reads can overlap. A delayed queued/unknown
                // response must not revive a command another read already settled.
                if commandStates[command.commandId] == .completed || commandStates[command.commandId] == .failed
                    || commandStates[command.commandId] == .executing { continue }
                guard response.ok, let result = response.result?.objectValue else { continue }
                let status = result["status"]?.stringValue
                guard status == "COMPLETED" || status == "FAILED",
                      let outcome = try result["outcome"]?.decode(CommandResponseEnvelope.self) else {
                    commandStates[command.commandId] = .unknown
                    cliReceipts[sessionId] = "原指令的投递回执待确认；核对不会重复发送。"
                    continue
                }
                if status == "COMPLETED", outcome.ok {
                    let queued = outcome.result?.objectValue?["queued"]?.boolValue == true
                    commandStates[command.commandId] = queued ? .queued : .completed
                    if var record = cliSendRecords[sessionId]?.first(where: { $0.id == command.commandId }) {
                        record.state = queued ? .queued : .completed
                        await saveCLISendRecord(record)
                    }
                    if !queued { try? await cache.remove(key: Self.pendingCommandKey(command.commandId, machineId: activeMachineId)) }
                    if let text = command.payload["text"]?.stringValue {
                        try? await cache.clearDraft(matching: text, sessionId: sessionId)
                    }
                    let nativeQueue = ["native-queue-accepted", "native-inbox-dispatched"].contains(outcome.result?.objectValue?["delivery"]?.stringValue ?? "")
                    cliReceipts[sessionId] = nativeQueue ? CLISendRecord.pendingNativeLabel(runtimeId: command.runtimeId)
                        : queued ? "Windows 已将指令加入队列，尚未执行。" : "已核对 Windows 回执：指令已发送至 CLI。"
                    continue
                }
                guard !outcome.ok, let rejection = outcome.error,
                      rejection.code == "CAPABILITY_DENIED" else { continue }
                // This rejection occurs before dispatch; preserve its error, not a
                // phantom delivered user turn. Other uncertain failures stay pending.
                commandStates[command.commandId] = .failed
                if var record = cliSendRecords[sessionId]?.first(where: { $0.id == command.commandId }) {
                    record.state = .failed
                    await saveCLISendRecord(record)
                }
                try? await cache.remove(key: Self.pendingCommandKey(command.commandId, machineId: activeMachineId))
                await removeOptimisticCommandMessage(commandId: command.commandId, sessionId: sessionId)
                if !(cliErrorHistoryBySession[sessionId] ?? []).contains(where: {
                    $0.code == rejection.code && $0.message.contains(rejection.message)
                }) {
                    await recordCLIError(from: TransportError.remote(rejection.code, rejection.message),
                        sessionId: sessionId, action: "sendMessage", unknownDelivery: false)
                }
                cliReceipts[sessionId] = "已核对 Windows 回执：此前发送被拒绝，未提交给 CLI。错误记录保留。"
            } catch {
                // A failed receipt read never authorizes resubmission or cache deletion.
            }
        }
    }

    private func reconcilePendingUnknownCommands(with remote: [ChatMessage], sessionId: String) async {
        let unknownIds = commandStates.compactMap { $0.value == .unknown ? $0.key : nil }
        guard !unknownIds.isEmpty else { return }
        for id in unknownIds {
            guard let command = try? await cache.get(RemoteCommand.self, key: Self.pendingCommandKey(id, machineId: machine.id)),
                  command.sessionId == sessionId else { continue }
            // A CLI user echo is recorded before the native submission receipt.
            // Only the Windows command outcome can settle its delivery state.
            if command.runtimeId == "runtime.codex" || command.runtimeId == "runtime.cloudcode" { continue }
            let text = command.payload["text"]?.stringValue ?? ""
            let delivered = remote.contains { message in
                guard message.role == .user else { return false }
                if message.id.caseInsensitiveCompare(id.uuidString) == .orderedSame { return true }
                guard !text.isEmpty, message.text == text else { return false }
                // Identical prompts can be sent in separate operations minutes apart.
                // A provider turn older than this command is not evidence of this
                // operation's delivery. Allow only a small cross-device clock skew.
                let elapsed = message.createdAt.timeIntervalSince(command.createdAt)
                return elapsed >= -5 && elapsed < 300
            }
            if delivered {
                commandStates[id] = .completed
                try? await cache.remove(key: Self.pendingCommandKey(id, machineId: machine.id))
            }
        }
    }

    private func reconcileOptimisticUserEcho(_ serverMessage: ChatMessage, sessionId: String) async {
        if routeForSession(sessionId)?.runtimeId == "runtime.codex",
           let providerId = serverMessage.providerMessageId, providerId != serverMessage.id {
            // An authoritative native turn maps the old API ID to the original
            // client ID. Remove only that exact alias, never another equal prompt.
            messagesBySession[sessionId]?.removeAll { $0.id == providerId && $0.role == .user }
            try? await cache.deleteMessage(id: providerId)
        }
        // A history replay of an already displayed provider row cannot be the echo
        // of a new optimistic send with the same text.
        guard !messagesBySession[sessionId, default: []].contains(where: {
            $0.role == .user && $0.id == serverMessage.id
        }) else { return }
        guard let optimistic = messagesBySession[sessionId, default: []].last(where: {
            guard $0.role == .user, $0.sequence == nil,
                  UUID(uuidString: $0.id) != nil,
                  $0.text == serverMessage.text else { return false }
            // A paired live trace placed the canonical user timestamp 17 seconds
            // before the phone send. Keep a bounded tolerance, not a 180s backmatch.
            let elapsed = serverMessage.createdAt.timeIntervalSince($0.createdAt)
            return elapsed >= -30 && elapsed < 180
        }) else { return }
        // Publish provider echo and optimistic removal in the same transcript update.
        merge([serverMessage], into: sessionId, removing: [optimistic.id])
        try? await cache.deleteMessage(id: optimistic.id)
    }

    static func adjacentExactWebAssistantDuplicateIDs(_ messages: [ChatMessage]) -> Set<String> {
        guard messages.count > 1 else { return [] }
        var removeIDs = Set<String>()
        for index in 1..<messages.count {
            let previous = messages[index - 1]
            let current = messages[index]
            guard previous.role == .assistant,
                  current.role == .assistant,
                  previous.kind == .text,
                  current.kind == .text,
                  previous.toolStatus != "Streaming",
                  current.toolStatus != "Streaming" else { continue }
            let previousText = previous.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let currentText = current.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !previousText.isEmpty,
                  previousText == currentText,
                  (previous.attachments ?? []) == (current.attachments ?? []) else { continue }
            // The provider can re-materialize the same final answer under a new DOM
            // message id after reconnect/history reconciliation. Keep the newest
            // canonical row; a real repeated answer would have a user turn between it.
            removeIDs.insert(previous.id)
        }
        return removeIDs
    }

    static func staleAntigravityAssistantIDs(local: [ChatMessage], authoritative: [ChatMessage]) -> Set<String> {
        let authoritativeAssistants = authoritative.filter { $0.role == .assistant && $0.kind == .text }
        guard !authoritativeAssistants.isEmpty,
              let lower = authoritative.map(\.createdAt).min(),
              let upper = authoritative.map(\.createdAt).max() else { return [] }
        let authoritativeIDs = Set(authoritativeAssistants.map(\.id))
        // Live RemoteAI builds before the canonical transcript fix could persist an
        // intermediate Antigravity planner response under a random local message id.
        // Once the provider is idle, recent history is the authoritative transcript.
        // Limit pruning to assistant rows inside that exact recent-history time window;
        // user/optimistic rows and older paginated history are intentionally untouched.
        let paddedLower = lower.addingTimeInterval(-2)
        let paddedUpper = upper.addingTimeInterval(2)
        return Set(local.compactMap { message in
            guard message.role == .assistant,
                  message.kind == .text,
                  message.createdAt >= paddedLower,
                  message.createdAt <= paddedUpper,
                  !authoritativeIDs.contains(message.id) else { return nil }
            return message.id
        })
    }

    func reconcileAntigravityAuthoritativeAssistantWindow(_ authoritative: [ChatMessage], sessionId: String) async {
        let local = messagesBySession[sessionId, default: []]
        let staleIDs = Self.staleAntigravityAssistantIDs(local: local, authoritative: authoritative)
        guard !staleIDs.isEmpty else { return }
        // Publish the replacement transcript as one list update. Removing legacy
        // planner rows before awaiting cache deletion lets the visible LazyVStack
        // lay out a temporary, shorter history before canonical rows are merged.
        merge(authoritative, into: sessionId, removing: staleIDs)
        for id in staleIDs { try? await cache.deleteMessage(id: id) }
        DiagnosticsLog.shared.record("antigravity_history_reconciled", fields: [
            "session": sessionId,
            "removedAssistantRows": String(staleIDs.count),
        ])
    }

    private func mergeCLIHistory(_ incoming: [ChatMessage], sessionId: String) async {
        var legacyIDs = Set<String>()
        for message in incoming where message.id.hasPrefix("cli-tool-event-") {
            guard let raw = try? JSONSerialization.jsonObject(with: Data(message.text.utf8)),
                  let tool = raw as? [String: Any], let toolId = tool["id"] as? String else { continue }
            legacyIDs.insert("tool-\(sessionId)-\(toolId)")
        }
        let current = messagesBySession[sessionId, default: []]
        var incomingByID: [String: ChatMessage] = [:]
        for message in incoming where !(message.kind == .toolEvent
            && message.toolName == "ChatGPT Web"
            && isTransientWebProcessDetail(message.detail)) {
            incomingByID[message.id] = message
        }
        let incomingIDs = Set(incomingByID.keys)
        let visibleExisting = current.filter {
            !legacyIDs.contains($0.id)
                && !incomingIDs.contains($0.id)
                && !($0.kind == .toolEvent
                    && $0.toolName == "ChatGPT Web"
                    && isTransientWebProcessDetail($0.detail))
        }
        let visibleIncoming = sortedMessages(Array(incomingByID.values))
        let merged = mergeSortedMessages(visibleExisting, visibleIncoming)
        if current != merged { messagesBySession[sessionId] = merged }
        for id in legacyIDs { try? await cache.deleteMessage(id: id) }
    }

    private func mergeSortedMessages(_ current: [ChatMessage], _ incoming: [ChatMessage]) -> [ChatMessage] {
        var merged: [ChatMessage] = []
        merged.reserveCapacity(current.count + incoming.count)
        var currentIndex = 0
        var incomingIndex = 0
        while currentIndex < current.count && incomingIndex < incoming.count {
            let currentMessage = current[currentIndex]
            let incomingMessage = incoming[incomingIndex]
            if currentMessage.createdAt == incomingMessage.createdAt {
                if currentMessage.id < incomingMessage.id {
                    merged.append(currentMessage)
                    currentIndex += 1
                } else {
                    merged.append(incomingMessage)
                    incomingIndex += 1
                }
            } else if currentMessage.createdAt < incomingMessage.createdAt {
                merged.append(currentMessage)
                currentIndex += 1
            } else {
                merged.append(incomingMessage)
                incomingIndex += 1
            }
        }
        merged.append(contentsOf: current[currentIndex...])
        merged.append(contentsOf: incoming[incomingIndex...])
        return merged
    }

    private func persistTranscriptMessages(_ messages: [ChatMessage], runtimeId: String? = nil) async {
        guard let sessionId = messages.first?.sessionId else { return }
        let resolvedRuntimeId = runtimeId ?? routeForSession(sessionId)?.runtimeId
        if resolvedRuntimeId == "runtime.codex" || resolvedRuntimeId == "runtime.cloudcode" {
            try? await cache.upsertCLIMessages(messages)
        } else {
            try? await cache.upsertMessages(messages)
        }
    }

    private func merge(_ incoming: [ChatMessage], into sessionId: String, removing removedIDs: Set<String> = []) {
        let current = messagesBySession[sessionId, default: []]
        let visibleExisting = current.filter {
            !removedIDs.contains($0.id)
                && !($0.kind == .toolEvent
                && $0.toolName == "ChatGPT Web"
                && isTransientWebProcessDetail($0.detail))
        }
        let visibleIncoming = incoming.filter {
            !($0.kind == .toolEvent
                && $0.toolName == "ChatGPT Web"
                && isTransientWebProcessDetail($0.detail))
        }
        var map = Dictionary(uniqueKeysWithValues: visibleExisting.map { ($0.id, $0) })
        if visibleExisting.count == current.count,
           removedIDs.isEmpty,
           visibleIncoming.allSatisfy({ map[$0.id] == $0 }) {
            return
        }
        for message in visibleIncoming { map[message.id] = message }
        let merged = sortedMessages(Array(map.values))
        if current != merged { messagesBySession[sessionId] = merged }
    }

    private func sortedMessages(_ messages: [ChatMessage]) -> [ChatMessage] {
        messages.sorted {
            if $0.createdAt == $1.createdAt { return $0.id < $1.id }
            return $0.createdAt < $1.createdAt
        }
    }
}
