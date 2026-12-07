//
//  SampleBufferRendererBridge.swift
//  FrontCameraContinuation
//
//  Created by OpenAI Codex on 27/05/2026.
//

import Dispatch
@preconcurrency import AVFoundation
import Combine

final class SampleBufferRendererBridge {
    var cancellable: AnyCancellable?
    let renderQueue: DispatchQueue
    
    init(queueLabel: String) {
        self.renderQueue = .init(label: queueLabel)
    }

    func bind(frameProvider: any PreviewDecodedFrameProvidable,
              renderer: AVSampleBufferVideoRenderer?) {
        cancellable = renderer.flatMap { Self.makeBinding(frameProvider: frameProvider,
                                                          renderer: $0,
                                                          renderQueue: renderQueue) }
    }

    nonisolated private static func makeBinding(frameProvider: any PreviewDecodedFrameProvidable,
                                                renderer: AVSampleBufferVideoRenderer,
                                                renderQueue: DispatchQueue) -> AnyCancellable {
        return frameProvider.decodedFrameSubject()
            .buffer(size: 1, prefetch: .byRequest, whenFull: .dropOldest)
            .receive(on: renderQueue)
            .sink { [weak renderer] sampleBuffer in
                guard let renderer else {
                    return
                }
                // The system can interrupt the renderer while the app is in the background; it then fails and
                // ignores frames until it is flushed (a reported blank preview after returning to the app).
                if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                    debugPrint("⚠️ Preview renderer needed a flush:", renderer.error.map { "\($0)" } ?? "no error")
                    renderer.flush()
                }
                guard renderer.isReadyForMoreMediaData else {
                    return
                }
                renderer.enqueue(sampleBuffer)
            }
    }
    
    func unbind() {
        cancellable = nil
    }
}

open class SampleBufferRendererCoodinator: NSObject {
    let bridge: SampleBufferRendererBridge
    
    init(queueLabel: String) {
        bridge = .init(queueLabel: queueLabel)
        super.init()
    }
    
    func unbind() {
        bridge.unbind()
    }
    
    func bind(frameProvider: any PreviewDecodedFrameProvidable,
              renderer: AVSampleBufferVideoRenderer?) {
        bridge.bind(frameProvider: frameProvider,
                    renderer: renderer)
    }
}
