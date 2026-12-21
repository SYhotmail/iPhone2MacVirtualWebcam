//
//  ServerManager.swift
//  FrontCameraContinuation
//
//  Created by Siarhei Yakushevich on 30/04/2026.
//

import AppKit
import AVFAudio
import Combine
import CoreMedia
import Foundation
import Media
import Network
import Synchronization
import Transport

nonisolated
final class ServerManager: @unchecked Sendable {
    private struct FrameProcessingState {
        var pendingSampleBuffer: CMSampleBuffer?
        var isProcessing = false
    }

    private let streamServer: FrameStreamServer
    private let sinkClient = VirtualCameraSinkClient()
    private let frameConverter = VirtualCameraSampleBufferConverter()
    private let blurProcessor = BackgroundBlurMetalRenderer()
    /// Plays the phone's microphone into the Cam2Mac Microphone driver, when installed.
    private let microphoneFeed = MicrophoneFeed()
    /// Saves and streams the effect-processed video and the phone's audio, when the user turned it on.
    let recording = RecordingController()
    private var decodedFrameCancellable: Task<Void,Never>?
    private var _sharedFrameProvider: AnyPublisher<CMSampleBuffer, Never>!
    private let processedFramePublisher = PassthroughSubject<CMSampleBuffer, Never>()
    private var mediaReceiver: MediaReceiver!
    /// Set once the current sender's first frame arrived, so the server keeps other senders out.
    private let hasMarkedStreaming = Mutex(false)
    /// The last decoded frame size, logged when it changes (WebRTC may adapt it).
    private let lastFrameSize = Mutex(CGSize.zero)
    /// Loudest phone-microphone sample since the meter last read it, and whether any audio arrived.
    private let audioMeter = Mutex((peak: Float(0), hasAudio: false))
    /// Set once the current sender's first audio buffer arrived (logged once per stream).
    private let hasLoggedAudio = Mutex(false)
    let queue = DispatchQueue(label: "videoeffect.queue")
    private let frameProcessingStateQueue = DispatchQueue(label: "server.frame-processing.state")
    private var frameProcessingState = FrameProcessingState()
    let lock = Mutex(())
    private let videoEffectLock = Mutex<VideoEffect?>(nil)

    let pairingAuthority: PairingAuthority
    /// SHA-256 of this Mac's certificate; shared with iPhones through the pairing QR code.
    let certificateFingerprint: Data
    /// Bonjour name requested for this Mac; the registered one may differ after a conflict.
    let preferredServiceName: String

    init(tlsConfiguration: TLSConfiguration = .default,
         pairingAuthority: PairingAuthority = PairingAuthority()) throws {
        let serviceName = Host.current().localizedName ?? "Cam2Mac"
        let identity = try MacIdentityStore.loadOrCreate(commonName: serviceName)
        let parameters = try tlsConfiguration.makeServerParameters(identity: identity.identity)
        self.streamServer = FrameStreamServer { port in
            return try NWListener(using: parameters, on: port)
        }
        self.pairingAuthority = pairingAuthority
        self.certificateFingerprint = identity.fingerprint
        self.preferredServiceName = serviceName
        self.mediaReceiver = MediaReceiver(
            onSignal: { [streamServer] message in
                Task { await streamServer.send(message) }
            },
            onStateChanged: { [streamServer] state in
                // The sender reconnects with a fresh session.
                guard state == .failed else { return }
                Task { await streamServer.disconnectClients() }
            },
            onFrame: { [weak self] pixelBuffer in
                self?.handleReceivedFrame(pixelBuffer)
            },
            onAudio: { [weak self] buffer in
                guard let self else { return }
                microphoneFeed.enqueue(buffer)
                recording.audio(buffer)
                let peak = buffer.peakLevel
                audioMeter.withLock { meter in
                    meter = (max(meter.peak, peak), true)
                }
                if hasLoggedAudio.withLock({ logged in defer { logged = true }; return !logged }) {
                    debugPrint("🎙️ Receiving \(Int(buffer.format.sampleRate)) Hz audio")
                }
            }
        )
    }

    private func handleReceivedFrame(_ pixelBuffer: CVPixelBuffer) {
        let isFirstFrame = hasMarkedStreaming.withLock { marked in
            defer { marked = true }
            return !marked
        }
        if isFirstFrame {
            recording.streamStarted()
            Task { await streamServer.markStreaming() }
        }
        let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        if lastFrameSize.withLock({ last in defer { last = size }; return last != size }) {
            debugPrint("🎞️ Receiving \(Int(size.width))x\(Int(size.height)) frames")
        }
        guard let sampleBuffer = SendableSampleBuffer(pixelBuffer: pixelBuffer) else { return }
        enqueueLatestDecodedFrame(sampleBuffer.value)
    }
    
    private func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        let effect = videoEffect
        let inputSampleBuffer = blurProcessor.process(sampleBuffer, effect: effect) ?? sampleBuffer
        return frameConverter.makeSampleBuffer(from: inputSampleBuffer)
    }
    
    nonisolated
    func frameProvider() -> AnyPublisher<CMSampleBuffer, Never> {
        processedFramePublisher
            .eraseToAnyPublisher()
    }

    private func setSharedFrameProvider() -> AnyPublisher<CMSampleBuffer, Never> {
        if let value = _sharedFrameProvider {
            return value
        }
        
        let sharedFrameProvider = frameProvider().buffer(size: 1, prefetch: .byRequest, whenFull: .dropOldest).eraseToAnyPublisher()
        self._sharedFrameProvider = sharedFrameProvider
        return sharedFrameProvider
    }
    
    private var sharedFrameProvider: AnyPublisher<CMSampleBuffer, Never> {
        lock.withLockIfAvailable { _ in
            setSharedFrameProvider()
        } ?? setSharedFrameProvider()
    }
    
    var listenerStatusPublisher: AnyPublisher<String, Never> {
        streamServer.state.listenerState
            .map(\.debugDescription)
            .onMainAnyPublisher()
    }
    
    var connectionStateLastPublisher: AnyPublisher<String, Never> {
        streamServer.state.connectionState
            .map(\.debugDescription)
            .onMainAnyPublisher()
    }
    
    var advertisedServiceNamePublisher: AnyPublisher<String?, Never> {
        streamServer.state.advertisedServiceName
            .onMainAnyPublisher()
    }

    var pairedClientsPublisher: AnyPublisher<[PairedClient], Never> {
        pairingAuthority.clientsSubject
            .onMainAnyPublisher()
    }

    /// The phone microphone's peak level (0...1) ten times a second; nil while no audio arrives.
    var audioLevelPublisher: AnyPublisher<Float?, Never> {
        Timer.publish(every: 0.1, on: .main, in: .common)
            .autoconnect()
            .map { [weak self] _ in
                self?.audioMeter.withLock { meter in
                    defer { meter = (0, false) }
                    return meter.hasAudio ? meter.peak : nil
                }
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    var connectedPublisher: AnyPublisher<Bool, Never> {
        streamServer.state.listenerState.combineLatest(streamServer.state.connectionState)
            .map { $0 == .ready && $1 == .ready }
            .removeDuplicates()
            .onMainAnyPublisher()
    }

    func setVideoEffect(_ effect: VideoEffect?) {
        videoEffectLock.withLock { value in
            value = effect
        }
    }
    
    var videoEffect: VideoEffect? {
        videoEffectLock.withLock { $0 }
    }

    func setBackgroundImage(_ image: NSImage?) {
        blurProcessor.setBackgroundImage(image)
    }
    
    private func bindCore(port: UInt16) {
        Task {
            await bindStreamServerCore()
        }

        decodedFrameCancellable = Task {
            guard !Task.isCancelled else {
                return
            }
            
            let stream = sharedFrameProvider
                .map { SendableSampleBuffer(value: $0) }
                .values
            
            for await bufferWrapper in stream {
                await sinkClient.enqueue(bufferWrapper)
                
                guard !Task.isCancelled else {
                    return
                }
            }
        }
    }
    
    private func bindStreamServerCore() async {
        await streamServer.setControlMessageHandler { [mediaReceiver] message in
            mediaReceiver?.handle(message)
        }

        await streamServer.setStreamUnavailableHandler { [weak self] in
            self?.handleStreamUnavailable()
        }

        await streamServer.setHelloAuthorizer { [pairingAuthority] hello in
            pairingAuthority.authorize(hello)
        }
    }
    
    func start(port: UInt16 = 9999) {
        lock.withLock { _ in
            bindCore(port: port)
        }
        Task {
            await startCore(port: port)
        }
    }
    
    private func startCore(port: UInt16) async {
        await sinkClient.start()
        do {
            try await streamServer.start(on: port, serviceName: preferredServiceName)
        } catch {
            debugPrint("❌ Receiver failed to start:", error)
        }
    }
    
    private func stopCore() async {
        await sinkClient.stop()
        await streamServer.stop()
    }
    
    private func enqueueLatestDecodedFrame(_ sampleBuffer: CMSampleBuffer) {
        var shouldStartProcessing = false
        frameProcessingStateQueue.sync {
            frameProcessingState.pendingSampleBuffer = sampleBuffer
            guard !frameProcessingState.isProcessing else {
                shouldStartProcessing = false
                return
            }
            frameProcessingState.isProcessing = true
            shouldStartProcessing = true
        }

        guard shouldStartProcessing else {
            return
        }

        queue.async { [weak self] in
            self?.drainLatestDecodedFrames()
        }
    }

    private func drainLatestDecodedFrames() {
        while let pendingSampleBuffer = takePendingDecodedFrame() {
            guard let processedSampleBuffer = processSampleBuffer(pendingSampleBuffer) else {
                continue
            }
            processedFramePublisher.send(processedSampleBuffer)
            recording.videoFrame(processedSampleBuffer)
        }
    }

    private func takePendingDecodedFrame() -> CMSampleBuffer? {
        frameProcessingStateQueue.sync {
            guard let pendingSampleBuffer = frameProcessingState.pendingSampleBuffer else {
                frameProcessingState.isProcessing = false
                return nil
            }
            frameProcessingState.pendingSampleBuffer = nil
            return pendingSampleBuffer
        }
    }

    private func clearPendingDecodedFrames() {
        frameProcessingStateQueue.sync {
            frameProcessingState.pendingSampleBuffer = nil
        }
    }

    private func handleStreamUnavailable() {
        mediaReceiver.stop()
        hasMarkedStreaming.withLock { $0 = false }
        hasLoggedAudio.withLock { $0 = false }
        microphoneFeed.stop()
        clearPendingDecodedFrames()
        recording.streamEnded()
    }
    
    func stop() {
        lock.withLock { _ in
            unbindCore()
        }
        
        mediaReceiver.stop()
        microphoneFeed.stop()
        hasLoggedAudio.withLock { $0 = false }
        Task {
            await recording.streamEnded().value
            await stopCore()
        }
    }
    
    private func unbindStreamServerCore() async {
        await streamServer.setControlMessageHandler(nil)
        await streamServer.setStreamUnavailableHandler(nil)
        await streamServer.setHelloAuthorizer(nil)
    }
    
    private func unbindCore() {
        decodedFrameCancellable?.cancel()
        clearPendingDecodedFrames()
        Task {
            await unbindStreamServerCore()
        }
    }
}

extension ServerManager: PreviewDecodedFrameProvidable {
    nonisolated func decodedFrameSubject() -> AnyPublisher<CMSampleBuffer, Never> {
        sharedFrameProvider
    }
}
