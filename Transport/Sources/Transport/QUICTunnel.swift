import Foundation
import Network
import Synchronization

// A QUIC connection ("tunnel") between a sender and the Mac carries one bidirectional stream for
// pairing and control messages (WebRTC signaling); media travels over WebRTC. Network.framework
// models the tunnel as an `NWConnectionGroup` with an `NWMultiplexGroup` descriptor.

/// Server side: turns an incoming tunnel into the `TransportConnection` for its control stream.
///
/// A client's multiplex group also opens an implicit stream that never carries data, so the
/// first stream to become ready is the control stream and the others are cancelled.
final class QUICTunnelAcceptor: Sendable {
    private struct State {
        var candidates = [NWConnection]()
        var hasControlStream = false
    }

    private let group: NWConnectionGroup
    private let queue: DispatchQueue
    private let onControlStream: @Sendable (NWConnectionAdapter) -> Void
    private let state = Mutex(State())

    init(group: NWConnectionGroup, queue: DispatchQueue, onControlStream: @escaping @Sendable (NWConnectionAdapter) -> Void) {
        self.group = group
        self.queue = queue
        self.onControlStream = onControlStream
    }

    /// The acceptor keeps itself alive through the group's handlers until the group ends.
    func start() {
        group.newConnectionHandler = { [self] stream in
            accept(stream)
        }
        group.stateUpdateHandler = { [self] state in
            switch state {
            case .failed, .cancelled:
                let candidates = self.state.withLock { state in
                    defer { state.candidates.removeAll() }
                    return state.candidates
                }
                candidates.forEach { $0.cancel() }
                group.newConnectionHandler = nil
                group.stateUpdateHandler = nil
            default:
                break
            }
        }
        group.start(queue: queue)
    }

    private func accept(_ stream: NWConnection) {
        let accepted = state.withLock { state in
            guard !state.hasControlStream else { return false }
            state.candidates.append(stream)
            return true
        }
        guard accepted else {
            stream.cancel()
            return
        }
        stream.stateUpdateHandler = { [weak self, weak stream] state in
            guard let self, let stream else { return }
            switch state {
            case .ready:
                select(stream)
            case .failed, .cancelled:
                self.state.withLock { $0.candidates.removeAll { $0 === stream } }
            default:
                break
            }
        }
        stream.start(queue: queue)
    }

    private func select(_ stream: NWConnection) {
        let others = state.withLock { state -> [NWConnection]? in
            guard !state.hasControlStream else { return nil }
            state.hasControlStream = true
            defer { state.candidates.removeAll() }
            return state.candidates.filter { $0 !== stream }
        }
        guard let others else { return }
        others.forEach { $0.cancel() }
        stream.stateUpdateHandler = nil
        onControlStream(NWConnectionAdapter(connection: stream, group: group, isStarted: true))
    }
}

/// Client side: a QUIC tunnel to the receiver, exposing its control stream as a `TransportConnection`.
///
/// A Bonjour service endpoint is resolved to an address first: on iOS 18, creating a multiplex
/// group for a `.service` endpoint traps inside Network.framework.
final class QUICClientConnection: TransportConnection {
    /// A multiplex group reports `waiting` for a moment before `ready` even on a healthy path;
    /// only a wait longer than this is reported.
    static let waitingGracePeriod: TimeInterval = 2

    private struct State {
        var resolver: NWConnection?
        var group: NWConnectionGroup?
        var isCancelled = false
        var stream: NWConnectionAdapter?
        var queue: DispatchQueue?
        /// Bumped by each scheduled or cancelled waiting report; a delayed report only fires if
        /// it is still the latest.
        var waitingReportGeneration = 0
        var connectionState: TransportConnectionState = .setup
        var stateUpdateHandler: (@Sendable (TransportConnectionState) -> Void)?
        var pathUpdateHandler: (@Sendable (NWPath) -> Void)?
        var viabilityUpdateHandler: (@Sendable (Bool) -> Void)?
        var betterPathUpdateHandler: (@Sendable (Bool) -> Void)?
    }

    private let endpoint: NWEndpoint
    private let parameters: NWParameters
    private let lockedState = Mutex(State())

    init(to endpoint: NWEndpoint, using parameters: NWParameters) {
        self.endpoint = endpoint
        self.parameters = parameters
    }

    var state: TransportConnectionState {
        lockedState.withLock { $0.connectionState }
    }

    var stateUpdateHandler: (@Sendable (TransportConnectionState) -> Void)? {
        get { lockedState.withLock { $0.stateUpdateHandler } }
        set { lockedState.withLock { $0.stateUpdateHandler = newValue } }
    }

    var pathUpdateHandler: (@Sendable (NWPath) -> Void)? {
        get { lockedState.withLock { $0.pathUpdateHandler } }
        set { lockedState.withLock { $0.pathUpdateHandler = newValue } }
    }

    var viabilityUpdateHandler: (@Sendable (Bool) -> Void)? {
        get { lockedState.withLock { $0.viabilityUpdateHandler } }
        set { lockedState.withLock { $0.viabilityUpdateHandler = newValue } }
    }

    var betterPathUpdateHandler: (@Sendable (Bool) -> Void)? {
        get { lockedState.withLock { $0.betterPathUpdateHandler } }
        set { lockedState.withLock { $0.betterPathUpdateHandler = newValue } }
    }

    func start(queue: DispatchQueue) {
        lockedState.withLock { $0.queue = queue }
        report(.preparing)
        if case .service = endpoint {
            resolveService(queue: queue)
        } else {
            startGroup(to: endpoint, queue: queue)
        }
    }

    func cancel() {
        let (resolver, stream, group) = markCancelled()
        resolver?.cancel()
        stream?.cancel()
        group?.cancel()
    }

    func forceCancel() {
        let (resolver, stream, group) = markCancelled()
        resolver?.cancel()
        stream?.forceCancel()
        group?.cancel()
    }

    private func markCancelled() -> (NWConnection?, NWConnectionAdapter?, NWConnectionGroup?) {
        lockedState.withLock { state in
            state.isCancelled = true
            return (state.resolver, state.stream, state.group)
        }
    }

    /// Resolves the Bonjour name with a UDP connection, which is ready as soon as the service
    /// resolves. It stays `preparing` while the receiver isn't advertising.
    private func resolveService(queue: DispatchQueue) {
        let udp = NWParameters.udp
        udp.includePeerToPeer = parameters.includePeerToPeer
        let resolver = NWConnection(to: endpoint, using: udp)
        resolver.stateUpdateHandler = { [weak self, weak resolver] state in
            guard let self, let resolver else { return }
            switch state {
            case .ready:
                let address = resolver.currentPath?.remoteEndpoint
                resolver.cancel()
                guard let address else {
                    report(.failed(.posix(.EADDRNOTAVAIL)))
                    return
                }
                startGroup(to: address, queue: queue)
            case .waiting(let error):
                scheduleWaitingReport(error)
            case .failed(let error):
                cancelWaitingReport()
                report(.failed(TransportNetworkError(error)))
            default:
                break
            }
        }
        let started = lockedState.withLock { state in
            guard !state.isCancelled else { return false }
            state.resolver = resolver
            return true
        }
        if started {
            resolver.start(queue: queue)
        }
    }

    private func startGroup(to address: NWEndpoint, queue: DispatchQueue) {
        let group = NWConnectionGroup(with: NWMultiplexGroup(to: address), using: parameters)
        // The receiver never opens streams, but a group won't start without a handler.
        group.newConnectionHandler = { $0.cancel() }
        group.stateUpdateHandler = { [weak self] state in
            self?.handleGroupState(state)
        }
        let started = lockedState.withLock { state in
            guard !state.isCancelled else { return false }
            state.group = group
            return true
        }
        if started {
            group.start(queue: queue)
        }
    }

    func send(content: Data?) async throws {
        try await requireStream().send(content: content)
    }

    func receive(minimumIncompleteLength: Int, maximumLength: Int) async throws -> TransportReceiveResult {
        try await requireStream().receive(minimumIncompleteLength: minimumIncompleteLength, maximumLength: maximumLength)
    }

    private func requireStream() throws -> NWConnectionAdapter {
        guard let stream = lockedState.withLock({ $0.stream }) else {
            throw NWError.posix(.ENOTCONN)
        }
        return stream
    }

    private func handleGroupState(_ state: NWConnectionGroup.State) {
        switch state {
        case .waiting(let error):
            scheduleWaitingReport(error)
        case .ready:
            cancelWaitingReport()
            openControlStream()
        case .failed(let error):
            cancelWaitingReport()
            report(.failed(TransportNetworkError(error)))
        case .cancelled:
            cancelWaitingReport()
            report(.cancelled)
        default:
            break
        }
    }

    private func openControlStream() {
        let opening = lockedState.withLock { state -> (DispatchQueue, NWConnectionGroup, State)? in
            guard state.stream == nil, let queue = state.queue, let group = state.group else { return nil }
            return (queue, group, state)
        }
        guard let (queue, group, handlers) = opening, let connection = NWConnection(from: group) else {
            return
        }
        let stream = NWConnectionAdapter(connection: connection, group: group)
        stream.pathUpdateHandler = handlers.pathUpdateHandler
        stream.viabilityUpdateHandler = handlers.viabilityUpdateHandler
        stream.betterPathUpdateHandler = handlers.betterPathUpdateHandler
        stream.stateUpdateHandler = { [weak self] state in
            if state != .setup {
                self?.report(state)
            }
        }
        lockedState.withLock { $0.stream = stream }
        stream.start(queue: queue)
    }

    private func scheduleWaitingReport(_ error: NWError) {
        let (generation, queue) = lockedState.withLock { state in
            state.waitingReportGeneration += 1
            return (state.waitingReportGeneration, state.queue)
        }
        queue?.asyncAfter(deadline: .now() + Self.waitingGracePeriod) { [weak self] in
            guard let self, lockedState.withLock({ $0.waitingReportGeneration == generation }) else { return }
            report(.waiting(TransportNetworkError(error)))
        }
    }

    private func cancelWaitingReport() {
        lockedState.withLock { $0.waitingReportGeneration += 1 }
    }

    private func report(_ connectionState: TransportConnectionState) {
        let handler = lockedState.withLock { state in
            state.connectionState = connectionState
            return state.stateUpdateHandler
        }
        handler?(connectionState)
    }
}
