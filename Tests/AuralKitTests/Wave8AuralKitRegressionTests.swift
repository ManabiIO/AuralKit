import AVFoundation
import Testing
@testable import AuralKit

@Suite("Wave 8 AuralKit Regressions")
struct Wave8AuralKitRegressionTests {
    private func makePCMBuffer(format: AVAudioFormat, frames: AVAudioFrameCount, sampleValue: Float) throws -> AVAudioPCMBuffer {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channel = try #require(buffer.floatChannelData?[0])
        for i in 0..<Int(frames) {
            channel[i] = sampleValue
        }
        return buffer
    }

    // AK-1: BufferConverter.reset() clears cached converter state.
    @Test("BufferConverter.reset clears cached converter state")
    func bufferConverterResetClearsState() throws {
        let sourceFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let targetFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let converter = BufferConverter()
        let first = try makePCMBuffer(format: sourceFormat, frames: 1_024, sampleValue: 0.75)
        let second = try makePCMBuffer(format: sourceFormat, frames: 1_024, sampleValue: 0.25)

        _ = try converter.convertBuffer(first, to: targetFormat)
        converter.reset()
        let actual = try converter.convertBuffer(second, to: targetFormat)
        let expected = try BufferConverter().convertBuffer(second, to: targetFormat)
        #expect(actual.frameLength == expected.frameLength)
        let actualSamples = try #require(actual.floatChannelData?[0])
        let expectedSamples = try #require(expected.floatChannelData?[0])
        for i in 0..<Int(expected.frameLength) {
            #expect(actualSamples[i] == expectedSamples[i])
        }
    }

    // AK-2: AudioProcessingActor.reset() clears cached converter and inputFormat.
    @Test("AudioProcessingActor.reset clears cached converter and input format")
    func audioProcessingActorResetClearsState() async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        let sourceFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let targetFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let actor = AudioProcessingActor()
        let first = try makePCMBuffer(format: sourceFormat, frames: 1_024, sampleValue: 0.8)
        let second = try makePCMBuffer(format: sourceFormat, frames: 1_024, sampleValue: 0.2)

        _ = try await actor.convertBuffer(from: .init(buffer: first), analyzerFormat: targetFormat)
        await actor.reset()
        let actual = try await actor.convertBuffer(from: .init(buffer: second), analyzerFormat: targetFormat)
        let expected = try BufferConverter().convertBuffer(second, to: targetFormat)
        #expect(actual.buffer.frameLength == expected.frameLength)
        let actualSamples = try #require(actual.buffer.floatChannelData?[0])
        let expectedSamples = try #require(expected.floatChannelData?[0])
        for i in 0..<Int(expected.frameLength) {
            #expect(actualSamples[i] == expectedSamples[i])
        }
    }

    private func expectInvalidAudioDataType(_ body: () throws -> Void) {
        do {
            try body()
            Issue.record("Expected SpeechSessionError.invalidAudioDataType")
        } catch SpeechSessionError.invalidAudioDataType {
            // Expected.
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    // AK-3: validatedMicrophoneTapFormat and nativeTapBufferSize reject invalid/overflowing values.
    @Test("validatedMicrophoneTapFormat and nativeTapBufferSize validate inputs")
    @MainActor
    func microphoneTapValidation() throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        let valid = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let accepted = try SpeechSession.validatedMicrophoneTapFormat(valid)
        #expect(accepted.sampleRate == 48_000)

        for badRate in [0.0, -44_100.0, .nan, .infinity, -.infinity] {
            if let badFormat = AVAudioFormat(standardFormatWithSampleRate: badRate, channels: 1) {
                expectInvalidAudioDataType {
                    _ = try SpeechSession.validatedMicrophoneTapFormat(badFormat)
                }
            }
            expectInvalidAudioDataType {
                _ = try SpeechSession.nativeTapBufferSize(forSampleRate: badRate)
            }
        }
        expectInvalidAudioDataType {
            _ = try SpeechSession.nativeTapBufferSize(forSampleRate: Double(AVAudioFrameCount.max) * 100)
        }
        #expect(try SpeechSession.nativeTapBufferSize(forSampleRate: 48_000) == 4_800)
        #expect(try SpeechSession.nativeTapBufferSize(forSampleRate: 44_100) == 4_410)
        #expect(try SpeechSession.nativeTapBufferSize(forSampleRate: 1) == 1)
    }

    // AK-4: SpeechSession.reset() closes microphoneInput before tearing down engine.
    @Test("SpeechSession.reset closes active microphone input")
    @MainActor
    func resetClosesMicrophoneInput() async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        let session = SpeechSession(locale: Locale(identifier: "en-US"))
        let run = LiveTranscriptionRun()
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let ingress = MicrophoneAudioIngress(
            format: format,
            deliver: { _ in },
            onError: { _ in }
        )
        run.microphoneInput = ingress
        session.liveTranscription = run
        session.isAudioStreaming = false

        try await session.reset()
        #expect(run.microphoneInput == nil)
    }
}
