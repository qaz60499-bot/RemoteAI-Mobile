import SwiftUI
import UIKit

// Keystrokes and speech partials stay local to this view. They must not trigger
// history conversion/grouping and long-message layout in CLIConversationView.
struct CLIConversationComposer: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let session: SessionDescriptor
    let active: Bool
    let online: Bool
    let stopping: Bool
    let deliveryUnknown: Bool
    let queuedCount: Int64
    @Binding var sending: Bool
    @State private var text = ""
    @State private var pendingSend: (id: UUID, text: String)?
    @StateObject private var speech = SpeechInputController()
    @State private var speechPrefix = ""
    @State private var visible = false

    private var unknownReceipt: Bool {
        pendingSend.map { store.commandStates[$0.id] == .unknown } ?? false
    }
    private var canSubmit: Bool {
        CLIComposerPolicy.canSubmit(text, controllable: true, online: online,
            busy: sending || stopping || speech.isRecording || speech.isStarting,
            deliveryUnknown: deliveryUnknown, hasPendingReceipt: unknownReceipt)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if runtime.kind == .cloudcode && !instance.isManagedCLI {
                Text("发送到原会话；若原终端要求确认，请在原终端批准。")
                    .font(.caption).foregroundColor(.secondary)
            }
            if queuedCount > 0 {
                Label("排队中：\(queuedCount) 条", systemImage: "clock")
                    .font(.caption).accessibilityIdentifier("CLIQueuedInstructions")
            }
            if speech.isRecording || speech.isStarting {
                Text(speech.isStarting ? "正在准备语音输入…" : "正在听写，结束后可编辑并发送")
                    .font(.caption).foregroundColor(.secondary)
            }
            HStack(alignment: .bottom) {
                Button {
                    if !speech.isRecording && !speech.isStarting { speechPrefix = text }
                    speech.toggle { transcript in
                        text = speechPrefix + (speechPrefix.isEmpty ? "" : "\n") + transcript
                    }
                } label: {
                    Image(systemName: speech.isRecording || speech.isStarting ? "stop.circle.fill" : "mic")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(speech.isRecording || speech.isStarting ? "结束语音输入" : "语音输入")
                .accessibilityIdentifier("CLIVoiceInput")
                .disabled(sending || stopping)
                CLIComposerInput(text: $text, submit: submitInstruction).frame(height: 64)
                    .disabled(speech.isRecording || speech.isStarting)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text("发送到当前会话").foregroundColor(.secondary)
                                .padding(.leading, 5).padding(.top, 8)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                Button(unknownReceipt ? "核对发送" : active ? "加入队列" : "发送", action: submitInstruction)
                    .frame(minWidth: 48, minHeight: 44).disabled(!canSubmit)
                    .accessibilityIdentifier("CLISendInstruction")
            }
        }.padding(.horizontal).padding(.vertical, 8)
        .alert("语音输入", isPresented: Binding(get: { speech.errorMessage != nil }, set: { if !$0 { speech.dismissError() } })) {
            Button("好") { speech.dismissError() }
        } message: { Text(speech.errorMessage ?? "") }
        .onAppear { visible = true }
        .onDisappear { visible = false; speech.stop() }
        .onChange(of: scenePhase) { if $0 != .active { speech.stop() } }
        .task {
            if let command = await store.pendingCLIReceipt(runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id) {
                pendingSend = (command.commandId, command.payload["text"]?.stringValue ?? "")
            }
        }
    }
    private func submitInstruction() {
        guard canSubmit else { return }
        let attempt = unknownReceipt ? pendingSend! : (id: UUID(), text: text)
        pendingSend = attempt
        sending = true
        Task {
            let accepted = await store.send(text: attempt.text, runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id, commandId: attempt.id)
            if accepted, text == attempt.text {
                text = ""
                if visible, scenePhase == .active {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
            }
            if store.commandStates[attempt.id] != .unknown { pendingSend = nil }
            sending = false
            if accepted {
                await store.loadSession(session.id, preferCache: false)
                _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "getSessionStatus")
            }
        }
    }
}

struct CLIMessageBody: View, Equatable {
    let text: String
    var monospaced = false
    @State private var showFullText = false
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.text == rhs.text && lhs.monospaced == rhs.monospaced }
    var body: some View {
        let clean = CLIConversationFormatter.cleanNaturalText(text)
        let large = MessageRenderingPolicy.isLarge(clean) || clean.count > 2000
        VStack(alignment: .leading, spacing: 6) {
            Text(large ? String(clean.prefix(2000)) : clean)
                .font(monospaced ? .system(.caption, design: .monospaced) : .body)
                .lineLimit(large ? 12 : nil).textSelection(.enabled)
            if large {
                Button("查看全文") { showFullText = true }.font(.caption).buttonStyle(.borderless)
            }
        }
        .sheet(isPresented: $showFullText) { TextSelectionSheet(text: clean, monospaced: monospaced) }
    }
}

struct CLISendRecordsView: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.dismiss) private var dismiss
    let sessionId: String
    var body: some View {
        NavigationView {
            List {
                Section {
                    Text("这里保留手机提交的正文与投递回执。入队回执不代表 CLI 已读取；实际收到的消息和回复会同步到对话。")
                        .font(.caption).foregroundColor(.secondary)
                }
                ForEach((store.cliSendRecords[sessionId] ?? []).reversed()) { record in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(record.label).font(.caption).foregroundColor(.secondary)
                        CLIMessageBody(text: record.text)
                        Text(CLIConversationFormatter.readableTime(record.createdAt)).font(.caption2)
                    }
                }
            }.navigationTitle("手机发送记录").navigationBarTitleDisplayMode(.inline)
                .refreshable { await store.refreshCLISendReceipts(sessionId) }
                .toolbar {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("刷新") { Task { await store.refreshCLISendReceipts(sessionId) } }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) { Button("完成") { dismiss() } }
                }
        }.task {
            await store.loadCLISendRecords(sessionId)
            await store.refreshCLISendReceipts(sessionId)
        }
    }
}
