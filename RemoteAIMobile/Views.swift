import SwiftUI
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers
import UIKit
import QuickLook

private enum MobileLayout {
    static let extraTopBreathingRoom: CGFloat = 8
}

private extension View {
    /// Native navigation already respects the notch/Dynamic Island. Keep a small
    /// additional non-interactive gap below it so content never feels pinned to
    /// the system chrome on compact iPhones.
    func remoteAITopBreathingRoom() -> some View {
        safeAreaInset(edge: .top, spacing: 0) {
            Color.clear
                .frame(height: MobileLayout.extraTopBreathingRoom)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct RootView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var visible = false
    @State private var showingPair = false
    private var cliRuntimes: [RuntimeDescriptor] {
        store.cliWorkbenchRuntimes
    }
    private var currentCLISessions: [SessionDescriptor] {
        store.currentCLIWorkbenchSessions
    }
    private var currentCLIWindowGroups: [CLIWindowGroup] {
        CLIWindowGroup.make(currentCLISessions) { session in
            CLISessionDirectory.latestMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id])
        }
    }
    private var liveWindowCount: Int {
        currentCLIWindowGroups.count
    }
    private var cliSectionTitle: String {
        switch store.cliWorkbenchInventory {
        case .unverified: return "当前电脑 CLI · 等待确认"
        case .checking: return "当前电脑 CLI · 正在确认"
        case .unavailable: return "当前电脑 CLI · 暂时无法确认"
        case .verified: return "当前电脑 CLI · \(liveWindowCount) 个运行进程"
        }
    }
    var body: some View {
        NavigationView {
            List {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "desktopcomputer").font(.title2)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(store.machine.name).font(.headline)
                            StatusLabel(text: store.displayedMachineState.rawValue, active: store.displayedMachineState == .online)
                        }
                    }.padding(.vertical, 6)
                    if !store.isPaired { Button("配对 Windows") { showingPair = true } }
                }
                Section("功能入口") {
                    ForEach(store.runtimes.filter { $0.kind != .cloudcode }) { runtime in
                        NavigationLink(destination: RuntimeView(runtime: runtime)) {
                            Label(runtime.kind == .codex ? "Codex 桌面与历史" : runtime.kind.displayName, systemImage: runtime.kind == .web ? "globe" : "desktopcomputer")
                        }
                        .accessibilityIdentifier("home-runtime-\(runtime.id)")
                    }
                    if !cliRuntimes.isEmpty {
                        NavigationLink(destination: CLIWorkbenchView()) {
                            Label("电脑 CLI", systemImage: "terminal")
                        }
                        .accessibilityIdentifier("home-cli-workbench")
                    }
                }
                Section(cliSectionTitle) {
                    ForEach(currentCLIWindowGroups) { group in
                        let session = group.primarySession
                        if let instance = store.instances.first(where: { $0.id == session.instanceId }),
                           let runtime = cliRuntimes.first(where: { $0.id == instance.runtimeId }) {
                            NavigationLink(destination: CLIWindowSessionsView(group: group)) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text("\(runtime.kind.displayName) 进程").font(.caption).foregroundColor(.secondary)
                                        Spacer()
                                        Text("\(group.sessions.count) 个会话").font(.caption).foregroundColor(.secondary)
                                    }
                                    CLISessionRowView(session: session, store: store)
                                    if group.sessions.count > 1 {
                                        Text("同一进程的会话 · 点开查看")
                                            .font(.caption).foregroundColor(.secondary)
                                    }
                                }
                            }.accessibilityIdentifier("cli-home-\(session.id)")
                        }
                    }
                    if currentCLIWindowGroups.isEmpty {
                        Text(homeDirectoryStatus)
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
                if store.displayedMachineState != .online && store.isPaired {
                    Section {
                        Text("电脑连接恢复前，可以查看已缓存的会话。")
                            .font(.footnote).foregroundColor(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Remote AI")
            .accessibilityIdentifier("CLIHome")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    NavigationLink(destination: CLIWorkspaceMoreView()) { Label("更多", systemImage: "square.grid.2x2") }
                        .accessibilityIdentifier("CLIWorkspaceMore")
                }
            }
            .onAppear { visible = true }
            .onDisappear { visible = false }
            .task(id: "\(visible && scenePhase == .active && store.machine.state == .online)-\(cliRuntimes.map(\.id).joined(separator: ","))") {
                guard visible && scenePhase == .active && store.machine.state == .online else { return }
                await store.refreshCLIWorkbench()
            }
            .refreshable { await store.refreshCLIWorkbench() }
            .sheet(isPresented: $showingPair) { PairingView().environmentObject(store) }
        }.navigationViewStyle(.stack)
    }
    private var homeDirectoryStatus: String {
        switch store.cliWorkbenchInventory {
        case .unverified: return store.displayedMachineState == .online
            ? "正在等待电脑会话目录。" : "电脑连接后将核对当前运行的 CLI；历史会话可在对应 CLI 中查看。"
        case .checking: return "正在读取电脑上的实时会话目录…"
        case .unavailable: return "暂时无法确认运行中的 CLI，可下拉重试或查看历史会话。"
        case .verified: return "暂未发现运行中的 CLI，可下拉刷新或查看历史会话。"
        }
    }
}

struct CLIWorkspaceMoreView: View {
    @EnvironmentObject var store: WorkspaceStore
    @State private var showingPair = false
    @State private var showingDiagnostics = false
    @State private var showingComputerRecovery = false
    var body: some View {
        List {
            Section("会话与中转站") {
                NavigationLink(destination: CLIWorkbenchView()) {
                    Label("电脑 CLI", systemImage: "terminal")
                }
                .accessibilityIdentifier("more-cli-workbench")
            }
            Section("按需工具") {
                Button("电脑网络与故障处理") { showingComputerRecovery = true }
                ForEach(store.runtimes.filter { $0.kind != .cloudcode && $0.kind != .codex }) { runtime in
                    NavigationLink(destination: RuntimeView(runtime: runtime)) { Text(runtime.name) }
                }
                Button("诊断记录") { showingDiagnostics = true }
                Button("配对设置") { showingPair = true }.accessibilityLabel("Pair Device")
            }
        }
        .navigationTitle("更多")
        .sheet(isPresented: $showingPair) { PairingView().environmentObject(store) }
        .sheet(isPresented: $showingDiagnostics) { DiagnosticsView().environmentObject(store) }
        .sheet(isPresented: $showingComputerRecovery) { ComputerRecoveryView().environmentObject(store) }
    }
}

private struct DiagnosticExportItem: Identifiable {
    let id = UUID()
    let url: URL
}

enum WebAnomalyDisplayStatus: String, CaseIterable {
    case all = "全部"
    case current = "当前异常"
    case uncertain = "待核验"
    case recovered = "已恢复"
    static let detachedErrorCode = "WEB_BINDING_UNVERIFIED"

    static func classify(
        surfaceState: String?, hasIssue: Bool, hasSessionError: Bool = false, bindingDetached: Bool = false,
        observedAt: Date?, recoveredAt: Date?,
        machineOnline: Bool, agentOnline: Bool?, browserOnline: Bool?, now: Date
    ) -> WebAnomalyDisplayStatus? {
        guard hasIssue || hasSessionError || bindingDetached || recoveredAt != nil || surfaceState == "unknown" else { return nil }
        // A closed or identity-changed original Chat is a real, scoped fault even
        // when there is no separate Provider error. Never label it recovered
        // merely because the Relay or the Browser Bridge reports online.
        if bindingDetached || (hasSessionError && !hasIssue) { return .uncertain }
        guard machineOnline, agentOnline == true, browserOnline == true,
              let observedAt, now.timeIntervalSince(observedAt) >= 0,
              now.timeIntervalSince(observedAt) <= 120 else { return .uncertain }
        if surfaceState == "degraded" && hasIssue { return .current }
        if surfaceState == "online", let recoveredAt,
           now.timeIntervalSince(recoveredAt) >= 0,
           now.timeIntervalSince(recoveredAt) <= 120 { return .recovered }
        return .uncertain
    }
}

struct DiagnosticsView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var log = DiagnosticsLog.shared
    @State private var copied = false
    @State private var exporting = false
    @State private var exportItem: DiagnosticExportItem?
    @State private var exportError: String?
    @State private var webAnomalyFilter: WebAnomalyDisplayStatus = .all
    @State private var recoverySession: SessionDescriptor?
    @State private var showComputerRecovery = false

    private func anomalyStatus(for sessionId: String) -> WebAnomalyDisplayStatus? {
        WebAnomalyDisplayStatus.classify(
            surfaceState: store.webProviderSurfaceStateBySession[sessionId],
            hasIssue: store.webProviderIssuesBySession[sessionId] != nil,
            hasSessionError: store.errors[sessionId] != nil,
            bindingDetached: store.isWebBindingDetached(sessionId),
            observedAt: store.webProviderSurfaceObservedAtBySession[sessionId],
            recoveredAt: store.webProviderRecoveryObservedAtBySession[sessionId],
            machineOnline: store.machine.state == .online,
            agentOnline: store.desktopAgentConnected,
            browserOnline: store.desktopBrowserConnected,
            now: Date()
        )
    }

    private var visibleWebAnomalySessions: [SessionDescriptor] {
        // A real, same-machine WEB_BINDING_CHANGED(tabClosed) can be persisted
        // before the lazy listSessions catalog has hydrated this original Chat.
        // Diagnostics must not silently hide that exact fault. These rows are
        // display-only; they never register a Chat, authorize Provider reads,
        // adopt a Chrome tab, or mark the old Assistant history complete.
        let loadedSessionIds = Set(store.sessions.map(\.id))
        let detachedWithoutCatalog: [SessionDescriptor] = store.webChatBindingFaultAtBySession.compactMap { entry in
            let sessionId = entry.key
            guard sessionId.hasPrefix("webconv-"),
                  !loadedSessionIds.contains(sessionId),
                  store.isWebBindingDetached(sessionId) else { return nil }
            let existingProjectRow = store.projectConversationsByAlias.values
                .flatMap { $0 }
                .first { $0.localConversationId == sessionId }
            return SessionDescriptor(id: sessionId, instanceId: "web.chatgpt",
                title: existingProjectRow?.displayTitle ?? "ChatGPT Conversation（网页绑定待核验）",
                state: .idle, updatedAt: entry.value)
        }
        return (store.sessions + detachedWithoutCatalog).filter { session in
            guard session.instanceId == "web.chatgpt", let category = anomalyStatus(for: session.id) else { return false }
            return webAnomalyFilter == .all || category == webAnomalyFilter
        }.sorted { $0.orderingDate > $1.orderingDate }
    }




    var body: some View {
        NavigationView {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Label(store.machine.state.rawValue, systemImage: store.machine.state == .online ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    Text(store.connectionPhase.displayName)
                    Spacer()
                }
                .font(.caption)
                .padding()
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Button("电脑网络与代理节点") { showComputerRecovery = true }
                        Text("CLI 故障处理").font(.headline)
                        ForEach(store.sessions.filter { $0.instanceId != "web.chatgpt" && ($0.cliMetadata != nil || store.cliStatus[$0.id] != nil) }.prefix(40)) { session in
                            Button(session.title) { recoverySession = session }
                        }
                        Text("网页运行异常").font(.headline)
                        Picker("异常筛选", selection: $webAnomalyFilter) {
                            ForEach(WebAnomalyDisplayStatus.allCases, id: \.self) { category in
                                Text(category.rawValue).tag(category)
                            }
                        }.pickerStyle(.menu)
                        if visibleWebAnomalySessions.isEmpty {
                            Text("没有符合筛选条件的已加载网页会话；这不代表未加载的会话或电脑网页没有异常。")
                                .font(.caption).foregroundColor(.secondary)
                        }
                        ForEach(visibleWebAnomalySessions) { session in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(session.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                                    Spacer()
                                    Text(anomalyStatus(for: session.id)?.rawValue ?? "待核验")
                                        .font(.caption2).foregroundColor(.secondary)
                                }
                                if store.isWebBindingDetached(session.id) {
                                    Text("代码：\(WebAnomalyDisplayStatus.detachedErrorCode) · 待核验").font(.caption)
                                }
                                if let issue = store.webProviderIssuesBySession[session.id] {
                                    Text("代码：\(issue.code) · \(issue.chineseStateName)").font(.caption)
                                    Text(issue.message).font(.caption).lineLimit(3)
                                }
                                if let otherError = store.errors[session.id],
                                   otherError != store.webProviderIssuesBySession[session.id]?.message {
                                    Text("会话异常：\(otherError)").font(.caption).lineLimit(3)
                                }
                                if let at = store.webProviderSurfaceObservedAtBySession[session.id] {
                                    FixedTimestamp(date: at, prefix: "上次网页状态观测", utc: true)
                                }
                                if let detachedAt = store.webChatBindingFaultAtBySession[session.id] {
                                    FixedTimestamp(date: detachedAt, prefix: "原 Chat 网页绑定异常", utc: true)
                                }
                                if let note = store.webChatRecoveryNotesBySession[session.id] {
                                    Text(note).font(.caption2).foregroundColor(.secondary).lineLimit(3)
                                }
                                HStack(spacing: 16) {
                                    Button("处理此会话") { recoverySession = session }
                                    Button("检测网页状态") { Task { await store.recoverWebChat(session.id, operation: "inspect") } }
                                    Button("重新同步消息") { Task { await store.recoverWebChat(session.id, operation: "resync") } }
                                }.font(.caption).disabled(store.machine.state != .online)
                                Text("只操作这个 Chat；网页身份不明时会拒绝执行，不自动重发消息。")
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.secondary.opacity(0.08))
                            .cornerRadius(8)
                        }
                        Divider()
                        Text("原始诊断日志").font(.headline)
                        Text(log.text)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .padding()
                }
            }
            .navigationTitle("诊断日志")
            .sheet(isPresented: $showComputerRecovery) { ComputerRecoveryView().environmentObject(store) }
            .sheet(item: $recoverySession) { session in ComputerRecoveryView(session: session).environmentObject(store) }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItemGroup(placement: .confirmationAction) {
                    Button(exporting ? "导出中…" : "导出 ZIP") {
                        guard !exporting else { return }
                        exporting = true
                        exportError = nil
                        Task {
                            do {
                                let url = try await store.exportDiagnosticsBundle()
                                exportItem = DiagnosticExportItem(url: url)
                            } catch {
                                exportError = String(describing: error)
                            }
                            exporting = false
                        }
                    }
                    .disabled(exporting)
                    Button("清空") { log.clear() }
                    Button(copied ? "已复制" : "复制") {
                        log.copyToPasteboard()
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    }
                }
            }
            .sheet(item: $exportItem) { item in
                SystemActivitySheet(url: item.url)
            }
            .alert("诊断包导出失败", isPresented: Binding(
                get: { exportError != nil },
                set: { if !$0 { exportError = nil } }
            )) {
                Button("好", role: .cancel) { exportError = nil }
            } message: {
                Text(exportError ?? "未知错误")
            }
        }
    }
}

struct RuntimeView: View {
    @EnvironmentObject var store: WorkspaceStore
    let runtime: RuntimeDescriptor
    var body: some View {
        List {
            ForEach(store.instances.filter { $0.runtimeId == runtime.id }) { instance in
                NavigationLink(destination: InstanceView(runtime: runtime, instance: instance)) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(instance.name).font(.body.weight(.medium))
                        if let subtitle = instance.subtitle, !subtitle.isEmpty {
                            Text(subtitle).font(.caption).foregroundColor(.secondary).lineLimit(2)
                        }
                    }
                    .padding(.vertical, 5)
                }
                .accessibilityIdentifier("runtime-instance-\(instance.id)")
            }
        }
        .remoteAITopBreathingRoom()
        .navigationTitle(runtime.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.refreshRuntime(runtime) }
        .refreshable { await store.refreshRuntime(runtime) }
    }
}

struct InstanceView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    @State private var newSession = false
    @State private var newProject = false
    @State private var projectSearch = ""
    @State private var creatingWebChat = false
    @State private var createdWebSession: SessionDescriptor?
    @State private var openCreatedWebSession = false
    @State private var enteredWebTabSession: SessionDescriptor?
    @State private var enteredWebTabProject: WebProjectDescriptor?
    @State private var openEnteredWebTabSession = false
    @State private var openEnteredWebTabProject = false
    @State private var enteringWebTabId: Int?
    @State private var deleteCandidate: SessionDescriptor?
    @State private var showingDeleteConfirmation = false
    @State private var closingWebTab: OpenWebTab?
    @State private var showingCloseWebTabConfirmation = false
    private var isChatGPTWeb: Bool { runtime.id == "runtime.web" && instance.id == "web.chatgpt" }
    private var isAntigravity: Bool { runtime.id == "runtime.antigravity" }
    private var supportsProjects: Bool { isChatGPTWeb || isAntigravity }
    private func webTabStatus(_ tab: OpenWebTab) -> String {
        if tab.busy { return "Agent 正在生成回复 · 禁止重载与关闭" }
        if let report = store.webTabDiagnosesById[tab.id] {
            switch report.state {
            case "ready": return "网页可操作：已检测到输入框（不代表消息发送成功）"
            case "generating": return "网页正在生成回复"
            case "loading": return "Chrome 正在加载网页，尚未确认完成"
            case "provider-error": return "ChatGPT 网页报告错误"
            case "retry-visible": return "网页出现 Try Again，回复可能加载失败"
            case "not-ready": return "Chrome 已加载，但输入框或主要页面尚未就绪"
            case "unresponsive": return "标签仍存在，但页面脚本未响应"
            case "closed": return "标签已被关闭或不存在"
            case "navigated": return "标签已跳转，不再是原页面"
            default: return "状态未明确：\(report.state)"
            }
        }
        return tab.loading ? "Chrome 加载中，网页健康状态未检测" : "Chrome 标签存在 · 网页健康状态未检测"
    }
    private var visibleProjects: [WebProjectDescriptor] {
        // Cache contains only previously accepted Project snapshots. Render it
        // immediately while the live DOM refresh runs so opening Web never starts with
        // a blank list on a slow account. Legacy/mock rows are purged by WorkspaceStore.
        if isChatGPTWeb {
            return store.webProjects
        }
        if isAntigravity {
            if store.hasLoadedAntigravityProjects { return store.antigravityProjects }
            var map: [String: (count: Int, lastOpened: Date?)] = [:]
            for s in store.sessions where s.instanceId == instance.id {
                if let alias = s.projectAlias, !alias.isEmpty {
                    let current = map[alias] ?? (count: 0, lastOpened: nil)
                    let date = s.orderingDate
                    let maxDate = current.lastOpened.map { max($0, date) } ?? date
                    map[alias] = (count: current.count + 1, lastOpened: maxDate)
                }
            }
            if map["googleac"] == nil {
                map["googleac"] = (count: 0, lastOpened: Date())
            }
            return map.map { (alias, info) in
                WebProjectDescriptor(
                    projectAlias: alias,
                    projectId: alias,
                    displayName: alias,
                    canonicalUrl: "antigravity://project/\(alias)",
                    lastSeenAt: info.lastOpened,
                    lastOpenedAt: info.lastOpened,
                    // active project
                )
            }.sorted { ($0.lastOpenedAt ?? .distantPast) > ($1.lastOpenedAt ?? .distantPast) }
        }
        return []
    }
    private var filteredProjects: [WebProjectDescriptor] {
        let query = projectSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return visibleProjects }
        return visibleProjects.filter { $0.displayName.localizedCaseInsensitiveContains(query) || $0.projectAlias.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if isChatGPTWeb {
                Section {
                    if !store.hasLoadedOpenWebTabs {
                        if store.errors["web.tabs"] != nil {
                            Label("尚未验证 Chrome 标签列表；可在连接恢复后重新读取。", systemImage: "exclamationmark.triangle")
                                .font(.caption).foregroundColor(.secondary)
                        } else {
                            Text("正在读取电脑 Chrome 当前打开的 ChatGPT 标签页…")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    } else if store.openWebTabs.isEmpty {
                        Text("电脑 Chrome 当前没有打开 ChatGPT 标签页。")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    ForEach(store.openWebTabs) { tab in
                        HStack(spacing: 10) {
                            Button {
                                guard enteringWebTabId == nil else { return }
                                enteringWebTabId = tab.id
                                Task {
                                    let destination = await store.enterOpenWebTab(tab)
                                    enteringWebTabId = nil
                                    if let destination {
                                        switch destination {
                                        case .chat(let session):
                                            enteredWebTabSession = session
                                            openEnteredWebTabSession = true
                                        case .project(let project):
                                            enteredWebTabProject = project
                                            openEnteredWebTabProject = true
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: tab.isChat ? "bubble.left.and.bubble.right" : "folder")
                                        .foregroundColor(.secondary)
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 5) {
                                            Text(tab.title).font(.subheadline).lineLimit(2)
                                            Image(systemName: "chevron.right").font(.caption2)
                                        }
                                        Text(tab.busy ? "正在生成 · 不可关闭/刷新" : (tab.loading ? "网页加载中" : (tab.active ? "电脑当前标签页" : "后台标签页")))
                                            .font(.caption2).foregroundColor(.secondary)
                                        Text(webTabStatus(tab))
                                            .font(.caption2).foregroundColor(.secondary)
                                        if tab.executionState == nil || tab.executionState == "Unknown" {
                                            Text("执行状态未核验（Unknown）· 不代表对话为空、已结束或已同步")
                                                .font(.caption2).foregroundColor(.secondary)
                                        } else {
                                            Text("执行：\(tab.executionState ?? "Unknown") · Agent 最近记录")
                                                .font(.caption2).foregroundColor(.secondary)
                                        }
                                        if let value = tab.lastActivityAt, let date = RemoteAIDate.parse(value) {
                                            FixedTimestamp(date: date, prefix: "最后活动")
                                        }
                                        if let value = tab.lastProgressAt, let date = RemoteAIDate.parse(value) {
                                            FixedTimestamp(date: date, prefix: "最近实际进展")
                                        }
                                        if let action = tab.lastProgressSummary {
                                            Text("最近事件：\(action)").font(.caption2).foregroundColor(.secondary)
                                        }
                                        if let diagnosis = store.webTabDiagnosesById[tab.id],
                                           diagnosis.draftPresent == true || diagnosis.pendingUploads == true {
                                            Text("Blocked · 草稿或上传尚未完成，禁止关闭与刷新")
                                                .font(.caption2).foregroundColor(.orange)
                                        }
                                        if let diagnosis = store.webTabDiagnosesById[tab.id] {
                                            if let issue = diagnosis.issueMessage, !issue.isEmpty {
                                                Text("原因：\(issue)").font(.caption2).foregroundColor(.secondary)
                                            }
                                            if let code = diagnosis.issueCode, !code.isEmpty {
                                                Text("错误代码：\(code)").font(.caption2).foregroundColor(.secondary)
                                            }
                                            if let observed = diagnosis.observedAt.flatMap(RemoteAIDate.parse) {
                                                FixedTimestamp(date: observed, prefix: "最后检测")
                                            }
                                        }
                                        if let note = store.webTabActionNotesById[tab.id] {
                                            Text("最近操作：\(note)").font(.caption2).foregroundColor(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 4)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("open-web-tab-\(tab.id)")
                            .disabled(enteringWebTabId != nil || store.machine.state != .online)
                            Menu {
                                Button {
                                    Task { await store.inspectOpenWebTab(tab) }
                                } label: {
                                    Label("检测网页实际状态", systemImage: "stethoscope")
                                }
                                Button {
                                    Task { await store.manageOpenWebTab(tab, operation: "hardReload") }
                                } label: {
                                    Label("强制重载（绕过缓存）", systemImage: "arrow.triangle.2.circlepath")
                                }
                                Button {
                                    Task { await store.manageOpenWebTab(tab, operation: "reopen") }
                                } label: {
                                    Label("重新打开此网页（复用标签）", systemImage: "arrow.up.forward.app")
                                }
                                Button {
                                    Task { await store.manageOpenWebTab(tab, operation: "reload") }
                                } label: {
                                    Label("刷新此标签页", systemImage: "arrow.clockwise")
                                }
                                Button(role: .destructive) {
                                    closingWebTab = tab
                                    showingCloseWebTabConfirmation = true
                                } label: {
                                    Label("关闭此标签页", systemImage: "xmark.circle")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle").font(.title3)
                            }
                            .disabled(tab.busy || store.machine.state != .online || store.managingWebTabIds.contains(tab.id))
                        }
                        .padding(.vertical, 3)
                    }
                    Button {
                        DiagnosticsLog.shared.record("web_tabs_refresh_tapped")
                        Task { await store.refreshOpenWebTabs() }
                    } label: {
                        Label("更新实际打开的标签页列表", systemImage: "arrow.clockwise")
                    }
                    if let checkedAt = store.openWebTabsLastVerifiedAt {
                        FixedTimestamp(date: checkedAt, prefix: "Chrome 标签列表最后成功验证")
                    }
                    ForEach(store.recentWebTabNotices, id: \.self) { notice in
                        Text(notice).font(.caption2).foregroundColor(.secondary)
                    }
                    if let error = store.errors["web.tabs"] {
                        ErrorBanner(text: error) { store.clearError(sessionId: "web.tabs") }
                    }
                } header: {
                    if store.machine.state == .online && !store.openWebTabsInventoryUnverified {
                        Text("已验证打开 Web Chat \(store.openWebTabs.filter { $0.isChat }.count) · 网页标签 \(store.openWebTabs.count)")
                    } else {
                        Text("当前网页数量未知 · 上次记录 Chat \(store.openWebTabs.filter { $0.isChat }.count) · 标签 \(store.openWebTabs.count)")
                    }
                } footer: {
                    Text("仅 Chrome 列表成功读取时显示当前数量；断连或读取失败时保留缓存但标记数量未知。网页健康状态须单独检测。关闭只关闭标签页，不删除历史。")
                }
            }
            if supportsProjects {
                Section {
                    if isChatGPTWeb { Button { newProject = true } label: { Label("新建 ChatGPT Project", systemImage: "folder.badge.plus") } }
                    TextField("搜索 Project", text: $projectSearch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                    if isChatGPTWeb, !store.webProjects.isEmpty,
                       store.webProjectsSnapshotState != .authoritativeLiveDOM {
                        Label("当前显示上次已验证的 Projects，电脑端最新列表尚未确认；这里的项目可能已变更。", systemImage: "clock.arrow.circlepath")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    if filteredProjects.isEmpty {
                        let query = projectSearch.trimmingCharacters(in: .whitespacesAndNewlines)
                        let projectStatus: String = {
                            if isAntigravity {
                                if store.errors["antigravity.projects"] != nil { return "Antigravity Projects 读取失败 — 下拉刷新重试" }
                                if store.hasLoadedAntigravityProjects { return query.isEmpty ? "当前没有找到 Antigravity Projects" : "没有匹配的 Antigravity Project" }
                                return "正在读取 Antigravity Projects…"
                            }
                            if store.errors["web.projects"] != nil { return "Projects 读取失败 — 下拉刷新重试" }
                            if !query.isEmpty, store.hasLoadedWebProjects { return "没有匹配的 ChatGPT Project" }
                            if store.hasLoadedWebProjects { return "当前没有找到 ChatGPT Projects" }
                            return store.machine.state == .online ? "正在读取当前 ChatGPT Projects…" : "离线 — 显示缓存 Projects"
                        }()
                        Text(projectStatus)
                            .font(.caption).foregroundColor(.secondary)
                    }
                    ForEach(filteredProjects) { project in
                        NavigationLink(destination: WebProjectView(runtime: runtime, instance: instance, project: project)) {
                            HStack(spacing: 10) {
                                Image(systemName: "folder.fill").foregroundColor(.accentColor)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(project.displayName).font(.body.weight(.medium))
                                    HStack(spacing: 5) {
                                        Text("Project").font(.caption2.weight(.semibold))
                                        if let date = project.lastOpenedAt ?? project.lastSeenAt { FixedTimestamp(date: date, prefix: "最近访问") }
                                    }
                                }
                            }.padding(.vertical, 4)
                        }
                    }
                } header: {
                    Text(isChatGPTWeb ? "ChatGPT Projects" : "Antigravity Projects")
                } footer: {
                    Text("点进某个 Project 后才加载该 Project 的历史对话；不会启动时遍历全部历史。")
                }
                if let error = store.errors[isAntigravity ? "antigravity.projects" : "web.projects"] {
                    Section { ErrorBanner(text: error) { store.clearError(sessionId: isAntigravity ? "antigravity.projects" : "web.projects") } }
                }
                Section {
                    if isChatGPTWeb { Button {
                        guard !creatingWebChat else { return }
                        creatingWebChat = true
                        Task {
                            let created = await store.createWebConversation()
                            creatingWebChat = false
                            if let created {
                                createdWebSession = created
                                openCreatedWebSession = true
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if creatingWebChat { ProgressView().controlSize(.small) }
                            Label(creatingWebChat ? "正在新建对话…" : "新建普通 ChatGPT 对话", systemImage: "plus.circle.fill")
                        }
                    }
                    .disabled(creatingWebChat || store.machine.state != .online) } else { Button { newSession = true } label: { Label("新建普通 Antigravity 对话", systemImage: "plus.circle.fill") } }
                    ForEach(store.sessions.filter { $0.instanceId == instance.id && $0.projectAlias == nil }.sorted { $0.orderingDate > $1.orderingDate }) { session in
                        NavigationLink(destination: ChatView(runtime: runtime, instance: instance, session: session)) { SessionRow(session: session) }
                            .swipeActions(edge: .leading, allowsFullSwipe: false) {
                                if isChatGPTWeb {
                                    Button("重开网页") {
                                        Task { await store.reopenClosedWebConversation(sessionId: session.id) }
                                    }.tint(.accentColor)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if isAntigravity {
                                    Button("删除", role: .destructive) { deleteCandidate = session; showingDeleteConfirmation = true }
                                }
                            }
                    }
                } header: {
                    Text("Chats")
                } footer: {
                    Text("Projects 固定显示在 Chats 上方。若原网页已关闭，可向右滑动 Chat 行选择‘重开网页’，沿用旧会话，不新建对话。")
                }
            } else if runtime.kind == .codex {
                Section {
                    Button { newSession = true } label: {
                        Label(instance.isManagedCLI ? "新建 CLI 会话" : "新建 CLI Chat", systemImage: "plus.circle.fill")
                    }
                    .accessibilityIdentifier("codex-instance-create")
                    .disabled(instance.isManagedCLI && store.machine.state != .online)
                    if !instance.isManagedCLI {
                        Text("使用已有 Codex CLI 通道；首条消息发送后才建立真实 Thread，不等同于 Desktop 原生新建。")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    TextField("搜索 Projects / Chats", text: $projectSearch)
                        .textInputAutocapitalization(.never).autocorrectionDisabled(true)
                }
                Section {
                    ForEach(CodexDirectoryGroup.make(store.sessions.filter { $0.instanceId == instance.id }).filter {
                        projectSearch.isEmpty || $0.path.localizedCaseInsensitiveContains(projectSearch)
                            || $0.sessions.contains { $0.title.localizedCaseInsensitiveContains(projectSearch) }
                    }) { group in
                        NavigationLink(destination: CodexDirectoryChatsView(runtime: runtime, instance: instance,
                                                                            directoryKey: group.id, path: group.path)) {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(group.path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init) ?? group.path,
                                      systemImage: "folder.fill")
                                Text(group.path).font(.caption).foregroundColor(.secondary).lineLimit(2)
                                Text("\(group.sessions.count) Chats").font(.caption2).foregroundColor(.secondary)
                            }
                        }
                    }
                } header: { Text("Projects · 本地工作目录") } footer: {
                    Text("根据 Codex 记录的真实工作目录分组；这是 RemoteAI 本地分组。仅加载当前实例最近一页，更多历史按需读取。")
                }
                Section("Chats") {
                    ForEach(store.sessions.filter {
                        $0.instanceId == instance.id && $0.codexDirectoryKey == nil
                            && (projectSearch.isEmpty || $0.title.localizedCaseInsensitiveContains(projectSearch))
                    }.sorted { $0.orderingDate > $1.orderingDate }) { session in
                        NavigationLink(destination: ChatView(runtime: runtime, instance: instance, session: session)) { SessionRow(session: session) }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button("归档", role: .destructive) { deleteCandidate = session; showingDeleteConfirmation = true }
                            }
                    }
                }
                if store.codexSessionsMayHaveMore[instance.id] == true {
                    Section {
                        Button("加载更多历史 Chats / 工作目录") {
                            Task { await store.loadMoreCodexSessions(runtime: runtime, instance: instance) }
                        }
                    }
                }
            } else {
                Section {
                    Button { newSession = true } label: {
                        Label("新建会话", systemImage: "plus.circle.fill")
                    }
                }
                Section("历史会话") {
                    ForEach(store.sessions.filter { $0.instanceId == instance.id }.sorted { $0.orderingDate > $1.orderingDate }) { session in
                        NavigationLink(destination: ChatView(runtime: runtime, instance: instance, session: session)) { SessionRow(session: session) }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                if runtime.kind == .codex {
                                    Button("归档", role: .destructive) { deleteCandidate = session; showingDeleteConfirmation = true }
                                }
                            }
                    }
                }
            }
        }
        .remoteAITopBreathingRoom()
        .navigationTitle(instance.name).navigationBarTitleDisplayMode(.inline)
        .background(
            Group {
                if let createdWebSession {
                    NavigationLink(
                        destination: ChatView(runtime: runtime, instance: instance, session: createdWebSession),
                        isActive: $openCreatedWebSession
                    ) { EmptyView() }
                    .hidden()
                }
                if let enteredWebTabSession {
                    NavigationLink(
                        destination: ChatView(runtime: runtime, instance: instance, session: enteredWebTabSession),
                        isActive: $openEnteredWebTabSession
                    ) { EmptyView() }
                    .hidden()
                }
                if let enteredWebTabProject {
                    NavigationLink(
                        destination: WebProjectView(runtime: runtime, instance: instance, project: enteredWebTabProject),
                        isActive: $openEnteredWebTabProject
                    ) { EmptyView() }
                    .hidden()
                }
            }
        )
        .sheet(isPresented: $newSession) {
            if runtime.kind == .codex && instance.isManagedCLI {
                CLICreateView().environmentObject(store)
            } else {
                NewSessionView(runtime: runtime, instance: instance).environmentObject(store)
            }
        }
        .alert(runtime.kind == .codex ? "将此 Codex Chat 归档？" : "删除电脑和手机上的 Antigravity 对话？", isPresented: $showingDeleteConfirmation) {
            Button("取消", role: .cancel) { deleteCandidate = nil }
            Button(runtime.kind == .codex ? "归档对话" : "删除对话", role: .destructive) {
                if let session = deleteCandidate { Task { _ = await store.deleteSession(runtime: runtime, instance: instance, session: session) } }
                deleteCandidate = nil
            }
        } message: {
            Text(runtime.kind == .codex
                ? "将使用 Codex 原生归档接口，使此 Chat 从电脑和手机的活动会话列表移除；可在 Codex 归档中恢复。"
                : "这将请求 Windows 上的 Antigravity 删除原始对话，操作不可撤销。")
        }
        .confirmationDialog("关闭这个 Chrome 标签页？", isPresented: $showingCloseWebTabConfirmation) {
            Button("取消", role: .cancel) { closingWebTab = nil }
            Button("仅关闭标签页", role: .destructive) {
                if let tab = closingWebTab {
                    Task { await store.manageOpenWebTab(tab, operation: "close") }
                }
                closingWebTab = nil
            }
        } message: {
            Text("不会删除 ChatGPT 历史记录或 RemoteAI 会话数据。关闭之前会再次核对实际网页地址，防止误关其他 Chat。")
        }
        .sheet(isPresented: $newProject) { NewWebProjectView().environmentObject(store) }
        .task {
            if isChatGPTWeb {
                // Projects are the primary navigation surface here. Show the last
                // verified Windows/iOS cache first, then let WorkspaceStore schedule
                // the authoritative DOM refresh without blocking initial navigation.
                await store.refreshOpenWebTabs()
                await store.refreshWebProjects(force: false)
                await store.refreshSessions(runtime: runtime, instance: instance)
            } else {
                await store.refreshSessions(runtime: runtime, instance: instance)
                if isAntigravity { await store.refreshAntigravityProjects() }
            }
            // Reconcile desktop-created/archived chats while this catalog is visible.
            // Web discovery is more expensive, so poll its project catalog less often.
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: isChatGPTWeb ? 45_000_000_000 : 15_000_000_000) }
                catch { break }
                guard !Task.isCancelled else { break }
                if scenePhase == .active, store.machine.state == .online {
                    if isChatGPTWeb {
                        await store.refreshOpenWebTabs()
                        await store.refreshWebProjects(force: false)
                    }
                    await store.refreshSessions(runtime: runtime, instance: instance)
                    if isAntigravity { await store.refreshAntigravityProjects() }
                }
            }
        }
        .onChange(of: store.machine.state) { state in
            // When the Web catalog was opened while offline, do not wait for
            // its 45-second periodic refresh to discover that Agent is back.
            guard state == .online, scenePhase == .active, isChatGPTWeb else { return }
            Task { await store.refreshOpenWebTabs() }
        }
        .onChange(of: scenePhase) { phase in
            guard phase == .active, store.machine.state == .online else { return }
            Task {
                if isChatGPTWeb {
                    await store.refreshOpenWebTabs()
                    await store.refreshWebProjects(force: false)
                }
                await store.refreshSessions(runtime: runtime, instance: instance)
                if isAntigravity { await store.refreshAntigravityProjects() }
            }
        }
        .refreshable {
            if isChatGPTWeb {
                await store.refreshOpenWebTabs()
                await store.refreshWebProjects(force: true)
                await store.refreshSessions(runtime: runtime, instance: instance)
            } else {
                await store.refreshSessions(runtime: runtime, instance: instance)
                if isAntigravity { await store.refreshAntigravityProjects() }
            }
        }
    }
}

struct FixedTimestamp: View {
    let date: Date
    var prefix: String = "最后更新"
    var utc: Bool = false
    // Web fault and recovery timestamps are audit evidence; show unambiguous
    // UTC year/month/day + seconds and milliseconds instead of phone local time.
    private var utcTimestamp: String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)!
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
    var body: some View {
        Text(utc ? "\(prefix)（UTC） \(utcTimestamp)" : "\(prefix) \(date.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute()))")
            .font(.caption2)
            .foregroundColor(.secondary)
    }
}

struct CodexDirectoryChatsView: View {
    @EnvironmentObject var store: WorkspaceStore
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let directoryKey: String
    let path: String
    @State private var newSession = false
    @State private var search = ""
    @State private var archiveCandidate: SessionDescriptor?
    @State private var showArchive = false

    private var rows: [SessionDescriptor] {
        store.sessions.filter {
            $0.instanceId == instance.id && $0.codexDirectoryKey == directoryKey
                && (search.isEmpty || $0.title.localizedCaseInsensitiveContains(search))
        }.sorted { $0.orderingDate == $1.orderingDate ? $0.id < $1.id : $0.orderingDate > $1.orderingDate }
    }

    var body: some View {
        List {
            Section {
                Text(path).font(.caption).foregroundColor(.secondary)
                Button { newSession = true } label: {
                    Label(instance.isManagedCLI ? "在此目录新建 CLI 会话" : "在此目录新建 CLI Chat", systemImage: "plus.circle.fill")
                }
                .disabled(store.machine.state != .online)
            } footer: {
                if !instance.isManagedCLI {
                    Text("使用 Codex CLI 建立此工作目录的新 Thread（首条消息发送后持久化）；并非 Desktop 原生 owner-bound 新建。")
                }
            }
            Section("Chats") {
                ForEach(rows) { session in
                    NavigationLink(destination: ChatView(runtime: runtime, instance: instance, session: session)) {
                        SessionRow(session: session)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("归档", role: .destructive) { archiveCandidate = session; showArchive = true }
                    }
                }
            }
            if store.codexSessionsMayHaveMore[instance.id] == true {
                Button("加载更多历史 Chats") {
                    Task { await store.loadMoreCodexSessions(runtime: runtime, instance: instance) }
                }
            }
        }
        .navigationTitle("Chats").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $search, prompt: "搜索 Chat")
        .sheet(isPresented: $newSession) {
            if instance.isManagedCLI {
                CLICreateView(initialProjectPath: path).environmentObject(store)
            } else {
                NewSessionView(runtime: runtime, instance: instance, codexProjectPath: path).environmentObject(store)
            }
        }
        .refreshable { await store.refreshSessions(runtime: runtime, instance: instance) }
        .alert("将此 Codex Chat 归档？", isPresented: $showArchive) {
            Button("取消", role: .cancel) { archiveCandidate = nil }
            Button("归档", role: .destructive) {
                if let session = archiveCandidate {
                    Task { _ = await store.deleteSession(runtime: runtime, instance: instance, session: session) }
                }
                archiveCandidate = nil
            }
        } message: { Text("使用 Codex 原生归档接口；可在 Codex 归档中恢复。") }
    }
}

struct SessionRow: View {
    @EnvironmentObject private var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    let session: SessionDescriptor
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(session.title)
                FixedTimestamp(date: session.updatedAt, prefix: "最后更新")
                FixedTimestamp(date: session.lastActivityAt ?? session.updatedAt, prefix: "最后进行")
                if session.instanceId == "antigravity.desktop" {
                    BackgroundTaskStatusView(
                        snapshot: session.backgroundTaskStatus,
                        receivedAt: session.backgroundTaskStatusReceivedAt,
                        machineOnline: store.machine.state == .online,
                        sceneActive: scenePhase == .active,
                        compact: true
                    )
                }
                if session.instanceId == "antigravity.desktop",
                   session.state == .busy || session.state == .waiting,
                   let progress = session.lastProgressStatus, !progress.isEmpty {
                    Text("对话进度：\(progress)").font(.caption2).foregroundColor(.secondary).lineLimit(2)
                }
            }
            Spacer()
            Text(session.instanceId == "antigravity.desktop" && (session.state == .busy || session.state == .waiting)
                ? "对话处理中" : session.state.rawValue)
                .font(.caption)
                .foregroundColor(session.state == .error ? .red : .secondary)
        }
    }
}

private struct BackgroundTaskStatusView: View {
    let snapshot: BackgroundTaskStatusSnapshot?
    let receivedAt: Date?
    let machineOnline: Bool
    let sceneActive: Bool
    var compact = false

    private var isCurrent: Bool {
        guard let snapshot, let receivedAt, snapshot.state == .available, machineOnline, sceneActive else { return false }
        let age = Date().timeIntervalSince(receivedAt)
        return age >= -60 && age <= 45
    }

    private var prioritizedTasks: [BackgroundTaskDescriptor] {
        (snapshot?.tasks ?? []).enumerated().sorted { left, right in
            let leftRank = Self.rank(left.element.status)
            let rightRank = Self.rank(right.element.status)
            return leftRank == rightRank ? left.offset < right.offset : leftRank < rightRank
        }.map { $0.element }
    }

    private var summary: String {
        guard let snapshot else { return "状态未知 · 待同步" }
        guard snapshot.state == .available else { return "状态未知 · 待核对" }
        let running = snapshot.tasks.filter { $0.status == .running }.count
        if running > 0 { return "运行中 · \(running) 项" }
        let waiting = snapshot.tasks.filter { $0.status == .waiting || $0.status == .queued }.count
        if waiting > 0 { return "等待中 · \(waiting) 项" }
        if snapshot.tasks.contains(where: { $0.status == .unknown }) { return "状态未知" }
        return "当前无运行任务"
    }

    private var displayedSummary: String {
        guard !isCurrent, snapshot != nil else { return summary }
        return "最后记录：\(summary) · 待核对"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 2 : 5) {
            Text("后台任务：\(displayedSummary)")
                .font(compact ? .caption2 : .caption.weight(.medium))
                .foregroundColor(isCurrent && snapshot?.tasks.contains(where: { $0.status == .running }) == true ? .green : .secondary)
                .lineLimit(2)

            if let snapshot, !compact {
                if isCurrent, let receivedAt {
                    Text("状态已核对 · \(receivedAt.formatted(date: .omitted, time: .standard))")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else if let receivedAt {
                    Text("最后同步 \(receivedAt.formatted(date: .omitted, time: .standard))；连接恢复并刷新后核对")
                        .font(.caption2)
                        .foregroundColor(.orange)
                } else {
                    Text("等待同步；刷新后核对任务状态")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                ForEach(Array(prioritizedTasks.prefix(3))) { task in
                    HStack(alignment: .top, spacing: 6) {
                        Text(task.title.isEmpty ? task.id : task.title)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Text(Self.label(for: task.status))
                            .foregroundColor(task.status == .running && isCurrent ? .green : .secondary)
                    }
                    .font(.caption2)
                    if let progress = task.progress?.trimmingCharacters(in: .whitespacesAndNewlines), !progress.isEmpty {
                        Text(progress)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
            } else if compact,
                      let progress = prioritizedTasks.first(where: { $0.status == .running })?.progress,
                      !progress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(progress)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private static func rank(_ status: BackgroundTaskState) -> Int {
        switch status {
        case .running: return 0
        case .waiting: return 1
        case .queued: return 2
        case .unknown: return 3
        case .completed, .canceled, .failed: return 4
        }
    }

    private static func label(for status: BackgroundTaskState) -> String {
        switch status {
        case .running: return "运行中"
        case .waiting: return "等待中"
        case .queued: return "排队中"
        case .completed: return "已结束"
        case .canceled: return "已取消"
        case .failed: return "失败"
        case .unknown: return "未知"
        }
    }
}

struct WebProjectView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let project: WebProjectDescriptor
    @State private var loadingMore = false
    @State private var creatingChat = false
    @State private var createdSession: SessionDescriptor?
    @State private var openCreatedSession = false
    @State private var newAntigravitySession = false
    @State private var deleteCandidate: SessionDescriptor?
    @State private var showingDeleteConfirmation = false

    private var isAntigravity: Bool { runtime.kind == .antigravity }
    private var rows: [WebConversationDescriptor] { store.displayedProjectConversations(projectAlias: project.projectAlias) }
    private var antigravitySessions: [SessionDescriptor] {
        store.sessions.filter { session in
            guard session.instanceId == instance.id else { return false }
            let alias = session.projectAlias ?? ""
            return alias.caseInsensitiveCompare(project.projectAlias) == .orderedSame
                || (project.projectAlias.caseInsensitiveCompare("googleac") == .orderedSame && alias.isEmpty)
        }.sorted { $0.orderingDate > $1.orderingDate }
    }

    private func refreshProjectContext(force: Bool) async {
        // Session status comes from the Windows Agent and does not require opening or
        // navigating a browser tab. Refresh it first so a desktop-only Busy/Waiting Chat
        // becomes visible even when its Project sidebar row has not mounted yet.
        await store.refreshSessions(runtime: runtime, instance: instance)
        // Antigravity chats are native Agent sessions, not ChatGPT browser conversations.
        // Never fetch them through the Web-only project cache/transport path.
        if !isAntigravity {
            await store.loadProjectConversations(projectAlias: project.projectAlias, force: force)
        }
    }

    var body: some View {
        List {
            Section {
                if isAntigravity {
                    Button { newAntigravitySession = true } label: {
                        Label("在此 Project 新建对话", systemImage: "plus.circle.fill")
                    }.disabled(store.machine.state != .online)
                } else {
                    Button {
                        guard !creatingChat else { return }
                        creatingChat = true
                        Task {
                            let created = await store.createWebConversation(projectAlias: project.projectAlias)
                            creatingChat = false
                            if let created {
                                createdSession = created
                                openCreatedSession = true
                            }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if creatingChat { ProgressView().controlSize(.small) }
                            Label(creatingChat ? "正在新建对话…" : "在此 Project 新建对话", systemImage: "plus.circle.fill")
                        }
                    }
                    .disabled(creatingChat || store.machine.state != .online)
                }
            }
            Section("最近对话") {
                if isAntigravity {
                    ForEach(antigravitySessions) { session in
                        NavigationLink(destination: ChatView(runtime: runtime, instance: instance, session: session)) {
                            SessionRow(session: session)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("删除", role: .destructive) { deleteCandidate = session; showingDeleteConfirmation = true }
                        }
                    }
                } else {
                if store.projectConversationLoadingByAlias[project.projectAlias] == true {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text(rows.isEmpty ? "正在加载这个 Project 的最新对话…" : "正在后台刷新，当前列表仍可使用…")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                if !rows.isEmpty,
                   store.projectConversationSnapshotStateByAlias[project.projectAlias] != .authoritativeLiveDOM {
                    Label("当前使用上次已验证的 Chats；电脑端最新列表还未确认，新建、删除和排序可能暂时不同步。", systemImage: "clock.arrow.circlepath")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                ForEach(rows) { conversation in
                    let resolvedSession = store.sessions.first(where: { $0.id == conversation.localConversationId }) ?? conversation.session
                    NavigationLink(destination: ChatView(runtime: runtime, instance: instance, session: resolvedSession)) {
                        SessionRow(session: resolvedSession)
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button("重开网页") {
                            Task { await store.reopenClosedWebConversation(sessionId: resolvedSession.id) }
                        }.tint(.accentColor)
                    }
                }
                if store.projectHasMoreByAlias[project.projectAlias] == true {
                    Button(loadingMore ? "加载中…" : "加载更多") {
                        guard !loadingMore else { return }
                        loadingMore = true
                        Task { await store.loadMoreProjectConversations(projectAlias: project.projectAlias); loadingMore = false }
                    }.disabled(loadingMore)
                }
                }
            }
            if !isAntigravity, let error = store.errors["web.project.\(project.projectAlias)"] { Section { ErrorBanner(text: error) { store.clearError(sessionId: "web.project.\(project.projectAlias)") } } }
        }
        .remoteAITopBreathingRoom()
        .sheet(isPresented: $newAntigravitySession) {
            NewSessionView(runtime: runtime, instance: instance, projectAlias: project.projectAlias).environmentObject(store)
        }
        .alert("删除电脑和手机上的 Antigravity 对话？", isPresented: $showingDeleteConfirmation) {
            Button("取消", role: .cancel) { deleteCandidate = nil }
            Button("删除对话", role: .destructive) {
                if let session = deleteCandidate { Task { _ = await store.deleteSession(runtime: runtime, instance: instance, session: session) } }
                deleteCandidate = nil
            }
        } message: { Text("这将请求 Windows 上的 Antigravity 删除原始对话，操作不可撤销。") }
        .navigationTitle(project.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .background(
            Group {
                if let createdSession {
                    NavigationLink(
                        destination: ChatView(runtime: runtime, instance: instance, session: createdSession),
                        isActive: $openCreatedSession
                    ) { EmptyView() }
                    .hidden()
                }
            }
        )
        .task {
            // An automatic Project open should reuse the verified catalog and
            // existing Web tab; only an explicit pull-to-refresh forces a DOM scan.
            await refreshProjectContext(force: false)
            // Session status is cheap and can change while the user stays on this
            // screen. Project membership is separate: without a periodic catalog
            // read, desktop-created/deleted chats never appear until a manual pull.
            // Read the Project catalog only every sixth status tick (30 seconds),
            // and only while foregrounded. Keep the store's snapshot protections:
            // partial/failed DOM reads must never erase verified conversations.
            var statusTicks = 0
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    break
                }
                guard !Task.isCancelled else { break }
                if scenePhase == .active && store.machine.state == .online {
                    await store.refreshSessions(runtime: runtime, instance: instance)
                    if !isAntigravity {
                        statusTicks += 1
                        if statusTicks >= 6 {
                            statusTicks = 0
                            await store.loadProjectConversations(projectAlias: project.projectAlias, force: false)
                        }
                    }
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            guard phase == .active, store.machine.state == .online else { return }
            Task { await refreshProjectContext(force: false) }
        }
        .onChange(of: store.machine.state) { state in
            guard state == .online else { return }
            Task { await refreshProjectContext(force: false) }
        }
        .refreshable { await refreshProjectContext(force: true) }
    }
}

// iOS 15-compatible fallback for long virtualized transcripts. ScrollViewReader
// can report an offscreen lazy target without physically moving UIKit's viewport.
private struct ScrollTailUIKitBridge: UIViewRepresentable {
    let requestID: Int
    let enabled: Bool

    final class Coordinator {
        var lastRequestID = 0
        var enabled = false
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        coordinator.enabled = enabled
        guard requestID > 0, requestID != coordinator.lastRequestID else { return }
        coordinator.lastRequestID = requestID
        DispatchQueue.main.async { [weak view, weak coordinator] in
            guard coordinator?.enabled == true, let view else { return }
            var ancestor = view.superview
            while let candidate = ancestor {
                if let scroll = candidate as? UIScrollView {
                    scroll.layoutIfNeeded()
                    let before = scroll.contentOffset.y
                    let inset = scroll.adjustedContentInset
                    let target = max(-inset.top,
                                     scroll.contentSize.height - scroll.bounds.height + inset.bottom)
                    guard scroll.bounds.height > 0, target.isFinite else { return }
                    scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: target), animated: false)
                    #if DEBUG
                    if ProcessInfo.processInfo.environment["REMOTEAI_UI_STRESS_DIRECT"] == "1" {
                        DiagnosticsLog.shared.record("ui_native_tail_offset", fields: [
                            "found": "true",
                            "request": String(requestID),
                            "before": String(format: "%.1f", before),
                            "target": String(format: "%.1f", target),
                            "after": String(format: "%.1f", scroll.contentOffset.y),
                            "contentHeight": String(format: "%.1f", scroll.contentSize.height),
                        ])
                    }
                    #endif
                    return
                }
                ancestor = candidate.superview
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["REMOTEAI_UI_STRESS_DIRECT"] == "1" {
                DiagnosticsLog.shared.record("ui_native_tail_offset", fields: [
                    "found": "false", "request": String(requestID),
                ])
            }
            #endif
        }
    }
}

struct ChatView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let session: SessionDescriptor
    // The composer alone observes keystrokes. ChatView keeps the reference but
    // does not invalidate the history/scroll tree for every text edit.
    @State private var draft = ComposerDraft()
    private var input: String {
        get { draft.text }
        nonmutating set { draft.text = newValue }
    }
    @State private var loadingOlder = false
    @State private var pendingAttachments: [PendingAttachment] = []
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var attachmentError: String?
    @State private var showingWebReloadConfirmation = false
    @State private var showingComputerRecovery = false
    @State private var sending = false
    @State private var sendTask: Task<Void, Never>?
    @State private var composerCommandId: UUID?
    @State private var selectedModel = ""
    @State private var selectedReasoningEffort = ""
    @State private var isAtBottom = true
    @State private var didInitialScrollToBottom = false
    @State private var userBrowsingHistory = false
    @State private var composerEditing = false
    // Presentation-only sliding window; all canonical/history/cache rows stay intact.
    // Large transcripts may contain thousands of oversized Markdown previews.
    @State private var presentedMessageLimit = 32
    @State private var suppressStreamingTailFollowAfterReturn = false
    @State private var tailScrollRequestID = 0
    @StateObject private var speechInput = SpeechInputController()
    @State private var textSelectionRequest: TextSelectionRequest?
    @FocusState private var focused: Bool

    // A historical delta can capture an empty presentation snapshot before
    // the visible Chat's persisted User/Assistant turns are hydrated. Never
    // let that empty snapshot hide real locally cached conversation history.
    static func visibleHistoryMessages(canonical: [ChatMessage], deltaSnapshot: [ChatMessage]?) -> [ChatMessage] {
        guard let deltaSnapshot else { return canonical }
        // A partly hydrated replay snapshot can already contain one real turn
        // while omitting older persisted User/Assistant turns.  Preserve all
        // durable transcript rows instead of allowing this partial snapshot
        // to hide the rest until unrelated delta pages finish.
        let snapshotTurnIDs = Set(deltaSnapshot.compactMap { message -> String? in
            (message.role == .user || message.role == .assistant) ? message.id : nil
        })
        let cacheHasMissingTurns = canonical.contains { message in
            (message.role == .user || message.role == .assistant)
                && !snapshotTurnIDs.contains(message.id)
        }
        if cacheHasMissingTurns { return canonical }
        // An ID-complete replay may still contain an empty or truncated body.
        // The durable User/Assistant text is never replaced by this sparse
        // presentation-only snapshot, even if the message IDs already match.
        let snapshotByID = deltaSnapshot.reduce(into: [String: ChatMessage]()) { result, message in
            result[message.id] = message
        }
        let snapshotHasDegradedBodies = canonical.contains { message in
            guard message.role == .user || message.role == .assistant,
                  let snapshot = snapshotByID[message.id] else { return false }
            let durableText = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let snapshotText = snapshot.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return !durableText.isEmpty && (snapshotText.isEmpty
                || (snapshotText.count < durableText.count && !snapshotText.contains(durableText)))
        }
        if snapshotHasDegradedBodies { return canonical }
        return deltaSnapshot
    }
    // Tool status rows such as ChatGPT Web Running are not historical User/Assistant
    // body text. An empty-session warning must remain visible beside those rows,
    // including after a sparse delta replay, without suppressing a real stream.
    static func hasDisplayableWebTranscriptBody(_ messages: [ChatMessage], hasActiveAssistantStream: Bool = false) -> Bool {
        messages.contains { message in
            guard message.role == .user || message.role == .assistant else { return false }
            if message.role == .assistant && message.toolStatus == "Streaming" && hasActiveAssistantStream {
                return true
            }
            return !message.displayText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !message.resolvedAttachments.isEmpty
        }
    }
    var messages: [ChatMessage] {
        Self.visibleHistoryMessages(
            canonical: store.messagesBySession[session.id, default: []],
            deltaSnapshot: store.deltaRecoveryDisplayMessagesBySession?[session.id]
        )
    }
    // Render only the latest bounded window; older persisted turns remain
    // reachable by scrolling to the top and expanding local pages before
    // requesting any additional Provider history.
    private var presentedMessages: [ChatMessage] {
        let canonical = messages
        return Array(canonical.suffix(max(1, presentedMessageLimit)))
    }
    private var supportsModelSelection: Bool { runtime.kind == .codex || runtime.kind == .antigravity }
    private var modelOptions: [CodexModelOption] { instance.modelCatalog?.models ?? [] }
    private var selectedReasoningLevels: [String] {
        modelOptions.first(where: { $0.id == selectedModel })?.supportedReasoningLevels ?? []
    }
    private var currentSession: SessionDescriptor {
        store.sessions.first(where: { $0.id == session.id }) ?? session
    }
    private var currentSessionState: SessionState { currentSession.state }
    private var currentWebProviderIssue: RemoteProviderSurfaceIssue? {
        runtime.kind == .web ? store.webProviderIssuesBySession[session.id] : nil
    }
    private var currentWebProviderSurfaceState: String? {
        runtime.kind == .web ? store.webProviderSurfaceStateBySession[session.id] : nil
    }
    private var anomalyStatusForCurrentWebChat: WebAnomalyDisplayStatus? {
        guard runtime.kind == .web else { return nil }
        return WebAnomalyDisplayStatus.classify(
            surfaceState: currentWebProviderSurfaceState,
            hasIssue: currentWebProviderIssue != nil,
            hasSessionError: store.errors[session.id] != nil,
            bindingDetached: store.isWebBindingDetached(session.id),
            observedAt: store.webProviderSurfaceObservedAtBySession[session.id],
            recoveredAt: store.webProviderRecoveryObservedAtBySession[session.id],
            machineOnline: store.machine.state == .online,
            agentOnline: store.desktopAgentConnected,
            browserOnline: store.desktopBrowserConnected,
            now: Date()
        )
    }
    private var generationStatusText: String {
        if store.stopRequestsPending.contains(session.id) {
            return "正在请求停止 · 等待电脑端执行确认…"
        }
        return store.liveRunStatusBySession[session.id]
            ?? currentSession.lastProgressStatus
            ?? (runtime.kind == .web ? "电脑端 ChatGPT 正在处理…" : "电脑端任务正在处理…")
    }
    private var generationProgressAt: Date? {
        currentSession.lastProgressAt ?? currentSession.lastActivityAt
    }
    private var relevantSystemNotice: String? {
        guard let notice = store.recentSystemNotice else { return nil }
        // A browser-specific diagnostic must not appear inside Codex or Antigravity Chats.
        if runtime.kind != .web && (notice.contains("ChatGPT") || notice.contains("Browser Bridge")) {
            return nil
        }
        return notice
    }
    private var isGenerating: Bool {
        if currentSessionState == .error { return false }
        return currentSessionState == .busy
            || currentSessionState == .waiting
            || store.liveRunStatusBySession[session.id] != nil
    }
    var body: some View {
        VStack(spacing: 0) {
            if store.shouldDisplayConnectionBanner {
                StatusBanner(
                    text: store.errors["connection"] ?? store.connectionPhase.displayName,
                    systemImage: "wifi.exclamationmark"
                )
            }
            if let syncError = store.errors["sync"] {
                StatusBanner(text: "同步异常：\(syncError)", systemImage: "arrow.triangle.2.circlepath")
            }
            if let notice = relevantSystemNotice {
                StatusBanner(
                    text: notice,
                    systemImage: "desktopcomputer.and.arrow.down",
                    dismiss: { store.clearRecentSystemNotice() }
                )
            }
            if let issue = currentWebProviderIssue {
                WebProviderSurfaceIssueBanner(
                    issue: issue,
                    surfaceState: anomalyStatusForCurrentWebChat == .current ? "degraded" : "unknown",
                    surfaceObservedAt: store.webProviderSurfaceObservedAtBySession[session.id],
                    sessionState: currentSessionState
                )
            } else if runtime.kind == .web, currentWebProviderSurfaceState == "unknown" {
                WebProviderSurfaceUnknownBanner(
                    observedAt: store.webProviderSurfaceObservedAtBySession[session.id],
                    sessionState: currentSessionState
                )
            } else if runtime.kind == .web,
                      !store.isWebBindingDetached(session.id),
                      let recoveredAt = store.webProviderRecoveryObservedAtBySession[session.id] {
                WebProviderSurfaceRecoveryBanner(observedAt: recoveredAt, sessionState: currentSessionState)
            }
            if runtime.kind == .web, store.isWebBindingDetached(session.id) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("代码：\(WebAnomalyDisplayStatus.detachedErrorCode) · 待核验")
                        .font(.caption.weight(.semibold))
                    if let detachedAt = store.webChatBindingFaultAtBySession[session.id] {
                        FixedTimestamp(date: detachedAt, prefix: "原 Chat 网页绑定异常", utc: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
            }
            if runtime.kind == .web, let recovery = store.webChatRecoveryNotesBySession[session.id] {
                Text(recovery)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
            }
            if let error = store.errors[session.id], error != currentWebProviderIssue?.message {
                VStack(alignment: .leading, spacing: 4) {
                    ErrorBanner(text: error) { store.clearError(sessionId: session.id) }
                    if runtime.kind == .web,
                       let observed = store.webChatRecoveryFailureObservedBySession[session.id],
                       observed.message == error {
                        // Phone-side observation time, not fabricated original Windows fault time.
                        FixedTimestamp(date: observed.observedAt,
                            prefix: "手机确认此次恢复失败", utc: true)
                            .padding(.horizontal, 10)
                    }
                }
            }
            if let attachmentError { ErrorBanner(text: attachmentError) { self.attachmentError = nil } }
            if let voiceError = speechInput.errorMessage { ErrorBanner(text: voiceError) { speechInput.dismissError() } }
            ScrollViewReader { proxy in
                ZStack(alignment: .bottomTrailing) {
                    ScrollView {
                        // The non-lazy content footer is always a mounted ScrollViewReader
                        // target. Virtualized 30K/50K cells can fail to resolve a distant
                        // offscreen row ID even when the canonical final was committed.
                        VStack(spacing: 0) {
                            // Always mounted at the top of ScrollView content so
                            // native scroll can resolve its owning UIScrollView.
                            ScrollTailUIKitBridge(
                                requestID: tailScrollRequestID,
                                enabled: !userBrowsingHistory && !loadingOlder && !focused
                            )
                            .frame(height: 1)
                            .accessibilityHidden(true)
                        // The active 32-message presentation window is deliberately
                        // mounted eagerly: SwiftUI's LazyVStack may synthesize a content
                        // height that ends near the first visible historic row after a
                        // 50K stream changes geometry. That invalidates even the native
                        // footer scroll target. This does not change persisted history.
                        VStack(spacing: 12) {
                            Color.clear.frame(height: 1).id("top").onAppear {
                                guard didInitialScrollToBottom, userBrowsingHistory,
                                      !loadingOlder, let anchor = presentedMessages.first?.id else { return }
                                let loadedCount = messages.count
                                if loadedCount > presentedMessageLimit {
                                    // Show another LOCAL window first. No cache mutation, no
                                    // extra Provider request and no cross-Chat scope widening.
                                    loadingOlder = true
                                    presentedMessageLimit = min(loadedCount, presentedMessageLimit + 32)
                                    DispatchQueue.main.async {
                                        proxy.scrollTo(anchor, anchor: .top)
                                        loadingOlder = false
                                    }
                                } else if store.hasMoreBySession[session.id] != false {
                                    loadingOlder = true
                                    Task {
                                        await store.loadOlder(session.id)
                                        await MainActor.run {
                                            proxy.scrollTo(anchor, anchor: .top)
                                            loadingOlder = false
                                        }
                                    }
                                }
                            }
                            if loadingOlder { ProgressView().padding(.vertical, 6) }
                            if runtime.kind == .web && !Self.hasDisplayableWebTranscriptBody(
                                messages, hasActiveAssistantStream: store.assistantStreams[session.id] != nil
                            ) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Label("历史正文尚未就绪", systemImage: "clock.arrow.circlepath")
                                        .font(.subheadline.weight(.semibold))
                                    Text("此 Chat 当前没有可显示的已缓存消息，或还未完成来源核验。这不代表原网页对话为空，也不会删除历史。")
                                        .font(.caption).foregroundColor(.secondary)
                                    HStack(spacing: 12) {
                                        Button("检测网页状态") {
                                            Task { await store.recoverWebChat(session.id, operation: "inspect") }
                                        }
                                        Button("重新同步消息") {
                                            Task { await store.recoverWebChat(session.id, operation: "resync") }
                                        }
                                    }
                                    .font(.caption)
                                    .disabled(store.machine.state != .online)
                                    Text("只检查当前 Chat；网页身份不明时会拒绝操作，不自动重发未知结果的消息。")
                                        .font(.caption2).foregroundColor(.secondary)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.secondary.opacity(0.08))
                                .cornerRadius(8)
                                .accessibilityIdentifier("web-history-not-ready")
                            }
                            ForEach(presentedMessages) { message in
                                let commandState = UUID(uuidString: message.id).flatMap { store.commandStates[$0] }
                                // Definite failures restore the composer and use a new operation.
                                // Only unknown delivery is replayed with the original command ID.
                                let retryable = commandState == .unknown && UUID(uuidString: message.id) != nil
                                if message.toolStatus == "Streaming", let stream = store.assistantStreams[message.sessionId] {
                                    AssistantStreamRow(stream: stream, message: message, isComposerFocused: focused || composerEditing, followTail: {
                                        // Continuous live-stream scrollTo while the composer owns keyboard
                                        // focus fights UIKit text entry and can monopolize the main run loop.
                                        // A composing user already controls the viewport; resume normal
                                        // tail-follow when focus leaves without affecting any stream data.
                                        guard !userBrowsingHistory, !focused, !suppressStreamingTailFollowAfterReturn else { return }
                                        proxy.scrollTo("stable-scroll-tail", anchor: .bottom)
                                    }, onSelectText: { text, monospaced in
                                        textSelectionRequest = TextSelectionRequest(text: text, monospaced: monospaced)
                                    }).id(message.id)
                                } else {
                                    MessageRow(message: message, commandState: commandState, retry: retryable ? { Task { await store.retry(message: message, runtimeId: runtime.id, instanceId: instance.id, model: supportsModelSelection ? selectedModel : "") } } : nil, retryContextKey: selectedModel, onSelectText: { text, monospaced in
                                        textSelectionRequest = TextSelectionRequest(text: text, monospaced: monospaced)
                                    }).equatable().id(message.id)
                                }
                            }
                            Color.clear
                                .frame(height: 1)
                                .id("bottom")
                                .onAppear {
                                    // LazyVStack may recycle/retain the bottom sentinel while a
                                    // streaming row is changing height. Never let that lifecycle
                                    // event cancel an explicit user intent to browse older history;
                                    // otherwise tail-following can re-enable between two drag events
                                    // and the "回到最新消息" affordance disappears intermittently.
                                    guard !userBrowsingHistory else {
                                        isAtBottom = false
                                        return
                                    }
                                    isAtBottom = true
                                }
                                .onDisappear { isAtBottom = false }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        Color.clear.frame(height: 1).id("stable-scroll-tail")
                        }
                    }
                    .background(Color(.systemGroupedBackground))
                    .simultaneousGesture(
                        TapGesture().onEnded {
                            focused = false
                            composerEditing = false
                            store.assistantStreams[session.id]?.finishComposerInput()
                        }
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 8)
                            .onChanged { value in
                                // A downward finger drag moves the transcript toward older
                                // messages. Mark that intent immediately instead of relying
                                // only on LazyVStack bottom-sentinel disappearance, which may
                                // be delayed while the sentinel remains retained offscreen.
                                // A deliberate vertical swipe owns history browsing in either direction.
                                // Do not let live tool events or streaming updates steal scroll position.
                                if abs(value.translation.height) > 8 {
                                    focused = false
                                    userBrowsingHistory = true
                                    isAtBottom = false
                                }
                            }
                    )
                    .onAppear {
                        guard !didInitialScrollToBottom, let latestID = messages.last?.id else { return }
                        DispatchQueue.main.async {
                            // Use the non-lazy footer so a long virtualized transcript cannot
                            // leave scrollTo targeted at a recycled/offscreen lazy row.
                            proxy.scrollTo("stable-scroll-tail", anchor: .bottom)
                            tailScrollRequestID &+= 1
                            didInitialScrollToBottom = true
                        }
                    }
                    .onChange(of: messages.last?.id) { latestID in
                        // A canonical final replaces the transient streaming row with a
                        // different durable ID. Anchor the mounted content footer.
                        suppressStreamingTailFollowAfterReturn = false
                        guard !loadingOlder, let latestID else { return }
                        if !didInitialScrollToBottom {
                            DispatchQueue.main.async {
                                proxy.scrollTo("stable-scroll-tail", anchor: .bottom)
                                tailScrollRequestID &+= 1
                                didInitialScrollToBottom = true
                            }
                        } else if !userBrowsingHistory {
                            userBrowsingHistory = false
                            // A nonanimated scroll avoids fighting the final row's
                            // LazyVStack height change and full text collapse.
                            DispatchQueue.main.async {
                                guard !userBrowsingHistory, !loadingOlder else { return }
                                proxy.scrollTo("stable-scroll-tail", anchor: .bottom)
                                tailScrollRequestID &+= 1
                            }
                        }
                    }
                    .onChange(of: store.assistantStreams[session.id] != nil) { streamActive in
                        // The canonical final swaps a very tall live streaming row for
                        // a collapsed durable row. LazyVStack can keep geometry from the
                        // old row for one more layout pass, so an immediate scrollTo alone
                        // may leave the user stranded in old history.
                        #if DEBUG
                        if ProcessInfo.processInfo.environment["REMOTEAI_UI_STRESS_DIRECT"] == "1" {
                            DiagnosticsLog.shared.record("ui_stream_terminal_anchor_gate", fields: [
                                "streamActive": String(streamActive),
                                "didInitialScroll": String(didInitialScrollToBottom),
                                "browsingHistory": String(userBrowsingHistory),
                                "composerFocused": String(focused),
                                "loadingOlder": String(loadingOlder),
                                "latestIsFinal": String(messages.last?.id.hasPrefix("stress-final-") == true),
                            ])
                        }
                        #endif
                        guard !streamActive, didInitialScrollToBottom,
                              !userBrowsingHistory, !focused, !loadingOlder else { return }
                        DispatchQueue.main.async {
                            guard !userBrowsingHistory, !focused, !loadingOlder,
                                  !messages.isEmpty else { return }
                            proxy.scrollTo("stable-scroll-tail", anchor: .bottom)
                            tailScrollRequestID &+= 1
                        }
                        // One bounded post-layout correction, not a repeating scroll
                        // timer. A new manual history drag or keyboard focus cancels it.
                        // Re-anchor the mounted footer after final row reconciliation.
                        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(400)) {
                            guard !userBrowsingHistory, !focused, !loadingOlder,
                                  let latestID = messages.last?.id else { return }
                            proxy.scrollTo("stable-scroll-tail", anchor: .bottom)
                            tailScrollRequestID &+= 1
                            #if DEBUG
                            if ProcessInfo.processInfo.environment["REMOTEAI_UI_STRESS_DIRECT"] == "1" {
                                DiagnosticsLog.shared.record("ui_stream_terminal_anchor_postlayout", fields: [
                                    "latestIsFinal": String(latestID.hasPrefix("stress-final-")),
                                    "browsingHistory": String(userBrowsingHistory),
                                ])
                            }
                            #endif
                        }
                    }
                    .onChange(of: session.id) { _ in
                        suppressStreamingTailFollowAfterReturn = false
                        didInitialScrollToBottom = false
                        userBrowsingHistory = false
                        presentedMessageLimit = 32
                        isAtBottom = true
                    }

                    if didInitialScrollToBottom, !isAtBottom, !messages.isEmpty {
                        Button {
                            userBrowsingHistory = false
                            if store.assistantStreams[session.id] != nil {
                                // After this one explicit return, never let 250ms tail-follow
                                // tasks continuously restart ScrollViewReader layout while
                                // the 30K/50K live row is still growing. The stream stays live.
                                suppressStreamingTailFollowAfterReturn = true
                                // A still-growing long stream can keep SwiftUI's animated
                                // scroll layout busy and block keyboard/accessibility work.
                                // Make the user's explicit return a single nonanimated jump.
                                if !messages.isEmpty {
                                    proxy.scrollTo("stable-scroll-tail", anchor: .bottom)
                                    tailScrollRequestID &+= 1
                                }
                            } else {
                                if !messages.isEmpty {
                                    proxy.scrollTo("stable-scroll-tail", anchor: .bottom)
                                    tailScrollRequestID &+= 1
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.subheadline.weight(.semibold))
                                .frame(width: 36, height: 36)
                                .background(.ultraThinMaterial, in: Circle())
                                .shadow(radius: 2, y: 1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("回到最新消息")
                        .padding(.trailing, 16)
                        .padding(.bottom, 12)
                    }
                }
            }
        }
        .remoteAITopBreathingRoom()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { VStack(spacing: 1) { Text(instance.name).font(.subheadline.weight(.semibold)); Text(session.title).font(.caption2).foregroundColor(.secondary); Text(store.machine.state.rawValue).font(.caption2).foregroundColor(store.machine.state == .online ? .green : .secondary) } }
            ToolbarItem(placement: .navigationBarTrailing) { if store.machine.state == .online && isGenerating { Button("Stop") { Task { await store.stop(runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id) } }.font(.caption).disabled(store.stopRequestsPending.contains(session.id)) } }
            ToolbarItem(placement: .navigationBarTrailing) {
                if runtime.kind == .web {
                    Menu {
                        Button("重新同步消息") { Task { await store.recoverWebChat(session.id, operation: "resync") } }
                        Button("检测网页运行状态") { Task { await store.recoverWebChat(session.id, operation: "inspect") } }
                        Button("电脑网络与故障处理") { showingComputerRecovery = true }
                        Button("重新连接当前 Chat") { Task { await store.recoverWebChat(session.id, operation: "rebind") } }
                        Button("重开原 Chat 网页") { Task { await store.reopenClosedWebConversation(sessionId: session.id) } }
                        Button("刷新当前网页…", role: .destructive) { showingWebReloadConfirmation = true }
                    } label: {
                        Image(systemName: "arrow.clockwise.circle")
                    }
                    .accessibilityLabel("当前 Chat 恢复操作")
                    .disabled(store.machine.state != .online)
                }
            }
        }
        .sheet(isPresented: $showingComputerRecovery) { ComputerRecoveryView(session: session).environmentObject(store) }
        .confirmationDialog("刷新当前 ChatGPT 网页", isPresented: $showingWebReloadConfirmation, titleVisibility: .visible) {
            Button("刷新当前网页", role: .destructive) {
                Task { await store.recoverWebChat(session.id, operation: "reload") }
            }
            Button("强制刷新（绕过缓存）", role: .destructive) {
                Task { await store.recoverWebChat(session.id, operation: "hardReload") }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("此操作将真实刷新当前 Chat 的电脑 Chrome 标签页，可能中断正在生成的回复，丢失网页未发送草稿或附件上传。手机本地历史不会删除。已连接的其他 Chat 不受操作；请确认当前 Chat 没有被其他任务使用。")
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if runtime.kind == .antigravity {
                    BackgroundTaskStatusView(
                        snapshot: currentSession.backgroundTaskStatus,
                        receivedAt: currentSession.backgroundTaskStatusReceivedAt,
                        machineOnline: store.machine.state == .online,
                        sceneActive: scenePhase == .active
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.ultraThinMaterial)
                }
                if supportsModelSelection, !modelOptions.isEmpty {
                    HStack(spacing: 8) {
                        Label("Model", systemImage: "cpu")
                            .font(.caption.weight(.medium))
                        Spacer()
                        Picker("Model", selection: $selectedModel) {
                            ForEach(modelOptions) { option in Text(option.label).tag(option.id) }
                        }
                        .pickerStyle(.menu)
                        .onChange(of: selectedModel) { _ in selectedReasoningEffort = "" }
                        if runtime.kind == .codex, session.id.hasPrefix("codex-pending-"), !selectedReasoningLevels.isEmpty {
                            Picker("推理强度", selection: $selectedReasoningEffort) {
                                Text("默认").tag("")
                                ForEach(selectedReasoningLevels, id: \.self) { level in
                                    Text(CodexModelOption.reasoningLabel(level)).tag(level)
                                }
                            }
                            .pickerStyle(.menu)
                        } else if runtime.kind == .codex, !session.id.hasPrefix("codex-pending-") {
                            Text("Desktop 原生会话的推理强度由电脑端控制；新建 CLI Chat 可单独选择。")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial)
                }
                if isGenerating {
                    HStack(spacing: 9) {
                        ProgressView()
                            .scaleEffect(0.8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(runtime.kind == .antigravity ? "对话处理中 · \(generationStatusText)" : generationStatusText)
                                .font(.caption.weight(.medium))
                                .lineLimit(2)
                            if store.desktopAgentConnected == false {
                                Text("Windows Agent 当前未在线；手机仍会保留 Relay 连接并等待电脑恢复。")
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            } else if store.desktopBrowserConnected == false, runtime.kind == .web {
                                Text("电脑端 Browser Bridge 已断开，正在等待恢复；当前进度可能暂停。")
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            } else if let progressAt = generationProgressAt {
                                Text(runtime.kind == .antigravity
                                    ? "对话进度更新：\(progressAt.formatted(date: .omitted, time: .standard)) · 等待完成，或手动点击 Stop；发送不会自动打断"
                                    : runtime.kind == .codex
                                        ? "Codex 进度更新：\(progressAt.formatted(date: .omitted, time: .standard)) · 等待完成，或手动点击 Stop"
                                        : "电脑端进度更新：\(progressAt.formatted(date: .omitted, time: .standard)) · 可直接发送新指令纠正方向")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            } else {
                                Text(runtime.kind == .antigravity
                                    ? "电脑端对话正在处理；请等待完成，或手动点击 Stop。"
                                    : runtime.kind == .codex ? "等待当前 Codex 任务完成，或手动点击 Stop。" : "可直接发送新指令纠正方向；也可以先停止。")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        Spacer()
                        Button {
                            Task { await store.stop(runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id) }
                        } label: {
                            Image(systemName: "stop.circle.fill").font(.title3)
                        }
                        .accessibilityLabel(store.stopRequestsPending.contains(session.id) ? "正在确认停止" : "Stop generation")
                        .disabled(store.stopRequestsPending.contains(session.id))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial)
                }
                if let transfer = store.attachmentTransferBySession[session.id] {
                    HStack(spacing: 10) {
                        ProgressView(value: transfer.fraction)
                            .frame(maxWidth: 110)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("上传附件 \(min(transfer.completed + 1, transfer.total))/\(transfer.total)")
                                .font(.caption.weight(.medium))
                            Text(transfer.name).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button("取消") { sendTask?.cancel() }
                            .font(.caption)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.ultraThinMaterial)
                }
                Composer(
                    draft: draft,
                    focused: $focused,
                    attachments: $pendingAttachments,
                    enabled: store.machine.state == .online && !sending,
                    isGenerating: isGenerating,
                    speechState: speechInput.lifecycleState,
                    addPhoto: { showPhotoPicker = true },
                    addFile: { showFilePicker = true },
                    toggleVoice: { toggleVoiceInput() },
                    onDraftEdited: {
                        if focused || composerEditing {
                            store.assistantStreams[session.id]?.prioritizeComposerInput()
                        }
                    },
                    stop: { Task { await store.stop(runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id) } },
                    send: {
                        // Check the current state before SwiftUI re-renders disabled controls.
                        guard !sending, !speechInput.isBusy else { return }
                        if runtime.kind == .antigravity && isGenerating {
                            attachmentError = "Antigravity 电脑侧边栏仍在执行。为避免打乱任务顺序，本次未发送、草稿已保留。请等待完成，或先手动点击 Stop。"
                            return
                        }
                        let text = input
                        let attachments = pendingAttachments
                        let commandId = composerCommandId ?? UUID()
                        let correctingActiveRun = isGenerating
                        focused = false
                        composerEditing = false
                        store.assistantStreams[session.id]?.finishComposerInput()
                        input = ""
                        pendingAttachments.removeAll()
                        sending = true
                        sendTask = Task {
                            if correctingActiveRun {
                                let stopped = await store.stop(runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id)
                                if !stopped {
                                    await MainActor.run {
                                        sending = false
                                        sendTask = nil
                                        if input.isEmpty { input = text }
                                        if pendingAttachments.isEmpty { pendingAttachments = attachments }
                                    }
                                    return
                                }
                            }
                            let sent = await store.send(text: text, runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id, attachments: attachments, model: supportsModelSelection ? selectedModel : "", reasoningEffort: runtime.kind == .codex ? selectedReasoningEffort : "", commandId: commandId)
                            await MainActor.run {
                                sending = false
                                sendTask = nil
                                if sent {
                                    composerCommandId = nil
                                    return
                                }
                                let state = store.commandStates[commandId]
                                let hasOptimisticMessage = store.messagesBySession[session.id, default: []].contains { $0.id.caseInsensitiveCompare(commandId.uuidString) == .orderedSame }
                                if state == .unknown && hasOptimisticMessage {
                                    // The final send may already have happened remotely. Keep the
                                    // composer empty; the message-row Retry replays exactly once.
                                    composerCommandId = nil
                                    return
                                }
                                if input.isEmpty { input = text }
                                if pendingAttachments.isEmpty { pendingAttachments = attachments }
                                // If only attachment transfer was interrupted, there is no remote
                                // message yet. Reusing this ID also reuses deterministic upload IDs.
                                composerCommandId = state == .unknown ? commandId : nil
                            }
                        }
                    }
                )
            }
        }
        .sheet(isPresented: $showPhotoPicker) {
            PhotoLibraryAttachmentPicker(maxSelection: max(1, 8 - pendingAttachments.count)) { result in
                appendAttachments(result)
                showPhotoPicker = false
            }
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): appendFileURLs(urls)
            case .failure(let error): attachmentError = error.localizedDescription
            }
        }
        .sheet(item: $textSelectionRequest) { request in
            TextSelectionSheet(text: request.text, monospaced: request.monospaced)
        }
        .onDisappear {
            speechInput.cancel()
            composerEditing = false
            store.assistantStreams[session.id]?.finishComposerInput()
        }
        .onChange(of: session.id) { _ in speechInput.cancel() }
        .onChange(of: focused) { active in
            if active {
                composerEditing = true
                store.assistantStreams[session.id]?.prioritizeComposerInput(for: 5)
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                speechInput.cancel()
            } else {
                Task { await store.synchronizeVisibleSession(session.id, force: true) }
            }
        }
        .task {
            if supportsModelSelection, selectedModel.isEmpty {
                selectedModel = [session.modelId, instance.configuredModel,
                    instance.modelCatalog?.defaultModel, modelOptions.first?.id]
                    .compactMap { $0 }
                    .first(where: { candidate in modelOptions.contains(where: { $0.id == candidate }) })
                    ?? ""
            }
            await store.loadSession(session.id)
            // Entering an archived Web Chat is an explicit user navigation.
            // Only an empty, exact Provider-UUID conversation may recover its
            // original page once; ordinary background sync never opens tabs.
            if runtime.kind == .web && !Task.isCancelled {
                await store.recoverArchivedWebHistoryOnVisibleOpen(session.id)
            }
            if let mock = store.transport as? MockTransport {
                await mock.runStressIfRequested(sessionId: session.id)
            }
            if input.isEmpty { input = await store.draft(sessionId: session.id) }

            // Push remains the primary path, but a logically-connected websocket can
            // still miss one event around SPA/document replacement. Reconcile only the
            // currently visible conversation at a bounded cadence so the final reply,
            // process state, or provider failure appears without leaving/reopening it.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled else { break }
                if scenePhase == .active {
                    await store.synchronizeVisibleSession(session.id)
                }
            }
        }
    }

    private func toggleVoiceInput() {
        if speechInput.isBusy {
            speechInput.finishInput()
            return
        }
        guard !sending else { return }
        let prefix = input.trimmingCharacters(in: .whitespacesAndNewlines)
        focused = false
        speechInput.start { [draft] transcript in
            let spoken = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.text = prefix.isEmpty ? spoken : "\(prefix) \(spoken)"
        }
    }

    private func appendAttachments(_ incoming: [PendingAttachment]) {
        var merged = pendingAttachments
        for attachment in incoming {
            guard merged.count < 8 else { attachmentError = "一次最多添加 8 个附件。"; break }
            guard attachment.sizeBytes > 0 && attachment.sizeBytes <= 20 * 1024 * 1024 else {
                attachmentError = "附件 \(attachment.name) 超过 20MB，未添加。"
                continue
            }
            merged.append(attachment)
        }
        pendingAttachments = merged
    }

    private func appendFileURLs(_ urls: [URL]) {
        var loaded: [PendingAttachment] = []
        for url in urls.prefix(max(0, 8 - pendingAttachments.count)) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .nameKey, .contentTypeKey])
                if let size = values.fileSize, size > 20 * 1024 * 1024 {
                    attachmentError = "附件 \(values.name ?? url.lastPathComponent) 超过 20MB，未添加。"
                    continue
                }
                let data = try Data(contentsOf: url, options: [.mappedIfSafe])
                let type = values.contentType?.preferredMIMEType
                    ?? UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                    ?? "application/octet-stream"
                loaded.append(PendingAttachment(name: values.name ?? url.lastPathComponent, contentType: type, data: data))
            } catch {
                attachmentError = "读取文件失败：\(url.lastPathComponent)"
            }
        }
        appendAttachments(loaded)
    }
}

final class ComposerDraft: ObservableObject {
    @Published var text = ""
}

struct Composer: View {
    @ObservedObject var draft: ComposerDraft
    let focused: FocusState<Bool>.Binding
    private var text: String { draft.text }
    @Binding var attachments: [PendingAttachment]
    let enabled: Bool
    let isGenerating: Bool
    let speechState: SpeechInputLifecycleState
    let addPhoto: () -> Void
    let addFile: () -> Void
    let toggleVoice: () -> Void
    let onDraftEdited: () -> Void
    let stop: () -> Void
    let send: () -> Void

    private var hasDraft: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty
    }

    private var shouldShowStop: Bool { isGenerating && !hasDraft }

    private var voiceIsActive: Bool { speechState != .idle }
    private var voiceIsFinishing: Bool { speechState == .finishing }

    private var canSend: Bool {
        enabled && hasDraft && !voiceIsActive
    }

    var body: some View {
        VStack(spacing: 6) {
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachments) { attachment in
                            HStack(spacing: 5) {
                                Image(systemName: attachment.contentType.hasPrefix("image/") ? "photo" : "doc")
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(attachment.name).font(.caption).lineLimit(1)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(attachment.sizeBytes), countStyle: .file))
                                        .font(.caption2).foregroundColor(.secondary)
                                }
                                Button {
                                    attachments.removeAll { $0.id == attachment.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(attachment.name)")
                            }
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemBackground)))
                        }
                    }
                    .padding(.horizontal, 10)
                }
            }
            HStack(alignment: .bottom, spacing: 8) {
                Menu {
                    Button(action: addPhoto) { Label("从照片选择", systemImage: "photo.on.rectangle") }
                    Button(action: addFile) { Label("选择文件", systemImage: "folder") }
                } label: {
                    Image(systemName: "plus.circle").font(.title2).frame(width: 44, height: 44)
                }
                .disabled(attachments.count >= 8)
                .accessibilityLabel("Attachments")

                Button(action: toggleVoice) {
                    Image(systemName: voiceIsFinishing ? "hourglass" : (voiceIsActive ? "waveform.circle.fill" : "mic.circle"))
                        .font(.title2)
                        .frame(width: 38, height: 44)
                        .foregroundColor(voiceIsActive ? .accentColor : .secondary)
                }
                .disabled(voiceIsFinishing || (!enabled && !voiceIsActive))
                .accessibilityLabel(voiceIsFinishing ? "Finishing voice input" : (voiceIsActive ? "Stop voice input" : "Voice input"))

                TextEditor(text: $draft.text)
                    .focused(focused)
                    .disabled(voiceIsActive)
                    .onChange(of: draft.text) { _ in onDraftEdited() }
                    .frame(minHeight: 36, maxHeight: 92)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 18).fill(Color(.secondarySystemBackground)))
                    .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color(.separator), lineWidth: 0.5))
                    .accessibilityIdentifier("MessageComposer")

                Button(action: shouldShowStop ? stop : send) {
                    Image(systemName: shouldShowStop ? "stop.circle.fill" : "arrow.up.circle.fill")
                        .font(.title)
                        .frame(width: 44, height: 44)
                        .foregroundColor((shouldShowStop && enabled) || canSend ? .accentColor : .secondary)
                }
                .disabled(shouldShowStop ? !enabled : !canSend)
                .accessibilityLabel(shouldShowStop ? "Stop generation" : (isGenerating ? "Send correction" : "Send"))
            }
            .padding(.horizontal, 10)
        }
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }
}

struct PhotoLibraryAttachmentPicker: UIViewControllerRepresentable {
    let maxSelection: Int
    let onComplete: ([PendingAttachment]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onComplete: onComplete) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .images
        configuration.selectionLimit = max(1, min(maxSelection, 8))
        let controller = PHPickerViewController(configuration: configuration)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onComplete: ([PendingAttachment]) -> Void
        init(onComplete: @escaping ([PendingAttachment]) -> Void) { self.onComplete = onComplete }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard !results.isEmpty else { onComplete([]); return }
            let group = DispatchGroup()
            let lock = NSLock()
            var attachments: [PendingAttachment] = []
            for result in results.prefix(8) {
                let provider = result.itemProvider
                let typeIdentifier = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true })
                    ?? UTType.image.identifier
                group.enter()
                provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, _ in
                    defer { group.leave() }
                    guard let data, !data.isEmpty else { return }
                    let type = UTType(typeIdentifier)
                    let name = provider.suggestedName
                        ?? "Photo-\(UUID().uuidString.prefix(8)).\(type?.preferredFilenameExtension ?? "jpg")"
                    let attachment = PendingAttachment(
                        name: name,
                        contentType: type?.preferredMIMEType ?? "image/jpeg",
                        data: data
                    )
                    lock.lock(); attachments.append(attachment); lock.unlock()
                }
            }
            group.notify(queue: .main) { self.onComplete(attachments) }
        }
    }
}

enum MessageRenderingPolicy {
    static let inlineByteLimit = 12 * 1024
    static let inlineCharacterLimit = 2_000

    static func isLarge(_ value: String) -> Bool {
        value.utf8.count > inlineByteLimit
    }

    static func inlineText(_ value: String) -> String {
        guard isLarge(value) else { return value }
        let preview = String(value.prefix(inlineCharacterLimit))
        return preview + "\n\n…（长消息已折叠，点击下方“查看全文”读取完整内容）"
    }
}

struct MessageContentSegment: Identifiable, Equatable {
    private static let editBlockMarker = "__REMOTEAI_EDIT_BLOCK__"
    private static let editRegex = try! NSRegularExpression(
        pattern: #"(^|\r?\n[ \t]*\r?\n)[ \t]*Edit[ \t]*\r?\n(?:[ \t]*\r?\n)?"#,
        options: [.caseInsensitive, .anchorsMatchLines]
    )

    let id: Int
    let text: String
    let isCode: Bool
    let language: String?

    var isEditBlock: Bool { !isCode && language == Self.editBlockMarker }

    static func parse(_ value: String) -> [MessageContentSegment] {
        if value.range(of: "Edit", options: .caseInsensitive) == nil,
           let inferred = inferredContinuationPrompt(in: value) {
            return [MessageContentSegment(id: 0, text: inferred, isCode: false, language: editBlockMarker)]
        }
        if !value.contains("```"), value.range(of: "Edit", options: .caseInsensitive) == nil {
            return value.isEmpty ? [] : [MessageContentSegment(id: 0, text: value, isCode: false, language: nil)]
        }
        var result: [MessageContentSegment] = []
        let nsValue = value as NSString
        let matches = editMatches(in: value, nsValue: nsValue)

        if !matches.isEmpty {
            var cursor = 0
            for (index, match) in matches.enumerated() {
                if match.range.location > cursor {
                    appendMarkdownSegments(nsValue.substring(with: NSRange(location: cursor, length: match.range.location - cursor)), to: &result)
                }
                let bodyStart = NSMaxRange(match.range)
                let bodyEnd = index + 1 < matches.count ? matches[index + 1].range.location : nsValue.length
                if bodyEnd > bodyStart {
                    let body = nsValue.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !body.isEmpty {
                        result.append(MessageContentSegment(id: result.count, text: body, isCode: false, language: editBlockMarker))
                    }
                }
                cursor = bodyEnd
            }
            if cursor < nsValue.length {
                appendMarkdownSegments(nsValue.substring(from: cursor), to: &result)
            }
            if !result.isEmpty { return result }
        }

        appendMarkdownSegments(value, to: &result)
        return result.isEmpty ? [MessageContentSegment(id: 0, text: value, isCode: false, language: nil)] : result
    }

    static func editBlocks(in value: String) -> [MessageContentSegment] {
        let inferredPrompt = inferredContinuationPrompt(in: value)
        guard value.range(of: "Edit", options: .caseInsensitive) != nil else { return continuationPromptBlocks(inferredPrompt) }
        let nsValue = value as NSString
        let matches = editMatches(in: value, nsValue: nsValue)
        guard !matches.isEmpty else { return [] }

        var blocks: [MessageContentSegment] = []
        for (index, match) in matches.enumerated() {
            let bodyStart = NSMaxRange(match.range)
            let bodyEnd = index + 1 < matches.count ? matches[index + 1].range.location : nsValue.length
            guard bodyEnd > bodyStart else { continue }
            let body = nsValue.substring(with: NSRange(location: bodyStart, length: bodyEnd - bodyStart))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty {
                blocks.append(MessageContentSegment(id: blocks.count, text: body, isCode: false, language: editBlockMarker))
            }
        }
        return blocks
    }

    private static func inferredContinuationPrompt(in value: String) -> String? {
        guard value.utf8.count >= 256 else { return nil }
        var score = 0
        if value.contains("继续实际接管") || value.contains("请继续实际接管") || value.contains("继续接管") { score += 2 }
        if value.contains("不要重新") { score += 1 }
        if value.contains("必须以") { score += 1 }
        if value.contains("当前真实") || value.contains("真实状态") { score += 1 }
        if value.localizedCaseInsensitiveContains("Codex") { score += 1 }
        guard score >= 4 else { return nil }

        let lines = value.components(separatedBy: .newlines)
        guard let start = lines.firstIndex(where: { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.contains("继续实际接管")
                || trimmed.contains("请继续实际接管")
                || trimmed.contains("继续接管")
        }) else { return nil }
        let body = lines[start...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return body.isEmpty ? nil : body
    }

    private static func continuationPromptBlocks(_ prompt: String?) -> [MessageContentSegment] {
        guard let prompt, !prompt.isEmpty else { return [] }
        return [MessageContentSegment(id: 0, text: prompt, isCode: false, language: editBlockMarker)]
    }

    private static func editMatches(in value: String, nsValue: NSString) -> [NSTextCheckingResult] {
        let allMatches = editRegex.matches(in: value, range: NSRange(location: 0, length: nsValue.length))
        var fenceCursor = 0
        var insideFence = false
        return allMatches.filter { match in
            // Scan each interval once; rebuilding every preceding prefix made
            // repeated Edit blocks quadratic in the size of the input.
            while fenceCursor < match.range.location {
                let fence = nsValue.range(of: "```", options: [], range: NSRange(location: fenceCursor, length: match.range.location - fenceCursor))
                guard fence.location != NSNotFound else { break }
                insideFence.toggle()
                fenceCursor = NSMaxRange(fence)
            }
            fenceCursor = match.range.location
            return !insideFence
        }
    }

    private static func appendMarkdownSegments(_ value: String, to result: inout [MessageContentSegment]) {
        let parts = value.components(separatedBy: "```")
        if parts.count == 1 {
            if !value.isEmpty {
                result.append(MessageContentSegment(id: result.count, text: value, isCode: false, language: nil))
            }
            return
        }
        for (index, rawPart) in parts.enumerated() where !rawPart.isEmpty {
            let isCode = index % 2 == 1
            var text = rawPart
            var language: String? = nil
            if isCode, let newline = text.firstIndex(of: "\n") {
                let firstLine = String(text[..<newline]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !firstLine.isEmpty,
                   firstLine.count <= 24,
                   firstLine.range(of: "^[A-Za-z0-9_+.-]+$", options: .regularExpression) != nil {
                    language = firstLine
                    text = String(text[text.index(after: newline)...])
                }
            }
            let cleaned = isCode ? text.trimmingCharacters(in: .newlines) : text
            if !cleaned.isEmpty {
                result.append(MessageContentSegment(id: result.count, text: cleaned, isCode: isCode, language: language))
            }
        }
    }
}

struct SelectableTextEditor: UIViewRepresentable {
    let text: String
    var monospaced = false

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = true
        view.alwaysBounceVertical = true
        view.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        configure(view)
        return view
    }

    func updateUIView(_ uiView: UITextView, context: Context) {
        configure(uiView)
    }

    private func configure(_ view: UITextView) {
        if view.text != text { view.text = text }
        if monospaced {
            let size = UIFont.preferredFont(forTextStyle: .body).pointSize
            view.font = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
        } else {
            view.font = UIFont.preferredFont(forTextStyle: .body)
        }
        view.textColor = .label
    }
}

private struct TextSelectionRequest: Identifiable {
    let id = UUID()
    let text: String
    let monospaced: Bool
}

struct TextSelectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String
    let monospaced: Bool

    var body: some View {
        NavigationView {
            SelectableTextEditor(text: text, monospaced: monospaced)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(.systemBackground))
                .navigationTitle("选择文字")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("全部复制") { UIPasteboard.general.string = text }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("完成") { dismiss() }
                    }
                }
        }
    }
}

// Cache prepared content, not SwiftUI views or selection sheets. A streaming
// replacement invalidates only its own entry; unrelated store publications do
// not repeat attachment regexes, preview copies and segment parsing.
final class MessageRenderContent: NSObject {
    let sourceText: String
    let sourceAttachments: [MessageAttachment]?
    let sourceDetail: String?
    let displayText: String
    let attachments: [MessageAttachment]
    let isLarge: Bool
    let segments: [MessageContentSegment]
    let preservedEditBlocks: [MessageContentSegment]
    let inlineDetail: String?

    init(message: ChatMessage) {
        sourceText = message.text
        sourceAttachments = message.attachments
        sourceDetail = message.detail
        displayText = message.displayText
        attachments = message.resolvedAttachments
        isLarge = MessageRenderingPolicy.isLarge(displayText)
        let inlinePreview = MessageRenderingPolicy.inlineText(displayText)
        // A collapsed long-history bubble is a preview, not a full Markdown view.
        // Parsing thousands of repeated inline fences/styles into many Text nodes
        // inflates SwiftUI layout and XCTest/VoiceOver accessibility snapshots.
        // Preserve existing Edit-block extraction and short-message formatting.
        if isLarge && displayText.range(of: "Edit", options: .caseInsensitive) == nil {
            segments = [MessageContentSegment(id: 0, text: inlinePreview, isCode: false, language: nil)]
        } else {
            segments = MessageContentSegment.parse(inlinePreview)
        }
        preservedEditBlocks = isLarge ? MessageContentSegment.editBlocks(in: displayText) : []
        inlineDetail = message.detail.map { MessageRenderingPolicy.inlineText($0) }
    }

    func matches(_ message: ChatMessage) -> Bool {
        sourceText == message.text && sourceAttachments == message.attachments && sourceDetail == message.detail
    }
}

final class MessageRenderCache {
    static let shared = MessageRenderCache()
    private let entries = NSCache<NSString, MessageRenderContent>()

    init() {
        entries.countLimit = 128
        entries.totalCostLimit = 4 * 1024 * 1024
    }

    func content(for message: ChatMessage) -> MessageRenderContent {
        let key = "\(message.sessionId.utf8.count):\(message.sessionId)\(message.id)" as NSString
        if let cached = entries.object(forKey: key), cached.matches(message) { return cached }
        let content = MessageRenderContent(message: message)
        let sourceCost = message.text.utf8.count + content.displayText.utf8.count
        let detailCost = message.detail?.utf8.count ?? 0
        let segmentCost = content.segments.reduce(into: 0) { $0 += $1.text.utf8.count }
        let editCost = content.preservedEditBlocks.reduce(into: 0) { $0 += $1.text.utf8.count }
        let cost = sourceCost + detailCost + segmentCost + editCost
        entries.setObject(content, forKey: key, cost: cost)
        return content
    }
}

struct AssistantStreamRow: View, Equatable {
    @ObservedObject var stream: AssistantStream
    @Environment(\.scenePhase) private var scenePhase
    let message: ChatMessage
    var isComposerFocused: Bool = false
    var followTail: () -> Void = {}
    var onSelectText: ((String, Bool) -> Void)? = nil
    @State private var followTask: Task<Void, Never>?

    static func == (lhs: AssistantStreamRow, rhs: AssistantStreamRow) -> Bool {
        lhs.stream === rhs.stream && lhs.message == rhs.message
            && lhs.isComposerFocused == rhs.isComposerFocused
    }

    var body: some View {
        let began = StreamPerformance.now
        let visibleText = stream.visibleText
        let visibleBytes = stream.visibleBytes
        let _ = stream.performance.rowUpdated(bytes: visibleBytes)
        // Keep the live path deliberately cheap. Re-running the full Markdown/Edit/
        // attachment renderer for every presentation tick can monopolize the main
        // thread on 30k/50k+ answers and even starve accessibility snapshots. The
        // durable final message still uses MessageRow, so formatting is restored once.
        let _ = stream.performance.preparation.add((StreamPerformance.now - began) * 1000)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    // Live deltas are intentionally plain text. Parsing Markdown on
                    // every 90 ms presentation tick scales main-thread work with the
                    // reply length; the finalized MessageRow restores rich formatting.
                    Text(verbatim: visibleText)
                        .accessibilityHidden(true)
                    HStack(spacing: 12) {
                        Button {
                            UIPasteboard.general.string = stream.text
                        } label: {
                            Label("复制当前全文", systemImage: "doc.on.doc")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        Button("查看 / 选择当前全文") {
                            onSelectText?(stream.text, false)
                        }
                        .font(.caption2)
                        .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemGroupedBackground)))
                Spacer(minLength: 44)
            }
            Text("已接收 \(visibleBytes) 字节 · 显示最新内容")
                .font(.caption2)
                .foregroundColor(.secondary)
                .accessibilityIdentifier("assistant-stream-progress")
        }
        .onAppear { stream.performance.startFrames() }
        .onDisappear {
            stream.performance.stopFrames()
            followTask?.cancel()
            followTask = nil
        }
        .onChange(of: stream.visibleBytes) { _ in
            // Do not schedule a scroll-to-bottom task while the keyboard owns focus.
            // This avoids a sustained stream forcing scroll layout during text entry.
            guard !isComposerFocused else { return }
            // Coalesce presentation ticks, without postponing indefinitely while
            // deltas keep arriving. The callback rechecks browsing at execution.
            guard followTask == nil else { return }
            followTask = Task { @MainActor in
                do { try await Task.sleep(nanoseconds: 250_000_000) }
                catch { return }
                followTail()
                followTask = nil
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { stream.performance.startFrames() }
            else { stream.performance.stopFrames() }
        }
    }
}

struct MessageRow: View, Equatable {
    let message: ChatMessage
    let commandState: CommandState?
    let retry: (() -> Void)?
    var retryContextKey: String = ""
    var fullStreamingText: (() -> String)? = nil
    var onSelectText: ((String, Bool) -> Void)? = nil
    var preparedRenderContent: MessageRenderContent? = nil

    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message == rhs.message && lhs.commandState == rhs.commandState
            && (lhs.retry == nil) == (rhs.retry == nil) && lhs.retryContextKey == rhs.retryContextKey
    }
    @State private var toolExpanded = true
    private var renderContent: MessageRenderContent { preparedRenderContent ?? MessageRenderCache.shared.content(for: message) }
    private var displayText: String { renderContent.displayText }
    private var displayAttachments: [MessageAttachment] { renderContent.attachments }
    private var isLargeDisplayText: Bool { renderContent.isLarge || (fullStreamingText != nil && message.text.count >= 2001) }
    private var contentSegments: [MessageContentSegment] {
        if renderContent.isLarge, fullStreamingText == nil {
            return renderContent.segments.filter { !$0.isEditBlock }
        }
        return renderContent.segments
    }
    private var preservedEditBlocks: [MessageContentSegment] {
        fullStreamingText == nil ? renderContent.preservedEditBlocks : []
    }
    private var selectionText: String { fullStreamingText?() ?? displayText }

    var body: some View {
        Group {
            if message.kind == .toolEvent {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(.easeOut(duration: 0.12)) { toolExpanded.toggle() }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: message.toolStatus == "Completed" ? "checkmark.circle.fill" : "gearshape.2")
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(message.toolName ?? "Tool")
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                    Text(message.toolStatus ?? "Running")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Image(systemName: toolExpanded ? "chevron.down" : "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(.secondary)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Spacer(minLength: 8)
                        Button {
                            UIPasteboard.general.string = message.toolCardCopyText
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.subheadline.weight(.medium))
                                .frame(width: 34, height: 34)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("复制整块")
                        .accessibilityIdentifier("tool-card-copy-whole")
                    }
                    if let detail = message.detail, !detail.isEmpty {
                        Text(renderContent.inlineDetail ?? detail)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.primary)
                            .lineLimit(toolExpanded ? nil : 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if toolExpanded, let detail = message.detail {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 12) {
                                if MessageRenderingPolicy.isLarge(detail) {
                                    Button("查看全文") {
                                        onSelectText?(detail, true)
                                    }
                                }
                                Button("选择部分") {
                                    onSelectText?(detail, true)
                                }
                                Spacer(minLength: 0)
                            }
                            HStack(spacing: 12) {
                                Button("复制整块") {
                                    UIPasteboard.general.string = message.toolCardCopyText
                                }
                                Button("选择整块") {
                                    onSelectText?(message.toolCardCopyText, true)
                                }
                                Spacer(minLength: 0)
                            }
                            .accessibilityIdentifier("tool-card-copy-actions")
                        }
                        .font(.caption2)
                        .buttonStyle(.borderless)
                    }
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemGroupedBackground)))
                .contextMenu {
                    Button {
                        UIPasteboard.general.string = message.toolCardCopyText
                    } label: {
                        Label("复制整块", systemImage: "doc.on.doc")
                    }
                    Button {
                        onSelectText?(message.toolCardCopyText, true)
                    } label: {
                        Label("选择整块", systemImage: "text.cursor")
                    }
                }
            } else {
                HStack(alignment: .bottom) {
                    if message.role == .user { Spacer(minLength: 44) }
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(contentSegments) { segment in
                            if segment.isEditBlock {
                                editBlockCard(segment)
                            } else if segment.isCode {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(spacing: 8) {
                                        Text(segment.language?.isEmpty == false ? segment.language! : "EDIT / Code")
                                            .font(.caption2.weight(.medium))
                                            .foregroundColor(.secondary)
                                        Spacer()
                                        Button("选择部分") {
                                            onSelectText?(segment.text, true)
                                        }
                                        .font(.caption2)
                                        .buttonStyle(.borderless)
                                        Button {
                                            UIPasteboard.general.string = segment.text
                                        } label: {
                                            Label("复制", systemImage: "doc.on.doc")
                                                .font(.caption2)
                                        }
                                        .buttonStyle(.borderless)
                                    }
                                    Text(segment.text)
                                        .font(.system(.body, design: .monospaced))
                                        .accessibilityIdentifier("message-content-\(message.id)-\(segment.id)")
                                }
                                .padding(9)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color(.tertiarySystemGroupedBackground)))
                            } else {
                                if fullStreamingText != nil {
                                    // Live text changes continuously; native selection
                                    // bookkeeping is reserved for the full-text sheet.
                                    Text(segment.text)
                                        .accessibilityIdentifier("message-content-\(message.id)-\(segment.id)")
                                } else {
                                    Text(segment.text)
                                        // A 2K-character preview can still occupy 3,000+ pt
                                        // when it contains hundreds of Markdown line breaks.
                                        // Keep a compact preview; "查看全文" exposes the
                                        // complete canonical body without truncating storage.
                                        .lineLimit(renderContent.isLarge ? 12 : nil)
                                        .accessibilityIdentifier("message-content-\(message.id)-\(segment.id)")
                                }
                            }
                        }
                        ForEach(preservedEditBlocks) { segment in
                            editBlockCard(segment)
                        }
                        if isLargeDisplayText {
                            Button {
                                onSelectText?(selectionText, false)
                            } label: {
                                Label(fullStreamingText != nil ? "查看全文（生成中）" : "查看全文（约 \(max(1, displayText.utf8.count / 1024)) KB）", systemImage: "doc.text.magnifyingglass")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderless)
                            Text(fullStreamingText != nil ? "正在显示最新生成的内容，可查看或复制当前全文。" : "长消息已折叠，可查看或复制全文。")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        if !displayAttachments.isEmpty {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(displayAttachments) { attachment in
                                    MessageAttachmentView(sessionId: message.sessionId, attachment: attachment)
                                }
                            }
                        }
                        if !displayText.isEmpty {
                            HStack(spacing: 12) {
                                Button {
                                    UIPasteboard.general.string = selectionText
                                } label: {
                                    Label("复制全文", systemImage: "doc.on.doc")
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                                Button {
                                    onSelectText?(selectionText, false)
                                } label: {
                                    Label("选择部分", systemImage: "text.cursor")
                                        .font(.caption2)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                        if message.toolStatus == "Streaming" { ProgressView().scaleEffect(0.7) }
                        if message.role == .user, let commandState {
                            Text(commandState.rawValue).font(.caption2).foregroundColor(commandState == .failed || commandState == .unknown ? .red : .secondary)
                        }
                        if let retry { Button("恢复原命令（不新建消息）", action: retry).font(.caption) }
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 16).fill(message.role == .user ? Color.accentColor.opacity(0.18) : Color(.secondarySystemGroupedBackground)))
                    if message.role != .user { Spacer(minLength: 44) }
                }
            }
        }
    }

    @ViewBuilder
    private func editBlockCard(_ segment: MessageContentSegment) -> some View {
        let isLargeEdit = MessageRenderingPolicy.isLarge(segment.text)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Label("Edit", systemImage: "square.and.pencil")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Spacer(minLength: 8)
            }
            HStack(spacing: 12) {
                Button {
                    UIPasteboard.general.string = segment.text
                } label: {
                    Label("复制整块", systemImage: "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
                Button(isLargeEdit ? "查看 / 选择全文" : "选择部分") {
                    onSelectText?(segment.text, false)
                }
                .font(.caption2)
                .buttonStyle(.borderless)
                Spacer(minLength: 0)
            }
            if isLargeEdit {
                Text(MessageRenderingPolicy.inlineText(segment.text))
            } else {
                Text(segment.text)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(.tertiarySystemGroupedBackground)))
        .contextMenu {
            Button {
                UIPasteboard.general.string = segment.text
            } label: {
                Label("复制整块", systemImage: "doc.on.doc")
            }
            Button {
                onSelectText?(segment.text, false)
            } label: {
                Label("选择部分", systemImage: "text.cursor")
            }
        }
    }
}

private struct AttachmentPreviewItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct SystemActivitySheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct DocumentExportPicker: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: [url], asCopy: true)
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}
}

enum AttachmentPreviewPolicy {
    static func shouldDismiss(translation: CGSize, predictedEndTranslation: CGSize) -> Bool {
        let vertical = translation.height
        let horizontal = abs(translation.width)
        return vertical > 110
            && vertical > horizontal * 1.35
            && predictedEndTranslation.height > 150
    }
}

private struct AttachmentPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let item: AttachmentPreviewItem
    @State private var showingShare = false
    @State private var showingExport = false

    var body: some View {
        NavigationView {
            QuickLookPreview(url: item.url)
                .navigationTitle(item.url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { dismiss() } label: {
                            Image(systemName: "xmark")
                        }
                        .accessibilityLabel("关闭预览")
                    }
                    ToolbarItemGroup(placement: .navigationBarTrailing) {
                        Button { showingExport = true } label: {
                            Image(systemName: "arrow.down.to.line")
                        }
                        .accessibilityLabel("下载到文件")
                        Button { showingShare = true } label: {
                            Image(systemName: "square.and.arrow.up")
                        }
                        .accessibilityLabel("分享附件")
                    }
                }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    if AttachmentPreviewPolicy.shouldDismiss(
                        translation: value.translation,
                        predictedEndTranslation: value.predictedEndTranslation
                    ) {
                        dismiss()
                    }
                }
        )
        .interactiveDismissDisabled(false)
        .sheet(isPresented: $showingExport) {
            DocumentExportPicker(url: item.url)
        }
        .sheet(isPresented: $showingShare) {
            SystemActivitySheet(url: item.url)
        }
    }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }
    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        context.coordinator.url = url
        uiViewController.reloadData()
    }
}

private struct MessageAttachmentView: View {
    @EnvironmentObject var store: WorkspaceStore
    let sessionId: String
    let attachment: MessageAttachment
    @State private var cachedImage: UIImage?
    @State private var cacheLoadFinished = false
    @State private var previewItem: AttachmentPreviewItem?
    @State private var exportItem: AttachmentPreviewItem?
    @State private var previewError: String?
    @State private var isOpeningPreview = false

    private var canOpenFromAgent: Bool {
        attachment.attachmentId?.hasPrefix("webasset-") == true
    }

    private var prefersFileExport: Bool {
        let lower = attachment.name.lowercased()
        return [".zip", ".ipa", ".apk", ".7z", ".rar"].contains { lower.hasSuffix($0) }
    }

    private var targetURL: URL? {
        if let downloadURL = attachment.downloadURL, let url = URL(string: downloadURL) { return url }
        if let previewURL = attachment.previewURL, let url = URL(string: previewURL) { return url }
        return nil
    }

    private var metadataText: String {
        var parts: [String] = []
        if let contentType = attachment.contentType, !contentType.isEmpty { parts.append(contentType) }
        if let sizeBytes = attachment.sizeBytes {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(sizeBytes), countStyle: .file))
        }
        return parts.isEmpty ? (attachment.isImage ? "图片" : "文件") : parts.joined(separator: " · ")
    }

    var body: some View {
        Group {
            if canOpenFromAgent {
                VStack(alignment: .leading, spacing: 6) {
                    Button(action: openFromAgent) { cardContent }
                        .buttonStyle(.plain)
                        .disabled(isOpeningPreview)
                    HStack(spacing: 12) {
                        Button {
                            saveFromAgent()
                        } label: {
                            Label("保存到文件", systemImage: "arrow.down.to.line")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .disabled(isOpeningPreview)
                        if !attachment.isImage {
                            Text("无需预览支持，也可直接保存 ZIP / IPA / APK 等文件")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 8)
                }
            } else if let targetURL {
                Link(destination: targetURL) { cardContent }
                    .buttonStyle(.plain)
            } else {
                cardContent
            }
        }
        .sheet(item: $previewItem) { item in
            AttachmentPreviewSheet(item: item)
        }
        .sheet(item: $exportItem) { item in
            DocumentExportPicker(url: item.url)
        }
        .alert("无法打开附件", isPresented: Binding(
            get: { previewError != nil },
            set: { if !$0 { previewError = nil } }
        )) {
            Button("确定", role: .cancel) { previewError = nil }
        } message: {
            Text(previewError ?? "附件暂时不可用。")
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("附件 \(attachment.name)")
        .accessibilityHint(canOpenFromAgent ? "双击预览附件" : "")
    }

    private var cardContent: some View {
        HStack(spacing: 10) {
            if shouldAutoLoadAgentImage {
                Group {
                    if let cachedImage {
                        Image(uiImage: cachedImage).resizable().scaledToFill()
                    } else if cacheLoadFinished {
                        Image(systemName: "photo").font(.title3).foregroundColor(.secondary)
                    } else {
                        ProgressView().scaleEffect(0.75)
                    }
                }
                .frame(width: 58, height: 58)
                .background(Color(.tertiarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 9))
                .task(id: attachment.id) {
                    guard cachedImage == nil, !cacheLoadFinished else { return }
                    if let data = await store.loadMessageAttachmentData(sessionId: sessionId, attachment: attachment) {
                        cachedImage = UIImage(data: data)
                    }
                    cacheLoadFinished = true
                }
            } else if attachment.isImage, let previewURL = attachment.previewURL, let url = URL(string: previewURL) {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image): image.resizable().scaledToFill()
                    case .empty: ProgressView().scaleEffect(0.75)
                    default: Image(systemName: "photo").font(.title3).foregroundColor(.secondary)
                    }
                }
                .frame(width: 58, height: 58)
                .background(Color(.tertiarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 9))
            } else {
                Image(systemName: attachment.isImage ? "photo" : "doc.fill")
                    .font(.title3)
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color(.tertiarySystemGroupedBackground)))
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(attachment.name)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Text(metadataText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 4)
            if isOpeningPreview {
                ProgressView().scaleEffect(0.7)
            } else if canOpenFromAgent {
                Image(systemName: "doc.text.magnifyingglass").font(.caption).foregroundColor(.secondary)
            } else if targetURL != nil {
                Image(systemName: "arrow.up.right.square").font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(8)
        .contentShape(Rectangle())
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(.tertiarySystemGroupedBackground).opacity(0.7)))
    }

    private var shouldAutoLoadAgentImage: Bool {
        guard attachment.isImage, attachment.attachmentId?.hasPrefix("webasset-") == true else { return false }
        guard let sizeBytes = attachment.sizeBytes else { return false }
        return sizeBytes <= 4 * 1024 * 1024
    }

    private func openFromAgent() {
        materializeFromAgent(forExport: prefersFileExport)
    }

    private func saveFromAgent() {
        materializeFromAgent(forExport: true)
    }

    private func materializeFromAgent(forExport: Bool) {
        guard !isOpeningPreview else { return }
        isOpeningPreview = true
        Task {
            guard let url = await store.downloadMessageAttachmentFile(sessionId: sessionId, attachment: attachment) else {
                await MainActor.run {
                    isOpeningPreview = false
                    previewError = "无法从当前网页会话下载这个附件。请确认电脑端 ChatGPT 页面仍能访问该文件。"
                }
                return
            }
            await MainActor.run {
                isOpeningPreview = false
                let item = AttachmentPreviewItem(url: url)
                if forExport { exportItem = item }
                else { previewItem = item }
            }
        }
    }

    private func preferredPreviewFilename(data: Data) -> String {
        let raw = URL(fileURLWithPath: attachment.name).lastPathComponent
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/\\:"))
        let sanitized = raw
            .components(separatedBy: forbidden)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        var name = sanitized.isEmpty ? "attachment" : String(sanitized.prefix(180))
        guard (name as NSString).pathExtension.isEmpty else { return name }

        let sourceExtension = [attachment.downloadURL, attachment.previewURL]
            .compactMap { $0 }
            .compactMap { URL(string: $0) }
            .map { $0.pathExtension }
            .first { !$0.isEmpty }
        if let sourceExtension {
            return name + "." + sourceExtension
        }

        if let contentType = attachment.contentType,
           !contentType.contains("*"),
           let type = UTType(mimeType: contentType),
           let fileExtension = type.preferredFilenameExtension,
           !fileExtension.isEmpty {
            return name + "." + fileExtension
        }

        let bytes = [UInt8](data.prefix(12))
        let inferred: String?
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) {
            inferred = "png"
        } else if bytes.starts(with: [0xFF, 0xD8, 0xFF]) {
            inferred = "jpg"
        } else if bytes.starts(with: Array("GIF8".utf8)) {
            inferred = "gif"
        } else if bytes.count >= 12,
                  Array(bytes[0..<4]) == Array("RIFF".utf8),
                  Array(bytes[8..<12]) == Array("WEBP".utf8) {
            inferred = "webp"
        } else if bytes.starts(with: Array("%PDF".utf8)) {
            inferred = "pdf"
        } else if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            inferred = "zip"
        } else {
            inferred = nil
        }
        if let inferred { name += "." + inferred }
        return name
    }
}

struct ErrorBanner: View { let text: String; let dismiss: () -> Void; var body: some View { HStack { Image(systemName: "exclamationmark.triangle"); Text(text).font(.caption); Spacer(); Button(action: dismiss) { Image(systemName: "xmark") } }.padding(10).background(Color.red.opacity(0.12)) } }
struct WebProviderSurfaceIssueBanner: View {
    let issue: RemoteProviderSurfaceIssue
    let surfaceState: String
    let surfaceObservedAt: Date?
    let sessionState: SessionState

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("ChatGPT 网页异常", systemImage: "exclamationmark.triangle")
                .font(.caption.weight(.semibold))
            let currentStatus = surfaceState == "unknown" ? "当前网页状态无法确认" : "网页当前异常"
            Text("问题类别：\(issue.chineseStateName) · \(currentStatus) · 会话状态：\(sessionState.chineseStatusName)")
                .font(.caption)
            if let originalMessage = issue.originalMessage, !originalMessage.isEmpty {
                Text("网页原始错误短文本：\(originalMessage)")
                    .font(.caption)
                    .textSelection(.enabled)
            }
            Text("说明：\(issue.message)")
                .font(.caption)
            Text("错误代码：\(issue.code)")
                .font(.caption2)
                .foregroundColor(.secondary)
            if let observedAt = issue.at {
                FixedTimestamp(date: observedAt, prefix: "异常观测时间", utc: true)
            } else {
                Text("异常观测时间未知").font(.caption2).foregroundColor(.secondary)
            }
            if surfaceState == "unknown", let surfaceObservedAt {
                FixedTimestamp(date: surfaceObservedAt, prefix: "网页状态最后核对", utc: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.red.opacity(0.12))
    }
}

struct WebProviderSurfaceUnknownBanner: View {
    let observedAt: Date?
    let sessionState: SessionState

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("ChatGPT 网页状态无法确认", systemImage: "questionmark.circle")
                .font(.caption.weight(.semibold))
            Text("当前会话状态：\(sessionState.chineseStatusName)")
                .font(.caption)
            if let observedAt {
                FixedTimestamp(date: observedAt, prefix: "网页状态最后核对", utc: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.orange.opacity(0.12))
    }
}

struct WebProviderSurfaceRecoveryBanner: View {
    let observedAt: Date
    let sessionState: SessionState

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label("ChatGPT 网页已恢复", systemImage: "checkmark.circle")
                .font(.caption.weight(.semibold))
            Text("当前会话状态：\(sessionState.chineseStatusName)")
                .font(.caption)
            FixedTimestamp(date: observedAt, prefix: "最近确认恢复", utc: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.green.opacity(0.12))
    }
}

struct StatusBanner: View {
    let text: String
    let systemImage: String
    var dismiss: (() -> Void)? = nil
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
            Text(text).font(.caption).frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.12))
    }
}
struct StatusLabel: View { let text: String; let active: Bool; var body: some View { HStack(spacing: 5) { Circle().fill(active ? Color.green : Color.secondary).frame(width: 7, height: 7); Text(text).font(.caption).foregroundColor(.secondary) } } }

struct NewWebProjectView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var creating = false

    var body: some View {
        NavigationView {
            Form {
                Section("ChatGPT Project") {
                    TextField("Project 名称", text: $name)
                    Text("Windows 会在你当前已登录的 ChatGPT 页面里真实创建 Project。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let error = store.errors["web.projects"] {
                    Section {
                        ErrorBanner(text: error) { store.clearError(sessionId: "web.projects") }
                    }
                }
            }
            .remoteAITopBreathingRoom()
            .navigationTitle("新建 Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(creating ? "Creating…" : "Create") {
                        creating = true
                        Task {
                            let created = await store.createWebProject(name: name)
                            creating = false
                            if created != nil { dismiss() }
                        }
                    }
                    .disabled(creating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

struct NewSessionView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    var projectAlias: String? = nil
    var codexProjectPath: String? = nil

    @State private var title = ""
    @State private var model = ""
    @State private var reasoningEffort = ""
    @State private var creating = false

    private var supportsModelSelection: Bool { runtime.kind == .codex || runtime.kind == .antigravity }
    private var modelCatalog: CodexCatalog {
        instance.modelCatalog ?? CodexCatalog(models: [], defaultModel: instance.configuredModel)
    }
    private var selectedReasoningLevels: [String] {
        modelCatalog.models.first(where: { $0.id == model })?.supportedReasoningLevels ?? []
    }

    private var canCreate: Bool {
        if runtime.kind == .codex {
            // A CLI draft consumes no model tokens. It can be created before
            // the optional model catalog arrives; Windows chooses its configured
            // default when no explicit model was selected.
            return model.isEmpty || modelCatalog.models.contains(where: { $0.id == model })
        }
        if supportsModelSelection {
            return !model.isEmpty && modelCatalog.models.contains(where: { $0.id == model })
        }
        return true
    }

    var body: some View {
        NavigationView {
            Form {
                Section("工作区") {
                    Text(instance.name).font(.headline)
                    if let subtitle = instance.subtitle, !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundColor(.secondary).textSelection(.enabled)
                    }
                    TextField("会话名称", text: $title)
                    if runtime.kind == .codex {
                        Text("CLI 草稿：创建时不启动模型、不消耗回复 Token；首条发送后才建立真正的 Codex Thread。不会冒充 Desktop 原生 Chat。")
                            .font(.caption).foregroundColor(.secondary)
                        if let codexProjectPath { Text(codexProjectPath).font(.caption2).foregroundColor(.secondary) }
                    }
                }

                if let error = store.errors[instance.id] {
                    Section { ErrorBanner(text: error) { store.clearError(sessionId: instance.id) } }
                }

                if supportsModelSelection {
                    Section("模型") {
                        if modelCatalog.models.isEmpty {
                            Text(runtime.kind == .codex
                                ? "模型目录暂不可用；仍可创建不耗 Token 的 CLI 草稿。发送时使用 Windows 配置的默认模型。"
                                : "Windows 尚未提供此实例的模型目录。")
                                .font(.caption).foregroundColor(.orange)
                        } else {
                            Picker("Model", selection: $model) {
                                ForEach(modelCatalog.models) { option in
                                    Text(option.label).tag(option.id)
                                }
                            }
                            .onChange(of: model) { _ in reasoningEffort = "" }
                            if runtime.kind == .codex, !selectedReasoningLevels.isEmpty {
                                Picker("推理强度", selection: $reasoningEffort) {
                                    Text("默认").tag("")
                                    ForEach(selectedReasoningLevels, id: \.self) { level in
                                        Text(CodexModelOption.reasoningLabel(level)).tag(level)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .remoteAITopBreathingRoom()
            .navigationTitle(runtime.kind == .web || runtime.kind == .antigravity ? "New Chat" : "New Session")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if supportsModelSelection {
                    let preferred = instance.configuredModel ?? modelCatalog.defaultModel
                    model = modelCatalog.models.first(where: { $0.id == preferred })?.id
                        ?? modelCatalog.models.first?.id
                        ?? ""
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(creating ? "Creating…" : "Create") {
                        creating = true
                        Task {
                            let created = await store.createSession(
                                runtime: runtime,
                                instance: instance,
                                title: title,
                                model: model,
                                reasoningEffort: runtime.kind == .codex ? reasoningEffort : "",
                                projectAlias: projectAlias,
                                codexProjectPath: codexProjectPath
                            )
                            creating = false
                            if created { dismiss() }
                        }
                    }
                    .disabled(creating || !canCreate)
                }
            }
        }
    }
}

struct PairingView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    @State private var relay = RemoteAIConfig.loadMetadata().relayBaseURL.absoluteString
    @State private var machineId = RemoteAIConfig.loadMetadata().machineId
    @State private var code = ""
    @State private var scanner = false
    @State private var error: String?
    @State private var pairing = false

    var body: some View {
        NavigationView { Form {
            Section("Windows Relay") {
                TextField("https://relay.example.com", text: $relay).textInputAutocapitalization(.never).autocorrectionDisabled(true)
                TextField("Machine ID", text: $machineId).textInputAutocapitalization(.never).autocorrectionDisabled(true)
                TextField("8-digit pairing code", text: $code).keyboardType(.numberPad).textInputAutocapitalization(.never).autocorrectionDisabled(true)
                Button { scanner = true } label: { Label("Scan QR Code", systemImage: "qrcode.viewfinder") }
            }
            Section {
                Text("Pairing uses X25519 + HKDF-SHA256. Device private/shared keys are ThisDeviceOnly Keychain items; Cloudflare only routes AES-256-GCM encrypted payloads.").font(.caption).foregroundColor(.secondary)
            }
            if pairing {
                Section {
                    HStack(spacing: 10) {
                        ProgressView()
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.pairingStage?.title ?? "Preparing secure pairing…").font(.subheadline.weight(.medium))
                            Text(pairingDetail).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
            if let error { Section("Pairing error") { Text(error).foregroundColor(.red).font(.caption) } }
        }
        .remoteAITopBreathingRoom()
        .navigationTitle("Pair Device")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() }.disabled(pairing) }
            ToolbarItem(placement: .confirmationAction) {
                Button(pairing ? "Pairing…" : "Pair") {
                    beginPairing()
                }
                .disabled(pairing)
            }
        }
        .sheet(isPresented: $scanner) {
            QRScannerView { value in
                let complete = applyScannedPairing(value)
                scanner = false
                if complete { beginPairing() }
            }
        } }
    }

    private var pairingDetail: String {
        switch store.pairingStage {
        case .connectingRelay: return "Opening the secure Cloudflare Relay connection."
        case .relayConnected: return "Relay accepted this iPhone and Windows is online."
        case .sendingRequest: return "Sending this iPhone's ephemeral public key to Windows."
        case .waitingChallenge: return "Waiting for the Windows pairing challenge."
        case .challengeReceived, .verifyingWindowsKey: return "Validating the Windows X25519 identity before proving the code."
        case .sendingProof, .waitingApproval: return "Completing the code proof with Windows."
        case .secureKeySaved: return "The derived shared key is stored in ThisDeviceOnly Keychain."
        case .connectingRemoteAI: return "Reconnecting with the newly paired key."
        case .loadingRuntimes: return "Loading Web, Codex, and Antigravity from Windows."
        case .completed: return "Pairing completed successfully."
        default: return "Every network step is time-limited; the Pair button will recover on failure."
        }
    }

    private func beginPairing() {
        guard !pairing else { return }
        guard let url = URL(string: relay), !machineId.isEmpty, ProtocolSecurity.validatePairingCode(code) else {
            error = "Enter an HTTPS relay URL, Machine ID, and 8-digit code."
            return
        }
        pairing = true
        store.pairingStage = .preparing
        error = nil
        Task {
            do {
                try await store.savePairing(baseURL: url, machineId: machineId, code: code)
                pairing = false
                dismiss()
            } catch {
                pairing = false
                self.error = error.localizedDescription
            }
        }
    }

    @discardableResult
    private func applyScannedPairing(_ value: String) -> Bool {
        guard let payload = PairingScanPayload.parse(value) else {
            error = "The QR code does not contain RemoteAI pairing information."
            return false
        }
        if let url = payload.relayBaseURL { relay = url.absoluteString }
        if let value = payload.machineId { machineId = value }
        if let value = payload.pairingCode { code = value }
        error = payload.isComplete ? nil : "QR read successfully. Complete any missing pairing fields, then tap Pair."
        return payload.isComplete
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    func makeUIViewController(context: Context) -> QRScannerController { let vc = QRScannerController(); vc.onCode = onCode; return vc }
    func updateUIViewController(_ uiViewController: QRScannerController, context: Context) {}
}

final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    private let session = AVCaptureSession()
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .black
        guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
        session.addInput(input); let output = AVCaptureMetadataOutput(); guard session.canAddOutput(output) else { return }; session.addOutput(output); output.setMetadataObjectsDelegate(self, queue: .main); output.metadataObjectTypes = [.qr]
        let preview = AVCaptureVideoPreviewLayer(session: session); preview.videoGravity = .resizeAspectFill; preview.frame = view.bounds; view.layer.addSublayer(preview); session.startRunning()
    }
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); (view.layer.sublayers?.first as? AVCaptureVideoPreviewLayer)?.frame = view.bounds }
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) { guard let value = (metadataObjects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }; session.stopRunning(); onCode?(value) }
}
