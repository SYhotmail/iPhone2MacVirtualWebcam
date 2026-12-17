@preconcurrency import AVFAudio
import CoreMedia
import os

/// Turns the phone's bursty audio into a continuous 48 kHz mono 16-bit stream for the encoder.
///
/// WebRTC hands out 10 ms buffers when the phone sends audio, and nothing when it has no microphone. The encoder
/// takes fixed-size chunks on its own clock: queued phone samples first, silence for the rest, so the audio track
/// never has gaps. Past `maximumFrames` the oldest samples are dropped (the phone's clock running ahead).
public final class AudioPump: Sendable {
    public static let sampleRate = 48_000.0

    private let maximumFrames: Int
    private let samples = OSAllocatedUnfairLock(initialState: [Int16]())
    private let format: CMAudioFormatDescription

    public init(maximumFrames: Int = 24_000) {
        self.maximumFrames = maximumFrames
        var description = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &description, layoutSize: 0, layout: nil,
                                       magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        self.format = format!
    }

    /// Queues decoded phone audio: 48 kHz Int16 or Float32 (the first channel); other rates are ignored.
    public func enqueue(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format.sampleRate == Self.sampleRate else { return }
        let count = Int(buffer.frameLength)
        let converted: [Int16]
        if let channel = buffer.int16ChannelData?[0] {
            converted = Array(UnsafeBufferPointer(start: channel, count: count))
        } else if let channel = buffer.floatChannelData?[0] {
            converted = (0..<count).map { Int16(max(-1, min(1, channel[$0])) * Float(Int16.max)) }
        } else {
            return
        }
        samples.withLock { queued in
            queued.append(contentsOf: converted)
            if queued.count > maximumFrames {
                queued.removeFirst(queued.count - maximumFrames)
            }
        }
    }

    /// Exactly `frameCount` frames at `presentationTime`: queued samples first, then silence.
    public func take(frameCount: Int, presentationTime: CMTime) -> CMSampleBuffer? {
        var chunk = samples.withLock { queued in
            let available = min(frameCount, queued.count)
            defer { queued.removeFirst(available) }
            return Array(queued[0..<available])
        }
        chunk.append(contentsOf: repeatElement(0, count: frameCount - chunk.count))
        let length = frameCount * 2
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: length,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let block,
              chunk.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                                                    offsetIntoDestination: 0, dataLength: length) }) == noErr
        else {
            return nil
        }
        var sampleBuffer: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: frameCount, presentationTimeStamp: presentationTime,
            packetDescriptions: nil, sampleBufferOut: &sampleBuffer
        ) == noErr else {
            return nil
        }
        return sampleBuffer
    }
}
