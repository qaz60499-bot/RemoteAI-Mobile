import Foundation
import SwiftUI

enum ComputerIssueGuidance {
    static func text(code: String, source: String) -> String {
        let code = code.uppercased()
        if code.contains("429") || code.contains("RATE_LIMIT") {
            return "服务端限流：等待后检测会话状态；换代理节点不能保证解除账号或模型额度限制。"
        }
        if code.contains("503") {
            return "上游服务暂时不可用。等待 CLI 当前重试结束，检测会话并同步消息。"
        }
        if code.contains("401") || code.contains("403") || code.contains("LOGIN") || code.contains("AUTH") {
            return "登录或权限问题：先检测原网页/会话。登录、验证码和原终端授权需要在相应界面完成。"
        }
        if code.contains("UNKNOWN") || code.contains("RECEIPT") {
            return "上次操作结果未确认：先核对原消息和回执，避免再次发送同一指令。"
        }
        if code.contains("OFFLINE") || code.contains("DISCONNECT") || code.contains("TIMEOUT") || source == "phone-network" {
            return "连接问题：检测电脑网络与当前节点，恢复后重新读取原会话；电脑完全离线时无法接收手机切换指令。"
        }
        return "先检测此会话的最新状态并同步消息，再根据具体错误处理。不会自动重发指令。"
    }
}

extension WorkspaceStore {
    private var desktopNetworkPendingKey: String { "desktop.network.pending.\(machine.id)" }

    func resetDesktopNetworkState() {
        desktopNetworkContext = UUID()
        desktopNetwork = [:]
        desktopNetworkMessage = nil
        desktopNetworkPending = false
        desktopNetworkBusy = false
    }

    private func networkRequest(_ command: RemoteCommand) async throws -> JSONValue {
        let response = try await transport.execute(command)
        guard response.ok, let result = response.result else {
            throw TransportError.remote(response.error?.code ?? "INTERNAL_ERROR", response.error?.message ?? "电脑没有返回操作结果。")
        }
        return result
    }

    func refreshDesktopNetwork() async {
        guard !desktopNetworkBusy else { return }
        let context = desktopNetworkContext
        let activeTransport = transport
        desktopNetworkBusy = true
        defer { if desktopNetworkContext == context { desktopNetworkBusy = false } }
        let expectedMachine = machine.id
        let pending: RemoteCommand?
        do { pending = try await cache.get(RemoteCommand.self, key: desktopNetworkPendingKey) }
        catch {
            guard desktopNetworkContext == context else { return }
            desktopNetworkPending = true
            desktopNetwork = [:]
            desktopNetworkMessage = "无法读取上次操作记录，暂不允许新切换；请先恢复本机存储。"
            return
        }
        guard desktopNetworkContext == context, transport === activeTransport else { return }
        desktopNetworkPending = pending != nil
        guard machine.state == .online else {
            desktopNetworkMessage = "电脑当前离线；保留上次状态，无法从手机派发节点切换。"
            return
        }
        do {
            // The node inventory is local data. Publish it before asking Windows
            // UI Automation whether its controls are currently accessible.
            let inventory = try await networkRequest(.make(machineId: expectedMachine, runtimeId: "runtime.system", instanceId: "agent", action: "getDesktopNetwork", payload: ["inventoryOnly": .bool(true)]))
            guard machine.id == expectedMachine, desktopNetworkContext == context, transport === activeTransport else { return }
            desktopNetwork = inventory.objectValue ?? [:]
            desktopNetworkMessage = desktopNetworkPending ? "有一次切换结果待核对，请先核对回执。" : nil
            // Older Agents return the full status and do not need a second read.
            guard desktopNetwork["capabilityPending"]?.boolValue == true else { return }
            let result = try await networkRequest(.make(machineId: expectedMachine, runtimeId: "runtime.system", instanceId: "agent", action: "getDesktopNetwork"))
            guard machine.id == expectedMachine, desktopNetworkContext == context, transport === activeTransport else { return }
            desktopNetwork = result.objectValue ?? [:]
            desktopNetworkMessage = desktopNetworkPending ? "有一次切换结果待核对，请先核对回执。" : nil
        } catch {
            guard machine.id == expectedMachine, desktopNetworkContext == context, transport === activeTransport else { return }
            desktopNetwork["canSwitch"] = .bool(false)
            desktopNetwork["capabilityPending"] = .bool(false)
            desktopNetworkMessage = error.localizedDescription
        }
    }

    func switchDesktopNode(_ nodeId: String) async {
        guard !desktopNetworkBusy, !desktopNetworkPending, machine.state == .online,
              desktopNetwork["canSwitch"]?.boolValue == true,
              let revision = desktopNetwork["revision"]?.stringValue else { return }
        let context = desktopNetworkContext
        let activeTransport = transport
        desktopNetworkBusy = true
        defer { if desktopNetworkContext == context { desktopNetworkBusy = false } }
        let expectedMachine = machine.id
        let key = desktopNetworkPendingKey
        // Durable operation identity precedes dispatch, including app termination during reconnect.
        let previous: RemoteCommand?
        do { previous = try await cache.get(RemoteCommand.self, key: key) }
        catch {
            guard desktopNetworkContext == context else { return }
            desktopNetworkPending = true
            desktopNetworkMessage = "无法核实上次操作记录，未发送新切换。"
            return
        }
        guard desktopNetworkContext == context, transport === activeTransport else { return }
        if previous != nil {
            desktopNetworkPending = true
            desktopNetworkMessage = "上一次切换待核对，未发出新操作。"
            return
        }
        let command = RemoteCommand.make(machineId: expectedMachine, runtimeId: "runtime.system", instanceId: "agent",
            action: "switchDesktopProxyNode", payload: ["nodeId": .string(nodeId), "expectedRevision": .string(revision), "confirmed": .bool(true)])
        do { try await cache.put(command, key: key) }
        catch {
            guard desktopNetworkContext == context else { return }
            desktopNetworkMessage = "无法保存操作编号，未发送切换。"; return
        }
        guard desktopNetworkContext == context, transport === activeTransport, machine.state == .online else { return }
        desktopNetworkPending = true
        do {
            let response = try await activeTransport.execute(command)
            guard machine.id == expectedMachine, desktopNetworkContext == context, transport === activeTransport else { return }
            if response.ok {
                let state = response.result?.objectValue?["status"]?.stringValue
                desktopNetworkMessage = response.result?.objectValue?["message"]?.stringValue ?? "请检测当前节点以确认结果。"
                if state == "selected" || state == "unchanged" {
                    try await cache.remove(key: key)
                    guard desktopNetworkContext == context else { return }
                    desktopNetworkPending = false
                }
            } else {
                desktopNetworkMessage = response.error?.message ?? "切换未完成。"
                if ["INVALID_COMMAND", "CAPABILITY_DENIED", "CONFLICT", "UNSUPPORTED_OPERATION"].contains(response.error?.code ?? "") {
                    try await cache.remove(key: key)
                    guard desktopNetworkContext == context else { return }
                    desktopNetworkPending = false
                }
            }
        } catch {
            guard machine.id == expectedMachine, desktopNetworkContext == context, transport === activeTransport else { return }
            desktopNetworkMessage = "连接中断或回执未到达；切换结果未知。恢复后核对回执，不会自动重复切换。"
        }
        desktopNetwork = [:]
    }

    func reconcileDesktopNodeSwitch() async {
        guard !desktopNetworkBusy, machine.state == .online else { return }
        let context = desktopNetworkContext
        let activeTransport = transport
        desktopNetworkBusy = true
        defer { if desktopNetworkContext == context { desktopNetworkBusy = false } }
        let expectedMachine = machine.id
        let key = desktopNetworkPendingKey
        let stored: RemoteCommand?
        do { stored = try await cache.get(RemoteCommand.self, key: key) }
        catch {
            guard desktopNetworkContext == context else { return }
            desktopNetworkPending = true
            desktopNetworkMessage = "无法读取待核对记录，未删除记录或重复切换。"
            return
        }
        guard let pending = stored else {
            guard desktopNetworkContext == context else { return }
            desktopNetworkPending = false
            return
        }
        guard desktopNetworkContext == context, transport === activeTransport else { return }
        do {
            let result = try await networkRequest(.make(machineId: expectedMachine, runtimeId: "runtime.web", instanceId: "web.chatgpt",
                action: "getCommandOutcome", payload: ["targetCommandId": .string(pending.commandId.uuidString)]))
            guard machine.id == expectedMachine, desktopNetworkContext == context, transport === activeTransport else { return }
            let value = result.objectValue ?? [:]
            guard value["targetCommandId"]?.stringValue?.lowercased() == pending.commandId.uuidString.lowercased() else {
                desktopNetworkMessage = "回执编号不匹配，继续保留待核对操作。"; return
            }
            let status = value["status"]?.stringValue ?? "UNKNOWN"
            let outcome = value["outcome"]?.objectValue
            let effect = outcome?["result"]?.objectValue
            desktopNetworkMessage = effect?["message"]?.stringValue ?? outcome?["error"]?.objectValue?["message"]?.stringValue ?? "切换回执：\(status)。请检测当前节点。"
            let rejectedBeforeDispatch = status == "FAILED" && ["INVALID_COMMAND", "CAPABILITY_DENIED", "CONFLICT", "UNSUPPORTED_OPERATION"].contains(outcome?["error"]?.objectValue?["code"]?.stringValue ?? "")
            if rejectedBeforeDispatch || (status == "COMPLETED" && ["selected", "unchanged"].contains(effect?["status"]?.stringValue ?? "")) {
                try await cache.remove(key: key)
                guard desktopNetworkContext == context else { return }
                desktopNetworkPending = false
            }
        } catch {
            guard desktopNetworkContext == context, transport === activeTransport else { return }
            desktopNetworkMessage = "回执仍未确认；请在连接恢复后再次核对。"
        }
    }

    // Explicit acknowledgment of an observed state, never a retry of the switch.
    func acknowledgeDesktopNodeState() async {
        guard !desktopNetworkBusy, desktopNetworkPending, machine.state == .online,
              let revision = desktopNetwork["revision"]?.stringValue else { return }
        let context = desktopNetworkContext
        let activeTransport = transport
        let key = desktopNetworkPendingKey
        let machineId = machine.id
        desktopNetworkBusy = true
        defer { if desktopNetworkContext == context { desktopNetworkBusy = false } }
        do {
            guard let pending = try await cache.get(RemoteCommand.self, key: key),
                  desktopNetworkContext == context, transport === activeTransport else { return }
            let receipt = try await networkRequest(.make(machineId: machineId, runtimeId: "runtime.web", instanceId: "web.chatgpt",
                action: "getCommandOutcome", payload: ["targetCommandId": .string(pending.commandId.uuidString)]))
            guard desktopNetworkContext == context, transport === activeTransport else { return }
            guard receipt.objectValue?["targetCommandId"]?.stringValue?.lowercased() == pending.commandId.uuidString.lowercased(),
                  ["COMPLETED", "FAILED"].contains(receipt.objectValue?["status"]?.stringValue ?? "") else {
                desktopNetworkMessage = "电脑尚未确认操作已经结束，继续保留待核对状态。"; return
            }
            let observed = try await networkRequest(.make(machineId: machineId, runtimeId: "runtime.system", instanceId: "agent", action: "getDesktopNetwork"))
            guard desktopNetworkContext == context, transport === activeTransport else { return }
            guard observed.objectValue?["revision"]?.stringValue == revision else {
                desktopNetwork = observed.objectValue ?? [:]
                desktopNetworkMessage = "当前节点状态已变化，请核对最新显示后再确认。"; return
            }
            try await cache.put(pending, key: "desktop.network.acknowledged.\(machineId)")
            guard desktopNetworkContext == context, transport === activeTransport else { return }
            try await cache.remove(key: key)
            guard desktopNetworkContext == context else { return }
            desktopNetworkPending = false
            desktopNetwork = observed.objectValue ?? [:]
            desktopNetworkMessage = "已按你核对的当前状态结束待确认；没有重复切换，也未将网络连通性标为成功。"
        } catch {
            guard desktopNetworkContext == context else { return }
            desktopNetworkMessage = "未能核实电脑状态，继续保留待核对操作。"
        }
    }

    func inspectCLIFromRecovery(_ session: SessionDescriptor) async {
        guard let instance = instances.first(where: { $0.id == session.instanceId }),
              let runtime = runtimes.first(where: { $0.id == instance.runtimeId }) else { return }
        _ = await cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "getSessionStatus")
        await loadSession(session.id, preferCache: false)
    }
}

private struct DesktopNetworkNode: Identifiable {
    let id: String
    let data: [String: JSONValue]
}

struct ComputerRecoveryView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    var session: SessionDescriptor? = nil
    @State private var selection: [String: JSONValue]?
    @State private var search = ""
    @State private var inspecting = false
    @State private var acknowledge = false

    private var errors: [CLIErrorRecord] {
        guard let session else { return [] }
        var rows = store.cliErrorHistoryBySession[session.id] ?? []
        let metadata = store.cliStatus[session.id] ?? session.cliMetadata ?? [:]
        let current = metadata["providerError"].map { [$0] } ?? []
        for item in (metadata["errorHistory"]?.arrayValue ?? []) + current {
            guard let object = item.objectValue else { continue }
            let error = CLIErrorRecord.fromJSON(object, fallbackSessionId: session.id)
            if let index = rows.firstIndex(where: { $0.id == error.id }) {
                if error.recovered || !rows[index].recovered { rows[index] = error }
            } else { rows.append(error) }
        }
        return rows.sorted { ($0.at ?? .distantPast) > ($1.at ?? .distantPast) }
    }
    private var nodes: [DesktopNetworkNode] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return (store.desktopNetwork["nodes"]?.arrayValue ?? []).compactMap { value in
            guard let data = value.objectValue, let id = data["id"]?.stringValue,
                  query.isEmpty || (data["name"]?.stringValue ?? "").localizedCaseInsensitiveContains(query) else { return nil }
            return DesktopNetworkNode(id: id, data: data)
        }
    }
    var body: some View {
        NavigationView {
            List {
                if let session {
                    Section(session.title) {
                        if session.instanceId == "web.chatgpt" {
                            Button("检测当前网页") { Task { await store.recoverWebChat(session.id, operation: "inspect") } }
                            Button("重新同步消息") { Task { await store.recoverWebChat(session.id, operation: "resync") } }
                            Button("重新连接原 Chat") { Task { await store.recoverWebChat(session.id, operation: "rebind") } }
                            if let issue = store.webProviderIssuesBySession[session.id] {
                                Text(issue.message).font(.caption)
                                Text(ComputerIssueGuidance.text(code: issue.code, source: "web")).font(.caption)
                            }
                        } else {
                            Button(inspecting ? "正在检测…" : "检测会话并同步消息") {
                                inspecting = true
                                Task { await store.inspectCLIFromRecovery(session); inspecting = false }
                            }.disabled(inspecting)
                            let historical = CLISessionDirectory.isInactiveFailure(CLISessionDirectory.latestMetadata(session.cliMetadata ?? [:], cached: store.cliStatus[session.id]))
                            ForEach(errors.prefix(8)) { error in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(historical ? "历史错误 · " : "")\(error.code) · \(error.sourceDisplayName)\(error.recovered ? " · 已恢复" : "")").font(.caption.weight(.semibold))
                                    Text(error.message).font(.caption).textSelection(.enabled)
                                    if let progress = error.retryProgress { Text(progress).font(.caption) }
                                    if !historical { Text(ComputerIssueGuidance.text(code: error.code, source: error.source)).font(.caption).foregroundColor(.secondary) }
                                }
                            }
                            Text("切换默认节点后，先检测会话并同步消息。空闲托管会话可在详情里重置受控连接。外部会话只同步原 CLI 已记录的状态，终端独有的提示请在电脑查看。原生队列仅支持发送，停止、审批、登录和手动重连请使用原终端。")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }.disabled(store.machine.state != .online)
                }
                Section("电脑网络与代理") {
                    Text(store.machine.state == .online ? "电脑已连接" : "电脑离线，无法接收切换指令")
                    if let name = store.desktopNetwork["currentNodeName"]?.stringValue { Text("当前节点：\(name)") }
                    if let matched = store.desktopNetwork["coreOutboundMatches"]?.boolValue {
                        Text(matched ? "核心出站与当前节点一致" : "核心出站与当前节点不一致").font(.caption)
                    }
                    if let at = store.desktopNetwork["observedAt"]?.stringValue { Text("检测时间：\(at)").font(.caption2).foregroundColor(.secondary) }
                    Button(store.desktopNetworkBusy ? "正在检测…" : "刷新网络与节点") { Task { await store.refreshDesktopNetwork() } }
                        .disabled(store.desktopNetworkBusy)
                    if store.desktopNetwork["capabilityPending"]?.boolValue == true {
                        Text("节点已加载，可以搜索；正在检查切换功能…").font(.caption).foregroundColor(.secondary)
                    }
                    if store.desktopNetworkPending {
                        Button("核对上次切换回执") { Task { await store.reconcileDesktopNodeSwitch() } }.disabled(store.desktopNetworkBusy || store.machine.state != .online)
                        if store.desktopNetwork["revision"]?.stringValue != nil {
                            Button("确认当前节点，结束待核对") { acknowledge = true }.disabled(store.desktopNetworkBusy || store.machine.state != .online)
                        }
                    }
                    if let message = store.desktopNetworkMessage { Text(message).font(.caption).foregroundColor(.orange) }
                    if let reason = store.desktopNetwork["reason"]?.stringValue { Text(reason).font(.caption).foregroundColor(.secondary) }
                    Text("切换只改变 v2rayN 默认节点；固定分流与独立代理不随之改变。切换期间可能短暂断线，回执丢失时先核对结果。")
                        .font(.caption).foregroundColor(.secondary)
                }
                Section("v2rayN 当前订阅组") {
                    TextField("搜索节点", text: $search)
                    if nodes.isEmpty {
                        if store.desktopNetworkBusy && store.desktopNetwork["nodes"] == nil {
                            ProgressView("正在读取电脑节点…")
                        } else {
                            Text(search.isEmpty ? "当前订阅组暂无节点。" : "没有匹配的节点。")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    }
                    ForEach(nodes) { item in
                        let node = item.data
                        Button {
                            selection = node
                        } label: {
                            HStack {
                                Text(node["name"]?.stringValue ?? "未命名节点")
                                Spacer()
                                if node["current"]?.boolValue == true { Text("当前").font(.caption) }
                            }
                        }.disabled(store.desktopNetworkBusy || store.desktopNetworkPending || store.machine.state != .online
                                   || store.desktopNetwork["canSwitch"]?.boolValue != true || node["selectable"]?.boolValue != true || node["current"]?.boolValue == true)
                    }
                }
            }
            .navigationTitle("电脑故障处理").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
            .confirmationDialog("切换电脑代理节点？", isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } }), titleVisibility: .visible) {
                Button("切换到 \(selection?["name"]?.stringValue ?? "所选节点")") {
                    if let id = selection?["id"]?.stringValue { Task { await store.switchDesktopNode(id) } }
                    selection = nil
                }
                Button("取消", role: .cancel) { selection = nil }
            } message: { Text("影响所有使用 v2rayN 默认节点的程序，可能使 RemoteAI 短暂重连。不会自动重发网页或 CLI 指令。") }
            .alert("接受当前检测到的节点状态？", isPresented: $acknowledge) {
                Button("确认当前状态") { Task { await store.acknowledgeDesktopNodeState() } }
                Button("取消", role: .cancel) {}
            } message: { Text("当前节点：\(store.desktopNetwork["currentNodeName"]?.stringValue ?? "未知")。仅在电脑确认上次操作结束且节点未再次变化时解除待核对，不会再次切换。") }
            .task(id: store.machine.state) {
                await store.refreshDesktopNetwork()
                if store.machine.state == .online && store.desktopNetworkPending {
                    await store.reconcileDesktopNodeSwitch()
                }
            }
        }.navigationViewStyle(.stack)
    }
}
