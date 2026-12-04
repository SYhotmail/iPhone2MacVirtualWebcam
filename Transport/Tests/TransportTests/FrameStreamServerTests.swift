import Foundation
import Network
import Testing
@testable import Transport

@Suite("FrameStreamServer Tests")
struct FrameStreamServerTests {
    @Test
    func startPropagatesListenerCreationFailures() async {
        struct ListenerCreationError: Error {}

        let server = FrameStreamServer(listenerFactory: { _ in
            throw ListenerCreationError()
        })

        do {
            try await server.start(on: 0)
            Issue.record("Expected listener creation to fail.")
        } catch is ListenerCreationError {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test
    func deliversControlMessageAfterAcceptedHello() async throws {
        let listener = MockTransportListener()
        let connection = MockTransportConnection(receiveResults: helloResults() + controlResults(offer))
        let server = await makeAcceptingServer(listener)

        let messages = MessageCollector()
        await server.setControlMessageHandler { messages.append($0) }

        try await server.start(on: 9999)
        listener.simulateNewConnection(connection)
        await waitForCondition { connection.startedQueues.count == 1 }
        connection.simulateState(.ready)
        await waitForCondition { messages.snapshot().count == 1 }

        #expect(messages.snapshot() == [offer])
        #expect(decodedReplies(connection) == [.accepted])
    }

    @Test
    func requestsEntireMessagePayloadInSingleReceive() async throws {
        let listener = MockTransportListener()
        let connection = MockTransportConnection(receiveResults: helloResults() + controlResults(offer))
        let server = await makeAcceptingServer(listener)
        let payloadSize = try offer.encoded().count

        try await server.start(on: 9999)
        listener.simulateNewConnection(connection)
        await waitForCondition { connection.startedQueues.count == 1 }
        connection.simulateState(.ready)
        await waitForCondition { connection.receiveRequests.count >= 4 }

        #expect(connection.receiveRequests[2] == .init(minimumIncompleteLength: 1, maximumLength: 4))
        #expect(connection.receiveRequests[3] == .init(minimumIncompleteLength: 1, maximumLength: payloadSize))
    }

    @Test
    func keepalivesAndUnknownMessagesAreNotDelivered() async throws {
        let listener = MockTransportListener()
        let unknown = FramePacket.packetized(Data(#"{"type":"future"}"#.utf8))
        let connection = MockTransportConnection(
            receiveResults: helloResults() + controlResults(.ping) + [.success(unknown.prefix(4)), .success(unknown.dropFirst(4))]
                + controlResults(offer),
            endsWhenEmpty: false
        )
        let server = await makeAcceptingServer(listener)
        let messages = MessageCollector()
        await server.setControlMessageHandler { messages.append($0) }

        try await server.start(on: 9999)
        listener.simulateNewConnection(connection)
        await waitForCondition { connection.startedQueues.count == 1 }
        connection.simulateState(.ready)
        await waitForCondition { messages.snapshot().count == 1 }

        #expect(messages.snapshot() == [offer])
        #expect(connection.cancelCallCount == 0)
    }

    @Test
    func sendsControlMessagesOnlyToAuthenticatedSender() async throws {
        let listener = MockTransportListener()
        let connection = MockTransportConnection(receiveResults: helloResults(), endsWhenEmpty: false)
        let server = await makeAcceptingServer(listener)
        let answer = ControlMessage.answer(sdp: "v=0 answer")

        try await server.start(on: 9999)
        listener.simulateNewConnection(connection)
        await waitForCondition { connection.startedQueues.count == 1 }
        await server.send(answer)
        #expect(connection.sentPayloads.isEmpty)

        connection.simulateState(.ready)
        // The sender counts as authenticated once the accepted reply was written.
        let deadline = ContinuousClock.now + .seconds(1)
        while connection.sentPayloads.count < 2, ContinuousClock.now < deadline {
            await server.send(answer)
            await Task.yield()
        }

        #expect(decodedReplies(connection) == [.accepted])
        #expect(try ControlMessage.decode(#require(connection.sentPayloads.last).dropFirst(4)) == answer)
    }

    @Test
    func cancelConnectionsForceCancelsActiveConnections() async throws {
        let listener = MockTransportListener()
        let connection = MockTransportConnection(receiveResults: [])
        let server = FrameStreamServer(listenerFactory: { _ in listener })

        let recorder = StreamUnavailableRecorder()
        await server.setStreamUnavailableHandler {
            Task {
                await recorder.increment()
            }
        }

        try await server.start(on: 9999)
        listener.simulateNewConnection(connection)
        await waitForCondition { connection.startedQueues.count == 1 }
        await server.disconnectClients(forcefully: true)

        #expect(connection.forceCancelCallCount == 1)
        #expect(await recorder.waitForCount(1) == 1)
        #expect(server.state.connectionState.value == .cancelled)
    }

    @Test
    func rejectsSecondConnectionWhileFirstClientIsStillStreaming() async throws {
        let listener = MockTransportListener()
        let firstConnection = MockTransportConnection(receiveResults: helloResults(), endsWhenEmpty: false)
        let secondConnection = MockTransportConnection(receiveResults: [])
        let server = await makeAcceptingServer(listener)

        try await server.start(on: 9999)
        listener.simulateNewConnection(firstConnection)
        await waitForCondition { firstConnection.startedQueues.count == 1 }
        firstConnection.simulateState(.ready)
        await waitForCondition { decodedReplies(firstConnection) == [.accepted] }
        await server.markStreaming()

        listener.simulateNewConnection(secondConnection)
        await waitForCondition { secondConnection.forceCancelCallCount == 1 }

        #expect(firstConnection.forceCancelCallCount == 0)
        #expect(firstConnection.cancelCallCount == 0)
        #expect(secondConnection.startedQueues.isEmpty)
        #expect(secondConnection.forceCancelCallCount == 1)
    }

    @Test
    func replacesSecondConnectionWhenFirstClientNeverReachedReady() async throws {
        let listener = MockTransportListener()
        let firstConnection = MockTransportConnection(receiveResults: [])
        let secondConnection = MockTransportConnection(receiveResults: [])
        let server = FrameStreamServer(listenerFactory: { _ in listener })

        try await server.start(on: 9999)
        listener.simulateNewConnection(firstConnection)
        await waitForCondition { firstConnection.startedQueues.count == 1 }

        listener.simulateNewConnection(secondConnection)
        await waitForCondition { firstConnection.cancelCallCount == 1 }
        await waitForCondition { secondConnection.startedQueues.count == 1 }

        #expect(firstConnection.cancelCallCount == 1)
        #expect(firstConnection.forceCancelCallCount == 0)
        #expect(secondConnection.forceCancelCallCount == 0)
        #expect(secondConnection.startedQueues.count == 1)
    }

    @Test
    func readsHelloSplitAcrossManyReceives() async throws {
        let listener = MockTransportListener()
        let packet = FramePacket.packetized(try JSONEncoder().encode(validHello))
        var results = packet.map { Result<Data, Error>.success(Data([$0])) }
        results += controlResults(offer)
        let connection = MockTransportConnection(receiveResults: results)
        let server = await makeAcceptingServer(listener)
        let messages = MessageCollector()
        await server.setControlMessageHandler { messages.append($0) }

        try await server.start(on: 9999)
        listener.simulateNewConnection(connection)
        await waitForCondition { connection.startedQueues.count == 1 }
        connection.simulateState(.ready)
        await waitForCondition { messages.snapshot().count == 1 }

        #expect(messages.snapshot() == [offer])
    }

    @Test
    func rejectedHelloGetsReplyAndNoMessagesAreDelivered() async throws {
        let listener = MockTransportListener()
        let badHello = PairingHello.hello(clientID: UUID(), secret: Data(repeating: 1, count: 32))
        let connection = MockTransportConnection(receiveResults: helloResults(badHello) + controlResults(offer))
        let server = await makeAcceptingServer(listener)
        let messages = MessageCollector()
        await server.setControlMessageHandler { messages.append($0) }

        try await server.start(on: 9999)
        listener.simulateNewConnection(connection)
        await waitForCondition { connection.startedQueues.count == 1 }
        connection.simulateState(.ready)
        await waitForCondition { connection.cancelCallCount == 1 }

        #expect(decodedReplies(connection) == [.rejected("bad secret")])
        #expect(connection.cancelCallCount == 1)
        try await Task.sleep(for: .milliseconds(50))
        #expect(messages.snapshot().isEmpty)
    }

    @Test
    func rejectsEveryoneWithoutAuthorizer() async throws {
        let listener = MockTransportListener()
        let connection = MockTransportConnection(receiveResults: helloResults())
        let server = FrameStreamServer(listenerFactory: { _ in listener })

        try await server.start(on: 9999)
        listener.simulateNewConnection(connection)
        await waitForCondition { connection.startedQueues.count == 1 }
        connection.simulateState(.ready)
        await waitForCondition { connection.cancelCallCount == 1 }

        #expect(decodedReplies(connection).first?.ok == false)
    }

    @Test
    func closesConnectionSendingOversizedHello() async throws {
        let listener = MockTransportListener()
        let connection = MockTransportConnection(receiveResults: [.success(Data([0x00, 0x01, 0x00, 0x00]))])
        let server = await makeAcceptingServer(listener)

        try await server.start(on: 9999)
        listener.simulateNewConnection(connection)
        await waitForCondition { connection.startedQueues.count == 1 }
        connection.simulateState(.ready)
        await waitForCondition { connection.cancelCallCount == 1 }

        #expect(connection.cancelCallCount == 1)
        #expect(connection.sentPayloads.isEmpty)
        #expect(connection.receiveRequests.count == 1)
    }

    @Test
    func authenticatedButIdleConnectionDoesNotBlockNextClient() async throws {
        let listener = MockTransportListener()
        let firstConnection = MockTransportConnection(receiveResults: helloResults(), endsWhenEmpty: false)
        let secondConnection = MockTransportConnection(receiveResults: [])
        let server = await makeAcceptingServer(listener)

        try await server.start(on: 9999)
        listener.simulateNewConnection(firstConnection)
        await waitForCondition { firstConnection.startedQueues.count == 1 }
        firstConnection.simulateState(.ready)
        await waitForCondition { decodedReplies(firstConnection) == [.accepted] }

        listener.simulateNewConnection(secondConnection)
        await waitForCondition { secondConnection.startedQueues.count == 1 }

        #expect(firstConnection.cancelCallCount == 1)
        #expect(secondConnection.forceCancelCallCount == 0)
    }

    @Test
    func advertisesBonjourServiceWhenNamed() async throws {
        let listener = MockTransportListener()
        let server = FrameStreamServer(listenerFactory: { _ in listener })

        try await server.start(on: 9999, serviceName: "Studio Mac")
        listener.serviceNameRegisteredHandler?("Studio Mac (2)")

        #expect(listener.service?.name == "Studio Mac")
        #expect(listener.service?.type == FrameStreamService.type)
        #expect(server.state.advertisedServiceName.value == "Studio Mac (2)")
    }
}

private let validHello = PairingHello.hello(clientID: UUID(), secret: Data(repeating: 7, count: 32))

private func helloResults(_ hello: PairingHello = validHello) -> [Result<Data, Error>] {
    let packet = FramePacket.packetized(try! JSONEncoder().encode(hello))
    return [.success(packet.prefix(4)), .success(packet.dropFirst(4))]
}

private func makeAcceptingServer(_ listener: MockTransportListener) async -> FrameStreamServer {
    let server = FrameStreamServer(listenerFactory: { _ in listener })
    await server.setHelloAuthorizer { hello in
        hello.secret == validHello.secret ? .accepted : .rejected("bad secret")
    }
    return server
}

private let offer = ControlMessage.offer(sdp: "v=0 offer")

private func controlResults(_ message: ControlMessage) -> [Result<Data, Error>] {
    let packet = FramePacket.packetized(try! message.encoded())
    return [.success(packet.prefix(4)), .success(packet.dropFirst(4))]
}

private func decodedReplies(_ connection: MockTransportConnection) -> [PairingReply] {
    connection.sentPayloads.compactMap { try? JSONDecoder().decode(PairingReply.self, from: $0.dropFirst(4)) }
}

private func waitForCondition(timeoutNanoseconds: UInt64 = 1_000_000_000, _ condition: @escaping @Sendable () -> Bool) async {
    let deadline = ContinuousClock.now + .nanoseconds(Int(timeoutNanoseconds))
    while !condition(), ContinuousClock.now < deadline {
        await Task.yield()
    }
}

private actor StreamUnavailableRecorder {
    private var count = 0

    func increment() {
        count += 1
    }

    func waitForCount(_ expectedCount: Int, timeoutNanoseconds: UInt64 = 1_000_000_000) async -> Int {
        let deadline = ContinuousClock.now + .nanoseconds(Int(timeoutNanoseconds))
        while count < expectedCount, ContinuousClock.now < deadline {
            await Task.yield()
        }
        return count
    }
}

private final class MockTransportListener: @unchecked Sendable, TransportListener {
    var state: TransportListenerState = .setup
    var stateUpdateHandler: (@Sendable (TransportListenerState) -> Void)?
    var newConnectionHandler: (@Sendable (any TransportConnection) -> Void)?
    var service: NWListener.Service?
    var serviceNameRegisteredHandler: (@Sendable (String) -> Void)?

    private(set) var startedQueues = [DispatchQueue]()
    private(set) var cancelCallCount = 0

    func start(queue: DispatchQueue) {
        startedQueues.append(queue)
    }

    func cancel() {
        cancelCallCount += 1
    }

    func simulateNewConnection(_ connection: any TransportConnection) {
        newConnectionHandler?(connection)
    }
}

private final class MockTransportConnection: @unchecked Sendable, TransportConnection {
    struct ReceiveRequest: Equatable {
        let minimumIncompleteLength: Int
        let maximumLength: Int
    }

    var state: TransportConnectionState = .setup
    var stateUpdateHandler: (@Sendable (TransportConnectionState) -> Void)?
    var pathUpdateHandler: (@Sendable (NWPath) -> Void)?
    var viabilityUpdateHandler: (@Sendable (Bool) -> Void)?
    var betterPathUpdateHandler: (@Sendable (Bool) -> Void)?

    private(set) var startedQueues = [DispatchQueue]()
    private(set) var cancelCallCount = 0
    private(set) var forceCancelCallCount = 0
    private(set) var sentPayloads = [Data]()
    private(set) var receiveRequests = [ReceiveRequest]()
    private var receiveResults: [Result<Data, Error>]
    private let endsWhenEmpty: Bool

    init(receiveResults: [Result<Data, Error>], endsWhenEmpty: Bool = true) {
        self.receiveResults = receiveResults
        self.endsWhenEmpty = endsWhenEmpty
    }

    func start(queue: DispatchQueue) {
        startedQueues.append(queue)
    }

    func cancel() {
        cancelCallCount += 1
    }

    func forceCancel() {
        forceCancelCallCount += 1
    }

    func send(content: Data?) async throws {
        if let content {
            sentPayloads.append(content)
        }
    }

    func receive(minimumIncompleteLength: Int, maximumLength: Int) async throws -> TransportReceiveResult {
        receiveRequests.append(.init(minimumIncompleteLength: minimumIncompleteLength,
                                     maximumLength: maximumLength))
        guard receiveResults.isEmpty == false else {
            if !endsWhenEmpty {
                try await Task.sleep(for: .seconds(60))
            }
            return TransportReceiveResult(data: Data(), contentContext: nil, isComplete: true)
        }

        let next = receiveResults.removeFirst()
        switch next {
        case .success(let data):
            return TransportReceiveResult(data: data, contentContext: nil, isComplete: false)
        case .failure(let error):
            throw error
        }
    }

    func simulateState(_ newState: TransportConnectionState) {
        state = newState
        stateUpdateHandler?(newState)
    }
}

private final class MessageCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var messages = [ControlMessage]()
    func append(_ message: ControlMessage) { lock.withLock { messages.append(message) } }
    func snapshot() -> [ControlMessage] { lock.withLock { messages } }
}
