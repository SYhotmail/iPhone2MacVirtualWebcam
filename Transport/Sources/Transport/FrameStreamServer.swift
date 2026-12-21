import Combine
import Foundation
import Network

/// Shared observable server state for UI-facing consumers.
///
/// `@unchecked` because Combine's subjects aren't marked `Sendable`, though `send` and `value`
/// are thread-safe (subjects lock internally). The server updates them from its actor and the
/// Mac app subscribes from the main actor; every stored property is a `let`.
public final class FrameStreamServerState: @unchecked Sendable {
    public let connectionState = CurrentValueSubject<TransportConnectionState, Never>(.setup)
    public let listenerState = CurrentValueSubject<TransportListenerState, Never>(.setup)
    /// Bonjour name the listener is currently registered under, if advertising.
    public let advertisedServiceName = CurrentValueSubject<String?, Never>(nil)

    public init() {}
}

/// Accepts one sender at a time and carries its control stream: pairing first, then
/// `ControlMessage`s (WebRTC signaling and keepalives). Media itself travels over WebRTC.
///
/// Every connection must first send a `PairingHello`; control messages are only exchanged after
/// the injected authorizer approves it.
public actor FrameStreamServer {
    public typealias HelloAuthorizer = @Sendable (PairingHello) async -> PairingReply

    public nonisolated let state: FrameStreamServerState
    private var helloAuthorizer: HelloAuthorizer?

    private var onControlMessage: (@Sendable (ControlMessage) -> Void)?
    private var onStreamUnavailable: (@Sendable () -> Void)?

    private var listener: (any TransportListener)! {
        didSet {
            guard let oldValue, oldValue !== listener else {
                return
            }
            oldValue.cancel()
        }
    }

    private var connections = [any TransportConnection]()
    private var inactivityTimers = [ObjectIdentifier: DispatchWorkItem]()
    private var authenticatedConnectionIDs = Set<ObjectIdentifier>()
    private var streamingConnectionIDs = Set<ObjectIdentifier>()
    /// Time a new connection has to send its hello.
    private let helloTimeout: TimeInterval = 2
    /// Time an authenticated sender may stay silent; it pings every `FrameStreamClient.keepaliveInterval`.
    static let authenticatedInactivityTimeout: TimeInterval = 5
    private let connectionQueue = DispatchQueue.global(qos: .userInitiated)
    typealias TransportListenerFactory = @Sendable (NWEndpoint.Port) throws -> any TransportListener
    public typealias NWListenerFactory = @Sendable (NWEndpoint.Port) throws -> NWListener
    private let listenerFactory: TransportListenerFactory

    public init(transport: TransportNetworkProtocol = .tcp) {
        let parameters = transport.nwParameters
        self.init { port in
            let listener = try NWListener(using: parameters, on: port)
            return NWListenerAdapter(listener: listener)
        }
    }

    public init(listenerBuilder: @escaping NWListenerFactory) {
        self.init { port in
            try NWListenerAdapter(listener: listenerBuilder(port))
        }
    }

    init(listenerFactory: @escaping TransportListenerFactory) {
        self.state = FrameStreamServerState()
        self.listenerFactory = listenerFactory
    }

    /// Called for each control message from the authenticated sender (keepalives excluded).
    public func setControlMessageHandler(_ handler: (@Sendable (ControlMessage) -> Void)?) {
        onControlMessage = handler
    }

    public func setHelloAuthorizer(_ authorizer: HelloAuthorizer?) {
        helloAuthorizer = authorizer
    }

    /// Called whenever the sender's connection ends or is replaced; tear its media session down.
    public func setStreamUnavailableHandler(_ handler: (@Sendable () -> Void)?) {
        onStreamUnavailable = handler
    }

    /// Sends a control message to the authenticated sender; dropped if there is none.
    public func send(_ message: ControlMessage) async {
        guard let connection = connections.first(where: { authenticatedConnectionIDs.contains(ObjectIdentifier($0)) }) else {
            return
        }
        do {
            try await connection.send(content: FramePacket.packetized(message.encoded()))
        } catch {
            debugPrint("❌ Failed to send control message:", error)
        }
    }

    /// Marks the authenticated sender as streaming (its media arrived), so other senders are
    /// rejected instead of replacing it.
    public func markStreaming() {
        guard let connection = connections.first(where: { authenticatedConnectionIDs.contains(ObjectIdentifier($0)) }) else {
            return
        }
        streamingConnectionIDs.insert(ObjectIdentifier(connection))
    }

    /// Starts listening on `port`, advertising `serviceName` over Bonjour when given.
    public func start(on port: UInt16, serviceName: String? = nil) throws {
        guard let portValue = NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "frame-stream-server", code: .min, userInfo: [NSLocalizedFailureErrorKey: "Invalid port \(port)"])
        }

        let listener = try listenerFactory(portValue)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            Task {
                await self.handleNewConnection(connection)
            }
        }

        listener.stateUpdateHandler = { [state] listenerState in
            state.listenerState.value = listenerState
        }

        if let serviceName {
            listener.service = NWListener.Service(name: serviceName, type: FrameStreamService.type)
            listener.serviceNameRegisteredHandler = { [state] name in
                state.advertisedServiceName.value = name
            }
        }

        self.listener = listener
        listener.start(queue: connectionQueue)
    }

    public func disconnectClients(forcefully: Bool = false) {
        connections.forEach {
            cancelInactivityTimeout(for: $0)
            $0.stateUpdateHandler = nil
            if forcefully {
                $0.forceCancel()
            } else {
                $0.cancel()
            }
        }
        connections.removeAll()
        authenticatedConnectionIDs.removeAll()
        streamingConnectionIDs.removeAll()
        state.connectionState.value = .cancelled
        onStreamUnavailable?()
    }

    public func stop() {
        guard let listener else {
            return
        }
        listener.cancel()
        disconnectClients()
        listener.stateUpdateHandler = nil
        self.listener = nil
        state.advertisedServiceName.value = nil
    }

    private func handleConnectionStateUpdate(_ connectionState: TransportConnectionState, for connection: any TransportConnection) {
        state.connectionState.value = connection.state

        switch connectionState {
        case .ready:
            scheduleInactivityTimeout(for: connection, after: helloTimeout)
            Task {
                await authenticate(connection)
            }
        case .waiting(let error):
            debugPrint("⏳ Connection waiting:", error)
            close(connection, cancel: true)
        case .failed(let error):
            debugPrint("❌ Connection failed:", error)
            close(connection, cancel: false)
        case .cancelled:
            debugPrint("🔌 Connection cancelled")
            close(connection, cancel: false)
        default:
            break
        }
    }

    private func bind(to connection: any TransportConnection) {
        connection.stateUpdateHandler = { [weak self] connectionState in
            guard let self else { return }
            Task {
                await self.handleConnectionStateUpdate(connectionState, for: connection)
            }
        }
    }

    private func handleNewConnection(_ connection: any TransportConnection) {
        if let existingConnection = connections.first {
            let existingConnectionID = ObjectIdentifier(existingConnection)
            if streamingConnectionIDs.contains(existingConnectionID) {
                debugPrint("🚫 Rejecting additional client while another stream is active")
                connection.forceCancel()
                return
            }

            close(existingConnection, cancel: true)
        }

        connections.append(connection)
        bind(to: connection)
        connection.start(queue: connectionQueue)
    }

    private func remove(_ connection: any TransportConnection) {
        cancelInactivityTimeout(for: connection)
        connection.stateUpdateHandler = nil
        let connectionID = ObjectIdentifier(connection)
        authenticatedConnectionIDs.remove(connectionID)
        streamingConnectionIDs.remove(connectionID)
        connections.removeAll { ObjectIdentifier($0) == connectionID }
    }

    private func authenticate(_ connection: any TransportConnection) async {
        let reply: PairingReply
        do {
            let payload = try await FramePacket.read(from: connection, maximumPayloadSize: PairingHello.maximumEncodedSize)
            let hello = try JSONDecoder().decode(PairingHello.self, from: payload)
            if hello.version != PairingHello.currentVersion {
                reply = .rejected("Unsupported protocol version \(hello.version)")
            } else if let helloAuthorizer {
                reply = await helloAuthorizer(hello)
            } else {
                reply = .rejected("Receiver is not accepting connections")
            }
        } catch {
            debugPrint("❌ Failed to read hello:", error)
            close(connection, cancel: true)
            return
        }

        let connectionID = ObjectIdentifier(connection)
        guard self.connection(matching: connectionID) != nil else {
            return
        }

        do {
            try await connection.send(content: FramePacket.packetized(JSONEncoder().encode(reply)))
        } catch {
            debugPrint("❌ Failed to send hello reply:", error)
            close(connection, cancel: true)
            return
        }

        guard reply.ok else {
            debugPrint("🚫 Rejected client:", reply.reason ?? "")
            close(connection, cancel: true)
            return
        }

        guard self.connection(matching: connectionID) != nil else {
            return
        }
        authenticatedConnectionIDs.insert(connectionID)
        scheduleInactivityTimeout(for: connection, after: Self.authenticatedInactivityTimeout)
        Task {
            await readControlMessages(from: connection)
        }
    }

    /// Reads control messages until the stream ends or the connection is replaced.
    private func readControlMessages(from connection: any TransportConnection) async {
        let connectionID = ObjectIdentifier(connection)
        while true {
            let payload: Data
            do {
                payload = try await FramePacket.read(from: connection, maximumPayloadSize: ControlMessage.maximumEncodedSize)
            } catch {
                debugPrint("❌ Control stream ended:", error)
                if self.connection(matching: connectionID) != nil {
                    close(connection, cancel: true)
                }
                return
            }

            guard self.connection(matching: connectionID) != nil else {
                return
            }
            scheduleInactivityTimeout(for: connection, after: Self.authenticatedInactivityTimeout)

            // A message this build doesn't know is skipped, not fatal: a newer sender may add types.
            guard let message = try? ControlMessage.decode(payload) else {
                debugPrint("⚠️ Ignoring unknown control message")
                continue
            }
            if message != .ping {
                onControlMessage?(message)
            }
        }
    }

    private func scheduleInactivityTimeout(for connection: any TransportConnection, after timeout: TimeInterval) {
        let identifier = ObjectIdentifier(connection)
        let workItem = DispatchWorkItem(flags: .enforceQoS) { [weak self] in
            guard let self else { return }

            Task {
                let connection = await self.connection(matching: identifier)
                guard let connection else { return }

                debugPrint("⏱️ Sender went silent; closing stale connection")
                await self.close(connection, cancel: true)
            }
        }

        cancelInactivityTimeout(identifier: identifier)
        inactivityTimers[identifier] = workItem
        connectionQueue.asyncAfter(deadline: .now() + timeout, execute: workItem)
    }

    private func cancelInactivityTimeout(identifier: ObjectIdentifier) {
        inactivityTimers.removeValue(forKey: identifier)?.cancel()
    }

    private func cancelInactivityTimeout(for connection: any TransportConnection) {
        cancelInactivityTimeout(identifier: ObjectIdentifier(connection))
    }

    private func connection(matching identifier: ObjectIdentifier) -> (any TransportConnection)? {
        connections.first { ObjectIdentifier($0) == identifier }
    }

    private func close(_ connection: any TransportConnection, cancel: Bool) {
        if cancel {
            connection.cancel()
        }
        remove(connection)
        state.connectionState.value = .cancelled
        onStreamUnavailable?()
    }
}
