//
//  CameraStreamer.swift
//  FrontCameraContinuation
//
//  Created by Siarhei Yakushevich on 16/04/2026.
//


@preconcurrency import AVFoundation
import UIKit
import Combine
import Media
import Transport

nonisolated
final class CameraStreamer: NSObject, @unchecked Sendable, AVCaptureVideoDataOutputSampleBufferDelegate {
    typealias ConnectionStatus = FrameStreamClient.Status

    private let captureSessionManager = CaptureSessionManager()
    private let streamClient: FrameStreamClient
    private var mediaSender: MediaSender!
    private let reconnectQueue = DispatchQueue(label: "camera.streamer.reconnect", qos: .utility)
    private var reconnectWorkItem: DispatchWorkItem? {
        didSet {
            guard let oldValue, oldValue !== reconnectWorkItem else {
                return
            }
            oldValue.cancel()
        }
    }
    private let sampleBufferPublisher = PassthroughSubject<CMSampleBuffer, Never>()
    private var shouldAutoResume = false
    let isConnectedPublisher = CurrentValueSubject<Bool, Never>(false)
    let connectionStatusPublisher = CurrentValueSubject<ConnectionStatus, Never>(.idle)
    let isStreamingRequestedPublisher = CurrentValueSubject<Bool, Never>(false)

    /// Sends silence instead of the microphone; kept across sessions.
    var isMicrophoneMuted: Bool {
        get { mediaSender.isMicrophoneMuted }
        set { mediaSender.isMicrophoneMuted = newValue }
    }

    /// Without microphone access the offer carries video only.
    static var hasMicrophoneAccess: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    var session: AVCaptureSession {
        captureSessionManager.session
    }

    init(tlsConfiguration: TLSConfiguration = .default) throws {
        let streamClient = FrameStreamClient(transport: tlsConfiguration.transport)
        self.streamClient = streamClient
        super.init()
        // Signaling for the WebRTC session rides on the paired control stream.
        mediaSender = MediaSender(
            onSignal: { message in
                Task { await streamClient.send(message) }
            },
            onStateChanged: { [weak self] state in
                // ICE failed or never connected: reconnect the control stream and offer again.
                if state == .failed {
                    self?.handleConnectionFailure()
                }
            }
        )
        bind()
    }

    private func bind() {
        bindConnectionManager()
        
        bindCaptureSessionManager()
    }
    
    private func bindConnectionManager() {
        Task { [weak self] in
            guard let self else {
                return
            }

            await streamClient.setConnectivityChangedHandler { [weak self] isConnected in
                self?.isConnectedPublisher.value = isConnected
            }
            await streamClient.setControlMessageHandler { [weak self] message in
                self?.mediaSender.handle(message)
            }
            await streamClient.setStatusChangedHandler { [weak self] status in
                self?.connectionStatusPublisher.value = status
                switch status {
                case .connected:
                    self?.mediaSender.start(sendsAudio: Self.hasMicrophoneAccess)
                case .failed:
                    self?.handleConnectionFailure()
                case .idle, .connecting, .rejected:
                    self?.mediaSender.stop()
                }
            }
        }
    }
    
    private func bindCaptureSessionManager() {
        captureSessionManager.onSessionInterrupted = { [weak self] reason in
            self?.handleSessionInterrupted(reason)
        }
        captureSessionManager.onSessionInterruptionEnded = { [weak self] in
            self?.handleSessionInterruptionEnded()
        }
        captureSessionManager.onSessionRuntimeError = { [weak self] error in
            self?.handleSessionRuntimeError(error)
        }
    }

    @discardableResult
    func preparePreview(position: AVCaptureDevice.Position, preset: AVCaptureSession.Preset) -> Bool {
        do {
            try captureSessionManager.configure(position: position, preset: preset, delegate: self)
            return true
        } catch {
            debugPrint(error)
            return false
        }
    }

    func startStreaming(to destination: FrameStreamClient.Destination, position: AVCaptureDevice.Position, preset: AVCaptureSession.Preset) -> Bool {
        shouldAutoResume = true
        isStreamingRequestedPublisher.value = true
        cancelPendingReconnect()

        Task {
            // Asks once, before the first offer, so the first session already carries audio.
            if AVAudioApplication.shared.recordPermission == .undetermined {
                _ = await AVAudioApplication.requestRecordPermission()
            }
            await streamClient.connect(to: destination)
        }
        return preparePreview(position: position, preset: preset)
    }
    
    /// Releases the camera so another capture client (the pairing scanner) can use it.
    func stopCapture() {
        captureSessionManager.stopRunning()
    }

    private func stopMedia() {
        mediaSender.stop()
    }

    func stopStreaming() {
        shouldAutoResume = false
        isStreamingRequestedPublisher.value = false
        cancelPendingReconnect()
        disconnect()
    }

    private func handleSessionInterrupted(_ reason: AVCaptureSession.InterruptionReason?) {
        if let reason {
            debugPrint("Capture session interrupted: \(reason)")
        } else {
            debugPrint("Capture session interrupted")
        }

        guard shouldAutoResume else { return }
        disconnect()
    }

    private func handleSessionInterruptionEnded() {
        debugPrint("Capture session interruption ended")
        restartStreamingAfterCaptureRecovery()
    }

    private func handleSessionRuntimeError(_ error: Error?) {
        debugPrint("Capture session runtime error: \(String(describing: error))")
        guard shouldAutoResume else { return }
        
        stopStreaming()
    }
    
    private func scheduleToReconnect() {
        Task {
            _ = await streamClient.reconnect()
        }
    }

    private func restartStreamingAfterCaptureRecovery() {
        guard shouldAutoResume else { return }

        cancelPendingReconnect()
        stopMedia()
        scheduleToReconnect()

        try? captureSessionManager.reconfigureCurrent(delegate: self)
    }
    
    private func disconnect() {
        stopMedia()
        Task {
            await streamClient.disconnect()
        }
    }

    private func handleConnectionFailure() {
        guard shouldAutoResume else { return }
        stopMedia()
        Task {
            await streamClient.disconnectPreservingStatus()
        }
        scheduleReconnect()
    }

    private func scheduleReconnect() {
        guard shouldAutoResume else { return }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.shouldAutoResume else {
                return
            }

            scheduleToReconnect()
        }
        reconnectWorkItem = workItem
        reconnectQueue.asyncAfter(deadline: .now() + 1.5, execute: workItem)
    }

    private func cancelPendingReconnect() {
        reconnectWorkItem = nil
    }

    private func stopCaptureAndConnection() {
        captureSessionManager.stopRunning()
        disconnect()
    }

    // MARK: - Capture delegate
    nonisolated
    func captureOutput(_ output: AVCaptureOutput,
                       didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        sampleBufferPublisher.send(sampleBuffer)
        guard shouldAutoResume, let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        mediaSender.push(imageBuffer, timestampNs: Int64(CMTimeGetSeconds(timestamp) * 1_000_000_000))
    }
}

// MARK: - CameraStreamer.PreviewDecodedFrameProvidable
extension CameraStreamer: PreviewDecodedFrameProvidable {
    nonisolated func decodedFrameSubject() -> AnyPublisher<CMSampleBuffer, Never> {
        sampleBufferPublisher.eraseToAnyPublisher()
    }
}
