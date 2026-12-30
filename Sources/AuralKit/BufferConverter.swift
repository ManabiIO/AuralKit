@preconcurrency import AVFoundation

// MARK: - Buffer Converter (from Apple's sample)

class BufferConverter: @unchecked Sendable {
    private var converter: AVAudioConverter?

    func reset() {
        converter = nil
    }

    static func outputFrameCapacity(
        inputFrameLength: AVAudioFrameCount,
        inputSampleRate: Double,
        outputSampleRate: Double
    ) throws -> AVAudioFrameCount {
        guard inputSampleRate.isFinite, inputSampleRate > 0,
              outputSampleRate.isFinite, outputSampleRate > 0 else {
            throw SpeechSessionError.conversionBufferCreationFailed
        }
        let sampleRateRatio = outputSampleRate / inputSampleRate
        let scaled = (Double(inputFrameLength) * sampleRateRatio).rounded(.up)
        guard scaled.isFinite, scaled >= 0, scaled <= Double(AVAudioFrameCount.max) else {
            throw SpeechSessionError.conversionBufferCreationFailed
        }
        return AVAudioFrameCount(scaled)
    }

    func convertBuffer(_ buffer: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let inputFormat = buffer.format
        guard inputFormat != format else {
            converter = nil
            return buffer
        }

        // Recreate the converter when either side of the conversion changes; feeding a buffer
        // whose format differs from the converter's input format is invalid (e.g. after an
        // audio route or device change alters the capture format mid-session).
        if converter == nil || converter?.outputFormat != format || converter?.inputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: format)
            // Sacrifice quality of first samples to avoid timestamp drift from source
            converter?.primeMethod = .none
        }

        guard let converter else {
            throw SpeechSessionError.bufferConverterCreationFailed
        }

        if buffer.frameLength == 0 {
            guard let emptyBuffer = AVAudioPCMBuffer(
                pcmFormat: converter.outputFormat,
                frameCapacity: 0
            ) else {
                throw SpeechSessionError.conversionBufferCreationFailed
            }
            emptyBuffer.frameLength = 0
            return emptyBuffer
        }

        let frameCapacity = try Self.outputFrameCapacity(
            inputFrameLength: buffer.frameLength,
            inputSampleRate: converter.inputFormat.sampleRate,
            outputSampleRate: converter.outputFormat.sampleRate
        )
        guard let conversionBuffer = AVAudioPCMBuffer(
            pcmFormat: converter.outputFormat,
            frameCapacity: frameCapacity
        ) else {
            throw SpeechSessionError.conversionBufferCreationFailed
        }

        var nsError: NSError?

        final class BufferState: @unchecked Sendable {
            var processed = false
        }
        let bufferState = BufferState()

        let status = converter.convert(to: conversionBuffer, error: &nsError) { _, inputStatusPointer in
            // This closure can be called multiple times, but it only offers a single buffer.
            defer { bufferState.processed = true }
            inputStatusPointer.pointee = bufferState.processed ? .noDataNow : .haveData
            return bufferState.processed ? nil : buffer
        }

        guard status != .error else {
            throw SpeechSessionError.audioConversionFailed(nsError)
        }

        return conversionBuffer
    }
}
