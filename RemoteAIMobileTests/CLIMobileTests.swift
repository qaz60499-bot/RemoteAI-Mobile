import XCTest
import SwiftUI
import UIKit
import Combine
@testable import RemoteAIMobile

final class CLIMobileTests: XCTestCase {
    @MainActor
    func testVisibleCLIRecoversMissedFinalWithoutResendingOrReopening() async throws {
        let revision = Date(timeIntervalSince1970: 1_800_000_000)
        let sessionId = "native-missed-final"
        let metadata: [String: JSONValue] = [
            "sessionId": .string(sessionId), "status": .string("idle"),
            "cliState": .string("completed"), "controlMode": .string("native-queue"),
            "lastProgressAt": .string(RemoteAIDate.string(revision)),
            "lastObservedAt": .string(RemoteAIDate.string(revision)),
        ]
        let transport = WorkbenchProbeTransport(nativeStatusSnapshots: [metadata])
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: "my-pc", name: "Test", state: .online)
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: "my-pc", kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
        store.runtimes = [runtime]
        store.instances = [instance]
        store.sessions = [SessionDescriptor(id: sessionId, instanceId: instance.id, title: "Test", state: .idle, updatedAt: revision)]
        await transport.appendHistoryMessage(ServerMessage(messageId: "missed-user", sessionId: sessionId,
            role: "user", content: "Reply OK", externalId: nil, createdAt: revision.addingTimeInterval(-5)))
        await store.loadCLIConversation(sessionId)
        XCTAssertEqual(store.messagesBySession[sessionId]?.filter { $0.role == .assistant }.count, 0)
        // Persist a server reply without yielding any live event.
        await transport.appendHistoryMessage(ServerMessage(messageId: "missed-final", sessionId: sessionId,
            role: "assistant", content: "OK", externalId: nil, createdAt: revision))
        await store.synchronizeVisibleSession(sessionId)
        XCTAssertEqual(store.messagesBySession[sessionId]?.filter { $0.role == .assistant }.map(\.text), ["OK"])
        XCTAssertEqual(store.cliStatus[sessionId]?["cliState"], .string("completed"))
        let readsBefore = await transport.commands.filter { $0.action == "loadRecentMessages" }.count
        await store.synchronizeVisibleSession(sessionId)
        let commands = await transport.commands
        XCTAssertEqual(commands.filter { $0.action == "loadRecentMessages" }.count, readsBefore)
        XCTAssertFalse(commands.contains { ["sendMessage", "createSession", "recoverCLISession"].contains($0.action) })
        await store.suspend()
    }

    func testFlatCLIStatusPreservesProgressRevisionAndInputMetadata() async throws {
        let at = "2026-12-25T05:20:16.914Z"
        let transport = WorkbenchProbeTransport(nativeStatusSnapshots: [[
            "sessionId": .string("s"), "status": .string("idle"),
            "lastProgressAt": .string(at), "controlMode": .string("native-queue"),
        ]])
        let status = try await transport.sessionStatus(machineId: "my-pc", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s")
        XCTAssertEqual(status.updatedAt, RemoteAIDate.parse(at))
        XCTAssertEqual(status.lastProgressAt, RemoteAIDate.parse(at))
        XCTAssertEqual(status.cliMetadata?["controlMode"], .string("native-queue"))
    }

    func testHomeKeepsLiveAmbiguousWindowsVisibleWithoutGrantingNativeInput() {
        let metadata: [String: JSONValue] = ["processAlive": .bool(true), "pid": .number(77),
            "processStartedAt": .string("2026-11-27T09:00:00Z"), "lastObservedAt": .string("2026-11-27T10:00:00Z"),
            "stale": .bool(false), "nativeRole": .string("primary"), "sessionScope": .string("related"), "controlMode": .string("read-only")]
        XCTAssertTrue(CLISessionDirectory.isVisibleOnHome(metadata, activeProcessCount: 1))
        XCTAssertEqual(CLISessionDirectory.section(metadata), .related)
        XCTAssertFalse(CLISessionDirectory.isVisibleOnHome(metadata, activeProcessCount: 0))
        var exited = metadata
        exited["processAlive"] = .bool(false)
        XCTAssertFalse(CLISessionDirectory.isVisibleOnHome(exited))
        var child = metadata
        child["nativeRole"] = .string("subtask")
        XCTAssertFalse(CLISessionDirectory.isVisibleOnHome(child))
    }

    func testNativeSessionsRequireVerifiedProcessIdentityForDisplayAndSend() {
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let observedAt = startedAt.addingTimeInterval(60)
        let identity: [String: JSONValue] = [
            "processAlive": .bool(true), "pid": .number(77),
            "processStartedAt": .string(RemoteAIDate.string(startedAt)),
            "lastObservedAt": .string(RemoteAIDate.string(observedAt)), "stale": .bool(false),
            "sessionScope": .string("current"), "nativeRole": .string("primary")
        ]
        let cloud = identity.merging(["controlMode": .string("native-inbox")]) { _, new in new }
        let codex = identity.merging(["controlMode": .string("native-queue")]) { _, new in new }

        XCTAssertEqual(CLISessionDirectory.section(cloud, activeProcessCount: 1), .current)
        XCTAssertTrue(CLISessionDirectory.isVisibleOnHome(cloud, activeProcessCount: 1))
        XCTAssertTrue(CLIComposerPolicy.canSendNative(runtimeId: "runtime.cloudcode", metadata: cloud))
        XCTAssertTrue(CLIComposerPolicy.canSendNative(runtimeId: "runtime.codex", metadata: codex))

        for key in ["pid", "processStartedAt", "lastObservedAt"] {
            var incomplete = cloud
            incomplete.removeValue(forKey: key)
            var incompleteCodex = codex
            incompleteCodex.removeValue(forKey: key)
            XCTAssertEqual(CLISessionDirectory.section(incomplete, activeProcessCount: 1), .history, key)
            XCTAssertFalse(CLISessionDirectory.isVisibleOnHome(incomplete, activeProcessCount: 1), key)
            XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.cloudcode", metadata: incomplete), key)
            XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.codex", metadata: incompleteCodex), key)
            XCTAssertEqual(CLIComposerPolicy.controlLabel(runtimeId: "runtime.cloudcode", incomplete), "不可直接发送", key)
        }

        var stale = cloud
        stale["stale"] = .bool(true)
        var staleCodex = codex
        staleCodex["stale"] = .bool(true)
        XCTAssertEqual(CLISessionDirectory.section(stale, activeProcessCount: 1), .history)
        XCTAssertFalse(CLISessionDirectory.isVisibleOnHome(stale, activeProcessCount: 1))
        XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.cloudcode", metadata: stale))
        XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.codex", metadata: staleCodex))

        for key in ["processStartedAt", "lastObservedAt"] {
            var malformedObservation = cloud
            malformedObservation[key] = .string("unknown")
            XCTAssertEqual(CLISessionDirectory.section(malformedObservation, activeProcessCount: 1), .history, key)
            XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.cloudcode", metadata: malformedObservation), key)
        }

        var freshnessUnknown = cloud
        freshnessUnknown.removeValue(forKey: "stale")
        XCTAssertEqual(CLISessionDirectory.section(freshnessUnknown, activeProcessCount: 1), .history)
        XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.cloudcode", metadata: freshnessUnknown))

        var related = cloud
        related["sessionScope"] = .string("related")
        XCTAssertEqual(CLISessionDirectory.section(related, activeProcessCount: 1), .related)
        related.removeValue(forKey: "processStartedAt")
        XCTAssertEqual(CLISessionDirectory.section(related, activeProcessCount: 1), .history)
        XCTAssertFalse(CLISessionDirectory.isVisibleOnHome(related, activeProcessCount: 1))
    }

    func testManagedSessionsDoNotRequireNativeProcessIdentity() {
        let managed: [String: JSONValue] = ["controlMode": .string("managed"), "desktopNative": .bool(true)]
        XCTAssertEqual(CLISessionDirectory.section(managed, managed: true), .managed)
        XCTAssertEqual(CLIComposerPolicy.controlLabel(runtimeId: "runtime.cloudcode", managed), "可发送 · RemoteAI")
    }

    func testCLIComposerSendRouteUsesSelectedSessionAndNeverFallsBack() {
        XCTAssertEqual(CLIComposerPolicy.sendRoute(sessionId: "selected-session", isSendable: true),
                       .currentSession("selected-session"))
        XCTAssertEqual(CLIComposerPolicy.sendRoute(sessionId: "selected-session", isSendable: false), .unavailable)
    }

    @MainActor
    func testCLIReconnectWaitsForRetiringReadThenLoadsOriginalSession() async throws {
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let message = ServerMessage(messageId: "original-reply", sessionId: "s", role: "assistant",
            content: "original session content", externalId: nil, createdAt: at)
        let transport = CLIReconnectHistoryTransport(page: [message], pauseFirst: true)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        store.runtimes = [RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")]
        store.instances = [InstanceDescriptor(id: "codex.existing", runtimeId: "runtime.codex", name: "CLI", subtitle: nil)]
        store.sessions = [SessionDescriptor(id: "s", instanceId: "codex.existing", title: "Original", state: .idle, updatedAt: at)]
        let old = Task { await store.loadCLIConversation("s") }
        for _ in 0..<100 {
            if await transport.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let paused = await transport.paused
        XCTAssertTrue(paused)
        old.cancel()
        store.machine.state = .offline
        store.machine.state = .online
        let recovered = Task { await store.loadCLIConversation("s") }
        try await Task.sleep(nanoseconds: 100_000_000)
        let readsBeforeRelease = await transport.reads
        XCTAssertEqual(readsBeforeRelease, 1)
        await transport.release()
        await old.value
        await recovered.value
        let reads = await transport.reads
        let sessions = await transport.requestedSessions
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(sessions, ["s", "s"])
        XCTAssertEqual(store.messagesBySession["s"]?.map(\.id), ["original-reply"])
        XCTAssertNil(store.errors["s"])
        await store.suspend()
    }

    @MainActor
    func testCLIHistoryPublishesOneReplacementAndNoChangeForIdenticalToolPage() async throws {
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let event = RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1, machineId: "my-pc",
            runtimeId: "runtime.codex", instanceId: "codex.existing", sessionId: "s", type: "TOOL_FINISHED",
            payload: ["tool": .object(["id": .string("call-1"), "name": .string("Read"), "summary": .string("done")])], createdAt: at)
        let canonical = try XCTUnwrap(ServerMessage.cliToolEvent(event))
        let legacy = ChatMessage(id: "tool-s-call-1", sessionId: "s", sequence: nil,
            role: .tool, kind: .toolEvent, text: "", toolName: "Read", toolStatus: "Running", detail: nil, createdAt: at)
        let cache = try SQLiteStore.inMemory()
        try await cache.upsertMessages([legacy])
        let transport = CLIReconnectHistoryTransport(page: [canonical])
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        store.runtimes = [RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")]
        store.instances = [InstanceDescriptor(id: "codex.existing", runtimeId: "runtime.codex", name: "CLI", subtitle: nil)]
        store.sessions = [SessionDescriptor(id: "s", instanceId: "codex.existing", title: "Original", state: .idle, updatedAt: at)]
        store.messagesBySession["s"] = [legacy]
        var published: [[String]] = []
        let observation = store.$messagesBySession.dropFirst().sink { published.append($0["s", default: []].map(\.id)) }
        await store.loadCLIConversation("s")
        XCTAssertEqual(published, [[canonical.messageId]], "No intermediate empty transcript")
        published.removeAll()
        await store.loadCLIConversation("s")
        XCTAssertTrue(published.isEmpty, "Unchanged history must not redraw the conversation")
        let persisted = try await cache.recentMessages(sessionId: "s", limit: 50)
        XCTAssertEqual(persisted.map(\.id), [canonical.messageId])
        observation.cancel()
        await store.suspend()
    }

    func testNativeConsumptionRequiresBoundIdentityAndCannotRegress() throws {
        let command = UUID(), queue = UUID(), thread = UUID(), client = UUID(), message = UUID()
        // The wire date codec stores milliseconds; use a representable fixture
        // so full-record equality tests receipt persistence, not clock precision.
        var record = CLISendRecord(id: command, sessionId: "exact-session", text: "same text", createdAt: Date(timeIntervalSince1970: 1234), nativeQueue: true, state: .completed)
        let receipt = CLINativeReceipt(version: 1, commandId: command, queueId: queue, nativeThreadId: thread,
            deliveryCursor: 10, delivery: "conversation-consumed", nativeClientId: client, queuedAtMs: 1000,
            consumedAt: "1970-01-01T00:00:02Z", nativeMessageId: message, consumptionEventOffset: 20,
            proofKind: "native-user-message-client-id-v1")
        var value: [String: JSONValue] = ["sessionId": .string("exact-session"), "commandId": .string(command.uuidString),
            "nativeQueueItemId": .string(queue.uuidString), "providerSessionId": .string(thread.uuidString),
            "nativeReceipt": try JSONValue.encode(receipt)]
        value["nativeQueueItemId"] = .string(UUID().uuidString)
        try record.applyNativeReceipt(value)
        XCTAssertNil(record.nativeReceipt)
        value["nativeQueueItemId"] = .string(queue.uuidString)
        value["sessionId"] = .string("other-session")
        try record.applyNativeReceipt(value)
        XCTAssertNil(record.nativeReceipt)
        value["sessionId"] = .string("exact-session")
        try record.applyNativeReceipt(value)
        XCTAssertTrue(record.nativeReceipt?.isConsumed == true)
        XCTAssertEqual(record.label, "原 CLI 已消费 · 已同步到对话")
        let pending = CLINativeReceipt(version: 1, commandId: command, queueId: queue, nativeThreadId: thread,
            deliveryCursor: 10, delivery: "native-queue-accepted")
        value["nativeReceipt"] = try JSONValue.encode(pending)
        try record.applyNativeReceipt(value)
        XCTAssertEqual(record.nativeReceipt?.nativeMessageId, message)
        let restored = try JSONDecoder.remoteAI.decode(CLISendRecord.self, from: JSONEncoder.remoteAI.encode(record))
        XCTAssertEqual(restored, record)
        var other = CLISendRecord(id: UUID(), sessionId: "exact-session", text: "same text", createdAt: Date(), nativeQueue: true, state: .completed)
        try other.applyNativeReceipt(value)
        XCTAssertNil(other.nativeReceipt)
        XCTAssertFalse(pending.isConsumed)
        var incomplete = receipt; incomplete.nativeClientId = nil
        XCTAssertFalse(incomplete.isConsumed)
        incomplete = receipt; incomplete.consumptionEventOffset = 9
        XCTAssertFalse(incomplete.isConsumed)
        var legacy = try JSONValue.encode(other).objectValue!
        legacy.removeValue(forKey: "nativeReceipt")
        XCTAssertNil(try JSONValue.object(legacy).decode(CLISendRecord.self).nativeReceipt)
    }

    func testExitedBadgePrecedesStaleAndDirectoryDropsResolvedLiveAlias() {
        XCTAssertEqual(CLISessionPresentation.taskLabel(["cliState": .string("process_exited")], stale: true), "CLI 进程已退出")
        XCTAssertEqual(CLISessionPresentation.taskLabel(["cliState": .string("running")], stale: true), "等待同步")
        let old = SessionDescriptor(id: "pending-process", instanceId: "cli", title: "pending", state: .idle, updatedAt: Date(), cliMetadata: ["processAlive": .bool(true)])
        let resolved = SessionDescriptor(id: "native-thread", instanceId: "cli", title: "resolved", state: .idle, updatedAt: Date(), cliMetadata: ["processAlive": .bool(true)])
        let history = SessionDescriptor(id: "history", instanceId: "cli", title: "history", state: .idle, updatedAt: Date(), cliMetadata: ["processAlive": .bool(false)])
        let rows = CLIDirectoryMerge.rows([resolved], current: [old, history], statuses: [:], tombstones: [], changedDuringRequest: [], liveOnly: true)
        XCTAssertEqual(Set(rows.map(\.id)), ["native-thread", "history"])
    }

    func testConversationDetailsHidesProgressStageWhenItRepeatsTaskState() {
        let runningLabel = CLIStateLabel.taskText("running")

        XCTAssertNil(CLISessionPresentation.visibleProgressStage(runningLabel, cliState: "running"))
        XCTAssertEqual(CLISessionPresentation.visibleProgressStage("Preparing output", cliState: "running"), "Preparing output")
        XCTAssertNil(CLISessionPresentation.visibleProgressStage("  ", cliState: "running"))
    }

    func testRelatedCLIHistoryCannotClaimCurrentExecution() {
        for scope in ["related", "history"] {
            let metadata: [String: JSONValue] = ["sessionScope": .string(scope), "cliState": .string("running")]
            XCTAssertEqual(CLISessionPresentation.taskLabel(metadata, stale: false), "当前任务未确认")
        }
        for scope in ["current", "subtask"] {
            let metadata: [String: JSONValue] = ["sessionScope": .string(scope), "cliState": .string("running")]
            XCTAssertEqual(CLISessionPresentation.taskLabel(metadata, stale: false), "执行中")
        }
        let recorded: [String: JSONValue] = ["sessionScope": .string("history"), "cliState": .string("completed")]
        XCTAssertEqual(CLISessionPresentation.taskLabel(recorded, stale: false), "已完成")
    }

    func testCurrentCLIWindowGroupsUseProcessIdentityAndKeepRelatedSessions() throws {
        let startedAt = "2026-11-27T09:00:00Z"
        let restartedAt = "2026-11-27T10:00:00Z"
        func makeSession(_ sessionId: String, instanceId: String, pid: Int64? = nil,
                         processStartedAt: String? = nil, scope: String? = nil) -> SessionDescriptor {
            var metadata: [String: JSONValue] = [:]
            if let pid { metadata["pid"] = .number(Double(pid)) }
            if let processStartedAt { metadata["processStartedAt"] = .string(processStartedAt) }
            if let scope { metadata["sessionScope"] = .string(scope) }
            return SessionDescriptor(id: sessionId, instanceId: instanceId, title: sessionId,
                state: .idle, updatedAt: Date(timeIntervalSince1970: 1), cliMetadata: metadata)
        }
        let sessions = [
            makeSession("current", instanceId: "codex", pid: 42, processStartedAt: startedAt, scope: "current"),
            makeSession("related", instanceId: "cloudcode", pid: 42, processStartedAt: startedAt, scope: "related"),
            makeSession("other-process", instanceId: "codex", pid: 43, processStartedAt: startedAt, scope: "current"),
            makeSession("reused-pid", instanceId: "codex", pid: 42, processStartedAt: restartedAt, scope: "current"),
            makeSession("unknown-one", instanceId: "codex"),
            makeSession("unknown-two", instanceId: "codex"),
        ]

        let groups = CLIWindowGroup.make(sessions) { $0.cliMetadata ?? [:] }

        XCTAssertEqual(groups.count, 5)
        let sameWindow = try XCTUnwrap(groups.first { $0.processId == 42 && $0.processStartedAt == startedAt })
        XCTAssertEqual(Set(sameWindow.sessions.map(\.id)), ["current", "related"])
        XCTAssertEqual(sameWindow.primarySession.id, "current")
        XCTAssertEqual(groups.filter { $0.processId == nil }.count, 2)
    }

    func testCLIWindowDetailResolvesMembershipByStableProcessIdentity() throws {
        let startedAt = "2026-11-27T09:00:00Z"
        func makeSession(_ id: String, started: String = "2026-11-27T09:00:00Z", scope: String) -> SessionDescriptor {
            SessionDescriptor(id: id, instanceId: "codex", title: id, state: .idle, updatedAt: Date(), cliMetadata: [
                "pid": .number(42), "processStartedAt": .string(started), "sessionScope": .string(scope)
            ])
        }
        let metadata: (SessionDescriptor) -> [String: JSONValue] = { $0.cliMetadata ?? [:] }
        let original = try XCTUnwrap(CLIWindowGroup.matching(id: "process:42:\(startedAt)",
            in: [makeSession("current", scope: "current"), makeSession("related", scope: "related")], metadata: metadata))

        let expanded = try XCTUnwrap(CLIWindowGroup.matching(id: original.id,
            in: [makeSession("current", scope: "current"), makeSession("related", scope: "related"),
                 makeSession("new-related", scope: "related")], metadata: metadata))
        XCTAssertEqual(Set(expanded.sessions.map(\.id)), ["current", "related", "new-related"])

        let reduced = try XCTUnwrap(CLIWindowGroup.matching(id: original.id,
            in: [makeSession("current", scope: "current")], metadata: metadata))
        XCTAssertEqual(reduced.sessions.map(\.id), ["current"])
        XCTAssertNil(CLIWindowGroup.matching(id: original.id,
            in: [makeSession("restarted", started: "2026-11-27T10:00:00Z", scope: "current")], metadata: metadata))
    }

    @MainActor
    func testCLIHistoryLoadsBeyond100AndStopsAtServer500Boundary() async throws {
        let transport = DelayedCLIDirectoryTransport()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.regression", runtimeId: runtime.id, name: "CLI", subtitle: nil, config: ["cliMobile": .bool(true)])
        store.runtimes = [runtime]; store.instances = [instance]
        await transport.setHistoryCount(501)
        await store.refreshSessions(runtime: runtime, instance: instance)
        XCTAssertEqual(store.sessions.count, 100)
        XCTAssertFalse(store.sessions.contains { $0.id == "01a23702-history" })
        await store.loadMoreCodexSessions(runtime: runtime, instance: instance)
        XCTAssertEqual(store.sessions.count, 200)
        XCTAssertTrue(store.sessions.contains { CLISessionDirectory.matches("01a23702", session: $0, metadata: [:]) })
        for _ in 0..<4 { await store.loadMoreCodexSessions(runtime: runtime, instance: instance) }
        XCTAssertEqual(store.sessions.count, 500)
        XCTAssertEqual(store.codexSessionLimits[instance.id], 500)
        XCTAssertEqual(store.codexSessionsMayHaveMore[instance.id], false)
        XCTAssertEqual(CLISessionDirectory.ordered(store.sessions, category: .history).count, 500)
    }

    @MainActor
    func testLiveOnlyCLIRefreshPreservesCachedHistoryWithoutFetchingIt() async throws {
        let transport = DelayedCLIDirectoryTransport(directoryInstanceId: "codex.remoteai")
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil,
            config: ["cliMobile": .bool(true)])
        store.runtimes = [runtime]
        store.instances = [instance]
        await transport.setHistoryCount(100)
        await store.refreshSessions(runtime: runtime, instance: instance, liveOnly: false)
        XCTAssertTrue(store.codexSessionsMayHaveMore[instance.id] == true)
        let cachedHistory = SessionDescriptor(id: "cached-history", instanceId: instance.id, title: "Older session",
            state: .idle, updatedAt: Date(timeIntervalSince1970: 1),
            cliMetadata: ["cliMobile": .bool(true), "processAlive": .bool(false), "sessionScope": .string("history")])
        store.sessions = store.sessions + [cachedHistory]
        await transport.setHistoryCount(1)

        await store.refreshSessions(runtime: runtime, instance: instance, liveOnly: true)

        let listRequestModes = await transport.listRequestModes
        XCTAssertEqual(listRequestModes, [false, true])
        XCTAssertTrue(store.sessions.contains { $0.id == cachedHistory.id },
            "A live-only refresh must preserve cached history without fetching it again")
        XCTAssertTrue(store.codexSessionsMayHaveMore[instance.id] == true,
            "A live-only refresh must not clear the full-history pagination state")
        await store.suspend()
    }

    @MainActor
    func testFullHistoryRefreshQueuesBehindLiveOnlyRefresh() async throws {
        let transport = DelayedCLIDirectoryTransport(directoryInstanceId: "codex.remoteai")
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil,
            config: ["cliMobile": .bool(true)])
        store.runtimes = [runtime]
        store.instances = [instance]
        await transport.pauseNextList()

        let liveRefresh = Task { await store.refreshSessions(runtime: runtime, instance: instance, liveOnly: true) }
        for _ in 0..<100 {
            if await transport.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let liveRequestPaused = await transport.paused
        XCTAssertTrue(liveRequestPaused)

        let historyRefresh = Task { await store.loadMoreCodexSessions(runtime: runtime, instance: instance) }
        await historyRefresh.value
        await transport.releaseList()
        await liveRefresh.value
        for _ in 0..<100 {
            if await transport.completedListCount >= 2 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        let listCount = await transport.listCount
        let completedListCount = await transport.completedListCount
        let listRequestModes = await transport.listRequestModes
        let listRequestLimits = await transport.listRequestLimits
        let listRequestCursors = await transport.listRequestCursors
        let sessionLimit = store.codexSessionLimits[instance.id]
        XCTAssertEqual(listCount, 2, "A user-requested full refresh must not be lost behind a live-only refresh")
        XCTAssertEqual(completedListCount, 2)
        XCTAssertEqual(listRequestModes, [true, false])
        XCTAssertEqual(listRequestLimits, [50, 200])
        XCTAssertEqual(listRequestCursors, ["", nil])
        XCTAssertEqual(sessionLimit, 200)
        await store.suspend()
    }

    @MainActor
    func testManagedCLICreateSurvivesConcurrentOlderDirectoryResponse() async throws {
        let transport = DelayedCLIDirectoryTransport(directoryInstanceId: "codex.remoteai")
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        try await transport.connect()
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil,
            config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
        store.runtimes = [runtime]
        store.instances = [instance]

        await transport.pauseNextList()
        let refresh = Task { await store.refreshSessions(runtime: runtime, instance: instance) }
        for _ in 0..<100 {
            if await transport.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let paused = await transport.paused
        XCTAssertTrue(paused, "The older CLI directory response must be in flight before creating")

        let created = await store.createSessionWithResult(runtime: runtime, instance: instance,
            title: "Race managed CLI", upstreamId: "nativecloud-provider")
        await transport.releaseList()
        await refresh.value

        let createdId = try XCTUnwrap(created?.id)
        XCTAssertEqual(store.sessions.filter { $0.id == createdId }.count, 1,
            "A directory response started before creation must preserve exactly one new managed session")
        await store.suspend()
    }

    @MainActor
    func testDelayedCLICatalogSurvivesStreamAndPreservesNewerStatusAndDeletion() async throws {
        let transport = DelayedCLIDirectoryTransport()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        let machineId = "directory-regression-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x41, count: 32))
        store.machine = MachineMetadata(id: machineId, name: "Directory regression", state: .connecting)
        try await store.cache.setLastSequence(1200)
        let started = await store.start()
        XCTAssertTrue(started)
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: machineId, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.regression", runtimeId: runtime.id, name: "CLI", subtitle: nil, config: ["cliMobile": .bool(true)])
        store.runtimes = [runtime]; store.instances = [instance]
        store.sessions = ["existing", "deleted"].map {
            SessionDescriptor(id: $0, instanceId: instance.id, title: $0, state: .idle, updatedAt: Date(timeIntervalSince1970: 1))
        }
        await transport.pauseNextList()
        let request = Task { await store.refreshSessions(runtime: runtime, instance: instance) }
        for _ in 0..<100 {
            if await transport.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let paused = await transport.paused
        XCTAssertTrue(paused)
        let events: [(String, String, [String: JSONValue])] = [
            ("existing", "MESSAGE_UPDATED", ["contentDelta": .string("stream"), "streamId": .string("test"), "baseRevision": .number(0), "revision": .number(1)]),
            ("existing", "CLI_STATUS", ["cliState": .string("running"), "lastObservedAt": .string("2026-12-05T20:00:00Z")]),
            ("deleted", "SESSION_DELETED", [:])
        ]
        for (index, item) in events.enumerated() {
            let sequence = Int64(1201 + index)
            await transport.base.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: sequence,
                machineId: machineId, runtimeId: runtime.id, instanceId: instance.id, sessionId: item.0,
                type: item.1, payload: item.2, createdAt: Date()), deliverLive: true)
            for _ in 0..<100 {
                if (try await store.cache.lastSequence()) >= sequence { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let applied = try await store.cache.lastSequence()
            XCTAssertGreaterThanOrEqual(applied, sequence)
        }
        await transport.releaseList()
        await request.value
        XCTAssertTrue(store.sessions.contains { $0.id == "new-session" }, "A stream event must not discard new catalog membership")
        XCTAssertFalse(store.sessions.contains { $0.id == "deleted" }, "Late list must not resurrect a tombstone")
        XCTAssertEqual(store.sessions.first { $0.id == "existing" }?.state, .busy)
        XCTAssertEqual(store.cliStatus["existing"]?["cliState"], .string("running"))
        await store.refreshSessions(runtime: runtime, instance: instance)
        XCTAssertFalse(store.sessions.contains { $0.id == "deleted" })
        let tombstones = try await store.cache.get([String: Date].self, key: "cli.directory.tombstones.\(machineId)")
        XCTAssertNotNil(tombstones?["deleted"])
        let before = await transport.listCount
        for sequence in 1204...1213 {
            await transport.base.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: Int64(sequence),
                machineId: machineId, runtimeId: runtime.id, instanceId: instance.id, sessionId: "not-listed-yet",
                type: "CLI_STATUS", payload: ["cliState": .string("running"), "lastObservedAt": .string("2026-12-05T20:00:00Z")], createdAt: Date()), deliverLive: true)
        }
        for _ in 0..<100 {
            if (try await store.cache.lastSequence()) >= 1213, await transport.listCount > before { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let after = await transport.listCount
        XCTAssertEqual(after, before + 1, "A burst of missing-row status must coalesce to one catalog read")
        await store.suspend()
    }

    func testCompactRowsDistinguishSameTitleWithoutExposingFullPaths() {
        let a = SessionDescriptor(id: "codex-a", instanceId: "codex.remoteai", title: "验收", state: .idle, updatedAt: Date(),
            workingDirectory: "E:\\Projects\\RemoteAI", threadId: "01a24518-0000-0000-0000-11111111")
        let b = SessionDescriptor(id: "cloud-b", instanceId: "cloudcode.remoteai", title: "验收", state: .idle, updatedAt: Date(),
            workingDirectory: "/work/RemoteAI/", threadId: "different-session-22222222")
        XCTAssertEqual(CLISessionPresentation.projectName(a.workingDirectory), "RemoteAI")
        XCTAssertEqual(CLISessionPresentation.projectName(b.workingDirectory), "RemoteAI")
        XCTAssertEqual(CLISessionPresentation.identity(a, peers: [a, b]), "11111111")
        XCTAssertEqual(CLISessionPresentation.identity(b, peers: [a, b]), "22222222")
        XCTAssertNil(CLISessionPresentation.identity(a, peers: [a]))
        XCTAssertNil(CLISessionPresentation.projectName(nil))
    }

    func testToolBurstDoesNotEvictConversationFromVisibleWindow() {
        let user = ChatMessage(id: "u", sessionId: "s", sequence: 1, role: .user, kind: .text, text: "补充指令", createdAt: Date())
        let tools = (0..<200).map { ChatMessage(id: "cli-tool-\($0)", sessionId: "s", sequence: Int64($0 + 2), role: .tool, kind: .text, text: "{native tool JSON}", createdAt: Date()) }
        let rows = [user] + tools
        XCTAssertEqual(Array(CLIConversationFormatter.transcriptRows(rows, includeTools: false).suffix(80)).map(\.id), ["u"])
        XCTAssertEqual(CLIConversationFormatter.transcriptRows(rows, includeTools: true), rows)
        let window = CLIConversationFormatter.transcriptWindow(rows, includeTools: false, limit: 80)
        XCTAssertEqual(window.rows.map(\.id), ["u"])
        XCTAssertFalse(window.hasMore)
    }

    func testCLIMessageSpeakerPresentationSeparatesUserFromAgent() {
        XCTAssertTrue(CLIConversationFormatter.isOutgoingMessage(.user))
        XCTAssertFalse(CLIConversationFormatter.isOutgoingMessage(.assistant))
        XCTAssertFalse(CLIConversationFormatter.isOutgoingMessage(.tool))
        XCTAssertEqual(CLIConversationFormatter.roleDisplayName(.user, runtimeKind: .cloudcode), "你")
        XCTAssertEqual(CLIConversationFormatter.roleDisplayName(.assistant, runtimeKind: .cloudcode), RuntimeKind.cloudcode.displayName)
    }

    func testVisibleTranscriptWindowBoundsLargeHistoryToNewestRows() {
        let rows = (0..<1200).map { index in
            ChatMessage(id: "message-\(index)", sessionId: "s", sequence: Int64(index),
                role: index.isMultiple(of: 2) ? .user : .assistant, kind: .text,
                text: "Message \(index)", createdAt: Date())
        }

        let window = CLIConversationFormatter.transcriptWindow(rows, includeTools: false, limit: 80)

        XCTAssertEqual(window.rows.count, 80)
        XCTAssertEqual(window.rows.map(\.id), (1120..<1200).map { "message-\($0)" })
        XCTAssertTrue(window.hasMore)
        XCTAssertEqual(window.olderPage(remoteHasMore: true), .cached)
        XCTAssertEqual(window.olderPage(remoteHasMore: false), .cached)

        let expanded = CLIConversationFormatter.transcriptWindow(rows, includeTools: false, limit: rows.count)
        XCTAssertEqual(expanded.olderPage(remoteHasMore: true), .remote)
        XCTAssertEqual(expanded.olderPage(remoteHasMore: nil), .remote)
        XCTAssertNil(expanded.olderPage(remoteHasMore: false))
    }

    func testCLIMessagePreviewBoundsLargeTranscriptWorkAndKeepsRecentTail() {
        let source = "REMOTEAI_EARLY_SENTINEL" + String(repeating: "middle output ", count: 30_000) + "REMOTEAI_RECENT_TAIL"
        let preview = CLIMessageRenderPolicy.preview(source)
        XCTAssertTrue(preview.isLarge)
        XCTAssertTrue(preview.text.hasSuffix("REMOTEAI_RECENT_TAIL"))
        XCTAssertLessThanOrEqual(preview.text.count, 6_000)
        XCTAssertFalse(preview.text.contains("REMOTEAI_EARLY_SENTINEL"))
    }

    @MainActor
    func testDismissKeyboardCommitsCompositionAndPreservesDraftWithoutSending() {
        var draft = ""
        var submissions = 0
        let input = CLIComposerInput(text: Binding(get: { draft }, set: { draft = $0 }), submit: { submissions += 1 })
        let coordinator = input.makeCoordinator()
        let textView = UITextView()
        let controller = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        controller.view.addSubview(textView)
        textView.delegate = coordinator
        coordinator.textView = textView
        textView.becomeFirstResponder()
        textView.text = "运行中补充："
        textView.selectedRange = NSRange(location: textView.text.utf16.count, length: 0)
        textView.setMarkedText("保留草稿", selectedRange: NSRange(location: 4, length: 0))
        coordinator.dismissKeyboard()
        XCTAssertFalse(textView.isFirstResponder)
        XCTAssertNil(textView.markedTextRange)
        XCTAssertEqual(draft, "运行中补充：保留草稿")
        XCTAssertEqual(submissions, 0)
        textView.becomeFirstResponder()
        XCTAssertEqual(textView.text, draft)
    }

    @MainActor
    func testKeyboardSendReadsLastCharacterBeforeSubmitting() {
        var draft = "首条消"
        var submissions: [String] = []
        let input = CLIComposerInput(text: Binding(get: { draft }, set: { draft = $0 }), submit: { submissions.append(draft) })
        let view = UITextView()
        view.text = "首条消息"
        let insertNewline = input.makeCoordinator().textView(view, shouldChangeTextIn: NSRange(location: 4, length: 0), replacementText: "\n")
        XCTAssertFalse(insertNewline)
        XCTAssertEqual(submissions, ["首条消息"])
    }

    @MainActor
    func testButtonSendCommitsEditingBeforeCapturingAttempt() throws {
        final class FinishingEditor: UITextView {
            var finalText = ""

            override func resignFirstResponder() -> Bool {
                let wasEditing = isFirstResponder
                guard super.resignFirstResponder() else { return false }
                if wasEditing { text = finalText }
                return true
            }
        }

        let controller = UIViewController()
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let view = FinishingEditor()
        controller.view.addSubview(view)
        let editor = CLIComposerInput.Editor()
        editor.textView = view
        let draft = CLIComposerDraft()
        @MainActor
        func prepareAttempt() -> CLIComposerAttempt? {
            draft.prepareAttempt(committing: editor, retryingUpload: false) {
                CLIComposerPolicy.canSubmit(draft.text, online: true, busy: false)
            }
        }

        draft.text = "firstse"
        view.text = draft.text
        view.finalText = "firstsendcloudcode"
        XCTAssertTrue(view.becomeFirstResponder())

        let attempt = try XCTUnwrap(prepareAttempt())
        XCTAssertEqual(attempt.text, "firstsendcloudcode")
        XCTAssertFalse(view.isFirstResponder)
        draft.pendingSend = attempt
        XCTAssertTrue(draft.finish(accepted: true, state: .completed))
        XCTAssertEqual(draft.text, "")

        draft.text = "new draft after editing"
        XCTAssertEqual(prepareAttempt()?.text, "new draft after editing")

        XCTAssertTrue(view.becomeFirstResponder())
        view.finalText = " "
        XCTAssertNil(prepareAttempt(), "An edit that finishes with only whitespace must not send")
        XCTAssertEqual(draft.text, " ")
    }

    func testCLIComposerChecksOriginalAttemptAndProtectsNewInput() {
        let first = PendingAttachment(name: "first.txt", contentType: "text/plain", data: Data([1]))
        let second = PendingAttachment(name: "second.txt", contentType: "text/plain", data: Data([2]))
        let draft = CLIComposerDraft()
        draft.text = "首条消息"
        draft.attachments = [first]
        let original = draft.nextAttempt()
        draft.pendingSend = original
        XCTAssertFalse(draft.finish(accepted: false, state: .unknown))
        XCTAssertEqual(draft.nextAttempt(retryingUpload: true).id, original.id)
        draft.text = "新输入"
        XCTAssertNotEqual(draft.nextAttempt(retryingUpload: true).id, original.id)
        XCTAssertEqual(draft.nextAttempt(retryingUpload: true).text, "新输入")
        XCTAssertEqual(draft.nextAttempt().id, original.id)
        XCTAssertEqual(draft.nextAttempt().text, "首条消息")
        XCTAssertFalse(draft.settle(.completed))
        XCTAssertEqual(draft.text, "新输入")
        draft.pendingSend = draft.nextAttempt()
        draft.attachments = [second]
        XCTAssertEqual(draft.nextAttempt(retryingUpload: true).attachments, [second])
        XCTAssertFalse(draft.settle(.queued))
        XCTAssertEqual(draft.attachments, [second])
        draft.pendingSend = draft.nextAttempt()
        XCTAssertFalse(draft.finish(accepted: false, state: nil))
        XCTAssertNil(draft.pendingSend)
        XCTAssertEqual(draft.text, "新输入")
        draft.pendingSend = draft.nextAttempt()
        XCTAssertTrue(draft.finish(accepted: true, state: .completed))
        XCTAssertEqual(draft.text, "")
        XCTAssertTrue(draft.attachments.isEmpty)
        draft.text = "同一句话"
        draft.pendingSend = CLIComposerAttempt(id: UUID(), text: draft.text, attachments: [], ownsDraft: false)
        XCTAssertFalse(draft.settle(.completed))
        XCTAssertEqual(draft.text, "同一句话")
        XCTAssertNil(draft.pendingSend)
    }

    func testCLIBatchStatusWritePreservesExistingKeysAndSkipsOversizedRows() async throws {
        let cache = try SQLiteStore.inMemory()
        try await cache.putCLIStatuses(["kept": ["pid": .number(1)], "updated": ["pid": .number(2)]])
        try await cache.putCLIStatuses([
            "oversized": ["value": .string(String(repeating: "x", count: SQLiteStore.maxKVBytes + 1))],
            "updated": ["pid": .number(3)]
        ])
        let previous = try await cache.get([String: JSONValue].self, key: "cli.status.kept")
        let latest = try await cache.get([String: JSONValue].self, key: "cli.status.updated")
        let oversized = try await cache.get([String: JSONValue].self, key: "cli.status.oversized")
        XCTAssertEqual(previous?["pid"], .number(1))
        XCTAssertEqual(latest?["pid"], .number(3))
        XCTAssertNil(oversized)
    }

    func testProjectPathValidationAcceptsWindowsAbsolutePathsAndRejectsRelativePaths() {
        XCTAssertNil(CLIProjectPathValidator.errorMessage(for: ""))
        XCTAssertNil(CLIProjectPathValidator.errorMessage(for: "  D:\\Projects\\RemoteAI  "))
        XCTAssertNil(CLIProjectPathValidator.errorMessage(for: "\\\\server\\share\\RemoteAI"))
        XCTAssertEqual(CLIProjectPathValidator.normalizedPath("  D:\\Projects\\RemoteAI  "), "D:\\Projects\\RemoteAI")
        XCTAssertNotNil(CLIProjectPathValidator.errorMessage(for: "Projects\\RemoteAI"))
        XCTAssertNotNil(CLIProjectPathValidator.errorMessage(for: "D:Projects\\RemoteAI"))
        XCTAssertNotNil(CLIProjectPathValidator.errorMessage(for: "D:\\Projects\nRemoteAI"))
        XCTAssertNotNil(CLIProjectPathValidator.errorMessage(for: "\nD:\\Projects\\RemoteAI"))
        XCTAssertNotNil(CLIProjectPathValidator.errorMessage(for: "D:\\Projects\\RemoteAI\n"))
    }

    func testDesktopCreationRejectsOtherRuntimeAndMismatchedStation() {
        var item = CLIUpstream(id: "test", label: "test", host: "mock.local", models: ["test"],
            defaultModel: "test", credentialAvailable: true, health: "healthy", source: "nativecloud",
            editable: false, removable: false, availabilityReason: nil, cliKind: "codex", desktopKind: "codex")
        XCTAssertTrue(item.supportsDesktopCreation(runtimeId: "runtime.codex"))
        XCTAssertTrue(item.isSelectableForDesktopCreation(runtimeId: "runtime.codex"))
        XCTAssertFalse(item.supportsDesktopCreation(runtimeId: "runtime.cloudcode"))
        item.enabled = false
        XCTAssertFalse(item.isSelectableForDesktopCreation(runtimeId: "runtime.codex"))
        item.enabled = true
        let modelLessItem = CLIUpstream(id: "model-less", label: "model-less", host: "mock.local", models: [],
            defaultModel: nil, credentialAvailable: true, health: "healthy", source: "nativecloud",
            editable: false, removable: false, availabilityReason: nil, cliKind: "codex", desktopKind: "codex")
        XCTAssertFalse(modelLessItem.isSelectableForDesktopCreation(runtimeId: "runtime.codex"))
        item.desktopKind = "cloudcode"
        XCTAssertFalse(item.supportsDesktopCreation(runtimeId: "runtime.codex"))
        XCTAssertFalse(item.isSelectableForDesktopCreation(runtimeId: "runtime.codex"))
        XCTAssertFalse(item.supportsDesktopCreation(runtimeId: "runtime.cloudcode"))
    }

    func testUnifiedCatalogKeepsIdenticalUpstreamIDsOnTheirOwnRoutes() throws {
        func station(kind: String, slot: Int) -> CLIUpstream {
            var item = CLIUpstream(id: "shared-id", label: "Same station", host: "mock.local",
                models: ["model"], defaultModel: "model", credentialAvailable: true, health: "healthy",
                source: "nativecloud", editable: false, removable: false, availabilityReason: nil,
                cliKind: kind, desktopKind: kind)
            item.accounts = [CLIAccount(slot: slot, fingerprint: "key-\(kind)", label: "Key \(slot)", models: ["model"])]
            return item
        }
        let codex = RuntimeDescriptor(id: "runtime.codex", machineId: "mock", kind: .codex, name: "Codex")
        let claude = RuntimeDescriptor(id: "runtime.cloudcode", machineId: "mock", kind: .cloudcode, name: "Claude Code")
        let codexInstance = InstanceDescriptor(id: "codex.remoteai", runtimeId: codex.id, name: "Codex", subtitle: nil, config: [:])
        let claudeInstance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: claude.id, name: "Claude Code", subtitle: nil, config: [:])
        let codexRoute = try XCTUnwrap(CLICreateCatalogRoute(runtime: codex, instance: codexInstance))
        let claudeRoute = try XCTUnwrap(CLICreateCatalogRoute(runtime: claude, instance: claudeInstance))
        XCTAssertEqual(codexRoute.desktopKind, "codex")
        XCTAssertEqual(claudeRoute.desktopKind, "cloudcode")
        XCTAssertNil(CLICreateCatalogRoute(runtime: codex, instance: claudeInstance))
        XCTAssertNil(CLICreateCatalogRoute(runtime: claude, instance: codexInstance))

        let codexStation = station(kind: "codex", slot: 2)
        let claudeStation = station(kind: "cloudcode", slot: 5)
        let codexOption = try XCTUnwrap(codexRoute.options(from: [codexStation]).first)
        let claudeOption = try XCTUnwrap(claudeRoute.options(from: [claudeStation]).first)
        XCTAssertEqual(codexOption.id.upstreamId, claudeOption.id.upstreamId)
        XCTAssertNotEqual(codexOption.id, claudeOption.id)
        XCTAssertEqual(codexOption.selection(model: "model", accountFingerprint: "key-codex")?.accountSlot, 2)
        XCTAssertEqual(claudeOption.selection(model: "model", accountFingerprint: "key-cloudcode")?.accountSlot, 5)
        XCTAssertNil(codexOption.selection(model: "model", accountFingerprint: "key-cloudcode"))
        XCTAssertNil(claudeOption.selection(model: "missing-model", accountFingerprint: "key-cloudcode"))
        XCTAssertTrue(codexRoute.options(from: [claudeStation]).isEmpty)
        XCTAssertTrue(codexRoute.options(from: [codexStation, codexStation]).isEmpty)
    }

    func testCreateSelectionPreferenceRestoresKnownRouteWithoutGuessing() throws {
        func makeUpstream(_ id: String, active: Bool, accounts: [CLIAccount]? = nil) -> CLIUpstream {
            var item = CLIUpstream(id: id, label: id, host: "mock.local", models: ["model"],
                defaultModel: "model", credentialAvailable: true, health: "healthy", source: "nativecloud",
                editable: false, removable: false, availabilityReason: nil, cliKind: "codex", desktopKind: "codex")
            item.inUseByActiveSession = active
            item.accounts = accounts
            return item
        }

        let activeUpstream = makeUpstream("active", active: true)
        let inactiveUpstream = makeUpstream("inactive", active: false)
        let activeDefault = CLICreateSelectionPreferences.resolve(
            saved: nil, candidates: [inactiveUpstream, activeUpstream], runtimeId: "runtime.codex")
        XCTAssertEqual(activeDefault?.upstreamId, "active")
        XCTAssertEqual(activeDefault?.model, "model")

        let secondActiveUpstream = makeUpstream("second-active", active: true)
        XCTAssertNil(CLICreateSelectionPreferences.resolve(
            saved: nil, candidates: [activeUpstream, secondActiveUpstream], runtimeId: "runtime.codex"))

        let account = CLIAccount(slot: 2, fingerprint: "key-fingerprint", label: "Key 2", models: ["model"])
        let rememberedUpstream = makeUpstream("remembered", active: false, accounts: [account])
        let remembered = CLICreateSelectionPreference(
            upstreamId: "remembered", model: "model", accountFingerprint: "key-fingerprint")
        XCTAssertEqual(CLICreateSelectionPreferences.resolve(
            saved: remembered, candidates: [activeUpstream, rememberedUpstream], runtimeId: "runtime.codex"), remembered)
        XCTAssertEqual(CLICreateSelectionPreferences.resolve(
            saved: CLICreateSelectionPreference(upstreamId: "remembered", model: "model", accountFingerprint: nil),
            candidates: [rememberedUpstream], runtimeId: "runtime.codex")?.accountFingerprint, "key-fingerprint")
        XCTAssertNil(CLICreateSelectionPreferences.resolve(
            saved: CLICreateSelectionPreference(upstreamId: "removed", model: "model", accountFingerprint: nil),
            candidates: [activeUpstream], runtimeId: "runtime.codex"))
        XCTAssertNil(CLICreateSelectionPreferences.resolve(
            saved: CLICreateSelectionPreference(upstreamId: "remembered", model: "removed-model", accountFingerprint: nil),
            candidates: [activeUpstream, rememberedUpstream], runtimeId: "runtime.codex"))
        XCTAssertNil(CLICreateSelectionPreferences.resolve(
            saved: CLICreateSelectionPreference(upstreamId: "remembered", model: "model", accountFingerprint: "removed-key"),
            candidates: [activeUpstream, rememberedUpstream], runtimeId: "runtime.codex"))

        let suiteName = "CLICreateSelectionPreferencesTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        CLICreateSelectionPreferences.save(remembered, runtimeId: "runtime.codex", instanceId: "codex.remoteai", defaults: defaults)
        XCTAssertEqual(CLICreateSelectionPreferences.load(
            runtimeId: "runtime.codex", instanceId: "codex.remoteai", defaults: defaults), .saved(remembered))
        XCTAssertEqual(CLICreateSelectionPreferences.load(
            runtimeId: "runtime.codex", instanceId: "cloudcode.remoteai", defaults: defaults), .missing)
        let corruptKey = "cli-create-selection.runtime.codex.codex.remoteai"
        defaults.set(Data("not-json".utf8), forKey: corruptKey)
        let corruptData = CLICreateSelectionPreferences.load(
            runtimeId: "runtime.codex", instanceId: "codex.remoteai", defaults: defaults)
        XCTAssertEqual(corruptData, .invalid)
        XCTAssertNil(CLICreateSelectionPreferences.resolve(
            loaded: corruptData, candidates: [activeUpstream], runtimeId: "runtime.codex"))
        defaults.set("not-data", forKey: corruptKey)
        XCTAssertEqual(CLICreateSelectionPreferences.load(
            runtimeId: "runtime.codex", instanceId: "codex.remoteai", defaults: defaults), .invalid)
    }

    @MainActor
    func testManagedCLICreateForwardsResolvedSelectionAndRemembersOnlyAfterSuccess() async throws {
        let suiteName = "ManagedCLICreateFlowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let runtimeId = "runtime.codex"
        let instanceId = "codex.remoteai"
        let previous = CLICreateSelectionPreference(
            upstreamId: "active-upstream", model: "model-a", accountFingerprint: "restored-key-fingerprint")
        CLICreateSelectionPreferences.save(previous, runtimeId: runtimeId, instanceId: instanceId, defaults: defaults)

        let account = CLIAccount(slot: 2, fingerprint: "restored-key-fingerprint", label: "Key 2", models: ["model-a"])
        var upstream = CLIUpstream(id: "active-upstream", label: "Active", host: "mock.local", models: ["model-a"],
            defaultModel: "model-a", credentialAvailable: true, health: "healthy", source: "nativecloud",
            editable: false, removable: false, availabilityReason: nil, cliKind: "codex", desktopKind: "codex")
        upstream.inUseByActiveSession = true
        upstream.accounts = [account]
        let restored = try XCTUnwrap(CLICreateSelectionPreferences.resolve(
            loaded: CLICreateSelectionPreferences.load(runtimeId: runtimeId, instanceId: instanceId, defaults: defaults),
            candidates: [upstream], runtimeId: runtimeId))
        XCTAssertEqual(restored, CLICreateSelectionPreference(
            upstreamId: "active-upstream", model: "model-a", accountFingerprint: account.fingerprint))
        let selectedAccount = try XCTUnwrap(upstream.accounts?.first { $0.fingerprint == restored.accountFingerprint })
        let selection = CLICreateSessionSelection(
            upstreamId: restored.upstreamId, model: restored.model,
            accountSlot: selectedAccount.slot, accountFingerprint: restored.accountFingerprint)

        let transport = WorkbenchProbeTransport()
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: runtimeId, machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: instanceId, runtimeId: runtimeId, name: "Codex", subtitle: nil,
            config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
        let created = await CLICreateSessionFlow.createAndRemember(
            selection: selection, runtimeId: runtimeId, instanceId: instanceId, defaults: defaults,
            createSession: { request in
                await store.createSessionWithResult(
                    runtime: runtime, instance: instance, title: "Restored route", model: request.model,
                    reasoningEffort: "high", codexProjectPath: "D:\\CLI-Test", upstreamId: request.upstreamId,
                    cliPermissionMode: "desktop", cliAccountSlot: request.accountSlot,
                    cliAccountFingerprint: request.accountFingerprint)
            })

        XCTAssertNotNil(created)
        let commands = await transport.commands
        let command = try XCTUnwrap(commands.first { $0.action == "createSession" })
        XCTAssertEqual(command.payload["upstreamId"]?.stringValue, selection.upstreamId)
        XCTAssertEqual(command.payload["model"]?.stringValue, selection.model)
        XCTAssertEqual(command.payload["accountSlot"]?.intValue, 2)
        XCTAssertEqual(command.payload["accountFingerprint"]?.stringValue, account.fingerprint)
        XCTAssertEqual(CLICreateSelectionPreferences.load(
            runtimeId: runtimeId, instanceId: instanceId, defaults: defaults), .saved(selection.preference))
        await store.suspend()

        let failedTransport = WorkbenchProbeTransport(scenario: .commandFailure)
        try await failedTransport.connect()
        let failedStore = WorkspaceStore(transport: failedTransport, cache: try SQLiteStore.inMemory())
        failedStore.machine.state = .online
        let failedRuntime = RuntimeDescriptor(id: runtimeId, machineId: failedStore.machine.id, kind: .codex, name: "Codex")
        let failedInstance = InstanceDescriptor(id: instanceId, runtimeId: runtimeId, name: "Codex", subtitle: nil,
            config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
        let failedSelection = CLICreateSessionSelection(
            upstreamId: "not-created", model: "model-b", accountSlot: 1, accountFingerprint: "other-key-fingerprint")
        let failed = await CLICreateSessionFlow.createAndRemember(
            selection: failedSelection, runtimeId: runtimeId, instanceId: instanceId, defaults: defaults,
            createSession: { request in
                await failedStore.createSessionWithResult(
                    runtime: failedRuntime, instance: failedInstance, title: "Should not persist", model: request.model,
                    reasoningEffort: "high", codexProjectPath: "D:\\CLI-Test", upstreamId: request.upstreamId,
                    cliPermissionMode: "desktop", cliAccountSlot: request.accountSlot,
                    cliAccountFingerprint: request.accountFingerprint)
            })

        XCTAssertNil(failed)
        let wrongRoute = await CLICreateSessionFlow.createAndRemember(
            selection: failedSelection, runtimeId: runtimeId, instanceId: instanceId, defaults: defaults,
            createSession: { _ in
                SessionDescriptor(id: "other-session", instanceId: "cloudcode.remoteai", title: "Other",
                                  state: .idle, updatedAt: Date())
            })
        XCTAssertNil(wrongRoute)
        XCTAssertEqual(CLICreateSelectionPreferences.load(
            runtimeId: runtimeId, instanceId: instanceId, defaults: defaults), .saved(selection.preference))
        let failedCommands = await failedTransport.commands
        XCTAssertEqual(failedCommands.filter { $0.action == "createSession" }.count, 1)
        await failedStore.suspend()
    }

    func testLiveDirectoryCollectsWindowAfterFiftySubtasksWithoutLoadingHistory() async throws {
        let now = Date()
        let rows = (0...50).map { index in
            ServerSession(sessionId: "row-\(index)", runtimeId: "runtime.codex", instanceId: "codex.observed-test",
                externalId: nil, title: "Test", canonicalUrl: nil, status: "idle",
                metadata: ["sessionScope": .string(index == 50 ? "current" : "subtask")],
                createdAt: now, updatedAt: now, lastVisited: now)
        }
        for legacy in [false, true] {
            let transport = WorkbenchProbeTransport(liveSessionOverride: rows, legacyDirectory: legacy)
            let directory = try await transport.listSessions(machineId: "my-pc", runtimeId: "runtime.codex",
                instanceId: "codex.observed-test", limit: 50, liveOnly: true)
            XCTAssertEqual(directory.map(\.id), rows.map(\.sessionId))
            let requests = await transport.commands
            XCTAssertEqual(requests.count, 2)
            XCTAssertTrue(requests.allSatisfy { $0.action == "listSessions" && $0.payload["liveOnly"]?.boolValue == true })
            XCTAssertEqual(requests.last?.payload["liveAfter"]?.stringValue, legacy ? nil : "row-49")
        }
    }

    func testFreshPushSuppressesStatusPollAndQuietGapRequiresLightStatusOnly() {
        let now = Date()
        XCTAssertFalse(CLIWorkbenchPolicy.needsStatusSync(lastObservedAt: now.addingTimeInterval(-30), now: now))
        XCTAssertTrue(CLIWorkbenchPolicy.needsStatusSync(lastObservedAt: now, lastRequestedAt: now.addingTimeInterval(-180), now: now))
        XCTAssertTrue(CLIWorkbenchPolicy.needsStatusSync(lastObservedAt: now.addingTimeInterval(-100), now: now))
        XCTAssertTrue(CLIWorkbenchPolicy.needsStatusSync(lastObservedAt: nil, now: now))
    }

    @MainActor
    func testHomeRefreshListsBothCLIsWithoutAutoFocusOrHistoryFetch() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = WorkbenchProbeTransport()
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: cache)
        let key = "remoteai.focusedCLI.\(store.machine.id)"
        UserDefaults.standard.removeObject(forKey: key)
        defer { UserDefaults.standard.removeObject(forKey: key) }
        store.machine.state = .online
        store.runtimes = [RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id, kind: .cloudcode, name: "Cloud Code"),
                          RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")]
        // Remembered focus must never bypass discovery of other running CLIs.
        UserDefaults.standard.set("cloud-workbench", forKey: key)
        await store.refreshCLIWorkbench()
        XCTAssertNil(store.focusedCLISessionId)
        XCTAssertTrue(store.sessions.contains { $0.id == "cloud-workbench" })
        XCTAssertTrue(store.sessions.contains { $0.id == "native-cli" })
        XCTAssertFalse(store.sessions.contains { $0.id.hasPrefix("cloud-history-") })
        let lists = await transport.commands.filter { $0.action == "listSessions" }
        XCTAssertEqual(Set(lists.map(\.runtimeId)), ["runtime.cloudcode", "runtime.codex"])
        XCTAssertTrue(lists.allSatisfy { $0.payload["limit"]?.intValue == 50 && $0.payload["liveOnly"]?.boolValue == true })
        await store.refreshCLIWorkbench()
        let after = await transport.commands
        XCTAssertEqual(after.filter { $0.action == "listSessions" }.count, lists.count * 2)
        XCTAssertFalse(after.contains { $0.action == "getSessionStatus" || $0.action == "getHistory" })
        XCTAssertFalse(after.contains { ["sendMessage", "createSession", "listCLIUpstreams"].contains($0.action) })
        await store.suspend()
    }

    @MainActor
    func testOverlappingHomeRefreshRepeatsDirectoryReadAfterFirstSnapshot() async throws {
        let transport = DelayedCLIDirectoryTransport(directoryInstanceId: "codex.remoteai")
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        try await transport.connect()
        store.machine.state = .online
        store.runtimes = [RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")]
        await transport.pauseNextList()

        let firstRefresh = Task { @MainActor in await store.refreshCLIWorkbench() }
        for _ in 0..<100 {
            if await transport.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let firstRequestPaused = await transport.paused
        XCTAssertTrue(firstRequestPaused, "The first live directory read must be in flight")

        let secondRefresh = Task { @MainActor in await store.refreshCLIWorkbench() }
        for _ in 0..<100 {
            if store.cliWorkbenchRefreshRequested { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(store.cliWorkbenchRefreshRequested, "The overlapping refresh must be queued before releasing the first read")
        await transport.setHistoryCount(2)
        await transport.releaseList()
        await firstRefresh.value
        await secondRefresh.value

        let listCount = await transport.listCount
        let completedCountsAtStart = await transport.listRequestCompletionCounts
        XCTAssertEqual(listCount, 2)
        XCTAssertEqual(completedCountsAtStart, [0, 1], "The second directory read must start after the first completes")
        if case let .verified(inventory) = store.cliWorkbenchInventory {
            XCTAssertEqual(inventory["codex.remoteai"], Set(["history-0", "history-1"]))
        } else {
            XCTFail("The final live directory snapshot must be verified")
        }
        await store.suspend()
    }

    @MainActor
    func testQueuedHomeRefreshSurvivesOnlineWorkbenchInvalidation() async throws {
        let transport = DelayedCLIDirectoryTransport(directoryInstanceId: "codex.remoteai")
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        try await transport.connect()
        store.machine.state = .online
        store.runtimes = [RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")]
        await transport.pauseNextList()

        let firstRefresh = Task { @MainActor in await store.refreshCLIWorkbench() }
        for _ in 0..<100 {
            if await transport.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let firstRequestPaused = await transport.paused
        XCTAssertTrue(firstRequestPaused, "The first live directory read must be in flight")

        let secondRefresh = Task { @MainActor in await store.refreshCLIWorkbench() }
        for _ in 0..<100 {
            if store.cliWorkbenchRefreshRequested { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(store.cliWorkbenchRefreshRequested, "The second refresh must be queued before invalidation")

        await transport.setHistoryCount(2)
        store.machine = MachineMetadata(id: "replacement-machine", name: "Replacement", state: .online)
        store.runtimes = [RuntimeDescriptor(id: "runtime.codex", machineId: "replacement-machine", kind: .codex, name: "Codex")]
        XCTAssertTrue(store.cliWorkbenchRefreshRequested, "Online invalidation must preserve the queued refresh")
        await transport.releaseList()
        await firstRefresh.value
        await secondRefresh.value

        let listCount = await transport.listCount
        XCTAssertEqual(listCount, 2)
        if case let .verified(inventory) = store.cliWorkbenchInventory {
            XCTAssertEqual(inventory["codex.remoteai"], Set(["history-0", "history-1"]))
        } else {
            XCTFail("The post-invalidation directory snapshot must be verified")
        }
        await store.suspend()
    }

    @MainActor
    func testQueuedHomeRefreshIsDiscardedWhenWorkbenchGoesOffline() async throws {
        let transport = DelayedCLIDirectoryTransport(directoryInstanceId: "codex.remoteai")
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        try await transport.connect()
        store.machine.state = .online
        store.runtimes = [RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")]
        await transport.pauseNextList()

        let firstRefresh = Task { @MainActor in await store.refreshCLIWorkbench() }
        for _ in 0..<100 {
            if await transport.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let firstRequestPaused = await transport.paused
        XCTAssertTrue(firstRequestPaused, "The first live directory read must be in flight")

        let secondRefresh = Task { @MainActor in await store.refreshCLIWorkbench() }
        for _ in 0..<100 {
            if store.cliWorkbenchRefreshRequested { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(store.cliWorkbenchRefreshRequested, "The second refresh must be queued before disconnect")

        store.machine.state = .offline
        XCTAssertFalse(store.cliWorkbenchRefreshRequested, "Going offline must discard the queued refresh")
        await transport.releaseList()
        await firstRefresh.value
        await secondRefresh.value

        let listCount = await transport.listCount
        XCTAssertEqual(listCount, 1, "An offline workbench must not issue another directory read")
        XCTAssertFalse(store.cliWorkbenchRefreshRequested)
        await store.suspend()
    }

    @MainActor
    func testHomeRechecksLiveDirectoryForReactivatedHistoryAndWindowCount() async throws {
        let mock = MockTransport(historyCount: 0, cliMobile: true)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        await store.refreshCLIWorkbench()
        let instanceID = "codex.observed-fixture"
        XCTAssertTrue(store.currentCLIWorkbenchSessions.contains { $0.id == "cloud-workbench" })
        let live = try XCTUnwrap(store.currentCLIWorkbenchSessions.first { $0.id == "native-cli" })
        let metadata = try XCTUnwrap(live.cliMetadata)
        store.sessions.append(SessionDescriptor(id: "cached-only", instanceId: instanceID, title: "Cached", state: .idle,
            updatedAt: .distantPast, cliMetadata: ["sessionScope": .string("history")]))
        let before = await mock.actionAttemptCount("listSessions")
        for index in 0..<2 {
            let event = RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: Int64(1201 + index),
                machineId: store.machine.id, runtimeId: "runtime.codex", instanceId: instanceID,
                sessionId: index == 0 ? "cached-only" : nil, type: index == 0 ? "CLI_STATUS" : "INSTANCE_UPDATED",
                payload: index == 0 ? metadata : ["activeProcessCount": .number(2)], createdAt: Date())
            await mock.injectEvent(event, deliverLive: true)
            for _ in 0..<100 {
                if await mock.actionAttemptCount("listSessions") >= before + index + 1 { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let count = await mock.actionAttemptCount("listSessions")
            XCTAssertEqual(count, before + index + 1)
        }
        XCTAssertFalse(store.currentCLIWorkbenchSessions.contains { $0.id == "cached-only" })
        let sends = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(sends, 0)
        await store.suspend()
    }

    @MainActor
    func testColdHomeShowsOnlyTheFourSessionsConfirmedByLiveDirectories() async throws {
        let now = Date()
        func row(_ id: String, runtimeId: String, instanceId: String, pid: Int) -> ServerSession {
            ServerSession(sessionId: id, runtimeId: runtimeId, instanceId: instanceId, externalId: nil,
                title: id, canonicalUrl: nil, status: "idle", metadata: [
                    "processAlive": .bool(true), "pid": .number(Double(pid)), "stale": .bool(false),
                    "processStartedAt": .string(RemoteAIDate.string(now.addingTimeInterval(-300))),
                    "cliMobile": .bool(true),
                    "sessionScope": .string("current"), "nativeRole": .string("primary"),
                    "controlMode": .string(runtimeId == "runtime.codex" ? "native-queue" : "native-inbox"),
                    "lastObservedAt": .string(RemoteAIDate.string(now))
                ], createdAt: now, updatedAt: now, lastVisited: now)
        }
        let liveRows = [
            row("cloud-live-1", runtimeId: "runtime.cloudcode", instanceId: "cloudcode.observed-fixture", pid: 1201),
            row("cloud-live-2", runtimeId: "runtime.cloudcode", instanceId: "cloudcode.observed-fixture", pid: 1201),
            row("codex-live-1", runtimeId: "runtime.codex", instanceId: "codex.observed-fixture", pid: 1202),
            row("codex-live-2", runtimeId: "runtime.codex", instanceId: "codex.observed-fixture", pid: 1202)
        ]
        let transport = WorkbenchProbeTransport(liveSessionOverride: liveRows)
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        store.runtimes = [
            RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id, kind: .cloudcode, name: "Cloud Code"),
            RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        ]
        let staleRows = (0..<3).map { index in
            SessionDescriptor(id: "cached-cloud-\(index)", instanceId: "cloudcode.observed-fixture", title: "Cached Cloud \(index)", state: .idle, updatedAt: now,
                cliMetadata: ["processAlive": .bool(true), "pid": .number(1201), "stale": .bool(false), "sessionScope": .string("current")])
        } + (0..<3).map { index in
            SessionDescriptor(id: "cached-codex-\(index)", instanceId: "codex.observed-fixture", title: "Cached Codex \(index)", state: .idle, updatedAt: now,
                cliMetadata: ["processAlive": .bool(true), "pid": .number(1202), "stale": .bool(false), "sessionScope": .string("current")])
        }
        store.sessions = staleRows
        XCTAssertEqual(store.sessions.count, 6)
        XCTAssertTrue(store.currentCLIWorkbenchSessions.isEmpty, "Cached process flags cannot populate the live home count")
        XCTAssertEqual(store.confirmedCLISection(.current, for: staleRows[0]), .history)
        XCTAssertEqual(store.confirmedCLISection(.related, for: staleRows[0]), .history)
        XCTAssertEqual(store.confirmedCLISection(.subtask, for: staleRows[0]), .history)
        XCTAssertEqual(store.confirmedCLISection(.managed, for: staleRows[0]), .managed)

        await store.refreshCLIWorkbench()

        XCTAssertEqual(store.currentCLIWorkbenchSessions.count, 4)
        XCTAssertEqual(Set(store.currentCLIWorkbenchSessions.map(\.id)), Set(liveRows.map(\.sessionId)))
        XCTAssertEqual(store.cliWorkbenchInventory, .verified([
            "cloudcode.observed-fixture": Set(["cloud-live-1", "cloud-live-2"]),
            "codex.observed-fixture": Set(["codex-live-1", "codex-live-2"]),
            "cloudcode.remoteai": [], "codex.remoteai": []
        ]))
        let live = try XCTUnwrap(store.currentCLIWorkbenchSessions.first)
        XCTAssertEqual(store.confirmedCLISection(.current, for: live), .current)
        XCTAssertEqual(store.confirmedCLISection(.related, for: live), .related)
        XCTAssertEqual(store.confirmedCLISection(.subtask, for: live), .subtask)
        XCTAssertEqual(store.confirmedCLISection(.current, for: staleRows[0]), .history)
        store.machine.state = .offline
        XCTAssertEqual(store.confirmedCLISection(.current, for: live), .history)
        XCTAssertEqual(store.confirmedCLISection(.subtask, for: live), .history)
        store.machine.state = .online
        XCTAssertEqual(store.confirmedCLISection(.related, for: live), .history)
        await store.refreshCLIWorkbench()
        XCTAssertEqual(store.confirmedCLISection(.current, for: live), .current)
        await store.suspend()
    }

    func testCLITranscriptCacheRetainsOnlyRecentMessagesAndLeavesWebHistoryAlone() async throws {
        let cache = try SQLiteStore.inMemory()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let cliMessages = (0..<(SQLiteStore.cliMessageRetentionLimit + 30)).map { index in
            ChatMessage(id: "cli-\(index)", sessionId: "cli-session", sequence: Int64(index), role: .assistant,
                kind: .text, text: "CLI \(index)", toolName: nil, toolStatus: nil, detail: nil,
                createdAt: base.addingTimeInterval(Double(index)))
        }
        let webMessages = (0..<(SQLiteStore.cliMessageRetentionLimit + 30)).map { index in
            ChatMessage(id: "web-\(index)", sessionId: "web-session", sequence: Int64(index), role: .assistant,
                kind: .text, text: "Web \(index)", toolName: nil, toolStatus: nil, detail: nil,
                createdAt: base.addingTimeInterval(Double(index)))
        }

        try await cache.upsertCLIMessages(cliMessages)
        try await cache.upsertMessages(webMessages)

        let cliCount = try await cache.messageCount(sessionId: "cli-session")
        let webCount = try await cache.messageCount(sessionId: "web-session")
        XCTAssertEqual(cliCount, SQLiteStore.cliMessageRetentionLimit)
        XCTAssertEqual(webCount, webMessages.count)
        let retained = try await cache.recentMessages(sessionId: "cli-session", limit: 500)
        XCTAssertEqual(retained.first?.id, "cli-50")
        XCTAssertEqual(retained.last?.id, "cli-\(SQLiteStore.cliMessageRetentionLimit + 29)")
        XCTAssertEqual(retained.count, 100)
        let oldest = try XCTUnwrap(retained.first)
        let older = try await cache.messagesBefore(sessionId: "cli-session", before: oldest.cursor, limit: 500)
        XCTAssertEqual(older.map(\.id), (30..<50).map { "cli-\($0)" })
    }

    @MainActor
    func testNativeCLIStartupWaitsForInputChannelBeforeSendingFirstMessage() async throws {
        let now = Date()
        let sessionId = "native-starting-session"
        func status(_ mode: String, at: Date) -> [String: JSONValue] {
            ["sessionId": .string(sessionId), "desktopNative": .bool(true), "processAlive": .bool(true),
             "stale": .bool(false), "pid": .number(1550),
             "processStartedAt": .string(RemoteAIDate.string(now.addingTimeInterval(-60))),
             "sessionScope": .string("current"),
             "nativeRole": .string("primary"), "controlMode": .string(mode),
             "cliState": .string("initializing"), "lastObservedAt": .string(RemoteAIDate.string(at))]
        }
        let transport = WorkbenchProbeTransport(nativeStatusSnapshots: [
            status("native-starting", at: now), status("native-inbox", at: now.addingTimeInterval(1))
        ])
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id, kind: .cloudcode, name: "Cloud Code")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id, name: "Cloud Code", subtitle: nil,
            config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
        store.runtimes = [runtime]
        store.instances = [instance]
        let session = SessionDescriptor(id: sessionId, instanceId: instance.id, title: "New CLI", state: .idle,
            updatedAt: now, cliMetadata: status("native-starting", at: now))
        store.sessions = [session]
        store.cliStatus[sessionId] = status("native-starting", at: now)

        let ready = await store.waitForNativeCLIInputReady(runtime: runtime, instance: instance, sessionId: sessionId, maxPolls: 3)
        XCTAssertTrue(ready)
        let accepted = await store.send(text: "首次消息", runtimeId: runtime.id, instanceId: instance.id,
            sessionId: sessionId, commandId: UUID())
        XCTAssertTrue(accepted)
        let commands = await transport.commands
        XCTAssertEqual(commands.filter { $0.action == "getSessionStatus" }.count, 2)
        XCTAssertEqual(commands.filter { $0.action == "sendMessage" }.count, 1)
        let budgets = await transport.statusProbeBudgets
        XCTAssertEqual(budgets.count, 2)
        if budgets.count == 2 {
            XCTAssertLessThanOrEqual(budgets[0], 12_000_000_000)
            XCTAssertLessThan(budgets[1], budgets[0], "The second poll must use the remaining budget")
        }
        await store.suspend()
    }

    @MainActor
    func testCLIInputStatusDoesNotWaitForEarlierSendReceipts() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = WorkbenchProbeTransport(nativeStatusSnapshots: [[
            "sessionId": .string("s"), "controlMode": .string("native-inbox"),
        ]])
        let store = WorkspaceStore(transport: transport, cache: cache)
        try await transport.connect()
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id,
            kind: .cloudcode, name: "Claude Code")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
        let waiting = RemoteCommand.make(machineId: store.machine.id, runtimeId: runtime.id,
            instanceId: instance.id, sessionId: "s", action: "sendMessage", payload: ["text": .string("earlier")])
        let key = "pending.command.\(store.machine.id).\(waiting.commandId.uuidString.lowercased())"
        try await cache.put(waiting, key: key)

        let refreshed = await store.refreshCLIInputStatus(runtime: runtime, instance: instance, sessionId: "s")
        let commands = await transport.commands
        let budgets = await transport.statusProbeBudgets
        let pending = try await cache.get(RemoteCommand.self, key: key)
        XCTAssertTrue(refreshed)
        XCTAssertEqual(store.cliStatus["s"]?["controlMode"], .string("native-inbox"))
        XCTAssertEqual(commands.map(\.action), ["getSessionStatus"])
        XCTAssertEqual(commands.first?.sessionId, "s")
        XCTAssertEqual(budgets, [8_000_000_000])
        XCTAssertEqual(pending?.commandId, waiting.commandId, "Status-only reads must leave earlier receipts intact")
        await store.suspend()
    }

    @MainActor
    func testCLIStartupStopsOnFirstFailedStatusWithoutSubmitting() async throws {
        let transport = CLIReceiptTransport(status: "UNKNOWN", queryError: .timeout)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
        store.cliStatus["s"] = ["desktopNative": .bool(true), "controlMode": .string("native-starting")]
        let ready = await store.waitForNativeCLIInputReady(runtime: runtime, instance: instance, sessionId: "s", maxPolls: 3)
        XCTAssertFalse(ready)
        let actions = await transport.actions
        XCTAssertEqual(actions, ["getSessionStatus"])
        await store.suspend()
    }

    @MainActor
    func testManagedCloudCodeCreationForwardsDesktopEffortAndSelection() async throws {
        let transport = WorkbenchProbeTransport()
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id,
            kind: .cloudcode, name: "Cloud Code")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id,
            name: "Cloud Code", subtitle: nil,
            config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
        store.runtimes = [runtime]
        store.instances = [instance]

        let accountFingerprint = String(repeating: "a", count: 64)
        let created = await store.createSessionWithResult(
            runtime: runtime, instance: instance, title: "Native desktop draft",
            model: "deepseek-v4.1-flash-free", reasoningEffort: "max",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "nativecloud-provider",
            cliPermissionMode: "desktop", cliAccountSlot: 1,
            cliAccountFingerprint: accountFingerprint)

        XCTAssertNotNil(created)
        let commands = await transport.commands
        let command = try XCTUnwrap(commands.first { $0.action == "createSession" })
        XCTAssertEqual(command.payload["upstreamId"]?.stringValue, "nativecloud-provider")
        XCTAssertEqual(command.payload["model"]?.stringValue, "deepseek-v4.1-flash-free")
        XCTAssertEqual(command.payload["reasoningEffort"]?.stringValue, "max")
        XCTAssertEqual(command.payload["permissionMode"]?.stringValue, "desktop")
        XCTAssertEqual(command.payload["accountSlot"]?.intValue, 1)
        XCTAssertEqual(command.payload["accountFingerprint"]?.stringValue, accountFingerprint)
        await store.suspend()
        let createdId = try XCTUnwrap(created?.id)
        let cachedSessions: [SessionDescriptor]? = try await store.cache.get([SessionDescriptor].self, key: "sessions")
        XCTAssertEqual(cachedSessions?.filter { $0.id == createdId }.count, 1)
    }

    @MainActor
    func testCloudCodePhoneApprovalDoesNotReplayAnUnconfirmedDesktopCreate() async throws {
        let transport = WorkbenchProbeTransport()
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id,
            kind: .cloudcode, name: "Cloud Code")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id,
            name: "Cloud Code", subtitle: nil, config: ["cliMobile": .bool(true)])
        store.runtimes = [runtime]
        store.instances = [instance]
        let fingerprint = String(repeating: "a", count: 64)
        func create(_ title: String, onPhone: Bool) async -> SessionDescriptor? {
            await store.createSessionWithResult(
                runtime: runtime, instance: instance, title: title, model: "test-model", reasoningEffort: "high",
                codexProjectPath: "D:\\CLI-Test", upstreamId: "nativecloud-provider",
                cliPermissionMode: onPhone ? "read-only" : "desktop", cliAccountSlot: 2,
                cliAccountFingerprint: fingerprint, cliApproveOnPhone: onPhone)
        }

        await transport.loseNextCreateReply(.timeout)
        let lostReply = await create("Unconfirmed desktop", onPhone: false)
        XCTAssertNil(lostReply)
        let blocked = await create("Unconfirmed desktop", onPhone: true)
        XCTAssertNil(blocked)
        XCTAssertEqual(store.errors[instance.id], "上一次创建尚未确认。请先核对会话列表，或切回原来的确认方式重试。")
        let beforeRetry = await transport.commands.filter { $0.action == "createSession" }
        XCTAssertEqual(beforeRetry.count, 1)

        let resolvedDesktop = await create("Unconfirmed desktop", onPhone: false)
        XCTAssertNotNil(resolvedDesktop)
        let newPhoneSession = await create("New on phone", onPhone: true)
        XCTAssertNotNil(newPhoneSession)
        let creates = await transport.commands.filter { $0.action == "createSession" }
        XCTAssertEqual(creates.count, 3)
        let first = try XCTUnwrap(creates.first)
        let retry = try XCTUnwrap(creates.dropFirst().first)
        let phone = try XCTUnwrap(creates.last)
        XCTAssertEqual(first.commandId, retry.commandId)
        XCTAssertNil(first.payload["nativeDesktop"])
        XCTAssertEqual(first.payload["reasoningEffort"]?.stringValue, "high")
        XCTAssertEqual(phone.payload["nativeDesktop"]?.boolValue, false)
        XCTAssertEqual(phone.payload["permissionMode"]?.stringValue, "read-only")
        XCTAssertEqual(phone.payload["upstreamId"]?.stringValue, "nativecloud-provider")
        XCTAssertEqual(phone.payload["model"]?.stringValue, "test-model")
        XCTAssertEqual(phone.payload["accountSlot"]?.intValue, 2)
        XCTAssertEqual(phone.payload["accountFingerprint"]?.stringValue, fingerprint)
        XCTAssertNil(phone.payload["reasoningEffort"])
        await store.suspend()
    }

    @MainActor
    func testSuspendDrainsInFlightSessionDeletionBeforeMetadataSnapshot() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: transport, cache: cache)
        let started = await store.start()
        XCTAssertTrue(started)
        let metadataGate = TranscriptCacheReadGate()
        store.metadataPersistenceBarrierForTesting = { await metadataGate.pause() }

        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id,
            kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.suspend-regression", runtimeId: runtime.id,
            name: "Codex", subtitle: nil, config: ["cliMobile": .bool(true)])
        store.runtimes = [runtime]
        store.instances = [instance]
        store.sessions = ["deleted", "retained"].map {
            SessionDescriptor(id: $0, instanceId: instance.id, title: $0, state: .idle, updatedAt: Date())
        }
        try await cache.put(store.sessions, key: "sessions")

        await transport.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201,
            machineId: store.machine.id, runtimeId: runtime.id, instanceId: instance.id,
            sessionId: "deleted", type: "SESSION_DELETED", payload: [:], createdAt: Date()), deliverLive: true)
        for _ in 0..<100 {
            if !store.sessions.contains(where: { $0.id == "deleted" }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(store.sessions.contains { $0.id == "deleted" }, "The deletion event must be in flight before suspension")

        let suspension = Task { await store.suspend() }
        for _ in 0..<100 {
            if await metadataGate.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let writePaused = await metadataGate.paused
        XCTAssertTrue(writePaused, "The session deletion must reach metadata persistence before suspension")
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.machine.state, .online, "Suspension must wait for the in-flight metadata write")
        await metadataGate.release()
        let persistenceSucceeded = await suspension.value
        XCTAssertTrue(persistenceSucceeded)
        let cachedSessions: [SessionDescriptor]? = try await cache.get([SessionDescriptor].self, key: "sessions")
        XCTAssertEqual(cachedSessions?.map(\.id), ["retained"])
    }

    @MainActor
    func testSuspendReportsMetadataPersistenceFailure() async throws {
        let transport = WorkbenchProbeTransport()
        try await transport.connect()
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id,
            kind: .cloudcode, name: "Cloud Code")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id,
            name: "Cloud Code", subtitle: nil, config: ["cliMobile": .bool(true)])
        store.runtimes = [runtime]
        store.instances = [instance]
        let metadataGate = TranscriptCacheReadGate()
        store.metadataPersistenceBarrierForTesting = { await metadataGate.pause() }
        store.cacheWriteFailureForTesting = { $0 == "sessions" ? StoreError.valueTooLarge : nil }

        let created = await store.createSessionWithResult(runtime: runtime, instance: instance,
            title: "metadata-write-failure", upstreamId: "provider-a")
        let createdSession = try XCTUnwrap(created)
        for _ in 0..<100 {
            if await metadataGate.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let metadataWritePaused = await metadataGate.paused
        XCTAssertTrue(metadataWritePaused)

        let suspension = Task { await store.suspend() }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(store.machine.state, .online, "Suspension must wait for the failed metadata write to finish")
        await metadataGate.release()
        let persistenceSucceeded = await suspension.value
        XCTAssertFalse(persistenceSucceeded)
        let cachedSessions: [SessionDescriptor]? = try await cache.get([SessionDescriptor].self, key: "sessions")
        XCTAssertFalse(cachedSessions?.contains { $0.id == createdSession.id } == true)
    }

    @MainActor
    func testCreateSessionRetainsConfirmedResponseAcrossOfflineTransition() async throws {
        let transport = WorkbenchProbeTransport()
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id,
            kind: .cloudcode, name: "Cloud Code")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id,
            name: "Cloud Code", subtitle: nil,
            config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
        store.runtimes = [runtime]
        store.instances = [instance]
        let title = "Offline response draft"
        await transport.setResponseDelay(action: "createSession", nanoseconds: 500_000_000)

        async let createResult = store.createSessionWithResult(
            runtime: runtime, instance: instance, title: title,
            model: "deepseek-v4.1-flash-free", reasoningEffort: "high",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "provider-a")
        var remoteSessions: [SessionDescriptor] = []
        for _ in 0..<100 {
            remoteSessions = try await transport.serverSessions(
                machineId: store.machine.id, runtimeId: runtime.id, instanceId: instance.id)
            if remoteSessions.contains(where: { $0.title == title }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(remoteSessions.contains { $0.title == title },
                      "The server must commit the session while its response is delayed")

        store.machine.state = .offline
        let created = await createResult
        let committed = try XCTUnwrap(remoteSessions.first { $0.title == title })
        XCTAssertEqual(created?.id, committed.id)
        XCTAssertTrue(store.sessions.contains { $0.id == committed.id })
        XCTAssertNil(store.errors[instance.id])

        let commandsBeforeReconnect = await transport.commands
        let createCommand = try XCTUnwrap(commandsBeforeReconnect.first { $0.action == "createSession" })
        XCTAssertEqual(commandsBeforeReconnect.filter { $0.action == "createSession" }.count, 1)

        store.machine.state = .online
        await store.refreshSessions(runtime: runtime, instance: instance)
        XCTAssertEqual(store.sessions.filter { $0.id == committed.id }.count, 1)

        let replay = try await transport.execute(createCommand)
        XCTAssertEqual(replay.idempotentReplay, true)
        let remoteAfterReplay = try await transport.serverSessions(
            machineId: store.machine.id, runtimeId: runtime.id, instanceId: instance.id)
        XCTAssertEqual(remoteAfterReplay.filter { $0.title == title }.count, 1)
        let commandsAfterReplay = await transport.commands
        let createCommands = commandsAfterReplay.filter { $0.action == "createSession" }
        XCTAssertEqual(createCommands.map(\.commandId), [createCommand.commandId, createCommand.commandId])
        await store.suspend()
    }

    @MainActor
    func testCLICreateLostReplyReusesCommittedWindowOnExplicitRetry() async throws {
        for failure in [TransportError.offline, .malformedData, .remote("ALREADY_EXECUTED", "Command is still executing")] {
            let transport = WorkbenchProbeTransport()
            try await transport.connect()
            let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
            store.machine.state = .online
            let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id, kind: .cloudcode, name: "Cloud Code")
            let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id, name: "Cloud Code", subtitle: nil,
                config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
            let title = "Lost creation receipt"
            await transport.loseNextCreateReply(failure)
            let first = await store.createSessionWithResult(runtime: runtime, instance: instance, title: title, upstreamId: "provider-a")
            XCTAssertNil(first)
            let initialRequests = await transport.commands.filter { $0.action == "createSession" }
            XCTAssertEqual(initialRequests.count, 1)
            XCTAssertTrue(store.errors[instance.id]?.contains("沿用原编号") == true)
            let retry = await store.createSessionWithResult(runtime: runtime, instance: instance, title: title, upstreamId: "provider-a")
            let created = try XCTUnwrap(retry)
            let requests = await transport.commands.filter { $0.action == "createSession" }
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(Set(requests.map(\.commandId)).count, 1)
            let rows = try await transport.serverSessions(machineId: store.machine.id, runtimeId: runtime.id, instanceId: instance.id)
            XCTAssertEqual(rows.filter { $0.title == title }.map(\.id), [created.id])
            await store.suspend()
        }
    }

    @MainActor
    func testChangingSelectedAccountAfterUnknownCreateUsesNewIdempotencyKey() async throws {
        let transport = WorkbenchProbeTransport(scenario: .malformedCreateReplyAfterCommit)
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id,
            kind: .cloudcode, name: "Cloud Code")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id,
            name: "Cloud Code", subtitle: nil,
            config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
        store.runtimes = [runtime]
        store.instances = [instance]

        let firstFingerprint = String(repeating: "a", count: 64)
        let secondFingerprint = String(repeating: "b", count: 64)
        let firstAttempt = await store.createSessionWithResult(
            runtime: runtime, instance: instance, title: "Account retry",
            model: "deepseek-v4.1-flash-free", reasoningEffort: "high",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "provider-a",
            cliPermissionMode: "desktop", cliAccountSlot: 1,
            cliAccountFingerprint: firstFingerprint)
        XCTAssertNil(firstAttempt, "The first response is intentionally ambiguous")

        let changedAccountAttempt = await store.createSessionWithResult(
            runtime: runtime, instance: instance, title: "Account retry",
            model: "deepseek-v4.1-flash-free", reasoningEffort: "high",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "provider-a",
            cliPermissionMode: "desktop", cliAccountSlot: 2,
            cliAccountFingerprint: secondFingerprint)
        XCTAssertNil(changedAccountAttempt, "The changed request gets its own ambiguous result")

        let sameAccountRetry = await store.createSessionWithResult(
            runtime: runtime, instance: instance, title: "Account retry",
            model: "deepseek-v4.1-flash-free", reasoningEffort: "high",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "provider-a",
            cliPermissionMode: "desktop", cliAccountSlot: 2,
            cliAccountFingerprint: secondFingerprint)
        XCTAssertNotNil(sameAccountRetry, "Retrying the same account selection recovers its committed result")

        let capturedCommands = await transport.commands
        let commands = capturedCommands.filter { $0.action == "createSession" }
        XCTAssertEqual(commands.count, 3)
        XCTAssertNotEqual(commands[0].commandId, commands[1].commandId,
                          "A different API-key selection must not reuse the first payload's idempotency key")
        XCTAssertEqual(commands[1].commandId, commands[2].commandId,
                       "An exact retry must retain its idempotency key")
        XCTAssertEqual(commands.map { $0.payload["accountSlot"]?.intValue }, [1, 2, 2])
        await store.suspend()
    }

    @MainActor
    func testChangingSelectedUpstreamAfterUnknownCreateUsesNewIdempotencyKey() async throws {
        let transport = WorkbenchProbeTransport(scenario: .malformedCreateReplyAfterCommit)
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id,
            kind: .cloudcode, name: "Cloud Code")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id,
            name: "Cloud Code", subtitle: nil,
            config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
        store.runtimes = [runtime]
        store.instances = [instance]

        let firstAttempt = await store.createSessionWithResult(
            runtime: runtime, instance: instance, title: "Provider retry",
            model: "deepseek-v4.1-flash-free", reasoningEffort: "high",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "provider-a")
        XCTAssertNil(firstAttempt, "The first response is intentionally ambiguous")

        let changedProviderAttempt = await store.createSessionWithResult(
            runtime: runtime, instance: instance, title: "Provider retry",
            model: "deepseek-v4.1-flash-free", reasoningEffort: "high",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "provider-b")
        XCTAssertNil(changedProviderAttempt, "A changed upstream must not recover the first provider's result")

        let sameProviderRetry = await store.createSessionWithResult(
            runtime: runtime, instance: instance, title: "Provider retry",
            model: "deepseek-v4.1-flash-free", reasoningEffort: "high",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "provider-b")
        XCTAssertNotNil(sameProviderRetry, "Retrying the same upstream must recover its committed result")

        let commands = (await transport.commands).filter { $0.action == "createSession" }
        XCTAssertEqual(commands.count, 3)
        XCTAssertNotEqual(commands[0].commandId, commands[1].commandId,
                          "A different upstream must not reuse the first payload's idempotency key")
        XCTAssertEqual(commands[1].commandId, commands[2].commandId,
                       "An exact retry must retain its idempotency key")
        XCTAssertEqual(commands.map { $0.payload["upstreamId"]?.stringValue }, ["provider-a", "provider-b", "provider-b"])
        await store.suspend()
    }

    @MainActor
    func testLegacyUnscopedCreateKeyIsReleasedAfterDirectoryRefresh() async throws {
        let transport = WorkbenchProbeTransport(scenario: .malformedCreateReplyAfterCommit)
        try await transport.connect()
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: store.machine.id,
            kind: .cloudcode, name: "Cloud Code")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id,
            name: "Cloud Code", subtitle: nil,
            config: ["cliMobile": .bool(true), "projectPath": .string("D:\\CLI-Test")])
        store.runtimes = [runtime]
        store.instances = [instance]

        let operationBase = "createSession.\(runtime.id).\(instance.id).Legacy retry.deepseek-v4.1-flash-free.high.D:\\CLI-Test"
        let legacyKey = "pending.operation.\(store.machine.id).\(operationBase)"
        try await cache.put(UUID().uuidString.lowercased(), key: legacyKey)
        let blocked = await store.createSessionWithResult(
            runtime: runtime, instance: instance, title: "Legacy retry",
            model: "deepseek-v4.1-flash-free", reasoningEffort: "high",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "provider-a")
        XCTAssertNil(blocked)
        let commandsAfterBlock = await transport.commands
        XCTAssertTrue(commandsAfterBlock.isEmpty)

        await store.refreshSessions(runtime: runtime, instance: instance)
        let released = try await cache.get(String.self, key: legacyKey)
        XCTAssertNil(released)
        let retried = await store.createSessionWithResult(
            runtime: runtime, instance: instance, title: "Legacy retry",
            model: "deepseek-v4.1-flash-free", reasoningEffort: "high",
            codexProjectPath: "D:\\CLI-Test", upstreamId: "provider-a")
        XCTAssertNil(retried, "The first post-refresh request is still intentionally ambiguous")
        let commandsAfterRetry = await transport.commands
        XCTAssertEqual(commandsAfterRetry.filter { $0.action == "createSession" }.count, 1)
        await store.suspend()
    }

    @MainActor
    func testSparseInstanceRefreshPreservesLoadedCatalogOnlyAtSameRevision() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = CLISparseCatalogTransport()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        store.runtimes = [runtime]
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first)
        XCTAssertNil(instance.config["upstreamCatalog"])
        let actionsBeforeCatalogRead = await transport.actions
        let loaded = await store.cliUpstreamAction(runtime: runtime, instance: instance, action: "listCLIUpstreams")
        XCTAssertTrue(loaded.succeeded)
        XCTAssertEqual(store.instances.first?.cliUpstreams.first?.models, ["existing-model"])
        let actionsAfterCatalogRead = await transport.actions
        XCTAssertEqual(actionsAfterCatalogRead.filter { $0 == "listInstances" }.count,
                       actionsBeforeCatalogRead.filter { $0 == "listInstances" }.count,
                       "A catalog read must not trigger a redundant full runtime refresh")
        await store.refreshRuntime(runtime)
        XCTAssertEqual(store.instances.first?.cliUpstreams.first?.id, "existing-station")
        await transport.setRevision(2)
        await store.refreshRuntime(runtime)
        XCTAssertNil(store.instances.first?.config["upstreamCatalog"])
        let reloaded = await store.cliUpstreamAction(runtime: runtime, instance: instance, action: "listCLIUpstreams")
        XCTAssertTrue(reloaded.succeeded)
        XCTAssertEqual(store.instances.first?.cliUpstreams.first?.models, ["updated-model"])
        let actions = await transport.actions
        XCTAssertEqual(actions.filter { $0 == "listCLIUpstreams" }.count, 2)
        XCTAssertFalse(actions.contains("configureSession"))
        await store.suspend()
    }

    @MainActor
    func testCatalogReadReturnsBeforeMetadataWriteAndSuspensionDrainsIt() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = CLISparseCatalogTransport()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first)
        let metadataGate = TranscriptCacheReadGate()
        let writeReached = expectation(description: "Catalog cache write reached the barrier")
        store.metadataPersistenceBarrierForTesting = {
            writeReached.fulfill()
            await metadataGate.pause()
        }
        let returned = expectation(description: "Windows catalog is available without waiting for cache")
        let read = Task {
            let result = await store.cliUpstreamAction(runtime: runtime, instance: instance, action: "listCLIUpstreams")
            returned.fulfill()
            return result
        }
        await fulfillment(of: [writeReached, returned], timeout: 5)
        XCTAssertEqual(store.instances.first?.cliUpstreams.first?.models, ["existing-model"])
        await metadataGate.release()
        let result = await read.value
        XCTAssertTrue(result.succeeded)
        store.metadataPersistenceBarrierForTesting = nil
        let persisted = await store.suspend()
        XCTAssertTrue(persisted)
        let cachedInstances = try await cache.get([InstanceDescriptor].self, key: "instances")
        XCTAssertEqual(cachedInstances?.first?.cliUpstreams.first?.models, ["existing-model"])
    }

    @MainActor
    func testCatalogReadDiscardsLateResponseAfterInstanceRevisionChanges() async throws {
        let cache = try SQLiteStore.inMemory()
        let catalogGate = TranscriptCacheReadGate()
        let transport = CLISparseCatalogTransport(catalogReadGate: catalogGate)
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first)
        let oldRead = Task {
            await store.cliUpstreamAction(runtime: runtime, instance: instance, action: "listCLIUpstreams")
        }
        for _ in 0..<100 {
            if await catalogGate.paused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let oldReadPaused = await catalogGate.paused
        XCTAssertTrue(oldReadPaused, "The old catalog response must remain in flight during the refresh")
        await transport.setRevision(2)
        await store.refreshRuntime(runtime)
        await catalogGate.release()
        let oldResult = await oldRead.value
        XCTAssertFalse(oldResult.succeeded)
        XCTAssertNil(store.instances.first?.config["upstreamCatalog"])

        let newResult = await store.cliUpstreamAction(runtime: runtime, instance: instance, action: "listCLIUpstreams")
        XCTAssertTrue(newResult.succeeded)
        XCTAssertEqual(store.instances.first?.cliUpstreams.first?.models, ["updated-model"])
        await store.suspend()
    }

    @MainActor
    func testSparseRefreshTreatsEmptyCatalogAsAuthoritative() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = CLISparseCatalogTransport()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first)
        _ = await store.cliUpstreamAction(runtime: runtime, instance: instance, action: "listCLIUpstreams")
        await transport.useEmptyCatalog()
        await store.refreshRuntime(runtime)
        XCTAssertEqual(store.instances.first?.config["upstreamCatalog"], .array([]))
        XCTAssertEqual(store.instances.first?.cliUpstreams.count, 0)
        await store.suspend()
    }

    @MainActor
    func testOpeningCLIHistoryReconcilesRejectedSendWithoutResubmittingUnknownOnes() async throws {
        for status in ["FAILED", "NOT_FOUND", "UNKNOWN_DELIVERY"] {
            let cache = try SQLiteStore.inMemory()
            let transport = CLIPersistedRejectionTransport(status: status)
            let store = WorkspaceStore(transport: transport, cache: cache)
            try await transport.connect()
            store.machine.state = .online
            let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
            let instance = InstanceDescriptor(id: "codex.6", runtimeId: runtime.id, name: "CLI", subtitle: nil)
            store.runtimes = [runtime]
            store.instances = [instance]
            store.sessions = [SessionDescriptor(id: "codex6-a", instanceId: instance.id, title: "Existing", state: .idle, updatedAt: Date())]
            let command = RemoteCommand.make(machineId: store.machine.id, runtimeId: runtime.id,
                instanceId: instance.id, sessionId: "codex6-a", action: "sendMessage", payload: ["text": .string("rejected original")])
            let key = "pending.command.\(store.machine.id).\(command.commandId.uuidString.lowercased())"
            try await cache.put(command, key: key)
            let optimistic = ChatMessage(id: command.commandId.uuidString, sessionId: "codex6-a", sequence: nil,
                role: .user, kind: .text, text: "rejected original", toolName: nil, toolStatus: nil, detail: nil, createdAt: Date())
            try await cache.upsertMessages([optimistic])
            await store.loadSession("codex6-a")
            let actions = await transport.actions
            XCTAssertTrue(actions.contains("getCommandOutcome"))
            XCTAssertFalse(actions.contains("sendMessage"))
            let cached = try await cache.recentMessages(sessionId: "codex6-a", limit: 100)
            XCTAssertEqual(cached.contains { $0.id == optimistic.id }, status != "FAILED")
            let pending = try await cache.get(RemoteCommand.self, key: key)
            XCTAssertEqual(pending != nil, status != "FAILED")
            if status == "FAILED" {
                XCTAssertEqual(store.commandStates[command.commandId], .failed)
                XCTAssertTrue(store.cliErrorHistoryBySession["codex6-a", default: []].contains { $0.code == "CAPABILITY_DENIED" })
            }
            await store.suspend()
        }
    }
    @MainActor
    func testCachedTranscriptReadPreservesLiveMessagesAndRefreshesSharedIDs() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first { $0.id == "runtime.codex" })
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first { $0.id == "codex.6" })
        await store.refreshSessions(runtime: runtime, instance: instance)

        let startedAt = Date(timeIntervalSince1970: 1_790_000_000)
        let cachedOnly = ChatMessage(id: "cached-only", sessionId: "codex6-a", sequence: nil,
            role: .user, kind: .text, text: "cached user", toolName: nil, toolStatus: nil, detail: nil,
            createdAt: startedAt)
        let staleShared = ChatMessage(id: "shared", sessionId: "codex6-a", sequence: nil,
            role: .assistant, kind: .text, text: "cached version", toolName: nil, toolStatus: nil, detail: nil,
            createdAt: startedAt.addingTimeInterval(1))
        try await cache.upsertMessages([cachedOnly, staleShared])

        let liveShared = ServerMessage(messageId: "shared", sessionId: "codex6-a", role: "assistant",
            content: "live version", externalId: nil, createdAt: startedAt.addingTimeInterval(2))
        let liveOnly = ServerMessage(messageId: "live-only", sessionId: "codex6-a", role: "assistant",
            content: "live-only reply", externalId: nil, createdAt: startedAt.addingTimeInterval(3))
        let sharedEvent = RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201, machineId: "my-pc",
            runtimeId: "runtime.codex", instanceId: "codex.6", sessionId: "codex6-a", type: "MESSAGE_ADDED",
            payload: try JSONValue.encode(liveShared).objectValue ?? [:], createdAt: liveShared.createdAt)
        let liveEvent = RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1202, machineId: "my-pc",
            runtimeId: "runtime.codex", instanceId: "codex.6", sessionId: "codex6-a", type: "MESSAGE_ADDED",
            payload: try JSONValue.encode(liveOnly).objectValue ?? [:], createdAt: liveOnly.createdAt)
        let gate = TranscriptCacheReadGate()
        store.cachedTranscriptReadBarrierForTesting = { await gate.pause() }
        let loading = Task { await store.loadSession("codex6-a") }
        for _ in 0..<100 {
            if await gate.paused { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let cacheReadPaused = await gate.paused
        XCTAssertTrue(cacheReadPaused, "The cache read must pause before publishing its snapshot")
        guard cacheReadPaused else {
            await gate.release()
            await loading.value
            await store.suspend()
            return
        }

        await mock.injectEvent(sharedEvent, deliverLive: true)
        await mock.injectEvent(liveEvent, deliverLive: true)
        for _ in 0..<100 {
            if store.messagesBySession["codex6-a"]?.contains(where: { $0.id == "live-only" }) == true { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        let liveWasApplied = store.messagesBySession["codex6-a"]?.contains(where: { $0.id == "live-only" }) == true
        XCTAssertTrue(liveWasApplied, "The live event must arrive while cached messages are paused")

        await gate.release()
        await loading.value
        let transcript = store.messagesBySession["codex6-a", default: []]
        XCTAssertEqual(transcript.count, 3)
        XCTAssertEqual(Set(transcript.map(\.id)), Set(["cached-only", "shared", "live-only"]))
        XCTAssertEqual(transcript.first(where: { $0.id == "shared" })?.text, "live version")
        XCTAssertEqual(transcript.first(where: { $0.id == "live-only" })?.text, "live-only reply")
        await store.suspend()
    }

    @MainActor
    func testManagedToolLiveAndHistoryUseOneEventIdentityAndReplaceLegacyRow() async throws {
        let cache = try SQLiteStore.inMemory()
        let mock = MockTransport(historyCount: 0)
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first { $0.id == "runtime.codex" })
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first { $0.id == "codex.6" })
        await store.refreshSessions(runtime: runtime, instance: instance)
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let legacy = ChatMessage(id: "tool-codex6-a-call-1", sessionId: "codex6-a", sequence: nil,
                                 role: .tool, kind: .toolEvent, text: "", toolName: "Read", toolStatus: "Running", detail: "old", createdAt: at)
        try await cache.upsertMessages([legacy])
        await store.loadSession("codex6-a")
        let event = RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201, machineId: "my-pc",
                                runtimeId: "runtime.codex", instanceId: "codex.6", sessionId: "codex6-a", type: "TOOL_FINISHED",
                                payload: ["tool": .object(["id": .string("call-1"), "name": .string("Read"), "summary": .string("actual file contents")])], createdAt: at)
        let canonical = try XCTUnwrap(ServerMessage.cliToolEvent(event))
        await mock.injectEvent(event, deliverLive: true)
        for _ in 0..<100 {
            if (try? await cache.lastSequence()) == 1201 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        await mock.appendHistoryMessage(canonical)
        await store.loadSession("codex6-a")
        let tools = store.messagesBySession["codex6-a", default: []].filter { $0.kind == .toolEvent }
        XCTAssertEqual(tools.map(\.id), [canonical.messageId])
        XCTAssertEqual(tools.first?.createdAt, at)
        XCTAssertEqual(tools.first?.toolStatus, "Completed")
        XCTAssertTrue(tools.first?.detail?.contains("actual file contents") == true)
        let persisted = try await cache.recentMessages(sessionId: "codex6-a", limit: 100)
        XCTAssertFalse(persisted.contains { $0.id == legacy.id })
        XCTAssertEqual(persisted.filter { $0.id == canonical.messageId }.count, 1)
        await store.suspend()
    }

    @MainActor
    func testAuthenticatedCLIStatusRecoversLateLoadedTransportErrorsOnly() async throws {
        let cache = try SQLiteStore.inMemory()
        let agent = CLIErrorRecord.make(code: "AGENT_OFFLINE", message: "offline before app launch", sessionId: nil, source: "windows-agent")
        let relay = CLIErrorRecord.make(code: "RELAY_DISCONNECTED", message: "old disconnect", sessionId: nil, source: "relay")
        let provider = CLIErrorRecord.make(code: "HTTP_502", message: "real API failure", sessionId: "s", source: "model-api")
        try await cache.put([agent, relay], key: "cli.global.errors")
        let statusFailure = CLIErrorRecord.make(code: "INTERNAL_ERROR", message: "getSessionStatus: Internal error", sessionId: "s", source: "windows-agent")
        let sendFailure = CLIErrorRecord.make(code: "INTERNAL_ERROR", message: "sendMessage: Internal error", sessionId: "s", source: "windows-agent")
        try await cache.put([provider, statusFailure, sendFailure], key: "cli.errors.s")
        let transport = CLISnapshotTransport(metadata: ["cliState": .string("recovery_pending")], at: Date())
        let store = WorkspaceStore(transport: transport, cache: cache)
        await store.loadSession("s")
        XCTAssertTrue(store.globalTransportErrors.allSatisfy { !$0.recovered })
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: "my-pc", kind: .cloudcode, name: "Claude")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
        let ok = await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus")
        XCTAssertTrue(ok)
        XCTAssertTrue(store.globalTransportErrors.allSatisfy { $0.recovered && $0.recoveredAt != nil })
        let errors = try await cache.get([CLIErrorRecord].self, key: "cli.errors.s")
        XCTAssertFalse(try XCTUnwrap(errors?.first { $0.id == provider.id }).recovered)
        XCTAssertTrue(try XCTUnwrap(errors?.first { $0.id == statusFailure.id }).recovered)
        XCTAssertNotNil(try XCTUnwrap(errors?.first { $0.id == statusFailure.id }).recoveredAt)
        XCTAssertFalse(try XCTUnwrap(errors?.first { $0.id == sendFailure.id }).recovered)
        let persisted = try await cache.get([CLIErrorRecord].self, key: "cli.global.errors")
        XCTAssertEqual(persisted?.filter(\.recovered).count, 2)
    }

    @MainActor
    func testCLIReconnectionRejectionSurvivesSuccessfulStatusRefresh() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = CLIReconnectRejectionTransport()
        try await transport.connect()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let commandId = UUID()
        let sent = await store.send(text: "one independent task", runtimeId: "runtime.cloudcode", instanceId: "cloudcode.remoteai", sessionId: "s", commandId: commandId)
        XCTAssertFalse(sent)
        let actions = await transport.actions
        XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 2) // first dispatch failed before reaching Windows
        XCTAssertEqual(actions.filter { $0 == "getCommandOutcome" }.count, 1)
        let ids = await transport.sendIDs
        XCTAssertEqual(Set(ids), Set([commandId]))
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: "my-pc", kind: .cloudcode, name: "Claude")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
        _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus")
        let errors = try await cache.get([CLIErrorRecord].self, key: "cli.errors.s")
        let rejection = try XCTUnwrap(errors?.first { $0.code == "CAPABILITY_DENIED" })
        XCTAssertFalse(rejection.recovered)
        XCTAssertTrue(rejection.message.contains("Windows upstream credentials or CLI unavailable"))
        XCTAssertEqual(store.commandStates[commandId], .unknown)
    }

    func testCurrentCLIRowsStayInPlaceWhenAnotherSessionProducesOutput() {
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let first = SessionDescriptor(id: "a", instanceId: "cli", title: "First", state: .idle, updatedAt: at)
        var second = SessionDescriptor(id: "b", instanceId: "cli", title: "Second", state: .idle, updatedAt: at.addingTimeInterval(-1))
        let initial = CLISessionDirectory.ordered([second, first], category: .current).map(\.id)
        second.updatedAt = at.addingTimeInterval(30)
        second.lastActivityAt = at.addingTimeInterval(60)
        XCTAssertEqual(CLISessionDirectory.ordered([second, first], category: .current).map(\.id), initial)
        XCTAssertEqual(CLISessionDirectory.ordered([first, second], category: .history).map(\.id), ["b", "a"])
        XCTAssertEqual(CLISessionDirectory.ordered([second], category: .current).map(\.id), ["b"])
    }

    func testCLIDirectoryKeepsSubtasksAndExitedHistoryOutOfCurrentProcesses() {
        XCTAssertTrue(CLISessionDirectory.needsLiveRefresh(["cliMobile": .bool(true), "activeProcessCount": .number(2)], managed: false))
        XCTAssertFalse(CLISessionDirectory.needsLiveRefresh(["cliMobile": .bool(true), "activeProcessCount": .number(0)], managed: false))
        XCTAssertTrue(CLISessionDirectory.needsLiveRefresh(["cliMobile": .bool(true), "activeProcessCount": .number(0)], managed: true))
        let current: [String: JSONValue] = ["pid": .number(1776), "stale": .bool(false),
            "processStartedAt": .string("2026-11-27T09:00:00Z"), "lastObservedAt": .string("2026-11-27T10:00:00Z"),
            "sessionScope": .string("current"), "processAlive": .bool(true)]
        XCTAssertEqual(CLISessionDirectory.section(current), .current)
        XCTAssertEqual(CLISessionDirectory.section(current, activeProcessCount: 0), .history)
        XCTAssertEqual(CLISessionDirectory.section(current.merging(["sessionScope": .string("subtask"), "nativeRole": .string("subtask")]) { _, new in new }), .subtask)
        XCTAssertEqual(CLISessionDirectory.section(current.merging(["sessionScope": .string("related")]) { _, new in new }), .related)
        XCTAssertEqual(CLISessionDirectory.section(current.merging(["cliState": .string("process_exited")]) { _, new in new }), .history)
        XCTAssertEqual(CLISessionDirectory.section(["controlMode": .string("managed"), "pid": .null]), .history)
        XCTAssertEqual(CLISessionDirectory.section(current.merging(["stale": .bool(true)]) { _, new in new }), .history)
    }
    @MainActor
    func testCLIListReplacesStaleProcessCacheAndRejectsOlderStatusReplay() async throws {
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let old: [String: JSONValue] = ["cliMobile": .bool(true), "cliState": .string("running"), "pid": .number(100), "controlMode": .string("read-only"), "lastObservedAt": .string("2026-11-27T10:00:00Z")]
        let fresh: [String: JSONValue] = ["cliMobile": .bool(true), "cliState": .string("completed"), "pid": .null, "controlMode": .string("managed"), "lastObservedAt": .string("2026-11-27T11:00:00Z")]
        let transport = CLISnapshotTransport(metadata: fresh, at: at)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: "my-pc", kind: .cloudcode, name: "Claude")
        let instance = InstanceDescriptor(id: "cloudcode.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
        store.cliStatus["snapshot-session"] = old
        await store.refreshSessions(runtime: runtime, instance: instance)
        XCTAssertEqual(store.cliStatus["snapshot-session"], fresh)
        XCTAssertEqual(store.sessions.first?.cliMetadata, fresh)
        let saved = try await cache.get([String: JSONValue].self, key: "cli.status.snapshot-session")
        XCTAssertEqual(saved, fresh)
        await transport.setMetadata(old)
        _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: "snapshot-session", action: "getSessionStatus")
        XCTAssertEqual(store.cliStatus["snapshot-session"], fresh)
        await store.refreshSessions(runtime: runtime, instance: instance)
        XCTAssertEqual(store.cliStatus["snapshot-session"], fresh)
        XCTAssertEqual(store.sessions.first?.cliMetadata, fresh)
    }

    func testComposerMetadataKeepsMissingControlFieldsFromOlderSnapshot() {
        let directory: [String: JSONValue] = [
            "cliMobile": .bool(true),
            "controlMode": .string("managed"),
            "desktopNative": .bool(false),
            "lastObservedAt": .string("2026-12-14T10:00:00Z"),
        ]
        let cached: [String: JSONValue] = [
            "cliMobile": .bool(true),
            "cliState": .string("idle"),
            "lastObservedAt": .string("2026-12-14T10:01:00Z"),
        ]

        let merged = CLISessionDirectory.composerMetadata(directory, cached: cached)
        XCTAssertEqual(merged["controlMode"]?.stringValue, "managed")
        XCTAssertEqual(merged["desktopNative"]?.boolValue, false)
        XCTAssertEqual(merged["cliState"]?.stringValue, "idle")
        XCTAssertEqual(merged["lastObservedAt"]?.stringValue, "2026-12-14T10:01:00Z")

        var latestReadOnly = cached
        latestReadOnly["controlMode"] = .string("read-only")
        let changed = CLISessionDirectory.composerMetadata(directory, cached: latestReadOnly)
        XCTAssertEqual(changed["controlMode"]?.stringValue, "read-only")

        let cachedOnly = CLISessionDirectory.composerMetadata([:], cached: ["cliState": .string("running")])
        XCTAssertEqual(cachedOnly["cliState"]?.stringValue, "running")
    }
    @MainActor
    func testCLIErrorSeparatesAgentOfflineFromRelayAndProvider() async throws {
        let cases: [(TransportError, String)] = [(.offline, "windows-agent"), (.disconnected, "relay"), (.remote("HTTP_503", "upstream unavailable"), "model-api")]
        for (error, source) in cases {
            let transport = CLIReceiptTransport(status: "FAILED", queryError: error)
            let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
            store.machine.state = .online
            let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: "my-pc", kind: .codex, name: "Codex")
            let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
            _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus")
            XCTAssertEqual(store.cliErrorHistoryBySession["s"]?.last?.source, source)
        }
    }
    func testCLIReconnectQueriesReceiptBeforeAnySubmission() async throws {
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", action: "sendMessage", payload: ["text": .string("once")])
        for status in ["COMPLETED", "RUNNING", "UNKNOWN_DELIVERY", "NOT_FOUND"] {
            let transport = CLIReceiptTransport(status: status)
            let state = try await transport.reconcileCLISend(command)
            let actions = await transport.actions
            XCTAssertEqual(actions.first, "getCommandOutcome")
            XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, status == "NOT_FOUND" ? 1 : 0)
            XCTAssertEqual(state, ["RUNNING", "UNKNOWN_DELIVERY"].contains(status) ? .unknown : .completed)
            let submittedID = await transport.submittedID
            if status == "NOT_FOUND" { XCTAssertEqual(submittedID, command.commandId) }
        }
    }

    @MainActor
    func testConfirmedNativeSendReturnsBeforeConsumptionReceiptRead() async throws {
        for kind in ["codex", "cloudcode"] {
            let transport = CLIReceiptTransport(status: "COMPLETED", queryError: .timeout)
            let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
            let runtimeId = "runtime.\(kind)", instanceId = "\(kind).observed"
            store.machine.state = .online
            store.runtimes = [RuntimeDescriptor(id: runtimeId, machineId: store.machine.id,
                kind: kind == "codex" ? .codex : .cloudcode, name: kind)]
            store.instances = [InstanceDescriptor(id: instanceId, runtimeId: runtimeId, name: kind, subtitle: nil)]
            store.sessions = [SessionDescriptor(id: "s", instanceId: instanceId, title: "Original", state: .idle, updatedAt: Date())]
            let id = UUID()
            let accepted = await store.send(text: "one instruction", runtimeId: runtimeId,
                instanceId: instanceId, sessionId: "s", commandId: id)
            XCTAssertTrue(accepted)
            XCTAssertEqual(store.commandStates[id], .completed)
            let submissionActions = await transport.actions
            XCTAssertEqual(submissionActions, ["sendMessage"], "Consumption reads must not delay confirmed submission")
            await store.refreshCLISendReceipts("s")
            let refreshedActions = await transport.actions
            XCTAssertEqual(refreshedActions, ["sendMessage", "getCommandOutcome"])
            XCTAssertEqual(store.cliSendRecords["s"]?.first?.state, .completed)
            XCTAssertNil(store.cliSendRecords["s"]?.first?.nativeReceipt)
            XCTAssertTrue(store.messagesBySession["s", default: []].isEmpty)
        }
    }

    @MainActor
    func testNativeQueueReceiptDoesNotInventUserEchoOrActiveTurn() async throws {
        let transport = CLIReceiptTransport(status: "COMPLETED")
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let id = UUID()
        let accepted = await store.send(text: "原会话继续", runtimeId: "runtime.codex", instanceId: "codex.observed-fixture", sessionId: "native", commandId: id)
        XCTAssertTrue(accepted)
        XCTAssertEqual(store.commandStates[id], .completed)
        XCTAssertTrue(store.cliReceipts["native"]?.contains("原 CLI 队列") == true)
        XCTAssertTrue(store.messagesBySession["native", default: []].isEmpty)
        XCTAssertNil(store.liveRunStatusBySession["native"])
        let cached = try await cache.recentMessages(sessionId: "native", limit: 10)
        XCTAssertTrue(cached.isEmpty)
        let pending = try await cache.values(RemoteCommand.self, keyPrefix: "pending.")
        XCTAssertFalse(pending.contains { $0.commandId == id })
    }

    @MainActor
    func testManagedCLISendRecoversMissedUserEchoWithoutDuplicateOnHistoryReload() async throws {
        let mock = MockTransport(scenario: .deltaOnlySend, historyCount: 0, cliMobile: true)
        let store = WorkspaceStore(transport: mock, cache: try SQLiteStore.inMemory())
        await store.start()
        let runtimeId = "runtime.codex"
        let instanceId = "codex.remoteai"
        store.runtimes = [RuntimeDescriptor(id: runtimeId, machineId: store.machine.id, kind: .codex, name: "Codex")]
        store.instances = [InstanceDescriptor(id: instanceId, runtimeId: runtimeId, name: "Codex", subtitle: nil)]
        store.sessions = [SessionDescriptor(id: "first-send", instanceId: instanceId, title: "First send", state: .idle,
            updatedAt: Date(), cliMetadata: ["cliMobile": .bool(true), "controlMode": .string("managed")])]
        let commandId = UUID()
        let text = "first managed prompt"
        let accepted = await store.send(text: text, runtimeId: runtimeId, instanceId: instanceId,
                                        sessionId: "first-send", commandId: commandId)
        XCTAssertTrue(accepted)
        XCTAssertEqual(store.commandStates[commandId], .completed)
        var reconciledMessages = store.messagesBySession["first-send", default: []]
        for _ in 0..<200 {
            if reconciledMessages.contains(where: { $0.role == .user && $0.text == text }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
            reconciledMessages = store.messagesBySession["first-send", default: []]
        }
        XCTAssertEqual(reconciledMessages.filter { $0.role == .user && $0.text == text }.count, 1)
        await store.loadCLIConversation("first-send", preferCache: false)
        XCTAssertEqual(store.messagesBySession["first-send", default: []].filter { $0.role == .user && $0.text == text }.count, 1)
        let storedUserCount = await mock.userMessageCount(sessionId: "first-send", text: text)
        let sendAttempts = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(storedUserCount, 1)
        XCTAssertEqual(sendAttempts, 1)
        await store.suspend()
    }

    @MainActor
    func testManagedCLISendReturnsBeforeSlowHistoryRecoveryAndStillReconcilesEcho() async throws {
        let mock = MockTransport(scenario: .deltaOnlySend, historyCount: 0, cliMobile: true)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        let persistenceGate = TranscriptCacheReadGate()
        store.cliSendRecordPersistenceBarrierForTesting = { await persistenceGate.pause() }
        await store.start()
        let runtimeId = "runtime.codex"
        let instanceId = "codex.remoteai"
        store.runtimes = [RuntimeDescriptor(id: runtimeId, machineId: store.machine.id, kind: .codex, name: "Codex")]
        store.instances = [InstanceDescriptor(id: instanceId, runtimeId: runtimeId, name: "Codex", subtitle: nil)]
        store.sessions = [SessionDescriptor(id: "slow-first-send", instanceId: instanceId, title: "First send", state: .idle,
            updatedAt: Date(), cliMetadata: ["cliMobile": .bool(true), "controlMode": .string("managed")])]
        await mock.pauseNextRecentHistoryForTesting()
        let completion = CLISendCompletionProbe()
        let commandId = UUID()
        let send = Task {
            let accepted = await store.send(text: "slow history prompt", runtimeId: runtimeId,
                instanceId: instanceId, sessionId: "slow-first-send", commandId: commandId)
            await completion.record(accepted)
            return accepted
        }

        var historyPaused = false
        for _ in 0..<200 {
            if await mock.recentHistoryIsPausedForTesting {
                historyPaused = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        var returnedBeforeRelease = false
        for _ in 0..<200 {
            let result = await completion.accepted
            if result != nil {
                returnedBeforeRelease = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        var recordPersistencePaused = false
        for _ in 0..<200 {
            if await persistenceGate.paused {
                recordPersistencePaused = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        await mock.releaseRecentHistoryForTesting()
        await persistenceGate.release()
        let accepted = await send.value
        XCTAssertTrue(historyPaused, "The managed CLI post-send recovery must reach the delayed history read")
        XCTAssertTrue(returnedBeforeRelease, "A confirmed send must return while history recovery is still blocked")
        XCTAssertTrue(recordPersistencePaused, "Send-record persistence must not block a confirmed send")
        XCTAssertTrue(accepted)
        XCTAssertEqual(store.commandStates[commandId], .completed)

        var reconciledMessages = store.messagesBySession["slow-first-send", default: []]
        for _ in 0..<200 {
            if reconciledMessages.contains(where: { $0.role == .user && $0.text == "slow history prompt" }) { break }
            try? await Task.sleep(nanoseconds: 10_000_000)
            reconciledMessages = store.messagesBySession["slow-first-send", default: []]
        }
        XCTAssertEqual(reconciledMessages.filter {
            $0.role == .user && $0.text == "slow history prompt"
        }.count, 1)
        let storedUserCount = await mock.userMessageCount(sessionId: "slow-first-send", text: "slow history prompt")
        let sendAttempts = await mock.actionAttemptCount("sendMessage")
        XCTAssertEqual(storedUserCount, 1)
        XCTAssertEqual(sendAttempts, 1)
        let persistenceSucceeded = await store.suspend()
        XCTAssertTrue(persistenceSucceeded)
        let savedRecords: [CLISendRecord]? = try await cache.get(
            [CLISendRecord].self, key: "cli.sendRecords.\(store.machine.id).slow-first-send")
        XCTAssertEqual(savedRecords?.first(where: { $0.id == commandId })?.state, .completed)
    }

    @MainActor
    func testCLISendRecordPersistenceFailureKeepsConfirmedDeliveryAndSurfacesWarning() async throws {
        let mock = MockTransport(scenario: .deltaOnlySend, historyCount: 0, cliMobile: true)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtimeId = "runtime.codex"
        let instanceId = "codex.remoteai"
        store.runtimes = [RuntimeDescriptor(id: runtimeId, machineId: store.machine.id, kind: .codex, name: "Codex")]
        store.instances = [InstanceDescriptor(id: instanceId, runtimeId: runtimeId, name: "Codex", subtitle: nil)]
        store.sessions = [SessionDescriptor(id: "failed-persistence", instanceId: instanceId, title: "Failed persistence",
            state: .idle, updatedAt: Date(), cliMetadata: ["cliMobile": .bool(true), "controlMode": .string("managed")])]
        store.cacheWriteFailureForTesting = { $0.hasPrefix("cli.sendRecords.") ? StoreError.valueTooLarge : nil }
        let commandId = UUID()

        let accepted = await store.send(text: "confirmed despite local record failure", runtimeId: runtimeId,
            instanceId: instanceId, sessionId: "failed-persistence", commandId: commandId)

        XCTAssertTrue(accepted)
        XCTAssertEqual(store.commandStates[commandId], .completed)
        let persistenceSucceeded = await store.suspend()
        XCTAssertFalse(persistenceSucceeded)
        XCTAssertTrue(store.errors["failed-persistence"]?.contains("本机发送记录未能保存") == true)
        let savedRecords: [CLISendRecord]? = try await cache.get(
            [CLISendRecord].self, key: "cli.sendRecords.\(store.machine.id).failed-persistence")
        XCTAssertNil(savedRecords)
    }

    func testNativeSendCapabilityRequiresExactLiveNonHistorySession() {
        let metadata: [String: JSONValue] = ["controlMode": .string("native-queue"), "processAlive": .bool(true),
            "pid": .number(77), "processStartedAt": .string("2026-11-27T09:00:00Z"),
            "lastObservedAt": .string("2026-11-27T10:00:00Z"), "stale": .bool(false),
            "sessionScope": .string("current"), "nativeRole": .string("primary")]
        XCTAssertTrue(CLIComposerPolicy.canSendNative(runtimeId: "runtime.codex", metadata: metadata))
        XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.cloudcode", metadata: metadata))
        XCTAssertEqual(CLIComposerPolicy.controlLabel(runtimeId: "runtime.codex", metadata), "可发送 · 原进程")
        XCTAssertEqual(CLIComposerPolicy.controlLabel(runtimeId: "runtime.cloudcode", metadata), "不可直接发送")
        let subtask = metadata.merging(["sessionScope": .string("subtask"), "nativeRole": .string("subtask")]) { _, new in new }
        XCTAssertTrue(CLIComposerPolicy.canSendNative(runtimeId: "runtime.codex", metadata: subtask))
        let related = metadata.merging(["sessionScope": .string("related"), "nativeRole": .string("primary")]) { _, new in new }
        XCTAssertTrue(CLIComposerPolicy.canSendNative(runtimeId: "runtime.codex", metadata: related))
        let wrongSubtask = metadata.merging(["sessionScope": .string("subtask"), "nativeRole": .string("primary")]) { _, new in new }
        XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.codex", metadata: wrongSubtask))
        let changes: [[String: JSONValue]] = [["processAlive": .bool(false)], ["sessionScope": .string("history")], ["controlMode": .string("continuation")], ["stale": .bool(true)]]
        for change in changes {
            let updated = metadata.merging(change) { _, new in new }
            XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.codex", metadata: updated))
            XCTAssertEqual(CLIComposerPolicy.controlLabel(runtimeId: "runtime.codex", updated), "不可直接发送")
            XCTAssertFalse(CLIComposerPolicy.controlLabel(runtimeId: "runtime.codex", updated).contains("只读"))
        }
        let managed = metadata.merging(["controlMode": .string("managed")]) { _, new in new }
        XCTAssertEqual(CLIComposerPolicy.controlLabel(runtimeId: "runtime.codex", managed), "可发送 · RemoteAI")
        let claude = metadata.merging(["controlMode": .string("native-inbox")]) { _, new in new }
        XCTAssertTrue(CLIComposerPolicy.canSendNative(runtimeId: "runtime.cloudcode", metadata: claude))
        XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.codex", metadata: claude))
        for change in changes {
            XCTAssertFalse(CLIComposerPolicy.canSendNative(runtimeId: "runtime.cloudcode", metadata: claude.merging(change) { _, new in new }))
        }
    }

    func testClaudeInboxDispatchIsPendingAndOnlyExactPeerProofCertifiesConsumption() throws {
        let command = UUID(), thread = UUID()
        var record = CLISendRecord(id: command, sessionId: "claude-original", text: "follow up", createdAt: Date(), nativeQueue: true, state: .completed)
        record.nativeInputMode = "native-inbox"
        XCTAssertEqual(record.label, "已投递 · 待原 CLI 接收或确认")
        XCTAssertFalse(CLISendRecord.pendingNativeLabel(runtimeId: "runtime.cloudcode").contains("队列已接收"))
        var receipt = CLINativeReceipt(version: 1, commandId: command, queueId: command, nativeThreadId: thread,
            deliveryCursor: 120, delivery: "native-inbox-dispatched", nativeClientId: command, queuedAtMs: 1000)
        XCTAssertFalse(receipt.isConsumed)
        receipt = CLINativeReceipt(version: 1, commandId: command, queueId: command, nativeThreadId: thread,
            deliveryCursor: 120, delivery: "conversation-consumed", nativeClientId: command, queuedAtMs: 1000,
            consumedAt: "1970-01-01T00:00:02.000Z", nativeMessageId: UUID(), consumptionEventOffset: 121,
            proofKind: "native-peer-message-id-v1")
        XCTAssertTrue(receipt.isConsumed)
        receipt.nativeClientId = UUID()
        XCTAssertFalse(receipt.isConsumed)
    }

    @MainActor
    func testQueuedCLIInstructionIsAcceptedWithoutAnOptimisticTurn() async throws {
        let transport = CLIReceiptTransport(status: "COMPLETED", queued: true)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let command = RemoteCommand.make(machineId: store.machine.id, runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", action: "sendMessage", payload: ["text": .string("next instruction")])
        let accepted = await store.send(text: "next instruction", runtimeId: command.runtimeId, instanceId: command.instanceId, sessionId: "s", commandId: command.commandId)
        XCTAssertTrue(accepted)
        XCTAssertEqual(store.commandStates[command.commandId], .queued)
        XCTAssertTrue(store.cliReceipts["s"]?.contains("尚未执行") == true)
        XCTAssertTrue(store.messagesBySession["s", default: []].isEmpty)
        let cached = try await cache.recentMessages(sessionId: "s", limit: 10)
        XCTAssertTrue(cached.isEmpty)
        let replayed = try await transport.reconcileCLISend(command)
        XCTAssertEqual(replayed, .queued)
        let actions = await transport.actions
        XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
    }

    @MainActor
    func testQueuedCLIReceiptSettlesFromStatusWithoutResendingOrInventingHistory() async throws {
        for cancelled in [false, true] {
            let transport = CLIReceiptTransport(status: "COMPLETED", queued: true)
            let cache = try SQLiteStore.inMemory()
            let store = WorkspaceStore(transport: transport, cache: cache)
            store.machine.state = .online
            let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
            let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
            let id = UUID()
            let accepted = await store.send(text: "queued instruction", runtimeId: runtime.id, instanceId: instance.id, sessionId: "s", commandId: id)
            XCTAssertTrue(accepted)
            let retained = try await cache.values(RemoteCommand.self, keyPrefix: "pending.")
            XCTAssertTrue(retained.contains { $0.commandId == id })
            await transport.setOutcome(cancelled: cancelled)
            _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus")
            XCTAssertEqual(store.commandStates[id], cancelled ? .failed : .completed)
            XCTAssertFalse(store.cliReceipts["s"]?.contains("尚未执行") == true)
            let remaining = try await cache.values(RemoteCommand.self, keyPrefix: "pending.")
            XCTAssertFalse(remaining.contains { $0.commandId == id })
            XCTAssertTrue(store.messagesBySession["s", default: []].isEmpty)
            let actions = await transport.actions
            XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
            XCTAssertTrue(actions.contains("getCommandOutcome"))
        }
    }

    func testUnknownDeliveryAllowsReceiptCheckButBlocksNewInstruction() {
        XCTAssertTrue(CLIComposerPolicy.canSubmit("", online: true, busy: false, deliveryUnknown: true, hasPendingReceipt: true))
        XCTAssertFalse(CLIComposerPolicy.canSubmit("new instruction", online: true, busy: false, deliveryUnknown: true))
        XCTAssertFalse(CLIComposerPolicy.canSubmit("original", online: false, busy: false, deliveryUnknown: true, hasPendingReceipt: true))
    }

    func testImageAttachmentEnablesCLIComposerSendWithoutText() {
        XCTAssertTrue(CLIComposerPolicy.canSubmit("", online: true, busy: false, hasAttachments: true),
                      "A selected drawing must enable Send even when the text field is empty")
        XCTAssertFalse(CLIComposerPolicy.canSubmit("", online: false, busy: false, hasAttachments: true))
        XCTAssertFalse(CLIComposerPolicy.canSubmit("", online: true, busy: true, hasAttachments: true))
        XCTAssertFalse(CLIComposerPolicy.canSubmit("", online: true, busy: false,
                                                   deliveryUnknown: true, hasAttachments: true),
                       "An uncertain previous send must not unlock a second attachment operation")
    }

    @MainActor
    func testDelayedQueuedReceiptCannotOverwriteConfirmedDelivery() async throws {
        let transport = CLIReceiptTransport(status: "COMPLETED", queued: true)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
        let id = UUID()
        _ = await store.send(text: "once", runtimeId: runtime.id, instanceId: instance.id, sessionId: "s", commandId: id)
        await transport.delayNextReceipt()
        let olderRead = Task { await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus") }
        for _ in 0..<100 {
            if await transport.receiptReadPaused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let paused = await transport.receiptReadPaused
        XCTAssertTrue(paused)
        await transport.setOutcome(cancelled: false)
        _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus")
        XCTAssertEqual(store.commandStates[id], .completed)
        await transport.releaseReceipt()
        _ = await olderRead.value
        XCTAssertEqual(store.commandStates[id], .completed)
        XCTAssertFalse(store.cliReceipts["s"]?.contains("尚未执行") == true)
        let actions = await transport.actions
        XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
    }

    @MainActor
    func testUnknownCLISendReceiptCheckNeverSubmitsAMissingReceipt() async throws {
        let transport = CLIReceiptTransport(status: "NOT_FOUND")
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let id = UUID()
        store.commandStates[id] = .unknown
        let accepted = await store.send(text: "original", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
        XCTAssertFalse(accepted)
        XCTAssertEqual(store.commandStates[id], .unknown)
        let actions = await transport.actions
        XCTAssertEqual(actions, ["getCommandOutcome"])
    }

    @MainActor
    func testUnknownCLIDeliveryRetainsOriginalCommandForReadOnlyReconciliation() async throws {
        let transport = CLIReceiptTransport(status: "UNKNOWN_DELIVERY", sendError: .remote("CLI_SEND_DELIVERY_UNKNOWN", "Native receipt timed out"))
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let id = UUID()
        let accepted = await store.send(text: "once", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
        XCTAssertFalse(accepted)
        XCTAssertEqual(store.commandStates[id], .unknown)
        let retained = try await cache.values(RemoteCommand.self, keyPrefix: "pending.")
        XCTAssertTrue(retained.contains { $0.commandId == id })
        _ = await store.send(text: "once", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
        XCTAssertEqual(store.commandStates[id], .unknown)
        let actions = await transport.actions
        XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
        XCTAssertEqual(actions.last, "getCommandOutcome")
    }

    func testCLIComposerSubmissionRequiresOnlineNonemptyInputAndNoUnresolvedReceipt() {
        for state in ["initializing", "running", "calling_tool", "waiting_approval", "waiting_user"] {
            XCTAssertTrue(CLIComposerPolicy.isActive(state))
            XCTAssertTrue(CLIComposerPolicy.canSubmit("instruction", online: true, busy: false))
        }
        XCTAssertFalse(CLIComposerPolicy.isActive("recovery_pending"))
        XCTAssertTrue(CLIComposerPolicy.canSubmit("instruction", online: true, busy: false))
        XCTAssertFalse(CLIComposerPolicy.canSubmit("instruction", online: false, busy: false))
        XCTAssertFalse(CLIComposerPolicy.canSubmit("instruction", online: true, busy: true))
        XCTAssertFalse(CLIComposerPolicy.canSubmit(" \n", online: true, busy: false))
    }

    func testCLIComposerSendRouteUsesSelectedSessionAndNeverFallsBackToAnotherSession() {
        XCTAssertEqual(CLIComposerPolicy.sendRoute(sessionId: "selected-session", isSendable: true),
                       .currentSession("selected-session"))
        XCTAssertEqual(CLIComposerPolicy.sendRoute(sessionId: "selected-session", isSendable: false), .unavailable)
    }

    @MainActor
    func testNativeQueueReceiptPreservesPhoneTextWithoutClaimingCLIConsumption() async throws {
        let transport = CLIReceiptTransport(status: "COMPLETED")
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        let id = UUID()
        let accepted = await store.send(text: "手机发送的一条消息", runtimeId: "runtime.codex", instanceId: "codex.observed", sessionId: "s", commandId: id)
        XCTAssertTrue(accepted)
        XCTAssertTrue(store.messagesBySession["s", default: []].isEmpty)
        let record = try XCTUnwrap(store.cliSendRecords["s"]?.first)
        XCTAssertEqual(record.id, id)
        XCTAssertEqual(record.text, "手机发送的一条消息")
        XCTAssertTrue(record.label.contains("尚未确认对话接收"))
        let persistenceSucceeded = await store.suspend()
        XCTAssertTrue(persistenceSucceeded)
        let reopened = WorkspaceStore(transport: transport, cache: cache)
        await reopened.loadCLISendRecords("s")
        XCTAssertEqual(reopened.cliSendRecords["s"]?.count, 1)
        let restored = try XCTUnwrap(reopened.cliSendRecords["s"]?.first)
        XCTAssertEqual(restored.id, record.id)
        XCTAssertEqual(restored.sessionId, record.sessionId)
        XCTAssertEqual(restored.text, record.text)
        XCTAssertEqual(restored.nativeQueue, record.nativeQueue)
        XCTAssertEqual(restored.state, record.state)
        // The existing cache codec stores ISO-8601 fractional seconds, not the
        // full binary precision of Date. Compare at its millisecond precision.
        XCTAssertEqual(restored.createdAt.timeIntervalSince1970, record.createdAt.timeIntervalSince1970, accuracy: 0.001)
        reopened.machine = MachineMetadata(id: "another-pc", name: "Another PC", state: .online)
        await reopened.loadCLISendRecords("s")
        XCTAssertTrue(reopened.cliSendRecords["s", default: []].isEmpty)
        let actions = await transport.actions
        XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
    }

    @MainActor
    func testUnknownReceiptKeepsSinglePhoneRecordAndOriginalPayloadOnCheck() async throws {
        let transport = CLIReceiptTransport(status: "UNKNOWN_DELIVERY", sendError: .remote("CLI_SEND_DELIVERY_UNKNOWN", "No native receipt"))
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let id = UUID()
        _ = await store.send(text: "original", runtimeId: "runtime.codex", instanceId: "codex.observed", sessionId: "s", commandId: id)
        _ = await store.send(text: "edited", runtimeId: "runtime.codex", instanceId: "codex.observed", sessionId: "s", commandId: id)
        XCTAssertEqual(store.cliSendRecords["s"]?.count, 1)
        XCTAssertEqual(store.cliSendRecords["s"]?.first?.text, "original")
        XCTAssertEqual(store.cliSendRecords["s"]?.first?.state, .unknown)
        let actions = await transport.actions
        XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
    }

    func testLegacyManagedConversationIsHistoricalNotACurrentDesktopWindow() {
        let meta: [String: JSONValue] = ["controlMode": .string("managed"), "cliState": .string("idle"), "processAlive": .bool(false)]
        XCTAssertEqual(CLISessionDirectory.section(meta, managed: true), .history)
        XCTAssertEqual(CLISessionDirectory.section(meta), .history)
        let runningLegacy: [String: JSONValue] = [
            "controlMode": .string("managed"), "cliState": .string("completed"),
            "processAlive": .bool(true), "pid": .number(1237), "stale": .bool(false),
            "processStartedAt": .string("2026-11-27T09:00:00Z"), "lastObservedAt": .string("2026-11-27T10:00:00Z"),
        ]
        XCTAssertEqual(CLISessionDirectory.section(runningLegacy, managed: true), .history)
        XCTAssertFalse(CLISessionDirectory.isVisibleOnHome(runningLegacy))
        var desktopNative = runningLegacy
        desktopNative["controlMode"] = .string("native-queue")
        desktopNative["desktopNative"] = .bool(true)
        desktopNative["nativeRole"] = .string("primary")
        desktopNative["sessionScope"] = .string("current")
        XCTAssertTrue(CLISessionDirectory.isVisibleOnHome(desktopNative))
        let observed: [String: JSONValue] = ["controlMode": .string("read-only"), "pid": .number(42),
            "processStartedAt": .string("2026-11-27T09:00:00Z"), "lastObservedAt": .string("2026-11-27T10:00:00Z"), "stale": .bool(false)]
        XCTAssertEqual(CLISessionDirectory.section(observed, managed: true), .history)
        XCTAssertEqual(CLISessionDirectory.section(observed.merging(["processAlive": .bool(true)]) { _, new in new }, managed: true), .current)
    }

    func testInactiveManagedFailureIsHistoricalAndCurrentProcessesComeFirst() {
        let stopped: [String: JSONValue] = ["controlMode": .string("managed"), "cliState": .string("failed"), "processAlive": .bool(false), "pid": .null]
        XCTAssertEqual(CLISessionDirectory.section(stopped, managed: true), .history)
        XCTAssertEqual(CLISessionSection.allCases.first, .current)
        let live = stopped.merging(["processAlive": .bool(true), "pid": .number(42)]) { _, new in new }
        XCTAssertEqual(CLISessionDirectory.section(live, managed: true), .history)
        XCTAssertEqual(CLISessionDirectory.latestMetadata(live, cached: stopped), live)
        XCTAssertEqual(CLIStateLabel.syncDimension(cliState: "failed", stale: false, machineOnline: true, automaticRetry: true, synchronizing: false).code, "Synced")
    }

    func testPreparedRecoveryIsDiscoverableWithoutClaimingLiveProcess() {
        let metadata: [String: JSONValue] = ["controlMode": .string("managed"), "cliState": .string("recovery_pending"), "processAlive": .bool(false), "pid": .null, "nativeSessionId": .string("2eebab4b-native")]
        let row = SessionDescriptor(id: "managed-uuid", instanceId: "cloudcode.remoteai", title: "Prepared", state: .idle, updatedAt: Date())
        XCTAssertEqual(CLISessionDirectory.section(metadata, activeProcessCount: 0, managed: true), .recovery)
        XCTAssertEqual(CLISessionDirectory.section(metadata, activeProcessCount: 0), .history)
        XCTAssertTrue(CLISessionDirectory.matches("2eebab4b-native", session: row, metadata: metadata))
        XCTAssertTrue(CLISessionDirectory.matches("managed-uuid", session: row, metadata: metadata))
        XCTAssertFalse(CLISessionDirectory.matches("different-uuid", session: row, metadata: metadata))
    }

    func testCLIReceiptQueryFailureNeverResends() async throws {
        let transport = CLIReceiptTransport(status: "FAILED", queryError: .timeout)
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", action: "sendMessage")
        do { _ = try await transport.reconcileCLISend(command); XCTFail("Expected timeout") }
        catch {
            guard case .remote("CLI_RECEIPT_UNKNOWN", _) = error as? TransportError else { return XCTFail("A read failure cannot reject the original send") }
        }
        let actions = await transport.actions
        XCTAssertEqual(actions, ["getCommandOutcome"])
    }

    @MainActor
    func testFailedReceiptReadsKeepOriginalPayloadAndNeverResubmit() async throws {
        for failure in [TransportError.timeout, .malformedData, .remote("CAPABILITY_DENIED", "Receipt query denied")] {
            let transport = CLIReceiptTransport(status: "UNKNOWN_DELIVERY", queryError: failure,
                sendError: .remote("CLI_SEND_DELIVERY_UNKNOWN", "No native receipt"))
            let cache = try SQLiteStore.inMemory()
            let store = WorkspaceStore(transport: transport, cache: cache)
            store.machine.state = .online
            let id = UUID()
            _ = await store.send(text: "once", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
            for _ in 0..<2 {
                _ = await store.send(text: "once", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
                XCTAssertEqual(store.commandStates[id], .unknown)
                let pending = try await cache.values(RemoteCommand.self, keyPrefix: "pending.")
                XCTAssertEqual(pending.first?.commandId, id)
                XCTAssertEqual(pending.first?.payload["text"]?.stringValue, "once")
            }
            let actions = await transport.actions
            XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
            XCTAssertEqual(actions.filter { $0 == "getCommandOutcome" }.count, 2)
        }
    }

    @MainActor
    func testCLISuspendDuringSendOrReceiptCheckKeepsOriginalPendingCommand() async throws {
        for checking in [false, true] {
            let transport = CLIReceiptTransport(status: "COMPLETED", sendError: checking ? .remote("CLI_SEND_DELIVERY_UNKNOWN", "Pending") : nil)
            let cache = try SQLiteStore.inMemory()
            let store = WorkspaceStore(transport: transport, cache: cache)
            store.machine.state = .online
            let id = UUID()
            if checking {
                _ = await store.send(text: "once", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
                await transport.delayNextReceipt()
            } else {
                await transport.delayNextSend()
            }
            let request = Task { await store.send(text: "once", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id) }
            for _ in 0..<100 {
                if await transport.receiptReadPaused { break }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
            let paused = await transport.receiptReadPaused
            XCTAssertTrue(paused)
            let inFlight = await store.pendingCLIReceipt(runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s")
            XCTAssertEqual(inFlight?.commandId, id)
            XCTAssertEqual(store.dispatchedCLISends["s"], id)
            XCTAssertEqual(store.commandStates[id], .executing)
            await store.suspend()
            await transport.releaseReceipt()
            let accepted = await request.value
            XCTAssertFalse(accepted)
            XCTAssertEqual(store.commandStates[id], .unknown)
            let reopened = WorkspaceStore(transport: transport, cache: cache)
            reopened.machine.state = .online
            let pending = await reopened.pendingCLIReceipt(runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s")
            XCTAssertEqual(pending?.commandId, id)
            let confirmed = await reopened.send(text: "once", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
            XCTAssertTrue(confirmed)
            XCTAssertEqual(reopened.commandStates[id], .completed)
            let actions = await transport.actions
            XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
            await reopened.suspend()
        }
    }

    @MainActor
    func testCLIReopenDuringFirstSendTracksUnknownAndSettlesBeforeSlowHistory() async throws {
        let transport = CLIReceiptTransport(status: "COMPLETED", sendError: .remote("CLI_SEND_DELIVERY_UNKNOWN", "Pending"))
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil, config: ["cliMobile": .bool(true)])
        store.runtimes = [runtime]
        store.instances = [instance]
        store.sessions = [SessionDescriptor(id: "s", instanceId: instance.id, title: "CLI", state: .idle, updatedAt: Date())]
        let id = UUID()
        await transport.delayNextSend()
        let first = Task { await store.send(text: "once", runtimeId: runtime.id, instanceId: instance.id, sessionId: "s", commandId: id) }
        for _ in 0..<100 {
            if await transport.receiptReadPaused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let original = await store.pendingCLIReceipt(runtimeId: runtime.id, instanceId: instance.id, sessionId: "s")
        XCTAssertEqual(original?.commandId, id)
        XCTAssertEqual(store.commandStates[id], .executing)
        await transport.releaseReceipt()
        _ = await first.value
        XCTAssertEqual(store.commandStates[id], .unknown)
        await transport.delayNextHistory()
        let check = Task { await store.send(text: "once", runtimeId: runtime.id, instanceId: instance.id, sessionId: "s", commandId: id) }
        for _ in 0..<100 {
            if await transport.receiptReadPaused, store.dispatchedCLISends["s"] == nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let historyPaused = await transport.receiptReadPaused
        XCTAssertTrue(historyPaused)
        XCTAssertEqual(store.commandStates[id], .completed)
        XCTAssertNil(store.dispatchedCLISends["s"])
        await transport.releaseReceipt()
        let confirmed = await check.value
        XCTAssertTrue(confirmed)
        let actions = await transport.actions
        XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
        await store.suspend()
    }

    @MainActor
    func testRejectedCLITextRestoresOnlyIntoUntouchedDraftAndClearsOnSuccess() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = CLIReceiptTransport(status: "FAILED", sendError: .remote("CAPABILITY_DENIED", "Not ready"))
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        _ = await store.send(text: "保留文字", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s")
        let reopened = WorkspaceStore(transport: CLIReceiptTransport(status: "COMPLETED"), cache: cache)
        reopened.machine.state = .online
        let saved = await reopened.draft(sessionId: "s")
        let draft = CLIComposerDraft()
        draft.restoreFailedText(saved)
        XCTAssertEqual(draft.text, "保留文字")
        let edited = CLIComposerDraft()
        edited.text = "新的内容"
        edited.text = ""
        edited.restoreFailedText(saved)
        XCTAssertEqual(edited.text, "")
        let sent = await reopened.send(text: draft.text, runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s")
        XCTAssertTrue(sent)
        let after = await reopened.draft(sessionId: "s")
        XCTAssertEqual(after, "")
        try await cache.saveDraft("新草稿", sessionId: "s")
        try await cache.clearDraft(matching: saved, sessionId: "s")
        let newer = await reopened.draft(sessionId: "s")
        XCTAssertEqual(newer, "新草稿")
    }

    @MainActor
    func testUnavailableConversationSendKeepsTextAndAttachmentsInDraft() {
        let attachment = PendingAttachment(name: "note.txt", contentType: "text/plain", data: Data([1, 2, 3]))
        let draft = CLIComposerDraft()
        draft.text = "保留在当前对话"
        draft.attachments = [attachment]
        draft.pendingSend = draft.nextAttempt()

        XCTAssertFalse(draft.finish(accepted: false, state: nil))
        XCTAssertEqual(draft.text, "保留在当前对话")
        XCTAssertEqual(draft.attachments, [attachment])
        XCTAssertNil(draft.pendingSend)
    }

    @MainActor
    func testCLIRefusesSendWhenPendingCommandCannotBeSaved() async throws {
        let transport = CLIReceiptTransport(status: "COMPLETED")
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        let id = UUID()
        let accepted = await store.send(text: String(repeating: "x", count: SQLiteStore.maxKVBytes + 1),
            runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
        XCTAssertFalse(accepted)
        XCTAssertEqual(store.commandStates[id], .failed)
        let actions = await transport.actions
        XCTAssertFalse(actions.contains("sendMessage"))
        await store.suspend()
    }

    func testExpiredCLIConnectionCannotReplayMissingReceipt() async throws {
        let transport = CLIReceiptTransport(status: "NOT_FOUND")
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", action: "sendMessage")
        let state = try await transport.reconcileCLISend(command) { false }
        XCTAssertEqual(state, .unknown)
        let actions = await transport.actions
        XCTAssertEqual(actions, ["getCommandOutcome"])
    }

    @MainActor
    func testReopenedCLIRecoversExactUnknownReceiptWithoutAnOptimisticBubble() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = CLIReceiptTransport(status: "UNKNOWN_DELIVERY", sendError: .remote("CLI_SEND_DELIVERY_UNKNOWN", "No receipt"))
        let original = WorkspaceStore(transport: transport, cache: cache)
        original.machine.state = .online
        let id = UUID()
        _ = await original.send(text: "original prompt", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
        let reopened = WorkspaceStore(transport: transport, cache: cache)
        reopened.machine.state = .online
        let wrongRoute = await reopened.pendingCLIReceipt(runtimeId: "runtime.cloudcode", instanceId: "cloudcode.remoteai", sessionId: "s")
        XCTAssertNil(wrongRoute)
        let pending = await reopened.pendingCLIReceipt(runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s")
        XCTAssertEqual(pending?.commandId, id)
        XCTAssertEqual(pending?.payload["text"]?.stringValue, "original prompt")
        XCTAssertEqual(reopened.commandStates[id], .unknown)
        XCTAssertTrue(reopened.messagesBySession["s", default: []].isEmpty)
        _ = await reopened.send(text: "original prompt", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
        let actions = await transport.actions
        XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
        XCTAssertEqual(actions.last, "getCommandOutcome")
    }

    @MainActor
    func testCancellationAndMalformedReplyAfterCLISubmissionKeepUnknownReceipt() async throws {
        for cancelled in [false, true] {
            let transport = CLIReceiptTransport(status: "UNKNOWN_DELIVERY", sendError: cancelled ? nil : .malformedData, cancelSend: cancelled)
            let cache = try SQLiteStore.inMemory()
            let store = WorkspaceStore(transport: transport, cache: cache)
            store.machine.state = .online
            let id = UUID()
            let accepted = await store.send(text: "once", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
            XCTAssertFalse(accepted)
            XCTAssertEqual(store.commandStates[id], .unknown)
            let pending = try await cache.values(RemoteCommand.self, keyPrefix: "pending.")
            XCTAssertEqual(pending.first?.commandId, id)
            _ = await store.send(text: "once", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", commandId: id)
            let actions = await transport.actions
            XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
            XCTAssertEqual(actions.last, "getCommandOutcome")
        }
    }

    func testMalformedAndRejectedReceiptEnvelopesDoNotRejectTheOriginalSend() async throws {
        let command = RemoteCommand.make(machineId: "my-pc", runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", action: "sendMessage")
        for response in [
            CommandResponseEnvelope(ok: false, result: nil, error: RemoteErrorPayload(code: "CAPABILITY_DENIED", message: "Read denied", retryable: false, details: nil), idempotentReplay: nil),
            CommandResponseEnvelope(ok: true, result: .object([:]), error: nil, idempotentReplay: nil),
            CommandResponseEnvelope(ok: true, result: .object(["status": .string("COMPLETED"), "outcome": .string("invalid")]), error: nil, idempotentReplay: nil),
            CommandResponseEnvelope(ok: true, result: .object(["status": .string("FAILED"), "outcome": .object(["ok": .bool(true)])]), error: nil, idempotentReplay: nil),
            CommandResponseEnvelope(ok: true, result: .object(["status": .string("FAILED"), "outcome": .object(["ok": .bool(false)])]), error: nil, idempotentReplay: nil)
        ] {
            let transport = CLIReceiptTransport(status: "UNKNOWN_DELIVERY", receiptResponse: response)
            do { _ = try await transport.reconcileCLISend(command); XCTFail("Expected unknown receipt") }
            catch {
                guard case .remote("CLI_RECEIPT_UNKNOWN", _) = error as? TransportError else { return XCTFail("Only a valid original outcome can reject the send") }
            }
            let actions = await transport.actions
            XCTAssertEqual(actions, ["getCommandOutcome"])
        }
    }
    func testLargeCLIToolPagesCrossRelayLimitWithoutLosingHistory() async throws {
        let mock = MockTransport(historyCount: 0)
        let transport = BoundedCLIHistoryTransport(base: mock)
        try await transport.connect()
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let rows = (0..<55).map { index in
            ServerMessage(messageId: String(format: "cli-tool-%04d", index), sessionId: "large-cli",
                          role: "tool", content: String(repeating: "large command output ", count: 550) + "\(index)",
                          externalId: nil, createdAt: at)
        }
        for row in rows { await mock.appendHistoryMessage(row) }
        var page = try await transport.loadRecent(machineId: "my-pc", runtimeId: "runtime.codex", instanceId: "codex.6", sessionId: "large-cli", limit: 50)
        var received = page.items
        var pages = 1
        while page.hasMore && pages < 12 {
            let cursor = try XCTUnwrap(page.beforeCursor)
            page = try await transport.loadBefore(machineId: "my-pc", runtimeId: "runtime.codex", instanceId: "codex.6", sessionId: "large-cli", before: cursor, limit: 40)
            received = page.items + received
            pages += 1
        }
        XCTAssertFalse(page.hasMore)
        XCTAssertEqual(received.map(\.id), rows.map(\.messageId))
        XCTAssertEqual(received.map(\.text), rows.map(\.content))
        XCTAssertEqual(Set(received.map(\.id)).count, rows.count)
        let rejected = await transport.rejectedPages
        XCTAssertGreaterThan(rejected, 0)
        let writes = await transport.writeCount
        XCTAssertEqual(writes, 0)
    }

    func testCLIHistoryReadDoesNotRetryDisconnectionOrWebErrors() async throws {
        for (runtime, failure) in [("runtime.codex", TransportError.disconnected), ("runtime.codex", .timeout), ("runtime.codex", .malformedData), ("runtime.web", .remote("INTERNAL_ERROR", "Internal error"))] {
            let transport = BoundedCLIHistoryTransport(base: MockTransport(historyCount: 0), failure: failure)
            do {
                _ = try await transport.loadRecent(machineId: "my-pc", runtimeId: runtime, instanceId: "codex.6", sessionId: "large-cli", limit: 50)
                XCTFail("Expected read failure")
            } catch { XCTAssertEqual(error as? TransportError, failure) }
            let attempts = await transport.readAttempts
            XCTAssertEqual(attempts, 1)
        }
    }

    func testSingleOversizedCLIRecordTerminatesBoundedRead() async throws {
        let transport = BoundedCLIHistoryTransport(base: MockTransport(historyCount: 0), failure: .remote("INTERNAL_ERROR", "Internal error"))
        do {
            _ = try await transport.loadRecent(machineId: "my-pc", runtimeId: "runtime.cloudcode", instanceId: "cloudcode.remoteai", sessionId: "large-cli", limit: 100)
            XCTFail("Expected oversized record failure")
        } catch { XCTAssertEqual(error as? TransportError, .remote("INTERNAL_ERROR", "Internal error")) }
        let attempts = await transport.readAttempts
        XCTAssertEqual(attempts, 7)
    }

    @MainActor
    func testSparseCLICacheDoesNotSkipMiddleHistoryOrSameTimestampRows() async throws {
        let mock = MockTransport(historyCount: 0)
        let cache = try SQLiteStore.inMemory()
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let rows = (0..<135).map { i in
            ServerMessage(messageId: String(format: "cli-msg-%04d", i), sessionId: "codex6-a",
                          role: i.isMultiple(of: 2) ? "user" : "assistant", content: "row \(i)",
                          externalId: nil, createdAt: date)
        }
        for row in rows { await mock.appendHistoryMessage(row) }
        // Reproduces the physical phone: oldest live events plus a recent page.
        try await cache.upsertMessages([rows[0].chatMessage, rows[17].chatMessage])
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first { $0.id == "runtime.codex" })
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first { $0.id == "codex.6" })
        await store.refreshSessions(runtime: runtime, instance: instance)
        await mock.pauseNextRecentHistoryForTesting()
        let initialLoad = Task { await store.loadCLIConversation("codex6-a") }
        await mock.waitForRecentHistoryPauseForTesting()
        XCTAssertEqual(store.messagesBySession["codex6-a"]?.map(\.id), [rows[0].messageId, rows[17].messageId])

        let beforeInitialRead = await mock.actionAttemptCount("loadMessagesBefore")
        await store.loadOlder("codex6-a")
        let duringInitialRead = await mock.actionAttemptCount("loadMessagesBefore")
        XCTAssertEqual(duringInitialRead, beforeInitialRead, "A sparse local row must not anchor a remote page")
        await mock.releaseRecentHistoryForTesting()
        await initialLoad.value

        for _ in 0..<3 { await store.loadOlder("codex6-a") }
        let actual = store.messagesBySession["codex6-a", default: []]
        XCTAssertEqual(actual.map(\.id), rows.map(\.messageId))
        XCTAssertEqual(Set(actual.map(\.id)).count, 135)
        XCTAssertEqual(store.hasMoreBySession["codex6-a"], false)
        await store.loadCLIConversation("codex6-a")
        XCTAssertEqual(store.messagesBySession["codex6-a"]?.count, 135)
        XCTAssertEqual(store.hasMoreBySession["codex6-a"], false, "Reopening the same tail must preserve the end of older history")
        let readsBeforeExhaustedLoad = await mock.actionAttemptCount("loadMessagesBefore")
        await store.loadOlder("codex6-a")
        let readsAfterExhaustedLoad = await mock.actionAttemptCount("loadMessagesBefore")
        XCTAssertEqual(readsAfterExhaustedLoad, readsBeforeExhaustedLoad)
        await store.suspend()
    }

    @MainActor
    func testCLIRecentRereadKeepsAdvancedOlderHistoryCursor() async throws {
        let (_, store, rows) = try await makeCLIHistoryPagingFixture(messageCount: 135)
        let sessionId = "codex6-a"
        await store.loadOlder(sessionId)
        XCTAssertEqual(store.messagesBySession[sessionId]?.map(\.id), rows.dropFirst(45).map(\.messageId))

        await store.loadCLIConversation(sessionId)
        await store.loadOlder(sessionId)

        XCTAssertEqual(store.messagesBySession[sessionId]?.map(\.id), rows.dropFirst(5).map(\.messageId),
                       "The next page must reach beyond the older page already loaded before reopening")
        await store.suspend()
    }

    @MainActor
    func testDisjointCLIRecentHistoryDoesNotLoseGapToInFlightOlderPage() async throws {
        let (mock, store, rows) = try await makeCLIHistoryPagingFixture(messageCount: 135)
        let sessionId = "codex6-a"
        await store.loadOlder(sessionId)
        await mock.pauseNextOlderHistoryForTesting()
        let oldPage = Task { await store.loadOlder(sessionId) }
        await mock.waitForOlderHistoryPauseForTesting()

        // These messages accumulate on Windows without any live event or delta filling the gap.
        let appended = (rows.count..<(rows.count + 80)).map { cliHistoryPagingRow($0, at: rows[0].createdAt) }
        for row in appended { await mock.appendHistoryMessage(row) }
        await store.loadCLIConversation(sessionId)
        let reopenedIDs = Set(store.messagesBySession[sessionId, default: []].map(\.id))
        XCTAssertEqual(store.messagesBySession[sessionId]?.last?.id, appended.last?.messageId)
        XCTAssertFalse(reopenedIDs.contains(appended[0].messageId), "The new recent page must be disjoint for this fixture")

        await mock.releaseOlderHistoryForTesting()
        await oldPage.value
        await store.loadOlder(sessionId)

        let actualIDs = Set(store.messagesBySession[sessionId, default: []].map(\.id))
        XCTAssertTrue(appended.allSatisfy { actualIDs.contains($0.messageId) },
                      "The next page must fill the gap beneath the new tail, even after the old page returns")
        XCTAssertTrue(rows.dropFirst(45).allSatisfy { actualIDs.contains($0.messageId) })
        await store.suspend()
    }

    @MainActor
    func testLateCLIRecentHistoryDoesNotRewindOlderPageCursor() async throws {
        let (mock, store, rows) = try await makeCLIHistoryPagingFixture(messageCount: 135)
        await mock.pauseNextRecentHistoryForTesting()
        let recentLoad = Task { await store.loadSession("codex6-a") }
        await mock.waitForRecentHistoryPauseForTesting()

        await store.loadOlder("codex6-a")
        await mock.releaseRecentHistoryForTesting()
        await recentLoad.value
        await store.loadOlder("codex6-a")

        let messageIDs = Set(store.messagesBySession["codex6-a", default: []].map(\.id))
        XCTAssertEqual(messageIDs.count, 130)
        XCTAssertTrue(messageIDs.contains(rows[5].messageId))
        XCTAssertFalse(messageIDs.contains(rows[4].messageId))
        await store.suspend()
    }

    @MainActor
    func testRecentCLIHistoryCompletingBeforeOlderPageKeepsOlderCursor() async throws {
        let (mock, store, rows) = try await makeCLIHistoryPagingFixture(messageCount: 135)
        await mock.pauseNextOlderHistoryForTesting()
        let olderLoad = Task { await store.loadOlder("codex6-a") }
        await mock.waitForOlderHistoryPauseForTesting()

        await store.loadSession("codex6-a")
        await mock.releaseOlderHistoryForTesting()
        await olderLoad.value
        await store.loadOlder("codex6-a")

        let messageIDs = Set(store.messagesBySession["codex6-a", default: []].map(\.id))
        XCTAssertEqual(messageIDs.count, 130)
        XCTAssertTrue(messageIDs.contains(rows[5].messageId))
        XCTAssertFalse(messageIDs.contains(rows[4].messageId))
        await store.suspend()
    }

    @MainActor
    func testLateCLIRecentHistoryDoesNotReopenExhaustedOlderPages() async throws {
        let (mock, store, _) = try await makeCLIHistoryPagingFixture(messageCount: 80)
        await mock.pauseNextRecentHistoryForTesting()
        let recentLoad = Task { await store.loadSession("codex6-a") }
        await mock.waitForRecentHistoryPauseForTesting()

        await store.loadOlder("codex6-a")
        XCTAssertEqual(store.hasMoreBySession["codex6-a"], false)
        await mock.releaseRecentHistoryForTesting()
        await recentLoad.value

        let olderReadCount = await mock.actionAttemptCount("loadMessagesBefore")
        XCTAssertEqual(store.hasMoreBySession["codex6-a"], false)
        await store.loadOlder("codex6-a")
        let finalOlderReadCount = await mock.actionAttemptCount("loadMessagesBefore")
        XCTAssertEqual(finalOlderReadCount, olderReadCount)
        await store.suspend()
    }

    @MainActor
    func testCLIHistoryFollowsSourceCursorWithUnorderedSameTimestampIDs() async throws {
        let sessionId = "codex6-a"
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        // A Codex JSONL page ends at an exact native ID in file order. Equal
        // timestamps and descending IDs deliberately disagree with display order.
        let rows = (0..<135).reversed().map { cliHistoryPagingRow($0, at: date) }
        let transport = SourceOrderedCLIHistoryTransport(rows: rows)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        // A wrapper transport follows the real pairing gate, unlike MockTransport.
        // Use a unique simulator-only key and remove it after the test.
        let machineId = "cli-source-cursor-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x41, count: 32))
        store.machine = MachineMetadata(id: machineId, name: "History cursor regression", state: .connecting)
        try await store.cache.setLastSequence(1200)
        let started = await store.start()
        XCTAssertTrue(started, store.errors["connection"] ?? "Store did not start")
        let runtime = try XCTUnwrap(store.runtimes.first { $0.id == "runtime.codex" })
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first { $0.id == "codex.6" })
        await store.refreshSessions(runtime: runtime, instance: instance)
        await store.loadCLIConversation(sessionId)
        await store.loadOlder(sessionId)
        await store.loadCLIConversation(sessionId)
        await store.loadOlder(sessionId)
        await store.loadOlder(sessionId)
        await store.loadOlder(sessionId)

        let anchors = await transport.olderAnchors
        XCTAssertEqual(anchors, [rows[85].messageId, rows[45].messageId, rows[5].messageId])
        let actualIDs = store.messagesBySession[sessionId, default: []].map(\.id)
        XCTAssertEqual(actualIDs.count, rows.count)
        XCTAssertEqual(Set(actualIDs), Set(rows.map(\.messageId)))
        XCTAssertEqual(store.hasMoreBySession[sessionId], false)
        await store.suspend()
    }

    @MainActor
    func testLateCLIRecentHistoryDoesNotRestoreDeletedSession() async throws {
        let (mock, store, _) = try await makeCLIHistoryPagingFixture(messageCount: 80)
        let sessionId = "codex6-a"
        await mock.pauseNextRecentHistoryForTesting()
        let recentLoad = Task { await store.loadCLIConversation(sessionId) }
        await mock.waitForRecentHistoryPauseForTesting()

        await mock.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: 1201,
            machineId: store.machine.id, runtimeId: "runtime.codex", instanceId: "codex.6",
            sessionId: sessionId, type: "SESSION_DELETED", payload: [:], createdAt: Date()), deliverLive: true)
        for _ in 0..<100 {
            if !store.sessions.contains(where: { $0.id == sessionId }), store.messagesBySession[sessionId] == nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(store.sessions.contains { $0.id == sessionId }, "The server deletion must be applied before the reply returns")
        await mock.releaseRecentHistoryForTesting()
        await recentLoad.value

        XCTAssertFalse(store.sessions.contains { $0.id == sessionId })
        XCTAssertNil(store.messagesBySession[sessionId])
        XCTAssertNil(store.hasMoreBySession[sessionId])
        await store.suspend()
    }

    @MainActor
    func testCodexArchiveAcknowledgementInvalidatesInFlightHistoryWithoutAnEvent() async throws {
        let (mock, store, _) = try await makeCLIHistoryPagingFixture(messageCount: 80)
        let id = "codex6-a"
        let runtime = try XCTUnwrap(store.runtimes.first { $0.id == "runtime.codex" })
        let instance = try XCTUnwrap(store.instances.first { $0.id == "codex.6" })
        let session = try XCTUnwrap(store.sessions.first { $0.id == id })
        XCTAssertEqual(store.hasMoreBySession[id], true)

        await mock.pauseNextRecentHistoryForTesting()
        let recent = Task { await store.loadCLIConversation(id) }
        await mock.waitForRecentHistoryPauseForTesting()
        await mock.pauseNextOlderHistoryForTesting()
        let older = Task { await store.loadOlder(id) }
        await mock.waitForOlderHistoryPauseForTesting()

        let archived = await store.deleteSession(runtime: runtime, instance: instance, session: session)
        XCTAssertTrue(archived)
        XCTAssertNil(store.hasMoreBySession[id])
        await mock.releaseRecentHistoryForTesting()
        await mock.releaseOlderHistoryForTesting()
        await recent.value
        await older.value
        await store.loadCLIConversation(id)

        XCTAssertFalse(store.sessions.contains { $0.id == id })
        XCTAssertNil(store.messagesBySession[id])
        XCTAssertNil(store.hasMoreBySession[id])
        await store.suspend()
    }

    @MainActor
    private func makeCLIHistoryPagingFixture(messageCount: Int) async throws -> (MockTransport, WorkspaceStore, [ServerMessage]) {
        let mock = MockTransport(historyCount: 0)
        let cache = try SQLiteStore.inMemory()
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let rows = (0..<messageCount).map { cliHistoryPagingRow($0, at: at) }
        for row in rows { await mock.appendHistoryMessage(row) }
        let store = WorkspaceStore(transport: mock, cache: cache)
        await store.start()
        let runtime = try XCTUnwrap(store.runtimes.first { $0.id == "runtime.codex" })
        await store.refreshRuntime(runtime)
        let instance = try XCTUnwrap(store.instances.first { $0.id == "codex.6" })
        await store.refreshSessions(runtime: runtime, instance: instance)
        await store.loadSession("codex6-a")
        return (mock, store, rows)
    }

    private func cliHistoryPagingRow(_ index: Int, at: Date) -> ServerMessage {
        ServerMessage(messageId: String(format: "cli-msg-%04d", index), sessionId: "codex6-a",
                      role: index.isMultiple(of: 2) ? "user" : "assistant", content: "row \(index)",
                      externalId: nil, createdAt: at)
    }

    func testHistoricalCLIToolKeepsCanonicalIdentityTimeAndDetails() {
        let at = Date(timeIntervalSince1970: 1_790_000_000)
        let content = #"{"type":"function_call_output","call_id":"call-1","output":"done"}"#
        let message = ServerMessage(messageId: "cli-tool-123", sessionId: "observed",
                                    role: "tool", content: content, externalId: nil, createdAt: at).chatMessage
        XCTAssertEqual(message.id, "cli-tool-123")
        XCTAssertEqual(message.createdAt, at)
        XCTAssertEqual(message.kind, .toolEvent)
        XCTAssertEqual(message.detail, content)
        XCTAssertEqual(message.toolStatus, "Recorded")
    }

    func testClaudeRuntimeAndDistinctStates() throws {
        XCTAssertEqual(RuntimeKind(rawValue: "CloudCode")?.displayName, "Claude Code")
        XCTAssertEqual(CLIStateLabel.text("running"), "执行中")
        XCTAssertEqual(CLIStateLabel.text("initializing"), "正在初始化")
        XCTAssertEqual(CLIStateLabel.text("waiting_approval"), "等待审批")
        XCTAssertEqual(CLIStateLabel.text("rate_limited"), "请求限流")
        XCTAssertEqual(CLIStateLabel.text("calling_tool"), "正在调用工具")
        XCTAssertEqual(CLIStateLabel.text("stopped"), "已停止")
        XCTAssertEqual(CLIStateLabel.text("process_exited"), "CLI 进程已退出")
        XCTAssertEqual(CLIStateLabel.text("recovery_pending"), "等待新指令验证恢复")
        XCTAssertEqual(CLIStateLabel.text(nil), "状态未知")
    }

    func testCLIProtocolKeepsStrictActionsAndExistingWeb() throws {
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("respondApproval"))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("configureSession"))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("listCLIUpstreams"))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("saveCLIUpstream"))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("deleteCLIUpstream"))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("testCLIUpstream"))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("refreshCLIUpstreamModels"))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("recoverCLISession"))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("getCommandOutcome"))
        XCTAssertTrue(ProtocolSecurity.commandActions.contains("registerCurrentPage"))
        XCTAssertTrue(ProtocolSecurity.eventTypes.contains("CLI_STATUS"))
        XCTAssertFalse(ProtocolSecurity.commandActions.contains("killProcess"))
    }

    func testCommandOutcomePassesProtocolValidation() throws {
        let command = RemoteCommand.make(
            machineId: "machine-1",
            runtimeId: "runtime.codex",
            instanceId: "codex.remoteai",
            action: "getCommandOutcome",
            payload: ["commandId": .string(UUID().uuidString)]
        )

        XCTAssertNoThrow(try ProtocolSecurity.validate(command, expectedMachineId: "machine-1"))
    }

    func testUpstreamUsesHostAndWindowsCredentialAvailability() throws {
        let data = Data(#"{"id":"configured","label":"Windows","host":"provider.example","models":["configured-model"],"defaultModel":"configured-model","credentialAvailable":true,"health":"unknown"}"#.utf8)
        let upstream = try JSONDecoder().decode(CLIUpstream.self, from: data)
        XCTAssertEqual(upstream.host, "provider.example")
        XCTAssertTrue(upstream.credentialAvailable)
        XCTAssertEqual(upstream.models, ["configured-model"])
    }

    func testUpstreamManagementMetadataIsOptionalForOlderAgents() throws {
        let data = Data(#"{"id":"configured","label":"Windows","host":"provider.example","models":["configured-model"],"defaultModel":"configured-model","credentialAvailable":true,"health":"unknown"}"#.utf8)
        let upstream = try JSONDecoder().decode(CLIUpstream.self, from: data)

        XCTAssertNil(upstream.source)
        XCTAssertNil(upstream.editable)
        XCTAssertNil(upstream.removable)
        XCTAssertNil(upstream.availabilityReason)
        XCTAssertFalse(upstream.canEdit)
        XCTAssertFalse(upstream.canRemove)
    }

    func testRemoteAIOwnedUpstreamMetadataEnablesManagement() throws {
        let data = Data(#"{"id":"custom-provider","label":"Private","host":"provider.example","models":["model-a"],"defaultModel":"model-a","credentialAvailable":true,"health":"unknown","source":"remoteai","editable":true,"removable":true}"#.utf8)
        let upstream = try JSONDecoder().decode(CLIUpstream.self, from: data)

        XCTAssertEqual(upstream.source, "remoteai")
        XCTAssertTrue(upstream.canEdit)
        XCTAssertTrue(upstream.canRemove)
    }

    func testImportedUpstreamCanOnlyBeRemovedWhenExplicitlyRemovable() throws {
        let data = Data(#"{"id":"imported-provider","label":"Windows provider","host":"provider.example","models":["model-a"],"defaultModel":"model-a","credentialAvailable":false,"health":"unknown","source":"discovered","editable":true,"removable":true,"availabilityReason":"session-scoped credential cannot be reused"}"#.utf8)
        let upstream = try JSONDecoder().decode(CLIUpstream.self, from: data)

        XCTAssertEqual(upstream.availabilityReason, "session-scoped credential cannot be reused")
        XCTAssertFalse(upstream.canEdit)
        XCTAssertTrue(upstream.canRemove)
    }

    func testRichUpstreamMetadataDecodesBackwardCompatibly() throws {
        let data = Data(#"{"id":"upstream-custom-1","label":"Sync","host":"api.example.test","models":["m1","m2"],"defaultModel":"m1","credentialAvailable":true,"health":"verified","healthDetail":"HTTP 200","source":"remoteai","editable":true,"removable":true,"enabled":false,"keySet":true,"keyHint":"sk-1***90","secretRef":"cli-upstream-1","revision":5,"customModels":["m2"],"hiddenModels":[],"canTest":true,"canRefreshModels":true,"canManageModels":true}"#.utf8)
        let upstream = try JSONDecoder().decode(CLIUpstream.self, from: data)
        XCTAssertFalse(upstream.isEnabled)
        XCTAssertEqual(upstream.keyHint, "sk-1***90")
        XCTAssertEqual(upstream.revision, 5)
        XCTAssertTrue(upstream.canEditSettings)
        XCTAssertEqual(upstream.customModels, ["m2"])
    }

    func testThreeDimensionCLIStatesAndNaturalLanguageGrouping() {
        XCTAssertEqual(CLIStateLabel.connectionText("Connected"), "已连接")
        XCTAssertEqual(CLIStateLabel.connectionText("Reconnecting"), "重连中")
        XCTAssertEqual(CLIStateLabel.taskText("waiting_user"), "等待用户输入")
        XCTAssertEqual(CLIStateLabel.syncText("Delivery Unknown"), "发送回执未知")
        let sync = CLIStateLabel.syncDimension(cliState: "running", stale: true, machineOnline: false, automaticRetry: false, synchronizing: false)
        XCTAssertEqual(sync.code, "Stale")
        XCTAssertTrue(sync.isWarning)

        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let user = ChatMessage(id: "u1", sessionId: "s1", sequence: 1, role: .user, kind: .text, text: "请修复中文进度", createdAt: now)
        let tool1 = ServerMessage(messageId: "cli-tool-1", sessionId: "s1", role: "tool", content: #"{"name":"Bash","command":"ls"}"#, externalId: nil, createdAt: now).chatMessage
        let tool2 = ServerMessage(messageId: "cli-tool-2", sessionId: "s1", role: "tool", content: #"{"type":"function_call_output","output":"ok"}"#, externalId: nil, createdAt: now).chatMessage
        let assistant = ChatMessage(id: "a1", sessionId: "s1", sequence: 2, role: .assistant, kind: .text, text: "\u{001B}[32m已完成验证\u{001B}[0m", createdAt: now)

        let collapsed = CLIConversationFormatter.groupMessages([user, tool1, tool1, tool2, assistant], search: "", showTechnicalLogs: false)
        XCTAssertEqual(collapsed.count, 3)
        if case .toolGroup(_, let items) = collapsed[1] {
            XCTAssertEqual(items.count, 2)
        } else {
            XCTFail("Expected collapsed tool group")
        }
        XCTAssertEqual(CLIConversationFormatter.cleanNaturalText(assistant.text), "已完成验证")
    }

    @MainActor
    func testCLIErrorHistoryRetainedAcrossReloadAndRedactsSecrets() async throws {
        let mock = MockTransport(historyCount: 0)
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: mock, cache: cache)
        let errJSON = JSONValue.object([
            "code": .string("HTTP_429"),
            "message": .string("Rate limit reached Authorization: Bearer sk-verysecret123456"),
            "source": .string("model-api"),
            "retryAfterSeconds": .number(30),
            "at": .string("2026-11-26T00:00:00Z")
        ])
        let statusEvent = RemoteEvent(
            protocolVersion: 1,
            eventId: UUID(),
            sequence: 1,
            machineId: "my-pc",
            runtimeId: "runtime.codex",
            instanceId: "codex.remoteai",
            sessionId: "s-err",
            type: "CLI_STATUS",
            payload: ["cliState": .string("rate_limited"), "errorHistory": .array([errJSON])],
            createdAt: Date()
        )
        let encoder = JSONEncoder.remoteAI
        let data = try encoder.encode(statusEvent)
        let decoded = try JSONDecoder.remoteAI.decode(RemoteEvent.self, from: data)
        XCTAssertEqual(decoded.type, "CLI_STATUS")

        let record = CLIErrorRecord.fromJSON(errJSON.objectValue!, fallbackSessionId: "s-err")
        XCTAssertEqual(record.code, "HTTP_429")
        XCTAssertEqual(record.sourceDisplayName, "模型 API")
        XCTAssertEqual(record.retryAfterSeconds, 30)
        XCTAssertFalse(record.message.contains("sk-verysecret123456"))
        try await cache.put([record], key: "cli.errors.s-err")
        await store.loadSession("s-err")
        XCTAssertEqual(store.cliErrorHistoryBySession["s-err"]?.count, 1)
        let unstamped = ["code": JSONValue.string("PROVIDER_TIMEOUT"), "message": JSONValue.string("provider timed out")]
        let first = CLIErrorRecord.fromJSON(unstamped, fallbackSessionId: "s-err")
        let second = CLIErrorRecord.fromJSON(unstamped, fallbackSessionId: "s-err")
        XCTAssertEqual(first.id, second.id)
        XCTAssertNil(first.at)
        XCTAssertEqual(first.source, "model-api")
    }
}

private actor CLIReconnectRejectionTransport: Transport {
    let base = MockTransport(historyCount: 0)
    private(set) var actions: [String] = []
    private(set) var sendIDs: [UUID] = []
    var isConnected: Bool { true }
    func connect() async throws { try await base.connect() }
    func disconnect() async {}
    func eventStream() async -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        actions.append(command.action)
        if command.action == "sendMessage" {
            sendIDs.append(command.commandId)
            if sendIDs.count == 1 { throw TransportError.disconnected }
            throw TransportError.remote("CAPABILITY_DENIED", "Windows upstream credentials or CLI unavailable")
        }
        if command.action == "getCommandOutcome" {
            return CommandResponseEnvelope(ok: true, result: .object(["status": .string("NOT_FOUND")]), error: nil, idempotentReplay: nil)
        }
        if command.action == "getSessionStatus" {
            return CommandResponseEnvelope(ok: true, result: .object(["cliState": .string("recovery_pending")]), error: nil, idempotentReplay: nil)
        }
        return try await base.execute(command)
    }
}

private actor CLISparseCatalogTransport: Transport {
    private var revision = 1
    private var emptyCatalog = false
    private let catalogReadGate: TranscriptCacheReadGate?
    private(set) var actions: [String] = []
    init(catalogReadGate: TranscriptCacheReadGate? = nil) { self.catalogReadGate = catalogReadGate }
    func setRevision(_ value: Int) { revision = value }
    func useEmptyCatalog() { emptyCatalog = true }
    var isConnected: Bool { true }
    func connect() async throws {}
    func disconnect() async {}
    func eventStream() async -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { AsyncStream { $0.finish() } }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        actions.append(command.action)
        let result: JSONValue
        if command.action == "listInstances" {
            var config: [String: JSONValue] = ["cliMobile": .bool(true), "upstreamCatalogRevision": .number(Double(revision))]
            if emptyCatalog { config["upstreamCatalog"] = .array([]) }
            result = try JSONValue.encode([ServerInstance(instanceId: "codex.remoteai", runtimeId: "runtime.codex",
                label: "Codex", kind: "remoteai-managed-cli", config: config, status: "ready", updatedAt: Date())])
        } else if command.action == "listCLIUpstreams" {
            result = .array([.object(["id": .string("existing-station"), "label": .string("Existing"),
                "host": .string("example.invalid"), "models": .array([.string(revision == 1 ? "existing-model" : "updated-model")]),
                "credentialAvailable": .bool(true), "health": .string("unknown")])])
            await catalogReadGate?.pause()
        } else { throw TransportError.remote("UNEXPECTED_ACTION", command.action) }
        return CommandResponseEnvelope(ok: true, result: result, error: nil, idempotentReplay: nil)
    }
}

private actor CLISnapshotTransport: Transport {
    var metadata: [String: JSONValue]
    let at: Date
    init(metadata: [String: JSONValue], at: Date) { self.metadata = metadata; self.at = at }
    func setMetadata(_ value: [String: JSONValue]) { metadata = value }
    var isConnected: Bool { true }
    func connect() async throws {}
    func disconnect() async {}
    func eventStream() async -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { AsyncStream { $0.finish() } }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        let result: JSONValue
        if command.action == "listSessions" {
            result = try JSONValue.encode([ServerSession(sessionId: "snapshot-session", runtimeId: "runtime.cloudcode", instanceId: "cloudcode.remoteai", externalId: "native-uuid", title: "Existing", canonicalUrl: nil, status: "idle", metadata: metadata, createdAt: at, updatedAt: at, lastVisited: nil)])
        } else { result = .object(metadata) }
        return CommandResponseEnvelope(ok: true, result: result, error: nil, idempotentReplay: nil)
    }
}

private actor CLIPersistedRejectionTransport: Transport {
    let base = MockTransport(historyCount: 0)
    let status: String
    private(set) var actions: [String] = []
    init(status: String) { self.status = status }
    var isConnected: Bool { get async { await base.isConnected } }
    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func eventStream() async -> AsyncStream<RemoteEvent> { await base.eventStream() }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { await base.healthStream() }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        actions.append(command.action)
        if command.action == "getCommandOutcome" {
            return CommandResponseEnvelope(ok: true, result: .object([
                "status": .string(status), "outcome": .object(["ok": .bool(false),
                    "error": .object(["code": .string("CAPABILITY_DENIED"), "message": .string("Windows upstream credentials or CLI unavailable"), "retryable": .bool(false)])])
            ]), error: nil, idempotentReplay: nil)
        }
        return try await base.execute(command)
    }
}

// Targeted regression for the acceptance event observed on the physical phone.
final class CLIQueueEventTests: XCTestCase {
    @MainActor
    private func startPaired(_ store: WorkspaceStore, machineId: String) async throws {
        // A wrapper transport follows the real pairing gate, unlike MockTransport.
        // Use a unique simulator-only key and remove it after each test.
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x41, count: 32))
        store.machine = MachineMetadata(id: machineId, name: "Queue regression", state: .connecting)
        try await store.cache.setLastSequence(1200)
        let started = await store.start()
        XCTAssertTrue(started, store.errors["connection"] ?? "Store did not start")
        XCTAssertEqual(store.machine.state, .online)
    }

    @MainActor
    private func applyAcceptance(_ id: UUID, sequence: Int64, store: WorkspaceStore, transport: CLIQueueEventTransport) async throws {
        await transport.base.injectEvent(RemoteEvent(protocolVersion: 1, eventId: UUID(), sequence: sequence,
            machineId: store.machine.id, runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s",
            type: "COMMAND_RESULT", payload: ["commandId": .string(id.uuidString), "ok": .bool(true)], createdAt: Date()), deliverLive: true)
        for _ in 0..<100 {
            if (try await store.cache.lastSequence()) >= sequence { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let applied = try await store.cache.lastSequence()
        XCTAssertGreaterThanOrEqual(applied, sequence)
    }

    @MainActor
    func testAcceptanceEventKeepsQueuePendingUntilReceiptAndPersistsSettlement() async throws {
        for cancelled in [false, true] {
            let transport = CLIQueueEventTransport()
            let cache = try SQLiteStore.inMemory()
            let store = WorkspaceStore(transport: transport, cache: cache)
            let machineId = "machine-queue-event-\(UUID().uuidString)"
            defer { PairingKeyStore.deletePairing(machineId: machineId) }
            try await startPaired(store, machineId: machineId)
            let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
            let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
            let id = UUID()
            let accepted = await store.send(text: "queued correction", runtimeId: runtime.id, instanceId: instance.id, sessionId: "s", commandId: id)
            XCTAssertTrue(accepted)
            try await applyAcceptance(id, sequence: 1201, store: store, transport: transport)
            XCTAssertEqual(store.commandStates[id], .queued)
            XCTAssertEqual(store.cliSendRecords["s"]?.first?.state, .queued)
            let pending = try await cache.values(RemoteCommand.self, keyPrefix: "pending.")
            XCTAssertTrue(pending.contains { $0.commandId == id })
            await transport.receipts.setOutcome(cancelled: cancelled)
            _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus")
            // A replayed acceptance must also preserve a terminal rejection.
            try await applyAcceptance(id, sequence: 1202, store: store, transport: transport)
            XCTAssertEqual(store.commandStates[id], cancelled ? .failed : .completed)
            XCTAssertFalse(store.cliReceipts["s"]?.contains("尚未执行") == true)
            let saved = try await cache.get([CLISendRecord].self, key: "cli.sendRecords.\(store.machine.id).s")
            XCTAssertEqual(saved?.count, 1)
            XCTAssertEqual(saved?.first?.text, "queued correction")
            XCTAssertEqual(saved?.first?.state, cancelled ? .failed : .completed)
            let remaining = try await cache.values(RemoteCommand.self, keyPrefix: "pending.")
            XCTAssertFalse(remaining.contains { $0.commandId == id })
            XCTAssertTrue(store.messagesBySession["s", default: []].isEmpty)
            let actions = await transport.receipts.actions
            XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
            await store.suspend()
        }
    }

    @MainActor
    func testAcceptanceDuringReceiptReadCannotBlockSettlementOrReviveLateQueue() async throws {
        let transport = CLIQueueEventTransport()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        let machineId = "machine-queue-event-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try await startPaired(store, machineId: machineId)
        let runtime = RuntimeDescriptor(id: "runtime.codex", machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: "codex.remoteai", runtimeId: runtime.id, name: "CLI", subtitle: nil)
        let id = UUID()
        _ = await store.send(text: "one correction", runtimeId: runtime.id, instanceId: instance.id, sessionId: "s", commandId: id)
        await transport.receipts.delayNextReceipt()
        let delayed = Task { await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus") }
        for _ in 0..<100 {
            if await transport.receipts.receiptReadPaused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let paused = await transport.receipts.receiptReadPaused
        XCTAssertTrue(paused)
        try await applyAcceptance(id, sequence: 1201, store: store, transport: transport)
        await transport.receipts.setOutcome(cancelled: false)
        _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus")
        await transport.receipts.releaseReceipt()
        _ = await delayed.value
        XCTAssertEqual(store.commandStates[id], .completed)
        XCTAssertEqual(store.cliSendRecords["s"]?.first?.state, .completed)
        XCTAssertFalse(store.cliReceipts["s"]?.contains("尚未执行") == true)
        let actions = await transport.receipts.actions
        XCTAssertEqual(actions.filter { $0 == "sendMessage" }.count, 1)
        await store.suspend()
    }

    @MainActor
    func testAcceptanceBeforeSendRecordsLoadLeavesPersistedCLICommandReconcilable() async throws {
        let transport = CLIQueueEventTransport()
        let cache = try SQLiteStore.inMemory()
        let store = WorkspaceStore(transport: transport, cache: cache)
        let machineId = "machine-queue-event-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try await startPaired(store, machineId: machineId)
        let command = RemoteCommand.make(machineId: store.machine.id, runtimeId: "runtime.codex", instanceId: "codex.remoteai", sessionId: "s", action: "sendMessage", payload: ["text": .string("persisted correction")])
        try await cache.put(command, key: "pending.command.\(store.machine.id).\(command.commandId.uuidString.lowercased())")
        try await applyAcceptance(command.commandId, sequence: 1201, store: store, transport: transport)
        XCTAssertNil(store.commandStates[command.commandId])
        XCTAssertNil(store.cliSendRecords["s"])
        let runtime = RuntimeDescriptor(id: command.runtimeId, machineId: store.machine.id, kind: .codex, name: "Codex")
        let instance = InstanceDescriptor(id: command.instanceId, runtimeId: runtime.id, name: "CLI", subtitle: nil)
        await transport.receipts.setOutcome(cancelled: false)
        _ = await store.cliAction(runtime: runtime, instance: instance, sessionId: "s", action: "getSessionStatus")
        XCTAssertEqual(store.commandStates[command.commandId], .completed)
        let pending = try await cache.values(RemoteCommand.self, keyPrefix: "pending.")
        XCTAssertTrue(pending.isEmpty)
        let actions = await transport.receipts.actions
        XCTAssertFalse(actions.contains("sendMessage"))
        await store.suspend()
    }
}

private actor TranscriptCacheReadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var paused = false
    private var released = false

    func pause() async {
        paused = true
        guard !released else { return }
        await withCheckedContinuation { continuation in
            self.continuation = continuation
        }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

private actor CLISendCompletionProbe {
    private(set) var accepted: Bool?

    func record(_ accepted: Bool) {
        self.accepted = accepted
    }
}

private actor CLIReconnectHistoryTransport: Transport {
    let page: [ServerMessage]
    let pauseFirst: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var paused = false
    private(set) var reads = 0
    private(set) var requestedSessions: [String] = []
    init(page: [ServerMessage], pauseFirst: Bool = false) { self.page = page; self.pauseFirst = pauseFirst }
    func release() { continuation?.resume(); continuation = nil }
    var isConnected: Bool { true }
    func connect() async throws {}
    func disconnect() async {}
    func eventStream() async -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { AsyncStream { $0.finish() } }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        guard command.action == "loadRecentMessages" else {
            throw TransportError.remote("UNEXPECTED_ACTION", command.action)
        }
        reads += 1
        requestedSessions.append(command.sessionId ?? "")
        if pauseFirst && reads == 1 {
            await withCheckedContinuation { continuation = $0; paused = true }
            throw TransportError.disconnected
        }
        return CommandResponseEnvelope(ok: true, result: try JSONValue.encode(page), error: nil, idempotentReplay: nil)
    }
}

private actor CLIQueueEventTransport: Transport {
    let base = MockTransport(historyCount: 0, cliMobile: true)
    let receipts = CLIReceiptTransport(status: "COMPLETED", queued: true)
    var isConnected: Bool { get async { await base.isConnected } }
    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func eventStream() async -> AsyncStream<RemoteEvent> { await base.eventStream() }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { await base.healthStream() }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        if ["sendMessage", "getCommandOutcome", "getSessionStatus"].contains(command.action) {
            return try await receipts.execute(command)
        }
        // MockTransport validates its fixed fixture identity. The store keeps
        // its unique pairing identity; only fixture metadata requests are mapped.
        let fixtureCommand = RemoteCommand(protocolVersion: command.protocolVersion, commandId: command.commandId,
            machineId: "my-pc", runtimeId: command.runtimeId, instanceId: command.instanceId,
            sessionId: command.sessionId, action: command.action, payload: command.payload, createdAt: command.createdAt)
        return try await base.execute(fixtureCommand)
    }
}

private actor CLIReceiptTransport: Transport {
    var status: String
    let queryError: TransportError?
    let sendError: TransportError?
    let cancelSend: Bool
    let receiptResponse: CommandResponseEnvelope?
    private(set) var actions: [String] = []
    private(set) var submittedID: UUID?
    var queued: Bool
    var cancelled = false
    private var delayReceipt = false
    private var delaySend = false
    private var delayHistory = false
    private var receiptContinuation: CheckedContinuation<Void, Never>?
    private(set) var receiptReadPaused = false
    init(status: String, queryError: TransportError? = nil, queued: Bool = false, sendError: TransportError? = nil, cancelSend: Bool = false, receiptResponse: CommandResponseEnvelope? = nil) {
        self.status = status; self.queryError = queryError; self.queued = queued; self.sendError = sendError
        self.cancelSend = cancelSend; self.receiptResponse = receiptResponse
    }
    func setOutcome(cancelled: Bool) {
        self.cancelled = cancelled
        status = cancelled ? "FAILED" : "COMPLETED"
        queued = false
    }
    func delayNextReceipt() { delayReceipt = true }
    func delayNextSend() { delaySend = true }
    func delayNextHistory() { delayHistory = true }
    func releaseReceipt() {
        receiptReadPaused = false
        receiptContinuation?.resume()
        receiptContinuation = nil
    }
    var isConnected: Bool { true }
    func connect() async throws {}
    func disconnect() async {}
    func eventStream() async -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { AsyncStream { $0.finish() } }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        actions.append(command.action)
        if (command.action == "sendMessage" && delaySend) || (command.action == "loadRecentMessages" && delayHistory) {
            delaySend = false
            delayHistory = false
            await withCheckedContinuation { continuation in
                receiptContinuation = continuation
                receiptReadPaused = true
            }
            if command.action == "loadRecentMessages" {
                return CommandResponseEnvelope(ok: true, result: .array([]), error: nil, idempotentReplay: nil)
            }
        }
        if command.action == "sendMessage", cancelSend { throw CancellationError() }
        if command.action == "sendMessage", let sendError { throw sendError }
        if command.action == "getSessionStatus", let queryError { throw queryError }
        let sendResult: JSONValue = .object(["queued": .bool(queued)])
        if command.action == "getCommandOutcome" {
            if let queryError { throw queryError }
            if let receiptResponse { return receiptResponse }
            if cancelled {
                return CommandResponseEnvelope(ok: true, result: .object([
                    "status": .string("FAILED"), "outcome": .object(["ok": .bool(false), "error": .object([
                        "code": .string("CAPABILITY_DENIED"), "message": .string("Queued instruction cancelled before dispatch"),
                        "details": .object(["reason": .string("cli_queue_cancelled")])
                    ])])
                ]), error: nil, idempotentReplay: nil)
            }
            let response = CommandResponseEnvelope(ok: true, result: .object([
                "status": .string(status), "outcome": .object(["ok": .bool(true), "result": sendResult])
            ]), error: nil, idempotentReplay: nil)
            if delayReceipt {
                delayReceipt = false
                await withCheckedContinuation { continuation in
                    receiptContinuation = continuation
                    receiptReadPaused = true
                }
            }
            return response
        }
        if command.action == "getStatus" {
            return CommandResponseEnvelope(ok: true, result: .object(["latestSequence": .number(0)]), error: nil, idempotentReplay: nil)
        }
        submittedID = command.commandId
        return CommandResponseEnvelope(ok: true, result: sendResult, error: nil, idempotentReplay: nil)
    }
}

private actor DelayedCLIDirectoryTransport: Transport {
    let base = MockTransport(historyCount: 0, cliMobile: true)
    private let directoryInstanceId: String
    private var shouldPause = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var paused = false
    private(set) var listCount = 0
    private(set) var completedListCount = 0
    private(set) var listRequestCompletionCounts: [Int] = []
    private(set) var listRequestModes: [Bool] = []
    private(set) var listRequestLimits: [Int] = []
    private(set) var listRequestCursors: [String?] = []
    private var historyCount: Int?
    init(directoryInstanceId: String = "codex.regression") { self.directoryInstanceId = directoryInstanceId }
    func setHistoryCount(_ count: Int) { historyCount = count }
    func pauseNextList() { shouldPause = true }
    func releaseList() { continuation?.resume(); continuation = nil }
    var isConnected: Bool { get async { await base.isConnected } }
    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func eventStream() async -> AsyncStream<RemoteEvent> { await base.eventStream() }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { await base.healthStream() }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        if command.action == "listSessions", command.instanceId == directoryInstanceId {
            listCount += 1
            listRequestCompletionCounts.append(completedListCount)
            listRequestModes.append(command.payload["liveOnly"]?.boolValue ?? false)
            listRequestLimits.append(Int(command.payload["limit"]?.intValue ?? 100))
            listRequestCursors.append(command.payload["liveAfter"]?.stringValue)
            let ids = historyCount.map { count in (0..<min(count, Int(command.payload["limit"]?.intValue ?? 100))).map { $0 == 100 ? "01a23702-history" : "history-\($0)" } } ?? ["existing", "new-session", "deleted"]
            let rows = ids.map {
                ServerSession(sessionId: $0, runtimeId: command.runtimeId, instanceId: command.instanceId,
                    externalId: nil, title: $0, canonicalUrl: nil, status: "IDLE",
                    metadata: ["cliMobile": .bool(true), "cliState": .string("idle"), "lastObservedAt": .string("2026-12-05T19:00:00Z")],
                    createdAt: Date(timeIntervalSince1970: 1), updatedAt: Date(timeIntervalSince1970: 1), lastVisited: nil)
            }
            if shouldPause {
                shouldPause = false
                await withCheckedContinuation { continuation = $0; paused = true }
            }
            completedListCount += 1
            return CommandResponseEnvelope(ok: true, result: try JSONValue.encode(rows), error: nil, idempotentReplay: nil)
        }
        let mapped = RemoteCommand(protocolVersion: command.protocolVersion, commandId: command.commandId,
            machineId: "my-pc", runtimeId: command.runtimeId, instanceId: command.instanceId,
            sessionId: command.sessionId, action: command.action, payload: command.payload, createdAt: command.createdAt)
        return try await base.execute(mapped)
    }
}

private actor WorkbenchProbeTransport: Transport {
    let base: MockTransport
    let liveSessionOverride: [ServerSession]?
    let legacyDirectory: Bool
    let nativeStatusSnapshots: [[String: JSONValue]]
    private(set) var commands: [RemoteCommand] = []
    private(set) var statusProbeBudgets: [UInt64] = []
    private var nextNativeStatusSnapshot = 0
    private var lostCreateReply: TransportError?
    func loseNextCreateReply(_ error: TransportError) { lostCreateReply = error }
    func appendHistoryMessage(_ message: ServerMessage) async { await base.appendHistoryMessage(message) }
    init(scenario: MockScenario = .normal, liveSessionOverride: [ServerSession]? = nil,
         nativeStatusSnapshots: [[String: JSONValue]] = [], legacyDirectory: Bool = false) {
        base = MockTransport(scenario: scenario, historyCount: 0, cliMobile: true)
        self.liveSessionOverride = liveSessionOverride
        self.legacyDirectory = legacyDirectory
        self.nativeStatusSnapshots = nativeStatusSnapshots
    }
    var isConnected: Bool { true }
    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func eventStream() async -> AsyncStream<RemoteEvent> { await base.eventStream() }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { await base.healthStream() }
    func execute(_ command: RemoteCommand, timeoutNanoseconds: UInt64) async throws -> CommandResponseEnvelope {
        if command.action == "getSessionStatus" { statusProbeBudgets.append(timeoutNanoseconds) }
        return try await execute(command)
    }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        commands.append(command)
        if command.action == "listSessions", command.payload["liveOnly"]?.boolValue == true,
           let liveSessionOverride {
            var instanceRows = liveSessionOverride.filter { $0.runtimeId == command.runtimeId && $0.instanceId == command.instanceId }
            let limit = Int(command.payload["limit"]?.intValue ?? Int64(instanceRows.count))
            if !legacyDirectory, let cursor = command.payload["liveAfter"]?.stringValue {
                if let previous = instanceRows.firstIndex(where: { $0.sessionId == cursor }) {
                    instanceRows.removeFirst(previous + 1)
                }
                if limit > 0, instanceRows.count > limit {
                    let next = instanceRows[limit - 1].sessionId
                    instanceRows[limit - 1].liveNext = next
                }
            }
            return CommandResponseEnvelope(ok: true,
                result: try JSONValue.encode(Array(instanceRows.prefix(max(0, limit)))), error: nil, idempotentReplay: nil)
        }
        if command.action == "getSessionStatus", nextNativeStatusSnapshot < nativeStatusSnapshots.count {
            defer { nextNativeStatusSnapshot += 1 }
            return CommandResponseEnvelope(ok: true,
                result: .object(nativeStatusSnapshots[nextNativeStatusSnapshot]), error: nil, idempotentReplay: nil)
        }
        let response = try await base.execute(command)
        if command.action == "createSession", let failure = lostCreateReply {
            lostCreateReply = nil
            throw failure
        }
        return response
    }
    func setResponseDelay(action: String, nanoseconds: UInt64) async {
        await base.setResponseDelay(action: action, nanoseconds: nanoseconds)
    }
    func serverSessions(machineId: String, runtimeId: String, instanceId: String) async throws -> [SessionDescriptor] {
        try await base.listSessions(machineId: machineId, runtimeId: runtimeId, instanceId: instanceId)
    }
}

private actor SourceOrderedCLIHistoryTransport: Transport {
    let base = MockTransport(historyCount: 0)
    let rows: [ServerMessage]
    private(set) var olderAnchors: [String] = []

    init(rows: [ServerMessage]) { self.rows = rows }
    var isConnected: Bool { get async { await base.isConnected } }
    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func eventStream() async -> AsyncStream<RemoteEvent> { await base.eventStream() }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { await base.healthStream() }

    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        guard command.sessionId == rows.first?.sessionId,
              ["loadRecentMessages", "loadMessagesBefore"].contains(command.action)
        else {
            // MockTransport validates its fixed fixture identity. The store keeps
            // its unique pairing identity; only fixture metadata requests are mapped.
            let fixtureCommand = RemoteCommand(protocolVersion: command.protocolVersion, commandId: command.commandId,
                machineId: "my-pc", runtimeId: command.runtimeId, instanceId: command.instanceId,
                sessionId: command.sessionId, action: command.action, payload: command.payload, createdAt: command.createdAt)
            return try await base.execute(fixtureCommand)
        }
        let limit = Int(command.payload["limit"]?.intValue ?? 40)
        let eligible: ArraySlice<ServerMessage>
        if command.action == "loadMessagesBefore" {
            guard let id = command.payload["before"]?.objectValue?["messageId"]?.stringValue,
                  let index = rows.firstIndex(where: { $0.messageId == id })
            else { throw TransportError.malformedData }
            olderAnchors.append(id)
            eligible = rows[..<index]
        } else {
            eligible = rows[...]
        }
        return CommandResponseEnvelope(ok: true, result: try JSONValue.encode(Array(eligible.suffix(limit))),
            error: nil, idempotentReplay: nil)
    }
}

private actor BoundedCLIHistoryTransport: Transport {
    let base: MockTransport
    let failure: TransportError?
    private(set) var rejectedPages = 0
    private(set) var readAttempts = 0
    private(set) var writeCount = 0
    init(base: MockTransport, failure: TransportError? = nil) { self.base = base; self.failure = failure }
    var isConnected: Bool { get async { await base.isConnected } }
    func connect() async throws { try await base.connect() }
    func disconnect() async { await base.disconnect() }
    func eventStream() async -> AsyncStream<RemoteEvent> { await base.eventStream() }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { await base.healthStream() }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        let historyRead = ["loadRecentMessages", "loadMessagesBefore"].contains(command.action)
        if historyRead {
            readAttempts += 1
            if let failure { throw failure }
        } else { writeCount += 1 }
        let response = try await base.execute(command)
        if historyRead {
            let payload = JSONValue.object(["kind": .string("commandResponse"), "commandId": .string(command.commandId.uuidString), "response": try JSONValue.encode(response)])
            let plaintextBytes = try JSONEncoder.remoteAI.encode(payload).count
            let encryptedFrameBytes = ((plaintextBytes + 2) / 3) * 4 + 1024
            if encryptedFrameBytes > 256 * 1024 {
                rejectedPages += 1
                return CommandResponseEnvelope(ok: false, result: nil,
                    error: RemoteErrorPayload(code: "INTERNAL_ERROR", message: "Internal error", retryable: false, details: nil),
                    idempotentReplay: nil)
            }
        }
        return response
    }
}
