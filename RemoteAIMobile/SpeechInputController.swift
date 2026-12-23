import AVFoundation
import Combine
import Foundation
import Speech

enum SpeechInputLifecycleState: Equatable {
    case idle
    case requestingPermissions
    case recording
    case finishing
}

enum SpeechInputLifecycleEvent: Equatable {
    case startRequested
    case recordingStarted
    case finishRequested
    case stopRequested
    case permissionDenied
    case interrupted
}

struct SpeechInputLifecycleReducer {
    static func reduce(_ state: SpeechInputLifecycleState, event: SpeechInputLifecycleEvent) -> SpeechInputLifecycleState {
        switch event {
        case .startRequested:
            return state == .idle ? .requestingPermissions : state
        case .recordingStarted:
            return state == .requestingPermissions ? .recording : state
        case .finishRequested:
            return state == .recording ? .finishing : state
        case .stopRequested, .permissionDenied, .interrupted:
            return .idle
        }
    }
}

struct SpeechRecognitionCallbackDecision: Equatable {
    let shouldStop: Bool
    let shouldReportError: Bool

    static func evaluate(isFinal: Bool, hasError: Bool) -> SpeechRecognitionCallbackDecision {
        SpeechRecognitionCallbackDecision(
            shouldStop: isFinal || hasError,
            shouldReportError: hasError && !isFinal
        )
    }
}

@MainActor
final class SpeechInputController: ObservableObject {
    typealias RecognitionHandler = @MainActor (_ text: String?, _ isFinal: Bool, _ hasError: Bool) -> Void

    struct Capture {
        let finish: @MainActor () -> Void
        let close: @MainActor (_ cancelRecognition: Bool) -> Void
    }

    typealias CaptureFactory = @MainActor (_ receive: @escaping RecognitionHandler) throws -> Capture

    @Published private(set) var lifecycleState: SpeechInputLifecycleState = .idle
    @Published private(set) var errorMessage: String?
    var isBusy: Bool { lifecycleState != .idle }

    private lazy var audioEngine = AVAudioEngine()
    private lazy var recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
    private let makeCapture: CaptureFactory?
    private let finishTimeoutNanoseconds: UInt64
    private var capture: Capture?
    private var finishTask: Task<Void, Never>?
    private var lifecycleGeneration: UInt64 = 0
    private var interruptionObserver: NSObjectProtocol?

    init(makeCapture: CaptureFactory? = nil, finishTimeoutNanoseconds: UInt64 = 1_250_000_000) {
        self.makeCapture = makeCapture
        self.finishTimeoutNanoseconds = finishTimeoutNanoseconds
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw),
                  type == .began else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isBusy else { return }
                self.cancel()
                self.errorMessage = "语音输入已被系统中断，请重新开始。"
            }
        }
    }

    deinit {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
    }

    func dismissError() { errorMessage = nil }

    private func transition(_ event: SpeechInputLifecycleEvent) {
        lifecycleState = SpeechInputLifecycleReducer.reduce(lifecycleState, event: event)
    }

    func start(onTranscript: @escaping @MainActor (String) -> Void) {
        guard lifecycleState == .idle else { return }
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        errorMessage = nil
        transition(.startRequested)
        Task { [weak self] in
            await self?.prepareCapture(generation: generation, onTranscript: onTranscript)
        }
    }

    func finishInput() {
        if lifecycleState == .requestingPermissions {
            cancel()
            return
        }
        guard lifecycleState == .recording, let capture else { return }

        // End the microphone stream now, but leave the recognition task alive
        // to deliver the final text from audio it has already received.
        transition(.finishRequested)
        let generation = lifecycleGeneration
        let delay = finishTimeoutNanoseconds
        finishTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard let self, !Task.isCancelled, generation == self.lifecycleGeneration,
                  self.lifecycleState == .finishing else { return }
            self.endSession(cancelRecognition: true)
            self.errorMessage = "未收到最后一段听写结果，请检查已识别的文字。"
        }
        capture.finish()
    }

    func cancel() {
        guard isBusy else { return }
        endSession(cancelRecognition: true)
    }

    private func endSession(cancelRecognition: Bool) {
        lifecycleGeneration &+= 1
        finishTask?.cancel()
        finishTask = nil
        let active = capture
        capture = nil
        active?.close(cancelRecognition)
        transition(.stopRequested)
    }

    private func prepareCapture(generation: UInt64, onTranscript: @escaping @MainActor (String) -> Void) async {
        guard generation == lifecycleGeneration else { return }
        let receive: RecognitionHandler = { [weak self] text, isFinal, hasError in
            guard let self, generation == self.lifecycleGeneration,
                  self.lifecycleState == .recording || self.lifecycleState == .finishing else { return }
            if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onTranscript(text)
            }
            guard generation == self.lifecycleGeneration else { return }
            let decision = SpeechRecognitionCallbackDecision.evaluate(isFinal: isFinal, hasError: hasError)
            if decision.shouldStop {
                self.endSession(cancelRecognition: !isFinal)
                if decision.shouldReportError {
                    self.errorMessage = "语音识别已中断，请重试。"
                }
            }
        }

        do {
            if let makeCapture {
                capture = try makeCapture(receive)
            } else {
                let speechAuthorized = await requestSpeechAuthorization()
                guard generation == lifecycleGeneration else { return }
                guard speechAuthorized else {
                    errorMessage = "需要语音识别权限才能使用语音输入。"
                    transition(.permissionDenied)
                    return
                }
                let microphoneAuthorized = await requestMicrophoneAuthorization()
                guard generation == lifecycleGeneration else { return }
                guard microphoneAuthorized else {
                    errorMessage = "需要麦克风权限才能使用语音输入。"
                    transition(.permissionDenied)
                    return
                }
                guard let recognizer, recognizer.isAvailable else {
                    errorMessage = "当前语音识别暂不可用。"
                    transition(.interrupted)
                    return
                }
                capture = try openAppleCapture(recognizer: recognizer, receive: receive)
            }
            transition(.recordingStarted)
        } catch {
            endSession(cancelRecognition: true)
            errorMessage = "无法启动语音输入：\(error.localizedDescription)"
        }
    }

    private func openAppleCapture(recognizer: SFSpeechRecognizer,
                                  receive: @escaping RecognitionHandler) throws -> Capture {
        let session = AVAudioSession.sharedInstance()
        let engine = audioEngine
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        if #available(iOS 16.0, *) { request.addsPunctuation = true }
        var sessionActivated = false
        var tapInstalled = false
        var audioEnded = false
        let endAudio: @MainActor () -> Void = {
            guard !audioEnded else { return }
            audioEnded = true
            if engine.isRunning { engine.stop() }
            if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
            request.endAudio()
        }

        do {
            try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try session.setActive(true)
            sessionActivated = true
            let inputNode = engine.inputNode
            let format = inputNode.outputFormat(forBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak request] buffer, _ in
                request?.append(buffer)
            }
            tapInstalled = true
            engine.prepare()
            try engine.start()

            let task = recognizer.recognitionTask(with: request) { result, error in
                let text = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal == true
                let hasError = error != nil
                Task { @MainActor in receive(text, isFinal, hasError) }
            }
            return Capture(finish: {
                endAudio()
                task.finish()
            }, close: { cancelRecognition in
                endAudio()
                if cancelRecognition { task.cancel() }
                try? session.setActive(false, options: .notifyOthersOnDeactivation)
            })
        } catch {
            endAudio()
            if sessionActivated { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
            throw error
        }
    }

    private func requestSpeechAuthorization() async -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .authorized { return true }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private func requestMicrophoneAuthorization() async -> Bool {
        let session = AVAudioSession.sharedInstance()
        switch session.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                session.requestRecordPermission { granted in continuation.resume(returning: granted) }
            }
        @unknown default:
            return false
        }
    }
}
