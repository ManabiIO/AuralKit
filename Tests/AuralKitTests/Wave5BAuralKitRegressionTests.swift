import AVFoundation
import CoreMedia
import Testing
@testable import AuralKit

@Suite("Wave 5B AuralKit Regressions")
struct Wave5BAuralKitRegressionTests {
    private func expectConversionBufferCreationFailed(_ body: () throws -> Void) {
        do {
            try body()
            Issue.record("Expected SpeechSessionError.conversionBufferCreationFailed")
        } catch SpeechSessionError.conversionBufferCreationFailed {
            // Expected
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    private func makePCMBuffer(format: AVAudioFormat, frames: AVAudioFrameCount, sampleValue: Float) throws -> AVAudioPCMBuffer {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channel = try #require(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) {
            channel[i] = sampleValue
        }
        return buffer
    }

    @Test("outputFrameCapacity rejects invalid sample rates and overflow")
    func outputFrameCapacityValidation() throws {
        expectConversionBufferCreationFailed {
            _ = try BufferConverter.outputFrameCapacity(inputFrameLength: 1024, inputSampleRate: 0, outputSampleRate: 16_000)
        }
        expectConversionBufferCreationFailed {
            _ = try BufferConverter.outputFrameCapacity(inputFrameLength: 1024, inputSampleRate: -44_100, outputSampleRate: 16_000)
        }
        expectConversionBufferCreationFailed {
            _ = try BufferConverter.outputFrameCapacity(inputFrameLength: 1024, inputSampleRate: .nan, outputSampleRate: 16_000)
        }
        expectConversionBufferCreationFailed {
            _ = try BufferConverter.outputFrameCapacity(inputFrameLength: 1024, inputSampleRate: 44_100, outputSampleRate: .infinity)
        }
        expectConversionBufferCreationFailed {
            _ = try BufferConverter.outputFrameCapacity(inputFrameLength: UInt32.max, inputSampleRate: 8_000, outputSampleRate: 48_000)
        }

        #expect(try BufferConverter.outputFrameCapacity(inputFrameLength: 0, inputSampleRate: 44_100, outputSampleRate: 16_000) == 0)
        let expected = AVAudioFrameCount((Double(1024) * (16_000.0 / 44_100.0)).rounded(.up))
        #expect(try BufferConverter.outputFrameCapacity(inputFrameLength: 1024, inputSampleRate: 44_100, outputSampleRate: 16_000) == expected)
    }

    @Test("Passthrough clears cached converter state before resuming resampling")
    func converterResetsStateAcrossPassthrough() throws {
        let format44 = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let target16 = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let reused = BufferConverter()
        let src1 = try makePCMBuffer(format: format44, frames: 1_024, sampleValue: 0.75)
        let passthroughInput = try makePCMBuffer(format: target16, frames: 512, sampleValue: -0.5)
        let src2 = try makePCMBuffer(format: format44, frames: 1_024, sampleValue: 0.25)

        _ = try reused.convertBuffer(src1, to: target16)
        let passthrough = try reused.convertBuffer(passthroughInput, to: target16)
        #expect(passthrough === passthroughInput)

        let afterPassthrough = try reused.convertBuffer(src2, to: target16)
        let fresh = try BufferConverter().convertBuffer(src2, to: target16)
        #expect(afterPassthrough.format == target16)
        #expect(afterPassthrough.frameLength == fresh.frameLength)
        let reusedSamples = try #require(afterPassthrough.floatChannelData?[0])
        let freshSamples = try #require(fresh.floatChannelData?[0])
        for i in 0..<Int(fresh.frameLength) {
            #expect(reusedSamples[i] == freshSamples[i])
        }
    }

    @Test("validatedScreenCaptureFrameCount rejects negative and overflowing counts")
    func screenCaptureFrameCountValidation() throws {
        expectConversionBufferCreationFailed {
            _ = try validatedScreenCaptureFrameCount(-1)
        }
        expectConversionBufferCreationFailed {
            _ = try validatedScreenCaptureFrameCount(CMItemCount(AVAudioFrameCount.max) + 1)
        }
        #expect(try validatedScreenCaptureFrameCount(0) == 0)
        #expect(try validatedScreenCaptureFrameCount(1024) == 1024)
    }
}
