import SwiftUI
import UIKit

struct CLIModelDetail: Codable, Identifiable, Hashable {
    let id: String
    let displayName: String?
    let source: String?
    let isDefault: Bool?
    let available: Bool?
    let hidden: Bool?
}

struct CLIAccount: Codable, Identifiable, Hashable {
    let slot: Int
    let fingerprint: String
    let label: String
    let models: [String]
    var id: String { fingerprint }
}

enum CLIWorkbenchPolicy {
    static func needsStatusSync(lastObservedAt: Date?, lastRequestedAt: Date? = nil, now: Date = Date()) -> Bool {
        // Renew the Windows five-minute interest lease even during fresh push.
        if let lastRequestedAt, now.timeIntervalSince(lastRequestedAt) >= 180 { return true }
        guard let lastObservedAt else { return true }
        return now.timeIntervalSince(lastObservedAt) >= 90
    }
}

struct CLIUpstream: Codable, Identifiable, Hashable {
    let id: String
    let label: String
    let host: String
    let models: [String]
    let defaultModel: String?
    let credentialAvailable: Bool
    let health: String
    let source: String?
    let editable: Bool?
    let removable: Bool?
    let availabilityReason: String?
    var cliKind: String? = nil
    var desktopKind: String? = nil
    var compatibleProtocols: [String]? = nil
    var enabled: Bool? = nil
    var keySet: Bool? = nil
    var keyHint: String? = nil
    var secretRef: String? = nil
    var healthDetail: String? = nil
    var lastCheckedAt: String? = nil
    var modelsUpdatedAt: String? = nil
    var customModels: [String]? = nil
    var hiddenModels: [String]? = nil
    var fetchedModels: [String]? = nil
    var modelDetails: [CLIModelDetail]? = nil
    var revision: Int? = nil
    var inUseByActiveSession: Bool? = nil
    var readOnlyReason: String? = nil
    var canTest: Bool? = nil
    var canRefreshModels: Bool? = nil
    var canManageModels: Bool? = nil
    var canToggleEnabled: Bool? = nil
    var accounts: [CLIAccount]? = nil
    var relayState: String? = nil

    var isEnabled: Bool { enabled ?? true }
    var canEdit: Bool { source == "remoteai" && editable == true }
    var canEditSettings: Bool { canManageModels == true || canEdit }
    var canRemove: Bool { removable == true && (source == "remoteai" || source == "discovered") }

    func supportsDesktopCreation(runtimeId: String) -> Bool {
        guard let cliKind, source == "nativecloud", desktopKind == cliKind else { return false }
        return runtimeId == "runtime.\(cliKind)"
    }

    func isSelectableForDesktopCreation(runtimeId: String) -> Bool {
        credentialAvailable && isEnabled && !models.isEmpty && supportsDesktopCreation(runtimeId: runtimeId)
    }
}

extension InstanceDescriptor {
    var cliUpstreams: [CLIUpstream] { (try? config["upstreamCatalog"]?.decode([CLIUpstream].self)) ?? [] }
    var cliRecentDirectories: [String] { (try? config["recentDirectories"]?.decode([String].self)) ?? [] }
    var cliUpstreamRevision: Int { config["upstreamCatalogRevision"]?.intValue.map(Int.init) ?? 0 }
    var isManagedCLI: Bool { id == "cloudcode.remoteai" || id == "codex.remoteai" }
}

enum CLIProjectPathValidator {
    static func normalizedPath(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func errorMessage(for value: String) -> String? {
        guard !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return "路径不能包含换行或控制字符。"
        }
        let path = normalizedPath(value)
        guard !path.isEmpty else { return nil }
        let characters = Array(path)
        let firstScalar = path.unicodeScalars.first?.value ?? 0
        let isDriveLetter = (65...90).contains(firstScalar) || (97...122).contains(firstScalar)
        let hasDriveRoot = characters.count >= 3
            && isDriveLetter
            && characters[1] == ":"
            && (characters[2] == "\\" || characters[2] == "/")
        let isNetworkPath = (path.hasPrefix("\\\\") || path.hasPrefix("//"))
            && path.split(whereSeparator: { $0 == "\\" || $0 == "/" }).count >= 2
        guard hasDriveRoot || isNetworkPath else {
            return "请输入 Windows 绝对路径，例如 D:\\Projects 或 \\\\server\\share\\project。"
        }
        return nil
    }
}

struct CLICreateSelectionPreference: Codable, Equatable {
    let upstreamId: String
    let model: String
    let accountFingerprint: String?
}

enum CLICreateSelectionPreferenceState: Equatable {
    case missing
    case saved(CLICreateSelectionPreference)
    case invalid
}

enum CLICreateSelectionPreferences {
    static func load(runtimeId: String, instanceId: String, defaults: UserDefaults = .standard) -> CLICreateSelectionPreferenceState {
        let key = storageKey(runtimeId: runtimeId, instanceId: instanceId)
        guard defaults.object(forKey: key) != nil else { return .missing }
        guard let data = defaults.data(forKey: key),
              let preference = try? JSONDecoder().decode(CLICreateSelectionPreference.self, from: data) else { return .invalid }
        return .saved(preference)
    }

    static func save(
        _ preference: CLICreateSelectionPreference,
        runtimeId: String,
        instanceId: String,
        defaults: UserDefaults = .standard
    ) {
        guard let data = try? JSONEncoder().encode(preference) else { return }
        defaults.set(data, forKey: storageKey(runtimeId: runtimeId, instanceId: instanceId))
    }

    static func resolve(
        saved: CLICreateSelectionPreference?,
        candidates: [CLIUpstream],
        runtimeId: String
    ) -> CLICreateSelectionPreference? {
        let selectable = candidates.filter { $0.isSelectableForDesktopCreation(runtimeId: runtimeId) }
        if let saved {
            guard let upstream = selectable.first(where: { $0.id == saved.upstreamId }),
                  upstream.models.contains(saved.model),
                  let restored = makePreference(for: upstream, model: saved.model, accountFingerprint: saved.accountFingerprint),
                  saved.accountFingerprint == nil || restored.accountFingerprint == saved.accountFingerprint else { return nil }
            return restored
        }
        let active = selectable.filter { $0.inUseByActiveSession == true }
        guard active.count == 1, let upstream = active.first else { return nil }
        return makePreference(for: upstream, model: nil, accountFingerprint: nil)
    }

    static func resolve(
        loaded: CLICreateSelectionPreferenceState,
        candidates: [CLIUpstream],
        runtimeId: String
    ) -> CLICreateSelectionPreference? {
        switch loaded {
        case .missing:
            return resolve(saved: nil, candidates: candidates, runtimeId: runtimeId)
        case .saved(let preference):
            return resolve(saved: preference, candidates: candidates, runtimeId: runtimeId)
        case .invalid:
            return nil
        }
    }

    private static func storageKey(runtimeId: String, instanceId: String) -> String {
        "cli-create-selection.\(runtimeId).\(instanceId)"
    }

    private static func makePreference(
        for upstream: CLIUpstream,
        model preferredModel: String?,
        accountFingerprint preferredAccountFingerprint: String?
    ) -> CLICreateSelectionPreference? {
        let model = preferredModel.flatMap { upstream.models.contains($0) ? $0 : nil }
            ?? upstream.defaultModel.flatMap { upstream.models.contains($0) ? $0 : nil }
            ?? upstream.models.first
        guard let model else { return nil }
        let eligibleAccounts = upstream.accounts?.filter { $0.models.contains(model) } ?? []
        let preferredAccount = preferredAccountFingerprint.flatMap { fingerprint in
            eligibleAccounts.first { $0.fingerprint == fingerprint }?.fingerprint
        }
        let accountFingerprint = preferredAccount
            ?? (eligibleAccounts.count == 1 ? eligibleAccounts[0].fingerprint : nil)
        return CLICreateSelectionPreference(
            upstreamId: upstream.id,
            model: model,
            accountFingerprint: accountFingerprint
        )
    }
}

struct CLICreateSessionSelection: Equatable {
    let upstreamId: String
    let model: String
    let accountSlot: Int?
    let accountFingerprint: String?

    var preference: CLICreateSelectionPreference {
        CLICreateSelectionPreference(
            upstreamId: upstreamId,
            model: model,
            accountFingerprint: accountFingerprint
        )
    }
}

struct CLICreateCatalogRoute {
    struct Key: Hashable {
        let runtimeId: String
        let instanceId: String
    }

    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let desktopKind: String
    var key: Key { Key(runtimeId: runtime.id, instanceId: instance.id) }

    static func desktopKind(for kind: RuntimeKind) -> String? {
        switch kind {
        case .codex: return "codex"
        case .cloudcode: return "cloudcode"
        default: return nil
        }
    }

    init?(runtime: RuntimeDescriptor, instance: InstanceDescriptor) {
        guard let kind = Self.desktopKind(for: runtime.kind),
              runtime.id == "runtime.\(kind)", instance.id == "\(kind).remoteai",
              instance.runtimeId == runtime.id else { return nil }
        self.runtime = runtime
        self.instance = instance
        self.desktopKind = kind
    }

    func options(from catalog: [CLIUpstream]) -> [CLICreateCatalogOption] {
        let byID = Dictionary(grouping: catalog, by: \.id)
        return catalog.compactMap { upstream in
            guard !upstream.id.isEmpty, byID[upstream.id]?.count == 1,
                  upstream.isSelectableForDesktopCreation(runtimeId: runtime.id) else { return nil }
            return CLICreateCatalogOption(route: self, upstream: upstream)
        }
    }
}

struct CLICreateCatalogOption: Identifiable {
    struct ID: Hashable {
        let route: CLICreateCatalogRoute.Key
        let upstreamId: String
    }

    let route: CLICreateCatalogRoute
    let upstream: CLIUpstream
    var id: ID { ID(route: route.key, upstreamId: upstream.id) }

    func accounts(for model: String) -> [CLIAccount] {
        upstream.accounts?.filter { $0.models.contains(model) } ?? []
    }

    func selection(model: String, accountFingerprint: String?) -> CLICreateSessionSelection? {
        guard upstream.models.contains(model) else { return nil }
        let account = accounts(for: model).first { $0.fingerprint == accountFingerprint }
        guard upstream.accounts?.isEmpty != false || account != nil else { return nil }
        return CLICreateSessionSelection(upstreamId: upstream.id, model: model,
            accountSlot: account?.slot, accountFingerprint: account?.fingerprint)
    }
}

enum CLICreateSessionFlow {
    @MainActor
    static func createAndRemember(
        selection: CLICreateSessionSelection,
        runtimeId: String,
        instanceId: String,
        defaults: UserDefaults = .standard,
        createSession: @MainActor (CLICreateSessionSelection) async -> SessionDescriptor?
    ) async -> SessionDescriptor? {
        guard let created = await createSession(selection), created.instanceId == instanceId else { return nil }
        CLICreateSelectionPreferences.save(
            selection.preference,
            runtimeId: runtimeId,
            instanceId: instanceId,
            defaults: defaults
        )
        return created
    }
}

struct CLIApproval: Decodable, Identifiable {
    let requestId: String
    let kind: String
    let summary: String
    let at: String
    var id: String { requestId }
}

enum CLIStateLabel {
    static func text(_ state: String?) -> String {
        switch state {
        case "initializing": return "正在初始化"
        case "running": return "执行中"
        case "calling_tool": return "正在调用工具"
        case "stopped": return "已停止"
        case "process_exited": return "CLI 进程已退出"
        case "recovery_pending": return "等待新指令验证恢复"
        case "delivery_unknown": return "发送回执未知，禁止重复提交"
        case "waiting_approval": return "等待审批"
        case "waiting_user": return "等待指令"
        case "idle": return "空闲"
        case "completed": return "已完成"
        case "failed": return "失败"
        case "rate_limited": return "请求限流"
        case "disconnected": return "连接中断"
        default: return "状态未知"
        }
    }

    static func taskText(_ state: String?) -> String {
        switch state {
        case "initializing": return "正在初始化"
        case "running": return "执行中"
        case "calling_tool": return "正在调用工具"
        case "waiting_approval": return "等待审批"
        case "waiting_user": return "等待用户输入"
        case "idle": return "空闲"
        case "completed": return "已完成"
        case "stopped": return "已停止"
        case "process_exited": return "CLI 进程已退出"
        case "failed": return "执行失败"
        case "rate_limited": return "暂停（请求限流）"
        case "disconnected": return "连接中断（待核对）"
        case "recovery_pending": return "等待恢复确认"
        case "delivery_unknown": return "等待回执确认"
        default: return "状态未知"
        }
    }

    static func connectionText(_ state: String) -> String {
        switch state {
        case "Connecting": return "正在连接"
        case "Connected": return "已连接"
        case "Reconnecting": return "重连中"
        case "Disconnected": return "已断开"
        case "Offline": return "离线"
        default: return state
        }
    }

    static func syncText(_ state: String) -> String {
        switch state {
        case "Synchronizing": return "同步中"
        case "Rate Limited": return "请求限流"
        case "Retrying": return "重试中"
        case "Recovery Pending": return "等待恢复确认"
        case "Delivery Unknown": return "发送回执未知"
        case "Stale": return "状态已过期"
        case "Synced": return "已同步"
        default: return state
        }
    }

    static func connectionDimension(
        machineState: MachineConnectionState,
        phase: ConnectionDiagnosticPhase,
        agentConnected: Bool?,
        relayConnected: Bool?
    ) -> (code: String, label: String, detail: String, isOnline: Bool) {
        let code: String
        switch (machineState, phase) {
        case (.online, .online), (.online, .loadingRuntimes):
            code = "Connected"
        case (_, .reconnecting), (_, .windowsReconnecting):
            code = "Reconnecting"
        case (.connecting, _):
            code = "Connecting"
        case (_, .relayError), (_, .timedOut):
            code = "Disconnected"
        case (.offline, _):
            code = "Offline"
        default:
            code = "Connected"
        }
        let pcStatus = agentConnected == true ? "电脑 Agent 在线" : (agentConnected == false ? "电脑 Agent 离线" : "电脑 Agent 待核对")
        let relayStatus = relayConnected == true ? "Relay 在线" : (relayConnected == false ? "Relay 断开" : "Relay 待核对")
        return (code, connectionText(code), "\(pcStatus) · \(relayStatus)", code == "Connected")
    }

    static func syncDimension(
        cliState: String?,
        stale: Bool,
        machineOnline: Bool,
        automaticRetry: Bool,
        synchronizing: Bool
    ) -> (code: String, label: String, isWarning: Bool) {
        let code: String
        if cliState == "delivery_unknown" { code = "Delivery Unknown" }
        else if cliState == "rate_limited" { code = "Rate Limited" }
        else if cliState == "recovery_pending" { code = "Recovery Pending" }
        else if stale || !machineOnline { code = "Stale" }
        else if automaticRetry && !["failed", "completed", "cancelled", "process_exited"].contains(cliState ?? "") { code = "Retrying" }
        else if synchronizing { code = "Synchronizing" }
        else { code = "Synced" }
        let warn = ["Delivery Unknown", "Rate Limited", "Recovery Pending", "Retrying", "Stale"].contains(code)
        return (code, syncText(code), warn)
    }
}

enum CLIConversationFormatter {
    struct TranscriptWindow {
        let rows: [ChatMessage]
        let hasMore: Bool

        enum OlderPage { case cached, remote }

        func olderPage(remoteHasMore: Bool?) -> OlderPage? {
            if hasMore { return .cached }
            return remoteHasMore == false ? nil : .remote
        }
    }

    enum DisplayEntry: Identifiable, Equatable {
        case message(ChatMessage)
        case toolGroup(id: String, items: [ChatMessage])

        var id: String {
            switch self {
            case .message(let m): return "msg-\(m.id)"
            case .toolGroup(let id, _): return id
            }
        }
    }

    // Filter before selecting the visible window or decoding native tool JSON.
    // A burst of tool events must not evict the user's message and reply.
    static func transcriptRows(_ rows: [ChatMessage], includeTools: Bool) -> [ChatMessage] {
        includeTools ? rows : rows.filter { $0.role != .tool && $0.kind != .toolEvent }
    }

    static func transcriptWindow(_ rows: [ChatMessage], includeTools: Bool, limit: Int) -> TranscriptWindow {
        let limit = max(0, limit)
        var visible: [ChatMessage] = []
        visible.reserveCapacity(min(limit, rows.count))
        var hasMore = false

        for row in rows.reversed() {
            if !includeTools && (row.role == .tool || row.kind == .toolEvent) { continue }
            if visible.count == limit {
                hasMore = true
                break
            }
            visible.append(row)
        }
        return TranscriptWindow(rows: Array(visible.reversed()), hasMore: hasMore)
    }

    static func groupMessages(_ rows: [ChatMessage], search: String, showTechnicalLogs: Bool) -> [DisplayEntry] {
        var dedupedTools = Set<String>()
        let filtered = rows.filter { row in
            if row.kind == .toolEvent {
                let toolKey = "\(row.id)|\(row.toolName ?? "")|\(row.toolStatus ?? "")|\(row.detail ?? "")"
                if !dedupedTools.insert(toolKey).inserted { return false }
            }
            if search.isEmpty { return true }
            return row.text.localizedCaseInsensitiveContains(search)
                || row.detail?.localizedCaseInsensitiveContains(search) == true
                || row.toolName?.localizedCaseInsensitiveContains(search) == true
        }
        var entries: [DisplayEntry] = []
        var toolBuffer: [ChatMessage] = []
        func flushTools() {
            guard !toolBuffer.isEmpty else { return }
            if showTechnicalLogs {
                for item in toolBuffer { entries.append(.message(item)) }
            } else {
                let groupId = "tool-group-\(toolBuffer.first!.id)-\(toolBuffer.count)"
                entries.append(.toolGroup(id: groupId, items: toolBuffer))
            }
            toolBuffer.removeAll(keepingCapacity: true)
        }
        for row in filtered {
            if row.kind == .toolEvent {
                toolBuffer.append(row)
            } else {
                flushTools()
                entries.append(.message(row))
            }
        }
        flushTools()
        return entries
    }

    static func roleDisplayName(_ role: MessageRole, runtimeKind: RuntimeKind) -> String {
        switch role {
        case .user: return "你"
        case .assistant: return runtimeKind.displayName
        case .system: return "系统"
        case .tool: return "技术日志"
        }
    }

    static func isOutgoingMessage(_ role: MessageRole) -> Bool {
        role == .user
    }

    static func readableTime(_ date: Date?) -> String {
        guard let date else { return "未知" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    static func readableISOTime(_ raw: String?) -> String? {
        guard let raw, let parsed = RemoteAIDate.parse(raw) else { return raw }
        return readableTime(parsed)
    }

    static func cleanNaturalText(_ raw: String) -> String {
        CLIErrorRecord.redactSensitiveText(raw.strippingANSIControlSequences())
    }
}

enum CLISessionSection: String, CaseIterable {
    case current = "当前电脑 CLI"
    case managed = "托管会话 · 可发送"
    case subtask = "原生子任务"
    case related = "同进程关联会话（当前身份待确认）"
    case recovery = "已准备的托管恢复会话"
    case history = "历史与待恢复会话"
}

enum CLISessionDirectory {
    static func latestMetadata(_ directory: [String: JSONValue], cached: [String: JSONValue]?) -> [String: JSONValue] {
        guard let cached, !directory.isEmpty else { return cached ?? directory }
        let listedAt = directory["lastObservedAt"]?.stringValue.flatMap(RemoteAIDate.parse) ?? .distantPast
        let cachedAt = cached["lastObservedAt"]?.stringValue.flatMap(RemoteAIDate.parse) ?? .distantPast
        return listedAt >= cachedAt ? directory : cached
    }

    static func composerMetadata(_ directory: [String: JSONValue], cached: [String: JSONValue]?) -> [String: JSONValue] {
        guard let cached else { return directory }
        guard !directory.isEmpty else { return cached }
        let listedAt = directory["lastObservedAt"]?.stringValue.flatMap(RemoteAIDate.parse) ?? .distantPast
        let cachedAt = cached["lastObservedAt"]?.stringValue.flatMap(RemoteAIDate.parse) ?? .distantPast
        let directoryIsLatest = listedAt >= cachedAt
        let latest = directoryIsLatest ? directory : cached
        let fallback = directoryIsLatest ? cached : directory
        var merged = latest
        for key in ["controlMode", "desktopNative"] where merged[key] == nil {
            merged[key] = fallback[key]
        }
        return merged
    }

    static func isInactiveFailure(_ meta: [String: JSONValue]) -> Bool {
        meta["controlMode"]?.stringValue == "managed" && meta["processAlive"]?.boolValue == false &&
            meta["pid"]?.intValue == nil && meta["cliState"]?.stringValue == "failed"
    }

    static func matches(_ search: String, session: SessionDescriptor, metadata: [String: JSONValue]) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || [session.title, session.workingDirectory, session.id, session.threadId,
                                 metadata["nativeSessionId"]?.stringValue].compactMap { $0 }
            .contains { $0.localizedCaseInsensitiveContains(query) }
    }

    static func ordered(_ sessions: [SessionDescriptor], category: CLISessionSection) -> [SessionDescriptor] {
        sessions.sorted {
            // Live output must not move a row underneath the operator's finger.
            if category == .current || $0.orderingDate == $1.orderingDate { return $0.id < $1.id }
            return $0.orderingDate > $1.orderingDate
        }
    }
    static func needsLiveRefresh(_ config: [String: JSONValue], managed: Bool) -> Bool {
        config["cliMobile"]?.boolValue == true && (managed || (config["activeProcessCount"]?.intValue ?? 1) > 0)
    }
    static func hasVerifiedNativeProcessIdentity(_ meta: [String: JSONValue]) -> Bool {
        guard meta["processAlive"]?.boolValue == true,
              let pid = meta["pid"]?.intValue, pid > 0,
              let processStartedAt = meta["processStartedAt"]?.stringValue,
              RemoteAIDate.parse(processStartedAt) != nil,
              let lastObservedAt = meta["lastObservedAt"]?.stringValue,
              RemoteAIDate.parse(lastObservedAt) != nil,
              meta["stale"]?.boolValue == false else { return false }
        return true
    }
    static func isVisibleOnHome(_ meta: [String: JSONValue], activeProcessCount: Int64? = nil) -> Bool {
        // A phone-created managed process can have a live PID without owning a
        // Windows Terminal window. Keep those sessions out of "当前电脑 CLI".
        let category = section(meta, activeProcessCount: activeProcessCount,
                               managed: meta["controlMode"]?.stringValue == "managed")
        return category == .current || category == .related
    }
    static func section(_ meta: [String: JSONValue], activeProcessCount: Int64? = nil, managed: Bool = false) -> CLISessionSection {
        if managed, meta["controlMode"]?.stringValue == "managed",
           meta["cliState"]?.stringValue == "recovery_pending" { return .recovery }
        if managed, isInactiveFailure(meta) { return .history }
        if managed, meta["controlMode"]?.stringValue == "managed" {
            // Older phone-created sessions are retained as history. Only a
            // session explicitly bound to the desktop launcher is a live
            // desktop-managed conversation.
            return meta["desktopNative"]?.boolValue == true ? .managed : .history
        }
        if activeProcessCount == 0 { return .history }
        if meta["sessionScope"]?.stringValue == "history" || meta["processAlive"]?.boolValue == false || meta["cliState"]?.stringValue == "process_exited" { return .history }
        if meta["controlMode"]?.stringValue != "managed", !hasVerifiedNativeProcessIdentity(meta) { return .history }
        if meta["nativeRole"]?.stringValue == "subtask" || meta["sessionScope"]?.stringValue == "subtask" { return .subtask }
        if meta["sessionScope"]?.stringValue == "related" { return .related }
        // Only a verified live handle may occupy the current-process section.
        // A leftover pid from a closed process (or a row that never carried
        // processAlive) belongs to history and must not shadow a running CLI.
        if meta["processAlive"]?.boolValue == true, meta["pid"]?.intValue != nil, meta["stale"]?.boolValue != true { return .current }
        return .history
    }
}

struct CLIWorkbenchView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var showCreate = false

    private var currentWindows: [CLIWindowGroup] {
        CLIWindowGroup.make(store.currentCLIWorkbenchSessions) { session in
            CLISessionDirectory.latestMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id])
        }
    }

    var body: some View {
        List {
            Section {
                Button { showCreate = true } label: {
                    Label("新建 CLI 会话", systemImage: "plus.circle")
                }
                .accessibilityIdentifier("cli-create-session")
                .disabled(store.machine.state != .online)
            }
            Section("按类型查看历史和设置") {
                ForEach(store.cliWorkbenchRuntimes) { runtime in
                    NavigationLink(destination: CLIRuntimeView(runtime: runtime)) {
                        Label("\(runtime.kind.displayName) CLI", systemImage: "terminal")
                    }
                    .accessibilityIdentifier("cli-workbench-\(runtime.id)")
                }
            }
            let windows = currentWindows
            if !windows.isEmpty {
                Section("当前电脑 CLI · \(windows.count) 个运行进程") {
                    ForEach(windows) { group in
                        let session = group.primarySession
                        if let instance = store.instances.first(where: { $0.id == session.instanceId }),
                           let runtime = store.cliWorkbenchRuntimes.first(where: { $0.id == instance.runtimeId }) {
                            NavigationLink {
                                if group.sessions.count == 1 {
                                    CLIConversationView(runtime: runtime, instance: instance, session: session)
                                } else {
                                    CLIWindowSessionsView(group: group)
                                }
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(runtime.kind.displayName) · \(group.sessions.count) 个会话")
                                        .font(.caption).foregroundColor(.secondary)
                                    CLISessionRowView(session: session, store: store)
                                }
                            }
                            .accessibilityIdentifier("cli-workbench-window-\(session.id)")
                        }
                    }
                }
            }
        }
        .navigationTitle("电脑 CLI")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .refreshable { await store.refreshCLIWorkbench() }
        .task(id: visible && scenePhase == .active && store.machine.state == .online) {
            guard visible && scenePhase == .active && store.machine.state == .online else { return }
            await store.refreshCLIWorkbench()
        }
        .sheet(isPresented: $showCreate) {
            let environment = ProcessInfo.processInfo.environment
            let initialTitle = environment["REMOTEAI_UI_TEST_MOCK"] == "1"
                ? environment["REMOTEAI_UI_CLI_NEW_SESSION_TITLE"]
                : nil
            CLICreateView(initialTitle: initialTitle).environmentObject(store)
        }
    }
}

struct CLIRuntimeView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    let runtime: RuntimeDescriptor
    @State private var search = ""
    @State private var activeSheet: InstanceDescriptor?
    @State private var visible = false
    @State private var showAllHistory = false
    private let historyPreviewLimit = 5
    private var instances: [InstanceDescriptor] { store.instances.filter { $0.runtimeId == runtime.id && $0.config["cliMobile"]?.boolValue == true } }
    private var currentWindowGroups: [CLIWindowGroup] {
        let rows = sessions(in: .current) + sessions(in: .related)
        return CLIWindowGroup.make(rows) { session in
            CLISessionDirectory.latestMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id])
        }
    }
    private var connectionSummary: (code: String, label: String, detail: String, isOnline: Bool) {
        CLIStateLabel.connectionDimension(
            machineState: store.machine.state,
            phase: store.connectionPhase,
            agentConnected: store.desktopAgentConnected,
            relayConnected: store.desktopRelayConnected
        )
    }
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 4) {
                    Text("连接：\(connectionSummary.label)")
                        .font(.subheadline).fontWeight(.semibold)
                        .foregroundColor(connectionSummary.isOnline ? .green : .orange)
                    Text("这里显示电脑上的会话，下拉可刷新。")
                        .font(.caption).foregroundColor(.secondary)
                }
                ForEach(instances.filter(\.isManagedCLI)) { instance in
                    Button { activeSheet = instance } label: { Label("管理模型 API 中转站", systemImage: "server.rack") }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("cli-manage-upstreams")
                        .disabled(store.machine.state != .online)
                }
                Button("加载或刷新历史会话") { Task { await refresh(includeHistory: true) } }
                    .accessibilityIdentifier("cli-load-history")
                if runtime.kind == .codex {
                    if instances.contains(where: { store.codexSessionsMayHaveMore[$0.id] == true }) {
                        Button("加载更多历史会话") {
                            Task {
                                for instance in instances where store.codexSessionsMayHaveMore[instance.id] == true {
                                    guard !Task.isCancelled else { return }
                                    await store.loadMoreCodexSessions(runtime: runtime, instance: instance)
                                }
                            }
                        }
                    }
                    Text("搜索仅覆盖已加载的会话。")
                        .font(.caption).foregroundColor(.secondary)
                    ForEach(instances.filter { store.codexSessionLimits[$0.id, default: 100] >= CLIDirectoryMerge.historyLimit }) { instance in
                        Text("\(instance.name)：已到每来源 500 条加载上限，搜索不包含更早记录。")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
            }
            let windowGroups = currentWindowGroups
            if !windowGroups.isEmpty {
                Section("当前电脑 CLI · \(windowGroups.count) 个运行进程") {
                    ForEach(windowGroups) { group in
                        NavigationLink(destination: CLIWindowSessionsView(group: group, runtimeID: runtime.id)) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("\(runtime.kind.displayName) 进程").font(.caption).foregroundColor(.secondary)
                                    Spacer()
                                    Text("\(group.sessions.count) 个会话").font(.caption).foregroundColor(.secondary)
                                }
                                CLISessionRowView(session: group.primarySession, store: store)
                                if group.sessions.count > 1 {
                                    Text("同一进程的会话 · 点开查看")
                                        .font(.caption).foregroundColor(.secondary)
                                }
                            }
                        }
                        .accessibilityIdentifier("cli-runtime-window-\(group.primarySession.id)")
                    }
                }
            }
            ForEach(CLISessionSection.allCases.filter { $0 != .current && $0 != .related }, id: \.self) { category in
                let rows = sessions(in: category)
                let showEveryHistoryRow = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || showAllHistory
                let visibleRows = category == .history && !showEveryHistoryRow ? Array(rows.prefix(historyPreviewLimit)) : rows
                if !rows.isEmpty {
                    Section(category == .history ? category.rawValue : "\(category.rawValue) · \(rows.count)") {
                        if category == .current || category == .related || category == .recovery || category == .managed || !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            sessionLinks(visibleRows)
                        } else {
                            DisclosureGroup("查看\(category.rawValue)") {
                                sessionLinks(visibleRows)
                                if category == .history && rows.count > visibleRows.count {
                                    Button("查看更多历史会话") {
                                        showAllHistory = true
                                    }
                                    .accessibilityIdentifier("cli-show-more-history")
                                } else if category == .history && showAllHistory && rows.count > historyPreviewLimit {
                                    Button("收起历史会话") { showAllHistory = false }
                                }
                            }
                        }
                    }
                }
            }
            if let error = store.errors["runtime.\(runtime.id)"] { Text(error).foregroundColor(.red) }
        }
        .navigationTitle(runtime.kind.displayName)
        .searchable(text: $search, prompt: "搜索会话或工作目录")
        .refreshable { await refresh() }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: visible && scenePhase == .active && store.machine.state == .online) {
            guard visible && scenePhase == .active && store.machine.state == .online else { return }
            await refresh()
        }
        .sheet(item: $activeSheet) { instance in
            NavigationView {
                CLIUpstreamManagementView(runtime: runtime, instance: instance).environmentObject(store)
            }
        }
    }
    private func refresh(includeHistory: Bool = false) async {
        guard store.machine.state == .online else { return }
        if !includeHistory {
            await store.refreshCLIWorkbench()
            return
        }
        guard await store.refreshRuntime(runtime) else { return }
        for instance in instances {
            guard !Task.isCancelled, store.machine.state == .online else { return }
            await store.refreshSessions(runtime: runtime, instance: instance, liveOnly: false)
        }
    }
    private func sessions(in category: CLISessionSection) -> [SessionDescriptor] {
        let instancesByID = Dictionary(uniqueKeysWithValues: instances.map { ($0.id, $0) })
        let rows = store.sessions.filter { session in
            guard let instance = instancesByID[session.instanceId] else { return false }
            let metadata = CLISessionDirectory.latestMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id])
            let activeCount = instance.config["activeProcessCount"]?.intValue
            let section = CLISessionDirectory.section(metadata, activeProcessCount: activeCount, managed: instance.isManagedCLI)
            guard store.confirmedCLISection(section, for: session) == category else { return false }
            return CLISessionDirectory.matches(search, session: session, metadata: metadata)
        }
        return CLISessionDirectory.ordered(rows, category: category)
    }
    @ViewBuilder private func sessionLinks(_ rows: [SessionDescriptor]) -> some View {
        ForEach(rows) { session in
            if let instance = instances.first(where: { $0.id == session.instanceId }) {
                NavigationLink(destination: CLIConversationView(runtime: runtime, instance: instance, session: session)) {
                    CLISessionRowView(session: session, store: store)
                }
                .accessibilityIdentifier("cli-session-row-\(session.id)")
            }
        }
    }
}

struct CLIWindowSessionsView: View {
    @EnvironmentObject var store: WorkspaceStore
    let group: CLIWindowGroup
    let runtimeID: String?

    init(group: CLIWindowGroup, runtimeID: String? = nil) {
        self.group = group
        self.runtimeID = runtimeID
    }

    private var hasVerifiedInventory: Bool {
        guard store.machine.state == .online else { return false }
        if case .verified = store.cliWorkbenchInventory { return true }
        return false
    }

    private var refreshedGroup: CLIWindowGroup? {
        guard hasVerifiedInventory, case let .verified(confirmed) = store.cliWorkbenchInventory else { return nil }
        let instancesByID = Dictionary(uniqueKeysWithValues: store.instances.map { ($0.id, $0) })
        let processCounts = Dictionary(store.instances.compactMap { instance in
            instance.config["activeProcessCount"]?.intValue.map { (instance.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let metadata: (SessionDescriptor) -> [String: JSONValue] = { session in
            CLISessionDirectory.latestMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id])
        }
        let currentSessions = store.sessions.filter { session in
            guard let instance = instancesByID[session.instanceId],
                  runtimeID == nil || instance.runtimeId == runtimeID,
                  confirmed[instance.id]?.contains(session.id) == true else { return false }
            let section = CLISessionDirectory.section(metadata(session),
                activeProcessCount: processCounts[instance.id], managed: instance.isManagedCLI)
            return section == .current || section == .related
        }
        return CLIWindowGroup.matching(id: group.id, in: currentSessions, metadata: metadata)
    }

    var body: some View {
        let displayedGroup = refreshedGroup
        let displayedSessions = displayedGroup?.sessions ?? group.sessions
        List {
            Section(displayedGroup == nil ? "最近确认的会话 · \(displayedSessions.count)" : "此窗口的会话 · \(displayedSessions.count)") {
                if displayedGroup == nil {
                    Text(hasVerifiedInventory
                         ? "此窗口已不在当前在线列表，保留打开时确认的会话以便查看历史。"
                         : "当前状态暂不可验证，保留打开时确认的会话。")
                        .font(.caption).foregroundColor(.secondary)
                }
                ForEach(displayedSessions) { session in
                    if let instance = store.instances.first(where: { $0.id == session.instanceId }),
                       let runtime = store.runtimes.first(where: { $0.id == instance.runtimeId }) {
                        NavigationLink(destination: CLIConversationView(runtime: runtime, instance: instance, session: session)) {
                            CLISessionRowView(session: session, store: store)
                        }
                        .accessibilityIdentifier("cli-session-row-\(session.id)")
                    } else {
                        CLISessionRowView(session: session, store: store)
                    }
                }
            }
        }
        .navigationTitle("窗口会话")
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("cli-window-sessions-\(group.primarySession.id)")
    }
}

enum CLISessionPresentation {
    static func hasUnconfirmedActivity(_ metadata: [String: JSONValue]) -> Bool {
        // A start marker from a related or archived transcript does not identify the current turn.
        let scope = metadata["sessionScope"]?.stringValue
        return (scope == "related" || scope == "history")
            && CLIComposerPolicy.isActive(metadata["cliState"]?.stringValue)
    }

    static func taskLabel(_ metadata: [String: JSONValue], stale: Bool) -> String {
        if metadata["cliState"]?.stringValue == "process_exited" { return CLIStateLabel.taskText("process_exited") }
        if stale { return "等待同步" }
        if hasUnconfirmedActivity(metadata) { return "当前任务未确认" }
        return CLIStateLabel.taskText(metadata["cliState"]?.stringValue)
    }

    static func visibleProgressStage(_ stage: String?, cliState: String?) -> String? {
        guard let stage = stage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !stage.isEmpty,
              stage != CLIStateLabel.taskText(cliState) else { return nil }
        return stage
    }

    static func projectName(_ path: String?) -> String? {
        path?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
    }

    static func identity(_ session: SessionDescriptor, peers: [SessionDescriptor]) -> String? {
        guard peers.contains(where: { $0.id != session.id && $0.title == session.title }) else { return nil }
        return String((session.threadId ?? session.id).suffix(8))
    }
}

struct CLISessionRowView: View {
    let session: SessionDescriptor
    @ObservedObject var store: WorkspaceStore

    private var meta: [String: JSONValue] {
        CLISessionDirectory.latestMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id])
    }
    private var runtime: RuntimeDescriptor? {
        guard let instance = store.instances.first(where: { $0.id == session.instanceId }) else { return nil }
        return store.runtimes.first(where: { $0.id == instance.runtimeId })
    }
    private var stale: Bool { meta["stale"]?.boolValue == true || store.machine.state != .online }
    private var needsAttention: Bool {
        guard !CLISessionDirectory.isInactiveFailure(meta), let raw = meta["providerError"]?.objectValue else { return false }
        return !CLIErrorRecord.fromJSON(raw, fallbackSessionId: session.id).recovered
    }
    private var preview: String? {
        let raw = meta["latestAssistantOutput"]?.stringValue ?? meta["latestUserInstruction"]?.stringValue
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return CLIConversationFormatter.cleanNaturalText(raw)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(session.title).font(.headline).lineLimit(2)
                Spacer(minLength: 8)
                if needsAttention {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundColor(.orange).accessibilityLabel("会话异常，打开查看")
                }
            }
            HStack(spacing: 6) {
                Text(runtime?.kind.displayName ?? "CLI").fontWeight(.medium)
                Text("·")
                Text(CLISessionPresentation.taskLabel(meta, stale: stale))
                Spacer(minLength: 4)
                Text(CLIComposerPolicy.controlLabel(runtimeId: runtime?.id ?? "", meta))
            }.font(.caption).foregroundColor(stale ? .orange : .secondary)
            let project = CLISessionPresentation.projectName(session.workingDirectory)
            let identity = CLISessionPresentation.identity(session, peers: store.sessions)
            if project != nil || identity != nil {
                Text([project, identity].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption2).foregroundColor(.secondary).lineLimit(1)
            }
            if let preview {
                Text(preview).font(.caption).foregroundColor(.secondary).lineLimit(1)
            }
        }.padding(.vertical, 5)
    }
}

// Catalogs are intentionally absent from instance discovery. Each editing sheet
// loads the authoritative choices before it enables an operation.
private struct CLIUpstreamPicker: View {
    @EnvironmentObject var store: WorkspaceStore
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    @Binding var upstreamId: String
    @Binding var model: String
    @Binding var valid: Bool
    @Binding var account: CLIAccount?
    @State private var catalog: [CLIUpstream] = []
    @State private var loading = true
    @State private var errorMessage: String?
    private var selectableUpstreams: [CLIUpstream] { catalog.filter(\.credentialAvailable) }
    private var selected: CLIUpstream? { selectableUpstreams.first { $0.id == upstreamId } }
    private var revision: Int {
        store.instances.first(where: { $0.id == instance.id })?.cliUpstreamRevision ?? instance.cliUpstreamRevision
    }
    var body: some View {
        Group {
            if loading { ProgressView("正在读取电脑模型配置") }
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundColor(.red)
                Button("重新读取配置") { Task { await load() } }.disabled(loading)
            }
            Picker("中转站", selection: Binding(get: { upstreamId }, set: { value in
                upstreamId = value
                model = selected?.defaultModel ?? selected?.models.first ?? ""
                validate()
            })) {
                Text("请选择").tag("")
            ForEach(selectableUpstreams) {
                Text("\($0.label) · \($0.host)").tag($0.id)
                    .accessibilityIdentifier("cli-upstream-option-\($0.id)")
            }
        }.disabled(loading)
            .accessibilityIdentifier("cli-upstream-picker")
            if let selected {
                Picker("模型", selection: $model) {
                    Text("请选择").tag("")
                    ForEach(selected.models, id: \.self) { Text($0).tag($0) }
                }.disabled(loading)
                if let accounts = selected.accounts, !accounts.isEmpty {
                    Picker("API Key", selection: Binding(get: { account?.fingerprint ?? "" }, set: { fingerprint in
                        account = accounts.first { $0.fingerprint == fingerprint }
                        validate()
                    })) {
                        Text("请选择").tag("")
                        ForEach(accounts.filter { $0.models.contains(model) }) { Text("Key \($0.slot)").tag($0.fingerprint) }
                    }
                    Text("密钥正文保存在电脑；手机只选择对应的 Key 槽位。")
                        .font(.caption).foregroundColor(.secondary)
                }
                if selected.relayState == "on-demand" { Text("发送首条指令时由电脑启动此中转站。账户密钥保留在电脑。").font(.caption) }
                if let detail = selected.healthDetail, !detail.isEmpty {
                    Text(detail).font(.caption2).foregroundColor(.secondary)
                }
            }
            if !loading && errorMessage == nil && selectableUpstreams.isEmpty {
                Text(catalog.first?.availabilityReason ?? "没有可复用的模型配置，请在中转站管理中查看或添加。")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .task(id: revision) { await load() }
        .onChange(of: model) { _ in validate() }
    }
    private func validate() {
        let eligible = selected?.accounts?.filter { $0.models.contains(model) } ?? []
        if let current = account, !eligible.contains(current) { account = nil }
        if account == nil, eligible.count == 1 { account = eligible.first }
        valid = !loading && errorMessage == nil && selected?.models.contains(model) == true
            && (selected?.accounts?.isEmpty != false || account != nil)
    }
    @MainActor private func load() async {
        let startedAt = Date()
        valid = false
        loading = true
        errorMessage = nil
        let latest = store.instances.first(where: { $0.id == instance.id }) ?? instance
        catalog = latest.cliUpstreams
        let cachedCount = catalog.count
        let outcome = await store.cliUpstreamAction(runtime: runtime, instance: latest, action: "listCLIUpstreams")
        guard !Task.isCancelled else { return }
        let value = outcome.result?.objectValue?["upstreams"] ?? outcome.result
        if outcome.succeeded, let rows = try? value?.decode([CLIUpstream].self) {
            catalog = rows
            if selected == nil {
                upstreamId = ""
                model = ""
            }
        } else {
            errorMessage = outcome.errorMessage ?? "读取模型配置失败。"
        }
        loading = false
        validate()
        DiagnosticsLog.shared.record("cli_upstream_catalog_load", fields: [
            "targetCount": "1",
            "cachedCount": String(cachedCount),
            "resultCount": String(catalog.count),
            "failedCount": errorMessage == nil ? "0" : "1",
            "durationMs": String(Int(Date().timeIntervalSince(startedAt) * 1000)),
        ])
    }
}

struct CLICreateView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var projectPathOverride: String?
    @State private var optionID: CLICreateCatalogOption.ID?
    @State private var model = ""
    @State private var accountFingerprint: String?
    @State private var reasoningEffort = "high"
    @State private var cloudCodeApprovalOnPhone = true
    @State private var cloudCodeProjectPermission = "read-only"
    @State private var selectionMade = false
    @State private var selectionNotice: String?
    @State private var retry = 0
    @State private var loadedFor: CatalogLoad?
    @State private var catalogs: [CLICreateCatalogRoute.Key: CatalogResult] = [:]
    @State private var busy = false
    @State private var creationError: String?
    @State private var created: (route: CLICreateCatalogRoute, session: SessionDescriptor)?

    private struct CatalogLoad: Equatable {
        let machineId: String
        let online: Bool
        let revisions: [CLICreateCatalogRoute.Key: Int]
        let retry: Int
    }

    private struct CatalogResult {
        let route: CLICreateCatalogRoute.Key
        let options: [CLICreateCatalogOption]
        let failed: Bool
    }

    init(initialTitle: String? = nil, initialProjectPath: String? = nil) {
        _title = State(initialValue: initialTitle ?? "")
        _projectPathOverride = State(initialValue: initialProjectPath)
    }

    private var routes: [CLICreateCatalogRoute] {
        store.cliWorkbenchRuntimes.compactMap { runtime in
            guard let kind = CLICreateCatalogRoute.desktopKind(for: runtime.kind),
                  let instance = store.instances.first(where: { $0.id == "\(kind).remoteai" }) else {
                return nil
            }
            return CLICreateCatalogRoute(runtime: runtime, instance: instance)
        }
    }

    private var catalogLoad: CatalogLoad {
        let revisions = routes.map { ($0.key, $0.instance.cliUpstreamRevision) }
        return CatalogLoad(machineId: store.machine.id, online: store.machine.state == .online,
            revisions: Dictionary(revisions, uniquingKeysWith: { first, _ in first }), retry: retry)
    }

    private var currentCatalogs: [CLICreateCatalogRoute.Key: CatalogResult] {
        let load = catalogLoad
        return load.online && loadedFor == load ? catalogs : [:]
    }

    private var options: [CLICreateCatalogOption] {
        let results = currentCatalogs
        return routes.flatMap { results[$0.key]?.options ?? [] }
    }

    private var selected: CLICreateCatalogOption? { options.first { $0.id == optionID } }
    private var projectPath: String {
        projectPathOverride ?? selected?.route.instance.config["projectPath"]?.stringValue ?? ""
    }
    private var projectPathError: String? { CLIProjectPathValidator.errorMessage(for: projectPath) }
    private var canCreate: Bool {
        !busy && projectPathError == nil && selected?.selection(model: model, accountFingerprint: accountFingerprint) != nil
    }

    var body: some View {
        NavigationView {
            if let created {
                CLIConversationView(runtime: created.route.runtime, instance: created.route.instance, session: created.session)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
            } else {
                creationForm
            }
        }
        .navigationViewStyle(.stack)
    }

    private var creationForm: some View {
        let load = catalogLoad
        return Form {
            Section("模型 API 中转站") {
                catalogFields
            }
            Section("Windows 会话") {
                TextField("会话名称", text: $title)
                if selected?.route.runtime.kind == .cloudcode {
                    Picker("确认方式", selection: $cloudCodeApprovalOnPhone) {
                        Text("手机审批").tag(true)
                        Text("电脑终端").tag(false)
                    }
                    .accessibilityIdentifier("cli-cloudcode-approval-mode")
                    if cloudCodeApprovalOnPhone {
                        Picker("项目权限", selection: $cloudCodeProjectPermission) {
                            Text("只读").tag("read-only")
                            Text("允许修改项目").tag("workspace-write")
                        }
                        Text("需要工具权限时，可以在这台手机上批准或拒绝。")
                            .font(.caption).foregroundColor(.secondary)
                    } else {
                        Text("使用原生终端，确认操作在电脑上完成。")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }
                TextField("项目完整路径", text: Binding(get: { projectPath }, set: { projectPathOverride = $0 }))
                    .autocapitalization(.none).disableAutocorrection(true)
                if let projectPathError {
                    Text(projectPathError).font(.caption).foregroundColor(.red)
                        .accessibilityIdentifier("cli-project-path-error")
                }
                if let directories = selected?.route.instance.cliRecentDirectories, !directories.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(directories, id: \.self) { dir in
                                Button(dir.split(separator: "\\").last.map(String.init) ?? dir) {
                                    projectPathOverride = dir
                                }
                                .buttonStyle(.bordered)
                                .font(.caption)
                            }
                        }
                    }
                }
            }
            if busy {
                ProgressView("正在创建 Windows 会话…")
            } else if let creationError {
                Text(creationError).foregroundColor(.red)
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .navigationTitle("新建 CLI 会话")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(busy) }
            ToolbarItem(placement: .confirmationAction) {
                Button(busy ? "创建中…" : "创建") { create() }.disabled(!canCreate)
            }
        }
        .task(id: load) { await loadCatalogs(load) }
        .task {
            // The history entry can be opened before the other runtime's
            // instances arrive from the workbench inventory.
            if store.machine.state == .online, routes.count < store.cliWorkbenchRuntimes.count {
                await store.refreshCLIWorkbench()
            }
        }
        .onChange(of: model) { _ in updateAccount() }
    }

    @ViewBuilder private var catalogFields: some View {
        let catalogOptions = options
        let load = catalogLoad
        let results = currentCatalogs
        if !load.online {
            Text("电脑离线，连接恢复后可选择中转站。").font(.caption).foregroundColor(.secondary)
        } else if routes.isEmpty {
            Text("电脑尚未报告可新建会话的 CLI。").font(.caption).foregroundColor(.secondary)
        } else if results.count < load.revisions.count {
            ProgressView("正在读取电脑模型配置")
                .accessibilityIdentifier("cli-create-catalog-loading")
        }
        ForEach(routes, id: \.key) { route in
            if let result = results[route.key] {
                if result.failed {
                    Text("\(route.runtime.kind.displayName) 的中转站读取失败。").font(.caption).foregroundColor(.red)
                } else if result.options.isEmpty {
                    Text("\(route.runtime.kind.displayName) 暂无可用于新建的中转站。请检查 Windows 上的模型和 Key。")
                        .font(.caption).foregroundColor(.secondary)
                }
            }
        }
        if results.values.contains(where: \.failed) || (load.online && routes.isEmpty) {
            Button("重新读取配置") {
                if routes.isEmpty {
                    Task { await store.refreshCLIWorkbench() }
                } else {
                    retry &+= 1
                }
            }
        }
        Picker("中转站", selection: Binding(get: { selected?.id }, set: chooseOption)) {
            Text("请选择").tag(nil as CLICreateCatalogOption.ID?)
            ForEach(catalogOptions) { option in
                Text("\(option.upstream.label) · \(option.route.runtime.kind.displayName) · \(option.upstream.host)")
                    .tag(Optional(option.id))
                    .accessibilityIdentifier("cli-upstream-option-\(option.route.desktopKind)-\(option.upstream.id)")
            }
        }
        .disabled(catalogOptions.isEmpty)
        .accessibilityIdentifier("cli-upstream-picker")
        if let selectionNotice {
            Text(selectionNotice).font(.caption).foregroundColor(.orange)
        }
        if let selected {
            Picker("模型", selection: $model) {
                Text("请选择").tag("")
                ForEach(selected.upstream.models, id: \.self) { Text($0).tag($0) }
            }
            if selected.upstream.accounts?.isEmpty == false {
                Picker("API Key", selection: $accountFingerprint) {
                    Text("请选择").tag(nil as String?)
                    ForEach(selected.accounts(for: model)) { account in
                        Text("Key \(account.slot)").tag(Optional(account.fingerprint))
                    }
                }
            }
            if selected.route.runtime.kind != .cloudcode || !cloudCodeApprovalOnPhone {
                Picker("思考强度", selection: $reasoningEffort) {
                    Text("Low / 低").tag("low")
                    Text("Medium / 中").tag("medium")
                    Text("High / 高").tag("high")
                    Text("SuperHigh / 超高").tag("xhigh")
                    Text("Max / 最大").tag("max")
                    if selected.route.runtime.kind == .codex { Text("Ultra / 极高").tag("ultra") }
                }
            }
        }
    }

    private func chooseOption(_ id: CLICreateCatalogOption.ID?) {
        selectionMade = true
        selectionNotice = nil
        creationError = nil
        optionID = id
        if let upstream = selected?.upstream {
            model = upstream.defaultModel.flatMap { upstream.models.contains($0) ? $0 : nil }
                ?? upstream.models.first ?? ""
        } else {
            model = ""
        }
        accountFingerprint = nil
        updateAccount()
        if selected?.route.runtime.kind != .codex && reasoningEffort == "ultra" { reasoningEffort = "high" }
    }

    private func updateAccount() {
        let eligible = selected?.accounts(for: model) ?? []
        if !eligible.contains(where: { $0.fingerprint == accountFingerprint }) {
            accountFingerprint = eligible.count == 1 ? eligible.first?.fingerprint : nil
        }
    }

    @MainActor private func loadCatalogs(_ load: CatalogLoad) async {
        guard !Task.isCancelled, load == catalogLoad else { return }
        loadedFor = load
        catalogs = [:]
        guard load.online else { return }
        let targets = routes
        let store = store
        let startedAt = Date()
        await withTaskGroup(of: CatalogResult.self) { group in
            for route in targets {
                group.addTask { @MainActor in
                    let response = await store.cliUpstreamAction(
                        runtime: route.runtime, instance: route.instance, action: "listCLIUpstreams")
                    let value = response.result?.objectValue?["upstreams"] ?? response.result
                    let rows = response.succeeded ? (try? value?.decode([CLIUpstream].self)) : nil
                    return CatalogResult(route: route.key, options: route.options(from: rows ?? []), failed: rows == nil)
                }
            }
            for await result in group {
                guard !Task.isCancelled, load == catalogLoad else { group.cancelAll(); return }
                catalogs[result.route] = result
                if optionID?.route == result.route, !result.failed {
                    if let selected, selected.upstream.models.contains(model) {
                        updateAccount()
                    } else {
                        model = ""
                        accountFingerprint = nil
                        selectionNotice = "先前选择的中转站或模型已不可用，请重新选择。"
                    }
                }
            }
        }
        guard !Task.isCancelled, load == catalogLoad else { return }
        restoreSelection()
        DiagnosticsLog.shared.record("cli_upstream_catalog_load", fields: [
            "targetCount": String(targets.count),
            "resultCount": String(options.count),
            "failedCount": String(catalogs.values.filter(\.failed).count),
            "durationMs": String(Int(Date().timeIntervalSince(startedAt) * 1000)),
        ])
    }

    private func restoreSelection() {
        guard !selectionMade, !catalogs.isEmpty, !catalogs.values.contains(where: \.failed) else { return }
        selectionMade = true
        let remembered = routes.map { route in
            (route, CLICreateSelectionPreferences.load(runtimeId: route.runtime.id, instanceId: route.instance.id))
        }
        let priorChoices = remembered.filter { $0.1 != .missing }
        let candidates = (priorChoices.isEmpty ? remembered : priorChoices).compactMap {
            (route, saved) -> (CLICreateCatalogOption, CLICreateSelectionPreference)? in
            let choices = catalogs[route.key]?.options ?? []
            guard let preference = CLICreateSelectionPreferences.resolve(loaded: saved,
                      candidates: choices.map(\.upstream), runtimeId: route.runtime.id),
                  let option = choices.first(where: { $0.id.upstreamId == preference.upstreamId }) else { return nil }
            return (option, preference)
        }
        guard priorChoices.count <= 1, candidates.count == 1,
              let (option, preference) = candidates.first else {
            if priorChoices.count == 1 {
                selectionNotice = "上次使用的中转站或模型已不可用，请核对后重新选择。"
            }
            return
        }
        optionID = option.id
        model = preference.model
        accountFingerprint = preference.accountFingerprint
        updateAccount()
    }

    @MainActor private func create() {
        guard canCreate, let selected,
              let selection = selected.selection(model: model, accountFingerprint: accountFingerprint) else { return }
        let route = selected.route
        let requestTitle = title
        let path = CLIProjectPathValidator.normalizedPath(projectPath)
        let effort = reasoningEffort
        let approvalOnPhone = route.runtime.kind == .cloudcode && cloudCodeApprovalOnPhone
        let permission = approvalOnPhone ? cloudCodeProjectPermission : "desktop"
        let startedAt = Date()
        busy = true
        creationError = nil
        DiagnosticsLog.shared.record("cli_create_ui_stage", fields: ["stage": "started", "instance": route.instance.id])
        Task { @MainActor in
            defer { busy = false }
            let session = await CLICreateSessionFlow.createAndRemember(
                selection: selection, runtimeId: route.runtime.id, instanceId: route.instance.id,
                createSession: { request in
                    await store.createSessionWithResult(
                        runtime: route.runtime, instance: route.instance, title: requestTitle,
                        model: request.model, reasoningEffort: effort, codexProjectPath: path,
                        upstreamId: request.upstreamId, cliPermissionMode: permission,
                        cliAccountSlot: request.accountSlot, cliAccountFingerprint: request.accountFingerprint,
                        cliApproveOnPhone: approvalOnPhone
                    )
                })
            DiagnosticsLog.shared.record("cli_create_ui_stage", fields: [
                "stage": session == nil ? "store_returned" : "conversation_state_assigned",
                "instance": route.instance.id, "hasSession": String(session != nil),
                "elapsedMs": String(Int(Date().timeIntervalSince(startedAt) * 1000))
            ])
            if let session {
                created = (route, session)
            } else {
                creationError = store.errors[route.instance.id] ?? "尚未确认新会话，请检查电脑连接和中转站配置。"
            }
        }
    }
}

struct CLIUpstreamManagementView: View {
    @EnvironmentObject var store: WorkspaceStore
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    @State private var catalog: [CLIUpstream] = []
    @State private var loading = false
    @State private var deleting = false
    @State private var actionBusyId: String?
    @State private var errorMessage: String?
    @State private var statusMessage: String?
    @State private var showEditor = false
    @State private var editingUpstream: CLIUpstream?
    @State private var deleteCandidate: CLIUpstream?
    @State private var confirmDelete = false
    @State private var deleteRetryTarget: CLIUpstream?
    @State private var deleteOperationId: UUID?

    private var currentRevision: Int {
        store.instances.first(where: { $0.id == instance.id })?.cliUpstreamRevision ?? instance.cliUpstreamRevision
    }

    var body: some View {
        List {
            Section {
                Text(store.machine.state == .online
                     ? "Windows 权威配置在线 · 双向实时同步 · 版本 r\(currentRevision)"
                     : "Windows 当前离线，等待重连；离线期间不可修改 Windows API 配置。")
                    .font(.caption)
                    .foregroundColor(store.machine.state == .online ? .green : .orange)
                Text("手机与电脑共用同一套 Windows 权威配置，API Key 仅由 Windows DPAPI 保管，不回传明文。")
                    .font(.footnote).foregroundColor(.secondary)
                Text("删除自定义配置会从 Windows 移除；隐藏外部导入配置仅在 RemoteAI 隐藏，不改动原配置。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            if loading {
                Section { ProgressView("正在读取中转站列表") }
            }
            if deleting {
                Section { ProgressView("正在移除中转站") }
            }
            if let errorMessage {
                Section { Text(errorMessage).font(.caption).foregroundColor(.red) }
            }
            if let statusMessage {
                Section { Text(statusMessage).font(.caption).foregroundColor(.secondary) }
            }
            if !loading && catalog.isEmpty && errorMessage == nil {
                Section { Text("尚未配置模型 API 中转站。添加自定义中转站，或在 Windows 中配置后刷新。")
                    .font(.footnote).foregroundColor(.secondary) }
            }
            ForEach(catalog) { item in
                Section {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text(item.label).font(.headline)
                            Spacer()
                            Text(item.isEnabled ? "已启用" : "已停用")
                                .font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                .background((item.isEnabled ? Color.green : Color.orange).opacity(0.15))
                                .foregroundColor(item.isEnabled ? .green : .orange)
                                .cornerRadius(6)
                            if item.inUseByActiveSession == true {
                                Text("任务使用中")
                                    .font(.caption2).padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.15)).foregroundColor(.blue).cornerRadius(6)
                            }
                        }
                        HStack(spacing: 6) {
                            Text(item.host).font(.caption).textSelection(.enabled)
                            if let protocols = item.compatibleProtocols, !protocols.isEmpty {
                                Text("· \(protocols.joined(separator: ", "))")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                        }
                        Text("\(item.sourceLabel) · \(credentialStatus(for: item))")
                            .font(.caption2).foregroundColor(.secondary)
                        if item.keyHint != nil || item.secretRef != nil {
                            let hintPart = item.keyHint.map { "Key 掩码：\($0)" }
                            let refPart = item.secretRef.map { "引用：\(String($0.prefix(24)))" }
                            Text([hintPart, refPart].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        if !item.credentialAvailable, let availabilityReason = item.availabilityReason, !availabilityReason.isEmpty {
                            Text(availabilityReason).font(.caption2).foregroundColor(.orange)
                        }
                        if let readOnlyReason = item.readOnlyReason, !readOnlyReason.isEmpty {
                            Text(readOnlyReason).font(.caption2).foregroundColor(.secondary)
                        }
                        if !item.models.isEmpty {
                            Text("可用模型（\(item.models.count)）：\(item.models.joined(separator: ", "))").font(.caption2).foregroundColor(.secondary)
                        }
                        if let custom = item.customModels, !custom.isEmpty {
                            Text("自定义模型：\(custom.joined(separator: ", "))").font(.caption2).foregroundColor(.secondary)
                        }
                        if let defaultModel = item.defaultModel, !defaultModel.isEmpty {
                            Text("默认模型：\(defaultModel)").font(.caption2).foregroundColor(.secondary)
                        }
                        if let updated = CLIConversationFormatter.readableISOTime(item.modelsUpdatedAt) {
                            Text("模型目录更新：\(updated)").font(.caption2).foregroundColor(.secondary)
                        }
                        if item.health != "unknown" || (item.healthDetail != nil && !item.healthDetail!.isEmpty) {
                            Text("检测状态：\(item.health)\(item.healthDetail.map { " · \($0)" } ?? "")")
                                .font(.caption2)
                                .foregroundColor(item.health == "verified" ? .green : (item.health == "failed" || item.health == "upstream-policy-rejected" ? .red : .secondary))
                        }
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            if item.canTest != false {
                                Button(actionBusyId == item.id ? "处理中…" : "测试") {
                                    Task { await probeUpstream(action: "testCLIUpstream", item: item) }
                                }.disabled(actionBusyId != nil || deleting || store.machine.state != .online)
                            }
                            if item.canRefreshModels == true {
                                Button("刷新模型") {
                                    Task { await probeUpstream(action: "refreshCLIUpstreamModels", item: item) }
                                }.disabled(actionBusyId != nil || deleting || store.machine.state != .online)
                            }
                            if item.canToggleEnabled != false {
                                Button(item.isEnabled ? "停用" : "启用") {
                                    Task { await toggleEnabled(item) }
                                }.disabled(actionBusyId != nil || deleting || store.machine.state != .online)
                            }
                            if item.canEditSettings {
                                Button(item.canEdit ? "编辑" : "模型设置") {
                                    editingUpstream = item
                                    showEditor = true
                                }.disabled(actionBusyId != nil || deleting || deleteRetryTarget != nil || store.machine.state != .online)
                            }
                            if item.canRemove {
                                Button(item.source == "discovered" ? "隐藏" : "删除", role: .destructive) {
                                    deleteCandidate = item
                                    confirmDelete = true
                                }.disabled(actionBusyId != nil || deleting || deleteRetryTarget != nil || store.machine.state != .online)
                            }
                        }
                    }
                }
            }
            if let deleteRetryTarget, let deleteOperationId, !deleting {
                Section {
                    Button("使用相同操作重试 \(deleteRetryTarget.label)") {
                        Task { await remove(deleteRetryTarget, operationId: deleteOperationId) }
                    }.disabled(store.machine.state != .online)
                }
            }
        }
        .navigationTitle("模型 API 中转站")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { editingUpstream = nil; showEditor = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("添加自定义中转站")
                    .disabled(deleting || deleteRetryTarget != nil || store.machine.state != .online)
            }
            ToolbarItem(placement: .cancellationAction) { Button("完成") { dismissSheet() } }
        }
        .refreshable { await loadCatalog() }
        .task { await loadCatalog() }
        .onChange(of: store.upstreamCatalogRevision) { _ in
            if let latest = store.instances.first(where: { $0.id == instance.id })?.cliUpstreams, !latest.isEmpty {
                catalog = latest
            }
        }
        .sheet(isPresented: $showEditor, onDismiss: { Task { await loadCatalog() } }) {
            let savedMessage = editingUpstream == nil ? "已添加自定义中转站。" : "已更新中转站配置。"
            CLIUpstreamEditorView(runtime: runtime, instance: instance, upstream: editingUpstream) {
                statusMessage = savedMessage
            }
                .environmentObject(store)
        }
        .confirmationDialog(deleteConfirmationTitle, isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(deleteCandidate?.source == "discovered" ? "隐藏导入中转站" : "删除自定义中转站", role: .destructive) {
                guard let item = deleteCandidate else { return }
                let operationId = UUID()
                deleteRetryTarget = item
                deleteOperationId = operationId
                Task { await remove(item, operationId: operationId) }
            }
            Button("取消", role: .cancel) { deleteCandidate = nil }
        } message: {
            Text(deleteCandidate?.source == "discovered"
                 ? "仅在此电脑的 RemoteAI 配置中隐藏此导入中转站；Windows 的来源配置不会更改。"
                 : "从此电脑的 RemoteAI 配置中删除此自定义中转站，并清理不再使用的 DPAPI 凭据。")
        }
    }

    @Environment(\.dismiss) private var dismiss

    private var deleteConfirmationTitle: String {
        deleteCandidate?.source == "discovered" ? "隐藏此导入中转站？" : "删除此自定义中转站？"
    }

    private func credentialStatus(for item: CLIUpstream) -> String {
        if item.keySet == true || item.credentialAvailable { return "凭据由 Windows 保管" }
        return item.availabilityReason == nil ? "没有可复用凭据" : "现有凭据不可复用"
    }

    private func dismissSheet() {
        dismiss()
    }

    @MainActor
    private func loadCatalog() async {
        loading = true
        defer { loading = false }
        let outcome = await store.cliUpstreamAction(runtime: runtime, instance: instance, action: "listCLIUpstreams")
        guard outcome.succeeded else {
            errorMessage = outcome.errorMessage ?? "读取中转站列表失败。"
            return
        }
        guard let result = outcome.result, let rows = try? result.decode([CLIUpstream].self) else {
            errorMessage = "Windows Agent 返回的中转站列表无法识别。"
            return
        }
        catalog = rows
        errorMessage = nil
    }

    @MainActor
    private func probeUpstream(action: String, item: CLIUpstream) async {
        actionBusyId = item.id
        errorMessage = nil
        statusMessage = nil
        defer { actionBusyId = nil }
        let outcome = await store.cliUpstreamAction(
            runtime: runtime,
            instance: instance,
            action: action,
            payload: ["id": .string(item.id)]
        )
        guard outcome.succeeded else {
            errorMessage = outcome.errorMessage ?? "检测失败。"
            return
        }
        if let rows = outcome.result?.objectValue?["upstreams"], let decoded = try? rows.decode([CLIUpstream].self) {
            catalog = decoded
        }
        if action == "testCLIUpstream" {
            let ok = outcome.result?.objectValue?["ok"]?.boolValue == true
            let detail = outcome.result?.objectValue?["detail"]?.stringValue ?? ""
            statusMessage = ok ? "检测可用：\(detail)" : "检测异常：\(detail)"
        } else {
            let refreshed = outcome.result?.objectValue?["refreshed"]?.boolValue == true
            let count = outcome.result?.objectValue?["modelsCount"]?.intValue ?? 0
            let msg = outcome.result?.objectValue?["message"]?.stringValue
            statusMessage = refreshed ? "已同步 \(count) 个模型。" : (msg ?? "模型列表未更新。")
        }
    }

    @MainActor
    private func toggleEnabled(_ item: CLIUpstream) async {
        actionBusyId = item.id
        errorMessage = nil
        statusMessage = nil
        defer { actionBusyId = nil }
        var payload: [String: JSONValue] = [
            "id": .string(item.id),
            "enabled": .bool(!item.isEnabled),
        ]
        if let rev = item.revision {
            payload["expectedRevision"] = .number(Double(rev))
        }
        let outcome = await store.cliUpstreamAction(
            runtime: runtime,
            instance: instance,
            action: "saveCLIUpstream",
            payload: payload,
            operationId: UUID()
        )
        guard outcome.succeeded else {
            errorMessage = outcome.errorMessage ?? "切换启用状态失败。"
            return
        }
        if let rows = outcome.result?.objectValue?["upstreams"], let decoded = try? rows.decode([CLIUpstream].self) {
            catalog = decoded
        } else {
            await loadCatalog()
        }
        statusMessage = !item.isEnabled ? "已启用 \(item.label)。" : "已停用 \(item.label)（不影响正在运行的任务）。"
    }

    @MainActor
    private func remove(_ item: CLIUpstream, operationId: UUID) async {
        guard item.canRemove else {
            errorMessage = "此中转站不允许从手机管理。"
            return
        }
        deleting = true
        errorMessage = nil
        statusMessage = nil
        defer { deleting = false }
        var payload: [String: JSONValue] = ["id": .string(item.id)]
        if let rev = item.revision { payload["expectedRevision"] = .number(Double(rev)) }
        let outcome = await store.cliUpstreamAction(
            runtime: runtime,
            instance: instance,
            action: "deleteCLIUpstream",
            payload: payload,
            operationId: operationId
        )
        guard outcome.succeeded else {
            errorMessage = outcome.errorMessage ?? "移除中转站失败。"
            if !outcome.deliveryUnknown {
                deleteRetryTarget = nil
                deleteOperationId = nil
            }
            return
        }
        if let rows = outcome.result?.objectValue?["upstreams"], let decoded = try? rows.decode([CLIUpstream].self) {
            catalog = decoded
        } else {
            await loadCatalog()
        }
        let hidden = outcome.result?.objectValue?["hidden"]?.boolValue == true
        statusMessage = hidden ? "已隐藏导入中转站；Windows 来源配置保持不变。" : "已从此电脑的 RemoteAI 配置中删除自定义中转站。"
        deleteRetryTarget = nil
        deleteOperationId = nil
        deleteCandidate = nil
        errorMessage = nil
    }
}

private extension CLIUpstream {
    var sourceLabel: String {
        switch source {
        case .some("nativecloud"): return "Cloud Code 原有路由与会话授权"
        case .some("remoteai"): return "RemoteAI 自定义配置"
        case .some("discovered"): return "Windows 导入配置"
        default: return "Windows 现有配置"
        }
    }
}

struct CLIUpstreamEditorView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let upstream: CLIUpstream?
    let onSaved: () -> Void
    @State private var label: String
    @State private var baseURL = ""
    @State private var apiKey = ""
    @State private var modelsText: String
    @State private var customModelsText: String
    @State private var hiddenModelsText: String
    @State private var defaultModel: String
    @State private var enabled: Bool
    @State private var busy = false
    @State private var retrySamePayload = false
    @State private var operationId: UUID?
    @State private var errorMessage: String?

    private var isCustomStation: Bool { upstream == nil || upstream?.canEdit == true }

    init(runtime: RuntimeDescriptor, instance: InstanceDescriptor, upstream: CLIUpstream?, onSaved: @escaping () -> Void = {}) {
        self.runtime = runtime
        self.instance = instance
        self.upstream = upstream
        self.onSaved = onSaved
        _label = State(initialValue: upstream?.label ?? "")
        _modelsText = State(initialValue: upstream?.models.joined(separator: ", ") ?? "")
        _customModelsText = State(initialValue: upstream?.customModels?.joined(separator: ", ") ?? "")
        _hiddenModelsText = State(initialValue: upstream?.hiddenModels?.joined(separator: ", ") ?? "")
        _defaultModel = State(initialValue: upstream?.defaultModel ?? upstream?.models.first ?? "")
        _enabled = State(initialValue: upstream?.enabled ?? true)
    }

    var body: some View {
        NavigationView {
            Form {
                if isCustomStation {
                    Section("RemoteAI 自定义中转站") {
                        TextField("名称", text: $label)
                        TextField(upstream == nil ? "服务端 URL" : "服务端 URL（留空保留现有地址）", text: $baseURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Text(upstream == nil
                             ? "请输入 API Base URL。Windows 不会把 API Key 或完整 URL 回传到手机。"
                             : "当前主机：\(upstream?.host ?? "")。留空 URL 和 API Key 将保留 Windows 中的当前配置。")
                            .font(.caption).foregroundColor(.secondary)
                        SecureField(upstream == nil ? "API Key（必填）" : "API Key（留空以保留现有密钥）", text: $apiKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("模型 ID（以逗号分隔）", text: $modelsText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("默认模型", text: $defaultModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        Toggle("启用此中转站", isOn: $enabled)
                    }
                } else if let upstream {
                    Section("外部配置设置（只读源）") {
                        Text(upstream.label).font(.headline)
                        Text(upstream.host).font(.caption).foregroundColor(.secondary)
                        Text(upstream.readOnlyReason ?? "外部来源配置为只读，无法修改地址或密钥；可在 RemoteAI 内控制启用状态和模型列表。")
                            .font(.caption).foregroundColor(.orange)
                        Toggle("允许在 RemoteAI 新建会话中使用", isOn: $enabled)
                        TextField("自定义补充模型（以逗号分隔）", text: $customModelsText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("本地隐藏模型（以逗号分隔，不改上游）", text: $hiddenModelsText)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("默认模型", text: $defaultModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }
                Section {
                    Text("API Key 仅在本次加密请求中发送给 Windows；手机不保存它，也不会写入操作回执或诊断日志。")
                        .font(.footnote).foregroundColor(.secondary)
                }
                if let errorMessage {
                    Section { Text(errorMessage).font(.caption).foregroundColor(.red) }
                }
            }
            .disabled(busy || retrySamePayload)
            .navigationTitle(upstream == nil ? "添加中转站" : (isCustomStation ? "编辑中转站" : "模型与启用设置"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveTitle) {
                        Task { await save() }
                    }.disabled(busy)
                }
            }
            .onDisappear { apiKey = "" }
        }
    }

    private var saveTitle: String {
        if busy { return "保存中…" }
        return retrySamePayload ? "使用相同内容重试" : "保存"
    }

    private func splitModels(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    @MainActor
    private func save() async {
        var payload: [String: JSONValue] = ["enabled": .bool(enabled)]
        if let upstream {
            payload["id"] = .string(upstream.id)
            if let rev = upstream.revision { payload["expectedRevision"] = .number(Double(rev)) }
        }

        if isCustomStation {
            let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if upstream == nil || !cleanURL.isEmpty {
                let urlIsValid: Bool
                if let url = URL(string: cleanURL), let scheme = url.scheme?.lowercased() {
                    urlIsValid = (scheme == "https" || scheme == "http") && url.host != nil && url.user == nil && url.password == nil
                } else {
                    urlIsValid = false
                }
                guard urlIsValid else { errorMessage = "请输入有效的 HTTP 或 HTTPS 服务端 URL。"; return }
                payload["baseURL"] = .string(cleanURL)
            }
            let models = splitModels(modelsText)
            let cleanDefaultModel = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanLabel.isEmpty else { errorMessage = "请输入中转站名称。"; return }
            guard !models.isEmpty else { errorMessage = "至少填写一个模型 ID。"; return }
            guard models.contains(cleanDefaultModel) else { errorMessage = "默认模型必须出现在模型列表中。"; return }
            guard upstream != nil || !apiKey.isEmpty else { errorMessage = "添加自定义中转站时必须填写 API Key。"; return }

            payload["label"] = .string(cleanLabel)
            payload["models"] = .array(models.map { .string($0) })
            payload["defaultModel"] = .string(cleanDefaultModel)
            if !apiKey.isEmpty { payload["apiKey"] = .string(apiKey) }
        } else {
            let customModels = splitModels(customModelsText)
            let hiddenModels = splitModels(hiddenModelsText)
            let cleanDefaultModel = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
            payload["customModels"] = .array(customModels.map { .string($0) })
            payload["hiddenModels"] = .array(hiddenModels.map { .string($0) })
            if !cleanDefaultModel.isEmpty {
                payload["defaultModel"] = .string(cleanDefaultModel)
            }
        }

        let stableOperationId = operationId ?? UUID()
        operationId = stableOperationId
        busy = true
        errorMessage = nil
        defer { busy = false }
        let outcome = await store.cliUpstreamAction(
            runtime: runtime,
            instance: instance,
            action: "saveCLIUpstream",
            payload: payload,
            operationId: stableOperationId
        )
        if outcome.succeeded {
            apiKey = ""
            onSaved()
            dismiss()
            return
        }
        errorMessage = outcome.errorMessage ?? "保存中转站失败。"
        retrySamePayload = outcome.deliveryUnknown
        if !outcome.deliveryUnknown { operationId = nil }
    }
}

struct CLINativeRecoveryView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) var dismiss
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let session: SessionDescriptor
    @State private var upstreamId = ""
    @State private var model = ""
    @State private var originalStopped = false
    @State private var allowWrites = false
    @State private var busy = false
    @State private var selectionValid = false
    @State private var account: CLIAccount?
    private var managed: InstanceDescriptor? { store.instances.first { $0.runtimeId == runtime.id && $0.isManagedCLI } }
    private var meta: [String: JSONValue] { CLISessionDirectory.latestMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id]) }
    private var liveOriginal: Bool {
        meta["processAlive"]?.boolValue == true && meta["controlMode"]?.stringValue != "managed" && runtime.kind == .cloudcode
    }
    var body: some View {
        NavigationView {
            Form {
                Section("原会话") {
                    Text(session.title)
                    Text(session.workingDirectory ?? "项目目录未知").font(.caption)
                    if liveOriginal {
                        Label("原桌面进程仍在运行。派生会话会沿用同一 native 历史重新打开一份，电脑上的原会话、进程和终端不会被停止或改写。", systemImage: "arrow.triangle.branch")
                            .font(.caption)
                    } else {
                        Toggle("我已在电脑端结束原任务", isOn: $originalStopped)
                        Text("Windows 会再次验证原进程、会话身份和项目占用。历史导入独立的受控会话，随后使用 CLI 原生恢复接口；不会自动重发旧指令。").font(.caption)
                    }
                }
                Section("恢复配置") {
                    if let managed {
                        CLIUpstreamPicker(runtime: runtime, instance: managed, upstreamId: $upstreamId, model: $model, valid: $selectionValid, account: $account)
                    } else {
                        Text("正在读取电脑可用实例…").font(.caption)
                    }
                    Toggle("授权此项目文件修改与测试", isOn: $allowWrites)
                }
                if let error = store.errors[session.id] { Text(error).foregroundColor(.red) }
            }
            .navigationTitle(liveOriginal ? "创建独立会话副本" : "恢复桌面会话")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "验证中…" : (liveOriginal ? "创建可发送副本" : "准备恢复")) {
                        busy = true
                        Task {
                            var payload: [String: JSONValue] = ["upstreamId": .string(upstreamId), "model": .string(model),
                                "permissionMode": .string(allowWrites ? "workspace-write" : "read-only")]
                            if let account {
                                payload["accountSlot"] = .number(Double(account.slot))
                                payload["accountFingerprint"] = .string(account.fingerprint)
                            }
                            if liveOriginal { payload["deriveLive"] = .bool(true) } else { payload["confirmOriginalStopped"] = .bool(true) }
                            let ok = await store.cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "recoverCLISession", payload: payload)
                            if ok { dismiss() }
                            busy = false
                        }
                    }.disabled(busy || (!liveOriginal && !originalStopped) || !selectionValid)
                }
            }
            .task { await store.refreshRuntime(runtime) }
        }
    }
}

struct CLINextCallView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) var dismiss
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let session: SessionDescriptor
    @State private var upstreamId = ""
    @State private var model = ""
    @State private var busy = false
    @State private var selectionValid = false
    @State private var account: CLIAccount?
    private var configurationPayload: [String: JSONValue] {
        var payload: [String: JSONValue] = ["upstreamId": .string(upstreamId), "model": .string(model), "resetConnection": .bool(true)]
        if let account {
            payload["accountSlot"] = .number(Double(account.slot))
            payload["accountFingerprint"] = .string(account.fingerprint)
        }
        return payload
    }
    var body: some View {
        NavigationView {
            Form {
                CLIUpstreamPicker(runtime: runtime, instance: instance, upstreamId: $upstreamId, model: $model, valid: $selectionValid, account: $account)
                Text("应用后会重置当前已停止的托管连接，下一条指令使用所选中转站、账号与模型。保留历史和错误，不会自动重发失败指令。").font(.caption)
                if let error = store.errors[session.id] { Text(error).foregroundColor(.red) }
            }
            .navigationTitle("下一次调用")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(busy ? "保存中…" : "应用") {
                        busy = true
                        Task {
                            if await store.cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "configureSession", payload: configurationPayload) { dismiss() }
                            busy = false
                        }
                    }.disabled(busy || !selectionValid)
                }
            }
            .onAppear {
                let current = store.cliStatus[session.id] ?? session.cliMetadata ?? [:]
                upstreamId = current["upstreamId"]?.stringValue ?? ""
                model = current["model"]?.stringValue ?? ""
            }
        }
    }
}

enum CLIComposerSendRoute: Equatable {
    case currentSession(String)
    case unavailable
}

enum CLIComposerPolicy {
    static func sendRoute(sessionId: String, isSendable: Bool) -> CLIComposerSendRoute {
        isSendable ? .currentSession(sessionId) : .unavailable
    }

    static func canSendNative(runtimeId: String, metadata: [String: JSONValue]) -> Bool {
        guard metadata["controlMode"]?.stringValue != "managed",
              CLISessionDirectory.hasVerifiedNativeProcessIdentity(metadata) else { return false }
        let scope = metadata["sessionScope"]?.stringValue
        let role = metadata["nativeRole"]?.stringValue
        if runtimeId == "runtime.codex", metadata["controlMode"]?.stringValue == "native-queue" {
            return (scope == "current" || scope == "related") && role == "primary"
                || (scope == "subtask" && role == "subtask")
        }
        return runtimeId == "runtime.cloudcode"
            && metadata["controlMode"]?.stringValue == "native-inbox"
            && scope == "current" && role == "primary"
    }

    static func controlLabel(runtimeId: String, _ metadata: [String: JSONValue]) -> String {
        if metadata["controlMode"]?.stringValue == "managed" { return "可发送 · RemoteAI" }
        if canSendNative(runtimeId: runtimeId, metadata: metadata) { return "可发送 · 原进程" }
        return "不可直接发送"
    }

    static func canSubmit(_ text: String, online: Bool, busy: Bool, deliveryUnknown: Bool = false,
                          hasPendingReceipt: Bool = false, hasAttachments: Bool = false) -> Bool {
        online && !busy && (!deliveryUnknown || hasPendingReceipt)
            && (hasPendingReceipt || hasAttachments || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    static func isActive(_ state: String?) -> Bool {
        ["initializing", "running", "calling_tool", "waiting_approval", "waiting_user"].contains(state ?? "")
    }
}

struct CLIComposerInput: UIViewRepresentable {
    @Binding var text: String
    var enabled: Bool = true
    var editor: Editor? = nil
    let submit: () -> Void

    final class Editor {
        weak var textView: UITextView?

        @MainActor
        func committedText(fallingBackTo draft: String) -> String? {
            guard let textView, textView.window != nil, textView.isFirstResponder else { return draft }
            // UIKit can deliver pending edits while ending the editing session.
            textView.unmarkText()
            if textView.isFirstResponder { textView.resignFirstResponder() }
            guard !textView.isFirstResponder else { return nil }
            return textView.text
        }
    }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.spellCheckingType = .no
        view.returnKeyType = .send
        view.accessibilityLabel = "发送到当前会话"
        view.accessibilityIdentifier = "CLIMessageComposer"
        context.coordinator.textView = view
        editor?.textView = view
        let toolbar = UIToolbar()
        let dismiss = UIBarButtonItem(title: "收起键盘", style: .done,
                                      target: context.coordinator, action: #selector(Coordinator.dismissKeyboard))
        dismiss.accessibilityIdentifier = "CLIDismissKeyboard"
        toolbar.items = [UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil), dismiss]
        toolbar.sizeToFit()
        view.inputAccessoryView = toolbar
        context.coordinator.trace("make", view)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.input = self
        let editableChanged = view.isEditable != enabled
        let interactionChanged = view.isUserInteractionEnabled != enabled
        if editableChanged { view.isEditable = enabled }
        if interactionChanged { view.isUserInteractionEnabled = enabled }
        let currentTraits = view.accessibilityTraits
        var nextTraits = currentTraits
        if enabled {
            nextTraits.remove(.notEnabled)
        } else {
            nextTraits.insert(.notEnabled)
        }
        if nextTraits != currentTraits { view.accessibilityTraits = nextTraits }
        context.coordinator.trace("update", view)
        var synchronizedText = false
        if view.text != text {
            if text.isEmpty || !view.isFirstResponder {
                if text.isEmpty || view.markedTextRange == nil {
                    context.coordinator.synchronize(text, in: view)
                    synchronizedText = true
                }
            }
        }
        let accessibilityValueChanged = view.accessibilityValue != view.text
        if accessibilityValueChanged { view.accessibilityValue = view.text }
        let accessibilityStateChanged = editableChanged || interactionChanged
        if synchronizedText || accessibilityValueChanged || accessibilityStateChanged {
            context.coordinator.refreshAccessibility(view, stateChanged: accessibilityStateChanged)
        }
        if synchronizedText {
            context.coordinator.trace("update_applied", view)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(input: self) }

    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) {
        if coordinator.input.editor?.textView === view {
            coordinator.input.editor?.textView = nil
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var input: CLIComposerInput
        weak var textView: UITextView?
        private var isSynchronizingBinding = false
        init(input: CLIComposerInput) { self.input = input }

        func synchronize(_ text: String, in textView: UITextView) {
            isSynchronizingBinding = true
            defer { isSynchronizingBinding = false }
            if text.isEmpty { textView.unmarkText() }
            textView.text = text
        }

        @objc func dismissKeyboard() {
            guard let textView else { return }
            // Commit an IME composition without submitting or discarding the draft.
            textView.unmarkText()
            if input.text != textView.text { input.text = textView.text }
            textView.resignFirstResponder()
        }

        func textViewDidChange(_ textView: UITextView) {
            trace("changed", textView)
            guard !isSynchronizingBinding, input.text != textView.text else { return }
            input.text = textView.text
        }

        func refreshAccessibility(_ textView: UITextView, stateChanged: Bool) {
            DispatchQueue.main.async { [weak textView] in
                guard let textView else { return }
                if textView.accessibilityValue != textView.text {
                    textView.accessibilityValue = textView.text
                }
                if stateChanged {
                    self.trace("layoutChanged", textView)
                    UIAccessibility.post(notification: .layoutChanged, argument: textView)
                }
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            trace("didBeginEditing", textView)
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            trace("didEndEditing", textView)
        }

        func trace(_ event: String, _ textView: UITextView, replacementLength: Int = -1) {
            #if DEBUG
            guard ProcessInfo.processInfo.environment["REMOTEAI_UI_COMPOSER_TRACE"] == "1" else { return }
            // Test-only boundary evidence. Never record the user's text.
            DiagnosticsLog.shared.record("cli_input_trace", fields: [
                "boundary": event, "viewLength": String(textView.text.utf16.count),
                "bindingLength": String(input.text.utf16.count),
                "accessibilityLength": String((textView.accessibilityValue as? String)?.utf16.count ?? -1),
                "inputEnabled": String(input.enabled), "interactionEnabled": String(textView.isUserInteractionEnabled),
                "editable": String(textView.isEditable),
                "firstResponder": String(textView.isFirstResponder), "windowAttached": String(textView.window != nil),
                "marked": String(textView.markedTextRange != nil), "replacementLength": String(replacementLength)
            ])
            #endif
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            trace("shouldChange", textView, replacementLength: text.utf16.count)
            guard text == "\n", textView.markedTextRange == nil else { return true }
            if input.text != textView.text { input.text = textView.text }
            input.submit()
            return false
        }
    }
}

struct CLIConversationView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var visibleMessageLimit = 80
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let session: SessionDescriptor
    var sharedDraft: CLIComposerDraft? = nil
    @State private var search = ""
    @State private var appliedSearch = ""
    @State private var confirmStop = false
    @State private var confirmRecovery = false
    @State private var approval: CLIApproval?
    @State private var busy = false
    @State private var nativeReadinessCheck: UUID?
    @State private var localDraft = CLIComposerDraft()
    private var composerDraft: CLIComposerDraft { sharedDraft ?? localDraft }
    @State private var stopping = false
    @State private var recoveryBusy = false
    @State private var showProcessDetails = false
    @State private var showConversationDetails = false
    @State private var showSendRecords = false
    @State private var showComputerRecovery = false
    @State private var showNativeRecovery = false
    @State private var showNextCall = false
    @State private var showTechnicalLogs = false
    @State private var showErrorSheet = false
    @State private var showGlobalErrorSheet = false
    @State private var expandedToolGroups = Set<String>()
    @State private var approvalAnswers: [String: String] = [:]
    @State private var approvalBusyIds = Set<String>()
    @State private var followsLatest = true
    private var snapshot: [String: JSONValue] {
        CLISessionDirectory.composerMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id])
    }
    private var managedRuntime: Bool {
        (instance.id == "cloudcode.remoteai" && instance.runtimeId == runtime.id && runtime.kind == .cloudcode)
            || (instance.id == "codex.remoteai" && instance.runtimeId == runtime.id && runtime.kind == .codex)
    }
    private var controllable: Bool { managedRuntime && snapshot["controlMode"]?.stringValue == "managed" }
    private var nativeSendable: Bool { CLIComposerPolicy.canSendNative(runtimeId: runtime.id, metadata: snapshot) }
    private var sendable: Bool { controllable || nativeSendable }
    private var cliState: String? { snapshot["cliState"]?.stringValue }
    private var active: Bool { CLIComposerPolicy.isActive(cliState) }
    private var online: Bool { store.machine.state == .online }
    private var queuedCount: Int64 { max(0, snapshot["queuedInstructionCount"]?.intValue ?? 0) }
    private var approvals: [CLIApproval] { (try? snapshot["pendingApprovals"]?.decode([CLIApproval].self)) ?? [] }
    private var isStale: Bool { snapshot["stale"]?.boolValue == true || store.machine.state != .online }
    private var connectionInfo: (code: String, label: String, detail: String, isOnline: Bool) {
        CLIStateLabel.connectionDimension(
            machineState: store.machine.state,
            phase: store.connectionPhase,
            agentConnected: store.desktopAgentConnected,
            relayConnected: store.desktopRelayConnected
        )
    }
    private var syncInfo: (code: String, label: String, isWarning: Bool) {
        CLIStateLabel.syncDimension(
            cliState: cliState,
            stale: isStale,
            machineOnline: store.machine.state == .online,
            automaticRetry: snapshot["automaticProviderRetry"]?.boolValue == true,
            synchronizing: false
        )
    }
    private var combinedErrors: [CLIErrorRecord] {
        var rows = store.cliErrorHistoryBySession[session.id] ?? []
        func merge(_ record: CLIErrorRecord) {
            if let index = rows.firstIndex(where: { $0.id == record.id }) {
                if record.recovered || !rows[index].recovered { rows[index] = record }
            } else { rows.append(record) }
        }
        if let rawHistory = snapshot["errorHistory"]?.arrayValue {
            let fallbackModel = snapshot["effectiveModel"]?.stringValue ?? snapshot["model"]?.stringValue
            let fallbackHost = snapshot["upstreamHost"]?.stringValue
            let fallbackLabel = snapshot["upstreamLabel"]?.stringValue
            for item in rawHistory {
                guard let obj = item.objectValue else { continue }
                let rec = CLIErrorRecord.fromJSON(obj, fallbackSessionId: session.id, fallbackModel: fallbackModel, fallbackHost: fallbackHost, fallbackLabel: fallbackLabel)
                merge(rec)
            }
        }
        if let errObj = snapshot["providerError"]?.objectValue {
            let rec = CLIErrorRecord.fromJSON(
                errObj,
                fallbackSessionId: session.id,
                fallbackModel: snapshot["effectiveModel"]?.stringValue ?? snapshot["model"]?.stringValue,
                fallbackHost: snapshot["upstreamHost"]?.stringValue,
                fallbackLabel: snapshot["upstreamLabel"]?.stringValue
            )
            merge(rec)
        }
        return rows.sorted { ($0.at ?? .distantPast) > ($1.at ?? .distantPast) }
    }
    private var activeErrors: [CLIErrorRecord] {
        let metadata = CLISessionDirectory.latestMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id])
        return CLISessionDirectory.isInactiveFailure(metadata) ? [] : combinedErrors.filter { !$0.recovered }
    }
    private func makeDisplayWindow(from messages: [ChatMessage]) -> CLIConversationFormatter.TranscriptWindow {
        if !appliedSearch.isEmpty {
            return CLIConversationFormatter.TranscriptWindow(
                rows: CLIConversationFormatter.transcriptRows(messages, includeTools: true),
                hasMore: false
            )
        }
        return CLIConversationFormatter.transcriptWindow(
            messages,
            includeTools: showTechnicalLogs,
            limit: visibleMessageLimit
        )
    }
    private func rawMessages(from rows: [ChatMessage]) -> [ChatMessage] {
        let canonicalTools = Set(rows.filter { $0.id.hasPrefix("cli-tool-") }.map { "tool-\(session.id)-\($0.id)" })
        return rows.filter { !canonicalTools.contains($0.id) }.map { row in
            if row.role == .tool, row.id.hasPrefix("cli-tool-"), row.kind != .toolEvent {
                return ServerMessage(messageId: row.id, sessionId: row.sessionId, role: "tool", content: row.text, externalId: nil, createdAt: row.createdAt).chatMessage
            }
            return row
        }
    }
    var body: some View {
        let sourceMessages = store.messagesBySession[session.id] ?? []
        let displayWindow = makeDisplayWindow(from: sourceMessages)
        let rows = rawMessages(from: displayWindow.rows)
        let entries = CLIConversationFormatter.groupMessages(rows, search: appliedSearch, showTechnicalLogs: showTechnicalLogs)
        let errorRecords = combinedErrors
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(connectionInfo.label).foregroundColor(connectionInfo.isOnline ? .green : .orange)
                    Text("· \(CLIStateLabel.taskText(cliState))")
                    Spacer()
                    Text(CLIComposerPolicy.controlLabel(runtimeId: runtime.id, snapshot))
                        .foregroundColor(sendable ? .blue : .secondary)
                }.font(.caption)
                if let latestActive = activeErrors.first {
                    Button { showErrorSheet = true } label: {
                        Label(latestActive.message, systemImage: "exclamationmark.triangle")
                            .font(.caption).lineLimit(2).foregroundColor(.red)
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal).padding(.vertical, 8)
            ScrollViewReader { proxy in
            List {
                if let nextPage = displayWindow.olderPage(remoteHasMore: store.hasMoreBySession[session.id]) {
                    Button("加载更早记录") {
                        followsLatest = false
                        if appliedSearch.isEmpty { visibleMessageLimit += 80 }
                        if nextPage == .remote { Task { await store.loadOlder(session.id) } }
                    }
                }
                ForEach(entries) { entry in
                    switch entry {
                    case .toolGroup(let groupId, let items):
                        DisclosureGroup(
                            isExpanded: Binding(
                                get: { expandedToolGroups.contains(groupId) },
                                set: { if $0 { expandedToolGroups.insert(groupId) } else { expandedToolGroups.remove(groupId) } }
                            )
                        ) {
                            ForEach(items) { toolItem in
                                DisclosureGroup("\(toolItem.toolName ?? "工具记录") · \(CLIConversationFormatter.readableTime(toolItem.createdAt))") {
                                    CLIMessageBody(text: toolItem.toolCardCopyText, monospaced: true).equatable()
                                }
                            }
                        } label: {
                            let summaryNames = Array(Set(items.compactMap(\.toolName))).prefix(3).joined(separator: "、")
                            Text("技术日志（\(items.count) 条：\(summaryNames.isEmpty ? "工具执行" : summaryNames)）")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        .id(entry.id)
                    case .message(let message):
                        let outgoing = CLIConversationFormatter.isOutgoingMessage(message.role)
                        HStack(alignment: .top, spacing: 0) {
                            if outgoing { Spacer(minLength: 28) }
                            VStack(alignment: .leading, spacing: 7) {
                                HStack(spacing: 6) {
                                    Image(systemName: outgoing ? "person.fill" : (message.role == .assistant ? "sparkles" : "terminal"))
                                        .font(.caption2)
                                    Text(CLIConversationFormatter.roleDisplayName(message.role, runtimeKind: runtime.kind))
                                        .font(.caption.weight(.semibold))
                                    Text(CLIConversationFormatter.readableTime(message.createdAt))
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                .foregroundColor(outgoing ? .accentColor : .secondary)
                                if message.kind == .toolEvent {
                                    DisclosureGroup("\(message.toolName ?? "工具记录") · \(message.toolStatus ?? "Recorded")") {
                                        CLIMessageBody(text: message.toolCardCopyText, monospaced: true).equatable()
                                    }
                                } else {
                                    CLIMessageBody(text: message.text).equatable()
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(maxWidth: 330, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 14, style: .continuous)
                                    .fill(outgoing ? Color.accentColor.opacity(0.12) : Color(.secondarySystemGroupedBackground))
                            )
                            if !outgoing { Spacer(minLength: 28) }
                        }
                        .accessibilityIdentifier("CLIMessageRow.\(message.role.rawValue)")
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .id(entry.id).contextMenu {
                            Button("复制") {
                                UIPasteboard.general.string = message.kind == .toolEvent
                                    ? CLIConversationFormatter.cleanNaturalText(message.toolCardCopyText)
                                    : CLIConversationFormatter.cleanNaturalText(message.text)
                            }
                        }
                    }
                }
                if controllable {
                    ForEach(approvals) { item in
                        VStack(alignment: .leading) {
                            Text("等待审批：\(item.kind)").font(.headline)
                            Text(item.summary).font(.caption).textSelection(.enabled)
                            if item.kind == "item/tool/requestUserInput" {
                                let answer = Binding<String>(
                                    get: { approvalAnswers[item.requestId, default: ""] },
                                    set: { approvalAnswers[item.requestId] = $0 }
                                )
                                TextField("输入给此请求的回答", text: answer)
                                Button(approvalBusyIds.contains(item.requestId) ? "提交中…" : "提交回答") {
                                    let requestId = item.requestId
                                    let submittedAnswer = approvalAnswers[requestId, default: ""]
                                        .trimmingCharacters(in: .whitespacesAndNewlines)
                                    guard !submittedAnswer.isEmpty, online, !approvalBusyIds.contains(requestId) else { return }
                                    approvalBusyIds.insert(requestId)
                                    Task {
                                        let succeeded = await store.cliAction(
                                            runtime: runtime,
                                            instance: instance,
                                            sessionId: session.id,
                                            action: "respondApproval",
                                            payload: ["requestId": .string(requestId), "decision": .string("allow"), "answer": .string(submittedAnswer)]
                                        )
                                        if succeeded { approvalAnswers.removeValue(forKey: requestId) }
                                        approvalBusyIds.remove(requestId)
                                        await refresh()
                                    }
                                }
                                .disabled(answer.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || !online || approvalBusyIds.contains(item.requestId))
                            } else { HStack {
                                Button("允许一次") { approval = item }.buttonStyle(.borderedProminent)
                                Button("拒绝", role: .destructive) { Task { await respond(item, decision: "deny") } }.buttonStyle(.bordered)
                            } }
                        }
                        .padding(.vertical, 5)
                    }
                } else if !approvals.isEmpty {
                    ForEach(approvals) { item in
                        VStack(alignment: .leading) {
                            Text("当前会话中的待审批请求").font(.headline)
                            Text(item.summary).font(.caption).textSelection(.enabled)
                            Text("此会话尚未接入远程审批操作。").font(.caption2).foregroundColor(.secondary)
                        }.padding(.vertical, 5)
                    }
                }
            }.listStyle(.plain)
                .simultaneousGesture(DragGesture().onChanged { _ in followsLatest = false })
                .onAppear {
                    if followsLatest, let id = entries.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                }
                .onChange(of: entries.last?.id) { id in
                    if followsLatest, search.isEmpty, let id { proxy.scrollTo(id, anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !followsLatest && search.isEmpty {
                        Button("最新输出") {
                            followsLatest = true
                            if let id = entries.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                        }.buttonStyle(.bordered).padding(8)
                    }
                }
            }
            if let error = store.errors[session.id] {
                Text(CLIErrorRecord.redactSensitiveText(error)).font(.caption)
                    .foregroundColor(.red).lineLimit(2).padding(6)
            }
            if !sendable && snapshot["controlMode"]?.stringValue != "native-starting" {
                Text("此会话当前不可直接发送。普通发送会保留草稿，不会自动新建或切换会话。")
                    .font(.caption).foregroundColor(.secondary).padding(.horizontal)
                    .accessibilityIdentifier("CLIUnavailableSendRouteNotice")
            }
            if !sendable && snapshot["controlMode"]?.stringValue != "native-starting" {
                NavigationLink("选择电脑端对应的可发送会话", destination: CLIRuntimeView(runtime: runtime))
                    .font(.caption).padding(.horizontal)
            }
            CLIConversationComposer(runtime: runtime, instance: instance, session: session,
                preparingNativeInput: nativeReadinessCheck != nil,
                active: active, online: online, stopping: stopping, deliveryUnknown: cliState == "delivery_unknown",
                queuedCount: queuedCount, sending: $busy, draft: composerDraft, restoreSavedDraft: sharedDraft == nil,
                sendInstruction: sendFromConversation)
                .id(session.id)
        }
        .navigationTitle(session.title).navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "搜索当前输出")
        .toolbar {
            Button { Task { await refresh() } } label: { Image(systemName: "arrow.clockwise") }
            Menu("会话") {
                Button("会话详情") { showConversationDetails = true }
                    .accessibilityIdentifier("CLIConversationDetails")
                Button("发送记录") { showSendRecords = true }
                    .accessibilityIdentifier("CLISendRecords")
                if !errorRecords.isEmpty {
                    Button("错误记录（\(errorRecords.count)）") { showErrorSheet = true }
                }
                if !store.globalTransportErrors.isEmpty {
                    Button("电脑连接错误（\(store.globalTransportErrors.count)）") { showGlobalErrorSheet = true }
                }
                Toggle("显示技术日志", isOn: $showTechnicalLogs)
                NavigationLink("切换对话", destination: CLIRuntimeView(runtime: runtime))
                Button("处理故障") { showComputerRecovery = true }
                if !sendable && (runtime.kind == .cloudcode || snapshot["processAlive"]?.boolValue != true) {
                    Button("复制或恢复原会话历史") { showNativeRecovery = true }
                }
                if controllable && !active { Button("模型与中转站") { showNextCall = true } }
                if controllable {
                    Button("停止", role: .destructive) { confirmStop = true }
                        .disabled((!active && queuedCount == 0) || !online || busy || stopping)
                }
                if controllable && !active {
                    Button("重置受控连接", role: .destructive) { confirmRecovery = true }
                        .disabled(recoveryBusy || !online)
                }
            }
        }
        .confirmationDialog("停止当前会话已授权的任务？", isPresented: $confirmStop) {
            Button("停止任务并清空队列", role: .destructive, action: stopTask)
        } message: {
            Text("这将停止当前任务，并丢弃此会话中尚未执行的排队指令。")
        }
        .confirmationDialog("重置此 RemoteAI 托管连接？", isPresented: $confirmRecovery) {
            Button("重置受控连接", role: .destructive) {
                recoveryBusy = true
                Task {
                    _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "recoverCLISession")
                    recoveryBusy = false
                    await refresh()
                }
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text("仅重置此 RemoteAI 管理的非活跃 CLI 连接，保留会话历史和 Provider 标识；不会调用模型或重发指令。下次发送由你明确触发。")
        }
        .sheet(isPresented: $showNativeRecovery) {
            CLINativeRecoveryView(runtime: runtime, instance: instance, session: session).environmentObject(store)
        }
        .sheet(isPresented: $showComputerRecovery) { ComputerRecoveryView(session: session).environmentObject(store) }
        .sheet(isPresented: $showNextCall) { CLINextCallView(runtime: runtime, instance: instance, session: session).environmentObject(store) }
        .sheet(isPresented: $showConversationDetails) { conversationDetails }
        .sheet(isPresented: $showSendRecords) {
            CLISendRecordsView(sessionId: session.id).environmentObject(store)
        }
        .sheet(isPresented: $showErrorSheet) { CLIErrorHistorySheet(sessionTitle: snapshot["sessionTitle"]?.stringValue ?? session.title, errors: combinedErrors) }
        .sheet(isPresented: $showGlobalErrorSheet) { CLIErrorHistorySheet(sessionTitle: "电脑连接", errors: store.globalTransportErrors) }
        .alert("允许当前会话执行这次工具调用？", isPresented: Binding(get: { approval != nil }, set: { if !$0 { approval = nil } })) {
            Button("取消", role: .cancel) { approval = nil }
            Button("允许一次") { if let item = approval { Task { await respond(item, decision: "allow") } }; approval = nil }
        } message: { Text(approval?.summary ?? "") }
        .task(id: search) {
            if search.isEmpty {
                appliedSearch = ""
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            appliedSearch = search
        }
        .onAppear {
            visible = true
            store.focusCLISession(session.id)
        }
        .onDisappear { visible = false }
        .task(id: "\(session.id)-\(scenePhase == .active)-\(online)") {
            // SwiftUI cancels this task when the view disappears. Do not key it
            // to onAppear's visible mutation: that restarts an initial history
            // read while WorkspaceStore still coalesces the cancelled request.
            guard scenePhase == .active else { return }
            let historyLoadStartedAt = Date()
            if online {
                async let statusRefresh: Void = refreshOnOpen()
                await store.loadCLIConversation(session.id)
                recordHistoryLoad(startedAt: historyLoadStartedAt)
                await statusRefresh
            } else {
                await store.loadCLIConversation(session.id)
                recordHistoryLoad(startedAt: historyLoadStartedAt)
            }
            guard !Task.isCancelled else { return }
            guard online else { return }
            var lastRequestedAt = Date()
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 60_000_000_000) } catch { return }
                guard visible && scenePhase == .active && online else { return }
                let observed = snapshot["lastObservedAt"]?.stringValue.flatMap(RemoteAIDate.parse)
                if CLIWorkbenchPolicy.needsStatusSync(lastObservedAt: observed, lastRequestedAt: lastRequestedAt) {
                    await refresh()
                    lastRequestedAt = Date()
                }
            }
        }
    }
    private func refreshOnOpen() async {
        let metadata = snapshot
        guard metadata["desktopNative"]?.boolValue == true,
              metadata["controlMode"]?.stringValue == "native-starting",
              metadata["providerError"]?.objectValue?["code"]?.stringValue != "NATIVE_LAUNCH_UNCONFIRMED" else {
            await refresh()
            return
        }
        // Short readiness reads run while the conversation and editor open.
        // A real Windows prompt or an unbound process cannot be treated as ready.
        let check = UUID()
        nativeReadinessCheck = check
        defer {
            if nativeReadinessCheck == check { nativeReadinessCheck = nil }
        }
        _ = await store.waitForNativeCLIInputReady(runtime: runtime, instance: instance, sessionId: session.id)
    }

    private func sendFromConversation(_ text: String, attachments: [PendingAttachment], commandId: UUID) async -> Bool {
        if let state = store.commandStates[commandId] {
            guard state == .unknown else { return state == .completed || state == .queued }
            return await store.send(text: text, runtimeId: runtime.id, instanceId: instance.id,
                sessionId: session.id, attachments: attachments, commandId: commandId)
        }
        if snapshot["desktopNative"]?.boolValue == true,
           snapshot["providerError"]?.objectValue?["code"]?.stringValue == "NATIVE_LAUNCH_UNCONFIRMED" {
            store.errors[session.id] = "Windows 尚未确认原生 CLI 已启动。此会话没有重复创建，消息和附件保留在输入框中。"
            return false
        }
        if snapshot["desktopNative"]?.boolValue == true
            && snapshot["controlMode"]?.stringValue == "native-starting" {
            guard await store.waitForNativeCLIInputReady(runtime: runtime, instance: instance, sessionId: session.id) else {
                store.errors[session.id] = "Windows CLI 输入通道仍未就绪。此会话没有重复创建，消息和附件保留在输入框中。"
                return false
            }
            return await store.send(text: text, runtimeId: runtime.id, instanceId: instance.id,
                sessionId: session.id, attachments: attachments, commandId: commandId)
        }
        if !sendable {
            guard await store.refreshCLIInputStatus(runtime: runtime, instance: instance, sessionId: session.id) else {
                return false
            }
        }
        switch CLIComposerPolicy.sendRoute(sessionId: session.id, isSendable: sendable) {
        case .currentSession(let targetSessionId):
            return await store.send(text: text, runtimeId: runtime.id, instanceId: instance.id,
                sessionId: targetSessionId, attachments: attachments, commandId: commandId)
        case .unavailable:
            store.errors[session.id] = "此对话当前仍不可发送；消息和附件保留在输入框中，普通发送不会自动新建或切换会话。请切换到电脑端对应的可发送对话。"
            return false
        }
    }
    private func recordHistoryLoad(startedAt: Date) {
        let durationMs = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
        DiagnosticsLog.shared.record("cli_view_history_loaded", fields: [
            "session": session.id, "rows": String(store.messagesBySession[session.id]?.count ?? 0),
            "durationMs": String(durationMs), "cancelled": String(Task.isCancelled), "online": String(online)
        ])
    }
    private var conversationDetails: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                Text("连接：\(connectionInfo.label)（\(connectionInfo.detail)）")
                    .font(.caption).foregroundColor(connectionInfo.isOnline ? .green : .orange)
                HStack(spacing: 6) {
                    Text("任务：\(CLISessionPresentation.taskLabel(snapshot, stale: isStale))")
                        .font(.subheadline).fontWeight(.semibold)
                    if !isStale, !CLISessionPresentation.hasUnconfirmedActivity(snapshot),
                       let stage = CLISessionPresentation.visibleProgressStage(snapshot["progressStage"]?.stringValue, cliState: cliState) {
                        Text("· \(stage)").font(.caption).foregroundColor(.secondary)
                    }
                }
                Text("同步：\(syncInfo.label)（\(syncInfo.code)）")
                    .font(.caption).foregroundColor(syncInfo.isWarning ? .orange : .secondary)
                if let progressTime = CLIConversationFormatter.readableISOTime(snapshot["lastProgressAt"]?.stringValue) {
                    Text("最新输出时间：\(progressTime)").font(.caption2).foregroundColor(.secondary)
                }
                if let observedTime = CLIConversationFormatter.readableISOTime(snapshot["lastObservedAt"]?.stringValue) {
                    Text(isStale ? "状态已过期 · 最后更新：\(observedTime)" : "最近观测：\(observedTime)")
                        .font(.caption2).foregroundColor(isStale ? .orange : .secondary)
                }
                Text(snapshot["cwd"]?.stringValue ?? session.workingDirectory ?? "工作目录未知").font(.caption).foregroundColor(.secondary).textSelection(.enabled)
                Text("模型：\(snapshot["effectiveModel"]?.stringValue ?? snapshot["model"]?.stringValue ?? "待确认") · \(snapshot["upstreamLabel"]?.stringValue ?? snapshot["upstreamHost"]?.stringValue ?? "Windows CLI 配置")").font(.caption2)
                if let configuration = snapshot["configurationLabel"]?.stringValue {
                    Text("配置：\(configuration) · 额度：未知").font(.caption2).foregroundColor(.secondary)
                }
                if isStale {
                    Text(snapshot["staleReason"]?.stringValue ?? "观测已过期，等待重新连接；保留已有输出与错误历史。").font(.caption).foregroundColor(.orange)
                }
                if !controllable { Text(snapshot["controlReason"]?.stringValue ?? "现有进程未开放安全控制接口。").font(.caption).foregroundColor(.secondary) }
                if let reason = snapshot["unknownReason"]?.stringValue { Text(reason).font(.caption).foregroundColor(.orange) }
                DisclosureGroup("进程详细信息", isExpanded: $showProcessDetails) {
                    VStack(alignment: .leading, spacing: 6) {
                        processRow("会话标题", key: "sessionTitle", fallback: session.title)
                        processRow("原生 Session ID", key: "nativeSessionId", fallback: session.threadId)
                        processRow("PID", key: "pid")
                        if snapshot["controllerPid"] != nil { processRow("控制入口 PID", key: "controllerPid") }
                        processRow("进程启动时间", key: "processStartedAt")
                        processRow("可执行文件", key: "executable")
                        processRow("父进程 PID", key: "parentPid")
                        processRow("父进程名称", key: "parentName")
                        processRow("所有者", key: "owner")
                        processRow("工作目录", key: "cwd", fallback: session.workingDirectory)
                        processRow("最近进度时间", key: "lastProgressAt")
                        processRow("最近观测时间", key: "lastObservedAt")
                        HStack { Text("观测是否过期"); Spacer(); Text(staleDescription).multilineTextAlignment(.trailing) }
                        processRow("控制原因", key: "controlReason")
                        Text("这些值来自 Windows 最近一次 CLI 观测；PID 本身不能证明进程仍在运行。")
                            .font(.caption2).foregroundColor(.secondary)
                    }.font(.caption)
                }
                }.padding()
            }.navigationTitle("会话详情").navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("完成") { showConversationDetails = false } }
        }
    }

    private func stopTask() {
        guard controllable, online, !busy, !stopping else { return }
        stopping = true
        Task {
            defer { stopping = false }
            _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "stopGeneration")
            await refresh()
        }
    }

    private func refresh() async {
        _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "getSessionStatus")

    }
    private var staleDescription: String {
        guard let stale = snapshot["stale"]?.boolValue else { return "未提供" }
        return stale ? "已过期" : "当前观测"
    }
    private func processRow(_ title: String, key: String, fallback: String? = nil) -> some View {
        HStack(alignment: .top) {
            Text(title)
            Spacer(minLength: 12)
            Text(metadataText(key) ?? fallback ?? "未提供")
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
    private func metadataText(_ key: String) -> String? {
        guard let value = snapshot[key] else { return nil }
        if let text = value.stringValue { return text }
        if let number = value.intValue { return String(number) }
        return nil
    }
    private func respond(_ item: CLIApproval, decision: String) async {
        _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "respondApproval", payload: ["requestId": .string(item.requestId), "decision": .string(decision)])
        await refresh()
    }
}

struct CLIErrorCard: View {
    let error: CLIErrorRecord
    var compact: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(error.code).font(.caption).fontWeight(.semibold).foregroundColor(error.recovered ? .secondary : .red)
                Text("来源：\(error.sourceDisplayName)")
                    .font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.14)).cornerRadius(4)
                Spacer()
                if error.recovered {
                    Text("已恢复").font(.caption2).foregroundColor(.green)
                } else if error.retrying {
                    Text(error.retryProgress ?? "正在重试").font(.caption2).foregroundColor(.orange)
                } else if error.needsManualAction {
                    Text("需人工处理").font(.caption2).foregroundColor(.red)
                }
            }
            Text(error.message)
                .font(.caption)
                .lineLimit(compact ? 2 : nil)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                if let time = CLIConversationFormatter.readableISOTime(error.atString) {
                    Text("时间：\(time)")
                }
                if let wait = error.retryAfterSeconds {
                    Text("等待重试：\(wait) 秒")
                }
            }
            .font(.caption2).foregroundColor(.secondary)
            if !compact {
                let modelText = [error.model, error.upstreamLabel ?? error.upstreamHost].compactMap { $0 }.joined(separator: " · ")
                if !modelText.isEmpty {
                    Text("模型/中转站：\(modelText)").font(.caption2).foregroundColor(.secondary)
                }
                if let sid = error.sessionId {
                    Text("会话：\(sid)").font(.caption2).foregroundColor(.secondary)
                }
                if let recoveredAt = error.recoveredAt, let time = CLIConversationFormatter.readableISOTime(recoveredAt) {
                    Text("恢复时间：\(time)").font(.caption2).foregroundColor(.green)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((error.recovered ? Color.secondary : Color.red).opacity(0.08))
        .cornerRadius(8)
    }
}

struct CLIErrorHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    let sessionTitle: String
    let errors: [CLIErrorRecord]

    var body: some View {
        NavigationView {
            List {
                Section {
                    Text("真实错误独立保留，不会因折叠技术日志而隐藏，恢复与重进后仍可查看。").font(.caption).foregroundColor(.secondary)
                }
                ForEach(errors) { item in
                    CLIErrorCard(error: item, compact: false)
                }
            }
            .navigationTitle("错误记录 · \(sessionTitle)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
