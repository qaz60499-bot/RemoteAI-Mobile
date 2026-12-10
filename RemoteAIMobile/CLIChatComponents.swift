import SwiftUI
import UIKit
import UniformTypeIdentifiers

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
    @Binding var text: String
    @Binding var attachments: [PendingAttachment]
    let sendInstruction: (String, [PendingAttachment], UUID) async -> Bool
    var initialCommandId: UUID? = nil
    @State private var pendingSend: (id: UUID, text: String)?
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var attachmentError: String?
    @StateObject private var speech = SpeechInputController()
    @State private var speechPrefix = ""
    @State private var visible = false

    private var unknownReceipt: Bool {
        pendingSend.map { store.commandStates[$0.id] == .unknown } ?? false
    }
    private var canSubmit: Bool {
        CLIComposerPolicy.canSubmit(text, online: online,
            busy: sending || stopping || speech.isRecording || speech.isStarting,
            deliveryUnknown: deliveryUnknown, hasPendingReceipt: unknownReceipt,
            hasAttachments: !attachments.isEmpty)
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
            if let attachmentError {
                Text(attachmentError).font(.caption).foregroundColor(.red)
            }
            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachments) { attachment in
                            HStack(spacing: 5) {
                                Image(systemName: attachment.contentType.hasPrefix("image/") ? "photo" : "doc")
                                Text(attachment.name).font(.caption).lineLimit(1)
                                Button {
                                    attachments.removeAll { $0.id == attachment.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                                .disabled(sending)
                                .accessibilityLabel("Remove \(attachment.name)")
                            }
                            .padding(.horizontal, 9).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 10).fill(Color(.secondarySystemBackground)))
                        }
                    }
                    .padding(.horizontal, 4)
                }
            }
            HStack(alignment: .bottom) {
                Menu {
                    Button { showPhotoPicker = true } label: {
                        Label("从照片选择", systemImage: "photo.on.rectangle")
                    }
                    Button { showFilePicker = true } label: {
                        Label("选择文件", systemImage: "folder")
                    }
                } label: {
                    Image(systemName: "plus.circle").font(.title2).frame(width: 40, height: 44)
                }
                .disabled(sending || stopping || attachments.count >= 8)
                .accessibilityLabel("附件")
                .accessibilityIdentifier("CLIAttachments")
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
                    .disabled(sending || stopping || speech.isRecording || speech.isStarting)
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
        .sheet(isPresented: $showPhotoPicker) {
            PhotoLibraryAttachmentPicker(maxSelection: max(1, 8 - attachments.count)) { picked in
                appendAttachments(picked)
                showPhotoPicker = false
            }
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): appendFileURLs(urls)
            case .failure(let error): attachmentError = error.localizedDescription
            }
        }
        .onAppear { visible = true }
        .onDisappear { visible = false; speech.stop() }
        .onChange(of: scenePhase) { if $0 != .active { speech.stop() } }
        .task {
            if let initialCommandId, store.commandStates[initialCommandId] == .unknown {
                pendingSend = (initialCommandId, text)
                return
            }
            if let command = await store.pendingCLIReceipt(runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id) {
                pendingSend = (command.commandId, command.payload["text"]?.stringValue ?? "")
            }
        }
    }
    private func submitInstruction() {
        guard canSubmit else { return }
        let attempt = unknownReceipt ? pendingSend! : (id: UUID(), text: text)
        let attemptAttachments = attachments
        pendingSend = attempt
        sending = true
        Task {
            let accepted = await sendInstruction(attempt.text, attemptAttachments, attempt.id)
            if accepted, text == attempt.text {
                text = ""
                attachments.removeAll()
                if visible, scenePhase == .active {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
            }
            if store.commandStates[attempt.id] != .unknown { pendingSend = nil }
            sending = false
            if accepted, !instance.isManagedCLI {
                // Native desktop sends have no RemoteAI message event until the
                // original CLI accepts the instruction. One status refresh imports
                // that echo; managed sends already arrive through the live event stream.
                _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "getSessionStatus")
            }
        }
    }

    private func appendAttachments(_ incoming: [PendingAttachment]) {
        var merged = attachments
        for attachment in incoming {
            guard merged.count < 8 else { attachmentError = "一次最多添加 8 个附件。"; break }
            guard attachment.sizeBytes > 0 && attachment.sizeBytes <= 20 * 1024 * 1024 else {
                attachmentError = "附件 \(attachment.name) 超过 20MB，未添加。"
                continue
            }
            merged.append(attachment)
        }
        attachments = merged
        if !incoming.isEmpty { attachmentError = nil }
    }

    private func appendFileURLs(_ urls: [URL]) {
        var loaded: [PendingAttachment] = []
        for url in urls.prefix(max(0, 8 - attachments.count)) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .nameKey, .contentTypeKey])
                if let size = values.fileSize, size > 20 * 1024 * 1024 {
                    attachmentError = "附件 \(values.name ?? url.lastPathComponent) 超过 20MB，未添加。"
                    continue
                }
                let data = try Data(contentsOf: url, options: [.mappedIfSafe])
                let contentType = values.contentType?.preferredMIMEType
                    ?? UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
                    ?? "application/octet-stream"
                loaded.append(PendingAttachment(name: values.name ?? url.lastPathComponent,
                                                contentType: contentType, data: data))
            } catch {
                attachmentError = "读取文件失败：\(url.lastPathComponent)"
            }
        }
        appendAttachments(loaded)
    }
}

struct CLIMessageBody: View, Equatable {
    let text: String
    var monospaced = false
    @State private var showFullText = false
    @State private var expandedSource: String?
    @State private var expandedText: String?
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.text == rhs.text && lhs.monospaced == rhs.monospaced }
    var body: some View {
        // Streaming transcripts can grow to many megabytes. Keep body evaluation
        // bounded; full cleanup is deferred off the main actor until explicitly opened.
        let preview = CLIMessageRenderPolicy.preview(text)
        let large = preview.isLarge
        let fullText = expandedSource != nil ? (expandedText ?? preview.text) : preview.text
        VStack(alignment: .leading, spacing: 6) {
            Text(large ? String(preview.text.suffix(2000)) : preview.text)
                .font(monospaced ? .system(.caption, design: .monospaced) : .body)
                .lineLimit(large ? 12 : nil).textSelection(.enabled)
            if large && !showFullText {
                Button("查看全文") {
                    expandedSource = nil
                    expandedText = nil
                    showFullText = true
                }.font(.caption).buttonStyle(.borderless)
            }
        }
        .task(id: showFullText) {
            guard showFullText else { return }
            let source = text
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            let rendered = await Task.detached(priority: .userInitiated) {
                CLIConversationFormatter.cleanNaturalText(source)
            }.value
            guard !Task.isCancelled, text == source, showFullText else { return }
            expandedSource = source
            expandedText = rendered
        }
        .sheet(isPresented: $showFullText) { TextSelectionSheet(text: fullText, monospaced: monospaced) }
    }
}

enum CLIMessageRenderPolicy {
    struct Preview {
        let text: String
        let isLarge: Bool
    }

    static func preview(_ source: String, characterLimit: Int = 6000) -> Preview {
        let bounded = String(source.suffix(max(1, characterLimit)))
        let cleaned = CLIConversationFormatter.cleanNaturalText(bounded)
        return Preview(text: cleaned, isLarge: source.utf8.prefix(4001).count > 4000 || cleaned.count > 2000)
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
