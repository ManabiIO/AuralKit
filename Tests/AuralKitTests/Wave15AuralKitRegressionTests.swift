import AVFoundation
import CoreMedia
import Foundation
import Speech
import Testing
@testable import AuralKit

private actor Wave15HeldDetectorSource {
    private var continuation: CheckedContinuation<Bool?, Error>?
    private var finished = false
    private let entered = AsyncStream<Void>.makeStream()

    func waitForConsumer() async throws {
        var iterator = entered.stream.makeAsyncIterator()
        guard await iterator.next() != nil else { throw CancellationError() }
    }

    func next() async throws -> Bool? {
        guard !finished else { return nil }
        return try await withCheckedThrowingContinuation {
            continuation = $0
            entered.continuation.yield(())
            entered.continuation.finish()
        }
    }

    func finish() {
        finished = true
        continuation?.resume(returning: nil)
        continuation = nil
    }
}

private struct Wave15HeldDetectorResults: AsyncSequence, Sendable {
    typealias Element = Bool
    let source: Wave15HeldDetectorSource

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(source: source)
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        let source: Wave15HeldDetectorSource

        mutating func next() async throws -> Bool? {
            try await source.next()
        }
    }
}

private final class Wave15Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

struct Wave15AuralKitRegressionTests {
    // AK-1: BufferConverter handles 0-frame buffers without throwing paramErr (-50).
    @Test func bufferConverterHandlesZeroFrameResampling() throws {
        let source = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false
        ))
        let target = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ))
        let zeroBuffer = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 1024))
        zeroBuffer.frameLength = 0

        let converted = try BufferConverter().convertBuffer(zeroBuffer, to: target)
        #expect(converted.format == target)
        #expect(converted.frameLength == 0)
    }

    // AK-1: MicrophoneAudioIngress ignores 0-frame buffers without invoking deliver or onError.
    @Test func microphoneAudioIngressIgnoresZeroFrameBuffers() throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        let source = try #require(AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false
        ))
        let target = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ))
        let zeroBuffer = try #require(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 1024))
        zeroBuffer.frameLength = 0

        let delivered = Wave15Counter()
        let errors = Wave15Counter()
        let ingress = MicrophoneAudioIngress(
            format: target,
            deliver: { _ in delivered.increment() },
            onError: { _ in errors.increment() }
        )
        ingress.receive(zeroBuffer)
        ingress.close()
        #expect(delivered.value == 0)
        #expect(errors.value == 0)
    }

    // AK-2: ScreenCaptureAudioProcessor preserves/synthesizes channel layout for >2ch audio.
    @Test func screenCaptureAudioProcessorConvertsMultichannelPCM() async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        let target = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true
        ))
        let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_Quadraphonic))
        let source = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: true,
            channelLayout: layout
        )
        let frames = 2400
        let bytesPerFrame = Int(source.streamDescription.pointee.mBytesPerFrame)
        let byteCount = frames * bytesPerFrame
        var blockOut: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockOut
        )
        #expect(status == noErr)
        let block = try #require(blockOut)
        #expect(CMBlockBufferFillDataBytes(with: 0, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount) == noErr)
        let sample = try CMSampleBuffer(
            dataBuffer: block,
            formatDescription: source.formatDescription,
            numSamples: frames,
            sampleTimings: [CMSampleTimingInfo(
                duration: CMTime(value: 1, timescale: 48_000),
                presentationTimeStamp: .zero,
                decodeTimeStamp: .invalid
            )],
            sampleSizes: [bytesPerFrame]
        )

        let (inputs, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let errors = Wave15Counter()
        let processor = ScreenCaptureAudioProcessor(
            targetFormat: target,
            useNativeConversion: false,
            input: continuation
        ) { _ in
            errors.increment()
        }
        let streamObj = NSObject()
        let streamID = ObjectIdentifier(streamObj)
        processor.start(streamID)
        processor.queue.sync { processor.receive(sample, from: streamID) }
        _ = processor.drain(streamID)
        continuation.finish()

        var emitted = 0
        for await input in inputs {
            #expect(input.buffer.format == target)
            emitted += 1
        }
        #expect(emitted > 0)
        #expect(errors.value == 0)
        withExtendedLifetime(streamObj) {}
    }

    // AK-3: Explicit empty or non-file allowlists must fail closed instead of allowing home/temp directories.
    @Test @MainActor func fileTranscriptionOptionsEmptyAndNonFileAllowlistsFailClosed() throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        let empty = FileTranscriptionOptions(allowedDirectories: [])
        let nonFile = FileTranscriptionOptions(allowedDirectories: [URL(string: "https://example.com/audio")!])
        #expect(empty.allowedDirectories.isEmpty)
        #expect(nonFile.allowedDirectories.isEmpty)

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wave15-aural-\(UUID().uuidString).caf")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let file = try AVAudioFile(forWriting: tempURL, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        try file.write(from: buffer)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let session = SpeechSession()
        do {
            _ = try session.sanitizeAudioFileURL(tempURL, allowedDirectories: empty.allowedDirectories)
            Issue.record("Expected empty allowlist to reject temp file")
        } catch let error as SpeechSessionError {
            guard case .audioFileOutsideAllowedDirectories = error else {
                Issue.record("Unexpected SpeechSessionError: \(error)")
                return
            }
        }

        let defaultAllowed = FileTranscriptionOptions(allowedDirectories: nil)
        let validated = try session.sanitizeAudioFileURL(tempURL, allowedDirectories: defaultAllowed.allowedDirectories)
        #expect(validated == tempURL.standardizedFileURL.resolvingSymlinksInPath())
    }
}

extension FileTranscriptionTests {
    // AK-4: retireFileTranscription must cancel and await speechDetectorResultsTask before finishing.
    @Test("stop joins speechDetectorResultsTask during file transcription teardown")
    @MainActor
    func stopJoinsSpeechDetectorResultsTaskOnFileTranscription() async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        try await withFileLifecycleFixture { fixture in
            let detectorSource = Wave15HeldDetectorSource()
            var detectorStarted = false
            fixture.session.fileTranscriptionHooks = FileTranscriptionHooks(
                authorize: {},
                preparePipeline: { _ in
                    fixture.session.monitorSpeechDetectorResults(
                        Wave15HeldDetectorResults(source: detectorSource)
                    ) { _ in }
                    try await detectorSource.waitForConsumer()
                    detectorStarted = true
                },
                ingest: { true }
            )
            do {
                let consumer = fixture.consume()
                let run = try #require(fixture.session.fileTranscription)
                try await fixture.waitUntil { detectorStarted }

                var stopCompleted = false
                let stopTask = fixture.task {
                    await fixture.session.stopTranscribing()
                    stopCompleted = true
                }
                try await fixture.waitUntil { run.retired }
                try await Task.sleep(nanoseconds: 50_000_000)
                #expect(!stopCompleted)
                #expect(fixture.session.status != .idle)

                await detectorSource.finish()
                await stopTask.value
                await consumer.value
                #expect(stopCompleted)
                #expect(fixture.session.status == .idle)
                #expect(fixture.session.fileTranscription == nil)
            } catch {
                await detectorSource.finish()
                throw error
            }
        }
    }
}
