import AVFAudio
import CoreMedia
import Testing
@testable import Recording

@Suite("Audio pump")
struct AudioPumpTests {
    private let pts = CMTime(value: 4_800, timescale: 48_000)

    @Test func takePadsWithSilence() throws {
        let buffer = try #require(AudioPump().take(frameCount: 480, presentationTime: pts))
        #expect(samples(of: buffer) == [Int16](repeating: 0, count: 480))
        #expect(CMSampleBufferGetPresentationTimeStamp(buffer) == pts)
        let format = try #require(CMSampleBufferGetFormatDescription(buffer)
            .flatMap(CMAudioFormatDescriptionGetStreamBasicDescription)?.pointee)
        #expect(format.mSampleRate == 48_000 && format.mChannelsPerFrame == 1 && format.mBitsPerChannel == 16)
    }

    @Test func takeReturnsQueuedSamplesFirst() throws {
        let pump = AudioPump()
        pump.enqueue(int16Buffer([1, 2, 3]))
        #expect(samples(of: try #require(pump.take(frameCount: 4, presentationTime: pts))) == [1, 2, 3, 0])
        #expect(samples(of: try #require(pump.take(frameCount: 2, presentationTime: pts))) == [0, 0])
    }

    @Test func convertsFloat() throws {
        let pump = AudioPump()
        pump.enqueue(floatBuffer([0.5, -1]))
        let result = samples(of: try #require(pump.take(frameCount: 2, presentationTime: pts)))
        #expect((16_383...16_384).contains(result[0]))
        #expect(result[1] == -Int16.max)
    }

    @Test func dropsOldestPastMaximum() throws {
        let pump = AudioPump(maximumFrames: 4)
        pump.enqueue(int16Buffer([1, 2, 3, 4, 5, 6]))
        #expect(samples(of: try #require(pump.take(frameCount: 4, presentationTime: pts))) == [3, 4, 5, 6])
    }

    @Test func ignoresOtherSampleRates() throws {
        let pump = AudioPump()
        pump.enqueue(int16Buffer([7], sampleRate: 44_100))
        #expect(samples(of: try #require(pump.take(frameCount: 1, presentationTime: pts))) == [0])
    }

    private func int16Buffer(_ values: [Int16], sampleRate: Double = 48_000) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: sampleRate, channels: 1, interleaved: false)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count))!
        buffer.frameLength = AVAudioFrameCount(values.count)
        for (index, value) in values.enumerated() { buffer.int16ChannelData![0][index] = value }
        return buffer
    }

    private func floatBuffer(_ values: [Float]) -> AVAudioPCMBuffer {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(values.count))!
        buffer.frameLength = AVAudioFrameCount(values.count)
        for (index, value) in values.enumerated() { buffer.floatChannelData![0][index] = value }
        return buffer
    }

    private func samples(of buffer: CMSampleBuffer) -> [Int16] {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return [] }
        var data = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
        data.withUnsafeMutableBytes { bytes in
            _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
        }
        return data
    }
}
