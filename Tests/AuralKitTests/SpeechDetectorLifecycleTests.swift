import Foundation
import Testing
@testable import AuralKit

@Suite("Speech detector monitor identity")
struct SpeechDetectorLifecycleTests {
    @Test("public disable and reconfigure rejects a late predecessor result")
    @MainActor
    func staleResultAfterReconfiguration() async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        try await withFixture { fixture in
            let source = HeldDetectorSource()
            fixture.sources.append(source)
            fixture.session.configureVoiceActivation(reportResults: true)
            let old = try fixture.monitor(HeldDetectorResults(source: source))
            try await awaitResult(timeout: 2) { try await source.waitForConsumer() }
            fixture.session.disableVoiceActivation()
            fixture.session.configureVoiceActivation(reportResults: true)
            let (results, continuation) = fixture.results()
            _ = try fixture.monitor(results)
            let currentID = try #require(fixture.session.speechDetectorMonitorID)
            continuation.yield(true)
            try await fixture.expectResult(true)
            await source.send(false)
            await old.value
            #expect(fixture.values == [true])
            #expect(fixture.session.isSpeechDetected)
            #expect(fixture.session.speechDetectorMonitorID == currentID)
            #expect(fixture.session.speechDetectorResultsTask != nil)
            #expect(fixture.session.speechDetectorResultsStream != nil)
        }
    }

    @Test("predecessor completion cannot finish a reconfigured monitor", arguments: [false, true])
    @MainActor
    func staleCompletionAfterReconfiguration(failed: Bool) async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        try await withFixture { fixture in
            fixture.session.configureVoiceActivation(reportResults: true)
            let source = HeldDetectorSource()
            fixture.sources.append(source)
            let old = try fixture.monitor(HeldDetectorResults(source: source))
            try await awaitResult(timeout: 2) { try await source.waitForConsumer() }
            fixture.session.disableVoiceActivation()
            fixture.session.configureVoiceActivation(reportResults: true)
            let (results, input) = fixture.results()
            _ = try fixture.monitor(results)
            let currentID = try #require(fixture.session.speechDetectorMonitorID)
            input.yield(false)
            try await fixture.expectResult(false)
            if failed { await source.fail() } else { await source.finish() }
            await old.value
            #expect(!fixture.session.isSpeechDetected)
            #expect(fixture.session.speechDetectorMonitorID == currentID)
            #expect(fixture.session.speechDetectorResultsTask != nil)
            #expect(fixture.session.speechDetectorResultsContinuation != nil)
            #expect(fixture.session.speechDetectorResultsStream != nil)
        }
    }

    @Test("current results and normal or failed completion retain their behavior", arguments: [false, true])
    @MainActor
    func currentMonitorCompletion(failed: Bool) async throws {
        guard #available(iOS 26.0, macOS 26.0, *) else { return }
        try await withFixture { fixture in
            fixture.session.configureVoiceActivation(reportResults: true)
            let (results, input) = fixture.results()
            let task = try fixture.monitor(results)
            input.yield(false)
            try await fixture.expectResult(false)
            #expect(!fixture.session.isSpeechDetected)
            if failed { input.finish(throwing: DetectorTestError.failed) } else { input.finish() }
            await task.value
            #expect(fixture.session.isSpeechDetected)
            #expect(fixture.session.speechDetectorMonitorID == nil)
            #expect(fixture.session.speechDetectorResultsTask == nil)
            #expect(fixture.session.speechDetectorResultsContinuation == nil)
            #expect(fixture.session.speechDetectorResultsStream == nil)
        }
    }

    @MainActor
    @available(iOS 26.0, macOS 26.0, *)
    private func withFixture(_ operation: @MainActor (DetectorFixture) async throws -> Void) async throws {
        let fixture = DetectorFixture()
        do { try await operation(fixture) } catch { await fixture.cleanup(); throw error }
        await fixture.cleanup()
    }
}

private enum DetectorTestError: Error {
    case failed
}

/// Intentionally ignores cancellation so a queued detector result can arrive
/// after public disable/reconfiguration, as an asynchronous framework may do.
private actor HeldDetectorSource {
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

    func send(_ value: Bool) {
        continuation?.resume(returning: value)
        continuation = nil
    }

    func fail() {
        finished = true
        continuation?.resume(throwing: DetectorTestError.failed)
        continuation = nil
    }

    func finish() {
        finished = true
        continuation?.resume(returning: nil)
        continuation = nil
    }
}

private struct HeldDetectorResults: AsyncSequence, Sendable {
    typealias Element = Bool
    let source: HeldDetectorSource

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(source: source)
    }

    struct AsyncIterator: AsyncIteratorProtocol {
        let source: HeldDetectorSource

        mutating func next() async throws -> Bool? {
            try await source.next()
        }
    }
}

@available(iOS 26.0, macOS 26.0, *)
@MainActor
private final class DetectorFixture {
    let session = SpeechSession()
    var values: [Bool] = []
    private let received = AsyncStream<Void>.makeStream()
    var sources: [HeldDetectorSource] = []
    private var tasks: [Task<Void, Never>] = []
    private var inputs: [AsyncThrowingStream<Bool, Error>.Continuation] = []

    func results() -> (
        AsyncThrowingStream<Bool, Error>,
        AsyncThrowingStream<Bool, Error>.Continuation
    ) {
        let (results, input) = AsyncThrowingStream<Bool, Error>.makeStream()
        inputs.append(input)
        return (results, input)
    }

    func monitor<Sequence: AsyncSequence>(_ results: Sequence) throws -> Task<Void, Never>
    where Sequence: Sendable, Sequence.Element == Bool {
        session.monitorSpeechDetectorResults(results) { [unowned self] detected in
            values.append(detected)
            session.isSpeechDetected = detected
            received.continuation.yield(())
        }
        let task = try #require(session.speechDetectorResultsTask)
        tasks.append(task)
        return task
    }

    func expectResult(_ expected: Bool) async throws {
        try await awaitResult(timeout: 2) {
            var iterator = self.received.stream.makeAsyncIterator()
            guard await iterator.next() != nil else { throw CancellationError() }
        }
        try #require(values == [expected])
    }

    func cleanup() async {
        session.disableVoiceActivation()
        received.continuation.finish()
        for source in sources { await source.finish() }
        inputs.forEach { $0.finish() }
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }
}
