import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct CLIComposerAttempt {
    let id: UUID
    let text: String
    let attachments: [PendingAttachment]
    var ownsDraft = true
}

final class CLIComposerDraft: ObservableObject {
    @Published var text = "" { didSet { touched = true } }
    @Published var attachments: [PendingAttachment] = [] { didSet { touched = true } }
    @Published var pendingSend: CLIComposerAttempt?
    private var touched = false

    func restoreFailedText(_ saved: String) {
        guard !touched, pendingSend == nil, text.isEmpty, attachments.isEmpty, !saved.isEmpty else { return }
        text = saved
    }

    var matchesPendingInput: Bool {
        guard let pendingSend, pendingSend.ownsDraft else { return false }
        return text == pendingSend.text && attachments.map(\.id) == pendingSend.attachments.map(\.id)
    }

    func nextAttempt(retryingUpload: Bool = false) -> CLIComposerAttempt {
        if let pendingSend, !retryingUpload || matchesPendingInput { return pendingSend }
        return CLIComposerAttempt(id: UUID(), text: text, attachments: attachments)
    }

    @MainActor
    func prepareAttempt(committing editor: CLIComposerInput.Editor?, retryingUpload: Bool,
                        canSubmit: () -> Bool) -> CLIComposerAttempt? {
        guard canSubmit() else { return nil }
        if let editor {
            guard let committed = editor.committedText(fallingBackTo: text) else { return nil }
            if text != committed { text = committed }
            guard canSubmit() else { return nil }
        }
        return nextAttempt(retryingUpload: retryingUpload)
    }

    @discardableResult
    func finish(accepted: Bool, state: CommandState?) -> Bool {
        if accepted { return settle(.completed) }
        if state == .unknown { return false }
        return settle(state == .completed || state == .queued ? state : .failed)
    }

    @discardableResult
    func settle(_ state: CommandState?) -> Bool {
        guard let attempt = pendingSend, state == .completed || state == .queued || state == .failed else { return false }
        let clear = state != .failed && matchesPendingInput
        pendingSend = nil
        if state == .failed && !attempt.ownsDraft { restoreFailedText(attempt.text) }
        guard clear else { return false }
        text = ""
        attachments.removeAll()
        return true
    }
}

// Keystrokes and speech partials stay local to this view. They must not trigger
// history conversion/grouping and long-message layout in CLIConversationView.
struct CLIConversationComposer: View {
    @EnvironmentObject var store: WorkspaceStore
    @Environment(\.scenePhase) private var scenePhase
    let runtime: RuntimeDescriptor
    let instance: InstanceDescriptor
    let session: SessionDescriptor
    let preparingNativeInput: Bool
    let active: Bool
    let online: Bool
    let stopping: Bool
    let deliveryUnknown: Bool
    let queuedCount: Int64
    @Binding var sending: Bool
    @ObservedObject var draft: CLIComposerDraft
    let restoreSavedDraft: Bool
    let sendInstruction: (String, [PendingAttachment], UUID) async -> Bool
    @State private var checkingReceipt = true
    @State private var showPhotoPicker = false
    @State private var showFilePicker = false
    @State private var attachmentError: String?
    @StateObject private var speech = SpeechInputController()
    @State private var visible = false
    @State private var inputEditor = CLIComposerInput.Editor()

    private var pendingState: CommandState? { draft.pendingSend.flatMap { store.commandStates[$0.id] } }
    private var waitingForSend: Bool { sending || store.dispatchedCLISends[session.id] != nil }
    private var interruptedUpload: Bool {
        guard let attempt = draft.pendingSend else { return false }
        return store.interruptedCLIUploads[session.id] == attempt.id
    }
    private var unknownReceipt: Bool { pendingState == .unknown && !interruptedUpload }
    private var submitLabel: String {
        if unknownReceipt { return "核对发送" }
        if interruptedUpload && draft.matchesPendingInput { return "重试发送" }
        return active ? "加入队列" : "发送"
    }
    private var canSubmit: Bool {
        CLIComposerPolicy.canSubmit(draft.text, online: online,
            busy: preparingNativeInput || checkingReceipt || waitingForSend || stopping || speech.isBusy || (draft.pendingSend != nil && pendingState != .unknown),
            deliveryUnknown: deliveryUnknown, hasPendingReceipt: unknownReceipt,
            hasAttachments: !draft.attachments.isEmpty)
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if preparingNativeInput {
                Label("等待 Windows CLI 就绪…", systemImage: "clock")
                    .font(.caption).foregroundColor(.secondary)
            }
            if runtime.kind == .cloudcode && !instance.isManagedCLI {
                Text("发送到原会话；若原终端要求确认，请在原终端批准。")
                    .font(.caption).foregroundColor(.secondary)
            }
            if queuedCount > 0 {
                Label("排队中：\(queuedCount) 条", systemImage: "clock")
                    .font(.caption).accessibilityIdentifier("CLIQueuedInstructions")
            }
            if let speechStatus {
                Text(speechStatus).font(.caption).foregroundColor(.secondary)
            }
            if let attachmentError {
                Text(attachmentError).font(.caption).foregroundColor(.red)
            }
            if let speechError = speech.errorMessage {
                ErrorBanner(text: speechError) { speech.dismissError() }
            }
            if !draft.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(draft.attachments) { attachment in
                            HStack(spacing: 5) {
                                Image(systemName: attachment.contentType.hasPrefix("image/") ? "photo" : "doc")
                                Text(attachment.name).font(.caption).lineLimit(1)
                                Button {
                                    draft.attachments.removeAll { $0.id == attachment.id }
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
                .disabled(sending || stopping || draft.attachments.count >= 8)
                .accessibilityLabel("附件")
                .accessibilityIdentifier("CLIAttachments")
                Button(action: toggleVoiceInput) {
                    Image(systemName: speech.lifecycleState == .finishing ? "hourglass" : (speech.isBusy ? "stop.circle.fill" : "mic"))
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(speech.lifecycleState == .finishing ? "正在完成听写" : (speech.isBusy ? "结束语音输入" : "语音输入"))
                .accessibilityIdentifier("CLIVoiceInput")
                .disabled(speech.lifecycleState == .finishing || (!speech.isBusy && (sending || stopping)))
                CLIComposerInput(text: $draft.text,
                                 enabled: !(sending || stopping || speech.isBusy),
                                 editor: inputEditor, submit: { submitInstruction() }).frame(height: 64)
                    .overlay(alignment: .topLeading) {
                        if draft.text.isEmpty {
                            Text("发送到当前会话").foregroundColor(.secondary)
                                .padding(.leading, 5).padding(.top, 8)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                Button(submitLabel) { submitInstruction(committing: inputEditor) }
                    .frame(minWidth: 48, minHeight: 44).disabled(!canSubmit)
                    .accessibilityIdentifier("CLISendInstruction")
                    .opacity(waitingForSend ? 0 : 1)
                    .overlay { if waitingForSend { ProgressView().accessibilityLabel("正在提交") } }
            }
        }.padding(.horizontal).padding(.vertical, 8)
        .sheet(isPresented: $showPhotoPicker) {
            PhotoLibraryAttachmentPicker(maxSelection: max(1, 8 - draft.attachments.count)) { picked in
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
        .onDisappear { visible = false; speech.cancel() }
        .onChange(of: scenePhase) { if $0 != .active { speech.cancel() } }
        .onChange(of: pendingState) { state in
            if !sending { draft.settle(state) }
        }
        .task(id: store.dispatchedCLISends[session.id]) {
            checkingReceipt = true
            defer { if !Task.isCancelled { checkingReceipt = false } }
            guard !sending else { return }
            draft.settle(pendingState)
            guard draft.pendingSend == nil else { return }
            let command = await store.pendingCLIReceipt(runtimeId: runtime.id, instanceId: instance.id, sessionId: session.id)
            guard !Task.isCancelled, !sending, draft.pendingSend == nil else { return }
            if let command {
                let state = store.commandStates[command.commandId]
                if state == .unknown || state == .executing {
                    draft.pendingSend = CLIComposerAttempt(id: command.commandId, text: command.payload["text"]?.stringValue ?? "", attachments: [], ownsDraft: false)
                }
            } else if restoreSavedDraft {
                let text = await store.draft(sessionId: session.id)
                if !Task.isCancelled && !sending { draft.restoreFailedText(text) }
            }
        }
    }
    private var speechStatus: String? {
        switch speech.lifecycleState {
        case .idle: return nil
        case .requestingPermissions: return "正在准备语音输入…"
        case .recording: return "正在听写，结束后可编辑并发送"
        case .finishing: return "正在完成听写…"
        }
    }

    private func toggleVoiceInput() {
        if speech.isBusy {
            speech.finishInput()
            return
        }
        guard !sending, !stopping,
              let prefix = inputEditor.committedText(fallingBackTo: draft.text) else { return }
        if draft.text != prefix { draft.text = prefix }
        speech.start { [draft] transcript in
            draft.text = prefix + (prefix.isEmpty ? "" : "\n") + transcript
        }
    }

    private func submitInstruction(committing editor: CLIComposerInput.Editor? = nil) {
        guard let attempt = draft.prepareAttempt(committing: unknownReceipt ? nil : editor,
                                                 retryingUpload: interruptedUpload,
                                                 canSubmit: { canSubmit }) else { return }
        draft.pendingSend = attempt
        sending = true
        Task { @MainActor in
            let accepted = await sendInstruction(attempt.text, attempt.attachments, attempt.id)
            let state = store.commandStates[attempt.id]
            let pendingAttemptMatches = draft.pendingSend?.id == attempt.id
            let inputMatches = draft.matchesPendingInput
            let clearedDraft = pendingAttemptMatches && draft.finish(accepted: accepted, state: state)
#if DEBUG
            DiagnosticsLog.shared.record("cli_composer_send_settled", fields: [
                "commandId": attempt.id.uuidString,
                "accepted": String(accepted),
                "state": state.map { String(describing: $0) } ?? "none",
                "pendingAttemptMatches": String(pendingAttemptMatches),
                "inputMatches": String(inputMatches),
                "clearedDraft": String(clearedDraft),
                "draftLength": String(draft.text.utf16.count)
            ])
#endif
            sending = false
            if clearedDraft, visible, scenePhase == .active {
                Task { @MainActor in
                    await Task.yield()
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                }
            }
            if accepted, !instance.isManagedCLI {
                // Native desktop sends have no RemoteAI message event until the
                // original CLI accepts the instruction. One status refresh imports
                // that echo; managed sends already arrive through the live event stream.
                _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: session.id, action: "getSessionStatus")
            }
        }
    }

    private func appendAttachments(_ incoming: [PendingAttachment]) {
        var merged = draft.attachments
        for attachment in incoming {
            guard merged.count < 8 else { attachmentError = "一次最多添加 8 个附件。"; break }
            guard attachment.sizeBytes > 0 && attachment.sizeBytes <= 20 * 1024 * 1024 else {
                attachmentError = "附件 \(attachment.name) 超过 20MB，未添加。"
                continue
            }
            merged.append(attachment)
        }
        draft.attachments = merged
        if !incoming.isEmpty { attachmentError = nil }
    }

    private func appendFileURLs(_ urls: [URL]) {
        var loaded: [PendingAttachment] = []
        for url in urls.prefix(max(0, 8 - draft.attachments.count)) {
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
