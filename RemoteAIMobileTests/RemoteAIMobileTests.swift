import XCTest
import Security
import Combine
@testable import RemoteAIMobile

final class RemoteAIMobileTests: XCTestCase {
    @MainActor
    func testManualWebResyncRequiresFreshProviderReadAndImportsMissingAssistant() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 2)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))
        await store.refreshSessions(runtime: runtime, instance: instance)
        await store.loadSession("photo-upload")
        let foregroundPreference = await mock.lastPreferCacheValue("loadRecentMessages")
        XCTAssertNil(foregroundPreference, "Ordinary opening keeps the existing cache-first wire behavior")
        let originalIds = Set(store.messagesBySession["photo-upload", default: []].map(\.id))
        let sendsBefore = await mock.actionAttemptCount("sendMessage")
        await mock.appendHistoryMessage(ServerMessage(
            messageId: "provider-missing-assistant", sessionId: "photo-upload", role: "assistant",
            content: "Previously absent Provider Assistant body", externalId: "provider-missing-assistant-uuid",
            createdAt: Date().addingTimeInterval(-15)
        ))

        await store.recoverWebChat("photo-upload", operation: "resync")

        let manualPreference = await mock.lastPreferCacheValue("loadRecentMessages")
        let sendsAfter = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(manualPreference, false, "Manual sync must wait for Windows Provider reconciliation")
        let messages = store.messagesBySession["photo-upload", default: []]
        XCTAssertTrue(originalIds.isSubset(of: Set(messages.map(\.id))))
        XCTAssertEqual(messages.filter { $0.id == "provider-missing-assistant" }.count, 1)
        XCTAssertEqual(messages.first { $0.id == "provider-missing-assistant" }?.text, "Previously absent Provider Assistant body")
        XCTAssertEqual(sendsAfter, sendsBefore, "History recovery cannot send or resend a message")
        await store.suspend()
    }

    @MainActor
    func testManualWebResyncPreservesProviderReadFailureInsteadOfTryingOlderCache() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 2)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))
        await store.refreshSessions(runtime: runtime, instance: instance)
        await store.loadSession("photo-upload")
        let originalIds = Set(store.messagesBySession["photo-upload", default: []].map(\.id))
        let olderBefore = await mock.actionAttemptCount("loadMessagesBefore")
        let sendsBefore = await mock.actionAttemptCount("sendMessage")
        await mock.failNextAction("loadRecentMessages")

        await store.recoverWebChat("photo-upload", operation: "resync")

        let manualPreference = await mock.lastPreferCacheValue("loadRecentMessages")
        let olderAfter = await mock.actionAttemptCount("loadMessagesBefore")
        let sendsAfter = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(manualPreference, false)
        XCTAssertEqual(Set(store.messagesBySession["photo-upload", default: []].map(\.id)), originalIds)
        XCTAssertEqual(olderAfter, olderBefore, "An older-page warning cannot conceal a failed recent Provider read")
        XCTAssertEqual(sendsAfter, sendsBefore)
        XCTAssertTrue(store.webChatRecoveryNotesBySession["photo-upload"]?.contains("MOCK_ACTION_FAILURE") == true)
        await store.suspend()
    }

    func testStreamingRowComposerFocusInvalidatesEquality() {
        // A reused equatable row must receive fresh focus state; otherwise its
        // scroll callback can keep following the tail during keyboard entry.
        let message = ServerMessage(
            messageId: "focus-row", sessionId: "focus-session",
            role: "assistant", content: "streaming body",
            externalId: nil, createdAt: Date()
        ).chatMessage
        let stream = AssistantStream(id: "focus-stream", revision: 0, text: "stream")
        let unfocused = AssistantStreamRow(stream: stream, message: message, isComposerFocused: false)
        let focused = AssistantStreamRow(stream: stream, message: message, isComposerFocused: true)
        XCTAssertNotEqual(unfocused, focused, "Focus transition must invalidate stream row")
        XCTAssertEqual(unfocused, AssistantStreamRow(stream: stream, message: message, isComposerFocused: false))
    }


    func testOlderHistoryProofWireDoesNotCertifyShortWebCache() throws {
        let one = ServerMessage(
            messageId: "older-history-one", sessionId: "same-chat",
            role: "user", content: "Older original body",
            externalId: "123e4567-e89b-42d3-a456-426614174000", createdAt: Date()
        )
        let wire = try JSONValue.encode([one])
        let legacy = try OlderHistoryProofCodec.decode(wire, runtimeId: "runtime.web", limit: 40)
        XCTAssertEqual(legacy.items.count, 1)
        XCTAssertTrue(legacy.hasMore, "A short legacy cache page must not certify the Provider archive start")
        XCTAssertNil(legacy.serverStartProven)

        let unproven: JSONValue = .object([
            "historyProofVersion": .number(1),
            "items": wire, "hasMore": .bool(true), "serverStartProven": .bool(false)
        ])
        let pending = try OlderHistoryProofCodec.decode(unproven, runtimeId: "runtime.web", limit: 40)
        XCTAssertEqual(pending.items.count, 1)
        XCTAssertTrue(pending.hasMore)
        XCTAssertEqual(pending.serverStartProven, false)

        let proven: JSONValue = .object([
            "historyProofVersion": .number(1),
            "items": wire, "hasMore": .bool(false), "serverStartProven": .bool(true)
        ])
        let complete = try OlderHistoryProofCodec.decode(proven, runtimeId: "runtime.web", limit: 40)
        XCTAssertEqual(complete.items.count, 1)
        XCTAssertFalse(complete.hasMore)
        XCTAssertEqual(complete.serverStartProven, true)
        XCTAssertEqual(complete.items[0].text, "Older original body")
    }

    func testOlderHistoryProofWireRejectsUnverifiedTerminalAndMalformedMetadata() throws {
        let empty: JSONValue = .array([])
        XCTAssertThrowsError(try OlderHistoryProofCodec.decode(empty, runtimeId: "runtime.web", limit: 40)) { error in
            guard let transportError = error as? TransportError else {
                XCTFail("Unverified Web terminal must fail with an actionable Provider error")
                return
            }
            switch transportError {
            case .remote(let code, _): XCTAssertEqual(code, "WEB_SELECTOR_FAILED")
            default: XCTFail("Expected a retryable Web history source error")
            }
        }
        let verifiedEmpty: JSONValue = .object([
            "historyProofVersion": .number(1),
            "items": empty, "hasMore": .bool(false), "serverStartProven": .bool(true)
        ])
        let terminal = try OlderHistoryProofCodec.decode(verifiedEmpty, runtimeId: "runtime.web", limit: 40)
        XCTAssertFalse(terminal.hasMore)
        XCTAssertEqual(terminal.serverStartProven, true)

        let unprovenEmpty: JSONValue = .object([
            "historyProofVersion": .number(1),
            "items": empty, "hasMore": .bool(true), "serverStartProven": .bool(false)
        ])
        XCTAssertThrowsError(try OlderHistoryProofCodec.decode(unprovenEmpty, runtimeId: "runtime.web", limit: 40))
        let contradictory: JSONValue = .object([
            "historyProofVersion": .number(1),
            "items": empty, "hasMore": .bool(false), "serverStartProven": .bool(false)
        ])
        XCTAssertThrowsError(try OlderHistoryProofCodec.decode(contradictory, runtimeId: "runtime.web", limit: 40))
        let falseString: JSONValue = .object([
            "historyProofVersion": .number(1),
            "items": empty, "hasMore": .bool(false), "serverStartProven": .string("true")
        ])
        XCTAssertThrowsError(try OlderHistoryProofCodec.decode(falseString, runtimeId: "runtime.web", limit: 40))
        let nonWeb = try OlderHistoryProofCodec.decode(empty, runtimeId: "runtime.codex", limit: 40)
        XCTAssertFalse(nonWeb.hasMore, "Unrelated runtimes must retain their existing paging semantics")
    }

    @MainActor
    func testRunningWebHistoricalAssistantDoesNotTerminateTheCurrentGeneration() {
        XCTAssertTrue(WorkspaceStore.isRunningWebHistoricalAssistantEvent(
            runtimeId: "runtime.web", source: "chatgpt-web-bound-running-historical-sync"
        ))
        XCTAssertFalse(WorkspaceStore.isRunningWebHistoricalAssistantEvent(
            runtimeId: "runtime.web", source: "chatgpt-web-dom-sync"
        ))
        XCTAssertFalse(WorkspaceStore.isRunningWebHistoricalAssistantEvent(
            runtimeId: "runtime.web", source: nil
        ))
        XCTAssertFalse(WorkspaceStore.isRunningWebHistoricalAssistantEvent(
            runtimeId: "runtime.codex", source: "chatgpt-web-bound-running-historical-sync"
        ))
    }

    @MainActor
    func testRecoveredHistoricalAssistantDoesNotMarkCoalescedRunningWebChatIdle() {
        XCTAssertFalse(WorkspaceStore.shouldCoalesceAssistantAsTerminal(
            runtimeId: "runtime.web", role: "assistant",
            source: "chatgpt-web-bound-running-historical-sync"
        ), "An older Assistant backfilled during a Running Web Chat is not its final")
        XCTAssertTrue(WorkspaceStore.shouldCoalesceAssistantAsTerminal(
            runtimeId: "runtime.web", role: "assistant", source: "chatgpt-web-dom-sync"
        ), "Ordinary Web Assistant completion remains terminal")
        XCTAssertTrue(WorkspaceStore.shouldCoalesceAssistantAsTerminal(
            runtimeId: "runtime.codex", role: "assistant",
            source: "chatgpt-web-bound-running-historical-sync"
        ), "The exception must stay scoped to Web runtime")
        XCTAssertFalse(WorkspaceStore.shouldCoalesceAssistantAsTerminal(
            runtimeId: "runtime.web", role: "user", source: "chatgpt-web-dom-sync"
        ))
        XCTAssertFalse(WorkspaceStore.shouldCoalesceAssistantAsTerminal(
            runtimeId: "runtime.web", role: nil, source: nil
        ))
    }

    @MainActor
    func testActiveSparseWebHistoryRetryHasStrictBackoffAndStopsWhenHealthy() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let firstRead = now.addingTimeInterval(-16)
        XCTAssertTrue(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: true, transcriptCount: 0,
            lastSuccessfulHistoryAt: firstRead, lastRetryAt: nil, retryCount: 0, now: now
        ), "Successful empty history is incomplete during Running")
        XCTAssertTrue(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: true, transcriptCount: 1,
            lastSuccessfulHistoryAt: firstRead, lastRetryAt: nil, retryCount: 0, now: now
        ), "Only the latest user turn still requires historical recovery")
        XCTAssertFalse(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: true, transcriptCount: 0,
            lastSuccessfulHistoryAt: now.addingTimeInterval(-14), lastRetryAt: nil, retryCount: 0, now: now
        ), "No busy-loop history polling during healthy streaming")
        XCTAssertFalse(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: true, transcriptCount: 1,
            lastSuccessfulHistoryAt: now.addingTimeInterval(-120), lastRetryAt: now.addingTimeInterval(-29),
            retryCount: 1, now: now
        ))
        XCTAssertTrue(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: true, transcriptCount: 1,
            lastSuccessfulHistoryAt: now.addingTimeInterval(-120), lastRetryAt: now.addingTimeInterval(-31),
            retryCount: 1, now: now
        ))
        XCTAssertFalse(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: true, transcriptCount: 0,
            lastSuccessfulHistoryAt: now.addingTimeInterval(-120), lastRetryAt: now.addingTimeInterval(-59),
            retryCount: 2, now: now
        ))
        XCTAssertTrue(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: true, transcriptCount: 0,
            lastSuccessfulHistoryAt: now.addingTimeInterval(-120), lastRetryAt: now.addingTimeInterval(-61),
            retryCount: 2, now: now
        ))
        for (web, active, count, attempts) in [
            (false, true, 0, 0), (true, false, 0, 0),
            (true, true, 2, 0), (true, true, 0, 3)
        ] {
            XCTAssertFalse(WorkspaceStore.sparseWebHistoryRetryDue(
                isWeb: web, isActive: active, transcriptCount: count,
                lastSuccessfulHistoryAt: now.addingTimeInterval(-120),
                lastRetryAt: now.addingTimeInterval(-120), retryCount: attempts, now: now
            ), "Non-Web, terminal, healthy or exhausted histories must not retry")
        }
        XCTAssertFalse(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: true, transcriptCount: 0,
            lastSuccessfulHistoryAt: nil, lastRetryAt: nil, retryCount: 0, now: now
        ), "Failed initial read follows the existing recovery path")
    }

    @MainActor
    func testIdleWebHistoryWithUnansweredLastUserRetriesOnlyThreeTimes() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldRead = now.addingTimeInterval(-180)
        XCTAssertTrue(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: false, transcriptCount: 9, lastTranscriptRoleIsUser: true,
            lastSuccessfulHistoryAt: oldRead, lastRetryAt: nil, retryCount: 0, now: now
        ), "A previously successful idle history ending in a user row may be missing its Assistant")
        XCTAssertFalse(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: false, transcriptCount: 9, lastTranscriptRoleIsUser: true,
            lastSuccessfulHistoryAt: oldRead, lastRetryAt: now.addingTimeInterval(-29), retryCount: 1, now: now
        ), "Retries must not overload the browser")
        XCTAssertTrue(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: false, transcriptCount: 9, lastTranscriptRoleIsUser: true,
            lastSuccessfulHistoryAt: oldRead, lastRetryAt: now.addingTimeInterval(-31), retryCount: 1, now: now
        ))
        XCTAssertTrue(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: false, transcriptCount: 9, hasAssistantGap: true,
            lastSuccessfulHistoryAt: oldRead, lastRetryAt: nil, retryCount: 0, now: now
        ), "Older missing Assistant replies must retry even if the newest turn is complete")
        XCTAssertFalse(WorkspaceStore.sparseWebHistoryRetryDue(
            isWeb: true, isActive: false, transcriptCount: 9, hasAssistantGap: true,
            lastSuccessfulHistoryAt: oldRead, lastRetryAt: oldRead, retryCount: 3, now: now
        ))
        for (web, lastUser, count, attempts) in [
            (true, false, 9, 0), (false, true, 9, 0), (true, true, 9, 3)
        ] {
            XCTAssertFalse(WorkspaceStore.sparseWebHistoryRetryDue(
                isWeb: web, isActive: false, transcriptCount: count, lastTranscriptRoleIsUser: lastUser,
                lastSuccessfulHistoryAt: oldRead, lastRetryAt: oldRead, retryCount: attempts, now: now
            ), "Never re-read a healthy, non-Web, or exhausted idle transcript")
        }
    }

    func testExistingWebTabEnterRestoresChatAndProjectWithoutCreatingAnything() async throws {
        let mock = MockTransport(historyCount: 0)
        try await mock.connect()
        let tabs = try await mock.listOpenWebTabs(machineId: "my-pc")
        XCTAssertEqual(tabs.count, 2)

        let selectedChat = try await mock.enterOpenWebTab(machineId: "my-pc", tab: tabs[0])
        XCTAssertEqual(selectedChat.tabId, tabs[0].tabId)
        XCTAssertEqual(selectedChat.conversation?.localConversationId, "webconv-project-1")
        XCTAssertNil(selectedChat.project)

        let selectedProject = try await mock.enterOpenWebTab(machineId: "my-pc", tab: tabs[1])
        XCTAssertEqual(selectedProject.project?.projectAlias, "g-p-remoteai")
        XCTAssertNil(selectedProject.conversation)
        let createAttempts = await mock.actionAttemptCount("createConversation")
        XCTAssertEqual(createAttempts, 0, "Opening an existing Chrome tab must not create a Chat")
    }

    func testWebTabEnterRejectsStaleCanonicalURLWithoutMutatingChrome() async throws {
        let mock = MockTransport(historyCount: 0)
        try await mock.connect()
        let tabs = try await mock.listOpenWebTabs(machineId: "my-pc")
        let tab = try XCTUnwrap(tabs.first)
        let stale = OpenWebTab(tabId: tab.tabId, title: tab.title,
            canonicalUrl: "https://chatgpt.com/c/stale", active: tab.active,
            loading: tab.loading, kind: tab.kind, sessionId: tab.sessionId,
            busy: tab.busy)
        do {
            _ = try await mock.enterOpenWebTab(machineId: "my-pc", tab: stale)
            XCTFail("Stale tab identity must not open another conversation")
        } catch let error as TransportError {
            guard case .remote(let code, _) = error else {
                return XCTFail("Expected rejected browser binding")
            }
            XCTAssertEqual(code, "BROWSER_BINDING_MISSING")
        }
        let createAttempts = await mock.actionAttemptCount("createConversation")
        XCTAssertEqual(createAttempts, 0)
    }

    @MainActor
    func testUnavailableWebTabInventoryDoesNotPretendChromeHasZeroTabs() async throws {
        let store = WorkspaceStore(transport: MockTransport(historyCount: 0), cache: try SQLiteStore.inMemory())
        store.machine.state = .offline
        await store.refreshOpenWebTabs()
        XCTAssertFalse(store.hasLoadedOpenWebTabs)
        XCTAssertTrue(store.openWebTabsInventoryUnverified)
        XCTAssertNotNil(store.errors["web.tabs"])
        XCTAssertTrue(store.errors["web.tabs"]?.contains("无法确认") == true)
    }

    func testSpeechInputLifecyclePermissionAndInterruptionStateMachine() {
        var state: SpeechInputLifecycleState = .idle
        state = SpeechInputLifecycleReducer.reduce(state, event: .startRequested)
        XCTAssertEqual(state, .requestingPermissions)
        state = SpeechInputLifecycleReducer.reduce(state, event: .permissionDenied)
        XCTAssertEqual(state, .idle, "Denied permissions must return voice input to an interactive idle composer")

        state = SpeechInputLifecycleReducer.reduce(state, event: .startRequested)
        state = SpeechInputLifecycleReducer.reduce(state, event: .recordingStarted)
        XCTAssertEqual(state, .recording)
        state = SpeechInputLifecycleReducer.reduce(state, event: .interrupted)
        XCTAssertEqual(state, .idle, "Backgrounding or recognition interruption must not leave the composer stuck recording")

        state = SpeechInputLifecycleReducer.reduce(state, event: .startRequested)
        state = SpeechInputLifecycleReducer.reduce(state, event: .stopRequested)
        XCTAssertEqual(state, .idle, "Repeated user stop must remain idempotent")
        state = SpeechInputLifecycleReducer.reduce(state, event: .stopRequested)
        XCTAssertEqual(state, .idle)
    }

    func testSpeechRecognitionCallbackStopsOnPartialResultWithTerminalError() {
        let partialFailure = SpeechRecognitionCallbackDecision.evaluate(isFinal: false, hasError: true)
        XCTAssertTrue(partialFailure.shouldStop, "A terminal recognition error must stop audio even when the callback also carries a partial transcript")
        XCTAssertTrue(partialFailure.shouldReportError)

        let finalSuccessWithTrailingError = SpeechRecognitionCallbackDecision.evaluate(isFinal: true, hasError: true)
        XCTAssertTrue(finalSuccessWithTrailingError.shouldStop)
        XCTAssertFalse(finalSuccessWithTrailingError.shouldReportError, "A final transcript should win over a trailing recognizer error")

        let partialSuccess = SpeechRecognitionCallbackDecision.evaluate(isFinal: false, hasError: false)
        XCTAssertFalse(partialSuccess.shouldStop)
        XCTAssertFalse(partialSuccess.shouldReportError)
    }

    @MainActor
    func testDetailedChatGPTWebProcessStagesRemainVisible() throws {
        let store = WorkspaceStore(transport: MockTransport(historyCount: 0), cache: try SQLiteStore.inMemory())
        let examples = [
            "Implemented web generation recovery, updated adapter tests, inspected build instructions, and ran all test suites",
            "Ran integration tests and checked user update timing",
            "Built executable package with periodic progress updates and validation",
            "Searching the current source code and verifying a recovered final answer",
            "Reading Windows Agent events and comparing the iPhone output"
        ]
        for detail in examples {
            XCTAssertFalse(store.isTransientWebProcessDetail(detail), "Substantive process detail must not be hidden: \(detail)")
            XCTAssertEqual(store.webProcessStatusLabel(detail), detail, "Details must not be reduced to a generic status label")
        }
        XCTAssertTrue(store.isTransientWebProcessDetail("Thinking"))
        XCTAssertTrue(store.isTransientWebProcessDetail("Searching the web"))
        XCTAssertFalse(store.isTransientWebProcessDetail("Searching project metadata"))
    }

    func testInterruptedServerSessionIsNeutralUntilAuthoritativeRecovery() {
        XCTAssertEqual(SessionState.server("interrupted"), .idle, "Agent restart recovery markers must not make historical chats look like current provider failures")
        XCTAssertEqual(SessionState.server("error"), .error)
        XCTAssertEqual(SessionState.server("generating"), .busy)
        XCTAssertEqual(SessionState.server("idle"), .idle)
    }

    func testCommandRoundTripKeepsIdempotencyIdAndNumericProtocolVersion() throws {
        let id = UUID()
        let command = RemoteCommand.make(machineId: "pc", runtimeId: "runtime.web", instanceId: "agent", sessionId: "s", action: "sendMessage", payload: ["text": .string("hello")], commandId: id)
        let decoded = try JSONDecoder.remoteAI.decode(RemoteCommand.self, from: JSONEncoder.remoteAI.encode(command))
        XCTAssertEqual(decoded.commandId, id)
        XCTAssertEqual(decoded.protocolVersion, 1)
        XCTAssertEqual(decoded.payload["text"]?.stringValue, "hello")
    }

    func testEventRoundTripPreservesSequence() throws {
        let event = RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 42, machineId: "pc", runtimeId: "runtime.codex", instanceId: "codex6", sessionId: "s", type: "MESSAGE_ADDED", payload: ["content": .string("ok")], createdAt: Date())
        let decoded = try JSONDecoder.remoteAI.decode(RemoteEvent.self, from: JSONEncoder.remoteAI.encode(event))
        XCTAssertEqual(decoded.sequence, 42)
        XCTAssertEqual(decoded.type, "MESSAGE_ADDED")
    }

    func testSequenceTrackerDropsDuplicate() {
        var tracker = SequenceTracker(lastSequence: 10)
        XCTAssertTrue(tracker.ingest(10).duplicate)
        XCTAssertFalse(tracker.ingest(11).duplicate)
        XCTAssertEqual(tracker.lastSequence, 11)
    }

    func testSequenceTrackerDetectsGap() {
        var tracker = SequenceTracker(lastSequence: 10)
        let decision = tracker.ingest(13)
        XCTAssertTrue(decision.gap)
        XCTAssertFalse(decision.duplicate)
    }

    func testSequenceTrackerMonotonicAdvanceNeverMovesBackward() {
        var tracker = SequenceTracker(lastSequence: 10)
        XCTAssertTrue(tracker.advanceMonotonically(to: 14))
        XCTAssertEqual(tracker.lastSequence, 14)
        XCTAssertFalse(tracker.advanceMonotonically(to: 12))
        XCTAssertFalse(tracker.advanceMonotonically(to: 14))
        XCTAssertEqual(tracker.lastSequence, 14)
    }

    func testSQLiteSequenceCursorNeverRegresses() async throws {
        let cache = try SQLiteStore.inMemory()
        try await cache.setLastSequence(120)
        try await cache.setLastSequence(110)
        let afterRegressionAttempt = try await cache.lastSequence()
        XCTAssertEqual(afterRegressionAttempt, 120)
        try await cache.setLastSequence(121)
        let afterAdvance = try await cache.lastSequence()
        XCTAssertEqual(afterAdvance, 121)
    }

    func testBase64URLRoundTrip() throws {
        let data = Data([0xfb, 0xff, 0x00, 0x10, 0x7f])
        let encoded = Base64URL.encode(data)
        XCTAssertFalse(encoded.contains("+"))
        XCTAssertFalse(encoded.contains("/"))
        XCTAssertFalse(encoded.contains("="))
        XCTAssertEqual(Base64URL.decode(encoded), data)
    }

    func testWindowsPairingProofVector() {
        let proof = PayloadCrypto.pairingProof(
            pairingCode: "12345678",
            challenge: "challenge_test_123",
            machineId: "machine-test-001",
            deviceId: "ios-test-001",
            devicePublicKeyB64: "MCowBQYDK2VuAyEAT14+n+/J0UNC2Z8kSyBbnt4dU2+P8xOCPKc14UHIF3g="
        )
        XCTAssertEqual(proof, "-aimXXz2Bt84NKf1cpt3YSeTSI6PhPrOP7PxTY6a7Fo")
    }

    func testWindowsX25519HKDFVector() throws {
        let privatePKCS8 = Data(base64Encoded: "MC4CAQAwBQYDK2VuBCIEIDDswlYnNeavIx4tzsUq2sYCQc1nAZTUU80ahYByK/x4")!
        let privateRaw = Data(privatePKCS8.suffix(32))
        let key = try PayloadCrypto.deriveSharedKey(
            privateKeyRaw: privateRaw,
            machinePublicKeyB64: "MCowBQYDK2VuAyEAVr06jCbV51kSzd0v7tBO792LaFqWw1OmZ8FX5LdMhzY=",
            machineId: "machine-test-001",
            deviceId: "ios-test-001"
        )
        XCTAssertEqual(key.base64EncodedString(), "6zdQi/1ISlyQF1K/60BC1faFTOYa5Po/LUm7TUKdTAI=")
    }

    func testDecryptsWindowsAESGCMVector() throws {
        let key = Data(base64Encoded: "6zdQi/1ISlyQF1K/60BC1faFTOYa5Po/LUm7TUKdTAI=")!
        let body = EncryptedRelayBody(
            alg: "A256GCM",
            nonce: "7bbcpBwLpVmbPZzm",
            ciphertext: "DZ543nZlttX-MuGry7Ssuj6f8H_aRqIfkDq2KiO-kjnRMP8mTPNydYEkKE5SOTIJ_AfpdcdovPWHyJuw1MXQ3o7G4qeW1pxa074SnqIjvPWIwLPMNGAOlOtnLYk7FXYqN3ypTnl8EbBUkyWwp9hudQ8QpeF3CgH_7afdZ7a6sQqEFy_7qmcmzJ0L1ExsFQWVsjh5fzwxMPV1BTzqpfvBK7sb_UrsuN64pU2jQM0GT_McofWgy0WhynqjRC1SAtI37DGcSMvoEnnL3bjEGJRZMTz3BHdURdTou_ezvzh_KxG_DcSZsJOxZUVoEk44rvNDOrAl",
            tag: "FMq6uFeoyzsM0QB9326P2A"
        )
        let clear = try PayloadCrypto.decrypt(body, keyData: key, machineId: "machine-test-001", deviceId: "ios-test-001", messageId: "00000000-0000-0000-0000-000000000099")
        let command = try JSONDecoder.remoteAI.decode(RemoteCommand.self, from: clear)
        XCTAssertEqual(command.protocolVersion, 1)
        XCTAssertEqual(command.action, "listRuntimes")
        XCTAssertEqual(command.runtimeId, "runtime.web")
    }

    func testAESGCMRoundTripUsesAAD() throws {
        let key = Data(repeating: 7, count: 32)
        let clear = Data("secret payload".utf8)
        let body = try PayloadCrypto.encrypt(clear, keyData: key, machineId: "machine-a", deviceId: "device-a", messageId: "message-a")
        XCTAssertEqual(try PayloadCrypto.decrypt(body, keyData: key, machineId: "machine-a", deviceId: "device-a", messageId: "message-a"), clear)
        XCTAssertThrowsError(try PayloadCrypto.decrypt(body, keyData: key, machineId: "machine-a", deviceId: "device-a", messageId: "message-b"))
    }

    func testKeychainUsesWhenUnlockedThisDeviceOnly() throws {
        let account = "security-test.\(UUID().uuidString)"
        defer { KeychainStore.shared.delete(account: account) }
        try KeychainStore.shared.save(Data("not-a-real-secret".utf8), account: account)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.remoteai.mobile.pairing",
            kSecAttrAccount as String: account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }

    func testPairingStorePersistsOnlyDerivedSharedKeyAndCleansLegacyPrivateKey() throws {
        let machineId = "security-test-\(UUID().uuidString)"
        let legacyPrivateAccount = "x25519-private-v1.\(machineId)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try KeychainStore.shared.save(Data(repeating: 1, count: 32), account: legacyPrivateAccount)

        let shared = Data(repeating: 7, count: 32)
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: shared)

        XCTAssertEqual(PairingKeyStore.sharedKey(machineId: machineId), shared)
        XCTAssertNil(KeychainStore.shared.load(account: legacyPrivateAccount))
    }

    func testRelayRejectsPlainHTTP() {
        XCTAssertThrowsError(try RemoteAIConfig.validateSecureRelay(URL(string: "http://example.com")!))
        XCTAssertNoThrow(try RemoteAIConfig.validateSecureRelay(URL(string: "https://example.com")!))
    }

    func testLegacyWorkersDevRelayMigratesToCustomDomain() throws {
        let legacy = try XCTUnwrap(URL(string: "https://remoteai-relay.qaz60499.workers.dev"))
        XCTAssertEqual(RemoteAIConfig.migratedRelayURL(legacy), RemoteAIConfig.preferredRelayBaseURL)
        let unrelated = try XCTUnwrap(URL(string: "https://relay.example.com"))
        XCTAssertEqual(RemoteAIConfig.migratedRelayURL(unrelated), unrelated)
    }

    @MainActor
    func testStreamingFlushCadenceStaysFastButBoundedForLongReplies() {
        XCTAssertEqual(WorkspaceStore.streamingFlushDelayNanoseconds(forByteCount: 1_000), 55_000_000)
        XCTAssertEqual(WorkspaceStore.streamingFlushDelayNanoseconds(forByteCount: 30_000), 70_000_000)
        XCTAssertEqual(WorkspaceStore.streamingFlushDelayNanoseconds(forByteCount: 100_000), 90_000_000)
    }

    func testRelayDeviceURLUsesFrozenConnectContract() throws {
        let url = try RemoteAIConfig.deviceWebSocketURL(baseURL: URL(string: "https://relay.example.com/base")!, machineId: "machine-a", deviceId: "ios-a")
        XCTAssertEqual(url.scheme, "wss")
        XCTAssertEqual(url.path, "/connect")
        let values = Dictionary(uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(values["machineId"], "machine-a")
        XCTAssertEqual(values["role"], "device")
        XCTAssertEqual(values["deviceId"], "ios-a")
    }

    func testMockListsFrozenRuntimeIds() async throws {
        let mock = MockTransport(historyCount: 10)
        try await mock.connect()
        let runtimes = try await mock.listRuntimes(machineId: "my-pc")
        XCTAssertEqual(Set(runtimes.map(\.id)), Set(["runtime.web", "runtime.codex"]))
        XCTAssertFalse(runtimes.contains(where: { $0.id == "runtime.cloudcode" }))
    }

    func testMockProjectsAreLazyAndProjectConversationCreationStaysScoped() async throws {
        let mock = MockTransport(historyCount: 10)
        try await mock.connect()
        let projects = try await mock.listProjects(machineId: "my-pc")
        XCTAssertEqual(projects.count, 2)
        let project = try XCTUnwrap(projects.first(where: { $0.projectAlias == "g-p-remoteai" }))
        XCTAssertEqual(project.displayName, "RemoteAI")

        let before = try await mock.listProjectConversations(machineId: "my-pc", projectAlias: project.projectAlias, limit: 30)
        XCTAssertEqual(before.items.count, 1)
        XCTAssertTrue(before.items.allSatisfy { $0.projectAlias == project.projectAlias })

        let created = try await mock.createWebConversation(machineId: "my-pc", projectAlias: project.projectAlias)
        XCTAssertEqual(created.projectAlias, project.projectAlias)
        XCTAssertTrue(created.canonicalUrl.contains(project.projectAlias))

        let after = try await mock.listProjectConversations(machineId: "my-pc", projectAlias: project.projectAlias, limit: 30)
        XCTAssertEqual(after.items.first?.id, created.id)
        XCTAssertTrue(after.items.allSatisfy { $0.projectAlias == project.projectAlias })

        let newProject = try await mock.createWebProject(machineId: "my-pc", projectName: "Created from iPhone")
        XCTAssertEqual(newProject.displayName, "Created from iPhone")
        let refreshed = try await mock.listProjects(machineId: "my-pc")
        XCTAssertTrue(refreshed.contains(where: { $0.projectAlias == newProject.projectAlias }))
    }

    func testProjectOrderStressPreservesAuthoritativeServerOrder() throws {
        let projects = (0..<250).map { index in
            WebProjectDescriptor(
                projectAlias: "g-p-order-\(index)",
                projectId: "id-\(index)",
                displayName: index.isMultiple(of: 3) ? "项目 \(index)" : "Project \(index)",
                canonicalUrl: "https://chatgpt.com/g/g-p-order-\(index)/project",
                lastSeenAt: Date(timeIntervalSince1970: TimeInterval(1_700_000_000 + index)),
                lastOpenedAt: nil
            )
        }
        let response = WebProjectListResponse(items: projects, observedAt: Date(timeIntervalSince1970: 1_700_100_000))
        let encoded = try JSONEncoder.remoteAI.encode(response)
        let expected = projects.map(\.projectAlias)
        for _ in 0..<100 {
            let decoded = try JSONDecoder.remoteAI.decode(WebProjectListResponse.self, from: encoded)
            XCTAssertEqual(decoded.items.map(\.projectAlias), expected)
        }
        print("PROJECT_ORDER_STRESS_TOTAL=25000")
    }

    func testMockProjectCreateRefreshStressDoesNotDropOrDuplicateProjects() async throws {
        let mock = MockTransport(historyCount: 1)
        try await mock.connect()
        for index in 0..<100 {
            _ = try await mock.createWebProject(machineId: "my-pc", projectName: "Stress Project \(index)")
        }
        for _ in 0..<25 {
            let projects = try await mock.listProjects(machineId: "my-pc")
            XCTAssertEqual(projects.count, 102)
            XCTAssertEqual(Set(projects.map(\.projectAlias)).count, 102)
            XCTAssertEqual(projects.first?.displayName, "Stress Project 99")
        }
        print("PROJECT_REFRESH_STRESS_TOTAL=2500")
    }

    func testCodexInstanceCarriesSafeSelectableModelCatalog() throws {
        let catalog = CodexCatalog(
            models: [
                CodexModelOption(id: "gpt-5.6-sol", label: "GPT-5.6-Sol"),
                CodexModelOption(id: "gpt-5.4-mini", label: "GPT-5.4-Mini")
            ],
            defaultModel: "gpt-5.6-sol"
        )
        let server = ServerInstance(
            instanceId: "codex.1",
            runtimeId: "runtime.codex",
            label: "Codex1",
            kind: "codex-cli",
            config: [
                "model": .string("gpt-5.6-sol"),
                "codexCatalog": try JSONValue.encode(catalog)
            ],
            status: "ready",
            updatedAt: Date()
        )
        let descriptor = server.descriptor
        let decoded = try XCTUnwrap(descriptor.codexCatalog)
        XCTAssertEqual(descriptor.configuredModel, "gpt-5.6-sol")
        XCTAssertEqual(decoded.defaultModel, "gpt-5.6-sol")
        XCTAssertEqual(decoded.models.map(\.id), ["gpt-5.6-sol", "gpt-5.4-mini"])
        XCTAssertEqual(decoded.models.map(\.label), ["GPT-5.6-Sol", "GPT-5.4-Mini"])
    }

    func testAntigravityInstanceCarriesSelectableModelCatalog() throws {
        let catalog = CodexCatalog(
            models: [
                CodexModelOption(id: "MODEL_PLACEHOLDER_M318", label: "Gemini 3.8 Flash (High)"),
                CodexModelOption(id: "MODEL_PLACEHOLDER_M35", label: "Claude Sonnet 4.6 (Thinking)")
            ],
            defaultModel: "MODEL_PLACEHOLDER_M318"
        )
        let server = ServerInstance(
            instanceId: "antigravity.desktop",
            runtimeId: "runtime.antigravity",
            label: "Antigravity",
            kind: "antigravity-desktop",
            config: [
                "model": .string("MODEL_PLACEHOLDER_M318"),
                "modelCatalog": try JSONValue.encode(catalog)
            ],
            status: "ready",
            updatedAt: Date()
        )
        let descriptor = server.descriptor
        let decoded = try XCTUnwrap(descriptor.modelCatalog)
        XCTAssertEqual(descriptor.configuredModel, "MODEL_PLACEHOLDER_M318")
        XCTAssertEqual(decoded.defaultModel, "MODEL_PLACEHOLDER_M318")
        XCTAssertEqual(decoded.models.map(\.id), ["MODEL_PLACEHOLDER_M318", "MODEL_PLACEHOLDER_M35"])
        XCTAssertEqual(decoded.models.map(\.label), ["Gemini 3.8 Flash (High)", "Claude Sonnet 4.6 (Thinking)"])
    }

    func testMockExposesAllElevenDesktopCodexInstances() async throws {
        let mock = MockTransport(historyCount: 10)
        try await mock.connect()
        let instances = try await mock.listInstances(machineId: "my-pc", runtimeId: "runtime.codex")
        XCTAssertEqual(instances.filter { $0.name.hasPrefix("Codex") }.count, 11)
        XCTAssertEqual(Set(instances.map(\.name)), Set((1...11).map { "Codex\($0)" }))
    }

    func testMockAttachmentUploadIsChunkedAndReturnsDescriptor() async throws {
        let mock = MockTransport(historyCount: 1)
        try await mock.connect()
        let payload = Data(repeating: 0x41, count: 220_000)
        let local = PendingAttachment(name: "photo.jpg", contentType: "image/jpeg", data: payload)
        let uploaded = try await mock.uploadAttachment(machineId: "my-pc", runtimeId: "runtime.codex", instanceId: "codex.1", sessionId: "codex6-a", attachment: local)
        XCTAssertEqual(uploaded.name, "photo.jpg")
        XCTAssertEqual(uploaded.contentType, "image/jpeg")
        XCTAssertEqual(uploaded.sizeBytes, payload.count)
        XCTAssertFalse(uploaded.attachmentId.isEmpty)
    }

    func testMockRecentIsPaginated() async throws {
        let mock = MockTransport(historyCount: 1200)
        try await mock.connect()
        let page = try await mock.loadRecent(machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", limit: 50)
        XCTAssertEqual(page.items.count, 50)
        XCTAssertTrue(page.hasMore)
        XCTAssertEqual(page.items.last?.id, "mock-1200")
    }

    func testMockLoadBeforeUsesCreatedAtAndMessageIdCursor() async throws {
        let mock = MockTransport(historyCount: 1200)
        try await mock.connect()
        let recent = try await mock.loadRecent(machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", limit: 50)
        let cursor = try XCTUnwrap(recent.items.first?.cursor)
        let older = try await mock.loadBefore(machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", before: cursor, limit: 40)
        XCTAssertEqual(older.items.count, 40)
        XCTAssertTrue(older.items.allSatisfy { $0.createdAt < cursor.createdAt || ($0.createdAt == cursor.createdAt && $0.id < cursor.messageId) })
    }

    func testMockCommandIdempotencyReturnsReplay() async throws {
        let mock = MockTransport(historyCount: 10)
        try await mock.connect()
        let id = UUID()
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", action: "sendMessage", payload: ["text": .string("once")], commandId: id)
        let first = try await mock.execute(command)
        let second = try await mock.execute(command)
        XCTAssertTrue(first.ok)
        XCTAssertEqual(second.idempotentReplay, true)
    }

    func testMockOfflineRejectsConnect() async {
        let mock = MockTransport(scenario: .offline, historyCount: 10)
        do { try await mock.connect(); XCTFail("Expected offline") }
        catch { XCTAssertEqual(error as? TransportError, .offline) }
    }

    func testMockStreamingToolAndCompletionEvents() async throws {
        let mock = MockTransport(historyCount: 10)
        try await mock.connect()
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", action: "sendMessage", payload: ["text": .string("stream")])
        _ = try await mock.execute(command)
        try await Task.sleep(nanoseconds: 800_000_000)
        let events = try await mock.delta(machineId: "my-pc", after: 0).events
        let types = Set(events.map(\.type))
        XCTAssertTrue(types.contains("GENERATION_STARTED"))
        XCTAssertTrue(types.contains("MESSAGE_UPDATED"))
        XCTAssertTrue(types.contains("MESSAGE_ADDED"))
        XCTAssertTrue(types.contains("TOOL_STARTED"))
        XCTAssertTrue(types.contains("TOOL_FINISHED"))
        XCTAssertTrue(types.contains("GENERATION_STOPPED"))
    }

    func testMockCommandFailureScenario() async throws {
        let mock = MockTransport(scenario: .commandFailure, historyCount: 10)
        try await mock.connect()
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", action: "sendMessage")
        do {
            _ = try await mock.send(command)
            XCTFail("Expected command failure")
        } catch {
            guard let transportError = error as? TransportError else { return XCTFail("Unexpected error: \(error)") }
            guard case .remote(let code, _) = transportError else { return XCTFail("Unexpected transport error: \(transportError)") }
            XCTAssertEqual(code, "PROVIDER_UNAVAILABLE")
        }
    }

    func testMockDisconnectThenReconnectScenario() async throws {
        let mock = MockTransport(scenario: .disconnect, historyCount: 10)
        try await mock.connect()
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", action: "sendMessage")
        _ = try await mock.execute(command)
        try await Task.sleep(nanoseconds: 800_000_000)
        let disconnected = await mock.isConnected
        XCTAssertFalse(disconnected)
        await mock.setScenario(.normal)
        try await mock.connect()
        let reconnected = await mock.isConnected
        XCTAssertTrue(reconnected)
    }

    func testMockSequenceGapScenarioIsRejectedByStrictDeltaValidation() async throws {
        let mock = MockTransport(scenario: .sequenceGap, historyCount: 10)
        try await mock.connect()
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", action: "sendMessage")
        _ = try await mock.execute(command)
        try await Task.sleep(nanoseconds: 800_000_000)
        do {
            _ = try await mock.delta(machineId: "my-pc", after: 0)
            XCTFail("Expected a delta batch with a sequence gap to be rejected")
        } catch {
            XCTAssertEqual(error as? TransportError, .malformedData)
        }
    }

    func testMockDuplicateEventScenario() async throws {
        let mock = MockTransport(scenario: .duplicateEvent, historyCount: 10)
        try await mock.connect()
        let stream = await mock.eventStream()
        let duplicate = expectation(description: "duplicate event yielded")
        let reader = Task {
            var seen = Set<UUID>()
            for await event in stream {
                if !seen.insert(event.eventId).inserted { duplicate.fulfill(); break }
            }
        }
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", action: "sendMessage")
        _ = try await mock.execute(command)
        await fulfillment(of: [duplicate], timeout: 3.0)
        reader.cancel()
    }

    func testDerivedCommandIdsAreStableAndSeparatedByStep() {
        let parent = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
        let beginA = RemoteCommand.derivedCommandId(namespace: parent, label: "attachment:0:begin")
        let beginB = RemoteCommand.derivedCommandId(namespace: parent, label: "attachment:0:begin")
        let chunk = RemoteCommand.derivedCommandId(namespace: parent, label: "attachment:0:chunk:0")
        XCTAssertEqual(beginA, beginB)
        XCTAssertNotEqual(beginA, chunk)
        XCTAssertNotEqual(beginA, parent)
    }

    @MainActor
    func testWorkspaceCoalescesDuplicateInitializationAndLifecycleRace() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.setExecutionDelay(nanoseconds: 120_000_000)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())

        async let first: Bool = store.start()
        async let second: Bool = store.start()
        _ = await (first, second)
        let connectionAttempts = await mock.connectionAttemptCount()
        let statusAttempts = await mock.actionAttemptCount("getStatus")
        let runtimeCatalogAttempts = await mock.actionAttemptCount("listRuntimes")
        XCTAssertEqual(connectionAttempts, 1, "Duplicate start must share one transport connection")
        XCTAssertEqual(statusAttempts, 1, "Startup authentication and fresh-delta seeding must reuse one getStatus request")
        XCTAssertEqual(runtimeCatalogAttempts, 1, "Duplicate start must not initialize runtime metadata twice")
        XCTAssertEqual(store.machine.state, .online)

        await store.suspend()
        await mock.setExecutionDelay(nanoseconds: 220_000_000)
        let starting = Task { await store.resumeFromForeground() }
        try await Task.sleep(nanoseconds: 35_000_000)
        await store.suspend()
        await starting.value
        XCTAssertEqual(store.machine.state, .offline, "A stale startup must not overwrite a later background suspend")
        XCTAssertEqual(store.connectionPhase, .idle)

        await mock.setExecutionDelay(nanoseconds: 0)
        await store.resumeFromForeground()
        XCTAssertEqual(store.machine.state, .online)
        await store.suspend()
    }

    @MainActor
    func testStartupFastForwardsVeryStaleDeltaCursorInsteadOfReplayingHistoricalStorm() async throws {
        let cache = try SQLiteStore.inMemory()
        try await cache.setLastSequence(853)
        let mock = MockTransport(historyCount: 1)
        await mock.setSequence(27_295)
        let store = WorkspaceStore(transport: mock, cache: cache)

        await store.start()

        let persistedSequence = try await cache.lastSequence()
        let deltaAttempts = await mock.actionAttemptCount("getChangesAfterCursor")
        XCTAssertEqual(persistedSequence, 27_295)
        XCTAssertEqual(deltaAttempts, 0, "A huge authenticated sequence gap should be reconciled by metadata/history, not by replaying tens of thousands of stale events")
        XCTAssertFalse(store.runtimes.isEmpty, "Fast-forward must still continue into authoritative metadata refresh")
        XCTAssertEqual(store.machine.state, .online)
        await store.suspend()
    }

    @MainActor
    func testLiveReplyUnmasksFrozenHistoryBeforeRemainingDeltaPagesComplete() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let initialSequence = try await cache.lastSequence()
        XCTAssertEqual(initialSequence, 1200)

        let old = Date().addingTimeInterval(-45)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1, eventId: UUID(), sequence: 1201, machineId: "my-pc",
            runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload",
            type: "GENERATION_STARTED", payload: [:], createdAt: old
        ))
        // The first delta page is long enough to coalesce history and freeze the
        // visible transcript. The second page deliberately stays in flight.
        for sequence in 1202...1212 {
            await mock.injectEvent(RemoteEvent(
                protocolVersion: 1, eventId: UUID(), sequence: Int64(sequence),
                machineId: "my-pc", runtimeId: "runtime.system",
                // MockTransport's Codable omits nil sessionId; the strict delta
                // decoder expects the key. Keep this fixture wire-valid.
                instanceId: "agent", sessionId: "photo-upload", type: "TRANSPORT_STATUS",
                payload: ["channel": .string("relay"), "state": .string("online")],
                createdAt: old
            ))
        }
        let final = ServerMessage(
            messageId: "live-during-recovery", sessionId: "photo-upload",
            role: "assistant", content: "already arrived on the phone",
            externalId: nil, createdAt: Date()
        )
        let finalEvent = RemoteEvent(
            protocolVersion: 1, eventId: UUID(), sequence: 1213,
            machineId: "my-pc", runtimeId: "runtime.web",
            instanceId: "photo", sessionId: "photo-upload",
            type: "MESSAGE_ADDED",
            payload: try XCTUnwrap(try JSONValue.encode(final).objectValue),
            createdAt: Date()
        )
        await mock.injectEvent(finalEvent)
        await mock.setDeltaPageLimitForTests(12)
        await mock.setResponseDelay(action: "getChangesAfterCursor", nanoseconds: 400_000_000)

        let recovery = Task { await store.verifyOnlineSyncHead() }
        for _ in 0..<300 {
            if await mock.actionAttemptCount("getChangesAfterCursor") >= 2 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let deltaCalls = await mock.actionAttemptCount("getChangesAfterCursor")
        XCTAssertGreaterThanOrEqual(deltaCalls, 2)
        XCTAssertNotNil(store.deltaRecoveryDisplayMessagesBySession?["photo-upload"])

        // A websocket final is newer than the frozen historical transcript. The
        // displayed snapshot must be released before page two returns.
        await mock.injectEvent(finalEvent, deliverLive: true)
        for _ in 0..<100 {
            if store.messagesBySession["photo-upload", default: []].contains(where: { $0.id == "live-during-recovery" }) { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.id == "live-during-recovery" }.count, 1)
        XCTAssertNil(store.deltaRecoveryDisplayMessagesBySession?["photo-upload"],
            "A frozen catch-up snapshot must not conceal a delivered live reply")
        await recovery.value
        XCTAssertNil(store.deltaRecoveryDisplayMessagesBySession)
        await store.suspend()
    }

    @MainActor
    func testLargeDeltaRecoveryCoalescesHistoricalProgressButPublishesLatestActiveTail() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let initialSequence = try await cache.lastSequence()
        XCTAssertEqual(initialSequence, 1200)

        let now = Date()
        let historicalBase = now.addingTimeInterval(-30)
        for offset in 1...12 {
            let started = offset % 2 == 1
            await mock.injectEvent(RemoteEvent(
                protocolVersion: 1,
                eventId: UUID(),
                sequence: Int64(1200 + offset),
                machineId: "my-pc",
                runtimeId: "runtime.web",
                instanceId: "photo",
                sessionId: "photo-upload",
                type: started ? "TOOL_STARTED" : "TOOL_FINISHED",
                payload: [
                    "tool": .object(["id": .string("replay-tool-\(offset)"), "name": .string("web_search")]),
                    "summary": .string(started ? "Searching" : "Done")
                ],
                createdAt: historicalBase.addingTimeInterval(Double(offset) / 100.0)
            ))
        }
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1213,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "MESSAGE_UPDATED",
            payload: [
                "messageId": .string("recovered-active-stream"),
                "role": .string("assistant"),
                "content": .string("latest recovered tail"),
                "partial": .bool(true)
            ],
            createdAt: now.addingTimeInterval(0.13)
        ))

        await store.verifyOnlineSyncHead()
        // Fresh recovered progress must become live immediately, while the transcript
        // bubble still follows the normal bounded presentation cadence instead of
        // forcing an extra synchronous ChatView repaint during delta reconciliation.
        XCTAssertEqual(store.liveRunStatusBySession["photo-upload"], "latest recovered tail")
        try await Task.sleep(nanoseconds: 120_000_000)

        let recoveredSequence = try await cache.lastSequence()
        XCTAssertEqual(recoveredSequence, 1213)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].first(where: { $0.id == "recovered-active-stream" })?.text, "latest recovered tail")
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains(where: { $0.kind == .toolEvent }), "A large historical catch-up must not replay tool progress rows one by one into the visible transcript")
        await store.suspend()
    }

    @MainActor
    func testLargeDeltaRecoveryKeepsDurableFinalWhileDroppingHistoricalToolAnimation() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let initialSequence = try await cache.lastSequence()
        XCTAssertEqual(initialSequence, 1200)

        let now = Date()
        let historicalBase = now.addingTimeInterval(-30)
        for offset in 1...12 {
            await mock.injectEvent(RemoteEvent(
                protocolVersion: 1,
                eventId: UUID(),
                sequence: Int64(1200 + offset),
                machineId: "my-pc",
                runtimeId: "runtime.web",
                instanceId: "photo",
                sessionId: "photo-upload",
                type: offset % 2 == 1 ? "TOOL_STARTED" : "TOOL_FINISHED",
                payload: [
                    "tool": .object(["id": .string("historical-tool-\(offset)"), "name": .string("web_search")]),
                    "summary": .string("historical progress")
                ],
                createdAt: historicalBase.addingTimeInterval(Double(offset) / 100.0)
            ))
        }
        let final = ServerMessage(
            messageId: "coalesced-final",
            sessionId: "photo-upload",
            role: "assistant",
            content: "durable final survives",
            externalId: nil,
            createdAt: now.addingTimeInterval(0.13)
        )
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1213,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "MESSAGE_ADDED",
            payload: try XCTUnwrap(try JSONValue.encode(final).objectValue),
            createdAt: now.addingTimeInterval(0.13)
        ))
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1214,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STOPPED",
            payload: ["ok": .bool(true)],
            createdAt: now.addingTimeInterval(0.14)
        ))

        await store.verifyOnlineSyncHead()

        let recoveredSequence = try await cache.lastSequence()
        XCTAssertEqual(recoveredSequence, 1214)
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.id == "coalesced-final" }.count, 1)
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].first(where: { $0.id == "coalesced-final" })?.text, "durable final survives")
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains(where: { $0.kind == .toolEvent }))
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"])
        await store.suspend()
    }

    @MainActor
    func testDeltaRecoveryDoesNotReplayHistoricalTransportStateIntoLiveUI() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let initialSequence = try await cache.lastSequence()
        XCTAssertEqual(initialSequence, 1200)

        let historicalBase = Date().addingTimeInterval(-30)
        for offset in 1...7 {
            await mock.injectEvent(RemoteEvent(
                protocolVersion: 1,
                eventId: UUID(),
                sequence: Int64(1200 + offset),
                machineId: "my-pc",
                runtimeId: "runtime.system",
                instanceId: "agent",
                // MockTransport's Codable fixture omits nil optional keys, while the
                // strict production delta wire shape always includes sessionId (null
                // for machine-level events). Use a benign session id here so this test
                // exercises WorkspaceStore's delta presentation rule rather than the
                // mock encoder's key omission.
                sessionId: "photo-upload",
                type: "TRANSPORT_STATUS",
                payload: ["channel": .string("browser-bridge"), "state": .string("offline")],
                createdAt: historicalBase.addingTimeInterval(Double(offset) / 100.0)
            ))
        }

        await store.verifyOnlineSyncHead()

        let recoveredSequence = try await cache.lastSequence()
        XCTAssertEqual(recoveredSequence, 1207)
        XCTAssertNil(store.recentSystemNotice, "Historical transport events from any delta page must not overwrite current live connectivity presentation")
        await store.suspend()
    }

    @MainActor
    func testStableSessionReconciliationDoesNotRepublishUnchangedTranscript() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let now = Date()
        await mock.appendHistoryMessage(ServerMessage(messageId: "stable-user", sessionId: "photo-upload", role: "user", content: "question", externalId: nil, createdAt: now))
        await mock.appendHistoryMessage(ServerMessage(messageId: "stable-final", sessionId: "photo-upload", role: "assistant", content: "answer", externalId: nil, createdAt: now.addingTimeInterval(0.1)))
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await store.loadSession("photo-upload")

        var publications = 0
        let cancellable = store.objectWillChange.sink { publications += 1 }
        await store.loadSession("photo-upload")

        XCTAssertEqual(publications, 0, "An identical periodic history reconciliation must not invalidate the whole ChatView")
        withExtendedLifetime(cancellable) {}
        await store.suspend()
    }

    @MainActor
    func testDeltaRecoveryTreatsLiveAndDeltaOverlapAsIdempotent() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let initialSequence = try await cache.lastSequence()
        XCTAssertEqual(initialSequence, 1200)

        let overlap = RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STARTED",
            payload: [:],
            createdAt: Date()
        )
        await mock.injectEvent(overlap)
        await mock.setResponseDelay(action: "getChangesAfterCursor", nanoseconds: 250_000_000)

        let recovery = Task { await store.synchronizeVisibleSession("photo-upload", force: true) }
        for _ in 0..<80 {
            if await mock.actionAttemptCount("getChangesAfterCursor") > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let deltaAttemptCount = await mock.actionAttemptCount("getChangesAfterCursor")
        XCTAssertGreaterThan(deltaAttemptCount, 0)

        // The exact event reaches the live stream after the authenticated delta page
        // has already captured it but before that page returns to WorkspaceStore.
        await mock.injectEvent(overlap, deliverLive: true)
        await recovery.value

        XCTAssertNil(store.errors["sync"], "A legitimate live/delta overlap must not enter replay backoff")
        let recoveredSequence = try await cache.lastSequence()
        XCTAssertEqual(recoveredSequence, 1201)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        await store.suspend()
    }

    @MainActor
    func testDeltaRecoveryKeepsLiveHeadMonotonicWhenDelayedPageFallsBehind() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let initialCursor = try await cache.lastSequence()
        XCTAssertEqual(initialCursor, 1200)

        let now = Date()
        let finalMessage = ServerMessage(
            messageId: "race-final",
            sessionId: "photo-upload",
            role: "assistant",
            content: "race-final-content",
            externalId: nil,
            createdAt: now
        )
        let overlapEvents = [
            RemoteEvent(
                protocolVersion: 1,
                eventId: UUID(),
                sequence: 1201,
                machineId: "my-pc",
                runtimeId: "runtime.web",
                instanceId: "photo",
                sessionId: "photo-upload",
                type: "GENERATION_STARTED",
                payload: [:],
                createdAt: now
            ),
            RemoteEvent(
                protocolVersion: 1,
                eventId: UUID(),
                sequence: 1202,
                machineId: "my-pc",
                runtimeId: "runtime.web",
                instanceId: "photo",
                sessionId: "photo-upload",
                type: "MESSAGE_ADDED",
                payload: try JSONValue.encode(finalMessage).objectValue ?? [:],
                createdAt: now.addingTimeInterval(0.01)
            ),
            RemoteEvent(
                protocolVersion: 1,
                eventId: UUID(),
                sequence: 1203,
                machineId: "my-pc",
                runtimeId: "runtime.web",
                instanceId: "photo",
                sessionId: "photo-upload",
                type: "GENERATION_STOPPED",
                payload: [:],
                createdAt: now.addingTimeInterval(0.02)
            ),
        ]
        for event in overlapEvents { await mock.injectEvent(event) }
        await mock.setResponseDelay(action: "getChangesAfterCursor", nanoseconds: 300_000_000)

        let recovery = Task { await store.synchronizeVisibleSession("photo-upload", force: true) }
        for _ in 0..<100 {
            if await mock.actionAttemptCount("getChangesAfterCursor") > 0 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let deltaAttempts = await mock.actionAttemptCount("getChangesAfterCursor")
        XCTAssertGreaterThan(deltaAttempts, 0)

        // The delayed delta page has already captured 1201...1203. While it is in
        // flight, the websocket delivers those same events and continues to 1210.
        for event in overlapEvents { await mock.injectEvent(event, deliverLive: true) }
        for sequence in 1204...1210 {
            await mock.injectEvent(RemoteEvent(
                protocolVersion: 1,
                eventId: UUID(),
                sequence: Int64(sequence),
                machineId: "my-pc",
                runtimeId: "runtime.system",
                instanceId: "agent",
                sessionId: nil,
                type: "TRANSPORT_STATUS",
                payload: ["channel": .string("relay"), "state": .string("online")],
                createdAt: now.addingTimeInterval(Double(sequence - 1200) / 100.0)
            ), deliverLive: true)
        }
        for _ in 0..<100 {
            if try await cache.lastSequence() >= 1210 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let liveHead = try await cache.lastSequence()
        XCTAssertEqual(liveHead, 1210, "Live websocket must be able to advance beyond the in-flight delta snapshot")

        await recovery.value
        XCTAssertNil(store.errors["sync"], "Overlapping live/delta events must not enter replay backoff")
        let recoveredHead = try await cache.lastSequence()
        XCTAssertEqual(recoveredHead, 1210, "A stale delta completion must not roll the durable cursor backward")
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.id == "race-final" }.count, 1, "Overlapping live/delta MESSAGE_ADDED must apply once")

        // A new contiguous event after recovery proves the in-memory tracker also kept
        // the live head. With the old bug the tracker was reset to 1203 and 1211 was
        // misclassified as a gap instead of being applied.
        let postRecovery = RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1211,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STARTED",
            payload: [:],
            createdAt: now.addingTimeInterval(0.2)
        )
        await mock.injectEvent(postRecovery, deliverLive: true)
        for _ in 0..<100 {
            if try await cache.lastSequence() >= 1211 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let postRecoveryHead = try await cache.lastSequence()
        XCTAssertEqual(postRecoveryHead, 1211)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)

        await store.synchronizeVisibleSession("photo-upload", force: true)
        XCTAssertNil(store.errors["sync"], "A second delta after the overlap must not rediscover live events as a replay attack")
        let secondRecoveryHead = try await cache.lastSequence()
        XCTAssertEqual(secondRecoveryHead, 1211)
        await store.suspend()
    }

    @MainActor
    func testLiveReplayGuardStillRejectsReusedEventIdAtFutureSequence() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let reusedId = UUID()
        let now = Date()
        let first = RemoteEvent(
            protocolVersion: 1,
            eventId: reusedId,
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STARTED",
            payload: [:],
            createdAt: now
        )
        await mock.injectEvent(first, deliverLive: true)
        for _ in 0..<80 {
            if try await cache.lastSequence() >= 1201 { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let firstAppliedHead = try await cache.lastSequence()
        XCTAssertEqual(firstAppliedHead, 1201)

        let replay = RemoteEvent(
            protocolVersion: 1,
            eventId: reusedId,
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STOPPED",
            payload: [:],
            createdAt: now.addingTimeInterval(0.1)
        )
        await mock.injectEvent(replay, deliverLive: true)
        for _ in 0..<80 {
            if store.errors["sync"] != nil { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(store.errors["sync"], TransportError.replayDetected.localizedDescription)
        let replayHead = try await cache.lastSequence()
        XCTAssertEqual(replayHead, 1201, "A reused event id at a future sequence must not advance the durable cursor")
        await store.suspend()
    }

    @MainActor
    func testDeltaRecoveryRejectsWrongMachineEventBeforeApplyingReplay() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let initialSequence = try await cache.lastSequence()
        XCTAssertEqual(initialSequence, 1200)

        let invalid = RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "other-machine",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STARTED",
            payload: [:],
            createdAt: Date()
        )
        let gapTrigger = RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TRANSPORT_STATUS",
            payload: ["state": .string("gap-trigger")],
            createdAt: Date()
        )
        await mock.injectEvent(invalid)
        await mock.injectEvent(gapTrigger, deliverLive: true)

        for _ in 0..<80 {
            if store.errors["sync"] != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(store.errors["sync"], "Delta replay must fail closed when an event belongs to another machine")
        let replaySequence = try await cache.lastSequence()
        XCTAssertEqual(replaySequence, 1200, "Invalid replay events must not advance the durable sequence cursor")
        await store.suspend()
    }

    @MainActor
    func testFastWindowsRelayDisconnectRecoveryStaysOutOfUserVisibleNotices() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.system",
            instanceId: "agent",
            sessionId: nil,
            type: "TRANSPORT_STATUS",
            payload: ["channel": .string("relay"), "state": .string("offline")],
            createdAt: now
        ), deliverLive: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(store.recentSystemNotice, "A durable Windows Relay offline event is historical evidence, not a fresh phone-visible disconnect")

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.system",
            instanceId: "agent",
            sessionId: nil,
            type: "TRANSPORT_STATUS",
            payload: ["channel": .string("relay"), "state": .string("online")],
            createdAt: now.addingTimeInterval(1.2)
        ), deliverLive: true)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(store.recentSystemNotice, "A fast recovered Windows Relay 1006 should remain silent when the live health path recovered inside its grace window")
        await store.suspend()
    }

    @MainActor
    func testImmediateTransportHealthSeparatesWindowsAgentFromRelayWithoutAdvancingEventCursor() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let initialSequence = try await cache.lastSequence()
        let now = Date()

        await mock.injectHealth(TransportHealthEvent(channel: .relay, state: .online, at: now, detail: nil))
        await mock.injectHealth(TransportHealthEvent(channel: .agent, state: .reconnecting, at: now.addingTimeInterval(0.1), detail: "test reconnect"))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.connectionPhase, .online, "A short Agent reconnect must not flash a user-visible connection failure while Relay remains command-capable")
        XCTAssertEqual(store.machine.state, .online, "Short Agent reconnects stay command-capable through the durable Relay grace window")
        XCTAssertEqual(store.desktopRelayConnected, true, "Agent loss must not be represented as Relay loss")
        XCTAssertEqual(store.desktopAgentConnected, true, "Presentation remains effectively online until the Agent grace window is actually exhausted")
        XCTAssertNil(store.errors["connection"])
        XCTAssertNil(store.recentSystemNotice)
        let sequenceDuringAgentReconnect = try await cache.lastSequence()
        XCTAssertEqual(sequenceDuringAgentReconnect, initialSequence, "Raw Relay health must not pollute the durable RemoteEvent cursor")

        await mock.injectHealth(TransportHealthEvent(channel: .agent, state: .offline, at: now.addingTimeInterval(3), detail: "confirmed offline"))
        for _ in 0..<40 where store.connectionPhase != .windowsOffline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.connectionPhase, .windowsOffline)
        XCTAssertEqual(store.machine.state, .offline)
        XCTAssertEqual(store.desktopRelayConnected, true)

        await mock.injectHealth(TransportHealthEvent(channel: .agent, state: .online, at: now.addingTimeInterval(4), detail: nil))
        for _ in 0..<120 where store.machine.state != .online {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.machine.state, .online, "Agent recovery on the retained Relay socket must trigger authenticated reconciliation")
        XCTAssertEqual(store.connectionPhase, .online)
        XCTAssertEqual(store.desktopAgentConnected, true)
        XCTAssertEqual(store.desktopRelayConnected, true)
        let sequenceAfterAgentRecovery = try await cache.lastSequence()
        XCTAssertEqual(sequenceAfterAgentRecovery, initialSequence)
        await store.suspend()
    }

    @MainActor
    func testUnchangedCatalogRefreshDoesNotRepublishChatAndInstanceLists() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))
        await store.refreshSessions(runtime: runtime, instance: instance)
        XCTAssertFalse(store.sessions.filter { $0.instanceId == instance.id }.isEmpty)

        var sessionPublications = 0
        let sessionSubscription = store.$sessions.sink { _ in sessionPublications += 1 }
        await store.refreshSessions(runtime: runtime, instance: instance)
        XCTAssertEqual(sessionPublications, 1, "An identical listSessions response must not invalidate all Chat rows")
        sessionSubscription.cancel()

        var instancePublications = 0
        let instanceSubscription = store.$instances.sink { _ in instancePublications += 1 }
        await store.refreshRuntime(runtime)
        XCTAssertEqual(instancePublications, 1, "An identical listInstances response must not redraw Runtime navigation")
        instanceSubscription.cancel()
        await store.suspend()
    }

    @MainActor
    func testVisibleSessionPollingRecoversMissedWebProgressAndFinalWithoutPushEvents() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))
        await store.refreshSessions(runtime: runtime, instance: instance)
        let initialSequence = try await cache.lastSequence()
        let now = Date()
        await mock.appendHistoryMessage(ServerMessage(messageId: "poll-user", sessionId: "photo-upload", role: "user", content: "run without push", externalId: nil, createdAt: now))

        await store.synchronizeVisibleSession("photo-upload", force: true)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.lastProgressStatus, "Thinking")
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"], "Authoritative getSessionStatus must recover progress even when websocket progress events were missed")
        let sequenceAfterProgressPolling = try await cache.lastSequence()
        XCTAssertEqual(sequenceAfterProgressPolling, initialSequence, "Status polling is reconciliation, not a synthetic RemoteEvent")

        await mock.appendHistoryMessage(ServerMessage(messageId: "poll-final", sessionId: "photo-upload", role: "assistant", content: "final recovered by polling", externalId: nil, createdAt: now.addingTimeInterval(1)))
        await store.synchronizeVisibleSession("photo-upload", force: true)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.id == "poll-final" }.count, 1)
        let sequenceAfterFinalPolling = try await cache.lastSequence()
        XCTAssertEqual(sequenceAfterFinalPolling, initialSequence)
        await store.suspend()
    }

    func testSessionStatusDecodesOptionalRemoteRevision() async throws {
        let mock = MockTransport(historyCount: 0)
        try await mock.connect()
        let revision = try XCTUnwrap(RemoteAIDate.parse(RemoteAIDate.string(Date(timeIntervalSince1970: 946_684_800.123))))

        await mock.setSessionStatus("photo-upload", status: "idle", updatedAt: revision)
        let status = try await mock.sessionStatus(
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload"
        )
        XCTAssertEqual(status.updatedAt, revision)

        await mock.setSessionStatus("photo-upload", status: "idle")
        await mock.omitSessionStatusRevision("photo-upload")
        let legacyStatus = try await mock.sessionStatus(
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload"
        )
        XCTAssertNil(legacyStatus.updatedAt, "Older Agents without a session revision remain supported")
        await mock.disconnect()
    }

    @MainActor
    func testOrdinaryIdleSyncReloadsHistoryWhenRemoteRevisionChangesDespiteClockSkew() async throws {
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))
        await store.refreshSessions(runtime: runtime, instance: instance)

        let baselineRevision = try XCTUnwrap(RemoteAIDate.parse(RemoteAIDate.string(Date(timeIntervalSince1970: 946_684_800))))
        await mock.setSessionStatus("photo-upload", status: "idle", updatedAt: baselineRevision)
        await store.loadSession("photo-upload", remoteRevision: baselineRevision)

        let catalogUpdatedAt = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" })?.updatedAt)
        let remoteRevision = baselineRevision.addingTimeInterval(-1)
        XCTAssertGreaterThan(catalogUpdatedAt, remoteRevision, "The test models a PC clock behind the phone's catalog timestamp")
        await mock.setSessionStatus("photo-upload", status: "idle", updatedAt: remoteRevision)
        await mock.appendHistoryMessage(ServerMessage(
            messageId: "idle-revision-final",
            sessionId: "photo-upload",
            role: "assistant",
            content: "updated while the chat stayed idle",
            externalId: nil,
            createdAt: Date()
        ))
        let beforeSync = await mock.actionAttemptCount("loadRecentMessages")

        await store.synchronizeVisibleSession("photo-upload")

        let afterSync = await mock.actionAttemptCount("loadRecentMessages")
        XCTAssertEqual(afterSync, beforeSync + 1, "An ordinary idle status revision must trigger one authoritative history read")
        XCTAssertEqual(store.messagesBySession["photo-upload"]?.last?.id, "idle-revision-final")
        await store.suspend()
    }

    @MainActor
    func testLegacyStatusWithoutRevisionKeepsTerminalActivityFallback() async throws {
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))
        await store.refreshSessions(runtime: runtime, instance: instance)
        await store.loadSession("photo-upload")

        let catalogUpdatedAt = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" })?.updatedAt)
        let remoteActivity = catalogUpdatedAt.addingTimeInterval(30)
        await mock.setSessionStatus("photo-upload", status: "idle", lastActivityAt: remoteActivity)
        await mock.omitSessionStatusRevision("photo-upload")
        await mock.appendHistoryMessage(ServerMessage(
            messageId: "legacy-status-final",
            sessionId: "photo-upload",
            role: "assistant",
            content: "recovered from legacy terminal activity",
            externalId: nil,
            createdAt: remoteActivity
        ))
        let beforeSync = await mock.actionAttemptCount("loadRecentMessages")

        await store.synchronizeVisibleSession("photo-upload")

        let afterSync = await mock.actionAttemptCount("loadRecentMessages")
        XCTAssertEqual(afterSync, beforeSync + 1, "An older Agent with no updatedAt must retain its terminal timestamp fallback")
        XCTAssertEqual(store.messagesBySession["photo-upload"]?.last?.id, "legacy-status-final")
        await store.suspend()
    }

    @MainActor
    func testUnreadableWebTranscriptIsDeferredOnlyForTheSpecificHistorySnapshotFailure() {
        let temporaryShell = TransportError.remote(
            "WEB_SELECTOR_FAILED",
            "ChatGPT conversation exposed no readable messages (roleNodes=0, turnNodes=0, articleNodes=0, loginLike=true, unavailableLike=false)"
        )
        XCTAssertTrue(WorkspaceStore.isTransientUnreadableWebHistory(temporaryShell, runtimeId: "runtime.web"))
        XCTAssertFalse(WorkspaceStore.isTransientUnreadableWebHistory(temporaryShell, runtimeId: "runtime.codex"))
        XCTAssertFalse(WorkspaceStore.isTransientUnreadableWebHistory(
            TransportError.remote("WEB_SELECTOR_FAILED", "ChatGPT composer selector not found"),
            runtimeId: "runtime.web"
        ))
        XCTAssertFalse(WorkspaceStore.isTransientUnreadableWebHistory(
            TransportError.remote("CONVERSATION_IDENTITY_UNVERIFIED", "Different conversation identity"),
            runtimeId: "runtime.web"
        ))
        XCTAssertFalse(WorkspaceStore.isTransientUnreadableWebHistory(
            TransportError.remote("WEB_BINDING_CHANGED", "Tab changed during read"),
            runtimeId: "runtime.web"
        ))
    }

    @MainActor
    func testBusyStatusPollWithoutEvidenceDoesNotInventFreshRunActivity() {
        let evidence = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNil(WorkspaceStore.verifiedRunActivityAt(lastProgressAt: nil, lastActivityAt: nil))
        XCTAssertEqual(
            WorkspaceStore.verifiedRunActivityAt(lastProgressAt: nil, lastActivityAt: evidence),
            evidence
        )
        XCTAssertEqual(
            WorkspaceStore.verifiedRunActivityAt(lastProgressAt: evidence.addingTimeInterval(5), lastActivityAt: evidence),
            evidence.addingTimeInterval(5)
        )
    }

    @MainActor
    func testUnchangedRemoteRevisionDoesNotReloadHistoryAndBusyRevisionStaysProtected() {
        let revision = Date(timeIntervalSince1970: 946_684_800)
        XCTAssertFalse(WorkspaceStore.visibleHistoryReloadDue(
            force: false,
            hasSuccessfulHistory: true,
            terminalTransition: false,
            remoteStatusIsTerminal: true,
            remoteRevision: revision,
            lastSuccessfulRemoteRevision: revision
        ), "An unchanged terminal status revision must not reload history")
        XCTAssertFalse(WorkspaceStore.visibleHistoryReloadDue(
            force: false,
            hasSuccessfulHistory: true,
            terminalTransition: false,
            remoteStatusIsTerminal: false,
            remoteRevision: revision.addingTimeInterval(1),
            lastSuccessfulRemoteRevision: revision
        ), "A changed revision must not trigger a history reload while the remote run is busy")
    }

    @MainActor
    func testFailedHistoryReadKeepsRemoteRevisionRetryableDespiteNewerCatalogDate() async throws {
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))
        await store.refreshSessions(runtime: runtime, instance: instance)

        let baselineRevision = try XCTUnwrap(RemoteAIDate.parse(RemoteAIDate.string(Date(timeIntervalSince1970: 946_684_800))))
        let remoteRevision = baselineRevision.addingTimeInterval(-1)
        await mock.setSessionStatus("photo-upload", status: "idle", updatedAt: baselineRevision)
        await store.synchronizeVisibleSession("photo-upload", force: true)
        let catalogUpdatedAt = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" })?.updatedAt)
        XCTAssertGreaterThan(catalogUpdatedAt, baselineRevision)
        await mock.setSessionStatus("photo-upload", status: "idle", updatedAt: remoteRevision)
        await mock.appendHistoryMessage(ServerMessage(
            messageId: "retry-after-history-failure",
            sessionId: "photo-upload",
            role: "assistant",
            content: "retry recovered this final",
            externalId: nil,
            createdAt: Date()
        ))
        await mock.failNextAction("loadRecentMessages")
        let beforeRetry = await mock.actionAttemptCount("loadRecentMessages")

        await store.synchronizeVisibleSession("photo-upload", force: true)
        let afterFailure = await mock.actionAttemptCount("loadRecentMessages")
        XCTAssertEqual(afterFailure, beforeRetry + 1)
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains { $0.id == "retry-after-history-failure" })

        XCTAssertTrue(WorkspaceStore.visibleHistoryReloadDue(
            force: false,
            hasSuccessfulHistory: true,
            terminalTransition: false,
            remoteStatusIsTerminal: true,
            remoteRevision: remoteRevision,
            lastSuccessfulRemoteRevision: baselineRevision
        ), "A failed read leaves the remote revision unmatched, so the next ordinary idle poll remains due")

        // Force only bypasses the normal idle status-poll interval in this test; the
        // policy assertion above verifies the failed revision itself stayed due.
        await store.synchronizeVisibleSession("photo-upload", force: true)
        let afterSuccess = await mock.actionAttemptCount("loadRecentMessages")
        XCTAssertEqual(afterSuccess, afterFailure + 1, "A failed history read must not advance the successful remote revision watermark")
        XCTAssertTrue(store.messagesBySession["photo-upload", default: []].contains { $0.id == "retry-after-history-failure" })
        await store.suspend()
    }

    @MainActor
    func testCreateSessionUndecodableFirstReplyReusesOriginalCommandWithoutDuplicate() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .malformedCreateReplyAfterCommit, historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.codex" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "codex.6" }))

        let created = await store.createSession(runtime: runtime, instance: instance, title: "Ambiguous CLI Draft")
        XCTAssertFalse(created, "A malformed result is not proof of a created Chat")
        XCTAssertTrue(store.errors[instance.id]?.contains("CREATE_SESSION_RESULT_UNVERIFIED") == true)
        let recovered = await store.createSession(runtime: runtime, instance: instance, title: "Ambiguous CLI Draft")
        XCTAssertTrue(recovered, "Retry with the original operation ID recovers the server result")
        let remote = try await mock.listSessions(machineId: "my-pc", runtimeId: runtime.id, instanceId: instance.id)
        XCTAssertEqual(remote.filter { $0.title == "Ambiguous CLI Draft" }.count, 1,
                       "Unknown delivery must never create a second Chat")
        let attempts = await mock.actionAttemptCount("createSession")
        XCTAssertEqual(attempts, 2)
        await store.suspend()
    }

    @MainActor
    func testCreateSessionCannotBeErasedByConcurrentOlderRefresh() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.codex" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "codex.6" }))

        await mock.setRequestDelay(action: "createSession", nanoseconds: 120_000_000)
        await mock.setResponseDelay(action: "listSessions", nanoseconds: 250_000_000)
        async let created = store.createSession(runtime: runtime, instance: instance, title: "Race New Session")
        try await Task.sleep(nanoseconds: 20_000_000)
        async let refreshed: Void = store.refreshSessions(runtime: runtime, instance: instance)
        let createResult = await created
        await refreshed

        XCTAssertTrue(createResult)
        XCTAssertTrue(store.sessions.contains { $0.instanceId == instance.id && $0.title == "Race New Session" }, "A late stale refresh must not erase a successfully created session")
        await store.suspend()
    }

    @MainActor
    func testLiveWebRegistrationAndBusyStateCannotBeErasedByConcurrentOlderSessionRefresh() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))

        await mock.setResponseDelay(action: "listSessions", nanoseconds: 250_000_000)
        async let staleRefresh: Void = store.refreshSessions(runtime: runtime, instance: instance)
        try await Task.sleep(nanoseconds: 30_000_000)

        let registeredAt = Date()
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: instance.id,
            sessionId: "webconv-race-live",
            type: "WEB_PAGE_REGISTERED",
            payload: [
                "localConversationId": .string("webconv-race-live"),
                "canonicalUrl": .string("https://chatgpt.com/g/g-p-remoteai/c/race-live"),
                "displayTitle": .string("Race live"),
                "projectAlias": .string("g-p-remoteai"),
                "conversationAlias": .string("race-live"),
            ],
            createdAt: registeredAt
        ), deliverLive: true)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: instance.id,
            sessionId: "webconv-race-live",
            type: "GENERATION_STARTED",
            payload: ["provider": .string("chatgpt-web")],
            createdAt: registeredAt.addingTimeInterval(0.1)
        ), deliverLive: true)

        await staleRefresh

        let live = try XCTUnwrap(store.sessions.first(where: { $0.id == "webconv-race-live" }))
        XCTAssertEqual(live.projectAlias, "g-p-remoteai")
        XCTAssertEqual(live.state, .busy, "A stale listSessions response must not roll a newer live run back or delete it")
        XCTAssertEqual(
            store.displayedProjectConversations(projectAlias: "g-p-remoteai").first?.conversationAlias,
            "race-live",
            "The in-progress desktop Chat must stay visible even if an older catalog request finishes afterward"
        )
        await store.suspend()
    }

    @MainActor
    func testProjectRefreshSkippedBeforeOnlineRetriesOnceConnectivityRecovers() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())

        // Model the UI entering ChatGPT while the app is still connecting. The first
        // Project refresh cannot hit Windows yet, but it must remember that work.
        await store.refreshWebProjects(force: true)
        let beforeOnline = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(beforeOnline, 0)

        await store.start()
        for _ in 0..<250 {
            let attempted = await mock.actionAttemptCount("listProjects") > 0
            let applied = store.webProjectsSnapshotState == .authoritativeLiveDOM
                && store.webProjects.map(\.projectAlias) == ["g-p-remoteai", "g-p-photo"]
            if attempted && applied { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }

        let afterOnline = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(afterOnline, 1)
        XCTAssertEqual(store.webProjects.map(\.projectAlias), ["g-p-remoteai", "g-p-photo"])
        XCTAssertEqual(store.webProjectsSnapshotState, .authoritativeLiveDOM)
        await store.suspend()
    }

    @MainActor
    func testAutomaticProjectRefreshShowsVerifiedWindowsCacheBeforeAuthoritativeFollowup() async throws {
        let mock = MockTransport(scenario: .verifiedWebCatalogCache, historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        let startedAt = Date()
        await store.refreshWebProjects(force: false)
        let fastReturnMilliseconds = Date().timeIntervalSince(startedAt) * 1_000
        // A busy hosted simulator can delay the MainActor test continuation even
        // when the cache-first response itself takes only a few milliseconds.
        // The stale-cache assertion below and authoritative follow-up count are
        // the behavioral contract; keep a generous bound for gross blocking.
        XCTAssertLessThan(fastReturnMilliseconds, 1_500, "Verified Windows Project cache should not wait for live ChatGPT DOM discovery")
        XCTAssertEqual(store.webProjects.map(\.projectAlias), ["g-p-remoteai", "g-p-photo"])
        XCTAssertEqual(store.webProjectsSnapshotState, .staleCache)
        XCTAssertTrue(store.hasLoadedWebProjects)
        XCTAssertNil(store.errors["web.projects"])

        for _ in 0..<300 {
            if await mock.actionAttemptCount("listProjects") >= 2,
               store.webProjectsSnapshotState == .authoritativeLiveDOM {
                break
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let finalProjectAttempts = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(finalProjectAttempts, 2, "Cache-first automatic load should schedule exactly one authoritative DOM follow-up")
        XCTAssertEqual(store.webProjectsSnapshotState, .authoritativeLiveDOM)
        XCTAssertEqual(store.webProjects.map(\.projectAlias), ["g-p-remoteai", "g-p-photo"])
        await store.suspend()
    }

    @MainActor
    func testAutomaticProjectRefreshUsesFreshnessBudgetAndYieldsToActiveWebChat() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        let baseline = await mock.actionAttemptCount("listProjects")
        await store.refreshWebProjects(force: false)
        let afterFirstAutomatic = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(afterFirstAutomatic, baseline + 1)

        await store.refreshWebProjects(force: false)
        let afterSecondAutomatic = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(afterSecondAutomatic, afterFirstAutomatic, "A fresh automatic Project refresh must not immediately rescan ChatGPT DOM")

        await store.refreshWebProjects(force: true)
        let afterForcedRefresh = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(afterForcedRefresh, afterFirstAutomatic + 1, "Explicit pull-to-refresh must bypass the automatic freshness budget")

        let activeSession = SessionDescriptor(id: "web-active", instanceId: "web.chatgpt", title: "Active Web Chat", state: .busy, updatedAt: Date())
        store.sessions.append(activeSession)
        let beforeActiveAutomatic = await mock.actionAttemptCount("listProjects")
        await store.refreshWebProjects(force: false)
        let afterActiveAutomatic = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(afterActiveAutomatic, beforeActiveAutomatic, "Automatic Project discovery must yield while a ChatGPT Web conversation is active")

        await store.suspend()
    }

    @MainActor
    func testDeferredProjectRefreshResumesAfterActiveWebChatCatalogReconciliation() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.refreshWebProjects(force: true)
        let before = await mock.actionAttemptCount("listProjects")

        // Root and Project Chats share the same browser. A busy root Chat must
        // not let a discovery scan disturb its tab, but must not permanently
        // suppress the Project catalog either.
        store.sessions.append(SessionDescriptor(
            id: "unsent-root-web-active", instanceId: "web.chatgpt",
            title: "Active root Chat", state: .busy, updatedAt: Date()
        ))
        await store.refreshWebProjects(force: false)
        let whileBusy = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(whileBusy, before)

        let web = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(web)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "web.chatgpt" }))
        // The authoritative catalog no longer contains the injected busy row.
        // Reconciliation must drain the deferred request even if the 20s TTL
        // has not expired.
        await store.refreshSessions(runtime: web, instance: instance)
        // Counted dispatch is not completed reconciliation. A CI scheduler may
        // resume this test immediately after MockTransport records the attempt,
        // before the authoritative response has reached WorkspaceStore.
        for _ in 0..<600 {
            if await mock.actionAttemptCount("listProjects") > before,
               store.webProjectsSnapshotState == .authoritativeLiveDOM { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let afterReconciliation = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(afterReconciliation, before + 1)
        XCTAssertEqual(store.webProjectsSnapshotState, .authoritativeLiveDOM)
        await store.suspend()
    }

    @MainActor
    func testWorkspaceCoalescesRefreshAndDoubleCreateWithFinalServerState() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await mock.setExecutionDelay(nanoseconds: 140_000_000)

        async let refreshA: Void = store.refreshWebProjects()
        async let refreshB: Void = store.refreshWebProjects()
        async let refreshC: Void = store.refreshWebProjects()
        _ = await (refreshA, refreshB, refreshC)
        for _ in 0..<100 {
            if await mock.actionAttemptCount("listProjects") >= 2 { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let listProjectAttempts = await mock.actionAttemptCount("listProjects")
        XCTAssertEqual(listProjectAttempts, 2, "Refreshes requested while one request is in flight must coalesce into exactly one queued rerun")
        XCTAssertEqual(store.webProjects.count, 2)

        async let createA = store.createWebProject(name: "Race Project")
        async let createB = store.createWebProject(name: "Race Project")
        let (createdA, createdB) = await (createA, createB)
        let created = [createdA, createdB].compactMap { $0 }
        XCTAssertEqual(created.count, 1)
        let createProjectAttempts = await mock.actionAttemptCount("createProject")
        let finalProjectCount = await mock.projectCount()
        XCTAssertEqual(createProjectAttempts, 1)
        XCTAssertEqual(finalProjectCount, 3, "Server state must contain exactly one newly created Project")
        XCTAssertEqual(store.webProjects.filter { $0.displayName == "Race Project" }.count, 1)

        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 140_000_000)
        let baselineConversationRefreshes = await mock.actionAttemptCount("listProjectConversations")
        async let conversationRefreshA: Void = store.loadProjectConversations(projectAlias: "g-p-remoteai")
        async let conversationRefreshB: Void = store.loadProjectConversations(projectAlias: "g-p-remoteai")
        async let conversationRefreshC: Void = store.loadProjectConversations(projectAlias: "g-p-remoteai")
        _ = await (conversationRefreshA, conversationRefreshB, conversationRefreshC)
        for _ in 0..<100 {
            if await mock.actionAttemptCount("listProjectConversations") >= baselineConversationRefreshes + 2 { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let finalConversationRefreshes = await mock.actionAttemptCount("listProjectConversations")
        XCTAssertEqual(finalConversationRefreshes, baselineConversationRefreshes + 2, "Per-Project refreshes must coalesce into one queued rerun instead of being dropped")
        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 0)

        await store.loadProjectConversations(projectAlias: "g-p-remoteai")
        async let conversationA = store.createWebConversation(projectAlias: "g-p-remoteai")
        async let conversationB = store.createWebConversation(projectAlias: "g-p-remoteai")
        let (conversationResultA, conversationResultB) = await (conversationA, conversationB)
        let conversations = [conversationResultA, conversationResultB].compactMap { $0 }
        XCTAssertEqual(conversations.count, 1)
        let createConversationAttempts = await mock.actionAttemptCount("createConversation")
        let finalConversationCount = await mock.projectConversationCount("g-p-remoteai")
        XCTAssertEqual(createConversationAttempts, 1)
        XCTAssertEqual(finalConversationCount, 2, "Server Project must gain exactly one conversation")
        XCTAssertEqual(
            store.displayedProjectConversations(projectAlias: "g-p-remoteai").count,
            2,
            "The newly created Chat must be immediately visible through the activity overlay without mutating the provider pagination backing"
        )
        XCTAssertEqual(
            store.projectConversationsByAlias["g-p-remoteai"]?.count,
            1,
            "Phone creation must not fabricate provider membership or clear pagination state before the next authoritative sidebar refresh"
        )
        await store.suspend()
    }

    @MainActor
    func testStaleProjectAndConversationResponsesCannotOverwriteNewerMutations() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        await mock.setResponseDelay(action: "listProjects", nanoseconds: 220_000_000)
        let staleProjectRefresh = Task { await store.refreshWebProjects() }
        for _ in 0..<100 {
            if await mock.actionAttemptCount("listProjects") > 0 { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let createdProjectResult = await store.createWebProject(name: "Created During Stale Refresh")
        let createdProject = try XCTUnwrap(createdProjectResult)
        await staleProjectRefresh.value
        let serverProjectCount = await mock.projectCount()
        XCTAssertEqual(serverProjectCount, 3)
        XCTAssertEqual(store.webProjects.filter { $0.projectAlias == createdProject.projectAlias }.count, 1)
        XCTAssertEqual(store.webProjects.first?.projectAlias, createdProject.projectAlias, "A stale listProjects response must not erase the newly created Project")

        await mock.setResponseDelay(action: "listProjects", nanoseconds: 0)
        await store.loadProjectConversations(projectAlias: "g-p-remoteai")
        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 220_000_000)
        let baselineAttempts = await mock.actionAttemptCount("listProjectConversations")
        let staleConversationRefresh = Task { await store.loadProjectConversations(projectAlias: "g-p-remoteai") }
        for _ in 0..<100 {
            if await mock.actionAttemptCount("listProjectConversations") > baselineAttempts { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let createdConversationResult = await store.createWebConversation(projectAlias: "g-p-remoteai")
        let createdConversation = try XCTUnwrap(createdConversationResult)
        await staleConversationRefresh.value
        let serverConversationCount = await mock.projectConversationCount("g-p-remoteai")
        XCTAssertEqual(serverConversationCount, 2)
        let visibleRows = store.displayedProjectConversations(projectAlias: "g-p-remoteai")
        XCTAssertEqual(visibleRows.filter { $0.id == createdConversation.id }.count, 1)
        XCTAssertEqual(visibleRows.first?.id, createdConversation.id, "A stale conversation page must not hide the newly created conversation from the visible activity head")
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"], "The stale race must not mutate provider pagination backing")
        await store.suspend()
    }

    @MainActor
    func testCreateProjectUsesTransportTruthWhenPresentationMachineStateIsStale() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        store.machine.state = .connecting

        let created = await store.createWebProject(name: "Stale presentation create")

        XCTAssertNotNil(created)
        let createAttempts = await mock.actionAttemptCount("createProject")
        XCTAssertEqual(createAttempts, 1)
        XCTAssertEqual(store.machine.state, .online)
        XCTAssertNil(store.errors["web.projects"])
        await store.suspend()
    }

    @MainActor
    func testForcedProjectConversationRefreshBypassesWindowsVerifiedCache() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        await store.loadProjectConversations(projectAlias: "g-p-remoteai", force: true)

        let preferCache = await mock.lastPreferCacheValue("listProjectConversations")
        XCTAssertEqual(preferCache, false, "Explicit Project refresh must request live Windows/ChatGPT state instead of the verified cache")
        await store.suspend()
    }

    @MainActor
    func testForcedProjectRefreshBypassesAutomaticFreshnessWindow() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"])

        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 2)
        let beforeAutomaticAttempt = await mock.actionAttemptCount("listProjectConversations")
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", force: false)
        let afterAutomaticAttempt = await mock.actionAttemptCount("listProjectConversations")
        XCTAssertEqual(afterAutomaticAttempt, beforeAutomaticAttempt, "An immediate automatic refresh should stay throttled")
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"])

        await store.loadProjectConversations(projectAlias: "g-p-remoteai", force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["seed-0", "seed-1"], "Foreground/user-forced refresh must bypass the automatic freshness window")
        await store.suspend()
    }

    @MainActor
    func testProjectRefreshAutomaticallyLoadsAllPagesPastFiftyRows() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 125)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)

        let rows = store.projectConversationsByAlias["g-p-remoteai"] ?? []
        XCTAssertEqual(rows.count, 125, "A Project refresh must not truncate the sidebar conversation list at 50 rows")
        XCTAssertEqual(rows.first?.conversationAlias, "seed-0")
        XCTAssertEqual(rows.last?.conversationAlias, "seed-124")
        XCTAssertEqual(store.projectHasMoreByAlias["g-p-remoteai"], false)
        let pageAttempts = await mock.actionAttemptCount("listProjectConversations")
        XCTAssertGreaterThanOrEqual(pageAttempts, 3)
        await store.suspend()
    }

    @MainActor
    func testSessionCatalogDoesNotOverrideProviderProjectOrderAfterReconnect() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 3)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["seed-0", "seed-1", "seed-2"])

        let activity = Date().addingTimeInterval(120)
        await mock.seedWebProjectSession(
            alias: "g-p-remoteai",
            conversationAlias: "seed-2",
            title: "Desktop changed this chat",
            status: "idle",
            lastActivityAt: activity
        )

        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "web.chatgpt" }))
        await store.refreshSessions(runtime: runtime, instance: instance)

        XCTAssertEqual(
            store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias),
            ["seed-0", "seed-1", "seed-2"],
            "Activity ordering must not truncate or mutate the provider snapshot"
        )
        XCTAssertEqual(
            store.displayedProjectConversations(projectAlias: "g-p-remoteai").map(\.conversationAlias),
            ["seed-2", "seed-0", "seed-1"],
            "A desktop-modified Chat must move to the visible recent-activity head"
        )
        await store.suspend()
    }

    @MainActor
    func testDisplayedProjectConversationsCollapseEncodedAndDecodedConversationAliases() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        let now = Date()
        store.projectConversationsByAlias["g-p-remoteai"] = [
            WebConversationDescriptor(
                localConversationId: "provider-local-id",
                canonicalUrl: "https://chatgpt.com/g/g-p-remoteai/c/local-chatgpt%3Aabc-123",
                projectId: "remoteai",
                displayTitle: "Same chat from provider",
                projectAlias: "g-p-remoteai",
                conversationAlias: "local-chatgpt%3Aabc-123",
                lastVisited: now,
                updatedAt: now
            )
        ]
        store.sessions.append(SessionDescriptor(
            id: "activity-local-id",
            instanceId: "web.chatgpt",
            title: "Same chat from activity",
            state: .busy,
            updatedAt: now.addingTimeInterval(1),
            projectAlias: "g-p-remoteai",
            canonicalUrl: "https://chatgpt.com/g/g-p-remoteai/c/local-chatgpt:abc-123",
            lastActivityAt: now.addingTimeInterval(1)
        ))

        let rows = store.displayedProjectConversations(projectAlias: "g-p-remoteai")
        XCTAssertEqual(rows.count, 1, "Percent-encoded and decoded aliases are the same ChatGPT conversation identity")
        XCTAssertEqual(rows.first?.localConversationId, "provider-local-id", "Prefer the provider-backed row while overlaying live activity")

        if let index = store.sessions.firstIndex(where: { $0.id == "activity-local-id" }) {
            store.sessions[index].state = .idle
        }
        XCTAssertTrue(
            store.displayedProjectConversations(projectAlias: "g-p-remoteai").isEmpty,
            "A detached idle local-chatgpt placeholder from the Build 38 cache must not remain visible as a real Project chat"
        )
        await store.suspend()
    }

    @MainActor
    func testBusyProjectSessionMissingFromDOMIsMaterializedImmediately() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 2)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)

        let activity = Date().addingTimeInterval(120)
        await mock.seedWebProjectSession(
            alias: "g-p-remoteai",
            conversationAlias: "busy-live",
            title: "Still running on desktop",
            status: "generating",
            lastActivityAt: activity
        )

        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "web.chatgpt" }))
        await store.refreshSessions(runtime: runtime, instance: instance)

        let providerRows = store.projectConversationsByAlias["g-p-remoteai"] ?? []
        XCTAssertEqual(providerRows.map(\.conversationAlias), ["seed-0", "seed-1"], "Busy visibility must not rewrite provider ordering")
        let displayedRows = store.displayedProjectConversations(projectAlias: "g-p-remoteai")
        XCTAssertEqual(displayedRows.first?.conversationAlias, "busy-live")
        XCTAssertEqual(displayedRows.first?.displayTitle, "Still running on desktop")
        XCTAssertEqual(store.sessions.first(where: { $0.id == "webconv-busy-live" })?.state, .busy)
        await store.suspend()
    }

    @MainActor
    func testStaleWindowsProjectCacheAutomaticallyLoadsAllPagesPastFiftyRows() async throws {
        let mock = MockTransport(scenario: .staleWebCatalog, historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 125)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: false)

        let rows = store.projectConversationsByAlias["g-p-remoteai"] ?? []
        XCTAssertEqual(rows.count, 125, "A stable Windows cache must not truncate a large Project at the first 50 rows")
        XCTAssertEqual(rows.first?.conversationAlias, "seed-0")
        XCTAssertEqual(rows.last?.conversationAlias, "seed-124")
        XCTAssertEqual(store.projectHasMoreByAlias["g-p-remoteai"], false)
        let pageAttempts = await mock.actionAttemptCount("listProjectConversations")
        XCTAssertGreaterThanOrEqual(pageAttempts, 3)
        await store.suspend()
    }

    @MainActor
    func testProjectRefreshDoesNotCommitHalfPagedSnapshotWhenCatalogChangesMidRead() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 65)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.count, 65)

        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 125)
        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 180_000_000)
        let baselineAttempts = await mock.actionAttemptCount("listProjectConversations")
        let refresh = Task { await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true) }
        for _ in 0..<80 {
            if await mock.actionAttemptCount("listProjectConversations") > baselineAttempts { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // The first page has already been materialized with the 125-row snapshot but is
        // delayed in transit. Mutating the server here makes page 2 belong to a different
        // snapshot, which must never be committed as a mixed/complete catalog.
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 126)
        await refresh.value

        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.count, 65, "A changed page-2 snapshot must preserve the last fully accepted Project list")
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .partialDOM)
        XCTAssertNil(store.errors["web.project.g-p-remoteai"])
        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 0)
        await store.suspend()
    }

    @MainActor
    func testDesktopRegistrationDuringProjectRefreshPreservesProviderOrderAndQueuesRefresh() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"])

        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 180_000_000)
        let baselineAttempts = await mock.actionAttemptCount("listProjectConversations")
        let refresh = Task { await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true) }
        for _ in 0..<80 {
            if await mock.actionAttemptCount("listProjectConversations") > baselineAttempts { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "web.chatgpt",
            sessionId: "webconv-race-live",
            type: "WEB_PAGE_REGISTERED",
            payload: [
                "localConversationId": .string("webconv-race-live"),
                "canonicalUrl": .string("https://chatgpt.com/g/g-p-remoteai/c/race-live"),
                "displayTitle": .string("Still running on desktop"),
                "projectAlias": .string("g-p-remoteai"),
                "conversationAlias": .string("race-live"),
                "activeTabId": .number(73),
            ],
            createdAt: Date()
        ), deliverLive: true)
        await refresh.value

        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"], "Registration must not invent a Project position outside the provider sidebar")
        XCTAssertTrue(store.sessions.contains(where: { $0.id == "webconv-race-live" }), "The registered desktop Chat must remain available through session identity")
        for _ in 0..<80 {
            if await mock.actionAttemptCount("listProjectConversations") >= baselineAttempts + 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let attemptsAfterRegistration = await mock.actionAttemptCount("listProjectConversations")
        XCTAssertGreaterThanOrEqual(attemptsAfterRegistration, baselineAttempts + 2, "A registration that races an in-flight Project scan must queue a complete follow-up refresh")
        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 0)
        await store.suspend()
    }

    @MainActor
    func testPhoneSendKeepsProviderProjectOrderWhileShowingBusyState() async throws {
        let mock = MockTransport(scenario: .deltaOnlySend, historyCount: 0)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 2)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["seed-0", "seed-1"])

        let sent = await store.send(
            text: "phone-ordering",
            runtimeId: "runtime.web",
            instanceId: "web.chatgpt",
            sessionId: "webconv-seed-1"
        )

        XCTAssertTrue(sent)
        XCTAssertEqual(
            store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias),
            ["seed-0", "seed-1"],
            "A confirmed phone send must not invent a Project order before the sidebar refresh returns"
        )
        XCTAssertEqual(store.displayedProjectConversations(projectAlias: "g-p-remoteai").map(\.conversationAlias), ["seed-1", "seed-0"])
        XCTAssertEqual(store.sessions.first(where: { $0.id == "webconv-seed-1" })?.state, .busy)
        await store.suspend()
    }

    @MainActor
    func testLiveDesktopProjectRunKeepsKnownConversationInProviderPosition() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 2)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["seed-0", "seed-1"])

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "web.chatgpt",
            sessionId: "webconv-seed-1",
            type: "GENERATION_STARTED",
            payload: ["provider": .string("chatgpt-web")],
            createdAt: Date()
        ), deliverLive: true)

        for _ in 0..<80 {
            if store.sessions.first(where: { $0.id == "webconv-seed-1" })?.state == .busy { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(
            store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias),
            ["seed-0", "seed-1"],
            "Live activity must preserve the complete provider backing order"
        )
        XCTAssertEqual(
            store.displayedProjectConversations(projectAlias: "g-p-remoteai").map(\.conversationAlias),
            ["seed-1", "seed-0"],
            "A known desktop Chat must move to the visible head as soon as it becomes Busy"
        )
        XCTAssertEqual(store.sessions.first(where: { $0.id == "webconv-seed-1" })?.state, .busy)
        await store.suspend()
    }

    @MainActor
    func testStatusPollRecoversUnfinishedDesktopProjectRunWithoutReorderingKnownRows() async throws {
        let mock = MockTransport(historyCount: 0)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 2)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["seed-0", "seed-1"])

        let startedAt = Date()
        await mock.appendHistoryMessage(ServerMessage(
            messageId: "desktop-running-user",
            sessionId: "webconv-seed-1",
            role: "user",
            content: "desktop turn still running",
            externalId: nil,
            createdAt: startedAt
        ))

        // No live GENERATION_STARTED event is delivered. This models a phone that was
        // backgrounded/disconnected while the desktop run began. getSessionStatus is the
        // recovery authority and must both restore busy state and Project ordering.
        await store.synchronizeVisibleSession("webconv-seed-1", force: true)

        XCTAssertEqual(store.sessions.first(where: { $0.id == "webconv-seed-1" })?.state, .busy)
        XCTAssertNotNil(store.liveRunStatusBySession["webconv-seed-1"])
        XCTAssertEqual(
            store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias),
            ["seed-0", "seed-1"],
            "Status recovery must preserve the complete provider backing order"
        )
        XCTAssertEqual(
            store.displayedProjectConversations(projectAlias: "g-p-remoteai").map(\.conversationAlias),
            ["seed-1", "seed-0"],
            "Polling recovery must also restore the running Chat's visible recent position"
        )
        await store.suspend()
    }

    @MainActor
    func testDesktopRegisteredConversationAppearsAsBusyOverlayBeforeGenerationCompletes() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"])

        let registeredAt = Date()
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "web.chatgpt",
            sessionId: "webconv-desktop-live",
            type: "WEB_PAGE_REGISTERED",
            payload: [
                "localConversationId": .string("webconv-desktop-live"),
                "canonicalUrl": .string("https://chatgpt.com/g/g-p-remoteai/c/desktop-live"),
                "displayTitle": .string("Desktop live chat"),
                "projectAlias": .string("g-p-remoteai"),
                "conversationAlias": .string("desktop-live"),
                "activeTabId": .number(42),
            ],
            createdAt: registeredAt
        ), deliverLive: true)

        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"])
        for _ in 0..<80 {
            if store.sessions.contains(where: { $0.id == "webconv-desktop-live" }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let registeredSession = try XCTUnwrap(store.sessions.first(where: { $0.id == "webconv-desktop-live" }))
        XCTAssertEqual(registeredSession.projectAlias, "g-p-remoteai")
        XCTAssertEqual(registeredSession.title, "Desktop live chat")
        XCTAssertEqual(registeredSession.state, .idle)

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "web.chatgpt",
            sessionId: "webconv-desktop-live",
            type: "GENERATION_STARTED",
            payload: ["provider": .string("chatgpt-web")],
            createdAt: registeredAt.addingTimeInterval(0.1)
        ), deliverLive: true)

        for _ in 0..<80 {
            if store.sessions.first(where: { $0.id == "webconv-desktop-live" })?.state == .busy { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(store.sessions.first(where: { $0.id == "webconv-desktop-live" })?.state, .busy)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"], "Busy state must not rewrite the durable provider order")
        XCTAssertEqual(
            store.displayedProjectConversations(projectAlias: "g-p-remoteai").first?.conversationAlias,
            "desktop-live",
            "An unfinished desktop conversation missing from the lazy sidebar must still be visible immediately"
        )
        await store.suspend()
    }

    @MainActor
    func testForcedProjectRefreshRetriesTransientStaleResultEvenWithExistingRows() async throws {
        let mock = MockTransport(scenario: .staleThenFreshProjectConversations, historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 2)
        let cache = try SQLiteStore.inMemory()
        let now = Date()
        let old = WebConversationDescriptor(
            localConversationId: "webconv-old-cache",
            canonicalUrl: "https://chatgpt.com/g/g-p-remoteai/c/old-cache",
            projectId: nil,
            displayTitle: "Old cached conversation",
            projectAlias: "g-p-remoteai",
            conversationAlias: "old-cache",
            lastVisited: now.addingTimeInterval(-60),
            updatedAt: now.addingTimeInterval(-60)
        )
        try await cache.put([old], key: "web.project.g-p-remoteai.conversations")
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)

        let attempts = await mock.actionAttemptCount("listProjectConversations")
        XCTAssertEqual(attempts, 2, "A forced refresh must retry one transient stale/partial live read even when an older verified list is already visible")
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["seed-0", "seed-1"])
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .authoritativeLiveDOM)
        XCTAssertNil(store.errors["web.project.g-p-remoteai"])
        await store.suspend()
    }

    @MainActor
    func testStaleProjectRefreshCannotShrinkPreviouslyAcceptedConversationList() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 3)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(
            store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias),
            ["seed-0", "seed-1", "seed-2"]
        )

        // Simulate a Windows last-known-good catalog lagging behind the phone's
        // already accepted complete live snapshot.
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 2)
        await mock.setScenario(.staleWebCatalog)
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)

        XCTAssertEqual(
            store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias),
            ["seed-0", "seed-1", "seed-2"],
            "A stale Windows refresh must never delete rows from the phone's previously accepted Project list"
        )
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .staleCache)
        await store.suspend()
    }

    @MainActor
    func testVerifiedStaleProjectCatalogRepairsSameAgeNonSyntheticTitleAndPersistsIt() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 1)
        await mock.setProjectConversationTitle(alias: "g-p-remoteai", conversationAlias: "seed-0", title: "test")
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        let accepted = try XCTUnwrap(store.projectConversationsByAlias["g-p-remoteai"]?.first)
        XCTAssertEqual(accepted.displayTitle, "test")

        // Windows has newer title metadata for the exact same provider identity, but
        // the live ChatGPT Project DOM is partial so membership/order must stay stale.
        // A non-placeholder old phone title must still converge when the verified hint
        // is at least as recent as the accepted descriptor.
        await mock.setProjectConversationTitle(alias: "g-p-remoteai", conversationAlias: "seed-0", title: "回复数字888")
        await mock.setScenario(.staleWebCatalog)
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)

        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.first?.displayTitle, "回复数字888")
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .staleCache)
        let cached: [WebConversationDescriptor]? = try await cache.get([WebConversationDescriptor].self, key: "web.project.g-p-remoteai.conversations")
        XCTAssertEqual(cached?.first?.displayTitle, "回复数字888", "Title-only convergence must survive a cold app restart")
        await store.suspend()
    }

    @MainActor
    func testOlderVerifiedStaleTitleCannotRegressNewerPhoneMetadata() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 1)
        let cache = try SQLiteStore.inMemory()
        let future = Date().addingTimeInterval(120)
        let newerPhoneRow = WebConversationDescriptor(
            localConversationId: "webconv-seed-0",
            canonicalUrl: "https://chatgpt.com/g/g-p-remoteai/c/seed-0",
            projectId: nil,
            displayTitle: "Newer phone title",
            projectAlias: "g-p-remoteai",
            conversationAlias: "seed-0",
            lastVisited: future,
            updatedAt: future
        )
        try await cache.put([newerPhoneRow], key: "web.project.g-p-remoteai.conversations")
        await mock.setProjectConversationTitle(alias: "g-p-remoteai", conversationAlias: "seed-0", title: "Older Windows title")
        await mock.setScenario(.staleWebCatalog)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)

        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.first?.displayTitle, "Newer phone title")
        await store.suspend()
    }

    @MainActor
    func testVerifiedStaleProjectCatalogExpandsPreviouslyTruncatedPhoneCacheWithoutDeletingRows() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 50)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.count, 50)

        // Model an installed older build whose accepted phone cache stopped at page 1,
        // while Windows already holds the full verified Project catalog. Stale recovery
        // may add positive membership evidence, but it must not delete/reorder the 50
        // rows the phone previously accepted.
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 125)
        await mock.setScenario(.staleWebCatalog)
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)

        let merged = store.projectConversationsByAlias["g-p-remoteai"] ?? []
        XCTAssertEqual(merged.count, 125, "A verified Windows cache must be allowed to fill rows missing from an older truncated phone cache")
        XCTAssertEqual(Array(merged.prefix(50)).map(\.conversationAlias), (0..<50).map { "seed-\($0)" }, "Stale recovery must preserve the relative order of every previously accepted phone row")
        XCTAssertEqual(merged.last?.conversationAlias, "seed-124")
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .staleCache)
        let cached: [WebConversationDescriptor]? = try await cache.get([WebConversationDescriptor].self, key: "web.project.g-p-remoteai.conversations")
        XCTAssertEqual(cached?.count, 125, "Recovered positive membership must survive app restart instead of falling back to the old 50-row cache")
        await store.suspend()
    }

    @MainActor
    func testVerifiedStaleProjectHeadShowsNewestRegisteredChatWithoutDeletingCachedTail() async throws {
        let mock = MockTransport(historyCount: 1)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"])

        await mock.prependProjectConversation(alias: "g-p-remoteai", conversationAlias: "stale-new-head", title: "Newest registered chat")
        await mock.setScenario(.staleWebCatalog)
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)

        let merged = store.projectConversationsByAlias["g-p-remoteai"] ?? []
        XCTAssertEqual(merged.map(\.conversationAlias), ["stale-new-head", "mock-1"], "A verified Windows stale-cache head must not be hidden by a non-empty phone cache")
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .staleCache)
        XCTAssertNil(store.errors["web.project.g-p-remoteai"])
        XCTAssertTrue(store.sessions.contains(where: { $0.id == "webconv-stale-new-head" }), "The merged newest Project chat must also enter the session catalog so it can be opened immediately")
        await store.suspend()
    }

    @MainActor
    func testPartialProjectHeadMergeShowsNewestChatWithoutDeletingVerifiedTail() async throws {
        let mock = MockTransport(historyCount: 1)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai")
        let verified = store.projectConversationsByAlias["g-p-remoteai"] ?? []
        XCTAssertEqual(verified.map(\.conversationAlias), ["mock-1"])

        await mock.setScenario(.partialWebCatalogWithNewHead)
        await store.loadProjectConversations(projectAlias: "g-p-remoteai", refresh: true, force: true)

        let merged = store.projectConversationsByAlias["g-p-remoteai"] ?? []
        XCTAssertEqual(merged.map(\.conversationAlias), ["partial-new-head", "mock-1"])
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .partialDOM)
        XCTAssertNil(store.errors["web.project.g-p-remoteai"])
        let cached: [WebConversationDescriptor]? = try await cache.get([WebConversationDescriptor].self, key: "web.project.g-p-remoteai.conversations")
        XCTAssertEqual(cached?.map(\.conversationAlias), ["partial-new-head", "mock-1"])
        await store.suspend()
    }

    @MainActor
    func testPartialWebCatalogCannotOverwriteVerifiedProjectsConversationsOrCache() async throws {
        let mock = MockTransport(historyCount: 1)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        await store.refreshWebProjects()
        await mock.setProjectConversationTitle(alias: "g-p-remoteai", conversationAlias: "mock-1", title: "ChatGPT deadbeef")
        await store.loadProjectConversations(projectAlias: "g-p-remoteai")
        let verifiedProjects = store.webProjects
        let verifiedConversations = store.projectConversationsByAlias["g-p-remoteai"] ?? []
        XCTAssertEqual(verifiedProjects.count, 2)
        XCTAssertEqual(verifiedConversations.count, 1)
        XCTAssertEqual(verifiedConversations.first?.displayTitle, "ChatGPT deadbeef")

        await mock.setProjectConversationTitle(alias: "g-p-remoteai", conversationAlias: "mock-1", title: "Recovered real title")
        await mock.setScenario(.partialWebCatalog)
        await store.refreshWebProjects()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai")

        XCTAssertEqual(store.webProjects, verifiedProjects, "A successful-but-partial Project snapshot must not replace verified live DOM state")
        let repairedConversations = store.projectConversationsByAlias["g-p-remoteai"] ?? []
        XCTAssertEqual(repairedConversations.map(\.localConversationId), verifiedConversations.map(\.localConversationId), "A partial conversation snapshot must not replace verified identities")
        XCTAssertEqual(repairedConversations.first?.displayTitle, "Recovered real title", "A matching verified alias may accept safer live title metadata from a partial DOM")
        let cachedProjects: [WebProjectDescriptor]? = try await cache.get([WebProjectDescriptor].self, key: "web.projects")
        let cachedConversations: [WebConversationDescriptor]? = try await cache.get([WebConversationDescriptor].self, key: "web.project.g-p-remoteai.conversations")
        XCTAssertEqual(cachedProjects, verifiedProjects)
        XCTAssertEqual(cachedConversations?.map(\.localConversationId), verifiedConversations.map(\.localConversationId))
        XCTAssertEqual(cachedConversations?.first?.displayTitle, "Recovered real title")
        XCTAssertNotNil(store.errors["web.projects"])
        XCTAssertNil(store.errors["web.project.g-p-remoteai"], "A partial conversation DOM with verified rows is a background freshness state, not a red user-visible failure")
        await store.suspend()
    }

    @MainActor
    func testFreshPhoneUsesVerifiedWindowsConversationRowsWhileCurrentDOMIsPartial() async throws {
        let mock = MockTransport(scenario: .partialWebCatalog, historyCount: 1)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        await store.loadProjectConversations(projectAlias: "g-p-remoteai")

        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"])
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .partialDOM)
        XCTAssertNil(store.errors["web.project.g-p-remoteai"], "Verified Windows rows must stay usable while ChatGPT finishes mounting the sidebar")
        let cached: [WebConversationDescriptor]? = try await cache.get([WebConversationDescriptor].self, key: "web.project.g-p-remoteai.conversations")
        XCTAssertNil(cached, "A partial-DOM bootstrap remains non-authoritative and must not replace the phone's durable verified cache")
        await store.suspend()
    }

    @MainActor
    func testAntigravityAuthoritativeHistoryWindowPrunesOnlyStaleAssistantRows() {
        let base = Date(timeIntervalSince1970: 1_790_167_500)
        let authoritative = [
            ChatMessage(id: "ag-user", sessionId: "ag", sequence: nil, role: .user, kind: .text, text: "question", toolName: nil, toolStatus: nil, detail: nil, createdAt: base),
            ChatMessage(id: "ag-final-1", sessionId: "ag", sequence: nil, role: .assistant, kind: .text, text: "first canonical", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(6)),
            ChatMessage(id: "ag-final-2", sessionId: "ag", sequence: nil, role: .assistant, kind: .text, text: "latest canonical", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(20)),
        ]
        let local = [
            ChatMessage(id: "very-old", sessionId: "ag", sequence: 1, role: .assistant, kind: .text, text: "keep old page", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(-30)),
            ChatMessage(id: "ag-final-1", sessionId: "ag", sequence: 2, role: .assistant, kind: .text, text: "first canonical", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(6)),
            ChatMessage(id: "legacy-random-final", sessionId: "ag", sequence: 3, role: .assistant, kind: .text, text: "stale planner reply", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(7.3)),
            ChatMessage(id: "optimistic-user", sessionId: "ag", sequence: nil, role: .user, kind: .text, text: "keep user", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(8)),
        ]

        XCTAssertEqual(
            WorkspaceStore.staleAntigravityAssistantIDs(local: local, authoritative: authoritative),
            Set(["legacy-random-final"])
        )
    }

    @MainActor
    func testAntigravityHistoryReplacementPublishesOneMergedTranscript() async throws {
        let base = Date(timeIntervalSince1970: 1_790_167_500)
        let store = WorkspaceStore(transport: MockTransport(historyCount: 0), cache: try SQLiteStore.inMemory())
        let local = [
            ChatMessage(id: "older-assistant", sessionId: "ag", sequence: 1, role: .assistant, kind: .text, text: "older page", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(-60)),
            ChatMessage(id: "ag-user", sessionId: "ag", sequence: 2, role: .user, kind: .text, text: "question", toolName: nil, toolStatus: nil, detail: nil, createdAt: base),
            ChatMessage(id: "legacy-final", sessionId: "ag", sequence: 3, role: .assistant, kind: .text, text: "intermediate answer", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(6)),
            ChatMessage(id: "unrelated-tool", sessionId: "ag", sequence: 4, role: .tool, kind: .toolEvent, text: "", toolName: "DevSpace", toolStatus: "Completed", detail: nil, createdAt: base.addingTimeInterval(8)),
        ]
        let canonical = ChatMessage(id: "canonical-final", sessionId: "ag", sequence: 5, role: .assistant, kind: .text, text: "canonical answer", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(7))
        store.messagesBySession["ag"] = local

        var publishedIDs: [[String]] = []
        let subscription = store.$messagesBySession.dropFirst().sink { snapshot in
            publishedIDs.append(snapshot["ag", default: []].map(\.id))
        }

        await store.reconcileAntigravityAuthoritativeAssistantWindow([canonical], sessionId: "ag")

        XCTAssertEqual(publishedIDs, [["older-assistant", "ag-user", "canonical-final", "unrelated-tool"]],
                       "Replacing stale assistant history must publish the merged transcript once, never a delete-only intermediate list")
        withExtendedLifetime(subscription) {}
    }

    @MainActor
    func testWebTranscriptReconciliationCollapsesOnlyAdjacentExactAssistantDuplicates() {
        let base = Date(timeIntervalSince1970: 1_790_167_600)
        let rows = [
            ChatMessage(id: "a-old", sessionId: "web", sequence: 10, role: .assistant, kind: .text, text: "same final", toolName: nil, toolStatus: nil, detail: nil, createdAt: base),
            ChatMessage(id: "a-new", sessionId: "web", sequence: 11, role: .assistant, kind: .text, text: "same final", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(1)),
            ChatMessage(id: "user", sessionId: "web", sequence: 12, role: .user, kind: .text, text: "again", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(2)),
            ChatMessage(id: "a-legit", sessionId: "web", sequence: 13, role: .assistant, kind: .text, text: "same final", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(3)),
        ]

        XCTAssertEqual(
            WorkspaceStore.adjacentExactWebAssistantDuplicateIDs(rows),
            Set(["a-old"])
        )
    }

    func testLongMessageRenderingPolicyKeepsChatRowsBounded() {
        let huge = String(repeating: "RemoteAI diagnostics line\n", count: 8_000)
        XCTAssertTrue(MessageRenderingPolicy.isLarge(huge))
        let inline = MessageRenderingPolicy.inlineText(huge)
        XCTAssertLessThan(inline.utf8.count, 16 * 1024)
        XCTAssertTrue(inline.contains("长消息已折叠"))
        XCTAssertEqual(MessageRenderingPolicy.inlineText("short answer"), "short answer")
    }

    func testMessageContentSegmentsExposeCodeBlocksForOneTapCopyAndPartialSelection() {
        let segments = MessageContentSegment.parse("Before\n```swift\nlet answer = 42\n```\nAfter")
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0], MessageContentSegment(id: 0, text: "Before\n", isCode: false, language: nil))
        XCTAssertEqual(segments[1], MessageContentSegment(id: 1, text: "let answer = 42", isCode: true, language: "swift"))
        XCTAssertEqual(segments[2], MessageContentSegment(id: 2, text: "\nAfter", isCode: false, language: nil))
    }

    func testRenderCacheReusesUnchangedContentAndInvalidatesStreamingAndTools() {
        let cache = MessageRenderCache()
        var message = ChatMessage(id: "same", sessionId: "long-chat", sequence: 1, role: .assistant, kind: .text,
                                  text: String(repeating: "日志 abc\n", count: 20_000), toolName: nil, toolStatus: nil, detail: nil, createdAt: Date())
        let first = cache.content(for: message)
        XCTAssertTrue(cache.content(for: message) === first)
        XCTAssertEqual(first.displayText, message.text)
        XCTAssertLessThan(first.segments.map(\.text).joined().count, 2_200)
        message.text += "final suffix"
        let updated = cache.content(for: message)
        XCTAssertFalse(updated === first)
        XCTAssertTrue(updated.displayText.hasSuffix("final suffix"))
        message.detail = String(repeating: "large tool output\n", count: 10_000)
        let tool = cache.content(for: message)
        XCTAssertFalse(tool === updated)
        XCTAssertLessThan(tool.inlineDetail!.count, 2_200)
        XCTAssertEqual(tool.sourceDetail, message.detail)
    }

    func testLongTextMatrixPreservesFullContentWithBoundedPreviews() {
        for bytes in [512, 10 * 1024, 30 * 1024, 50 * 1024, 100 * 1024, 151 * 1024] {
            let text = String(repeating: "x", count: bytes)
            let inline = MessageRenderingPolicy.inlineText(text)
            if bytes > MessageRenderingPolicy.inlineByteLimit {
                XCTAssertLessThan(inline.utf8.count, 2_300)
            } else {
                XCTAssertEqual(inline, text)
            }
        }
    }

    func testManyEditBlocksKeepFenceStateAcrossMatches() {
        let unit = "\n\nEdit\n\noutside\n```text\n\nEdit\n\ninside\n```"
        let segments = MessageContentSegment.parse(String(repeating: unit, count: 100))
        XCTAssertEqual(segments.filter(\.isEditBlock).count, 100)
        XCTAssertTrue(segments.filter(\.isEditBlock).allSatisfy { $0.text.contains("inside") })
    }

    func testLongTextPreparationBenchmarkMatrix() {
        // Preparation-only measurements on the test host, never device FPS.
        for bytes in [512, 10 * 1024, 30 * 1024, 50 * 1024, 100 * 1024, 151 * 1024] {
            let message = ChatMessage(id: "bench", sessionId: "mock", sequence: 1, role: .assistant, kind: .text,
                                      text: String(repeating: "x", count: bytes), toolName: nil, toolStatus: nil, detail: nil, createdAt: Date())
            var consumed = 0
            let before = Date()
            for _ in 0..<100 {
                let text = message.displayText
                let preview = text.utf8.count > 12 * 1024 ? String(text.prefix(8_000)) : text
                consumed += MessageContentSegment.parse(preview).count
            }
            let uncachedMs = Date().timeIntervalSince(before) * 1_000
            let cache = MessageRenderCache()
            let cold = Date()
            let prepared = cache.content(for: message)
            let coldMs = Date().timeIntervalSince(cold) * 1_000
            let warm = Date()
            for _ in 0..<100 { consumed += cache.content(for: message).segments.count }
            let warmMs = Date().timeIntervalSince(warm) * 1_000
            XCTAssertGreaterThan(consumed, 0)
            XCTAssertEqual(prepared.displayText, message.text)
            print("RENDER_PREP bytes=\(bytes) uncached100Ms=\(uncachedMs) coldMs=\(coldMs) cached100Ms=\(warmMs)")
        }
    }

    func testFlattenedWritingEditBlockBecomesOneCopyableSegment() {
        let text = """
        下面是下一窗口的精确续跑提示词。

        Edit

        @DevSpace

        请实际接管并继续执行项目：

        D:\\wendangcodex\\boss-helper-low-risk

        这是当前尚未完成的同一 BOSS Production Batch。
        """
        let segments = MessageContentSegment.parse(text)

        XCTAssertEqual(segments.count, 2)
        XCTAssertFalse(segments[0].isEditBlock)
        XCTAssertEqual(segments[0].text.trimmingCharacters(in: .whitespacesAndNewlines), "下面是下一窗口的精确续跑提示词。")
        XCTAssertTrue(segments[1].isEditBlock)
        XCTAssertEqual(
            segments[1].text,
            "@DevSpace\n\n请实际接管并继续执行项目：\n\nD:\\wendangcodex\\boss-helper-low-risk\n\n这是当前尚未完成的同一 BOSS Production Batch。"
        )
    }

    func testFlattenedWritingEditBlockWithoutBlankLineAfterLabelIsCopyable() {
        let text = """
        下面是续跑提示词。

        Edit
        @DevSpace

        请继续当前项目，不要重新开始。
        """
        let segments = MessageContentSegment.parse(text)

        XCTAssertEqual(segments.count, 2)
        XCTAssertFalse(segments[0].isEditBlock)
        XCTAssertTrue(segments[1].isEditBlock)
        XCTAssertEqual(segments[1].text, "@DevSpace\n\n请继续当前项目，不要重新开始。")
    }

    func testFlattenedContinuationPromptWithoutEditLabelBecomesCopyableBlock() {
        let text = """
        下面是下一窗口的提示词，请直接复制。

        请继续实际接管：
        D:\\wendangcodex\\RemoteAI-Mobile

        这不是新任务，不要重新诊断。必须以当前真实磁盘、Git 和真机状态为唯一事实源继续。
        请继续完成 Codex 审计、测试和交付。
        """
        let segments = MessageContentSegment.parse(text)

        XCTAssertEqual(segments.count, 1)
        XCTAssertTrue(segments[0].isEditBlock)
        XCTAssertTrue(segments[0].text.hasPrefix("请继续实际接管："))
        XCTAssertTrue(segments[0].text.contains("RemoteAI-Mobile"))
    }

    func testOrdinaryLongAnswerWithoutEditLabelIsNotMisclassified() {
        let text = String(repeating: "这是普通说明文字，不包含接管指令或 Codex 续跑要求。", count: 80)
        let segments = MessageContentSegment.parse(text)

        XCTAssertFalse(segments.contains(where: \.isEditBlock))
    }

    func testEditWordInsideCodeFenceDoesNotBecomeWritingBlock() {
        let text = "Before\n```text\nEdit\n\nnot a writing block\n```\nAfter"
        let segments = MessageContentSegment.parse(text)

        XCTAssertFalse(segments.contains(where: \.isEditBlock))
        XCTAssertTrue(segments.contains(where: { $0.isCode && $0.text.contains("Edit") }))
    }

    func testToolCardCopyTextCopiesWholeVisibleEditCardInsteadOfOnlyDetail() {
        let message = ChatMessage(
            id: "tool-edit-1",
            sessionId: "devspace-session",
            sequence: 42,
            role: .tool,
            kind: .toolEvent,
            text: "",
            toolName: " Edit ",
            toolStatus: "Completed",
            detail: "RemoteAIMobile/Views.swift\nChanged 4 lines",
            createdAt: Date(timeIntervalSince1970: 1)
        )

        XCTAssertEqual(
            message.toolCardCopyText,
            "Edit\nCompleted\nRemoteAIMobile/Views.swift\nChanged 4 lines"
        )
    }

    @MainActor
    func testCachedFinalClearsStaleConversationErrorBeforeRemoteRefreshCompletes() async throws {
        let mock = MockTransport(historyCount: 0)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()
        store.sessions = [SessionDescriptor(id: "photo-upload", instanceId: "photo", title: "Cached Final", state: .error, updatedAt: now)]
        store.errors["photo-upload"] = "stale transient refresh error"
        let user = ChatMessage(id: "cached-user", sessionId: "photo-upload", sequence: 1, role: .user, kind: .text, text: "hello", toolName: nil, toolStatus: nil, detail: nil, createdAt: now.addingTimeInterval(-2))
        let assistant = ChatMessage(id: "cached-assistant", sessionId: "photo-upload", sequence: 2, role: .assistant, kind: .text, text: "done", toolName: nil, toolStatus: nil, detail: nil, createdAt: now.addingTimeInterval(-1))
        try await cache.upsertMessages([user, assistant])

        await store.loadSession("photo-upload")

        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)
        XCTAssertNil(store.errors["photo-upload"])
        XCTAssertEqual(store.messagesBySession["photo-upload"]?.map(\.id), ["cached-user", "cached-assistant"])
        await store.suspend()
    }

    @MainActor
    func testUnseenProjectExplainsOfflineStateAndLoadsAfterReconnect() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-photo", count: 1)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await store.refreshWebProjects()

        let cachedBefore: [WebConversationDescriptor]? = try await cache.get([WebConversationDescriptor].self, key: "web.project.g-p-photo.conversations")
        XCTAssertNil(cachedBefore, "The regression requires a Project the phone has never loaded before")

        await store.suspend()
        await store.loadProjectConversations(projectAlias: "g-p-photo")
        XCTAssertTrue(store.projectConversationsByAlias["g-p-photo", default: []].isEmpty)
        XCTAssertEqual(store.errors["web.project.g-p-photo"], "PC Offline — connect to Windows to load this Project's conversations.")

        await store.resumeFromForeground()
        XCTAssertEqual(store.machine.state, .online)
        await store.loadProjectConversations(projectAlias: "g-p-photo")
        XCTAssertEqual(store.projectConversationsByAlias["g-p-photo"]?.count, 1)
        XCTAssertNil(store.errors["web.project.g-p-photo"])
        let cachedAfter: [WebConversationDescriptor]? = try await cache.get([WebConversationDescriptor].self, key: "web.project.g-p-photo.conversations")
        XCTAssertEqual(cachedAfter?.count, 1, "The first authoritative live load should become the phone's last-known-good Project cache")
        await store.suspend()
    }

    func testTransportErrorDiagnosticFieldsExposeCauseWithoutRemoteMessageText() {
        XCTAssertEqual(TransportError.timeout.diagnosticFields, ["transportKind": "timeout"])
        XCTAssertEqual(TransportError.badResponse(503).diagnosticFields, ["transportKind": "badResponse", "httpStatus": "503"])
        let remote = TransportError.remote("BROWSER_BINDING_MISSING", "sensitive provider text").diagnosticFields
        XCTAssertEqual(remote["transportKind"], "remote")
        XCTAssertEqual(remote["remoteCode"], "BROWSER_BINDING_MISSING")
        XCTAssertFalse(remote.values.contains("sensitive provider text"))
    }

    func testProjectCatalogDigestsSeparateMembershipFromOrdering() {
        let first = DiagnosticsLog.catalogDigests(["webconv-b", "webconv-a", "webconv-c"])
        let reordered = DiagnosticsLog.catalogDigests(["webconv-a", "webconv-b", "webconv-c"])
        XCTAssertEqual(first.identity, reordered.identity, "Membership digest must ignore row ordering")
        XCTAssertNotEqual(first.order, reordered.order, "Order digest must detect a changed visible/provider order")
        XCTAssertEqual(first.identity.count, 64)
        XCTAssertEqual(first.order.count, 64)
    }

    @MainActor
    func testDiagnosticsLogFiltersSensitiveFieldsAndKeepsSafeOperationalMetadata() throws {
        let log = DiagnosticsLog.shared
        log.clear()
        log.record("send_failed", fields: [
            "project": "g-p-safe",
            "messageText": "TOP_SECRET_MESSAGE",
            "accessToken": "TOP_SECRET_TOKEN",
            "errorType": "TransportError"
        ], level: "ERROR")
        XCTAssertTrue(log.text.contains("send_failed"))
        XCTAssertTrue(log.text.contains("project=g-p-safe"))
        XCTAssertTrue(log.text.contains("errorType=TransportError"))
        XCTAssertFalse(log.text.contains("TOP_SECRET_MESSAGE"))
        XCTAssertFalse(log.text.contains("TOP_SECRET_TOKEN"))
        log.clear()
    }

    @MainActor
    func testDiagnosticsBundleIsZipAndDoubleRedactsStructuredAgentSnapshot() throws {
        let log = DiagnosticsLog.shared
        log.clear()
        log.record("projects_refresh_ok", fields: ["count": "96", "durationMs": "2700"])
        log.record("send_failed", fields: ["transportKind": "timeout", "durationMs": "31000"], level: "ERROR")
        let agentSnapshot: JSONValue = .object([
            "schemaVersion": .number(1),
            "authorization": .string("Bearer TOP_SECRET_AUTH_VALUE"),
            "relay": .object(["online": .bool(true)]),
            "logTail": .array([.object(["event": .string("relay_status"), "secret": .string("TOP_SECRET_AGENT_VALUE")])])
        ])
        let url = try log.exportDiagnosticBundle(agentSnapshot: agentSnapshot, state: ["machineState": "Online"])
        let archive = try Data(contentsOf: url)
        XCTAssertGreaterThan(archive.count, 22)
        XCTAssertEqual(Array(archive.prefix(4)), [0x50, 0x4b, 0x03, 0x04])
        let raw = String(decoding: archive, as: UTF8.self)
        XCTAssertTrue(raw.contains("diagnostics/performance-summary.json"))
        XCTAssertTrue(raw.contains("diagnostics/bug-capsules.json"))
        XCTAssertTrue(raw.contains("windows/agent-snapshot.json"))
        XCTAssertTrue(raw.contains("<redacted>"))
        XCTAssertFalse(raw.contains("TOP_SECRET_AUTH_VALUE"))
        XCTAssertFalse(raw.contains("TOP_SECRET_AGENT_VALUE"))
        try? FileManager.default.removeItem(at: url)
        log.clear()
    }

    func testGetDiagnosticsIsAValidatedReadOnlyProtocolAction() throws {
        let command = RemoteCommand.make(machineId: "machine-1", runtimeId: "runtime.web", instanceId: "agent", action: "getDiagnostics")
        XCTAssertNoThrow(try ProtocolSecurity.validate(command, expectedMachineId: "machine-1"))
    }

    @MainActor
    func testFreshPhoneBootstrapsFromWindowsLastKnownGoodWithoutPromotingItToAuthoritativeCache() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.setScenario(.staleWebCatalog)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        XCTAssertTrue(store.webProjects.isEmpty)
        await store.refreshWebProjects()
        XCTAssertEqual(store.webProjects.map(\.projectAlias), ["g-p-remoteai", "g-p-photo"])
        XCTAssertEqual(store.webProjectsSnapshotState, .staleCache)
        XCTAssertTrue(store.hasLoadedWebProjects)
        let cachedProjects: [WebProjectDescriptor]? = try await cache.get([WebProjectDescriptor].self, key: "web.projects")
        XCTAssertNil(cachedProjects, "Remote stale bootstrap must not become the phone's authoritative cache")

        await store.loadProjectConversations(projectAlias: "g-p-remoteai")
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"])
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .staleCache)
        let cachedConversations: [WebConversationDescriptor]? = try await cache.get([WebConversationDescriptor].self, key: "web.project.g-p-remoteai.conversations")
        XCTAssertNil(cachedConversations, "Remote stale conversation bootstrap must stay non-authoritative")
        await store.suspend()
    }

    @MainActor
    func testUnclassifiedWebCatalogFailsClosedAndKeepsLastKnownGoodState() async throws {
        let mock = MockTransport(historyCount: 1)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await store.refreshWebProjects()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai")
        let verifiedProjects = store.webProjects
        let verifiedConversations = store.projectConversationsByAlias["g-p-remoteai"] ?? []

        await mock.setScenario(.unclassifiedWebCatalog)
        await store.refreshWebProjects()
        await store.loadProjectConversations(projectAlias: "g-p-remoteai")

        XCTAssertEqual(store.webProjects, verifiedProjects, "Missing freshness metadata must never be treated as authoritative")
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"], verifiedConversations)
        XCTAssertEqual(store.webProjectsSnapshotState, .providerUnavailable)
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .providerUnavailable)
        let cachedProjects: [WebProjectDescriptor]? = try await cache.get([WebProjectDescriptor].self, key: "web.projects")
        let cachedConversations: [WebConversationDescriptor]? = try await cache.get([WebConversationDescriptor].self, key: "web.project.g-p-remoteai.conversations")
        XCTAssertEqual(cachedProjects, verifiedProjects)
        XCTAssertEqual(cachedConversations, verifiedConversations)
        await store.suspend()
    }

    @MainActor
    func testRefreshStartedDuringCreateCannotOverwriteCommittedProjectOrConversation() async throws {
        let mock = MockTransport(historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.refreshWebProjects()

        await mock.setRequestDelay(action: "createProject", nanoseconds: 220_000_000)
        await mock.setResponseDelay(action: "listProjects", nanoseconds: 320_000_000)
        let createProjectTask = Task { await store.createWebProject(name: "Create Wins") }
        for _ in 0..<100 {
            if await mock.actionAttemptCount("createProject") > 0 { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let refreshProjectTask = Task { await store.refreshWebProjects() }
        let createdProjectResult = await createProjectTask.value
        let createdProject = try XCTUnwrap(createdProjectResult)
        await refreshProjectTask.value
        XCTAssertEqual(store.webProjects.filter { $0.projectAlias == createdProject.projectAlias }.count, 1)
        XCTAssertEqual(store.webProjects.first?.projectAlias, createdProject.projectAlias, "A refresh launched during create must be invalidated by the create commit epoch")

        await mock.setRequestDelay(action: "createProject", nanoseconds: 0)
        await mock.setResponseDelay(action: "listProjects", nanoseconds: 0)
        await store.loadProjectConversations(projectAlias: "g-p-remoteai")
        let baselineCreateAttempts = await mock.actionAttemptCount("createConversation")
        await mock.setRequestDelay(action: "createConversation", nanoseconds: 220_000_000)
        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 320_000_000)
        let createConversationTask = Task { await store.createWebConversation(projectAlias: "g-p-remoteai") }
        for _ in 0..<100 {
            if await mock.actionAttemptCount("createConversation") > baselineCreateAttempts { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let refreshConversationTask = Task { await store.loadProjectConversations(projectAlias: "g-p-remoteai") }
        let createdConversationResult = await createConversationTask.value
        let createdConversation = try XCTUnwrap(createdConversationResult)
        await refreshConversationTask.value
        let visibleRows = store.displayedProjectConversations(projectAlias: "g-p-remoteai")
        XCTAssertEqual(visibleRows.filter { $0.id == createdConversation.id }.count, 1)
        XCTAssertEqual(visibleRows.first?.id, createdConversation.id, "A refresh launched during create must not hide the committed conversation from the activity head")
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.map(\.conversationAlias), ["mock-1"], "The provider backing must remain authoritative until the new Chat is observed in a complete sidebar snapshot")
        await store.suspend()
    }

    @MainActor
    func testConversationPaginationRejectsSnapshotChange() async throws {
        let mock = MockTransport(historyCount: 1)
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 65)
        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 120_000_000)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        let firstRefresh = Task { @MainActor in
            await store.loadProjectConversations(projectAlias: "g-p-remoteai")
        }
        for _ in 0..<100 {
            if await mock.actionAttemptCount("listProjectConversations") >= 1 { break }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        // The first page was already formed from the 65-row snapshot. Change the
        // backing list before page 2 so its snapshot id cannot be mixed into page 1.
        await mock.seedProjectConversations(alias: "g-p-remoteai", count: 66)
        await firstRefresh.value

        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.count, 50, "A page from a different server snapshot must not be merged")
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .partialDOM)
        XCTAssertEqual(store.projectHasMoreByAlias["g-p-remoteai"], true)

        await mock.setResponseDelay(action: "listProjectConversations", nanoseconds: 0)
        await store.loadProjectConversations(projectAlias: "g-p-remoteai")
        XCTAssertEqual(store.projectConversationsByAlias["g-p-remoteai"]?.count, 66)
        XCTAssertEqual(store.projectConversationSnapshotStateByAlias["g-p-remoteai"], .authoritativeLiveDOM)
        XCTAssertNil(store.errors["web.project.g-p-remoteai"])
        await store.suspend()
    }

    @MainActor
    func testUnknownCreateProjectDeliveryReconnectsAndReusesCommandWithoutDuplicatingServerProject() async throws {
        let mock = MockTransport(scenario: .disconnectAfterCreateProject, historyCount: 1)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        let createdResult = await store.createWebProject(name: "Idempotent Project")
        let created = try XCTUnwrap(createdResult)
        let finalCount = await mock.projectCount()
        let createAttempts = await mock.actionAttemptCount("createProject")
        XCTAssertEqual(finalCount, 3, "Reconnect retry must replay the same command instead of creating a second Project")
        XCTAssertEqual(createAttempts, 2, "The recoverable disconnect should trigger exactly one same-command reconnect retry")
        XCTAssertEqual(store.webProjects.filter { $0.projectAlias == created.projectAlias }.count, 1)
        XCTAssertEqual(store.machine.state, .online)
        XCTAssertNil(store.errors["web.projects"])
        await store.suspend()
    }

    @MainActor
    func testAttachmentChunkDisconnectReplaysSameUploadWithoutDuplicatingBytes() async throws {
        let mock = MockTransport(scenario: .disconnectAfterAttachmentChunk, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        let operationId = UUID()
        let payload = Data((0..<220_000).map { UInt8($0 % 251) })
        let attachment = PendingAttachment(name: "large.bin", contentType: "application/octet-stream", data: payload)

        let first = await store.send(text: "chunk-recovery", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", attachments: [attachment], commandId: operationId)
        XCTAssertFalse(first)
        XCTAssertEqual(store.commandStates[operationId], .unknown)
        let interruptedFinishedCount = await mock.finishedAttachmentCount()
        XCTAssertEqual(interruptedFinishedCount, 0, "Interrupted upload must not be finalized early")

        await mock.setScenario(.normal)
        try await mock.connect()
        let second = await store.send(text: "chunk-recovery", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", attachments: [attachment], commandId: operationId)
        XCTAssertTrue(second)
        let finishedCount = await mock.finishedAttachmentCount()
        let finishedPayloads = await mock.finishedAttachmentPayloads()
        let serverUserCount = await mock.userMessageCount(sessionId: "photo-upload", text: "chunk-recovery")
        XCTAssertEqual(finishedCount, 1)
        XCTAssertEqual(finishedPayloads, [payload], "Chunk replay must converge to exactly the original bytes once")
        XCTAssertEqual(serverUserCount, 1)
        await store.suspend()
    }

    @MainActor
    func testCLIAttachmentChunkDisconnectReplaysTheUploadInsteadOfDroppingTheImage() async throws {
        let mock = MockTransport(scenario: .disconnectAfterAttachmentChunk, historyCount: 0)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let operationId = UUID()
        let payload = Data((0..<220_000).map { UInt8($0 % 251) })
        let attachment = PendingAttachment(name: "drawing.png", contentType: "image/png", data: payload)

        let first = await store.send(text: "Please review this drawing", runtimeId: "runtime.codex", instanceId: "codex.1", sessionId: "photo-upload", attachments: [attachment], commandId: operationId)
        XCTAssertFalse(first)
        XCTAssertEqual(store.commandStates[operationId], .unknown)
        let interruptedCommand: RemoteCommand? = try await cache.get(RemoteCommand.self, key: "pending.command.\(store.machine.id).\(operationId.uuidString.lowercased())")
        XCTAssertNil(interruptedCommand, "An interrupted chunk upload has not persisted the final send command")

        await mock.setScenario(.normal)
        try await mock.connect()
        let second = await store.send(text: "Please review this drawing", runtimeId: "runtime.codex", instanceId: "codex.1", sessionId: "photo-upload", attachments: [attachment], commandId: operationId)
        XCTAssertTrue(second)
        XCTAssertEqual(store.commandStates[operationId], .completed)
        let finishedCount = await mock.finishedAttachmentCount()
        let finishedPayloads = await mock.finishedAttachmentPayloads()
        let userMessageCount = await mock.userMessageCount(sessionId: "photo-upload", text: "Please review this drawing")
        XCTAssertEqual(finishedCount, 1)
        XCTAssertEqual(finishedPayloads, [payload], "The same command ID must recover the exact uploaded drawing bytes")
        XCTAssertEqual(userMessageCount, 1)
        await store.suspend()
    }

    @MainActor
    func testCLIAllowsAttachmentOnlySendAndRecordsItsPendingItem() async throws {
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        let commandId = UUID()
        let attachment = PendingAttachment(name: "drawing.png", contentType: "image/png", data: Data("fixture image".utf8))

        let sent = await store.send(text: "", runtimeId: "runtime.codex", instanceId: "codex.1", sessionId: "photo-upload", attachments: [attachment], commandId: commandId)

        XCTAssertTrue(sent)
        XCTAssertEqual(store.commandStates[commandId], .completed)
        XCTAssertEqual(store.cliSendRecords["photo-upload"]?.first(where: { $0.id == commandId })?.text, "附件（1 个）")
        let finishedCount = await mock.finishedAttachmentCount()
        XCTAssertEqual(finishedCount, 1)
        await store.suspend()
    }

    @MainActor
    func testTransportDisconnectAutoReconnectsAndReplaysExactCommandWithoutDuplicateSideEffect() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .disconnectImmediatelyAfterSend, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let commandId = UUID()
        let attachment = PendingAttachment(name: "proof.txt", contentType: "text/plain", data: Data("payload".utf8))

        let sent = await store.send(text: "unknown-with-attachment", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", attachments: [attachment], commandId: commandId)

        XCTAssertTrue(sent, "A 1006-style disconnect after send should reconnect immediately and replay the exact idempotent command")
        XCTAssertEqual(store.commandStates[commandId], .completed)
        let sendAttempts = await mock.actionAttemptCount("sendMessage")
        let finalServerUserCount = await mock.userMessageCount(sessionId: "photo-upload", text: "unknown-with-attachment")
        XCTAssertEqual(sendAttempts, 2, "One initial attempt plus one automatic idempotent replay is expected")
        XCTAssertEqual(finalServerUserCount, 1, "Automatic replay must not create a second server user message")
        let connectedAfterRecovery = await mock.isConnected
        XCTAssertTrue(connectedAfterRecovery, "The send recovery path should leave the transport connected")
        let pendingAfter: RemoteCommand? = try await cache.get(RemoteCommand.self, key: "pending.command.my-pc.\(commandId.uuidString.lowercased())")
        XCTAssertNil(pendingAfter)
        await store.suspend()
    }

    @MainActor
    func testAlreadyExecutedIsRecoveredAsSameCommandInsteadOfRollingBackComposer() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .alreadyExecutedThenSuccess, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let commandId = UUID()

        let sent = await store.send(text: "running-replay", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", commandId: commandId)

        XCTAssertTrue(sent, "ALREADY_EXECUTED is a transient idempotent state and must be resolved with the same command ID")
        XCTAssertEqual(store.commandStates[commandId], .completed)
        let sendAttempts = await mock.actionAttemptCount("sendMessage")
        let deliveredUserMessages = await mock.userMessageCount(sessionId: "photo-upload", text: "running-replay")
        XCTAssertEqual(sendAttempts, 2)
        XCTAssertEqual(deliveredUserMessages, 1)
        let pending: RemoteCommand? = try await cache.get(RemoteCommand.self, key: "pending.command.my-pc.\(commandId.uuidString.lowercased())")
        XCTAssertNil(pending)
        let draft = await store.draft(sessionId: "photo-upload")
        XCTAssertEqual(draft, "")
        await store.suspend()
    }

    @MainActor
    func testRestartReconcilesUnknownDeliveryFromAuthoritativeServerState() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite3")
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = try SQLiteStore(url: url)
        let mock = MockTransport(scenario: .webSendDeliveryUnknown, historyCount: 0)
        let firstStore = WorkspaceStore(transport: mock, cache: cache)
        await firstStore.start()
        let commandId = UUID()
        let firstSent = await firstStore.send(text: "restart-unknown", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", commandId: commandId)
        XCTAssertFalse(firstSent)
        XCTAssertEqual(firstStore.commandStates[commandId], .unknown)
        await firstStore.suspend()

        await mock.appendHistoryMessage(ServerMessage(messageId: "provider-after-restart", sessionId: "photo-upload", role: "user", content: "restart-unknown", externalId: nil, createdAt: Date()))
        await mock.setScenario(.normal)
        let restored = WorkspaceStore(transport: mock, cache: cache)
        await restored.start()
        let web = try XCTUnwrap(restored.runtimes.first(where: { $0.id == "runtime.web" }))
        await restored.refreshRuntime(web)
        let photo = try XCTUnwrap(restored.instances.first(where: { $0.id == "photo" }))
        await restored.refreshSessions(runtime: web, instance: photo)
        await restored.loadSession("photo-upload")

        XCTAssertEqual(restored.commandStates[commandId], .completed, "Remote history should resolve unknown delivery after restart")
        let restartServerUserCount = await mock.userMessageCount(sessionId: "photo-upload", text: "restart-unknown")
        XCTAssertEqual(restartServerUserCount, 1)
        XCTAssertEqual(restored.messagesBySession["photo-upload", default: []].filter { $0.role == .user && $0.text == "restart-unknown" }.count, 1)
        let pending: RemoteCommand? = try await cache.get(RemoteCommand.self, key: "pending.command.my-pc.\(commandId.uuidString.lowercased())")
        XCTAssertNil(pending)
        await restored.suspend()
    }

    @MainActor
    func testDefiniteSendFailureRemovesOptimisticAndPendingState() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await mock.setScenario(.commandFailure)
        let commandId = UUID()
        let sent = await store.send(text: "definite-failure", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", commandId: commandId)
        XCTAssertFalse(sent)
        XCTAssertEqual(store.commandStates[commandId], .failed)
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains { $0.id.caseInsensitiveCompare(commandId.uuidString) == .orderedSame })
        let pending: RemoteCommand? = try await cache.get(RemoteCommand.self, key: "pending.command.my-pc.\(commandId.uuidString.lowercased())")
        XCTAssertNil(pending)
        let failedServerUserCount = await mock.userMessageCount(sessionId: "photo-upload", text: "definite-failure")
        XCTAssertEqual(failedServerUserCount, 0, "HTTP/transport failure must not be mistaken for a committed server message")
        let definiteFailureDraft = await store.draft(sessionId: "photo-upload")
        XCTAssertEqual(definiteFailureDraft, "definite-failure", "A definitely rejected send must preserve the user's text for re-send")
        await store.suspend()
    }

    @MainActor
    func testWebSendNotAcceptedRollsBackOptimisticStateAndPreservesDraft() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .webSendNotAccepted, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let commandId = UUID()

        let sent = await store.send(text: "not-accepted", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", commandId: commandId)

        XCTAssertFalse(sent)
        XCTAssertEqual(store.commandStates[commandId], .failed)
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains { $0.id.caseInsensitiveCompare(commandId.uuidString) == .orderedSame })
        let notAcceptedDraft = await store.draft(sessionId: "photo-upload")
        XCTAssertEqual(notAcceptedDraft, "not-accepted")
        let pending: RemoteCommand? = try await cache.get(RemoteCommand.self, key: "pending.command.my-pc.\(commandId.uuidString.lowercased())")
        XCTAssertNil(pending)
        let notAcceptedServerCount = await mock.userMessageCount(sessionId: "photo-upload", text: "not-accepted")
        XCTAssertEqual(notAcceptedServerCount, 0)
        await store.suspend()
    }

    @MainActor
    func testWebSendDeliveryUnknownKeepsExactRetryStateWithoutBlindResend() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .webSendDeliveryUnknown, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let commandId = UUID()

        let sent = await store.send(text: "delivery-unknown", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", commandId: commandId)

        XCTAssertFalse(sent)
        XCTAssertEqual(store.commandStates[commandId], .unknown)
        XCTAssertTrue(store.messagesBySession["photo-upload", default: []].contains { $0.id.caseInsensitiveCompare(commandId.uuidString) == .orderedSame })
        let pending: RemoteCommand? = try await cache.get(RemoteCommand.self, key: "pending.command.my-pc.\(commandId.uuidString.lowercased())")
        XCTAssertEqual(pending?.commandId, commandId)
        let unknownSendAttempts = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(unknownSendAttempts, 1, "Unknown delivery must not trigger an automatic second send")
        await store.suspend()
    }

    @MainActor
    func testUnknownDeliveryNeverClaimsPreviousIdenticalPromptAsNewSend() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .webSendDeliveryUnknown, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        // The previous 1 was sent on the desktop well before the new command.
        // The new command never reaches the provider, and history only shows 1.
        await mock.appendHistoryMessage(ServerMessage(
            messageId: "earlier-provider-turn", sessionId: "photo-upload",
            role: "user", content: "1", externalId: nil,
            createdAt: Date().addingTimeInterval(-45)
        ))
        let commandId = UUID()
        let sent = await store.send(text: "1", runtimeId: "runtime.web",
                                    instanceId: "photo", sessionId: "photo-upload",
                                    commandId: commandId)

        XCTAssertFalse(sent, "The old identical provider turn must not confirm a later unknown Send")
        XCTAssertEqual(store.commandStates[commandId], .unknown)
        XCTAssertTrue(store.messagesBySession["photo-upload", default: []].contains {
            $0.id.caseInsensitiveCompare(commandId.uuidString) == .orderedSame
        }, "The newer optimistic user bubble must not be erased by an older duplicate prompt")
        let pending: RemoteCommand? = try await cache.get(
            RemoteCommand.self, key: "pending.command.my-pc.\(commandId.uuidString.lowercased())"
        )
        XCTAssertEqual(pending?.commandId, commandId)
        let sends = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(sends, 1)
        await store.suspend()
    }

    @MainActor
    func testWebSendDeliveryUnknownAutoReconcilesCommittedProviderTurnWithoutSecondSend() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .webSendDeliveryUnknownAfterCommit, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let commandId = UUID()

        let sent = await store.send(text: "delivery-committed", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", commandId: commandId)

        XCTAssertTrue(sent, "A provider user turn found by read-only reconciliation should resolve unknown delivery")
        XCTAssertEqual(store.commandStates[commandId], .completed)
        let sendAttempts = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(sendAttempts, 1, "Reconciliation must never issue a second send side effect")
        let serverUserCount = await mock.userMessageCount(sessionId: "photo-upload", text: "delivery-committed")
        XCTAssertEqual(serverUserCount, 1)
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.role == .user && $0.text == "delivery-committed" }.count, 1)
        XCTAssertEqual(store.liveRunStatusBySession["photo-upload"], "已确认发送，等待 ChatGPT 响应…")
        let pending: RemoteCommand? = try await cache.get(RemoteCommand.self, key: "pending.command.my-pc.\(commandId.uuidString.lowercased())")
        XCTAssertNil(pending)
        await store.suspend()
    }

    @MainActor
    func testLegacyChromeListenerClosedReconcilesCommittedSendWithoutDuplicate() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .webSendLegacyChromeChannelClosedAfterCommit, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let commandId = UUID()

        let sent = await store.send(
            text: "legacy-listener-channel-closed", runtimeId: "runtime.web",
            instanceId: "photo", sessionId: "photo-upload", commandId: commandId
        )

        XCTAssertTrue(sent, "Old Agent channel-closure errors must reconcile a committed provider turn")
        XCTAssertEqual(store.commandStates[commandId], .completed)
        let sendCount = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(sendCount, 1, "Never automatically resend a possibly committed provider turn")
        let providerCount = await mock.userMessageCount(sessionId: "photo-upload", text: "legacy-listener-channel-closed")
        XCTAssertEqual(providerCount, 1)
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.role == .user && $0.text == "legacy-listener-channel-closed" }.count, 1)
        await store.suspend()
    }

    @MainActor
    func testUnrelatedLegacySelectorErrorRemainsDefiniteFailure() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .webSendLegacyUnrelatedSelectorFailure, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let commandId = UUID()

        let sent = await store.send(
            text: "button-missing", runtimeId: "runtime.web",
            instanceId: "photo", sessionId: "photo-upload", commandId: commandId
        )

        XCTAssertFalse(sent)
        XCTAssertEqual(store.commandStates[commandId], .failed)
        let sendCount = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(sendCount, 1)
        let restoredDraft = await store.draft(sessionId: "photo-upload")
        XCTAssertEqual(restoredDraft, "button-missing")
        await store.suspend()
    }

    @MainActor
    func testConcurrentDistinctSendIDsDoNotDuplicateSameConversation() async throws {
        let mock = MockTransport(historyCount: 0)
        await mock.setRequestDelay(action: "sendMessage", nanoseconds: 350_000_000)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        let firstId = UUID()
        let secondId = UUID()
        let first = Task {
            await store.send(text: "single-tap-burst", runtimeId: "runtime.web", instanceId: "photo",
                             sessionId: "photo-upload", commandId: firstId)
        }
        for _ in 0..<50 {
            if await mock.actionAttemptCount("sendMessage") == 1 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let attemptsWhileSending = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(attemptsWhileSending, 1)
        let duplicate = await store.send(text: "single-tap-burst", runtimeId: "runtime.web",
                                         instanceId: "photo", sessionId: "photo-upload", commandId: secondId)
        let firstResult = await first.value
        let attemptsAfter = await mock.actionAttemptCount("sendMessage")
        let serverMessageCount = await mock.userMessageCount(sessionId: "photo-upload", text: "single-tap-burst")
        XCTAssertTrue(firstResult)
        XCTAssertFalse(duplicate)
        XCTAssertEqual(attemptsAfter, 1)
        XCTAssertEqual(serverMessageCount, 1)
        XCTAssertNil(store.commandStates[secondId])

        // Once the previous send settles, a deliberate new turn must remain possible.
        let followUp = await store.send(text: "next-turn", runtimeId: "runtime.web",
                                        instanceId: "photo", sessionId: "photo-upload", commandId: UUID())
        let followUpCount = await mock.userMessageCount(sessionId: "photo-upload", text: "next-turn")
        XCTAssertTrue(followUp)
        XCTAssertEqual(followUpCount, 1)
        await store.suspend()
    }

    @MainActor
    func testCanonicalUserEchoReplacesOptimisticSendAcrossObservedClockOffset() async throws {
        let mock = MockTransport(scenario: .deltaOnlySend, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()

        let user = ServerMessage(messageId: "provider-offset-user", sessionId: "photo-upload",
                                 role: "user", content: "provider-clock-offset",
                                 externalId: "canonical-echo", createdAt: Date().addingTimeInterval(-17))
        let payload = try XCTUnwrap(try JSONValue.encode(user).objectValue)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1, eventId: UUID(), sequence: 1201, machineId: "my-pc",
            runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload",
            type: "MESSAGE_ADDED", payload: payload, createdAt: Date()
        ), deliverLive: false)

        let sent = await store.send(text: "provider-clock-offset", runtimeId: "runtime.web",
                                    instanceId: "photo", sessionId: "photo-upload", commandId: UUID())
        XCTAssertTrue(sent)
        let visible = store.messagesBySession["photo-upload", default: []].filter {
            $0.role == .user && $0.text == "provider-clock-offset"
        }
        XCTAssertEqual(visible.count, 1)
        XCTAssertEqual(visible.first?.id, "provider-offset-user")
        await store.suspend()
    }

    @MainActor
    func testConfirmedSendImmediatelyRecoversDeltaAndDeduplicatesOptimisticUser() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .deltaOnlySend, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let commandId = UUID()
        let now = Date()
        let user = ServerMessage(messageId: commandId.uuidString, sessionId: "photo-upload", role: "user", content: "delta-confirmed", externalId: nil, createdAt: now)
        let assistant = ServerMessage(messageId: "delta-assistant-final", sessionId: "photo-upload", role: "assistant", content: "delta final", externalId: nil, createdAt: now.addingTimeInterval(0.1))
        let userPayload = try XCTUnwrap(try JSONValue.encode(user).objectValue)
        let assistantPayload = try XCTUnwrap(try JSONValue.encode(assistant).objectValue)
        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201, machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "MESSAGE_ADDED", payload: userPayload, createdAt: now), deliverLive: false)
        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1202, machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "MESSAGE_ADDED", payload: assistantPayload, createdAt: now.addingTimeInterval(0.1)), deliverLive: false)
        let deltaAttemptsBefore = await mock.actionAttemptCount("getChangesAfterCursor")

        let sent = await store.send(text: "delta-confirmed", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", commandId: commandId)

        XCTAssertTrue(sent)
        let deltaAttemptsAfter = await mock.actionAttemptCount("getChangesAfterCursor")
        XCTAssertGreaterThan(deltaAttemptsAfter, deltaAttemptsBefore, "A successful send must immediately reconcile the authoritative delta")
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.role == .user && $0.text == "delta-confirmed" }.count, 1)
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.id == "delta-assistant-final" }.count, 1)
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"])
        let pending: RemoteCommand? = try await cache.get(RemoteCommand.self, key: "pending.command.my-pc.\(commandId.uuidString.lowercased())")
        XCTAssertNil(pending)
        await store.suspend()
    }

    @MainActor
    func testWorkspaceStoreStopReturnsSuccessAndConvergesSessionIdle() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let webRuntime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(webRuntime)
        let photoInstance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))
        await store.refreshSessions(runtime: webRuntime, instance: photoInstance)
        let stopped = await store.stop(runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload")
        XCTAssertTrue(stopped)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)
        await store.suspend()
    }

    @MainActor
    func testUnconfirmedStopDoesNotPretendTheWebRunStopped() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .stopUnconfirmed, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await mock.setSessionStatus("photo-upload", status: "generating")
        let started = RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201,
            machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo",
            sessionId: "photo-upload", type: "GENERATION_STARTED", payload: [:], createdAt: Date())
        await mock.injectEvent(started, deliverLive: true)
        for _ in 0..<80 {
            if store.sessions.first(where: { $0.id == "photo-upload" })?.state == .busy { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        let stopped = await store.stop(runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload")
        XCTAssertFalse(stopped)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertTrue(store.errors["photo-upload"]?.contains("尚未确认停止") == true)
        XCTAssertFalse(store.stopRequestsPending.contains("photo-upload"))
        let stopAttempts = await mock.actionAttemptCount("stopGeneration")
        XCTAssertEqual(stopAttempts, 1)
        await store.suspend()
    }

    @MainActor
    func testPageAlreadyIdleWithoutAgentReconciliationDoesNotClearRunning() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .stopPageIdleButAgentUnconfirmed, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await mock.setSessionStatus("photo-upload", status: "generating")
        let started = RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201,
            machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo",
            sessionId: "photo-upload", type: "GENERATION_STARTED", payload: [:], createdAt: Date())
        await mock.injectEvent(started, deliverLive: true)
        for _ in 0..<80 {
            if store.liveRunStatusBySession["photo-upload"] != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"])
        let stopped = await store.stop(runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload")
        XCTAssertFalse(stopped, "A DOM idle ACK is not an Agent-confirmed terminal event")
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertTrue(store.errors["photo-upload"]?.contains("尚未确认停止") == true)
        await store.suspend()
    }

    @MainActor
    func testConfirmedStopRecoversMissingTerminalPushAndClearsRunningLabel() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(scenario: .stopConfirmedWithoutEvent, historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await mock.setSessionStatus("photo-upload", status: "generating")
        let started = RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201,
            machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo",
            sessionId: "photo-upload", type: "GENERATION_STARTED", payload: [:], createdAt: Date())
        await mock.injectEvent(started, deliverLive: true)
        for _ in 0..<80 {
            if store.liveRunStatusBySession["photo-upload"] != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"])
        let stopped = await store.stop(runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload")
        XCTAssertTrue(stopped)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertFalse(store.stopRequestsPending.contains("photo-upload"))
        await store.suspend()
    }

    @MainActor
    func testConcurrentStopRequestsShareOneIdempotentRemoteCommand() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        await mock.setRequestDelay(action: "stopGeneration", nanoseconds: 120_000_000)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        async let first = store.stop(runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload")
        try await Task.sleep(nanoseconds: 15_000_000)
        async let second = store.stop(runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload")
        let results = await (first, second)

        XCTAssertTrue(results.0)
        XCTAssertTrue(results.1, "A repeated Stop tap must join the in-flight idempotent Stop instead of reporting a false failure")
        let stopAttempts = await mock.actionAttemptCount("stopGeneration")
        XCTAssertEqual(stopAttempts, 1, "Concurrent Stop taps must produce exactly one remote Stop command")
        await store.suspend()
    }

    func testServerMessageAttachmentsMapIntoChatMessageAndLegacyDecodeRemainsCompatible() throws {
        let attachment = MessageAttachment(
            attachmentId: "webasset-a1b2c3d4-20",
            name: "diagnostics.zip",
            contentType: "application/zip",
            sizeBytes: 1234,
            previewURL: nil,
            downloadURL: "https://chatgpt.com/file/diagnostics.zip"
        )
        let server = ServerMessage(
            messageId: "attachment-message",
            sessionId: "photo-upload",
            role: "user",
            content: "see file",
            externalId: nil,
            attachments: [attachment],
            createdAt: Date()
        )
        XCTAssertEqual(server.chatMessage.attachments, [attachment])
        XCTAssertEqual(server.chatMessage.resolvedAttachments.first?.name, "diagnostics.zip")

        let legacyJSON = #"{"messageId":"legacy","sessionId":"photo-upload","role":"assistant","content":"old reply","externalId":null,"createdAt":"2026-09-05T00:00:00.000Z"}"#.data(using: .utf8)!
        let decoded = try JSONDecoder.remoteAI.decode(ServerMessage.self, from: legacyJSON)
        XCTAssertNil(decoded.attachments)
        XCTAssertEqual(decoded.chatMessage.resolvedAttachments, [])
    }

    func testLegacyAttachmentMarkerFallbackCreatesCardsAndStructuredMetadataDoesNotDuplicateMarker() {
        let legacy = ChatMessage(
            id: "legacy-attachments",
            sessionId: "photo-upload",
            sequence: nil,
            role: .user,
            kind: .text,
            text: "inspect this\n\n[Attachments: diagnostics.zip, photo.png]",
            toolName: nil,
            toolStatus: nil,
            detail: nil,
            createdAt: Date()
        )
        XCTAssertEqual(legacy.resolvedAttachments.map(\.name), ["diagnostics.zip", "photo.png"])
        XCTAssertEqual(legacy.displayText, "inspect this")
        XCTAssertFalse(legacy.resolvedAttachments[0].isImage)
        XCTAssertTrue(legacy.resolvedAttachments[1].isImage)

        let structured = MessageAttachment(attachmentId: "webasset-12345678-10", name: "photo.png", contentType: "image/png", sizeBytes: 512, previewURL: nil, downloadURL: nil)
        let modern = ChatMessage(
            id: "structured-attachments",
            sessionId: "photo-upload",
            sequence: nil,
            role: .assistant,
            kind: .text,
            text: "caption\n\n[Attachments: photo.png]",
            toolName: nil,
            toolStatus: nil,
            detail: nil,
            attachments: [structured],
            createdAt: Date()
        )
        XCTAssertEqual(modern.resolvedAttachments, [structured], "Structured metadata must win over legacy marker parsing")
        XCTAssertEqual(modern.displayText, "caption", "The legacy marker should be hidden once an attachment card is rendered")
    }

    func testLegacyCachedChatMessageWithoutAttachmentsFieldStillDecodes() throws {
        let json = #"{"id":"cached-old","sessionId":"photo-upload","sequence":42,"role":"assistant","kind":"text","text":"cached reply","toolName":null,"toolStatus":null,"detail":null,"createdAt":"2026-09-05T00:00:00.000Z"}"#.data(using: .utf8)!
        let decoded = try JSONDecoder.remoteAI.decode(ChatMessage.self, from: json)
        XCTAssertEqual(decoded.id, "cached-old")
        XCTAssertNil(decoded.attachments)
        XCTAssertEqual(decoded.resolvedAttachments, [])
    }

    func testMessageAttachmentImageMetadataRecognizesContentTypeAndExtension() {
        XCTAssertTrue(MessageAttachment(attachmentId: nil, name: "generated.bin", contentType: "image/webp", sizeBytes: nil, previewURL: nil, downloadURL: nil).isImage)
        XCTAssertTrue(MessageAttachment(attachmentId: nil, name: "photo.JPG", contentType: nil, sizeBytes: nil, previewURL: nil, downloadURL: nil).isImage)
        XCTAssertFalse(MessageAttachment(attachmentId: nil, name: "archive.zip", contentType: "application/zip", sizeBytes: nil, previewURL: nil, downloadURL: nil).isImage)
        XCTAssertFalse(MessageAttachment(attachmentId: nil, name: "RemoteAI.ipa", contentType: "application/octet-stream", sizeBytes: nil, previewURL: nil, downloadURL: nil).isImage)
        XCTAssertFalse(MessageAttachment(attachmentId: nil, name: "sample.apk", contentType: "application/vnd.android.package-archive", sizeBytes: nil, previewURL: nil, downloadURL: nil).isImage)
    }

    func testAttachmentPreviewDownwardDismissRequiresStrongVerticalIntent() {
        XCTAssertTrue(AttachmentPreviewPolicy.shouldDismiss(
            translation: CGSize(width: 8, height: 140),
            predictedEndTranslation: CGSize(width: 10, height: 210)
        ))
        XCTAssertFalse(AttachmentPreviewPolicy.shouldDismiss(
            translation: CGSize(width: 120, height: 125),
            predictedEndTranslation: CGSize(width: 150, height: 210)
        ), "Horizontal image panning must not accidentally dismiss the preview")
        XCTAssertFalse(AttachmentPreviewPolicy.shouldDismiss(
            translation: CGSize(width: 4, height: 70),
            predictedEndTranslation: CGSize(width: 6, height: 95)
        ), "Small image movements must not dismiss the preview")
    }

    func testPrivateMessageAttachmentDownloadUsesBoundedRelayChunks() async throws {
        let mock = MockTransport(historyCount: 0)
        try await mock.connect()
        let downloaded = try await mock.downloadMessageAttachment(
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            attachmentId: "webasset-feedface-10"
        )
        XCTAssertEqual(downloaded.attachmentId, "webasset-feedface-10")
        XCTAssertEqual(downloaded.name, "mock-image.png")
        XCTAssertEqual(downloaded.contentType, "image/png")
        XCTAssertEqual(downloaded.data, Data("mock message attachment".utf8))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("readMessageAttachmentChunk"))
    }

    func testMessageAttachmentTransferPolicySupportsLargeInboundFilesWithoutChangingOutboundLimit() {
        XCTAssertEqual(MessageAttachmentTransferPolicy.previewCacheBytes, 20 * 1024 * 1024)
        XCTAssertEqual(MessageAttachmentTransferPolicy.maxDownloadBytes, 128 * 1024 * 1024)
        XCTAssertEqual(MessageAttachmentTransferPolicy.maxDownloadChunks, 2048)
    }

    func testPrivateMessageAttachmentCanStreamDirectlyToFileForArchiveDownloads() async throws {
        let mock = MockTransport(historyCount: 0)
        try await mock.connect()
        let source = Data((0..<(512 * 1024 + 137)).map { UInt8($0 % 251) })
        let uploaded = try await mock.uploadAttachment(
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            attachment: PendingAttachment(name: "sample-release.apk", contentType: "application/vnd.android.package-archive", data: source)
        )
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteAI-File-Download-Test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let downloaded = try await mock.downloadMessageAttachmentFile(
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            attachmentId: uploaded.attachmentId,
            attachmentName: "sample-release.apk",
            destinationDirectory: directory
        )

        XCTAssertEqual(downloaded.name, "sample-release.apk")
        XCTAssertEqual(downloaded.contentType, "application/vnd.android.package-archive")
        XCTAssertEqual(downloaded.sizeBytes, source.count)
        XCTAssertEqual(try Data(contentsOf: downloaded.url), source)
        XCTAssertEqual(downloaded.url.lastPathComponent, "sample-release.apk")
    }

    func testLargePrivateMessageAttachmentDownloadsRemainingChunksConcurrentlyAndReassemblesInOrder() async throws {
        let mock = MockTransport(historyCount: 0)
        try await mock.connect()
        let source = Data((0..<(512 * 1024 + 137)).map { UInt8($0 % 251) })
        let uploaded = try await mock.uploadAttachment(
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            attachment: PendingAttachment(name: "large.png", contentType: "image/png", data: source)
        )
        await mock.setRequestDelay(action: "readMessageAttachmentChunk", nanoseconds: 40_000_000)

        let downloaded = try await mock.downloadMessageAttachment(
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            attachmentId: uploaded.attachmentId
        )

        XCTAssertEqual(downloaded.data, source, "Out-of-order relay responses must be reassembled by chunk index")
        let peak = await mock.peakConcurrentMessageAttachmentReads()
        XCTAssertGreaterThan(peak, 1, "Large attachments should not pay one full relay round-trip per chunk")
        XCTAssertLessThanOrEqual(peak, 6, "The attachment downloader must keep a bounded relay concurrency window")
    }

    @MainActor
    func testStaleHistoryFinalCannotClearNewerRecoveredToolRun() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()
        await mock.appendHistoryMessage(ServerMessage(messageId: "old-user", sessionId: "photo-upload", role: "user", content: "previous turn", externalId: nil, createdAt: now.addingTimeInterval(-20)))
        await mock.appendHistoryMessage(ServerMessage(messageId: "old-final", sessionId: "photo-upload", role: "assistant", content: "previous final", externalId: nil, createdAt: now.addingTimeInterval(-19)))
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TOOL_STARTED",
            payload: [
                "tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]),
                "summary": .string("Searching github.com")
            ],
            createdAt: now
        ), deliverLive: false)

        await store.synchronizeVisibleSession("photo-upload", force: true)
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"], "The recovered newer tool run must survive an older history final")
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        let recoveredRows = store.messagesBySession["photo-upload", default: []].filter {
            $0.kind == .toolEvent && $0.toolName == "ChatGPT Web"
        }
        XCTAssertEqual(recoveredRows.count, 1, "A recovered search target is a substantive process detail, not generic chrome")
        XCTAssertEqual(recoveredRows.first?.detail, "Searching github.com")

        await mock.appendHistoryMessage(ServerMessage(messageId: "current-final", sessionId: "photo-upload", role: "assistant", content: "current final", externalId: nil, createdAt: now.addingTimeInterval(1)))
        await store.loadSession("photo-upload")
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"], "A final newer than the current run boundary must settle progress")
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)
        await store.suspend()
    }

    @MainActor
    func testReconnectDeltaRecoversToolEventExactlyOnce() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        await store.suspend()
        let event = RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TOOL_STARTED",
            payload: [
                "tool": .object(["id": .string("reconnect-tool"), "name": .string("web_search")]),
                "summary": .string("Searching github.com")
            ],
            createdAt: Date()
        )
        await mock.injectEvent(event, deliverLive: false)

        await store.resumeFromForeground()
        for _ in 0..<80 {
            if store.messagesBySession["photo-upload", default: []].contains(where: { $0.kind == .toolEvent }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.kind == .toolEvent && $0.toolName == "Web Search" }.count, 1)
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"])

        await store.suspend()
        await store.resumeFromForeground()
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.kind == .toolEvent && $0.toolName == "Web Search" }.count, 1, "Replaying from the durable cursor must not duplicate a recovered tool event")
        await store.suspend()
    }

    @MainActor
    func testStreamingMessageUpdatePreservesImageAttachmentMetadata() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let attachment = MessageAttachment(attachmentId: "webasset-feedface-10", name: "generated.png", contentType: "image/png", sizeBytes: nil, previewURL: nil, downloadURL: nil)
        let attachmentValue = try JSONValue.encode([attachment])
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "MESSAGE_UPDATED",
            payload: [
                "messageId": .string("stream-image"),
                "role": .string("assistant"),
                "content": .string(""),
                "attachments": attachmentValue,
                "partial": .bool(true)
            ],
            createdAt: Date()
        ), deliverLive: true)
        try await Task.sleep(nanoseconds: 180_000_000)
        let streaming = try XCTUnwrap(store.messagesBySession["photo-upload", default: []].first(where: { $0.id == "stream-image" }))
        XCTAssertEqual(streaming.attachments, [attachment])
        XCTAssertEqual(streaming.toolStatus, "Streaming")
        await store.suspend()
    }

    @MainActor
    func testLongStreamingAnswerKeepsStatusBoundedAndPreservesCompleteContent() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let content = String(repeating: "answer line\n", count: 9_000) + "generating image is an example in this answer"
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1, eventId: UUID(), sequence: 1201, machineId: "my-pc",
            runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "MESSAGE_UPDATED",
            payload: ["messageId": .string("large-stream"), "role": .string("assistant"), "content": .string(content), "partial": .bool(true)],
            createdAt: Date()
        ), deliverLive: true)
        for _ in 0..<60 {
            let visible = store.messagesBySession["photo-upload"]?.first(where: { $0.id == "large-stream" })?.text
            if visible == content { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.liveRunStatusBySession["photo-upload"], "正在生成回答…")
        XCTAssertEqual(store.messagesBySession["photo-upload"]?.first(where: { $0.id == "large-stream" })?.text, content)
        XCTAssertEqual(store.sessions.first?.id, "photo-upload")
        await store.suspend()
    }

    @MainActor
    func testWorkspaceStoreExposesLiveRunStatusUntilGenerationStops() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        _ = await store.send(text: "show-progress", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload")

        for _ in 0..<80 {
            if store.liveRunStatusBySession["photo-upload"] != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"], "Live generation/tool progress should be visible while the remote run is active")

        for _ in 0..<100 {
            if store.liveRunStatusBySession["photo-upload"] == nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"], "Generation stop must clear the transient progress strip")
        await store.suspend()
    }

    @MainActor
    func testToolProgressAndFinalAssistantConvergeEvenWhenGenerationBoundaryEventsAreMissing() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        let toolStarted = RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TOOL_STARTED",
            payload: [
                "tool": .object(["id": .string("tool-live"), "name": .string("web_search"), "summary": .string("Searching the web")]),
                "summary": .string("Searching the web")
            ],
            createdAt: Date()
        )
        await mock.injectEvent(toolStarted, deliverLive: true)

        for _ in 0..<80 {
            if store.liveRunStatusBySession["photo-upload"] != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"], "Tool progress itself must make the phone show an active run even if GENERATION_STARTED was missed")

        let final = ServerMessage(messageId: "assistant-final-no-stop", sessionId: "photo-upload", role: "assistant", content: "final reply", externalId: nil, createdAt: Date())
        let finalPayload = try XCTUnwrap(try JSONValue.encode(final).objectValue)
        let messageAdded = RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "MESSAGE_ADDED",
            payload: finalPayload,
            createdAt: Date()
        )
        await mock.injectEvent(messageAdded, deliverLive: true)

        for _ in 0..<80 {
            if store.messagesBySession["photo-upload", default: []].contains(where: { $0.id == "assistant-final-no-stop" }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"], "A durable assistant final must clear transient progress even if GENERATION_STOPPED was missed")
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.id == "assistant-final-no-stop" }.count, 1)
        await store.suspend()
    }

    @MainActor
    func testWebProcessTransitionsRemainVisibleAndAdvanceLastActivityTime() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TOOL_STARTED",
            payload: [
                "tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]),
                "summary": .string("Thinking")
            ],
            createdAt: now
        ), deliverLive: true)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TOOL_STARTED",
            payload: [
                "tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]),
                "summary": .string("Reading sources")
            ],
            createdAt: now.addingTimeInterval(2)
        ), deliverLive: true)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1203,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TOOL_STARTED",
            payload: [
                "tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]),
                "summary": .string("ChatGPT is responding")
            ],
            createdAt: now.addingTimeInterval(3)
        ), deliverLive: true)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1204,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TOOL_STARTED",
            payload: [
                "tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]),
                "summary": .string("Response complete")
            ],
            createdAt: now.addingTimeInterval(4)
        ), deliverLive: true)

        for _ in 0..<80 {
            if store.liveRunStatusBySession["photo-upload"] == "回答已生成，正在确认同步…" { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let rows = store.messagesBySession["photo-upload", default: []].filter { $0.kind == .toolEvent && $0.toolName == "ChatGPT Web" }
        XCTAssertEqual(rows.count, 1, "Keep the source-reading detail but exclude generic thinking/responding/completed chrome")
        XCTAssertEqual(rows.first?.detail, "Reading sources")
        XCTAssertEqual(store.liveRunStatusBySession["photo-upload"], "回答已生成，正在确认同步…")
        let activity = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" })?.lastActivityAt)
        XCTAssertGreaterThanOrEqual(activity, now.addingTimeInterval(4))
        await store.suspend()
    }

    @MainActor
    func testStaticAIDisclaimerChromeIsIgnoredAsProgress() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TOOL_STARTED",
            payload: [
                "tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]),
                "summary": .string("It's AI and can make mistakes. Check improve info.")
            ],
            createdAt: now
        ), deliverLive: true)

        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains {
            $0.kind == .toolEvent && $0.toolName == "ChatGPT Web"
        })
        await store.suspend()
    }

    @MainActor
    func testWebAssistantFinalStripsTrailingStaticAIDisclaimerChrome() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()
        let polluted = ServerMessage(
            messageId: "assistant-disclaimer-footer",
            sessionId: "photo-upload",
            role: "assistant",
            content: "Final answer body.\n\nChatGPT said:\nIt's AI and can make mistakes. Check important info.",
            externalId: nil,
            createdAt: now
        )
        let payload = try XCTUnwrap(try JSONValue.encode(polluted).objectValue)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "MESSAGE_ADDED",
            payload: payload,
            createdAt: now
        ), deliverLive: true)

        for _ in 0..<80 {
            if store.messagesBySession["photo-upload", default: []].contains(where: { $0.id == "assistant-disclaimer-footer" }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(
            store.messagesBySession["photo-upload", default: []].first(where: { $0.id == "assistant-disclaimer-footer" })?.text,
            "Final answer body."
        )
        await store.suspend()
    }

    @MainActor
    func testWebAssistantChromeOnlyBareDisclaimerIsIgnored() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()
        let chromeOnly = ServerMessage(
            messageId: "assistant-bare-disclaimer",
            sessionId: "photo-upload",
            role: "assistant",
            content: "can make mistakes. Check important info.",
            externalId: nil,
            createdAt: now
        )
        let payload = try XCTUnwrap(try JSONValue.encode(chromeOnly).objectValue)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "MESSAGE_ADDED",
            payload: payload,
            createdAt: now
        ), deliverLive: true)

        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains {
            $0.id == "assistant-bare-disclaimer"
        })
        await store.suspend()
    }

    @MainActor
    func testWebAssistantFinalPreservesQuotedDisclaimerInsideAnswer() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()
        let quotedText = "The page once displayed: It's AI and can make mistakes. Check important info.\nThat quotation is part of the answer."
        let quoted = ServerMessage(
            messageId: "assistant-disclaimer-quoted",
            sessionId: "photo-upload",
            role: "assistant",
            content: quotedText,
            externalId: nil,
            createdAt: now
        )
        let payload = try XCTUnwrap(try JSONValue.encode(quoted).objectValue)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "MESSAGE_ADDED",
            payload: payload,
            createdAt: now
        ), deliverLive: true)

        for _ in 0..<80 {
            if store.messagesBySession["photo-upload", default: []].contains(where: { $0.id == "assistant-disclaimer-quoted" }) { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(
            store.messagesBySession["photo-upload", default: []].first(where: { $0.id == "assistant-disclaimer-quoted" })?.text,
            quotedText
        )
        await store.suspend()
    }

    @MainActor
    func testGeneratedImageReadyDetailRemainsVisibleUntilTerminalEvent() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "TOOL_STARTED",
            payload: [
                "tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]),
                "summary": .string("Generated image ready: Cozy Pour-Over Coffee Timer Scene.")
            ],
            createdAt: now
        ), deliverLive: true)

        for _ in 0..<80 {
            if store.liveRunStatusBySession["photo-upload"] != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let imageDetail = "Generated image ready: Cozy Pour-Over Coffee Timer Scene."
        XCTAssertEqual(store.liveRunStatusBySession["photo-upload"], imageDetail)
        let imageRows = store.messagesBySession["photo-upload", default: []].filter {
            $0.kind == .toolEvent && $0.toolName == "ChatGPT Web"
        }
        XCTAssertEqual(imageRows.count, 1, "A named generated image is substantive process detail")
        XCTAssertEqual(imageRows.first?.detail, imageDetail)

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STOPPED",
            payload: ["ok": .bool(true)],
            createdAt: now.addingTimeInterval(1)
        ), deliverLive: true)
        for _ in 0..<80 {
            if store.liveRunStatusBySession["photo-upload"] == nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"])
        await store.suspend()
    }

    @MainActor
    func testGranularDesktopProcessLabelsRemainVisibleAsSeparateMobileTimelineRows() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let labels = ["Filtering results", "Executing tests", "Add tests", "Code Tool", "Exit process"]
        let now = Date()

        for (offset, label) in labels.enumerated() {
            await mock.injectEvent(RemoteEvent(
                protocolVersion: 1,
                eventId: UUID(),
                sequence: Int64(1201 + offset),
                machineId: "my-pc",
                runtimeId: "runtime.web",
                instanceId: "photo",
                sessionId: "photo-upload",
                type: "TOOL_STARTED",
                payload: [
                    "tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]),
                    "summary": .string(label)
                ],
                createdAt: now.addingTimeInterval(Double(offset))
            ), deliverLive: true)
        }

        for _ in 0..<80 {
            let rows = store.messagesBySession["photo-upload", default: []].filter { $0.kind == .toolEvent && $0.toolName == "ChatGPT Web" }
            if rows.count >= labels.count { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let rows = store.messagesBySession["photo-upload", default: []].filter { $0.kind == .toolEvent && $0.toolName == "ChatGPT Web" }
        XCTAssertEqual(rows.count, labels.count, "Substantive desktop execution stages should remain visible on mobile")
        XCTAssertEqual(Set(rows.compactMap(\.detail)), Set(labels))
        XCTAssertEqual(rows.filter { $0.toolStatus == "Running" }.count, 1)
        XCTAssertEqual(store.liveRunStatusBySession["photo-upload"], "Exit process")
        await store.suspend()
    }

    func testServerSessionDescriptorKeepsUpdatedAndActivityTimesSeparate() throws {
        let updated = Date(timeIntervalSince1970: 1_788_596_000)
        let activity = updated.addingTimeInterval(45)
        let server = ServerSession(
            sessionId: "activity-session",
            runtimeId: "runtime.web",
            instanceId: "web.chatgpt",
            externalId: nil,
            title: "Activity Session",
            canonicalUrl: "https://chatgpt.com/c/activity-session",
            status: "generating",
            metadata: ["lastActivityAt": .string(RemoteAIDate.string(activity))],
            createdAt: updated.addingTimeInterval(-120),
            updatedAt: updated,
            lastVisited: updated.addingTimeInterval(-30)
        )
        XCTAssertEqual(server.descriptor.updatedAt, updated)
        XCTAssertEqual(server.descriptor.lastActivityAt, activity)
        XCTAssertEqual(server.descriptor.orderingDate, activity)
        XCTAssertNil(server.descriptor.backgroundTaskStatus, "Older session metadata must remain decodable and missing task state must stay unknown")
        XCTAssertNil(server.descriptor.backgroundTaskStatusReceivedAt, "Missing task snapshots must not invent a local receipt time")
    }

    func testServerSessionDescriptorRecordsLocalReceiptForBackgroundTaskSnapshot() throws {
        let observedAt = try XCTUnwrap(RemoteAIDate.parse(RemoteAIDate.string(Date().addingTimeInterval(-120))))
        let snapshot = BackgroundTaskStatusSnapshot(
            state: .available,
            observedAt: observedAt,
            tasks: [BackgroundTaskDescriptor(id: "task-1", title: "Task", status: .running, progress: nil)]
        )
        let server = ServerSession(
            sessionId: "task-session",
            runtimeId: "runtime.antigravity",
            instanceId: "antigravity.desktop",
            externalId: nil,
            title: "Task Session",
            canonicalUrl: nil,
            status: "idle",
            metadata: ["backgroundTaskStatus": (try JSONValue.encode(snapshot))],
            createdAt: observedAt,
            updatedAt: observedAt,
            lastVisited: observedAt
        )

        let descriptor = server.descriptor
        XCTAssertEqual(descriptor.backgroundTaskStatus, snapshot)
        XCTAssertLessThan(abs(try XCTUnwrap(descriptor.backgroundTaskStatusReceivedAt).timeIntervalSinceNow), 2)
    }

    func testBackgroundTaskStatusDecodesContractAndRejectsMissingTaskList() throws {
        let observedAt = Date(timeIntervalSince1970: 1_788_596_045)
        let metadata = JSONValue.object([
            "state": .string("available"),
            "observedAt": .string(RemoteAIDate.string(observedAt)),
            "tasks": .array([
                .object([
                    "id": .string("task-1"),
                    "title": .string("Inspect build"),
                    "status": .string("running"),
                    "progress": .string("Reading files")
                ])
            ])
        ])
        let snapshot = try metadata.decode(BackgroundTaskStatusSnapshot.self)
        XCTAssertEqual(snapshot.state, .available)
        XCTAssertEqual(snapshot.observedAt, observedAt)
        XCTAssertEqual(snapshot.tasks.first?.status, .running)
        XCTAssertEqual(snapshot.tasks.first?.progress, "Reading files")

        let missingTasks = JSONValue.object([
            "state": .string("available"),
            "observedAt": .string(RemoteAIDate.string(observedAt))
        ])
        XCTAssertThrowsError(try missingTasks.decode(BackgroundTaskStatusSnapshot.self), "A missing task list must not decode as an available empty list")
    }

    func testWebProviderSurfaceStatusSnapshotPreservesOriginalMessageAndUnknownFreshness() async throws {
        let mock = MockTransport(historyCount: 0)
        try await mock.connect()
        let errorAt = Date(timeIntervalSince1970: 1_788_596_045)
        let checkedAt = errorAt.addingTimeInterval(5)
        let issue = RemoteProviderSurfaceIssue(
            code: "PROVIDER_UNAVAILABLE",
            state: "connection-lost",
            message: "电脑端 ChatGPT 网页连接已中断；RemoteAI 正在等待网页恢复。",
            retryable: true,
            at: errorAt,
            originalMessage: "Failed to fetch"
        )
        await mock.setProviderSurfaceStatus("photo-upload", state: "unknown", observedAt: checkedAt, issue: issue)

        let snapshot = try await mock.sessionStatus(
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload"
        )
        XCTAssertEqual(snapshot.providerSurfaceState, "unknown")
        XCTAssertEqual(snapshot.providerSurfaceObservedAt, checkedAt)
        XCTAssertEqual(snapshot.providerSurfaceIssue?.originalMessage, "Failed to fetch")
        XCTAssertEqual(snapshot.providerSurfaceIssue?.at, errorAt, "The unknown status check must not replace the error's first observation time")
        await mock.disconnect()
    }

    @MainActor
    func testWebProviderSurfaceIssueShowsOnPhoneWithoutFabricatingBusyStateAndClearsOnRecovery() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date(timeIntervalSince1970: 1_788_596_045)

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "SESSION_STATUS",
            payload: [
                "providerSurface": .bool(true),
                "state": .string("degraded"),
                "providerState": .string("connection-lost"),
                "code": .string("PROVIDER_UNAVAILABLE"),
                "message": .string("电脑端 ChatGPT 网页连接已中断；Windows Agent 仍在线，RemoteAI 正在等待 ChatGPT 恢复。"),
                "originalMessage": .string("Failed to fetch"),
                "retryable": .bool(true),
                "at": .string(RemoteAIDate.string(now))
            ],
            createdAt: now
        ), deliverLive: true)

        for _ in 0..<80 where store.errors["photo-upload"] == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)
        XCTAssertEqual(store.errors["photo-upload"], "电脑端 ChatGPT 网页连接已中断；Windows Agent 仍在线，RemoteAI 正在等待 ChatGPT 恢复。")
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"], "An idle provider outage must not look like an active generation")
        let issue = try XCTUnwrap(store.webProviderIssuesBySession["photo-upload"])
        XCTAssertEqual(issue.code, "PROVIDER_UNAVAILABLE")
        XCTAssertEqual(issue.state, "connection-lost")
        XCTAssertEqual(issue.originalMessage, "Failed to fetch")
        XCTAssertEqual(issue.at, now)
        XCTAssertEqual(issue.chineseStateName, "网页连接中断")
        XCTAssertEqual(store.webProviderSurfaceStateBySession["photo-upload"], "degraded")
        XCTAssertEqual(store.webProviderSurfaceObservedAtBySession["photo-upload"], now)
        XCTAssertNil(store.webProviderIssuesBySession["other-chat"], "Provider errors belong only to the matching Chat")

        let unknownObservedAt = now.addingTimeInterval(0.5)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "SESSION_STATUS",
            payload: [
                "providerSurface": .bool(true),
                "state": .string("unknown"),
                "providerState": .string("identity-unverified"),
                "issueState": .string("connection-lost"),
                "code": .string("PROVIDER_UNAVAILABLE"),
                "message": .string("电脑端 ChatGPT 网页连接已中断；Windows Agent 仍在线，RemoteAI 正在等待 ChatGPT 恢复。"),
                "originalMessage": .string("Failed to fetch"),
                "retryable": .bool(true),
                "at": .string(RemoteAIDate.string(now)),
                "statusObservedAt": .string(RemoteAIDate.string(unknownObservedAt))
            ],
            createdAt: unknownObservedAt
        ), deliverLive: true)

        for _ in 0..<80 where store.webProviderSurfaceStateBySession["photo-upload"] != "unknown" {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let retainedIssue = try XCTUnwrap(store.webProviderIssuesBySession["photo-upload"])
        XCTAssertEqual(retainedIssue.originalMessage, "Failed to fetch")
        XCTAssertEqual(retainedIssue.at, now, "An unverified page must not replace the original error observation time")
        XCTAssertEqual(store.webProviderSurfaceStateBySession["photo-upload"], "unknown")
        XCTAssertEqual(store.webProviderSurfaceObservedAtBySession["photo-upload"], unknownObservedAt)
        XCTAssertNotNil(store.errors["photo-upload"], "Unknown page state must not clear the retained error")

        let recoveredAt = now.addingTimeInterval(1)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1203,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "SESSION_STATUS",
            payload: [
                "providerSurface": .bool(true),
                "state": .string("online"),
                "providerState": .string("online"),
                "recovered": .bool(true),
                "at": .string(RemoteAIDate.string(recoveredAt)),
                "statusObservedAt": .string(RemoteAIDate.string(recoveredAt))
            ],
            createdAt: recoveredAt
        ), deliverLive: true)

        for _ in 0..<80 where store.errors["photo-upload"] != nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(store.errors["photo-upload"])
        XCTAssertNil(store.webProviderIssuesBySession["photo-upload"])
        XCTAssertEqual(store.webProviderRecoveryObservedAtBySession["photo-upload"], recoveredAt)
        XCTAssertEqual(store.webProviderSurfaceStateBySession["photo-upload"], "online")
        XCTAssertNil(store.recentSystemNotice, "A per-chat provider recovery must not be broadcast as a global notice")
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)

        // A later-delivered event may carry an older provider observation;
        // it must not revive an already resolved Failed to fetch / Try Again.
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1, eventId: UUID(), sequence: 1204,
            machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo",
            sessionId: "photo-upload", type: "SESSION_STATUS",
            payload: ["providerSurface": .bool(true), "state": .string("degraded"),
                      "providerState": .string("connection-lost"),
                      "code": .string("PROVIDER_UNAVAILABLE"),
                      "message": .string("Old connection failure"),
                      "originalMessage": .string("Failed to fetch"),
                      "statusObservedAt": .string(RemoteAIDate.string(now))],
            createdAt: recoveredAt.addingTimeInterval(2)
        ), deliverLive: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.webProviderSurfaceStateBySession["photo-upload"], "online")
        XCTAssertNil(store.webProviderIssuesBySession["photo-upload"])
        XCTAssertEqual(store.webProviderRecoveryObservedAtBySession["photo-upload"], recoveredAt)
        await store.suspend()
    }

    @MainActor
    func testWebBindingChangeIsVisibleAndDoesNotMergeConversationIdentity() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "WEB_BINDING_CHANGED",
            payload: [
                "reason": .string("conversationContextChanged"),
                "previousConversationAlias": .string("a"),
                "observedConversationAlias": .string("b")
            ],
            createdAt: now
        ), deliverLive: true)
        for _ in 0..<80 where store.webChatRecoveryNotesBySession["photo-upload"]?.contains("标签已切换到其他对话") != true {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(store.webChatRecoveryNotesBySession["photo-upload"]?.contains("标签已切换到其他对话") == true)
        XCTAssertNil(store.recentSystemNotice, "A Chat-specific binding fault must not appear globally in an unrelated Chat")
        XCTAssertNil(store.webChatRecoveryNotesBySession["unrelated-session"])
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1202,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "WEB_BINDING_CHANGED",
            payload: [
                "reason": .string("registeredPageNavigated"),
                "activeTabId": .number(99)
            ],
            createdAt: now.addingTimeInterval(1)
        ), deliverLive: true)
        for _ in 0..<80 where store.webChatRecoveryNotesBySession["photo-upload"]?.contains("旧标签断开状态尚未重新核验") != true {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(store.webChatRecoveryNotesBySession["photo-upload"]?.contains("旧标签断开状态尚未重新核验") == true)
        XCTAssertNil(store.recentSystemNotice, "A stale tab event cannot globally claim that the original Chat has reconnected")
        XCTAssertNil(store.webChatRecoveryNotesBySession["unrelated-session"])
        await store.suspend()
    }

    @MainActor
    func testFailedGenerationDiscardsStreamingPrefixAndShowsProviderError() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201, machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "GENERATION_STARTED", payload: ["provider": .string("chatgpt-web")], createdAt: now), deliverLive: true)
        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1202, machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "MESSAGE_UPDATED", payload: ["role": .string("assistant"), "content": .string("REMOTEAI_PARTIAL_"), "partial": .bool(true)], createdAt: now.addingTimeInterval(0.01)), deliverLive: true)
        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1203, machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "TOOL_STARTED", payload: ["tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]), "summary": .string("Thinking")], createdAt: now.addingTimeInterval(0.015)), deliverLive: true)
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertTrue(store.messagesBySession["photo-upload", default: []].contains { $0.role == .assistant && $0.toolStatus == "Streaming" && $0.text == "REMOTEAI_PARTIAL_" })
        XCTAssertEqual(store.liveRunStatusBySession["photo-upload"], "思考中…")
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains { $0.kind == .toolEvent && $0.toolName == "ChatGPT Web" })

        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1204, machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "TOOL_FINISHED", payload: ["tool": .object(["id": .string("chatgpt-web-live-process"), "name": .string("ChatGPT Web")]), "summary": .string("Generation finished")], createdAt: now.addingTimeInterval(0.018)), deliverLive: true)
        for _ in 0..<80 {
            if store.liveRunStatusBySession["photo-upload"] == "回答已生成，正在确认同步…" { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.liveRunStatusBySession["photo-upload"], "回答已生成，正在确认同步…")

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1205,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STOPPED",
            payload: [
                "ok": .bool(false),
                "errorCode": .string("PROVIDER_RATE_LIMITED"),
                "errorMessage": .string("ChatGPT temporarily rate-limited this browser session")
            ],
            createdAt: now.addingTimeInterval(0.02)
        ), deliverLive: true)

        for _ in 0..<80 {
            if store.sessions.first(where: { $0.id == "photo-upload" })?.state == .error { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains { $0.role == .assistant && ($0.toolStatus == "Streaming" || $0.text == "REMOTEAI_PARTIAL_") })
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .error)
        XCTAssertEqual(store.errors["photo-upload"], "ChatGPT temporarily rate-limited this browser session")
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains { $0.kind == .toolEvent && $0.toolStatus == "Running" })

        // Periodic visible-chat reconciliation is allowed to read history after a
        // provider failure, but that successful read must not erase the failure banner.
        await store.loadSession("photo-upload")
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .error)
        XCTAssertEqual(store.errors["photo-upload"], "ChatGPT temporarily rate-limited this browser session")
        await store.suspend()
    }

    @MainActor
    func testWebErrorStatusPollClearsMissedTerminalRunPresentation() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201, machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "GENERATION_STARTED", payload: [:], createdAt: now), deliverLive: true)
        for _ in 0..<80 where store.liveRunStatusBySession["photo-upload"] == nil {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)

        await mock.setSessionStatus("photo-upload", status: "error")
        await store.synchronizeVisibleSession("photo-upload", force: true)

        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .error)
        XCTAssertNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains { $0.toolStatus == "Streaming" })
        await store.suspend()
    }

    @MainActor
    func testVisibleSessionSynchronizationRecoversMissedLiveAssistantWithoutReopen() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()
        let assistant = ServerMessage(
            messageId: "missed-live-final",
            sessionId: "photo-upload",
            role: "assistant",
            content: "recovered while chat stays visible",
            externalId: nil,
            createdAt: now
        )
        let payload = try XCTUnwrap(try JSONValue.encode(assistant).objectValue)
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "MESSAGE_ADDED",
            payload: payload,
            createdAt: now
        ), deliverLive: false)

        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains { $0.id == "missed-live-final" })
        await store.synchronizeVisibleSession("photo-upload", force: true)
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.id == "missed-live-final" }.count, 1)
        await store.suspend()
    }

    @MainActor
    func testVisibleSessionSynchronizationDoesNotLoopCursorAndHistoryWhileRunStaysActive() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STARTED",
            payload: [:],
            createdAt: now
        ), deliverLive: true)
        for _ in 0..<80 where store.sessions.first(where: { $0.id == "photo-upload" })?.state != .busy {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        await mock.setSessionStatus("photo-upload", status: "generating")
        // ChatView performs one authoritative history load when it first opens.
        // The periodic visible-session tick must not reload it again while push is healthy.
        await store.loadSession("photo-upload")

        let deltaBefore = await mock.actionAttemptCount("getChangesAfterCursor")
        let historyBefore = await mock.actionAttemptCount("loadRecentMessages")
        await store.synchronizeVisibleSession("photo-upload")

        let deltaAfter = await mock.actionAttemptCount("getChangesAfterCursor")
        let historyAfter = await mock.actionAttemptCount("loadRecentMessages")
        let statusAttempts = await mock.actionAttemptCount("getSessionStatus")
        XCTAssertEqual(
            deltaAfter,
            deltaBefore,
            "A healthy live run must not poll the durable cursor every 2.5 seconds."
        )
        XCTAssertEqual(
            historyAfter,
            historyBefore,
            "A healthy live run must not reload and re-merge the full recent transcript on a timer."
        )
        XCTAssertGreaterThan(statusAttempts, 0)
        await store.suspend()
    }

    @MainActor
    func testVisibleSessionTerminalStatusTriggersHistoryRecoveryWithoutPeriodicHistoryLoop() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STARTED",
            payload: [:],
            createdAt: now
        ), deliverLive: true)
        for _ in 0..<80 where store.sessions.first(where: { $0.id == "photo-upload" })?.state != .busy {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        // Establish the same history watermark that ChatView has after opening.
        await store.loadSession("photo-upload")
        let historyBefore = await mock.actionAttemptCount("loadRecentMessages")

        await mock.appendHistoryMessage(ServerMessage(
            messageId: "missed-terminal-final",
            sessionId: "photo-upload",
            role: "assistant",
            content: "terminal recovered from authoritative history",
            externalId: nil,
            createdAt: now.addingTimeInterval(1)
        ))
        await mock.setSessionStatus("photo-upload", status: "idle")

        await store.synchronizeVisibleSession("photo-upload")

        let historyAfter = await mock.actionAttemptCount("loadRecentMessages")
        XCTAssertEqual(historyAfter, historyBefore + 1)
        XCTAssertTrue(store.messagesBySession["photo-upload", default: []].contains { $0.id == "missed-terminal-final" })
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)
        await store.suspend()
    }

    @MainActor
    func testStaleIdlePollStartedBeforeNewerLiveFrameCannotEndRunOrReloadHistory() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()

        // Match an already-open ChatView: history is authoritative and has a watermark.
        await store.loadSession("photo-upload")
        let historyBefore = await mock.actionAttemptCount("loadRecentMessages")
        await mock.setResponseDelay(action: "getSessionStatus", nanoseconds: 500_000_000)

        // The idle snapshot is captured first, then a newer live frame arrives while the
        // response is delayed. That old poll must not roll the new run back to idle or
        // cause a long-history recovery read.
        async let synchronization: Void = store.synchronizeVisibleSession("photo-upload")
        try await Task.sleep(nanoseconds: 50_000_000)
        let liveAt = Date()
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STARTED",
            payload: [:],
            createdAt: liveAt
        ), deliverLive: true)
        for _ in 0..<20 where store.sessions.first(where: { $0.id == "photo-upload" })?.state != .busy {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        await synchronization

        let historyAfter = await mock.actionAttemptCount("loadRecentMessages")
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertEqual(historyAfter, historyBefore)
        await store.suspend()
    }

    @MainActor
    func testIdleStatusWithExplicitlyOlderRemoteEvidenceCannotEndNewerLiveRun() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let liveAt = Date()

        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STARTED",
            payload: [:],
            createdAt: liveAt
        ), deliverLive: true)
        for _ in 0..<80 where store.sessions.first(where: { $0.id == "photo-upload" })?.state != .busy {
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        await store.loadSession("photo-upload")
        let historyBefore = await mock.actionAttemptCount("loadRecentMessages")
        await mock.setSessionStatus(
            "photo-upload",
            status: "idle",
            lastActivityAt: liveAt.addingTimeInterval(-5)
        )

        await store.synchronizeVisibleSession("photo-upload")

        let historyAfter = await mock.actionAttemptCount("loadRecentMessages")
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertEqual(historyAfter, historyBefore)
        await store.suspend()
    }

    @MainActor
    func testBackgroundTaskStatusStaysSeparateFromIdleAndStaleConversationStatus() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first(where: { $0.id == "runtime.web" }))
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first(where: { $0.id == "photo" }))
        await store.refreshSessions(runtime: runtime, instance: instance)

        let initialObservedAt = try XCTUnwrap(RemoteAIDate.parse(RemoteAIDate.string(Date().addingTimeInterval(-120))))
        await mock.setBackgroundTaskStatus("photo-upload", snapshot: BackgroundTaskStatusSnapshot(
            state: .available,
            observedAt: initialObservedAt,
            tasks: [BackgroundTaskDescriptor(id: "task-1", title: "Background task", status: .running, progress: "Preparing")]
        ))
        await store.synchronizeVisibleSession("photo-upload", force: true)

        var session = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" }))
        XCTAssertEqual(session.state, .idle, "A running background task must not make an idle conversation Busy")
        XCTAssertEqual(session.backgroundTaskStatus?.tasks.first?.status, .running)
        XCTAssertEqual(session.backgroundTaskStatus?.observedAt, initialObservedAt, "A server timestamp 120 seconds behind the phone must remain the source timestamp")
        let initialReceipt = try XCTUnwrap(session.backgroundTaskStatusReceivedAt)
        XCTAssertLessThan(abs(initialReceipt.timeIntervalSinceNow), 2, "Freshness must use the phone's local receipt time")

        await mock.setBackgroundTaskStatus("photo-upload", snapshot: nil)
        await store.synchronizeVisibleSession("photo-upload", force: true)
        session = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" }))
        XCTAssertEqual(session.backgroundTaskStatus?.state, .unavailable)
        XCTAssertEqual(session.backgroundTaskStatus?.observedAt, initialObservedAt, "Unavailable status must retain the server time domain")
        let unavailableReceipt = try XCTUnwrap(session.backgroundTaskStatusReceivedAt)
        XCTAssertLessThan(abs(unavailableReceipt.timeIntervalSinceNow), 2)

        let recoveredObservedAt = try XCTUnwrap(RemoteAIDate.parse(RemoteAIDate.string(initialObservedAt.addingTimeInterval(1))))
        await mock.setBackgroundTaskStatus("photo-upload", snapshot: BackgroundTaskStatusSnapshot(
            state: .available,
            observedAt: recoveredObservedAt,
            tasks: [BackgroundTaskDescriptor(id: "task-1", title: "Background task", status: .waiting, progress: "Recovered")]
        ))
        await store.synchronizeVisibleSession("photo-upload", force: true)
        session = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" }))
        XCTAssertEqual(session.state, .idle)
        XCTAssertEqual(session.backgroundTaskStatus?.state, .available, "A newer source snapshot must replace a local unavailable marker")
        XCTAssertEqual(session.backgroundTaskStatus?.observedAt, recoveredObservedAt)
        XCTAssertEqual(session.backgroundTaskStatus?.tasks.first?.status, .waiting)
        let recoveredReceipt = try XCTUnwrap(session.backgroundTaskStatusReceivedAt)
        XCTAssertGreaterThan(recoveredReceipt, unavailableReceipt)
        XCTAssertLessThan(abs(recoveredReceipt.timeIntervalSinceNow), 2)

        let liveAt = Date()
        await mock.injectEvent(RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1201,
            machineId: "my-pc",
            runtimeId: "runtime.web",
            instanceId: "photo",
            sessionId: "photo-upload",
            type: "GENERATION_STARTED",
            payload: [:],
            createdAt: liveAt
        ), deliverLive: true)
        for _ in 0..<80 where store.sessions.first(where: { $0.id == "photo-upload" })?.state != .busy {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .busy)

        let newerObservedAt = try XCTUnwrap(RemoteAIDate.parse(RemoteAIDate.string(recoveredObservedAt.addingTimeInterval(1))))
        await mock.setSessionStatus("photo-upload", status: "idle", lastActivityAt: liveAt.addingTimeInterval(-5))
        await mock.setBackgroundTaskStatus("photo-upload", snapshot: BackgroundTaskStatusSnapshot(
            state: .available,
            observedAt: newerObservedAt,
            tasks: [BackgroundTaskDescriptor(id: "task-1", title: "Background task", status: .waiting, progress: "Waiting for a slot")]
        ))
        await store.synchronizeVisibleSession("photo-upload", force: true)

        session = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" }))
        XCTAssertEqual(session.state, .busy, "An evidence-poor Idle response must not end newer conversation activity")
        XCTAssertEqual(session.backgroundTaskStatus?.observedAt, newerObservedAt, "A newer background snapshot must still apply when session Idle is rejected")
        XCTAssertEqual(session.backgroundTaskStatus?.tasks.first?.progress, "Waiting for a slot")
        let newerReceipt = try XCTUnwrap(session.backgroundTaskStatusReceivedAt)
        XCTAssertLessThan(abs(newerReceipt.timeIntervalSinceNow), 2)

        await mock.setBackgroundTaskStatus("photo-upload", snapshot: BackgroundTaskStatusSnapshot(
            state: .available,
            observedAt: newerObservedAt.addingTimeInterval(-10),
            tasks: [BackgroundTaskDescriptor(id: "task-1", title: "Background task", status: .queued, progress: "Older snapshot")]
        ))
        await store.synchronizeVisibleSession("photo-upload", force: true)

        session = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" }))
        XCTAssertEqual(session.state, .busy)
        XCTAssertEqual(session.backgroundTaskStatus?.observedAt, newerObservedAt, "An older background snapshot must not roll state back")
        XCTAssertEqual(session.backgroundTaskStatus?.tasks.first?.progress, "Waiting for a slot")
        await store.refreshSessions(runtime: runtime, instance: instance)
        session = try XCTUnwrap(store.sessions.first(where: { $0.id == "photo-upload" }))
        XCTAssertEqual(session.backgroundTaskStatus?.observedAt, newerObservedAt, "A catalog response must not erase a newer status snapshot")
        XCTAssertEqual(session.backgroundTaskStatus?.tasks.first?.progress, "Waiting for a slot")
        XCTAssertEqual(session.backgroundTaskStatusReceivedAt, newerReceipt, "A catalog replay must not extend local receipt freshness")
        await store.suspend()
    }

    @MainActor
    func testLoadSessionClearsStaleStreamingAndRunStatusWhenAuthoritativeFinalAlreadyExists() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let now = Date()

        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201, machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "GENERATION_STARTED", payload: ["provider": .string("mock")], createdAt: now), deliverLive: true)
        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1202, machineId: "my-pc", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload", type: "MESSAGE_UPDATED", payload: ["messageId": .string("stale-stream"), "role": .string("assistant"), "content": .string("partial reply"), "partial": .bool(true)], createdAt: now.addingTimeInterval(0.01)), deliverLive: true)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertNotNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertTrue(store.messagesBySession["photo-upload", default: []].contains { $0.toolStatus == "Streaming" })

        await mock.appendHistoryMessage(ServerMessage(messageId: "authoritative-user", sessionId: "photo-upload", role: "user", content: "prompt", externalId: nil, createdAt: now.addingTimeInterval(1)))
        await mock.appendHistoryMessage(ServerMessage(messageId: "authoritative-final", sessionId: "photo-upload", role: "assistant", content: "final reply", externalId: nil, createdAt: now.addingTimeInterval(2)))
        await store.loadSession("photo-upload")

        XCTAssertNil(store.liveRunStatusBySession["photo-upload"])
        XCTAssertFalse(store.messagesBySession["photo-upload", default: []].contains { $0.toolStatus == "Streaming" || $0.id == "stale-stream" })
        XCTAssertEqual(store.messagesBySession["photo-upload", default: []].filter { $0.id == "authoritative-final" }.count, 1)
        XCTAssertEqual(store.sessions.first(where: { $0.id == "photo-upload" })?.state, .idle)
        await store.suspend()
    }

    @MainActor
    func testWorkspaceStoreReconcilesOptimisticAndStreamingMessages() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite3")
        let db = try SQLiteStore(url: url)
        let mock = MockTransport(historyCount: 10)
        let store = WorkspaceStore(transport: mock, cache: db)
        await store.start()
        await store.send(text: "dedupe-check", runtimeId: "runtime.web", instanceId: "photo", sessionId: "photo-upload")
        try await Task.sleep(nanoseconds: 1_200_000_000)
        let messages = store.messagesBySession["photo-upload", default: []]
        XCTAssertEqual(messages.filter { $0.role == .user && $0.text == "dedupe-check" }.count, 1)
        XCTAssertEqual(messages.filter { $0.role == .assistant && $0.text == "Remote AI mock streaming response." }.count, 1)
        XCTAssertFalse(messages.contains { $0.role == .assistant && $0.toolStatus == "Streaming" })
        let tools = messages.filter { $0.kind == .toolEvent }
        XCTAssertEqual(tools.count, 1, "Tool start/finish events with the same provider tool id should update one card")
        XCTAssertEqual(tools.first?.toolStatus, "Completed")
        XCTAssertTrue(tools.first?.detail?.contains("Output\n384 tests passed") == true)
        await store.suspend()
    }

    func testSQLitePrefixKeysSupportPendingCommandRecoveryIsolation() async throws {
        let db = try SQLiteStore.inMemory()
        try await db.put("a", key: "pending.command.machine-a.111")
        try await db.put("b", key: "pending.command.machine-a.222")
        try await db.put("c", key: "pending.command.machine-b.333")
        let machineA: [String] = try await db.values(String.self, keyPrefix: "pending.command.machine-a.")
        XCTAssertEqual(machineA, ["a", "b"])
        let machineB: [String] = try await db.values(String.self, keyPrefix: "pending.command.machine-b.")
        XCTAssertEqual(machineB, ["c"])
    }

    func testSQLitePersistsMetadataAndCursor() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite3")
        let db = try SQLiteStore(url: url)
        let machine = MachineMetadata(id: "pc", name: "My PC", state: .online)
        try await db.put(machine, key: "machine")
        try await db.setLastSequence(99)
        let restored: MachineMetadata? = try await db.get(MachineMetadata.self, key: "machine")
        XCTAssertEqual(restored, machine)
        let restoredSequence = try await db.lastSequence()
        XCTAssertEqual(restoredSequence, 99)
    }

    func testSQLiteRejectsOversizedDraftAndKeepsIntegrity() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite3")
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteStore(url: url)
        do {
            try await db.saveDraft(String(repeating: "x", count: SQLiteStore.maxKVBytes + 1), sessionId: "oversized")
            XCTFail("Expected oversized draft to be rejected")
        } catch {
            XCTAssertEqual(error as? StoreError, .valueTooLarge)
        }
        let integrityOK = try await db.integrityCheck()
        XCTAssertTrue(integrityOK)
    }

    func testSQLiteRejectsCorruptDatabaseFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite3")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("not-a-sqlite-database".utf8).write(to: url, options: .atomic)
        XCTAssertThrowsError(try SQLiteStore(url: url))
    }

    func testSQLiteClearAllRemovesMetadataMessagesAndDrafts() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite3")
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SQLiteStore(url: url)
        let message = ChatMessage(id: "m1", sessionId: "s", sequence: 1, role: .assistant, kind: .text, text: "cached", toolName: nil, toolStatus: nil, detail: nil, createdAt: Date())
        try await db.put("machine-a", key: "machine-id")
        try await db.saveDraft("draft", sessionId: "s")
        try await db.upsertMessages([message])

        try await db.clearAll()

        let machineId: String? = try await db.get(String.self, key: "machine-id")
        let draft = try await db.draft(sessionId: "s")
        let count = try await db.messageCount(sessionId: "s")
        let integrityOK = try await db.integrityCheck()
        XCTAssertNil(machineId)
        XCTAssertEqual(draft, "")
        XCTAssertEqual(count, 0)
        XCTAssertTrue(integrityOK)
    }

    func testSQLiteMessagePaginationUsesStableCursor() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("sqlite3")
        let db = try SQLiteStore(url: url)
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let items = (1...100).map { index in
            ChatMessage(id: String(format: "m%03d", index), sessionId: "s", sequence: nil, role: .assistant, kind: .text, text: "\(index)", toolName: nil, toolStatus: nil, detail: nil, createdAt: base.addingTimeInterval(Double(index)))
        }
        try await db.upsertMessages(items)
        let recent = try await db.recentMessages(sessionId: "s", limit: 30)
        XCTAssertEqual(recent.count, 30)
        XCTAssertEqual(recent.first?.id, "m071")
        let cursor = try XCTUnwrap(recent.first?.cursor)
        let older = try await db.messagesBefore(sessionId: "s", before: cursor, limit: 20)
        XCTAssertEqual(older.first?.id, "m051")
        let count = try await db.messageCount(sessionId: "s")
        let minPage = try await db.recentMessages(sessionId: "s", limit: 0)
        let maxPage = try await db.recentMessages(sessionId: "s", limit: 1_000)
        XCTAssertEqual(count, 100)
        XCTAssertEqual(minPage.count, 1)
        XCTAssertEqual(maxPage.count, 100)
    }

    func testRuntimeHierarchyNamesAreDistinct() {
        XCTAssertEqual(RuntimeKind.web.displayName, "Web")
        XCTAssertEqual(RuntimeKind.codex.displayName, "Codex")
        XCTAssertEqual(RuntimeKind.antigravity.displayName, "Antigravity")
    }
}
