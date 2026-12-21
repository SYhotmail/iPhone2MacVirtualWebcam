import Foundation
import Network
import Synchronization
import Testing
@testable import Transport

@Suite("FrameStreamClient Tests")
struct FrameStreamClientTests {
    private static let pairHello = PairingHello.pair(
        token: Data(repeating: 9, count: 16),
        clientID: UUID(),
        secret: Data(repeating: 3, count: 32),
        deviceName: "Test iPhone"
    )
    private static let destination = FrameStreamClient.Destination.host(
        "192.168.1.10", port: 9999,
        pinnedFingerprint: Data(repeating: 0xAB, count: 32),
        hello: pairHello
    )!

    @Test
    func connectTransitionsToFailedWhenConnectionWaits() async {
        let mockConnection = MockTransportConnection()
        let manager = FrameStreamClient(connectionFactory: { _ in mockConnection })
        let recorder = StatusRecorder()
        await manager.setStatusChangedHandler { status in
            Task { await recorder.append(status) }
        }

        await manager.connect(to: Self.destination)
        mockConnection.simulateState(.waiting(.posix(.ECONNREFUSED)))

        #expect(await recorder.waitForCount(2) == [.connecting, .failed])
    }

    @Test
    func sendsHelloFirstAndConnectsAfterAcceptedReply() async throws {
        let mockConnection = MockTransportConnection(replies: [.accepted])
        let manager = FrameStreamClient(connectionFactory: { _ in mockConnection })
        let recorder = StatusRecorder()
        await manager.setStatusChangedHandler { status in
            Task { await recorder.append(status) }
        }

        await manager.connect(to: Self.destination)
        mockConnection.simulateState(.ready)
        #expect(await recorder.waitForCount(2) == [.connecting, .connected])

        let offer = ControlMessage.offer(sdp: "v=0 offer")
        await manager.send(offer)

        let sent = mockConnection.sentPayloads
        #expect(try JSONDecoder().decode(PairingHello.self, from: sent[0].dropFirst(4)) == Self.pairHello)
        #expect(sent.count == 2)
        #expect(try ControlMessage.decode(sent[1].dropFirst(4)) == offer)
    }

    @Test
    func dropsMessagesBeforeHandshakeCompletes() async {
        let mockConnection = MockTransportConnection()
        let manager = FrameStreamClient(connectionFactory: { _ in mockConnection })

        await manager.connect(to: Self.destination)
        await manager.send(.offer(sdp: "v=0"))

        #expect(mockConnection.sentPayloads.isEmpty)
    }

    @Test
    func rejectedReplyIsStickyAndCancelsConnection() async {
        let mockConnection = MockTransportConnection(replies: [.rejected("unknown client")])
        let manager = FrameStreamClient(connectionFactory: { _ in mockConnection })
        let recorder = StatusRecorder()
        await manager.setStatusChangedHandler { status in
            Task { await recorder.append(status) }
        }

        await manager.connect(to: Self.destination)
        mockConnection.simulateState(.ready)
        #expect(await recorder.waitForCount(2) == [.connecting, .rejected(reason: "unknown client")])

        mockConnection.simulateState(.failed(.posix(.ECONNRESET)))
        try? await Task.sleep(for: .milliseconds(20))

        #expect(await recorder.values() == [.connecting, .rejected(reason: "unknown client")])
        #expect(mockConnection.cancelCallCount == 1)
    }

    @Test
    func reconnectAfterPairingUsesHelloInsteadOfSpentToken() async {
        let factoryRecorder = ConnectionFactoryRecorder()
        let manager = FrameStreamClient(connectionFactory: { destination in
            let connection = MockTransportConnection(replies: [.accepted])
            factoryRecorder.append(connection, destination: destination)
            return connection
        })
        let recorder = StatusRecorder()
        await manager.setStatusChangedHandler { status in
            Task { await recorder.append(status) }
        }

        await manager.connect(to: Self.destination)
        factoryRecorder.snapshot()[0].connection.simulateState(.ready)
        _ = await recorder.waitForCount(2)
        #expect(await manager.reconnect())

        let created = factoryRecorder.snapshot()
        #expect(created.count == 2)
        #expect(created[0].connection.cancelCallCount == 1)
        #expect(created[0].destination.hello.kind == .pair)
        #expect(created[1].destination.hello == .hello(clientID: Self.pairHello.clientID, secret: Self.pairHello.secret))
        #expect(created[1].destination.endpoint == Self.destination.endpoint)
    }

    @Test
    func receiverMessagesReachHandlerButPingsDoNot() async throws {
        let answer = ControlMessage.answer(sdp: "v=0 answer")
        let stream = FramePacket.packetized(try ControlMessage.ping.encoded()) + FramePacket.packetized(try answer.encoded())
        let mockConnection = MockTransportConnection(replies: [.accepted], trailingStreamData: stream)
        let manager = FrameStreamClient(connectionFactory: { _ in mockConnection })
        let messages = MessageCollector()
        await manager.setControlMessageHandler { messages.append($0) }

        await manager.connect(to: Self.destination)
        mockConnection.simulateState(.ready)

        let deadline = ContinuousClock.now + .seconds(1)
        while messages.snapshot().isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(messages.snapshot() == [answer])
    }

    @Test
    func pingsWhileConnectedAndStopsAfterDisconnect() async throws {
        let mockConnection = MockTransportConnection(replies: [.accepted])
        let manager = FrameStreamClient(connectionFactory: { _ in mockConnection })

        await manager.connect(to: Self.destination)
        mockConnection.simulateState(.ready)

        let deadline = ContinuousClock.now + .seconds(3)
        let isPing = { (packet: Data) in (try? ControlMessage.decode(packet.dropFirst(4))) == .ping }
        while !mockConnection.sentPayloads.contains(where: isPing), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(mockConnection.sentPayloads.contains(where: isPing))

        await manager.disconnect()
        let countAfterDisconnect = mockConnection.sentPayloads.count
        try await Task.sleep(for: FrameStreamClient.keepaliveInterval * 1.5)
        #expect(mockConnection.sentPayloads.count == countAfterDisconnect)
    }

    @Test
    func serviceDestinationTargetsBonjourType() {
        let destination = FrameStreamClient.Destination.service(
            named: "Studio Mac",
            pinnedFingerprint: Data(),
            hello: Self.pairHello
        )
        #expect(destination.endpoint == .service(name: "Studio Mac", type: "_cam2mac._udp", domain: "local.", interface: nil))
    }
}

private actor StatusRecorder {
    private var statuses = [FrameStreamClient.Status]()

    func append(_ status: FrameStreamClient.Status) {
        statuses.append(status)
    }

    func values() -> [FrameStreamClient.Status] {
        statuses
    }

    func waitForCount(_ expectedCount: Int, timeoutNanoseconds: UInt64 = 1_000_000_000) async -> [FrameStreamClient.Status] {
        let deadline = ContinuousClock.now + .nanoseconds(Int(timeoutNanoseconds))
        while statuses.count < expectedCount, ContinuousClock.now < deadline {
            await Task.yield()
        }
        return statuses
    }
}

private final class ConnectionFactoryRecorder: Sendable {
    struct Entry: Sendable {
        let connection: MockTransportConnection
        let destination: FrameStreamClient.Destination
    }

    private let entries = Mutex([Entry]())

    func append(_ connection: MockTransportConnection, destination: FrameStreamClient.Destination) {
        entries.withLock { $0.append(.init(connection: connection, destination: destination)) }
    }

    func snapshot() -> [Entry] {
        entries.withLock { $0 }
    }
}

private final class MockTransportConnection: Sendable, TransportConnection {
    private struct Mock {
        var state: TransportConnectionState = .setup
        var stateUpdateHandler: (@Sendable (TransportConnectionState) -> Void)?
        var pathUpdateHandler: (@Sendable (NWPath) -> Void)?
        var viabilityUpdateHandler: (@Sendable (Bool) -> Void)?
        var betterPathUpdateHandler: (@Sendable (Bool) -> Void)?
        var startedQueues = [DispatchQueue]()
        var cancelCallCount = 0
        var sentPayloads = [Data]()
        var pendingReceive: Data
    }

    private let mock: Mutex<Mock>

    var state: TransportConnectionState {
        get { mock.withLock { $0.state } }
        set { mock.withLock { $0.state = newValue } }
    }
    var stateUpdateHandler: (@Sendable (TransportConnectionState) -> Void)? {
        get { mock.withLock { $0.stateUpdateHandler } }
        set { mock.withLock { $0.stateUpdateHandler = newValue } }
    }
    var pathUpdateHandler: (@Sendable (NWPath) -> Void)? {
        get { mock.withLock { $0.pathUpdateHandler } }
        set { mock.withLock { $0.pathUpdateHandler = newValue } }
    }
    var viabilityUpdateHandler: (@Sendable (Bool) -> Void)? {
        get { mock.withLock { $0.viabilityUpdateHandler } }
        set { mock.withLock { $0.viabilityUpdateHandler = newValue } }
    }
    var betterPathUpdateHandler: (@Sendable (Bool) -> Void)? {
        get { mock.withLock { $0.betterPathUpdateHandler } }
        set { mock.withLock { $0.betterPathUpdateHandler = newValue } }
    }

    var startedQueues: [DispatchQueue] { mock.withLock { $0.startedQueues } }
    var cancelCallCount: Int { mock.withLock { $0.cancelCallCount } }
    var sentPayloads: [Data] { mock.withLock { $0.sentPayloads } }

    init(replies: [PairingReply] = [], trailingStreamData: Data = Data()) {
        var pendingReceive = replies.reduce(into: Data()) { buffer, reply in
            buffer.append(FramePacket.packetized(try! JSONEncoder().encode(reply)))
        }
        pendingReceive.append(trailingStreamData)
        mock = Mutex(Mock(pendingReceive: pendingReceive))
    }

    func start(queue: DispatchQueue) {
        mock.withLock { $0.startedQueues.append(queue) }
    }

    func cancel() {
        mock.withLock { $0.cancelCallCount += 1 }
    }

    func forceCancel() {}

    func send(content: Data?) async throws {
        if let content {
            mock.withLock { $0.sentPayloads.append(content) }
        }
    }

    func receive(minimumIncompleteLength: Int, maximumLength: Int) async throws -> TransportReceiveResult {
        let chunk: Data = mock.withLock { mock in
            let chunk = mock.pendingReceive.prefix(maximumLength)
            mock.pendingReceive = mock.pendingReceive.dropFirst(chunk.count)
            return Data(chunk)
        }
        return TransportReceiveResult(data: chunk, contentContext: nil, isComplete: chunk.isEmpty)
    }

    func simulateState(_ newState: TransportConnectionState) {
        let handler = mock.withLock { mock in
            mock.state = newState
            return mock.stateUpdateHandler
        }
        handler?(newState)
    }
}

private final class MessageCollector: Sendable {
    private let messages = Mutex([ControlMessage]())
    func append(_ message: ControlMessage) { messages.withLock { $0.append(message) } }
    func snapshot() -> [ControlMessage] { messages.withLock { $0 } }
}
