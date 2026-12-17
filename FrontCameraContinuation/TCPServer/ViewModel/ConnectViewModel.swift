import AppKit
import Combine
import Foundation
import Observation
import Recording
import Transport
import UniformTypeIdentifiers

@MainActor
@Observable
final class ConnectViewModel {
    enum Constants {
        static let videoEffectOption = "macVideoEffectOption"
        static let backgroundImagePath = "macBackgroundImagePath"
        static let autoStartReceiver = "macAutoStartReceiver"
        static let recordingSettings = "macRecordingSettings"
    }

    let listenPort: UInt16
    let manager: ServerManager
    let installer: VirtualCameraInstaller
    let ipProvider: IPAddressProvidable
    let defaults: UserDefaults

    private(set) var isRunning = false
    private(set) var isPreviewVisible = false
    private(set) var listenerStatus = "Stopped"
    private(set) var connectionStatus = "Waiting for Listener"
    private(set) var networkAddresses = [String]()
    private(set) var backgroundImage: NSImage?
    private(set) var advertisedServiceName: String?
    private(set) var pairedClients = [PairedClient]()
    /// The phone microphone's peak level, 0...1; nil while the phone sends no audio.
    private(set) var microphoneLevel: Float?
    /// The Cam2Mac Microphone driver is installed, so other apps can record the phone.
    private(set) var isMicrophoneDriverInstalled = MicrophoneFeed.isDriverInstalled
    /// What recording and streaming are doing for the current phone stream.
    private(set) var recordingStatus = RecordingStatus()
    /// Non-nil while the pairing QR sheet is shown.
    var pairingInvitation: PairingInvitation?

    @ObservationIgnored
    private var pairingExpiryTask: Task<Void, Never>? {
        didSet {
            oldValue?.cancel()
        }
    }
    
    @ObservationIgnored
    private(set) var scheduleTask: Task<Void, Never>? {
        didSet {
            if let oldValue, !oldValue.isCancelled {
                oldValue.cancel()
            }
        }
    }
    
    private(set)var detectedProperties = false
    
    @ObservationIgnored
    private lazy var pasteboard: NSPasteboard! = {
        NSPasteboard.general
    }()
    
    @ObservationIgnored
    private var networkAddressTask: Task<Void, Never>? {
        didSet {
            if let oldValue, !oldValue.isCancelled {
                oldValue.cancel()
            }
        }
    }
    
    @ObservationIgnored
    private var animatedHelp = false

    @ObservationIgnored
    private var recordingStatusTask: Task<Void, Never>? {
        didSet { oldValue?.cancel() }
    }

    @ObservationIgnored
    private var cancellables = Set<AnyCancellable>()

    var autoStartReceiver: Bool {
        didSet {
            guard oldValue != autoStartReceiver else {
                return
            }
            defaults.set(autoStartReceiver, forKey: Constants.autoStartReceiver)
        }
    }

    /// Save the phone's video (with the effect) and audio to `~/Movies/Cam2Mac`, from the next phone stream.
    var saveToFile: Bool {
        didSet { updateRecordingSettings { $0.saveToFile = saveToFile } }
    }

    /// Serve the phone's stream to the local network as HLS, from the next phone stream.
    var serveHLS: Bool {
        didSet { updateRecordingSettings { $0.serveHLS = serveHLS } }
    }

    var hlsURL: String {
        manager.recording.hlsURL
    }

    /// Push the phone's stream through the installed FFmpeg to `streamURL`, from the next phone stream.
    var streamWithFFmpeg: Bool {
        didSet { updateRecordingSettings { $0.streamWithFFmpeg = streamWithFFmpeg } }
    }

    /// Where FFmpeg streams to (kept in the Keychain).
    var streamURL: String {
        didSet {
            guard oldValue != streamURL else { return }
            StreamURLStore.save(streamURL)
            manager.recording.streamTarget = StreamTarget(streamURL)
        }
    }

    var isStreamURLValid: Bool {
        StreamTarget(streamURL) != nil
    }

    /// The chosen FFmpeg's version, "Not chosen", or why it can't be used.
    private(set) var ffmpegDescription = "Not chosen"
    private(set) var ffmpegCapabilities: FFmpegCapabilities?

    /// What the chosen FFmpeg lacks for the current URL.
    var ffmpegMissing: [String] {
        guard let ffmpegCapabilities, let target = StreamTarget(streamURL) else { return [] }
        return ffmpegCapabilities.missing(for: target)
    }

    @ObservationIgnored
    private var ffmpegCheckTask: Task<Void, Never>? {
        didSet { oldValue?.cancel() }
    }

    var videoEffectOption: VideoEffectOption? {
        didSet {
            guard oldValue != videoEffectOption else {
                Task { [weak self ] in
                    assert(Thread.isMainThread) // actor capture should be here..
                    self?.videoEffectOption = nil // reset per set...
                }
                return
            }
            defaults.set(videoEffectOption?.rawValue, forKey: Constants.videoEffectOption)
            manager.setVideoEffect(videoEffectOption?.effect)
        }
    }

    init(manager: ServerManager,
         ipProvider: IPAddressProvidable = LocalNetworkAddressProvider(),
         installer: VirtualCameraInstaller = VirtualCameraInstaller(),
         defaults: UserDefaults = .standard,
         listenPort: UInt16 = 9999) {
        self.ipProvider = ipProvider
        self.listenPort = listenPort
        self.manager = manager
        self.installer = installer
        self.defaults = defaults

        let savedOption = VideoEffectOption(rawValue: defaults.integer(forKey: Constants.videoEffectOption))
        videoEffectOption = savedOption
        manager.setVideoEffect(savedOption?.effect)

        let recordingSettings = defaults.data(forKey: Constants.recordingSettings)
            .flatMap { try? JSONDecoder().decode(RecordingSettings.self, from: $0) } ?? RecordingSettings()
        manager.recording.settings = recordingSettings
        saveToFile = recordingSettings.saveToFile
        serveHLS = recordingSettings.serveHLS
        streamWithFFmpeg = recordingSettings.streamWithFFmpeg
        let savedStreamURL = StreamURLStore.load() ?? ""
        streamURL = savedStreamURL
        manager.recording.streamTarget = StreamTarget(savedStreamURL)
        manager.recording.ffmpegExecutable = FFmpegLocationStore.resolve(defaults: defaults)

        // Load auto-start setting
        autoStartReceiver = defaults.bool(forKey: Constants.autoStartReceiver)

        // Load saved background image
        if let imagePath = defaults.string(forKey: Constants.backgroundImagePath) {
            setBackgroundImage(at: URL(fileURLWithPath: imagePath))
        }

        bind()
    }

    convenience init(
        ipProvider: IPAddressProvidable = LocalNetworkAddressProvider(),
        installer: VirtualCameraInstaller = VirtualCameraInstaller(),
        defaults: UserDefaults = .standard,
        listenPort: UInt16 = 9999
    ) throws {
        try self.init(
            manager: ServerManager(),
            ipProvider: ipProvider,
            installer: installer,
            defaults: defaults,
            listenPort: listenPort
        )
    }
    
    @discardableResult
    private func setBackgroundImage(at imageURL: URL?) -> Bool {
        let image = imageURL.flatMap { NSImage(contentsOf: $0) }
        backgroundImage = image
        manager.setBackgroundImage(image)
        
        return (imageURL != nil) == (image != nil)
    }

    func checkAutoStart() {
        if autoStartReceiver {
            startServer()
        }
    }

    func selectBackgroundImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        guard panel.runModal() == .OK, let url = panel.url else {
            return
        }
        
        // Copy image to app's container to persist across restarts
        if setBackgroundImage(at: url), let savedPath = try? saveImageToAppSupport(originalURL: url) {
            defaults.set(savedPath.path, forKey: Constants.backgroundImagePath)
        }
    }

    func clearBackgroundImage() {
        // Remove saved image file
        if setBackgroundImage(at: nil), let savedPath = defaults.string(forKey: Constants.backgroundImagePath) {
            defaults.removeObject(forKey: Constants.backgroundImagePath)
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: savedPath))
        }
    }

    private func saveImageToAppSupport(originalURL: URL) throws -> URL? {
        let fileManager = FileManager.default
        guard let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }

        let appFolder = appSupport.appendingPathComponent(Bundle.main.bundleIdentifier ?? "Cam2Mac")

        // Create directory if needed
        try fileManager.createDirectory(at: appFolder, withIntermediateDirectories: true)

        // Use original extension or default to png
        let fileName = originalURL.lastPathComponent
        let destinationURL = appFolder.appendingPathComponent(fileName)

        // Remove existing file
        
        if fileManager.isDeletableFile(atPath: destinationURL.path()) {
            try fileManager.removeItem(at: destinationURL)
        }
        
        try fileManager.copyItem(at: originalURL, to: destinationURL)

        return destinationURL
    }

    var primaryAddressText: String {
        networkAddresses.first.map { "Mac IP \($0)" } ?? "Find your Mac IP in Wi-Fi settings"
    }

    var primaryAddressForConnection: String {
        networkAddresses.first ?? "your-mac-ip"
    }

    var listenerReady: Bool {
        listenerStatus == "Ready"
    }

    var connectionReady: Bool {
        connectionStatus == "Ready"
    }
    
    var installerNeedsApplicationsMove: Bool {
        installer.installerNeedsApplicationsMove
    }
    
    var installerNeedsApplicationsMoveTextMessage: String? {
        installer.installerNeedsApplicationsMoveTextMessage
    }

    var installerHealthy: Bool {
        installer.installerHealthy
    }
    
    var receiverKeepRunningTitle: String {
        "Keep the receiver running before you open the iPhone app on port \(listenTextPort)."
    }
    
    var receiverTitle: String {
        isRunning
             ? "Open the iPhone app and send video to \(addressText)."
             : "Turn on the receiver first, then connect from the iPhone app on the same Wi-Fi network or nearby."
    }

    var previewSubtitle: String {
        if !isPreviewVisible {
            return "Show the preview when you want to verify framing or confirm the incoming feed."
        }

        if connectionReady {
            return "The decoded feed below is what the virtual camera is receiving right now."
        }

        if isRunning {
            return "The receiver is ready. Start streaming from the iPhone to see video here."
        }

        return "This preview will wake up as soon as the Mac receiver is running and the iPhone connects."
    }

    var streamSummary: String {
        if connectionReady {
            return "Live"
        }

        if listenerReady {
            return "Waiting"
        }

        return "Idle"
    }

    var menuBarLabelText: String {
        if connectionReady {
            return "Live"
        }

        if isRunning {
            return "Waiting"
        }

        return "Idle"
    }

    var menuBarSystemImage: String {
        if connectionReady {
            return "video.fill"
        }

        if isRunning {
            return "dot.radiowaves.left.and.right"
        }

        return "video.slash"
    }

    var menuBarStatusText: String {
        if connectionReady {
            return "Streaming is active"
        }

        if listenerReady {
            return "Receiver is waiting for iPhone"
        }

        return "Receiver is stopped"
    }

    var overallStatusTitle: String {
        if connectionReady {
            return "Live Session"
        }

        if listenerReady {
            return "Waiting for iPhone"
        }

        if installerHealthy {
            return "Ready to Listen"
        }

        return "Setup Needed"
    }

    var overallStatusMessage: String {
        if connectionReady {
            return "The Mac is receiving frames and the preview is live."
        }

        if listenerReady {
            return "The receiver is listening. Open the iPhone app and start streaming."
        }

        if installerHealthy {
            return "The virtual camera is prepared. Start the receiver when you are ready."
        }

        return "Move the app to `/Applications`, install the camera, then start the receiver."
    }

    var overallStatusIcon: String {
        if connectionReady {
            return "video.fill"
        }

        if listenerReady {
            return "dot.radiowaves.left.and.right"
        }

        if installerHealthy {
            return "checkmark.shield.fill"
        }

        return "wrench.and.screwdriver.fill"
    }

    func refreshNetworkAddresses() {
        networkAddressTask = .init {
            await refreshNetworkAddresses()
        }
    }
    
    func refreshNetworkAddresses() async {
        let value = await ipProvider.getIPv4Addresses()
        await MainActor.run { [weak self] in
            guard let self, !Task.isCancelled else {
                return
            }
            self.networkAddresses = value
        }
    }

    func showPreview() {
        isPreviewVisible = true
    }

    func hidePreview() {
        isPreviewVisible = false
    }

    func togglePreview() {
        isPreviewVisible.toggle()
    }

    func toggleServer() {
        isRunning ? stopServer() : startServer()
    }

    func startServer() {
        refreshNetworkAddresses()
        
        guard !isRunning else {
            return
        }

        manager.start(port: listenPort)
        isRunning = true
    }

    func stopServer() {
        guard isRunning else {
            return
        }

        manager.stop()
        isRunning = false
        connectionStatus = "Waiting for Listener"
    }
    
    func scheduleDetectProperties() {
        guard scheduleTask == nil, !detectedProperties else {
            return
        }
        
        scheduleTask = Task {
            let result = try? detectProperties()
            handleDetectPropertiesCall(failed: result != true)
        }
    }
    
    private func handleDetectPropertiesCall(failed: Bool) {
        guard failed else {
            return
        }
        
        scheduleTask = nil
        detectedProperties = true
    }
    
    private func detectProperties() throws -> Bool {
        try installer.detectProperties()
    }

    func installCamera() {
        _ = try? installer.activate()
    }

    func uninstallCamera() {
        _ = try? installer.deactivate()
    }
    
    var listenTextPort: String {
        "\(Int(listenPort))"
    }
    
    var listenerTopTitle: String {
        isRunning ? "Listening on \(listenTextPort)" : "Listener stopped"
    }
    
    var listenerTopSystemImage: String {
        isRunning ? "dot.radiowaves.left.and.right" : "pause.circle"
    }
    
    var addressText: String {
        "\(primaryAddressForConnection):\(listenTextPort)"
    }

    /// Bonjour name iPhones connect to.
    var receiverName: String {
        advertisedServiceName ?? manager.preferredServiceName
    }

    /// Shows a single-use QR code that lets one iPhone pair within `PairingAuthority.pairingWindow`.
    func beginPairing() {
        startServer()
        let token = manager.pairingAuthority.beginPairing()
        pairingInvitation = PairingInvitation(
            fingerprint: manager.certificateFingerprint,
            token: token,
            serviceName: receiverName
        )
        pairingExpiryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(PairingAuthority.pairingWindow))
            guard !Task.isCancelled else { return }
            self?.endPairing()
        }
    }

    func endPairing() {
        pairingExpiryTask = nil
        manager.pairingAuthority.cancelPairing()
        pairingInvitation = nil
    }

    func removePairedClient(_ client: PairedClient) {
        manager.pairingAuthority.remove(clientID: client.id)
    }

    /// Shows the current (or last) recording in Finder, or the recordings folder.
    func revealRecordings() {
        if let fileURL = recordingStatus.fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
            NSWorkspace.shared.activateFileViewerSelecting([fileURL.resolvingSymlinksInPath()])
        } else {
            let directory = RecordingController.recordingsDirectory
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            NSWorkspace.shared.open(directory.resolvingSymlinksInPath())
        }
    }

    /// Asks for the Homebrew folder (or a self-contained ffmpeg file), then checks its ffmpeg.
    func chooseFFmpeg() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        // The sandbox can't look there before the user picks it, so go by the Mac's architecture.
        #if arch(arm64)
        let homebrew = "/opt/homebrew"
        #else
        let homebrew = "/usr/local"
        #endif
        panel.directoryURL = URL(fileURLWithPath: homebrew, isDirectory: true)
        panel.message = "Choose your Homebrew folder (\(homebrew)) so Cam2Mac can run its ffmpeg. "
            + "Cam2Mac only reads it."
        panel.prompt = "Use This Folder"
        guard panel.runModal() == .OK, let location = panel.url else { return }
        guard FFmpegLocationStore.executable(in: location) != nil else {
            ffmpegCapabilities = nil
            ffmpegDescription = "No ffmpeg in \(location.path)/bin: install it with `brew install ffmpeg`"
            return
        }
        do {
            try FFmpegLocationStore.save(location, defaults: defaults)
        } catch {
            ffmpegCapabilities = nil
            ffmpegDescription = "Can't keep access to \(location.path): \(error.localizedDescription)"
            return
        }
        manager.recording.ffmpegExecutable = FFmpegLocationStore.resolve(defaults: defaults)
        checkFFmpeg(refresh: true)
    }

    /// Checks what the chosen FFmpeg can do; `refresh` probes again (e.g. after reinstalling it).
    func checkFFmpeg(refresh: Bool = false) {
        guard let executable = manager.recording.ffmpegExecutable else {
            ffmpegCapabilities = nil
            let wasChosen = defaults.data(forKey: FFmpegLocationStore.defaultsKey) != nil
            ffmpegDescription = wasChosen ? RecordingController.describe(.notFound) : "Not chosen"
            return
        }
        ffmpegDescription = "Checking…"
        ffmpegCheckTask = Task { [weak self, recording = manager.recording] in
            let result: Result<FFmpegCapabilities, FFmpegProbeError>
            do throws(FFmpegProbeError) {
                result = .success(try await recording.probeFFmpeg(executable, refresh: refresh))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self else { return }
            switch result {
            case .success(let capabilities):
                ffmpegCapabilities = capabilities
                ffmpegDescription = capabilities.version
            case .failure(let error):
                ffmpegCapabilities = nil
                ffmpegDescription = RecordingController.describe(error)
            }
        }
    }

    private func updateRecordingSettings(_ change: (inout RecordingSettings) -> Void) {
        var settings = manager.recording.settings
        change(&settings)
        manager.recording.settings = settings
        defaults.set(try? JSONEncoder().encode(settings), forKey: Constants.recordingSettings)
    }

    func copyHLSURL() {
        pasteboard.clearContents()
        pasteboard.setString(hlsURL, forType: .string)
    }

    func copyConnectionAddress() {
        pasteboard.clearContents()
        pasteboard.setString(addressText, forType: .string)
    }

    private func bind() {
        checkFFmpeg()
        recordingStatusTask = Task { [weak self, updates = manager.recording.statusUpdates] in
            for await status in updates {
                self?.recordingStatus = status
            }
        }

        manager.listenerStatusPublisher
            .sink { [unowned self] value in
                self.listenerStatus = value
            }
            .store(in: &cancellables)

        manager.connectionStateLastPublisher
            .sink { [unowned self] value in
                self.connectionStatus = value
            }
            .store(in: &cancellables)
        
        manager.audioLevelPublisher
            .sink { [unowned self] level in
                if (level == nil) != (self.microphoneLevel == nil) {
                    // Audio started or stopped: a good moment to notice an install or removal.
                    self.isMicrophoneDriverInstalled = MicrophoneFeed.isDriverInstalled
                }
                self.microphoneLevel = level
            }
            .store(in: &cancellables)

        manager.advertisedServiceNamePublisher
            .sink { [unowned self] name in
                self.advertisedServiceName = name
            }
            .store(in: &cancellables)

        manager.pairedClientsPublisher
            .sink { [unowned self] clients in
                let didPairNewClient = clients.contains { client in
                    !self.pairedClients.contains { $0.id == client.id && $0.pairedAt == client.pairedAt }
                }
                self.pairedClients = clients
                if didPairNewClient, self.pairingInvitation != nil {
                    self.endPairing()
                }
            }
            .store(in: &cancellables)

        installer.detectedPropertiesSubject.sink { [unowned self] detectedProperties in
            self.detectedProperties = detectedProperties
            self.scheduleTask = nil
        }.store(in: &cancellables)
    }
    
    func provideQuickSetupViewModel() -> QuickSetupViewModel {
        let shouldAnimate = !animatedHelp
        let viewModel = QuickSetupViewModel(shouldAnimate: shouldAnimate)
        if shouldAnimate {
            viewModel.stepsShownPublisher.sink { [weak self] in
                self?.animatedHelp = true
            }.store(in: &cancellables)
        }
        return viewModel
    }
    
    private func unbind() {
        cancellables.removeAll()
    }
    
    isolated
    deinit {
        networkAddressTask = nil
        pairingExpiryTask = nil
        recordingStatusTask = nil
        ffmpegCheckTask = nil
        unbind()
    }
}
