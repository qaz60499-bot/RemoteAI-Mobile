import XCTest
@testable import RemoteAIMobile

final class DesktopNetworkTests: XCTestCase {
    @MainActor
    func testNodesAppearBeforeSlowControlCheckAndRemainSearchableAfterFailure() async throws {
        let transport = DesktopNetworkTransport()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        await transport.useInventoryPhase()
        await transport.pauseStatus()
        await transport.failStatus()
        let loading = Task { await store.refreshDesktopNetwork() }
        for _ in 0..<100 {
            if await transport.statusPaused { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.desktopNetwork["nodes"]?.arrayValue?.count, 2)
        XCTAssertTrue(store.desktopNetworkBusy)
        XCTAssertEqual(store.desktopNetwork["canSwitch"]?.boolValue, false)
        await store.switchDesktopNode("two")
        await transport.releaseStatus()
        await loading.value
        XCTAssertEqual(store.desktopNetwork["nodes"]?.arrayValue?.count, 2)
        XCTAssertFalse(store.desktopNetworkBusy)
        XCTAssertEqual(store.desktopNetwork["canSwitch"]?.boolValue, false)
        let commands = await transport.commands
        XCTAssertEqual(commands.filter { $0.action == "getDesktopNetwork" }.count, 2)
        XCTAssertTrue(commands.allSatisfy { $0.action != "switchDesktopProxyNode" })
    }

    func testErrorProgressSurvivesCacheRoundTrip() throws {
        let record = CLIErrorRecord.fromJSON(["code": .string("HTTP_503"), "retryKind": .string("reconnect"),
            "retryAttempt": .number(1), "maxRetries": .number(5), "retrying": .bool(true)], fallbackSessionId: "fixture")
        let cached = try JSONDecoder().decode(CLIErrorRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(cached.retryProgress, "重连 1/5")
        XCTAssertTrue(cached.retrying)
        XCTAssertFalse(cached.recovered)
    }
    @MainActor
    func testUnreadablePendingRecordCannotBeOverwrittenByANewSwitch() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = DesktopNetworkTransport()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine.state = .online
        await store.refreshDesktopNetwork()
        let key = "desktop.network.pending.\(store.machine.id)"
        try await cache.put("unreadable-original-command", key: key)
        await store.switchDesktopNode("two")
        XCTAssertTrue(store.desktopNetworkPending)
        await store.reconcileDesktopNodeSwitch()
        XCTAssertTrue(store.desktopNetworkPending)
        await store.refreshDesktopNetwork()
        XCTAssertTrue(store.desktopNetworkPending)
        XCTAssertTrue(store.desktopNetwork.isEmpty)
        let saved = try await cache.get(String.self, key: key)
        XCTAssertEqual(saved, "unreadable-original-command")
        let switches = await transport.commands.filter { $0.action == "switchDesktopProxyNode" }
        XCTAssertTrue(switches.isEmpty)
    }

    @MainActor
    func testLostSwitchReceiptSurvivesReopenWithoutResending() async throws {
        let cache = try SQLiteStore.inMemory()
        let transport = DesktopNetworkTransport()
        let first = WorkspaceStore(transport: transport, cache: cache)
        first.machine.state = .online
        await first.refreshDesktopNetwork()
        await first.switchDesktopNode("two")
        XCTAssertTrue(first.desktopNetworkPending)
        let saved = try await cache.get(RemoteCommand.self, key: "desktop.network.pending.\(first.machine.id)")
        XCTAssertNotNil(saved)
        let reopened = WorkspaceStore(transport: transport, cache: cache)
        reopened.machine.state = .online
        await reopened.refreshDesktopNetwork()
        await reopened.switchDesktopNode("two")
        await reopened.reconcileDesktopNodeSwitch()
        XCTAssertTrue(reopened.desktopNetworkPending)
        let switches = await transport.commands.filter { $0.action == "switchDesktopProxyNode" }
        XCTAssertEqual(switches.count, 1)
        XCTAssertEqual(switches.first?.commandId, saved?.commandId)
        await transport.setReceipt(status: "COMPLETED", effect: "selected")
        await reopened.reconcileDesktopNodeSwitch()
        XCTAssertFalse(reopened.desktopNetworkPending)
        let remaining = try await cache.get(RemoteCommand.self, key: "desktop.network.pending.\(first.machine.id)")
        XCTAssertNil(remaining)
    }

    @MainActor
    func testWrongReceiptIdentityNeverClearsPendingSwitch() async throws {
        let store = WorkspaceStore(transport: DesktopNetworkTransport(), cache: try SQLiteStore.inMemory())
        let transport = try XCTUnwrap(store.transport as? DesktopNetworkTransport)
        store.machine.state = .online
        await store.refreshDesktopNetwork()
        await store.switchDesktopNode("two")
        await transport.setReceipt(status: "COMPLETED", effect: "selected", wrongID: true)
        await store.reconcileDesktopNodeSwitch()
        XCTAssertTrue(store.desktopNetworkPending)
    }

    @MainActor
    func testLateOldMachineStatusCannotEnableControlsOnNewMachine() async throws {
        let transport = DesktopNetworkTransport()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        await transport.pauseStatus()
        let loading = Task { await store.refreshDesktopNetwork() }
        for _ in 0..<100 {
            if await transport.statusPaused { break }
            await Task.yield()
        }
        let paused = await transport.statusPaused
        XCTAssertTrue(paused)
        store.machine = MachineMetadata(id: "other-pc", name: "Other PC", state: .online)
        await transport.releaseStatus()
        await loading.value
        XCTAssertTrue(store.desktopNetwork.isEmpty)
        XCTAssertFalse(store.desktopNetworkBusy)
        XCTAssertFalse(store.desktopNetworkPending)
    }

    @MainActor
    func testManualAcknowledgmentRequiresTerminalReceiptAndUnchangedObservation() async throws {
        let transport = DesktopNetworkTransport()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        await store.refreshDesktopNetwork()
        await store.switchDesktopNode("two")
        await store.refreshDesktopNetwork()
        await transport.setReceipt(status: "RUNNING", effect: "unknown")
        await store.acknowledgeDesktopNodeState()
        XCTAssertTrue(store.desktopNetworkPending)
        await transport.setReceipt(status: "COMPLETED", effect: "unknown")
        await transport.changeRevision()
        await store.acknowledgeDesktopNodeState()
        XCTAssertTrue(store.desktopNetworkPending)
        await store.acknowledgeDesktopNodeState()
        XCTAssertFalse(store.desktopNetworkPending)
        let switches = await transport.commands.filter { $0.action == "switchDesktopProxyNode" }
        XCTAssertEqual(switches.count, 1)
    }

    @MainActor
    func testOfflineAndUnavailableControlsCannotDispatchSwitch() async throws {
        let transport = DesktopNetworkTransport()
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        await store.refreshDesktopNetwork()
        store.machine.state = .offline
        await store.switchDesktopNode("two")
        store.machine.state = .online
        store.desktopNetwork["canSwitch"] = .bool(false)
        await store.switchDesktopNode("two")
        let switches = await transport.commands.filter { $0.action == "switchDesktopProxyNode" }
        XCTAssertTrue(switches.isEmpty)
    }
}

private actor DesktopNetworkTransport: Transport {
    private(set) var commands: [RemoteCommand] = []
    private var receiptStatus = "NOT_FOUND"
    private var effect = "unknown"
    private var wrongID = false
    private var revision = String(repeating: "a", count: 64)
    private var shouldPause = false
    private var inventoryPhase = false
    private var statusFails = false
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var statusPaused = false
    var isConnected: Bool { true }
    func connect() async throws {}
    func disconnect() async {}
    func eventStream() async -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func healthStream() async -> AsyncStream<TransportHealthEvent> { AsyncStream { $0.finish() } }
    func pauseStatus() { shouldPause = true }
    func useInventoryPhase() { inventoryPhase = true }
    func failStatus() { statusFails = true }
    func releaseStatus() { continuation?.resume(); continuation = nil }
    func changeRevision() { revision = String(repeating: "b", count: 64) }
    func setReceipt(status: String, effect: String, wrongID: Bool = false) {
        receiptStatus = status; self.effect = effect; self.wrongID = wrongID
    }
    func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
        commands.append(command)
        if command.action == "switchDesktopProxyNode" { throw TransportError.offline }
        if command.action == "getDesktopNetwork" {
            if inventoryPhase, command.payload["inventoryOnly"]?.boolValue == true {
                return CommandResponseEnvelope(ok: true, result: .object([
                    "revision": .string(revision), "canSwitch": .bool(false), "capabilityPending": .bool(true),
                    "nodes": .array([.object(["id": .string("one"), "name": .string("Node One")]),
                                     .object(["id": .string("two"), "name": .string("Node Two")])])
                ]), error: nil, idempotentReplay: nil)
            }
            if shouldPause {
                shouldPause = false
                await withCheckedContinuation { continuation = $0; statusPaused = true }
            }
            if statusFails { throw TransportError.offline }
            return CommandResponseEnvelope(ok: true, result: .object([
                "revision": .string(revision), "canSwitch": .bool(true), "currentNodeId": .string("one"),
                "currentNodeName": .string("Node One")
            ]), error: nil, idempotentReplay: nil)
        }
        if command.action == "getCommandOutcome" {
            return CommandResponseEnvelope(ok: true, result: .object([
                "targetCommandId": wrongID ? .string(UUID().uuidString) : (command.payload["targetCommandId"] ?? .null),
                "status": .string(receiptStatus), "outcome": .object([
                    "ok": .bool(true), "result": .object(["status": .string(effect)])
                ])
            ]), error: nil, idempotentReplay: nil)
        }
        throw TransportError.offline
    }
}
