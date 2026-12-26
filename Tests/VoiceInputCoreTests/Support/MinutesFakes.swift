import DictationCore
import Foundation
import XCTest
@testable import VoiceInputCore

// 複数の約束テストで共有するフェイク。

@MainActor
final class TestCapture: MinutesAudioCapturing {
    private(set) var id: UUID?
    private var recording = false
    var onStart: (() -> Void)?
    var onPeek: (() -> Void)?
    var captureFailed = false
    var onStop: (() -> Void)?
    var samplesBeforeStartCallback: [Float] = []
    var samplesAfterStartCallback: [Float] = []
    private var sealed = false
    private var buffer = ContinuousAudioBuffer(sampleLimit: 480_000)
    private(set) var stops: [Bool] = []
    private(set) var stopRequests: [Bool] = []
    private(set) var drainedRanges: [Range<Int>] = []

    func start(id: UUID, pendingSampleLimit: Int) throws {
        self.id = id
        buffer = ContinuousAudioBuffer(sampleLimit: pendingSampleLimit)
        sealed = false
        _ = buffer.append(samplesBeforeStartCallback)
        onStart?()
        recording = true
        if !sealed { _ = buffer.append(samplesAfterStartCallback) }
    }

    func drain(id: UUID, maxSamples: Int) -> ContinuousAudioWindow? {
        guard id == self.id, let window = buffer.drain(maxSamples: maxSamples) else { return nil }
        drainedRanges.append(window.audioRange)
        return window
    }

    func status(id: UUID) -> ContinuousRecordingStatus? {
        guard id == self.id else { return nil }
        return .init(isRecording: recording, capacityReached: buffer.capacityReached,
                     captureFailed: captureFailed, pendingSampleCount: buffer.count, capturedThrough: buffer.endOffset)
    }

    func peek(id: UUID, from offset: Int, maxSamples: Int) -> ContinuousAudioWindow? {
        guard id == self.id, !sealed else { return nil }
        let audio = buffer.peek(from: offset, maxSamples: maxSamples)
        onPeek?()
        return audio
    }

    func sealForProtection(id: UUID) {
        if id == self.id { sealed = true }
    }

    func stop(id: UUID, protected: Bool) {
        stopRequests.append(protected)
        guard id == self.id, recording else { return }
        if protected { sealForProtection(id: id) }
        recording = false
        stops.append(protected)
        onStop?()
    }

    func addSamples(_ samples: [Float]) {
        if recording && !sealed { _ = buffer.append(samples) }
    }

    func addVoice() {
        if !sealed { _ = buffer.append([Float](repeating: 0.05, count: 16_000)) }
    }

    func addSilence() {
        if !sealed { _ = buffer.append([Float](repeating: 0, count: 16_000)) }
    }
}

@MainActor
final class TestVoiceActivity: MinutesVoiceActivity {
    private var update: ((MinutesVoiceActivityUpdate) -> Void)?
    private var failure: (() -> Void)?
    private(set) var cancelled = false
    private(set) var submitted: [Range<Int>] = []
    var confidentlyNonSpeech = false
    var allowsAmbientCorroboration: Bool?
    var automaticNonSpeech: Bool
    var onCancel: (() -> Void)?

    init(automaticNonSpeech: Bool = false) { self.automaticNonSpeech = automaticNonSpeech }

    func make(update: @escaping (MinutesVoiceActivityUpdate) -> Void,
              failure: @escaping () -> Void) throws -> any MinutesVoiceActivity {
        connect(update: update, failure: failure)
        return self
    }

    func connect(update: @escaping (MinutesVoiceActivityUpdate) -> Void, failure: @escaping () -> Void) {
        self.update = update
        self.failure = failure
    }

    func submit(_ window: ContinuousAudioWindow) throws {
        submitted.append(window.audioRange)
        if confidentlyNonSpeech {
            update?(.init(audioRange: window.audioRange, state: .nonSpeech, confidentlyNonSpeech: true,
                          allowsAmbientCorroboration: allowsAmbientCorroboration))
        } else if automaticNonSpeech {
            send(.nonSpeech, range: window.audioRange)
        }
    }

    func fail() { failure?() }

    func cancel() {
        cancelled = true
        onCancel?()
    }

    func send(_ state: MinutesVoiceActivityUpdate.State, range: Range<Int>) {
        update?(.init(audioRange: range, state: state))
    }
}

actor DelayedRecognition: Transcriber {
    private var answer: CheckedContinuation<String, Error>?
    private var started: CheckedContinuation<Void, Never>?

    func prepare() async throws {}

    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        try await withCheckedThrowingContinuation {
            answer = $0
            started?.resume()
            started = nil
        }
    }

    func waitUntilStarted() async {
        if answer != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func reply(_ text: String) {
        answer?.resume(returning: text)
        answer = nil
    }

    /// この区間だけの認識失敗（時間切れなど）を返す。
    func failClip() {
        answer?.resume(throwing: ClipFailure())
        answer = nil
    }

    private struct ClipFailure: MinutesClipRecoverableFailure {}
}

actor ControlledStreamingRecognition: MinutesStreamingTranscriber {
    nonisolated let filtersQuietShortPhrases: Bool
    private let holdAtEOF: Bool
    private var eof: CheckedContinuation<Void, Never>?
    private var waitingForEOF: CheckedContinuation<Void, Never>?

    init(holdAtEOF: Bool = false, filtersQuietShortPhrases: Bool = false) {
        self.holdAtEOF = holdAtEOF
        self.filtersQuietShortPhrases = filtersQuietShortPhrases
    }

    private(set) var receivedAudio: [Float] = []
    private var receivedSamples: Int { receivedAudio.count }
    private var waitingFor = 0
    private var received: CheckedContinuation<Void, Never>?
    private var report: (@MainActor @Sendable (MinutesStreamingUpdate) -> Void)?

    func prepare() async throws {}

    func transcribe(_ clip: AudioClip, language: String?) async throws -> String {
        XCTFail("Expected streaming instead of batch")
        return ""
    }

    func transcribeMinutes(_ input: AsyncStream<AudioClip>, language: String?,
                           onUpdate: @escaping @MainActor @Sendable (MinutesStreamingUpdate) -> Void) async throws {
        report = onUpdate
        for await clip in input {
            receivedAudio.append(contentsOf: clip.samples)
            if receivedSamples >= waitingFor, let received {
                self.received = nil
                received.resume()
            }
        }
        if holdAtEOF {
            await withCheckedContinuation {
                eof = $0
                waitingForEOF?.resume()
                waitingForEOF = nil
            }
        }
    }

    func waitUntilHeldAtEOF() async {
        if eof != nil { return }
        await withCheckedContinuation { waitingForEOF = $0 }
    }

    func releaseEOF() {
        eof?.resume()
        eof = nil
    }

    func waitUntilReceived(_ count: Int) async {
        if receivedSamples >= count { return }
        waitingFor = count
        await withCheckedContinuation { received = $0 }
    }

    func progress(through: Int, revision: Int, retract: Bool = false) async {
        await report?(.init(piece: nil, isPhraseFinal: retract, revision: revision, processedThrough: through))
    }

    func send(_ text: String, range: Range<Int>, revision: Int, final: Bool = false, through: Int? = nil) async {
        await report?(.init(piece: .init(audioRange: range, text: text), isPhraseFinal: final,
                            revision: revision, processedThrough: through))
    }
}

actor DelayedJudgment {
    private var answer: CheckedContinuation<MinutesConfirmation.Decision, Never>?
    private var started: CheckedContinuation<Void, Never>?
    private(set) var calls = 0

    func evaluate(_ request: MinutesConfirmation.Request) async -> MinutesConfirmation.Decision {
        calls += 1
        guard answer == nil else {
            XCTFail("Overlapping judgments")
            return .wait
        }
        return await withCheckedContinuation {
            answer = $0
            started?.resume()
            started = nil
        }
    }

    func waitUntilStarted() async {
        if answer != nil { return }
        await withCheckedContinuation { started = $0 }
    }

    func reply(_ decision: MinutesConfirmation.Decision = .confirm(pieceCount: 1, leadingBreak: .line)) {
        answer?.resume(returning: decision)
        answer = nil
    }
}

extension XCTestCase {
    /// 非同期の結果が出るまで最大 0.2 秒待つ。
    @MainActor
    func eventually(_ predicate: @MainActor () -> Bool,
                    file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<40 {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Expected asynchronous task to finish", file: file, line: line)
    }
}
