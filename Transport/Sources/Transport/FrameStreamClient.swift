import Foundation
import Network

/// Carries a sender's control stream to a paired receiver: pairing first, then `ControlMessage`s
/// (WebRTC signaling and keepalives). Media itself travels over WebRTC.
///
/// After the transport becomes ready the client sends a `PairingHello` and only reports
/// `.connected` once the receiver accepts it. While connected it pings every `keepaliveInterval`.
public actor FrameStreamClient {
    public enum Status: Equatable, Sendable {
        case idle
        case connecting
        case connected
        case failed
        /// The receiver refused the pairing credentials; reconnecting will not help.
        case rejected(reason: String?)
    }

    /// Where to connect and how to authenticate.
    public struct Destination: Sendable, Equatable {
        public var endpoint: NWEndpoint
        /// SHA-256 of the receiver certificate to pin.
        public var pinnedFingerprint: Data
        public var hello: PairingHello

        public init(endpoint: NWEndpoint, pinnedFingerprint: Data, hello: PairingHello) {
            self.endpoint = endpoint
            self.pinnedFingerprint = pinnedFingerprint
            self.hello = hello
        }

        /// A receiver advertised over Bonjour under `serviceName`.
        public static func service(named serviceName: String, pinnedFingerprint: Data, hello: PairingHello) -> Self {
            .init(
                endpoint: .service(name: serviceName, type: FrameStreamService.type, domain: FrameStreamService.domain, interface: nil),
                pinnedFingerprint: pinnedFingerprint,
                hello: hello
            )
        }

        /// A receiver at a fixed address; returns `nil` for an invalid port.
        public static func host(_ host: String, port: UInt16, pinnedFingerprint: Data, hello: PairingHello) -> Self? {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                return nil
            }
            return .init(endpoint: .hostPort(host: .init(host), port: nwPort), pinnedFingerprint: pinnedFingerprint, hello: hello)
        }
    }

    private var connection: (any TransportConnection)? {
        didSet {
            guard let oldValue, oldValue !== connection else {
                return
            }
            keepaliveTask = nil
            oldValue.cancel()
        }
    }
    private var keepaliveTask: Task<Void, Never>? {
        didSet { oldValue?.cancel() }
    }
    private var onControlMessage: (@Sendable (ControlMessage) -> Void)?

    /// Must stay well under `FrameStreamServer.authenticatedInactivityTimeout`.
    public static let keepaliveInterval: Duration = .seconds(1)

    typealias TransportConnectionFactory = @Sendable (Destination) -> any TransportConnection

    private var connectionID: ObjectIdentifier?
    private var currentDestination: Destination?
    private let connectionFactory: TransportConnectionFactory

    private var status: Status = .idle {
        didSet {
            guard oldValue != status else {
                return
            }
            onStatusChanged?(status)
            onConnectivityChanged?(status == .connected)
        }
    }

    private var onConnectivityChanged: (@Sendable (Bool) -> Void)? {
        didSet {
            guard let onConnectivityChanged else { return }
            onConnectivityChanged(status == .connected)
        }
    }

    private var onStatusChanged: (@Sendable (Status) -> Void)?

    public init(transport: TransportNetworkProtocol = .commonQUIC) {
        self.init { destination in
            let parameters = TransportTLSParameters.makeClientParameters(
                pinnedFingerprint: destination.pinnedFingerprint,
                transport: transport
            )
            switch transport {
            case .quic:
                return QUICClientConnection(to: destination.endpoint, using: parameters)
            case .tcp:
                return NWConnectionAdapter(connection: NWConnection(to: destination.endpoint, using: parameters))
            }
        }
    }

    init(connectionFactory: @escaping TransportConnectionFactory) {
        self.connectionFactory = connectionFactory
    }

    public func setConnectivityChangedHandler(_ handler: (@Sendable (Bool) -> Void)?) {
        onConnectivityChanged = handler
    }

    public func setStatusChangedHandler(_ handler: (@Sendable (Status) -> Void)?) {
        onStatusChanged = handler
    }

    /// Called for each control message from the receiver.
    public func setControlMessageHandler(_ handler: (@Sendable (ControlMessage) -> Void)?) {
        onControlMessage = handler
    }

    public func connect(to destination: Destination) {
        currentDestination = destination
        connection = nil
        status = .connecting

        let connection = connectionFactory(destination)
        let connectionID = ObjectIdentifier(connection)
        self.connectionID = connectionID

        connection.stateUpdateHandler = { [weak self] newState in
            debugPrint("!!! New State \(newState)")
            guard let self else {
                return
            }

            Task {
                await self.handleStateUpdate(newState, sourceID: connectionID)
            }
        }
        connection.pathUpdateHandler = { newPath in
            debugPrint("!!! New Path \(newPath.debugDescription)")
        }
        connection.viabilityUpdateHandler = { isViable in
            debugPrint("!!! isViable \(isViable)")
        }
        connection.betterPathUpdateHandler = { newHasBetterPath in
            debugPrint("!!! newHasBetterPath \(newHasBetterPath)")
        }

        connection.start(queue: .global(qos: .userInitiated))
        self.connection = connection
    }

    @discardableResult
    public func reconnect() -> Bool {
        guard let currentDestination else {
            return false
        }
        connect(to: currentDestination)
        return true
    }

    public func disconnect() {
        connection = nil
        status = .idle
    }

    public func disconnectPreservingStatus() {
        connection = nil
    }

    /// Sends a control message; dropped until the receiver accepted the hello.
    public func send(_ message: ControlMessage) async {
        guard let connection, status == .connected else {
            return
        }

        do {
            try await connection.send(content: FramePacket.packetized(message.encoded()))
        } catch {
            debugPrint("❌ Error: \(error.localizedDescription)")
        }
    }

    private func handleStateUpdate(_ newState: TransportConnectionState, sourceID: ObjectIdentifier) async {
        guard connectionID == sourceID else {
            return
        }
        if case .rejected = status {
            // The receiver closes the connection after rejecting; keep the rejection visible.
            return
        }

        switch newState {
        case .setup, .preparing:
            status = .connecting
        case .waiting(let error):
            debugPrint("❌ Connection waiting error: \(error)")
            status = .failed
        case .ready:
            await performHandshake(sourceID: sourceID)
        case .failed(let error):
            debugPrint("❌ Failed error: \(error)")
            status = .failed
        case .cancelled:
            status = .idle
        }
    }

    private func performHandshake(sourceID: ObjectIdentifier) async {
        guard let connection, let destination = currentDestination else {
            return
        }

        let reply: PairingReply
        do {
            try await connection.send(content: FramePacket.packetized(JSONEncoder().encode(destination.hello)))
            let payload = try await FramePacket.read(from: connection, maximumPayloadSize: PairingHello.maximumEncodedSize)
            reply = try JSONDecoder().decode(PairingReply.self, from: payload)
        } catch {
            debugPrint("❌ Handshake failed: \(error)")
            if connectionID == sourceID {
                status = .failed
            }
            return
        }

        guard connectionID == sourceID else {
            return
        }

        if reply.ok {
            currentDestination?.hello = destination.hello.afterPairing
            listenForControlMessages(on: connection, sourceID: sourceID)
            startKeepalive(on: connection)
            status = .connected
        } else {
            status = .rejected(reason: reply.reason)
            self.connection = nil
        }
    }

    /// Reads receiver messages until the stream ends; connection failures are reported by state updates.
    private func listenForControlMessages(on connection: any TransportConnection, sourceID: ObjectIdentifier) {
        Task { [weak self] in
            while let payload = try? await FramePacket.read(from: connection, maximumPayloadSize: ControlMessage.maximumEncodedSize) {
                guard let self else { return }
                // A message this build doesn't know is skipped: a newer receiver may add types.
                guard let message = try? ControlMessage.decode(payload) else { continue }
                await self.handleControlMessage(message, sourceID: sourceID)
            }
        }
    }

    private func handleControlMessage(_ message: ControlMessage, sourceID: ObjectIdentifier) {
        guard connectionID == sourceID, message != .ping else {
            return
        }
        onControlMessage?(message)
    }

    private func startKeepalive(on connection: any TransportConnection) {
        let ping = (try? ControlMessage.ping.encoded()).map(FramePacket.packetized) ?? Data()
        keepaliveTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.keepaliveInterval)
                guard !Task.isCancelled else { return }
                try? await connection.send(content: ping)
            }
        }
    }
}
