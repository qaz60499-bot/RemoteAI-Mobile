import XCTest
@testable import RemoteAIMobile

@MainActor
final class PairingTests: XCTestCase {
    private final class ScriptedSocket: PairingWebSocket {
        var inbound: [Result<URLSessionWebSocketTask.Message, Error>]
        var outbound: [URLSessionWebSocketTask.Message] = []
        private(set) var resumed = false
        private(set) var cancelled = false

        init(_ inbound: [Result<URLSessionWebSocketTask.Message, Error>]) {
            self.inbound = inbound
        }

        func setMaximumMessageSize(_ bytes: Int) {}
        func resume() { resumed = true }
        func cancel(code: URLSessionWebSocketTask.CloseCode, reason: Data?) { cancelled = true }

        func send(_ message: URLSessionWebSocketTask.Message, timeout: TimeInterval) async throws {
            guard timeout > 0 else { throw TransportError.timeout }
            outbound.append(message)
        }

        func receive(timeout: TimeInterval) async throws -> URLSessionWebSocketTask.Message {
            guard timeout > 0 else { throw TransportError.timeout }
            guard !inbound.isEmpty else { throw TransportError.timeout }
            return try inbound.removeFirst().get()
        }
    }

    private actor ConnectionScenarioTransport: Transport {
        enum Mode: Equatable {
            case normal
            case connectOffline
            case statusTimeout
            case stalePairing
            case runtimesFailure
            case authenticatedThenAgentOffline
        }

        private let mode: Mode
        private var connected = false
        private var connectCalls = 0
        private var executionDelayNanoseconds: UInt64 = 0
        private var statusProbeCallCount = 0
        private var activeStatusProbeCount = 0
        private var maxConcurrentStatusProbeCount = 0
        private var heldStatusProbeCall: Int?
        private var failingStatusProbeCall: Int?
        private var heldStatusProbeContinuation: CheckedContinuation<Void, Never>?
        private let healthEvents: AsyncStream<TransportHealthEvent>
        private let healthContinuation: AsyncStream<TransportHealthEvent>.Continuation

        init(mode: Mode) {
            self.mode = mode
            let pipe = AsyncStream<TransportHealthEvent>.makeStream()
            self.healthEvents = pipe.stream
            self.healthContinuation = pipe.continuation
        }

        var isConnected: Bool { connected }
        func connect() async throws {
            connectCalls += 1
            if mode == .connectOffline { throw TransportError.offline }
            connected = true
        }
        func disconnect() async { connected = false }
        func eventStream() async -> AsyncStream<RemoteEvent> { AsyncStream { _ in } }
        func healthStream() async -> AsyncStream<TransportHealthEvent> { healthEvents }
        func connectionCount() -> Int { connectCalls }
        func setExecutionDelay(nanoseconds: UInt64) { executionDelayNanoseconds = nanoseconds }
        func injectHealth(_ event: TransportHealthEvent) { healthContinuation.yield(event) }
        func forceDisconnect() { connected = false }
        func holdAndFailNextStatusProbe() -> Int {
            let call = statusProbeCallCount + 1
            heldStatusProbeCall = call
            failingStatusProbeCall = call
            return call
        }
        func holdNextStatusProbe() -> Int {
            let call = statusProbeCallCount + 1
            heldStatusProbeCall = call
            return call
        }
        func releaseHeldStatusProbe() {
            let continuation = heldStatusProbeContinuation
            heldStatusProbeContinuation = nil
            continuation?.resume()
        }
        func statusProbeMetrics() -> (count: Int, active: Int, maxConcurrent: Int) {
            (statusProbeCallCount, activeStatusProbeCount, maxConcurrentStatusProbeCount)
        }

        func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
            guard connected else { throw TransportError.offline }
            if executionDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: executionDelayNanoseconds) }
            var statusProbeCall: Int?
            var shouldHoldStatusProbe = false
            var shouldFailStatusProbe = false
            if command.action == "getStatus" {
                statusProbeCallCount += 1
                let call = statusProbeCallCount
                statusProbeCall = call
                activeStatusProbeCount += 1
                maxConcurrentStatusProbeCount = max(maxConcurrentStatusProbeCount, activeStatusProbeCount)
                shouldHoldStatusProbe = heldStatusProbeCall == call
                if shouldHoldStatusProbe { heldStatusProbeCall = nil }
                shouldFailStatusProbe = failingStatusProbeCall == call
                if shouldFailStatusProbe { failingStatusProbeCall = nil }
            }
            defer {
                if statusProbeCall != nil { activeStatusProbeCount -= 1 }
            }
            if shouldHoldStatusProbe {
                await withCheckedContinuation { continuation in
                    heldStatusProbeContinuation = continuation
                }
            }
            switch command.action {
            case "getStatus":
                if mode == .statusTimeout { throw TransportError.timeout }
                if mode == .stalePairing { throw TransportError.pairingRequired }
                if shouldFailStatusProbe { throw TransportError.offline }
                return CommandResponseEnvelope(ok: true, result: .object([
                    "machineId": .string(command.machineId),
                    "latestSequence": .number(0),
                    "capabilities": .array([]),
                    "runtimes": .array([])
                ]), error: nil, idempotentReplay: false)
            case "getChangesAfterCursor":
                return CommandResponseEnvelope(ok: true, result: try JSONValue.encode(DeltaSyncResult(events: [], nextCursor: 0, hasMore: false)), error: nil, idempotentReplay: false)
            case "listRuntimes":
                if mode == .runtimesFailure { throw TransportError.remote("CATALOG_TEMPORARY", "catalog unavailable") }
                if mode == .authenticatedThenAgentOffline {
                    healthContinuation.yield(TransportHealthEvent(channel: .agent, state: .offline, at: Date(), detail: "post-auth race"))
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                let now = Date()
                return CommandResponseEnvelope(ok: true, result: try JSONValue.encode([
                    ServerRuntime(runtimeId: "runtime.web", kind: RuntimeKind.web.rawValue, label: "Web", capabilities: [], status: "READY", updatedAt: now)
                ]), error: nil, idempotentReplay: false)
            default:
                throw TransportError.remote("UNSUPPORTED_ACTION", command.action)
            }
        }
    }

    private actor RuntimeLoadingTransport: Transport {
        private var connected = false
        var isConnected: Bool { connected }

        func connect() async throws { connected = true }
        func disconnect() async { connected = false }
        func eventStream() async -> AsyncStream<RemoteEvent> { AsyncStream { _ in } }

        func execute(_ command: RemoteCommand) async throws -> CommandResponseEnvelope {
            guard connected else { throw TransportError.offline }
            let now = Date()
            let result: JSONValue
            switch command.action {
            case "getStatus":
                result = .object([
                    "machineId": .string(command.machineId),
                    "latestSequence": .number(0),
                    "capabilities": .array([]),
                    "runtimes": .array([])
                ])
            case "getChangesAfterCursor":
                result = try JSONValue.encode(DeltaSyncResult(events: [], nextCursor: 0, hasMore: false))
            case "listRuntimes":
                result = try JSONValue.encode([
                    ServerRuntime(runtimeId: "runtime.web", kind: RuntimeKind.web.rawValue, label: "Web", capabilities: [], status: "READY", updatedAt: now),
                    ServerRuntime(runtimeId: "runtime.codex", kind: RuntimeKind.codex.rawValue, label: "Codex", capabilities: [], status: "READY", updatedAt: now),
                    ServerRuntime(runtimeId: "runtime.cloudcode", kind: RuntimeKind.cloudcode.rawValue, label: "Claude Code", capabilities: [], status: "READY", updatedAt: now)
                ])
            case "listInstances":
                let runtimeId = command.runtimeId
                result = try JSONValue.encode([
                    ServerInstance(instanceId: "\(runtimeId).primary", runtimeId: runtimeId, label: runtimeId, kind: "test", config: [:], status: "READY", updatedAt: now)
                ])
            default:
                throw TransportError.remote("UNSUPPORTED_ACTION", command.action)
            }
            return CommandResponseEnvelope(ok: true, result: result, error: nil, idempotentReplay: false)
        }
    }

    private func frameMessage(_ frame: RelayFrame) throws -> URLSessionWebSocketTask.Message {
        .data(try JSONEncoder.remoteAI.encode(frame))
    }

    private func decodedFrame(_ message: URLSessionWebSocketTask.Message) throws -> RelayFrame {
        try ProtocolSecurity.decodeRelayFrame(WebSocketIO.data(from: message))
    }

    private func relayReady(machineId: String, deviceId: String, agentOnline: Bool = true) throws -> URLSessionWebSocketTask.Message {
        try frameMessage(RelayFrame(
            v: 1,
            kind: "ACK",
            machineId: machineId,
            deviceId: deviceId,
            messageId: UUID().uuidString,
            body: ["relay": .string("device-connected"), "agentOnline": .bool(agentOnline)]
        ))
    }

    private func machinePublicKey() throws -> String {
        try PayloadCrypto.publicKeySPKIBase64(privateKeyRaw: PayloadCrypto.generateDevicePrivateKey())
    }

    private func challenge(machineId: String, deviceId: String, machinePublicKeyB64: String) throws -> URLSessionWebSocketTask.Message {
        try frameMessage(RelayFrame(
            v: 1,
            kind: "PAIR_CHALLENGE",
            machineId: machineId,
            deviceId: deviceId,
            messageId: UUID().uuidString,
            body: [
                "challenge": .string("challenge-\(UUID().uuidString)"),
                "machinePublicKeyB64": .string(machinePublicKeyB64),
                "expiresInSeconds": .number(120)
            ]
        ))
    }

    private func accept(machineId: String, deviceId: String, machinePublicKeyB64: String) throws -> URLSessionWebSocketTask.Message {
        try frameMessage(RelayFrame(
            v: 1,
            kind: "PAIR_ACCEPT",
            machineId: machineId,
            deviceId: deviceId,
            messageId: UUID().uuidString,
            body: ["machinePublicKeyB64": .string(machinePublicKeyB64), "protocolVersion": .number(1)]
        ))
    }

    private func rejection(machineId: String, deviceId: String, message: String) throws -> URLSessionWebSocketTask.Message {
        try frameMessage(RelayFrame(
            v: 1,
            kind: "ACK",
            machineId: machineId,
            deviceId: deviceId,
            messageId: UUID().uuidString,
            body: ["error": .string("UNAUTHORIZED_DEVICE"), "message": .string(message)]
        ))
    }

    private func makeClient(socket: ScriptedSocket, totalTimeout: TimeInterval = 1) -> RelayPairingClient {
        RelayPairingClient(totalTimeout: totalTimeout) { _, protocols in
            XCTAssertEqual(protocols, ["remoteai.v1"])
            return socket
        }
    }

    private func makeClient(sockets: [ScriptedSocket], totalTimeout: TimeInterval = 2) -> RelayPairingClient {
        var index = 0
        return RelayPairingClient(totalTimeout: totalTimeout) { _, protocols in
            XCTAssertEqual(protocols, ["remoteai.v1"])
            let socket = sockets[min(index, sockets.count - 1)]
            index += 1
            return socket
        }
    }

    private func assertStageError(_ error: Error, _ stage: PairingStage, file: StaticString = #filePath, line: UInt = #line) {
        guard let step = error as? PairingStepError else {
            return XCTFail("Expected PairingStepError, got \(error)", file: file, line: line)
        }
        XCTAssertEqual(step.stage, stage, file: file, line: line)
    }

    func testUnauthorizedAckRequiresExplicitRepairFlagBeforePairingIsInvalidated() throws {
        let transient = RelayFrame(
            v: 1,
            kind: "ACK",
            machineId: "machine-transient-auth",
            deviceId: "ios-device",
            messageId: UUID().uuidString,
            body: [
                "error": .string("UNAUTHORIZED_DEVICE"),
                "message": .string("Pairing key agreement failed")
            ]
        )
        XCTAssertFalse(CloudflareTransport.requiresPairingRepair(transient))

        let permanent = RelayFrame(
            v: 1,
            kind: "ACK",
            machineId: "machine-permanent-auth",
            deviceId: "ios-device",
            messageId: UUID().uuidString,
            body: [
                "error": .string("UNAUTHORIZED_DEVICE"),
                "message": .string("Pairing expired or key mismatch; repair required"),
                "repairRequired": .bool(true)
            ]
        )
        XCTAssertTrue(CloudflareTransport.requiresPairingRepair(permanent))
    }

    func testIntentionalAgentShutdownAckSkipsReconnectGrace() throws {
        let frame = RelayFrame(
            v: 1,
            kind: "ACK",
            machineId: "machine-shutdown",
            deviceId: nil,
            messageId: UUID().uuidString,
            body: [
                "relay": .string("agent-offline"),
                "closeCode": .number(1000),
                "closeReason": .string("agent shutdown"),
                "intentionalShutdown": .bool(true)
            ]
        )
        XCTAssertTrue(CloudflareTransport.isIntentionalAgentShutdown(frame))

        let transient = RelayFrame(
            v: 1,
            kind: "ACK",
            machineId: "machine-transient",
            deviceId: nil,
            messageId: UUID().uuidString,
            body: [
                "relay": .string("agent-offline"),
                "closeCode": .number(1006),
                "intentionalShutdown": .bool(false)
            ]
        )
        XCTAssertFalse(CloudflareTransport.isIntentionalAgentShutdown(transient))
    }

    func testPairingRelayOfflineFailsInsteadOfHanging() async throws {
        let machineId = "machine-relay-offline-\(UUID().uuidString)"
        let socket = ScriptedSocket([.failure(TransportError.offline)])
        do {
            _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
            XCTFail("Expected relay offline failure")
        } catch {
            assertStageError(error, .connectingRelay)
        }
        XCTAssertTrue(socket.cancelled)
    }

    func testPairingWindowsOfflineFailsAtRelayConnection() async throws {
        let machineId = "machine-windows-offline-\(UUID().uuidString)"
        let deviceId = try PairingKeyStore.deviceId()
        let socket = ScriptedSocket([.success(try relayReady(machineId: machineId, deviceId: deviceId, agentOnline: false))])
        do {
            _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
            XCTFail("Expected Windows offline failure")
        } catch {
            assertStageError(error, .connectingRelay)
        }
    }

    func testWrongPairingCodeReturnsExplicitInvalidOrExpiredError() async throws {
        let machineId = "machine-wrong-code-\(UUID().uuidString)"
        let deviceId = try PairingKeyStore.deviceId()
        let key = try machinePublicKey()
        let socket = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key)),
            .success(try rejection(machineId: machineId, deviceId: deviceId, message: "Pairing proof rejected"))
        ])
        do {
            _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "00000000")
            XCTFail("Expected rejected code")
        } catch {
            assertStageError(error, .waitingApproval)
            XCTAssertTrue(error.localizedDescription.contains("Invalid or expired pairing code"))
        }
    }

    func testExpiredPairingCodeReturnsExplicitError() async throws {
        let machineId = "machine-expired-code-\(UUID().uuidString)"
        let deviceId = try PairingKeyStore.deviceId()
        let key = try machinePublicKey()
        let socket = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key)),
            .success(try rejection(machineId: machineId, deviceId: deviceId, message: "Pairing challenge expired"))
        ])
        do {
            _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
            XCTFail("Expected expired code")
        } catch {
            assertStageError(error, .waitingApproval)
            XCTAssertTrue(error.localizedDescription.contains("Invalid or expired pairing code"))
        }
    }

    func testMissingChallengeTimesOutAndReturnsControl() async throws {
        let machineId = "machine-no-challenge-\(UUID().uuidString)"
        let deviceId = try PairingKeyStore.deviceId()
        let socket = ScriptedSocket([.success(try relayReady(machineId: machineId, deviceId: deviceId)), .failure(TransportError.timeout)])
        do {
            _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
            XCTFail("Expected timeout")
        } catch { assertStageError(error, .waitingChallenge) }
    }

    func testMissingAcceptTimesOutAndReturnsControl() async throws {
        let machineId = "machine-no-accept-\(UUID().uuidString)"
        let deviceId = try PairingKeyStore.deviceId()
        let key = try machinePublicKey()
        let socket = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key)),
            .failure(TransportError.timeout)
        ])
        do {
            _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
            XCTFail("Expected timeout")
        } catch { assertStageError(error, .waitingApproval) }
    }

    func testWebSocketDisconnectDuringPairingReturnsControl() async throws {
        let machineId = "machine-disconnect-\(UUID().uuidString)"
        let deviceId = try PairingKeyStore.deviceId()
        let key = try machinePublicKey()
        let socket = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key)),
            .failure(TransportError.disconnected)
        ])
        do {
            _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
            XCTFail("Expected disconnect")
        } catch { assertStageError(error, .waitingApproval) }
    }

    func testApprovalDisconnectReconnectsPairingSocketAndReusesEphemeralKey() async throws {
        let machineId = "machine-approval-retry-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        let deviceId = try PairingKeyStore.deviceId()
        let key = try machinePublicKey()
        let first = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key)),
            .failure(TransportError.disconnected)
        ])
        let second = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key)),
            .success(try accept(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key))
        ])

        let result = try await makeClient(sockets: [first, second]).pair(
            baseURL: URL(string: "https://relay.example.com")!,
            machineId: machineId,
            pairingCode: "12345678"
        )
        XCTAssertEqual(result.deviceId, deviceId)
        XCTAssertTrue(first.cancelled)
        XCTAssertTrue(second.cancelled)

        let firstFrames = try first.outbound.map { try decodedFrame($0) }
        let secondFrames = try second.outbound.map { try decodedFrame($0) }
        let firstRequest = try XCTUnwrap(firstFrames.first(where: { $0.kind == "PAIR_REQUEST" }))
        let secondRequest = try XCTUnwrap(secondFrames.first(where: { $0.kind == "PAIR_REQUEST" }))
        XCTAssertEqual(firstRequest.body["devicePublicKeyB64"]?.stringValue, secondRequest.body["devicePublicKeyB64"]?.stringValue)
        XCTAssertTrue(firstFrames.contains(where: { $0.kind == "PAIR_PROOF" }))
        XCTAssertTrue(secondFrames.contains(where: { $0.kind == "PAIR_PROOF" }))
    }

    func testMixedTypeWindowsQRCodeParsesAndIsComplete() throws {
        let payload = """
        {"relay":"https://remoteai-relay.qaz60499.workers.dev","machineId":"machine-60e5101d-d386-464b-ac41-3e546ca800a0","pairingCode":"53029504","protocolVersion":1}
        """
        let parsed = try XCTUnwrap(PairingScanPayload.parse(payload))
        XCTAssertEqual(parsed.relayBaseURL?.absoluteString, "https://remoteai-relay.qaz60499.workers.dev")
        XCTAssertEqual(parsed.machineId, "machine-60e5101d-d386-464b-ac41-3e546ca800a0")
        XCTAssertEqual(parsed.pairingCode, "53029504")
        XCTAssertTrue(parsed.isComplete)
    }

    func testPairingURLQRCodeAcceptsFrozenFields() throws {
        let payload = "remoteai://pair?relay=https%3A%2F%2Fremoteai-relay.qaz60499.workers.dev&machineId=machine-test-qr&code=12345678"
        let parsed = try XCTUnwrap(PairingScanPayload.parse(payload))
        XCTAssertEqual(parsed.relayBaseURL?.host, "remoteai-relay.qaz60499.workers.dev")
        XCTAssertEqual(parsed.machineId, "machine-test-qr")
        XCTAssertEqual(parsed.pairingCode, "12345678")
        XCTAssertTrue(parsed.isComplete)
    }

    func testConnectingStateHasFiniteMaximumDurationContract() {
        XCTAssertGreaterThan(WorkspaceStore.connectingStateMaxDuration, 0)
        XCTAssertLessThanOrEqual(WorkspaceStore.connectingStateMaxDuration, 45)
    }

    func testPairingTimeoutCannotRemainPendingForever() async throws {
        let machineId = "machine-timeout-\(UUID().uuidString)"
        let socket = ScriptedSocket([.failure(TransportError.timeout)])
        let started = Date()
        do {
            _ = try await makeClient(socket: socket, totalTimeout: 0.2).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
            XCTFail("Expected timeout")
        } catch {
            assertStageError(error, .connectingRelay)
            XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        }
    }

    func testStaleKeychainPairingIsReplacedBySuccessfulRepair() async throws {
        let machineId = "machine-stale-key-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        let stale = Data(repeating: 0xA5, count: 32)
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: stale)
        let deviceId = try PairingKeyStore.deviceId()
        let key = try machinePublicKey()
        let socket = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key)),
            .success(try accept(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key))
        ])
        _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
        XCTAssertNotEqual(PairingKeyStore.sharedKey(machineId: machineId), stale)
    }

    func testRepairSameMachineRotatesSharedKeyWithoutHanging() async throws {
        let machineId = "machine-repair-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        let deviceId = try PairingKeyStore.deviceId()
        let firstKey = try machinePublicKey()
        let firstSocket = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: firstKey)),
            .success(try accept(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: firstKey))
        ])
        _ = try await makeClient(socket: firstSocket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
        let firstShared = try XCTUnwrap(PairingKeyStore.sharedKey(machineId: machineId))

        let secondKey = try machinePublicKey()
        let secondSocket = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: secondKey)),
            .success(try accept(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: secondKey))
        ])
        _ = try await makeClient(socket: secondSocket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
        let secondShared = try XCTUnwrap(PairingKeyStore.sharedKey(machineId: machineId))
        XCTAssertNotEqual(firstShared, secondShared)
    }

    func testSwitchingMachineIdKeepsPairingMaterialStrictlyMachineScoped() async throws {
        let machineA = "machine-switch-a-\(UUID().uuidString)"
        let machineB = "machine-switch-b-\(UUID().uuidString)"
        defer {
            PairingKeyStore.deletePairing(machineId: machineA)
            PairingKeyStore.deletePairing(machineId: machineB)
        }
        let deviceId = try PairingKeyStore.deviceId()
        for machineId in [machineA, machineB] {
            let key = try machinePublicKey()
            let socket = ScriptedSocket([
                .success(try relayReady(machineId: machineId, deviceId: deviceId)),
                .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key)),
                .success(try accept(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key))
            ])
            _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678")
        }
        let keyA = try XCTUnwrap(PairingKeyStore.sharedKey(machineId: machineA))
        let keyB = try XCTUnwrap(PairingKeyStore.sharedKey(machineId: machineB))
        XCTAssertNotEqual(keyA, keyB)
    }

    func testLiveRelayChallengeFromIOSURLSession() async throws {
#if REMOTEAI_LIVE_PAIRING
        let relayURL = try XCTUnwrap(URL(string: "https://remoteai-relay.qaz60499.workers.dev"))
        let machineId = "machine-60e5101d-d386-464b-ac41-3e546ca800a0"
#else
        let relayURL = URL(string: "https://relay.example.invalid")!
        let machineId = "live-pairing-disabled"
        throw XCTSkip("Live Relay pairing smoke is enabled only by the dedicated GitHub workflow step")
#endif

        let deviceId = "ios-ci-\(UUID().uuidString.lowercased())"
        let socketURL = try RemoteAIConfig.deviceWebSocketURL(baseURL: relayURL, machineId: machineId, deviceId: deviceId)
        let task = URLSession.shared.webSocketTask(with: socketURL, protocols: ["remoteai.v1"])
        task.maximumMessageSize = ProtocolSecurity.maxInboundFrameBytes
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        var relayReady = false
        for _ in 0..<4 {
            let message = try await WebSocketIO.receive(from: task, timeout: 8, timeoutReason: "ci-relay-connect-timeout")
            let frame = try ProtocolSecurity.decodeRelayFrame(WebSocketIO.data(from: message))
            try ProtocolSecurity.validate(frame, expectedMachineId: machineId)
            if frame.kind == "ACK", frame.body["relay"]?.stringValue == "device-connected" {
                XCTAssertEqual(frame.deviceId, deviceId)
                XCTAssertEqual(frame.body["agentOnline"]?.boolValue, true, "Windows Agent must be online for the live iOS pairing smoke")
                relayReady = true
                break
            }
        }
        XCTAssertTrue(relayReady, "iOS URLSessionWebSocketTask did not receive the Relay device-connected ACK")

        let privateKey = PayloadCrypto.generateDevicePrivateKey()
        let request = RelayFrame(
            v: 1,
            kind: "PAIR_REQUEST",
            machineId: machineId,
            deviceId: deviceId,
            messageId: UUID().uuidString,
            body: [
                "devicePublicKeyB64": .string(try PayloadCrypto.publicKeySPKIBase64(privateKeyRaw: privateKey)),
                "label": .string("GitHub iOS URLSession live smoke")
            ]
        )
        let requestData = try JSONEncoder.remoteAI.encode(request)
        try await WebSocketIO.send(.data(requestData), on: task, timeout: 5, timeoutReason: "ci-pair-request-timeout")

        var challengeReceived = false
        for _ in 0..<6 {
            let message = try await WebSocketIO.receive(from: task, timeout: 8, timeoutReason: "ci-pair-challenge-timeout")
            let frame = try ProtocolSecurity.decodeRelayFrame(WebSocketIO.data(from: message))
            try ProtocolSecurity.validate(frame, expectedMachineId: machineId)
            guard frame.deviceId == deviceId else { continue }
            if frame.kind == "PAIR_CHALLENGE" {
                XCTAssertNotNil(frame.body["challenge"]?.stringValue)
                XCTAssertNoThrow(try ProtocolSecurity.validatedPairingMachineKey(
                    challengeKey: frame.body["machinePublicKeyB64"]?.stringValue ?? "",
                    acceptedKey: nil
                ))
                challengeReceived = true
                break
            }
            if frame.kind == "ACK", let error = frame.body["error"]?.stringValue {
                XCTFail("Windows rejected the live PAIR_REQUEST: \(error) \(frame.body["message"]?.stringValue ?? "")")
                break
            }
        }
        XCTAssertTrue(challengeReceived, "Real Windows Agent did not return PAIR_CHALLENGE to the iOS URLSession client")
        if challengeReceived {
            print("LIVE_PAIRING_OK deviceId=\(deviceId)")
        }
    }

    func testAuthenticatedOnlineRuntimeRefreshDoesNotShowReconnectBanner() throws {
        let store = WorkspaceStore(transport: ConnectionScenarioTransport(mode: .normal), cache: try SQLiteStore.inMemory())
        store.machine.state = .online
        store.connectionPhase = .loadingRuntimes
        XCTAssertFalse(store.shouldDisplayConnectionBanner, "Metadata loading after authentication is not a connection failure")
        store.connectionPhase = .authenticating
        XCTAssertTrue(store.shouldDisplayConnectionBanner)
    }

    func testMissingPairingKeyPreservesCachedConversationsAndDrafts() async throws {
        let machineId = "machine-no-key-\(UUID().uuidString)"
        let cache = try SQLiteStore.inMemory()
        try await cache.put("saved draft", key: "draft.existing-chat")
        try await cache.put(["existing-chat"], key: "web.project.existing.conversations.probe")
        let store = WorkspaceStore(transport: ConnectionScenarioTransport(mode: .normal), cache: cache)
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)

        let authenticated = await store.start()

        XCTAssertFalse(authenticated)
        XCTAssertFalse(store.isPaired)
        XCTAssertEqual(store.connectionPhase, .pairingExpired)
        let savedDraft: String? = try await cache.get(String.self, key: "draft.existing-chat")
        let savedProbe: [String]? = try await cache.get([String].self, key: "web.project.existing.conversations.probe")
        XCTAssertEqual(savedDraft, "saved draft")
        XCTAssertEqual(savedProbe, ["existing-chat"], "A missing or temporarily inaccessible Keychain key must never wipe history")
    }

    func testConnectSuccessTransitionsToOnlineAfterAuthenticatedStatus() async throws {
        let machineId = "machine-connect-ok-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x31, count: 32))
        let store = WorkspaceStore(transport: ConnectionScenarioTransport(mode: .normal), cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        XCTAssertEqual(store.machine.state, .online)
        XCTAssertEqual(store.connectionPhase, .online)
        XCTAssertNil(store.errors["connection"])
        await store.suspend()
    }

    func testSuspendDuringInitialAuthenticationDoesNotApplyStaleStatusSnapshot() async throws {
        let machineId = "machine-suspend-start-probe-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x3D, count: 32))
        let transport = ConnectionScenarioTransport(mode: .normal)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)

        let heldProbe = await transport.holdNextStatusProbe()
        let startTask = Task { await store.start() }
        let probeDeadline = Date().addingTimeInterval(2)
        var heldProbeStarted = false
        while Date() < probeDeadline {
            let metrics = await transport.statusProbeMetrics()
            if metrics.count == heldProbe && metrics.active == 1 {
                heldProbeStarted = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(heldProbeStarted, "Initial authentication should be held before returning its status snapshot")
        store.desktopBrowserConnected = true

        let suspendTask = Task { await store.suspend() }
        let suspendedDeadline = Date().addingTimeInterval(1)
        while !store.isSuspended && Date() < suspendedDeadline {
            await Task.yield()
        }
        XCTAssertTrue(store.isSuspended)
        await suspendTask.value

        await transport.releaseHeldStatusProbe()
        let authenticated = await startTask.value

        XCTAssertTrue(authenticated, "A successful authenticated round trip remains successful after suspension")
        XCTAssertEqual(store.machine.state, .offline)
        XCTAssertEqual(store.connectionPhase, .idle)
        XCTAssertEqual(store.desktopBrowserConnected, true, "A stale initial snapshot must not overwrite current browser state")
    }

    func testRelayReachableButWindowsOfflineEndsOfflineNotConnecting() async throws {
        let machineId = "machine-windows-offline-state-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x32, count: 32))
        let store = WorkspaceStore(transport: ConnectionScenarioTransport(mode: .connectOffline), cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        XCTAssertEqual(store.machine.state, .offline)
        XCTAssertEqual(store.connectionPhase, .windowsOffline)
        await store.suspend()
    }

    func testSuspendDuringMonitorProbeDoesNotApplyStaleStatusSnapshot() async throws {
        let machineId = "machine-suspend-monitor-probe-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x3C, count: 32))
        let transport = ConnectionScenarioTransport(mode: .normal)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        store.desktopBrowserConnected = true
        await transport.forceDisconnect()

        let heldProbe = await transport.holdNextStatusProbe()
        await transport.injectHealth(TransportHealthEvent(channel: .agent, state: .offline, at: Date(), detail: "test offline"))
        let offlineDeadline = Date().addingTimeInterval(1)
        while store.machine.state != .offline && Date() < offlineDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.machine.state, .offline)

        await transport.injectHealth(TransportHealthEvent(channel: .agent, state: .online, at: Date(), detail: nil))
        let probeDeadline = Date().addingTimeInterval(2)
        var heldProbeStarted = false
        while Date() < probeDeadline {
            let metrics = await transport.statusProbeMetrics()
            if metrics.count == heldProbe && metrics.active == 1 {
                heldProbeStarted = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(heldProbeStarted, "The connection monitor should be held inside authenticated status probing")

        let suspendTask = Task { await store.suspend() }
        let suspendedDeadline = Date().addingTimeInterval(1)
        while !store.isSuspended && Date() < suspendedDeadline {
            await Task.yield()
        }
        XCTAssertTrue(store.isSuspended)

        await transport.releaseHeldStatusProbe()
        await suspendTask.value

        XCTAssertEqual(store.machine.state, .offline)
        XCTAssertEqual(store.connectionPhase, .idle)
        XCTAssertEqual(store.desktopBrowserConnected, true, "A cancelled monitor probe must not apply its stale snapshot")
    }

    func testResumeDuringSuspendedMonitorProbeRestartsConnectionMonitor() async throws {
        let machineId = "machine-resume-monitor-probe-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x3E, count: 32))
        let transport = ConnectionScenarioTransport(mode: .normal)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        await transport.forceDisconnect()

        let heldProbe = await transport.holdNextStatusProbe()
        await transport.injectHealth(TransportHealthEvent(channel: .agent, state: .offline, at: Date(), detail: "test offline"))
        let offlineDeadline = Date().addingTimeInterval(1)
        while store.connectionPhase != .windowsOffline && Date() < offlineDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.connectionPhase, .windowsOffline)

        await transport.injectHealth(TransportHealthEvent(channel: .agent, state: .online, at: Date(), detail: nil))
        let probeDeadline = Date().addingTimeInterval(2)
        var heldProbeStarted = false
        while Date() < probeDeadline {
            let metrics = await transport.statusProbeMetrics()
            if metrics.count == heldProbe && metrics.active == 1 {
                heldProbeStarted = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(heldProbeStarted, "The connection monitor should be held inside authenticated status probing")

        let suspendTask = Task { await store.suspend() }
        let suspendedDeadline = Date().addingTimeInterval(1)
        while !store.isSuspended && Date() < suspendedDeadline {
            await Task.yield()
        }
        XCTAssertTrue(store.isSuspended)

        let connectionsBeforeResume = await transport.connectionCount()
        let resumeTask = Task { await store.resumeFromForeground() }
        let resumeDeadline = Date().addingTimeInterval(1)
        while store.connectionPhase != .reconnecting && Date() < resumeDeadline {
            await Task.yield()
        }
        XCTAssertEqual(store.connectionPhase, .reconnecting)
        try await Task.sleep(nanoseconds: 100_000_000)
        let metricsWhileResumeWaits = await transport.statusProbeMetrics()
        let connectionsWhileResumeWaits = await transport.connectionCount()
        XCTAssertEqual(metricsWhileResumeWaits.count, heldProbe, "Foreground reconnect must wait for the cancelled monitor probe to finish")
        XCTAssertEqual(connectionsWhileResumeWaits, connectionsBeforeResume, "Foreground reconnect must not overlap the cancelled monitor")

        await transport.releaseHeldStatusProbe()
        await suspendTask.value
        await resumeTask.value

        XCTAssertEqual(store.machine.state, .online)
        XCTAssertEqual(store.connectionPhase, .online)

        let metricsBeforeDrop = await transport.statusProbeMetrics()
        await transport.forceDisconnect()
        await transport.injectHealth(TransportHealthEvent(channel: .agent, state: .offline, at: Date(), detail: "test second drop"))
        let secondOfflineDeadline = Date().addingTimeInterval(1)
        while store.connectionPhase != .windowsOffline && Date() < secondOfflineDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.connectionPhase, .windowsOffline)
        await transport.injectHealth(TransportHealthEvent(channel: .agent, state: .online, at: Date(), detail: nil))

        let recoveryDeadline = Date().addingTimeInterval(2)
        var monitorRecovered = false
        while Date() < recoveryDeadline {
            let metrics = await transport.statusProbeMetrics()
            if metrics.count > metricsBeforeDrop.count && store.machine.state == .online {
                monitorRecovered = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(monitorRecovered, "Foreground resume should install a fresh monitor after the cancelled monitor exits")
        let finalMetrics = await transport.statusProbeMetrics()
        XCTAssertLessThanOrEqual(finalMetrics.maxConcurrent, 1)
        await store.suspend()
    }

    func testAgentOnlineDuringFailedMonitorProbeRetriesBeforeBackoffWithoutConcurrentProbe() async throws {
        let machineId = "machine-agent-wake-retry-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x3B, count: 32))
        let transport = ConnectionScenarioTransport(mode: .normal)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()

        let failedProbe = await transport.holdAndFailNextStatusProbe()
        await transport.injectHealth(TransportHealthEvent(channel: .agent, state: .offline, at: Date(), detail: "test offline"))
        let offlineDeadline = Date().addingTimeInterval(1)
        while store.connectionPhase != .windowsOffline && Date() < offlineDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.connectionPhase, .windowsOffline)

        var heldProbeStarted = false
        let heldProbeDeadline = Date().addingTimeInterval(2)
        while Date() < heldProbeDeadline {
            let metrics = await transport.statusProbeMetrics()
            if metrics.count == failedProbe && metrics.active == 1 {
                heldProbeStarted = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(heldProbeStarted, "The sole monitor should enter the gated authenticated status probe")

        let recoveryEventAt = Date()
        await transport.injectHealth(TransportHealthEvent(channel: .agent, state: .online, at: recoveryEventAt, detail: nil))
        let healthAppliedDeadline = Date().addingTimeInterval(1)
        while store.desktopStatusUpdatedAt != recoveryEventAt && Date() < healthAppliedDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.desktopStatusUpdatedAt, recoveryEventAt, "The online health event must be consumed while the monitor probe is still held")
        let metricsWhileProbeHeld = await transport.statusProbeMetrics()
        XCTAssertEqual(metricsWhileProbeHeld.count, failedProbe, "An online health event must not start a second authentication probe")
        XCTAssertEqual(metricsWhileProbeHeld.active, 1)

        let releasedAt = Date()
        await transport.releaseHeldStatusProbe()
        let retryDeadline = releasedAt.addingTimeInterval(1)
        var retryStarted = false
        while Date() < retryDeadline {
            let metrics = await transport.statusProbeMetrics()
            if metrics.count >= failedProbe + 1 {
                retryStarted = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(retryStarted, "The buffered online wake should start the retry before the 2-second failure backoff")

        let onlineDeadline = Date().addingTimeInterval(1)
        while store.machine.state != .online && Date() < onlineDeadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.machine.state, .online)
        XCTAssertEqual(store.connectionPhase, .online)
        let finalMetrics = await transport.statusProbeMetrics()
        XCTAssertLessThanOrEqual(finalMetrics.maxConcurrent, 1, "Only the connection monitor may own authenticated status probes")
        await store.suspend()
    }

    func testStalePairingBecomesExplicitRepairRequired() async throws {
        let machineId = "machine-stale-state-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x33, count: 32))
        let store = WorkspaceStore(transport: ConnectionScenarioTransport(mode: .stalePairing), cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        XCTAssertEqual(store.machine.state, .offline)
        XCTAssertEqual(store.connectionPhase, .pairingExpired)
        XCTAssertFalse(store.isPaired)
        XCTAssertTrue(store.errors["connection"]?.contains("Repair required") == true)
    }

    func testGetStatusTimeoutCannotLeaveConnecting() async throws {
        let machineId = "machine-status-timeout-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x34, count: 32))
        let store = WorkspaceStore(transport: ConnectionScenarioTransport(mode: .statusTimeout), cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        XCTAssertEqual(store.machine.state, .offline)
        XCTAssertEqual(store.connectionPhase, .timedOut)
        await store.suspend()
    }

    func testListRuntimesFailureKeepsMachineOnline() async throws {
        let machineId = "machine-metadata-degraded-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x35, count: 32))
        let store = WorkspaceStore(transport: ConnectionScenarioTransport(mode: .runtimesFailure), cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        XCTAssertEqual(store.machine.state, .online)
        XCTAssertEqual(store.connectionPhase, .online)
        XCTAssertNotNil(store.errors["sync"])
        await store.suspend()
    }

    func testAuthenticatedRoundTripSurvivesPostConnectHealthRace() async throws {
        let machineId = "machine-post-auth-race-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x38, count: 32))
        let store = WorkspaceStore(transport: ConnectionScenarioTransport(mode: .authenticatedThenAgentOffline), cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)

        let authenticated = await store.start()

        XCTAssertTrue(authenticated, "An authenticated getStatus round-trip must remain authoritative even if health state changes before start() returns")
        XCTAssertEqual(store.machine.state, .offline)
        XCTAssertEqual(store.connectionPhase, .windowsOffline)
        XCTAssertTrue(PairingKeyStore.isPaired(machineId: machineId))
        await store.suspend()
    }

    func testForegroundReconnectReturnsOnline() async throws {
        let machineId = "machine-foreground-reconnect-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x36, count: 32))
        let transport = ConnectionScenarioTransport(mode: .normal)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        await store.suspend()
        await store.resumeFromForeground()
        XCTAssertEqual(store.machine.state, .online)
        XCTAssertEqual(store.connectionPhase, .online)
        let connectionCount = await transport.connectionCount()
        XCTAssertGreaterThanOrEqual(connectionCount, 2)
        await store.suspend()
    }

    func testForegroundCallbacksAvoidUnnecessaryReconnectAndHideBriefStatusFlash() async throws {
        let machineId = "machine-foreground-presentation-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x39, count: 32))
        let transport = ConnectionScenarioTransport(mode: .normal)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        XCTAssertEqual(store.machine.state, .online)
        let initialConnects = await transport.connectionCount()
        await store.resumeFromForeground()
        let connectsAfterForeground = await transport.connectionCount()
        XCTAssertEqual(connectsAfterForeground, initialConnects, "Duplicate foreground callbacks must not recycle an online socket")

        await store.suspend()
        await transport.setExecutionDelay(nanoseconds: 220_000_000)
        let resuming = Task { await store.resumeFromForeground() }
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertTrue(store.deferringTransientConnectionPresentation)
        XCTAssertEqual(store.displayedMachineState, .online, "Brief reconnect does not flash Offline")
        XCTAssertFalse(store.shouldDisplayConnectionBanner)
        await resuming.value
        XCTAssertEqual(store.machine.state, .online)
        XCTAssertFalse(store.deferringTransientConnectionPresentation)
        await store.suspend()

        // Real USB recovery takes several seconds for authenticated status. Keep its
        // foreground display stable without delaying the actual transport reconnect.
        await transport.setExecutionDelay(nanoseconds: 3_000_000_000)
        let slowerResume = Task { await store.resumeFromForeground() }
        try await Task.sleep(nanoseconds: 2_500_000_000)
        XCTAssertTrue(store.deferringTransientConnectionPresentation)
        XCTAssertEqual(store.displayedMachineState, .online)
        XCTAssertFalse(store.shouldDisplayConnectionBanner)
        await slowerResume.value
        XCTAssertEqual(store.machine.state, .online)
        XCTAssertFalse(store.deferringTransientConnectionPresentation)
        await store.suspend()

        // Foreground suppression is presentation-only and must expire if the
        // authenticated reconnect truly remains unavailable beyond its grace.
        await transport.setExecutionDelay(nanoseconds: 6_500_000_000)
        let stalledResume = Task { await store.resumeFromForeground() }
        try await Task.sleep(nanoseconds: 5_800_000_000)
        XCTAssertFalse(store.deferringTransientConnectionPresentation)
        XCTAssertNotEqual(store.machine.state, .online)
        XCTAssertTrue(store.shouldDisplayConnectionBanner)
        await stalledResume.value
        XCTAssertEqual(store.machine.state, .online)
        await store.suspend()
    }

    func testSustainedRelayFailureBecomesVisibleAfterPresentationGrace() async throws {
        let machineId = "machine-presentation-expiry-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x3A, count: 32))
        let transport = ConnectionScenarioTransport(mode: .normal)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()
        await transport.setExecutionDelay(nanoseconds: 2_700_000_000)
        await transport.injectHealth(TransportHealthEvent(channel: .relay, state: .offline, at: Date(), detail: "test drop"))
        try await Task.sleep(nanoseconds: 65_000_000)
        XCTAssertTrue(store.deferringTransientConnectionPresentation)
        XCTAssertFalse(store.shouldDisplayConnectionBanner, "Brief outage must remain visually silent")
        try await Task.sleep(nanoseconds: 2_600_000_000)
        XCTAssertFalse(store.deferringTransientConnectionPresentation)
        XCTAssertTrue(store.shouldDisplayConnectionBanner, "Persistent outage must become visible without lying about connectivity")
        await store.suspend()
    }

    func testConnectionMonitorRecoversSocketDropWithinOneSecond() async throws {
        let machineId = "machine-fast-reconnect-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x37, count: 32))
        let transport = ConnectionScenarioTransport(mode: .normal)
        let store = WorkspaceStore(transport: transport, cache: try SQLiteStore.inMemory())
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        await store.start()

        await transport.forceDisconnect()
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(1.0)
        while Date() < deadline {
            if await transport.isConnected, store.connectionPhase == .online { break }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let connected = await transport.isConnected
        let elapsed = Date().timeIntervalSince(startedAt)
        let connectionCount = await transport.connectionCount()

        XCTAssertTrue(connected, "The background monitor should reconnect without waiting for a manual foreground cycle")
        XCTAssertLessThan(elapsed, 1.0, "Socket-drop recovery, including authentication, should stay below one second")
        XCTAssertGreaterThanOrEqual(connectionCount, 2)
        XCTAssertEqual(store.connectionPhase, .online)
        await store.suspend()
    }

    func testSuccessfulPairingLoadsClaudeRuntimeAndPreservesCachedClaudeHistory() async throws {
        let machineId = "machine-load-runtimes-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        try PairingKeyStore.savePairing(machineId: machineId, sharedKey: Data(repeating: 0x33, count: 32))
        let cache = try SQLiteStore.inMemory()
        let now = Date()
        let claudeRuntime = RuntimeDescriptor(id: "runtime.cloudcode", machineId: machineId, kind: .cloudcode, name: "Claude Code", status: "READY")
        let claudeInstance = InstanceDescriptor(id: "claude-instance", runtimeId: claudeRuntime.id, name: "Claude Code", subtitle: nil, status: "READY")
        let claudeSession = SessionDescriptor(id: "claude-session", instanceId: claudeInstance.id, title: "Existing Claude chat", state: .idle, updatedAt: now)
        let claudeMessage = ChatMessage(
            id: "cached-claude-reply",
            sessionId: claudeSession.id,
            sequence: 1,
            role: .assistant,
            kind: .text,
            text: "Existing Claude history",
            toolName: nil,
            toolStatus: nil,
            detail: nil,
            createdAt: now
        )
        try await cache.put([claudeRuntime], key: "runtimes")
        try await cache.put([claudeInstance], key: "instances")
        try await cache.put([claudeSession], key: "sessions")
        try await cache.upsertMessages([claudeMessage])
        let transport = RuntimeLoadingTransport()
        let store = WorkspaceStore(transport: transport, cache: cache)
        store.machine = MachineMetadata(id: machineId, name: "My PC", state: .connecting)
        store.messagesBySession[claudeSession.id] = [claudeMessage]
        var stages: [PairingStage] = []

        await store.start { stages.append($0) }

        XCTAssertEqual(store.machine.state, .online)
        XCTAssertEqual(Set(store.runtimes.map(\.id)), Set(["runtime.web", "runtime.codex", "runtime.cloudcode"]))
        XCTAssertEqual(store.instances.map(\.id), [claudeInstance.id])
        XCTAssertEqual(store.sessions.map(\.id), [claudeSession.id])
        XCTAssertEqual(store.messagesBySession[claudeSession.id]?.map(\.id), [claudeMessage.id])
        let cachedInstancesValue: [InstanceDescriptor]? = try await cache.get([InstanceDescriptor].self, key: "instances")
        let cachedSessionsValue: [SessionDescriptor]? = try await cache.get([SessionDescriptor].self, key: "sessions")
        let cachedInstances = try XCTUnwrap(cachedInstancesValue)
        let cachedSessions = try XCTUnwrap(cachedSessionsValue)
        XCTAssertEqual(cachedInstances.map(\.id), [claudeInstance.id])
        XCTAssertEqual(cachedSessions.map(\.id), [claudeSession.id])
        let cachedMessageCount = try await cache.messageCount(sessionId: claudeSession.id)
        XCTAssertEqual(cachedMessageCount, 1)
        XCTAssertEqual(stages, [.connectingRemoteAI, .loadingRuntimes])
        await store.suspend()
    }

    func testSuccessfulPairingReportsAllStagesThroughSecureKeySaved() async throws {
        let machineId = "machine-success-stages-\(UUID().uuidString)"
        defer { PairingKeyStore.deletePairing(machineId: machineId) }
        let deviceId = try PairingKeyStore.deviceId()
        let key = try machinePublicKey()
        let socket = ScriptedSocket([
            .success(try relayReady(machineId: machineId, deviceId: deviceId)),
            .success(try challenge(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key)),
            .success(try accept(machineId: machineId, deviceId: deviceId, machinePublicKeyB64: key))
        ])
        var stages: [PairingStage] = []
        _ = try await makeClient(socket: socket).pair(baseURL: URL(string: "https://relay.example.com")!, machineId: machineId, pairingCode: "12345678") { stages.append($0) }
        XCTAssertEqual(stages, [.preparing, .connectingRelay, .relayConnected, .sendingRequest, .waitingChallenge, .challengeReceived, .verifyingWindowsKey, .sendingProof, .waitingApproval, .secureKeySaved])
        XCTAssertEqual(socket.outbound.count, 2)
    }
}
