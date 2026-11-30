// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation
import Testing
import Network
import AudioutProtocol
@testable import AudioutCore

/// Lifecycle tests for `CompanionServer` (PLAN-COMPANION-APP T5), driven
/// through real loopback WebSocket connections handed straight to the
/// internal `accept(_:)` seam — NEVER through `start(identity:)`'s own listener.
/// That listener binds ALL interfaces and Bonjour-advertises, and an
/// all-interfaces bind is exactly what trips macOS's Application Firewall
/// "accept incoming network connections?" prompt for the xctest process on a
/// `swift test` run (the same lesson `DACPServerTests` documents, applied
/// again here). The loopback listener below is restricted to `127.0.0.1`
/// via `requiredLocalEndpoint` for the same reason.
@Suite struct CompanionServerTests {

    // MARK: - Concurrency-safe test plumbing

    /// A lock-guarded value box; network callbacks fire on `netQueue`, the
    /// server's callbacks on its own queue, and the test task polls —
    /// three threads, one lock. (Same rationale as `DACPServerTests.Signal`,
    /// generalized because these tests accumulate messages, not just flags.)
    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T {
            get { lock.withLock { _value } }
            set { lock.withLock { _value = newValue } }
        }
        func withLock<R>(_ body: (inout T) -> R) -> R {
            lock.withLock { body(&_value) }
        }
    }

    /// Everything one test client observed: decoded server frames plus
    /// whether its connection has died (error, EOF, close, or cancel — the
    /// tests treat them uniformly, like the server does).
    private final class MessageLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _messages: [CompanionMessage] = []
        private var _closed = false
        private var _pings = 0
        func append(_ message: CompanionMessage) { lock.withLock { _messages.append(message) } }
        func markClosed() { lock.withLock { _closed = true } }
        func notePing() { lock.withLock { _pings += 1 } }
        var messages: [CompanionMessage] { lock.withLock { _messages } }
        var closed: Bool { lock.withLock { _closed } }
        /// Server pings this client's own receive loop saw.
        var pings: Int { lock.withLock { _pings } }
        func contains(_ message: CompanionMessage) -> Bool { messages.contains(message) }
    }

    /// Poll until `condition` holds or `timeout` elapses, sleeping between
    /// polls. The state these tests wait for arrives on dispatch queues, so
    /// the poll yields its thread instead of pumping a run loop, which on a
    /// non-main thread has no sources and returned at once: the old form was
    /// a busy loop, measured spinning a cooperative thread on CI.
    ///
    /// The default is `SuiteWait.timeout`, not a number of its own: this is a
    /// hang-stop, and a private deadline sized against the operation measures
    /// how promptly a contended machine gets round to the poll instead. A few
    /// seconds is not generous here — it is the length of a starve, and the
    /// test then reports as whatever it asserted next (a reply that never came).
    /// An explicit `timeout:` still means "I meant this expiry" (a negative
    /// check), matching `SuiteWait`'s rule.
    private func waitUntil(
        timeout: TimeInterval? = nil,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: () -> Bool
    ) async -> Bool {
        await SuiteWait.until(timeout: timeout, sourceLocation: sourceLocation, condition)
        return condition()
    }

    // MARK: - Loopback WebSocket harness

    /// A `127.0.0.1`-only WebSocket listener whose accepted server-side
    /// connections are what `CompanionServer.start(identity:)`'s own
    /// `newConnectionHandler` would see minus the TLS layer: un-started,
    /// WebSocket in the stack, ready to hand to `accept(_:)`.
    private final class LoopbackHub: @unchecked Sendable {
        let listener: NWListener
        let netQueue = DispatchQueue(label: "CompanionServerTests.loopback")
        private let lock = NSLock()
        private var pending: [NWConnection] = []
        private var _isReady = false

        init() throws {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
            let ws = NWProtocolWebSocket.Options()
            ws.autoReplyPing = true
            params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
            listener = try NWListener(using: params)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.lock.withLock { self.pending.append(connection) }
            }
            // Wait for `.ready`, not a non-nil `.port`: with
            // `requiredLocalEndpoint` pinned to port `.any`, `listener.port`
            // populates EARLY as a placeholder `0` (see DACPServerTests'
            // makeLoopbackPair comment for the standalone repro).
            listener.stateUpdateHandler = { [weak self] state in
                if case .ready = state {
                    guard let self else { return }
                    self.lock.withLock { self._isReady = true }
                }
            }
            listener.start(queue: netQueue)
        }

        var isReady: Bool { lock.withLock { _isReady } }
        var hasPending: Bool { lock.withLock { !pending.isEmpty } }
        func popPending() -> NWConnection? {
            lock.withLock { pending.isEmpty ? nil : pending.removeFirst() }
        }
        func cancel() { listener.cancel() }
    }

    private func makeHub() async throws -> LoopbackHub {
        let hub = try LoopbackHub()
        try #require(await waitUntil { hub.isReady }, "test loopback listener never reached .ready")
        let port = try #require(hub.listener.port, "listener bound no port")
        try #require(port.rawValue != 0, "listener port never left the placeholder 0")
        return hub
    }

    /// Connect one WebSocket client through `hub` and hand its server side
    /// to `server.accept(_:)`. The client's WebSocket handshake only
    /// completes once the server side is started, so acceptance happens
    /// in here — waiting for client `.ready` before returning proves the
    /// full upgrade round-tripped.
    private func connectClient(via hub: LoopbackHub, to server: CompanionServer, autoReplyPing: Bool = false) async throws -> (client: NWConnection, log: MessageLog) {
        let port = try #require(hub.listener.port)
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = autoReplyPing // the liveness tests' live/dead knob
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        // A WebSocket CLIENT must connect to a `ws://` URL endpoint — with a
        // plain host/port endpoint the upgrade handshake aborts
        // (ECONNABORTED, client stuck in .waiting; reproduced standalone
        // against this SDK). The server side is indifferent.
        let url = try #require(URL(string: "ws://127.0.0.1:\(port.rawValue)"))
        let client = NWConnection(to: .url(url), using: params)

        let log = MessageLog()
        let ready = LockedBox(false)
        client.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.value = true
            case .cancelled, .failed: log.markClosed()
            default: break
            }
        }
        client.start(queue: hub.netQueue)
        receiveInto(log, from: client)

        try #require(await waitUntil { hub.hasPending }, "the loopback listener never accepted the client")
        let serverSide = try #require(hub.popPending())
        server.accept(serverSide)
        try #require(await waitUntil { ready.value }, "the WebSocket handshake never completed")
        return (client, log)
    }

    /// Re-arming client-side receive: decode every text frame into `log`,
    /// mark closed on error/EOF/close.
    private func receiveInto(_ log: MessageLog, from client: NWConnection) {
        client.receiveMessage { data, context, _, error in
            if error != nil { log.markClosed(); return }
            if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                if metadata.opcode == .close {
                    log.markClosed()
                    return
                }
                if metadata.opcode == .ping { log.notePing() }
            }
            guard let data, !data.isEmpty else { log.markClosed(); return }
            if let envelope = try? CompanionEnvelope.decode(data) {
                log.append(envelope.message)
            }
            self.receiveInto(log, from: client)
        }
    }

    private func sendText(_ data: Data, over client: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: .text)
        let context = NWConnection.ContentContext(identifier: "text", metadata: [metadata])
        client.send(content: data, contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
    }

    /// The phone key every test signs with unless it is about telling
    /// phones apart: a fixed scalar, so its client id is a constant.
    static let testKey = try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x11, count: 32))
    static var testClientID: String {
        CompanionPairing.clientID(forPublicKey: testKey.publicKey.rawRepresentation)
    }

    /// The certificate fingerprint every server under test claims, and so
    /// what every test phone signs over.
    static let testFingerprint = Data(repeating: 0xAB, count: 32)

    /// The nonce of the `challenge` this client received, once it has.
    private func challengeNonce(in log: MessageLog) async throws -> Data {
        func nonce() -> Data? {
            for case .challenge(let text) in log.messages { return Data(base64Encoded: text) }
            return nil
        }
        try #require(await waitUntil { nonce() != nil }, "the server never sent its challenge")
        return try #require(nonce())
    }

    /// Wait for this connection's challenge, sign it with `key` over
    /// `fingerprint`, and send the hello — what a real phone does.
    private func sendAuthenticatedHello(over client: NWConnection, log: MessageLog,
                                        key: P256.Signing.PrivateKey = CompanionServerTests.testKey,
                                        name: String = "phone",
                                        protoVersion: Int = CompanionProto.version,
                                        fingerprint: Data = CompanionServerTests.testFingerprint) async throws {
        let nonce = try await challengeNonce(in: log)
        let signature = try key.signature(for: CompanionPairing.authenticationMessage(
            serverNonce: nonce, serverCertificateSHA256: fingerprint))
        sendText(try CompanionEnvelope(message: .hello(
            clientKey: key.publicKey.rawRepresentation.base64EncodedString(),
            clientName: name,
            protoVersion: protoVersion,
            signature: signature.rawRepresentation.base64EncodedString())).encoded(), over: client)
    }

    /// A server claiming ``testFingerprint`` as its certificate. Its
    /// deadlines and liveness ticks run on `clock`, so none fires unless the
    /// test advances it: on the wall clock a starved test could send its
    /// hello after the 5 s pre-hello deadline had already closed the socket.
    private func makeServer(clock: ManualDelayClock = ManualDelayClock()) -> CompanionServer {
        let server = CompanionServer(delayClock: clock.queueHoppingClock, uptimeClock: clock.uptime)
        server.localCertificateSHA256 = Self.testFingerprint
        return server
    }

    /// A server whose T24 approval gate answers `.approved` instantly — what
    /// every pre-approval test below means by "a client hellos and is
    /// promoted". The gate's own behavior is tested separately at the end.
    private func makeAutoApprovingServer(clock: ManualDelayClock = ManualDelayClock()) -> CompanionServer {
        let server = makeServer(clock: clock)
        server.onApprovalRequest = { _, _, _, decide in decide(.approved) }
        return server
    }

    /// A minimal-but-real snapshot; `volume` differentiates fixtures so
    /// broadcast tests can assert which one arrived.
    private func makeSnapshot(volume: Int = 50, serverName: String = "TestMac") -> Snapshot {
        Snapshot(
            serverName: serverName,
            devices: [],
            mainOut: MainOutState(kind: "selected"),
            mainOutMasterVolume: volume,
            mainOutMuted: false,
            groups: [],
            appRoutes: [],
            liveRoutedAppNames: [:],
            addableApps: [],
            localFallbackActive: false,
            settings: SettingsState(
                connectVolume: 25, connectVolumeMin: 0, connectVolumeMax: 100,
                startBufferMs: 2000, startBufferOptionsMs: [1000, 2000, 4000]
            )
        )
    }

    // MARK: - Handshake

    @Test func handshakeYieldsWelcomeCarryingTheCachedSnapshot() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }

        let snapshot = makeSnapshot()
        server.broadcast(snapshot) // cached before any client exists

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)

        #expect(await waitUntil { log.contains(.welcome(serverName: "TestMac", protoVersion: CompanionProto.version, snapshot: snapshot, companionToken: nil)) },
                "the client never received its welcome with the cached snapshot")
    }

    @Test func welcomeCarriesWhateverCompanionTokenTheWiringAnswers() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.companionToken = { "eyJ2IjoxfQ.c2ln" }

        let snapshot = makeSnapshot()
        server.broadcast(snapshot)

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)

        #expect(await waitUntil { log.contains(.welcome(serverName: "TestMac", protoVersion: CompanionProto.version, snapshot: snapshot, companionToken: "eyJ2IjoxfQ.c2ln")) },
                "the welcome should carry the token the wiring answered at send time")
    }

    /// The join id is what lets a phone's own analytics say which Mac it was
    /// talking to, so two phones connecting to one Mac have to read the same
    /// value. Generate it per welcome instead of reading the persisted one and
    /// every connection looks like a different Mac.
    @Test func everyWelcomeCarriesTheSameJoinID() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.serverID = { "7C7F4E2A-0D19-4C6E-9B31-9F1E5A3D2B08" }

        let snapshot = makeSnapshot()
        server.broadcast(snapshot)

        func joinIDOfNextWelcome() async throws -> String? {
            let (client, log) = try await connectClient(via: hub, to: server)
            defer { client.cancel() }
            try await sendAuthenticatedHello(over: client, log: log)
            try #require(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                         "the client was never welcomed")
            for message in log.messages {
                if case .welcome(_, _, _, _, let serverID) = message { return serverID }
            }
            return nil
        }

        #expect(try await joinIDOfNextWelcome() == "7C7F4E2A-0D19-4C6E-9B31-9F1E5A3D2B08")
        #expect(try await joinIDOfNextWelcome() == "7C7F4E2A-0D19-4C6E-9B31-9F1E5A3D2B08")
    }

    @Test func aTokenArrivingAfterTheWelcomeIsPushedToConnectedClients() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        try #require(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                     "welcome never arrived")

        server.sendCompanionToken("eyJ2IjoxfQ.c2ln")

        #expect(await waitUntil { log.contains(.companionToken("eyJ2IjoxfQ.c2ln")) },
                "a phone connected before the licence should be handed the token without reconnecting")
    }

    @Test func newerProtoHelloIsRefusedWithGoodbye() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log, protoVersion: CompanionProto.version + 1)

        #expect(await waitUntil { log.contains(.goodbye(reason: "protoMismatch")) },
                "the newer-proto client never got its goodbye")
        #expect(await waitUntil { log.closed },
                "the refused client's connection was never closed")
        #expect(!log.messages.contains { if case .welcome = $0 { return true } else { return false } },
                "a refused client must never be welcomed")
    }

    @Test func silentClientIsCancelledAfterTheHandshakeDeadline() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let clock = ManualDelayClock()
        let server = makeAutoApprovingServer(clock: clock)
        defer { server.stop() }

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        // Deliberately never send hello — the exact idle-peer shape the
        // deadline exists for.
        clock.advance(by: CompanionServer.preHelloTimeout)
        #expect(await waitUntil { log.closed },
                "the server never cancelled the client that skipped its hello")
    }

    // MARK: - Commands

    /// Red if `CommandResult.refusalCode` stopped reaching the wire.
    @Test func commandRoundTripDeliversTheReply() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }

        server.onCommand = { requestID, command, _, reply in
            #expect(requestID == "req-1")
            #expect(command == .setDeviceVolume(id: "dev-1", volume: 40))
            // Reply from off the server queue, like the wiring layer's
            // main-thread hop will.
            DispatchQueue.global().async {
                reply(.init(applied: false, refusalReason: "no such device", refusalCode: CompanionRefusalCode.busy, autoSwappedCurrentDevice: true))
            }
        }

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        // Wait for promotion before the first command. Approval reaches the
        // server as two queued jobs; a command frame that lands between them
        // is dropped as "command before hello" and the reply never comes.
        try #require(await waitUntil { server.test_clientNames().contains("phone") },
                     "the client was never promoted")
        sendText(try CompanionEnvelope(message: .command(requestID: "req-1", command: .setDeviceVolume(id: "dev-1", volume: 40))).encoded(), over: client)

        #expect(await waitUntil { log.contains(.commandResult(requestID: "req-1", applied: false, refusalReason: "no such device", autoSwappedCurrentDevice: true, refusalCode: CompanionRefusalCode.busy)) },
                "the command's result never came back")
    }

    // MARK: - Broadcast

    @Test func broadcastReachesEveryClientAndSuppressesIdenticalSnapshots() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }

        let snap1 = makeSnapshot(volume: 10)
        server.broadcast(snap1)

        let (clientA, logA) = try await connectClient(via: hub, to: server)
        defer { clientA.cancel() }
        let (clientB, logB) = try await connectClient(via: hub, to: server)
        defer { clientB.cancel() }
        try await sendAuthenticatedHello(over: clientA, log: logA, name: "phoneA")
        try await sendAuthenticatedHello(over: clientB, log: logB, name: "phoneB")
        try #require(await waitUntil {
            logA.contains(.welcome(serverName: "TestMac", protoVersion: CompanionProto.version, snapshot: snap1, companionToken: nil))
                && logB.contains(.welcome(serverName: "TestMac", protoVersion: CompanionProto.version, snapshot: snap1, companionToken: nil))
        }, "both clients must be welcomed before broadcasting")

        let snap2 = makeSnapshot(volume: 20)
        let snap3 = makeSnapshot(volume: 30)
        server.broadcast(snap2)
        server.broadcast(snap2) // identical — must be suppressed
        server.broadcast(snap3) // sentinel: once this arrives, snap2's fate is settled

        for log in [logA, logB] {
            #expect(await waitUntil { log.contains(.state(snapshot: snap3)) },
                    "a broadcast never reached a connected client")
            #expect(log.messages.filter { $0 == .state(snapshot: snap2) }.count == 1,
                    "an identical snapshot broadcast was not suppressed (or was dropped)")
        }
    }

    // MARK: - Bad clients hurt only themselves

    @Test func malformedFrameClosesOnlyTheOffender() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }

        let snap1 = makeSnapshot(volume: 10)
        server.broadcast(snap1)
        let (offender, offenderLog) = try await connectClient(via: hub, to: server)
        defer { offender.cancel() }
        let (bystander, bystanderLog) = try await connectClient(via: hub, to: server)
        defer { bystander.cancel() }
        try await sendAuthenticatedHello(over: offender, log: offenderLog, name: "offender")
        try await sendAuthenticatedHello(over: bystander, log: bystanderLog, name: "bystander")
        try #require(await waitUntil {
            [offenderLog, bystanderLog].allSatisfy { log in
                log.messages.contains { if case .welcome = $0 { return true } else { return false } }
            }
        }, "both clients must be welcomed first")

        sendText(Data("definitely not json".utf8), over: offender)
        #expect(await waitUntil { offenderLog.closed },
                "the malformed-frame sender was never closed")

        let snap2 = makeSnapshot(volume: 20)
        server.broadcast(snap2)
        #expect(await waitUntil { bystanderLog.contains(.state(snapshot: snap2)) },
                "the bystander stopped receiving broadcasts after another client misbehaved")
        #expect(!bystanderLog.closed, "the bystander must stay connected")
    }

    @Test func oversizedFrameClosesTheOffender() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        // Valid JSON, over the 64 KB per-message cap — the size check, not
        // the malformed-frame path, is what must trip.
        let hugeName = String(repeating: "a", count: 70_000)
        try await sendAuthenticatedHello(over: client, log: log, name: hugeName)
        #expect(await waitUntil { log.closed },
                "the oversized-frame sender was never closed")
    }

    // MARK: - Client cap

    @Test func clientCapRefusesPolitelyAndKeepsExistingClients() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        server.test_maxClientsOverride = 1 // real cap is 16
        defer { server.stop() }

        let (kept, keptLog) = try await connectClient(via: hub, to: server)
        defer { kept.cancel() }
        try await sendAuthenticatedHello(over: kept, log: keptLog, name: "first")
        try #require(await waitUntil { server.test_clientNames() == ["first"] },
                     "the first client was never promoted")

        // The cap is enforced at HELLO (promotion), not at accept — merely
        // connecting must not trip it (that's the pre-hello ghost fix).
        let (refused, refusedLog) = try await connectClient(via: hub, to: server)
        defer { refused.cancel() }
        try await sendAuthenticatedHello(over: refused, log: refusedLog, name: "second")
        #expect(await waitUntil { refusedLog.contains(.goodbye(reason: "serverFull")) },
                "the over-cap client never got its polite goodbye")
        #expect(await waitUntil { refusedLog.closed },
                "the over-cap client's connection was never closed")

        // The kept client said hello before any snapshot existed, so this
        // first broadcast also exercises the deferred-welcome path.
        let snapshot = makeSnapshot()
        server.broadcast(snapshot)
        #expect(await waitUntil { keptLog.contains(.welcome(serverName: "TestMac", protoVersion: CompanionProto.version, snapshot: snapshot, companionToken: nil)) },
                "the within-cap client stopped working after a refusal")
        #expect(!keptLog.closed, "the within-cap client must stay connected")
    }

    // MARK: - Teardown + identity

    @Test func stopCancelsEveryConnection() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() } // idempotent second stop

        let counts = LockedBox<[Int]>([])
        server.onClientCountChanged = { count in
            counts.withLock { $0.append(count) }
        }

        let (clientA, logA) = try await connectClient(via: hub, to: server)
        defer { clientA.cancel() }
        let (clientB, logB) = try await connectClient(via: hub, to: server)
        defer { clientB.cancel() }
        try await sendAuthenticatedHello(over: clientA, log: logA, name: "phoneA")
        try await sendAuthenticatedHello(over: clientB, log: logB, name: "phoneB")
        try #require(await waitUntil { counts.value.last == 2 }, "both clients were never counted")

        server.stop()
        #expect(await waitUntil { logA.closed && logB.closed },
                "stop() left a client connection alive")
        #expect(await waitUntil { counts.value.last == 0 }, "stop() must report the count dropping to 0")
        // The default stop reason is `shutdown` — every promoted client gets
        // the best-effort goodbye before its socket closes, so the phone
        // never mistakes a deliberate stop for a transport failure.
        for log in [logA, logB] {
            #expect(await waitUntil { log.contains(.goodbye(reason: CompanionGoodbyeReason.shutdown)) },
                    "stop() closed a client without its goodbye")
        }
    }

    @Test func stopSendsGoodbyeCarryingTheGivenReason() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        try #require(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                     "the client was never welcomed")

        // The Settings-checkbox-off path: the phone must learn the server
        // was DISABLED (settle quietly) rather than see a bare socket error
        // (redial forever).
        server.stop(reason: CompanionGoodbyeReason.disabled)
        #expect(await waitUntil { log.contains(.goodbye(reason: CompanionGoodbyeReason.disabled)) },
                "the disabled-stop never sent its goodbye")
        #expect(await waitUntil { log.closed }, "the disabled-stop never closed the connection")
    }

    // MARK: - Pre-hello connections never occupy client slots

    /// Regression for the proven iOS-probe bug: a plain connection that
    /// never hellos (the iOS client's own address-resolve probe does exactly
    /// this) used to enter `clients` immediately and count against
    /// `maxClients`, so a few reconnecting phones could exhaust the cap with
    /// ghosts.
    @Test func preHelloConnectionsDoNotConsumeClientSlots() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        server.test_maxClientsOverride = 1
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        // The ghost connects first and never says hello.
        let (ghost, _) = try await connectClient(via: hub, to: server)
        defer { ghost.cancel() }

        // A real phone arriving after the ghost must still get the one slot.
        let (real, realLog) = try await connectClient(via: hub, to: server)
        defer { real.cancel() }
        try await sendAuthenticatedHello(over: real, log: realLog, name: "real")
        #expect(await waitUntil { realLog.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                "an un-helloed ghost consumed the only client slot")

        // And the cap still bites at promotion: a SECOND helloing client is
        // refused.
        let (late, lateLog) = try await connectClient(via: hub, to: server)
        defer { late.cancel() }
        try await sendAuthenticatedHello(over: late, log: lateLog, name: "late")
        #expect(await waitUntil { lateLog.contains(.goodbye(reason: CompanionGoodbyeReason.serverFull)) },
                "the over-cap helloing client was never refused")
    }

    @Test func pendingFloodBeyondTheCapIsDroppedImmediately() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        server.test_pendingCapOverride = 1 // real cap is 32
        defer { server.stop() }

        // Occupies the only pending slot and never hellos.
        let (ghost, _) = try await connectClient(via: hub, to: server)
        defer { ghost.cancel() }

        // The next arrival must be cancelled on arrival (no goodbye, no held
        // fd) — connect raw because the WS upgrade will never complete.
        let port = try #require(hub.listener.port)
        let params = NWParameters.tcp
        let ws = NWProtocolWebSocket.Options()
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        let url = try #require(URL(string: "ws://127.0.0.1:\(port.rawValue)"))
        let flooder = NWConnection(to: .url(url), using: params)
        defer { flooder.cancel() }
        let dropped = LockedBox(false)
        flooder.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed, .waiting: dropped.value = true
            default: break
            }
        }
        flooder.start(queue: hub.netQueue)
        try #require(await waitUntil { hub.hasPending }, "the loopback listener never saw the flooder")
        let serverSide = try #require(hub.popPending())
        server.accept(serverSide)
        #expect(await waitUntil { dropped.value },
                "the over-pending-cap connection was never dropped")
    }

    // MARK: - Liveness

    /// A phone that vanishes without a FIN (airplane mode, out of range)
    /// answers no pings; the server must reap it — releasing its slot and
    /// firing `onClientDisconnected` so the wiring can end an orphaned drag.
    @Test func silentDeadClientIsReapedByLivenessPings() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let clock = ManualDelayClock()
        let server = makeAutoApprovingServer(clock: clock)
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let disconnected = LockedBox<[UUID]>([])
        server.onClientDisconnected = { id in disconnected.withLock { $0.append(id) } }

        // autoReplyPing defaults to FALSE in this harness — the client
        // upgrades and hellos, then never answers a ping: the dead-phone
        // shape (a real live client's stack auto-pongs).
        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        try #require(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                     "the client was never welcomed")

        // Every tick inside the liveness timeout pings; the next one reaps.
        let unansweredPings = Int(CompanionServer.livenessTimeout / CompanionServer.pingInterval)
        for ping in 1...unansweredPings {
            clock.advance(by: CompanionServer.pingInterval)
            try #require(await waitUntil { log.pings == ping }, "liveness tick \(ping) never pinged the client")
        }
        #expect(disconnected.value.isEmpty, "the client was reaped before the liveness timeout")
        clock.advance(by: CompanionServer.pingInterval)
        #expect(await waitUntil { !disconnected.value.isEmpty },
                "the server never reaped the client that stopped answering pings")
    }

    @Test func pongAnsweringClientSurvivesLivenessPings() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let clock = ManualDelayClock()
        let server = makeAutoApprovingServer(clock: clock)
        defer { server.stop() }
        server.broadcast(makeSnapshot(volume: 10))

        let disconnected = LockedBox<[UUID]>([])
        server.onClientDisconnected = { id in disconnected.withLock { $0.append(id) } }

        let (client, log) = try await connectClient(via: hub, to: server, autoReplyPing: true)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        try #require(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                     "the client was never welcomed")

        // Run ticks past the liveness timeout, letting each pong land before
        // the next tick; the auto-ponging client must never be reaped, and
        // must still be receiving broadcasts at the end.
        let ticks = Int(CompanionServer.livenessTimeout / CompanionServer.pingInterval) + 1
        for _ in 1...ticks {
            clock.advance(by: CompanionServer.pingInterval)
            let now = clock.uptime()
            try #require(await waitUntil { server.test_lastActivities() == [now] },
                         "the client's pong never refreshed its last activity")
        }
        #expect(disconnected.value.isEmpty, "a pong-answering client was reaped as dead")
        let snap2 = makeSnapshot(volume: 20)
        server.broadcast(snap2)
        #expect(await waitUntil { log.contains(.state(snapshot: snap2)) },
                "the surviving client stopped receiving broadcasts")
        #expect(!log.closed, "the surviving client's connection must stay open")
    }

    // MARK: - Hostile input hygiene

    @Test func clientNameIsTruncatedAtParse() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log, name: String(repeating: "a", count: 200))
        try #require(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                     "the long-named client was never welcomed")
        #expect(server.test_clientNames() == [String(repeating: "a", count: 64)],
                "the attacker-controlled clientName was not truncated at parse")
    }

    /// Turns red if a line break, control character or bidirectional
    /// override in the hello's name reaches a surface that shows it (an
    /// alert title, a Settings row), or if the cut to 64 characters stops
    /// applying.
    @Test func aClientNameIsFlattenedToOneLine() {
        #expect(CompanionServer.displayName("  Ada's\niPhone\r\u{2028}\u{0007}  ") == "Ada's iPhone")
        // U+202E and U+061C reorder the text around the name in the approval alert.
        #expect(CompanionServer.displayName("Ada\u{202E}\u{061C}enohPi") == "Ada  enohPi")
        #expect(CompanionServer.displayName("\n\n") == "")
        #expect(CompanionServer.displayName(String(repeating: "b", count: 200)).count == 64)
    }

    /// Turns red if the Bonjour TXT record stops carrying the Mac's model
    /// code, so a phone that has never connected shows `Audiout-…` again.
    @Test func theTXTRecordAdvertisesTheModelCode() {
        let txt = CompanionServer.txtRecord(fingerprint: Self.testFingerprint, modelCode: "MacBookPro17,1")
        #expect(txt[CompanionProto.TXTKey.model] == "MacBookPro17,1")
    }

    /// Turns red if an unreadable model code is advertised as an empty
    /// `model` key instead of being left out.
    @Test func theTXTRecordOmitsAnEmptyModelCode() {
        let txt = CompanionServer.txtRecord(fingerprint: Self.testFingerprint, modelCode: "")
        #expect(txt[CompanionProto.TXTKey.model] == nil)
        #expect(txt[CompanionProto.TXTKey.fingerprint] == CompanionPairing.fingerprintHex(Self.testFingerprint))
    }

    /// Refuse-forward must hold on EVERY frame, not just the hello — a peer
    /// that hellos at a compatible version and then sends newer-versioned
    /// envelopes gets the same goodbye a newer hello would.
    @Test func newerEnvelopeVersionOnALaterFrameIsRefused() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        try #require(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                     "the client was never welcomed")

        let envelope = CompanionEnvelope(
            message: .command(requestID: "r-newer", command: .setMainOutMuted(muted: true)),
            v: CompanionProto.version + 1
        )
        sendText(try envelope.encoded(), over: client)
        #expect(await waitUntil { log.contains(.goodbye(reason: CompanionGoodbyeReason.protoMismatch)) },
                "the newer-versioned frame was never refused")
        #expect(await waitUntil { log.closed },
                "the newer-versioned frame's sender was never closed")
    }

    @Test func disconnectReportsTheSameClientIDCommandsCarried() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }

        let commandClientID = LockedBox<UUID?>(nil)
        server.onCommand = { _, _, clientID, reply in
            commandClientID.value = clientID
            reply(.init(applied: true))
        }
        let disconnectedIDs = LockedBox<[UUID]>([])
        server.onClientDisconnected = { id in
            disconnectedIDs.withLock { $0.append(id) }
        }

        let (client, log) = try await connectClient(via: hub, to: server)
        try await sendAuthenticatedHello(over: client, log: log)
        // Same race as commandRoundTripDeliversTheReply: wait for promotion, then command.
        try #require(await waitUntil { server.test_clientNames().contains("phone") },
                     "the client was never promoted")
        sendText(try CompanionEnvelope(message: .command(requestID: "r1", command: .setMainOutMuted(muted: true))).encoded(), over: client)
        try #require(await waitUntil { log.contains(.commandResult(requestID: "r1", applied: true, refusalReason: nil, autoSwappedCurrentDevice: false)) },
                     "the command never completed")
        let observedID = try #require(commandClientID.value)

        // The phone walks away — the wiring layer needs to learn WHICH
        // client died so it can drop that client's rate-limiter bucket.
        client.cancel()
        #expect(await waitUntil { disconnectedIDs.value.contains(observedID) },
                "the disconnect never reported the client's ID (or reported a different one)")
    }

    // MARK: - Per-phone approval gate (T24)

    @Test func approvedDecisionPromotesAndWelcomes() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let asked = LockedBox<(id: String, name: String)?>(nil)
        server.onApprovalRequest = { clientID, clientName, _, decide in
            asked.value = (clientID, clientName)
            decide(.approved)
        }

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log, name: "Owner's iPhone")

        #expect(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                "the approved client was never welcomed")
        let request = try #require(asked.value)
        #expect(request.name == "Owner's iPhone")
        // No awaitingApproval frame on the fast path: an already-approved
        // phone must never flash "check your Mac".
        #expect(!log.messages.contains { if case .awaitingApproval = $0 { return true } else { return false } },
                "an instantly-approved client must not be told it's awaiting approval")
    }

    @Test func deniedDecisionSendsNotApprovedAndCloses() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())
        server.onApprovalRequest = { _, _, _, decide in decide(.denied) }

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)

        #expect(await waitUntil { log.contains(.goodbye(reason: CompanionGoodbyeReason.notApproved)) },
                "the denied client never learned why it was refused")
        #expect(await waitUntil { log.closed }, "the denied client's connection was never closed")
        #expect(!log.messages.contains { if case .welcome = $0 { return true } else { return false } },
                "a denied client must never be welcomed")
    }

    /// The full unknown-phone arc: hold (awaitingApproval frame, connection
    /// alive well past the PRE-HELLO deadline — that guards un-helloed
    /// connections only) → late `.approved` → welcome.
    @Test func unknownClientIsHeldPastTheHandshakeDeadlineThenPromotedOnApproval() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let clock = ManualDelayClock()
        let server = makeServer(clock: clock)
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let decider = LockedBox<(@Sendable (CompanionServer.ApprovalDecision) -> Void)?>(nil)
        server.onApprovalRequest = { _, _, _, decide in
            decide(.pending)
            decider.value = decide
        }

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)

        #expect(await waitUntil { log.contains(.awaitingApproval(screenLocked: false)) },
                "the unknown client was never told it's awaiting approval")
        // Outlive the pre-hello deadline several times over while the
        // human decides, staying inside the approval deadline. A connection
        // the pre-hello deadline closed could not carry the welcome below.
        clock.advance(by: CompanionServer.preHelloTimeout * 3)

        let decide = decider.value
        try #require(decide != nil, "the gate never asked the app layer")
        decide?(.approved)
        #expect(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                "the late-approved client was never welcomed")
        #expect(!log.closed, "the awaiting client was killed by the pre-hello deadline")
    }

    @Test func awaitingApprovalTimesOutWithARetryableReason() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let clock = ManualDelayClock()
        let server = makeServer(clock: clock)
        defer { server.stop() }
        server.broadcast(makeSnapshot())
        server.onApprovalRequest = { _, _, _, decide in decide(.pending) } // never answered

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        try #require(await waitUntil { log.messages.contains { if case .awaitingApproval = $0 { return true } else { return false } } },
                     "the client was never held for approval")
        clock.advance(by: CompanionServer.approvalTimeout)

        #expect(await waitUntil { log.contains(.goodbye(reason: CompanionGoodbyeReason.approvalTimedOut)) },
                "the unanswered client never got the timeout goodbye")
        #expect(await waitUntil { log.closed }, "the timed-out client's connection was never closed")

        // A verdict arriving AFTER the timeout must be a no-op, not a crash
        // or a ghost promotion.
        #expect(server.test_awaitingCount() == 0)
    }

    @Test func droppedAwaitingConnectionReportsAbandonment() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())
        server.onApprovalRequest = { _, _, _, decide in decide(.pending) }
        let abandoned = LockedBox<[String]>([])
        server.onApprovalAbandoned = { clientID in abandoned.withLock { $0.append(clientID) } }

        let (client, log) = try await connectClient(via: hub, to: server)
        try await sendAuthenticatedHello(over: client, log: log)

        #expect(await waitUntil { server.test_awaitingCount() == 1 },
                "the client never reached the awaiting pool")
        client.cancel()

        #expect(await waitUntil { abandoned.value == [Self.testClientID] },
                "the dropped connection never reported abandonment")
        #expect(await waitUntil { server.test_awaitingCount() == 0 },
                "the dropped connection's awaiting entry was never removed")
    }

    @Test func approvalDeadlineReportsAbandonment() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let clock = ManualDelayClock()
        let server = makeServer(clock: clock)
        defer { server.stop() }
        server.broadcast(makeSnapshot())
        server.onApprovalRequest = { _, _, _, decide in decide(.pending) } // never answered
        let abandoned = LockedBox<[String]>([])
        server.onApprovalAbandoned = { clientID in abandoned.withLock { $0.append(clientID) } }

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        try #require(await waitUntil { log.messages.contains { if case .awaitingApproval = $0 { return true } else { return false } } },
                     "the client was never held for approval")
        clock.advance(by: CompanionServer.approvalTimeout)

        #expect(await waitUntil { abandoned.value == [Self.testClientID] },
                "the approval-deadline reap never reported abandonment")
    }

    @Test func abandonmentWaitsForTheLastConnectionOfThatPhone() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())
        server.onApprovalRequest = { _, _, _, decide in decide(.pending) }
        let abandoned = LockedBox<[String]>([])
        server.onApprovalAbandoned = { clientID in abandoned.withLock { $0.append(clientID) } }

        let (clientA, logA) = try await connectClient(via: hub, to: server)
        try await sendAuthenticatedHello(over: clientA, log: logA)
        let (clientB, logB) = try await connectClient(via: hub, to: server)
        try await sendAuthenticatedHello(over: clientB, log: logB)

        #expect(await waitUntil { server.test_awaitingCount() == 2 },
                "both connections never reached the awaiting pool")
        clientA.cancel()

        #expect(await waitUntil { server.test_awaitingCount() == 1 },
                "the first cancelled connection was never removed")
        #expect(abandoned.value.isEmpty,
                "abandonment fired while a sibling connection for the same phone is still awaiting")

        clientB.cancel()

        #expect(await waitUntil { abandoned.value == [Self.testClientID] },
                "abandonment never fired once the last awaiting connection for the phone died")
    }

    /// Turns red if `stopLocked` drops awaiting-approval connections without calling `noteApprovalAbandoned`, or reports the same phone once per connection.
    @Test func stopReportsAbandonmentOncePerAwaitingPhone() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())
        server.onApprovalRequest = { _, _, _, decide in decide(.pending) }
        let abandoned = LockedBox<[String]>([])
        server.onApprovalAbandoned = { clientID in abandoned.withLock { $0.append(clientID) } }
        let secondKey = try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x22, count: 32))
        let secondID = CompanionPairing.clientID(forPublicKey: secondKey.publicKey.rawRepresentation)

        let (clientA, logA) = try await connectClient(via: hub, to: server)
        defer { clientA.cancel() }
        try await sendAuthenticatedHello(over: clientA, log: logA)
        let (clientB, logB) = try await connectClient(via: hub, to: server)
        defer { clientB.cancel() }
        try await sendAuthenticatedHello(over: clientB, log: logB)
        let (clientC, logC) = try await connectClient(via: hub, to: server)
        defer { clientC.cancel() }
        try await sendAuthenticatedHello(over: clientC, log: logC, key: secondKey)

        try #require(await waitUntil { server.test_awaitingCount() == 3 },
                     "the three connections never reached the awaiting pool")
        server.stop(reason: CompanionGoodbyeReason.disabled)

        #expect(server.test_awaitingCount() == 0)
        #expect(abandoned.value.sorted() == [Self.testClientID, secondID].sorted(),
                "stop must report each awaiting phone exactly once")
    }

    /// Turns red if the server stops checking `clientKey`'s length before
    /// trusting it: 63 bytes can be no raw P-256 point, so the refusal is
    /// `invalidClientKey` whatever CryptoKit would make of the bytes.
    @Test func helloWithAMalformedKeyIsRefusedWithInvalidClientKey() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        _ = try await challengeNonce(in: log)
        sendText(try CompanionEnvelope(message: .hello(
            clientKey: Data(count: 63).base64EncodedString(),
            clientName: "phone",
            protoVersion: CompanionProto.version,
            signature: Data(count: 64).base64EncodedString())).encoded(), over: client)

        #expect(await waitUntil { log.contains(.goodbye(reason: CompanionGoodbyeReason.invalidClientKey)) },
                "the malformed key was never refused")
        #expect(await waitUntil { log.closed }, "the refused client's connection was never closed")
        #expect(!log.messages.contains { if case .welcome = $0 { return true } else { return false } })
    }

    /// Turns red if a 64-byte key that is no point on the curve ever gets a
    /// welcome. On macOS CryptoKit imports the all-zero bytes without throwing,
    /// so the refusal can come from the signature check instead of the key
    /// check; either refusal is correct, a welcome never is.
    @Test func helloWithAnAllZeroKeyIsRefusedAndNeverWelcomed() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        _ = try await challengeNonce(in: log)
        sendText(try CompanionEnvelope(message: .hello(
            clientKey: Data(count: 64).base64EncodedString(),
            clientName: "phone",
            protoVersion: CompanionProto.version,
            signature: Data(count: 64).base64EncodedString())).encoded(), over: client)

        #expect(await waitUntil {
            log.contains(.goodbye(reason: CompanionGoodbyeReason.invalidClientKey))
                || log.contains(.goodbye(reason: CompanionGoodbyeReason.authenticationFailed))
        }, "the all-zero key was never refused")
        #expect(await waitUntil { log.closed }, "the refused client's connection was never closed")
        #expect(!log.messages.contains { if case .welcome = $0 { return true } else { return false } })
    }

    /// Turns red if the signed message stops binding this Mac's certificate
    /// fingerprint, so a signature made for another Mac would verify here.
    @Test func helloSignedOverTheWrongFingerprintIsRefusedWithAuthenticationFailed() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log,
                                         fingerprint: Data(repeating: 0xCD, count: 32))

        #expect(await waitUntil { log.contains(.goodbye(reason: CompanionGoodbyeReason.authenticationFailed)) },
                "a signature over another certificate was accepted")
        #expect(await waitUntil { log.closed }, "the refused client's connection was never closed")
        #expect(!log.messages.contains { if case .welcome = $0 { return true } else { return false } })
    }

    /// Turns red if the server checks the signature against anything but the
    /// key the hello presents — a phone could then claim an approved phone's
    /// key without holding it.
    @Test func helloSignedWithAnotherKeyIsRefused() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        let nonce = try await challengeNonce(in: log)
        let impostor = P256.Signing.PrivateKey()
        let signature = try impostor.signature(for: CompanionPairing.authenticationMessage(
            serverNonce: nonce, serverCertificateSHA256: Self.testFingerprint))
        sendText(try CompanionEnvelope(message: .hello(
            clientKey: Self.testKey.publicKey.rawRepresentation.base64EncodedString(),
            clientName: "phone",
            protoVersion: CompanionProto.version,
            signature: signature.rawRepresentation.base64EncodedString())).encoded(), over: client)

        #expect(await waitUntil { log.contains(.goodbye(reason: CompanionGoodbyeReason.authenticationFailed)) },
                "a hello signed by a different key was accepted")
        #expect(!log.messages.contains { if case .welcome = $0 { return true } else { return false } })
    }

    /// Turns red if the approval gate is handed anything other than the hash
    /// of the verified key as the phone's id, or a pairing code computed over
    /// anything other than this Mac's fingerprint and that key.
    @Test func aValidHelloYieldsTheKeyHashAsClientIDAndAPairingCode() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let asked = LockedBox<(id: String, code: String)?>(nil)
        server.onApprovalRequest = { clientID, _, pairingCode, decide in
            asked.value = (clientID, pairingCode)
            decide(.approved)
        }

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)

        let request = try #require(await waitUntil { asked.value != nil } ? asked.value : nil,
                                   "the gate was never asked")
        let publicKey = Self.testKey.publicKey.rawRepresentation
        #expect(request.id == CompanionPairing.clientID(forPublicKey: publicKey))
        #expect(request.code == CompanionPairing.pairingCode(serverCertificateSHA256: Self.testFingerprint,
                                                            clientPublicKey: publicKey))
        #expect(request.code.count == 6 && request.code.allSatisfy(\.isNumber))
    }

    /// Turns red if `.paused` stops reaching the phone as the
    /// `pairingPaused` goodbye carrying the seconds left, which is what the
    /// phone turns into "Try again after …".
    @Test func pausedDecisionSendsPairingPausedWithTheSecondsLeft() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())
        server.onApprovalRequest = { _, _, _, decide in decide(.paused(seconds: 540)) }

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)

        #expect(await waitUntil {
            log.contains(.goodbye(reason: CompanionGoodbyeReason.pairingPaused, retryAfterSeconds: 540))
        }, "the paused phone never learned how long to wait")
        #expect(await waitUntil { log.closed }, "the refused client's connection was never closed")
        #expect(!log.messages.contains { if case .welcome = $0 { return true } else { return false } })
    }

    /// Turns red if a held phone is not told the screen is locked when it
    /// already was at hello, is not told again when the lock changes, or if
    /// a phone the gate let straight in is ever told it is waiting.
    @Test func lockChangesReachEveryPhoneWaitingOnThePrompt() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())
        server.setScreenLocked(true)
        let held = CompanionPairing.clientID(forPublicKey: Self.testKey.publicKey.rawRepresentation)
        server.onApprovalRequest = { clientID, _, _, decide in decide(clientID == held ? .pending : .approved) }

        let (waiting, waitingLog) = try await connectClient(via: hub, to: server)
        defer { waiting.cancel() }
        try await sendAuthenticatedHello(over: waiting, log: waitingLog)
        let (admitted, admittedLog) = try await connectClient(via: hub, to: server)
        defer { admitted.cancel() }
        try await sendAuthenticatedHello(over: admitted, log: admittedLog, key: P256.Signing.PrivateKey())

        #expect(await waitUntil { waitingLog.contains(.awaitingApproval(screenLocked: true)) },
                "locked at hello: the phone must ask its user to unlock the Mac")
        try #require(await waitUntil {
            admittedLog.messages.contains { if case .welcome = $0 { return true } else { return false } }
        })
        server.setScreenLocked(true)
        server.setScreenLocked(false)
        #expect(await waitUntil { waitingLog.contains(.awaitingApproval(screenLocked: false)) },
                "unlocking never reached the waiting phone")
        let waits = waitingLog.messages.filter { if case .awaitingApproval = $0 { return true } else { return false } }
        #expect(waits == [.awaitingApproval(screenLocked: true), .awaitingApproval(screenLocked: false)],
                "a repeat of the current lock state sends nothing")
        #expect(!admittedLog.messages.contains { if case .awaitingApproval = $0 { return true } else { return false } })
    }

    /// Turns red if `send` stops counting a frame's bytes against the
    /// backlog cap before handing it to the stack: a phone that stops reading
    /// would then pile snapshots into this process's memory without bound.
    @Test func aClientWhoseUnsentBytesPassTheCapIsDropped() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        // Room for the challenge and the small welcome, not for one of the
        // two large snapshots below.
        server.test_maxSendBacklogBytesOverride = 16_384
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        try #require(await waitUntil { log.messages.contains { if case .welcome = $0 { return true } else { return false } } },
                     "the client was never welcomed")

        let first = makeSnapshot(volume: 20, serverName: String(repeating: "a", count: 40_000))
        let second = makeSnapshot(volume: 30, serverName: String(repeating: "b", count: 40_000))
        server.broadcast(first)
        server.broadcast(second)

        #expect(await waitUntil { log.closed }, "the client over the backlog cap was never dropped")
        #expect(!log.contains(.state(snapshot: first)) && !log.contains(.state(snapshot: second)),
                "a frame past the cap was sent anyway")
        #expect(await waitUntil { server.test_clientNames().isEmpty })
    }

    @Test func awaitingPoolIsBounded() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeServer()
        server.test_awaitingCapOverride = 1 // real cap is 8
        defer { server.stop() }
        server.broadcast(makeSnapshot())
        server.onApprovalRequest = { _, _, _, decide in decide(.pending) } // hold everyone

        let (held, heldLog) = try await connectClient(via: hub, to: server)
        defer { held.cancel() }
        try await sendAuthenticatedHello(over: held, log: heldLog, key: P256.Signing.PrivateKey())
        try #require(await waitUntil { heldLog.contains(.awaitingApproval(screenLocked: false)) },
                     "the first client was never held")

        let (overflow, overflowLog) = try await connectClient(via: hub, to: server)
        defer { overflow.cancel() }
        try await sendAuthenticatedHello(over: overflow, log: overflowLog, key: P256.Signing.PrivateKey())
        #expect(await waitUntil { overflowLog.contains(.goodbye(reason: CompanionGoodbyeReason.serverFull)) },
                "the over-cap awaiting client was never refused")
        #expect(!heldLog.closed, "the held client must survive the overflow refusal")
    }

    @Test func dropClientClosesTheLiveClientWithThatPhoneIdentity() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let disconnected = LockedBox<[UUID]>([])
        server.onClientDisconnected = { id in disconnected.withLock { $0.append(id) } }

        let revokedKey = P256.Signing.PrivateKey()
        let (revoked, revokedLog) = try await connectClient(via: hub, to: server)
        defer { revoked.cancel() }
        try await sendAuthenticatedHello(over: revoked, log: revokedLog, key: revokedKey, name: "revoked")
        let (kept, keptLog) = try await connectClient(via: hub, to: server)
        defer { kept.cancel() }
        try await sendAuthenticatedHello(over: kept, log: keptLog, key: P256.Signing.PrivateKey(), name: "kept")
        try #require(await waitUntil { Set(server.test_clientNames()) == ["revoked", "kept"] },
                     "both clients must be promoted first")

        server.dropClient(clientID: CompanionPairing.clientID(forPublicKey: revokedKey.publicKey.rawRepresentation))

        // Turns red if dropClient goes back to a bare cancel: the phone then never hears "removed" and redials forever.
        #expect(await waitUntil { revokedLog.contains(.goodbye(reason: "removed")) },
                "the removed phone was never told it was removed")
        #expect(!keptLog.contains(.goodbye(reason: "removed")))
        #expect(await waitUntil { revokedLog.closed }, "revoking never dropped the live client")
        #expect(await waitUntil { !disconnected.value.isEmpty },
                "the revoked drop must fire the normal disconnect signal (orphaned-drag cleanup)")
        #expect(!keptLog.closed, "an unrelated client must survive another phone's revocation")
        #expect(await waitUntil { server.test_clientNames() == ["kept"] })

        // Turns red if stop re-greets a client dropClient already said goodbye to.
        let goodbyesBefore = revokedLog.messages.count
        server.stop(reason: CompanionGoodbyeReason.disabled)
        #expect(await waitUntil { keptLog.contains(.goodbye(reason: CompanionGoodbyeReason.disabled)) })
        #expect(revokedLog.messages.count == goodbyesBefore, "stop sent a second goodbye to the removed client")
    }

    // MARK: - App icon pages

    /// Icons are addressed, not broadcast: only the asking client should ever
    /// receive a page, because pages answer that client's own request and a
    /// broadcast would push megabytes at phones that already hold the icons.
    @Test func sendAppIconsReachesOnlyTheAddressedClient() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        // A cached snapshot is what lets promotion send `welcome` — and
        // `sendAppIcons` guards on `isWelcomed`, which is exactly right: a
        // phone can only ask for icons off a snapshot it has received.
        server.broadcast(makeSnapshot())

        // The addressee's server-side UUID is only observable through
        // `onCommand`, so the asker sends one command to introduce itself.
        let askerID = LockedBox<UUID?>(nil)
        server.onCommand = { _, _, clientID, reply in
            askerID.value = clientID
            reply(.init(applied: true))
        }

        let (asker, askerLog) = try await connectClient(via: hub, to: server)
        defer { asker.cancel() }
        try await sendAuthenticatedHello(over: asker, log: askerLog, key: P256.Signing.PrivateKey(), name: "asker")
        let (bystander, bystanderLog) = try await connectClient(via: hub, to: server)
        defer { bystander.cancel() }
        try await sendAuthenticatedHello(over: bystander, log: bystanderLog, key: P256.Signing.PrivateKey(), name: "bystander")
        try #require(await waitUntil { Set(server.test_clientNames()) == ["asker", "bystander"] },
                     "both clients must be promoted first")

        sendText(try CompanionEnvelope(message: .command(
            requestID: "req-icons",
            command: .requestAppIcons(bundleIDs: ["com.example.app"]))).encoded(), over: asker)
        let clientID = try #require(await waitUntil { askerID.value != nil } ? askerID.value : nil,
                                    "the asker's command never surfaced its clientID")

        let icons = [AppIconPayload(bundleID: "com.example.app", png: Data([0x89, 0x50, 0x4E, 0x47]))]
        server.sendAppIcons(icons, page: 0, pageCount: 1, to: clientID)

        #expect(await waitUntil { askerLog.contains(.appIcons(page: 0, pageCount: 1, icons: icons)) },
                "the addressed client never received its icon page")
        #expect(!bystanderLog.messages.contains { if case .appIcons = $0 { return true } else { return false } },
                "an icon page must never reach a client that didn't ask")
    }

    @Test func sendAppIconsToAnUnknownClientIsASilentNoOp() async throws {
        let hub = try await makeHub()
        defer { hub.cancel() }
        let server = makeAutoApprovingServer()
        defer { server.stop() }
        server.broadcast(makeSnapshot())

        let (client, log) = try await connectClient(via: hub, to: server)
        defer { client.cancel() }
        try await sendAuthenticatedHello(over: client, log: log)
        try #require(await waitUntil { server.test_clientNames() == ["phone"] })

        server.sendAppIcons([AppIconPayload(bundleID: "com.example.app", png: nil)],
                            page: 0, pageCount: 1, to: UUID())

        // A later broadcast on the same socket is the barrier: the server
        // queue runs the icon send first, so a stray page would arrive
        // before this state frame.
        let later = makeSnapshot(volume: 60)
        server.broadcast(later)
        try #require(await waitUntil { log.contains(.state(snapshot: later)) },
                     "the client never received the later broadcast")
        #expect(!log.messages.contains { if case .appIcons = $0 { return true } else { return false } },
                "a page addressed to an unknown client must not leak to anyone else")
        #expect(!log.closed, "a bad clientID must not disturb live connections")
        #expect(server.test_clientNames() == ["phone"])
    }
}
