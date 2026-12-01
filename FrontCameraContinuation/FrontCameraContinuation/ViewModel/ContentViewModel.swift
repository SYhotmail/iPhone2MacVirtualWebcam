import SwiftUI
import AVFoundation
import Combine
import UIKit
import os
import Transport

@Observable
final class ContentViewModel {
    enum StreamStatus: Equatable {
        case idle
        case connecting
        case waitingForReceiver
        case streaming
        case attentionNeeded
        /// No paired Mac, or the Mac refused this iPhone's credentials.
        case pairingNeeded
    }

    nonisolated
    enum Constants {
        /// Optional fixed address overriding Bonjour discovery.
        static let manualHostKey = "manualHost"
        static let portKey = "port"
        static let streamSize = "streamSize"
        static let cameraPosition = "cameraPosition"
        static let autoStartStreaming = "autoStartStreaming"
        static let defaultPortString = "9999"
        static let defaultPort: UInt16 = 9999
    }

    // Inputs persisted by the view
    /// Leave empty to find the paired Mac over Bonjour.
    var manualHost: String {
        didSet {
            guard oldValue != manualHost else {
                return
            }
            defaults.set(manualHost, forKey: Constants.manualHostKey)
        }
    }
    
    var port: String {
        didSet {
            guard oldValue != port else {
                return
            }
            defaults.set(port, forKey: Constants.portKey)
        }
    }

    // UI state
    var streamSize: StreamSize {
        didSet {
            guard oldValue != streamSize else {
                return
            }
            defaults.set(streamSize.rawValue, forKey: Constants.streamSize)
            prepareCamera()
        }
    }
    
    var cameraPosition: CameraPosition {
        didSet {
            guard oldValue != cameraPosition else {
                return
            }
            defaults.set(cameraPosition.rawValue, forKey: Constants.cameraPosition)
            prepareCamera()
        }
    }

    var autoStartStreaming: Bool {
        didSet {
            guard oldValue != autoStartStreaming else {
                return
            }
            defaults.set(autoStartStreaming, forKey: Constants.autoStartStreaming)
        }
    }

    /// A code from an opened `cam2mac://` link waiting for the user to confirm pairing.
    var invitationToConfirm: PairingInvitation?
    private(set) var pairedMac: PairedMac?
    /// Reason the Mac gave for refusing this iPhone.
    private(set) var rejectionReason: String?
    /// Credentials being registered with a Mac; saved once the Mac accepts them.
    private var pendingPairing: (mac: PairedMac, hello: PairingHello)?
    
    private var cancellables = Set<AnyCancellable>()

    /// True from Start until Stop, including while connecting or reconnecting; keeps the screen awake.
    private(set) var isStreamingRequested = false {
        didSet {
            guard oldValue != isStreamingRequested else {
                return
            }
            Self.changeIdleTimer(isStreamingRequested)
        }
    }
    private(set) var streamStatus: StreamStatus = .idle

    private let launchCoordinator: StreamingLaunchCoordinator

    private(set) var isStreaming = false
    
    init(cameraStreamer: CameraStreamer,
         pipController: CameraPIPManager = .init(),
         launchCoordinator: StreamingLaunchCoordinator = .shared,
         defaults: UserDefaults = .standard) {
        self.cameraStreamer = cameraStreamer
        self.launchCoordinator = launchCoordinator
        self.defaults = defaults
        self.pipController = pipController
        manualHost = defaults.string(forKey: Constants.manualHostKey) ?? ""
        port = defaults.string(forKey: Constants.portKey) ?? Constants.defaultPortString
        let pairedMac = PairedMacStore.load()
        self.pairedMac = pairedMac
        streamStatus = pairedMac == nil ? .pairingNeeded : .idle
        streamSize = defaults.object(forKey: Constants.streamSize) != nil ? StreamSize(rawValue: defaults.integer(forKey: Constants.streamSize)) ?? .hd720 : .hd720
        cameraPosition = defaults.object(forKey: Constants.cameraPosition) != nil ? CameraPosition(rawValue: defaults.integer(forKey: Constants.cameraPosition)) ?? .front : .front
        autoStartStreaming = defaults.bool(forKey: Constants.autoStartStreaming)
        bind()
    }

    convenience init(
        pipController: CameraPIPManager = .init(),
        launchCoordinator: StreamingLaunchCoordinator = .shared,
        defaults: UserDefaults = .standard
    ) throws {
        let cameraStreamer = try CameraStreamer()
        self.init(
            cameraStreamer: cameraStreamer,
            pipController: pipController,
            launchCoordinator: launchCoordinator,
            defaults: defaults
        )
    }

    func checkAutoStart() {
        if autoStartStreaming && !isStreamingRequested {
            startStreaming()
        }
    }
    
    nonisolated

    let pipController: CameraPIPManager
    // Streaming backend
    let cameraStreamer: CameraStreamer
    let defaults: UserDefaults

    var previewSession: AVCaptureSession {
        cameraStreamer.session
    }

    var pendingStartRequestID: String? {
        launchCoordinator.pendingStartRequestID
    }

    /// The Mac the stream screen shows: the paired one, or the one being paired right now.
    /// `nil` means the pairing screen is shown.
    var streamingMac: PairedMac? {
        pendingPairing?.mac ?? pairedMac
    }

    /// One-line stream status, worded like the Android sender.
    var statusLine: String {
        switch streamStatus {
        case .idle:
            return "Not streaming"
        case .connecting:
            return "Connecting…"
        case .waitingForReceiver:
            return "Reconnecting: the Mac isn't reachable"
        case .streaming:
            return "Streaming"
        case .attentionNeeded:
            return "Couldn't reach the Mac. Make sure Cam2Mac is running nearby."
        case .pairingNeeded:
            return rejectionReason ?? "This Mac no longer accepts this iPhone. Forget it and pair again."
        }
    }

    // MARK: - Camera

    /// Starts the camera for the stream screen's preview.
    func prepareCamera() {
        cameraStreamer.preparePreview(position: cameraPosition.avPosition,
                                      preset: streamSize.sessionPreset)
    }

    /// Releases the camera so the pairing screen's QR scanner can use it.
    func releaseCamera() {
        cameraStreamer.stopCapture()
    }

    // MARK: - Actions

    func toggleStreaming() {
        if isStreamingRequested {
            stopStreaming()
        } else {
            startStreaming()
        }
    }
    
    private func resetVideoContent() {
        pipController.resetVideoContent()
    }

    func startStreaming() {
        guard let destination = makeDestination() else {
            streamStatus = .pairingNeeded
            return
        }

        resetVideoContent()
        rejectionReason = nil
        isStreamingRequested = true
        streamStatus = .connecting
        let didStart = cameraStreamer.startStreaming(
            to: destination,
            position: cameraPosition.avPosition,
            preset: streamSize.sessionPreset
        )

        if !didStart {
            isStreamingRequested = false
            isStreaming = false
            streamStatus = .attentionNeeded
        }
    }
    
    private func makeDestination() -> FrameStreamClient.Destination? {
        guard let (mac, hello) = pendingPairing ?? pairedMac.map({ ($0, $0.hello) }) else {
            return nil
        }
        let trimmedHost = manualHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            return .service(named: mac.serviceName, pinnedFingerprint: mac.fingerprint, hello: hello)
        }
        return .host(
            trimmedHost,
            port: UInt16(port) ?? Constants.defaultPort,
            pinnedFingerprint: mac.fingerprint,
            hello: hello
        )
    }

    // MARK: - Pairing

    /// Handles an opened `cam2mac://` link by asking the user to confirm.
    func handlePairingURL(_ url: URL) {
        guard let invitation = PairingInvitation(url: url) else {
            pairingLogger.error("Ignored invalid pairing link")
            return
        }
        invitationToConfirm = invitation
    }

    func cancelPairingConfirmation() {
        invitationToConfirm = nil
    }

    /// Registers this iPhone with the Mac by connecting with the one-time token.
    /// Called directly for codes scanned in the app, after confirmation for opened links.
    func confirmPairing(_ invitation: PairingInvitation) {
        invitationToConfirm = nil
        stopStreaming()
        pairingLogger.info("Pairing with \(invitation.serviceName, privacy: .public)")
        let mac = PairedMac(invitation: invitation)
        pendingPairing = (mac, .pair(
            token: invitation.token,
            clientID: mac.clientID,
            secret: mac.secret,
            deviceName: UIDevice.current.name
        ))
        startStreaming()
    }

    func unpair() {
        stopStreaming()
        pendingPairing = nil
        PairedMacStore.remove()
        pairedMac = nil
        streamStatus = .pairingNeeded
    }

    private func completePendingPairing() {
        guard let pendingPairing else {
            return
        }
        let saved = PairedMacStore.save(pendingPairing.mac)
        pairingLogger.info("Paired with \(pendingPairing.mac.serviceName, privacy: .public); saved=\(saved)")
        pairedMac = pendingPairing.mac
        self.pendingPairing = nil
    }

    func removePendingRequest() {
        launchCoordinator.removePendingRequest()
    }

    /// Queues a one-shot request for the foreground app to start streaming.
    /// Starts streaming in response to a Siri or Shortcuts request using the saved destination.
    func startStreamingFromAppIntent() {
        guard launchCoordinator.consumePendingStartRequest() != nil, !isStreamingRequested else {
            return
        }

        startStreaming()
    }
    
    func handleScenePhase(_ newValue: ScenePhase) {
        guard newValue == .active else {
            if case .background = newValue {
                removePendingRequest()
            }
            return
        }
        pipController.stopPIP()
    }

    func stopStreaming() {
        resetVideoContent()
        cameraStreamer.stopStreaming()
        isStreamingRequested = false
        isStreaming = false
        streamStatus = pairedMac == nil && pendingPairing == nil ? .pairingNeeded : .idle
    }

    private func bind() {
        cameraStreamer.isConnectedPublisher
            .onMainAnyPublisher()
            .sink { [weak self] isConnected in
                self?.isStreaming = isConnected
            }
            .store(in: &cancellables)

        cameraStreamer.connectionStatusPublisher
            .onMainAnyPublisher()
            .sink { [weak self] status in
                self?.applyConnectionStatus(status)
            }
            .store(in: &cancellables)

        cameraStreamer.isStreamingRequestedPublisher
            .onMainAnyPublisher()
            .sink { [weak self] isRequested in
                self?.isStreamingRequested = isRequested
            }
            .store(in: &cancellables)
    }

    private static func changeIdleTimer(_ isIdleTimerDisabled: Bool) {
        Task { @MainActor in
            UIApplication.shared.isIdleTimerDisabled = isIdleTimerDisabled
        }
    }

    private func applyConnectionStatus(_ status: CameraStreamer.ConnectionStatus) {
        pairingLogger.debug("Connection status \(String(describing: status), privacy: .public)")
        switch status {
        case .idle:
            if !isStreamingRequested && !isStreaming && streamStatus != .pairingNeeded {
                streamStatus = .idle
            }
        case .connecting:
            if streamStatus != .waitingForReceiver {
                streamStatus = .connecting
            }
        case .connected:
            completePendingPairing()
            streamStatus = .streaming
        case .failed:
            isStreaming = false
            streamStatus = isStreamingRequested ? .waitingForReceiver : .attentionNeeded
        case .rejected(let reason):
            pairingLogger.error("Mac rejected this iPhone: \(reason ?? "-", privacy: .public)")
            pendingPairing = nil
            cameraStreamer.stopStreaming()
            isStreamingRequested = false
            isStreaming = false
            rejectionReason = reason
            streamStatus = .pairingNeeded
        @unknown default:
            isStreaming = false
            streamStatus = .attentionNeeded
        }
    }
}
