import DictationCore
import XCTest
@testable import VoiceInputCore

final class MinutesAudioAssemblerTests: XCTestCase {
    func testVoiceCrossingTransportBoundariesBecomesOneRecognitionClip() throws {
        var assembler = MinutesAudioAssembler()
        // Two halves of the word arrive in different transport windows.
        assembler.append(window(0, samples: [Float](repeating: 0.05, count: 1_000)))
        if case .waiting = assembler.next(final: false) {} else { XCTFail("Cut inside speech") }
        assembler.append(window(1_000, samples: [Float](repeating: 0.08, count: 1_400)))
        if case .waiting = assembler.next(final: false) {} else { XCTFail("Cut inside speech") }

        assembler.append(window(2_400, samples: [Float](repeating: 0, count: 4_800)))
        guard case let .utterance(clip, speech, _) = assembler.next(final: false) else {
            return XCTFail("Missing utterance")
        }
        XCTAssertEqual(clip.audioRange, 0..<7_200)
        XCTAssertEqual(speech, 0..<2_400)
        XCTAssertEqual(clip.clip.samples, [Float](repeating: 0.05, count: 1_000)
                       + [Float](repeating: 0.08, count: 1_400) + [Float](repeating: 0, count: 4_800))
    }

    func testLateRoomNoiseSplitsRecognitionWithoutDiscardingTheTail() {
        var assembler = MinutesAudioAssembler()
        let voice = [Float](repeating: 0.05, count: 12 * 16_000)
        let ambience = [Float](repeating: 0.007, count: 4_800)
        assembler.append(window(0, samples: voice + ambience))
        guard case let .utterance(clip, speech, _) = assembler.next(final: false) else {
            return XCTFail("Expected a recognition boundary before the capacity limit")
        }
        XCTAssertEqual(speech, 0..<voice.count)
        XCTAssertEqual(clip.clip.samples.count, voice.count + ambience.count)
        XCTAssertEqual(MinutesAudioAssembler.boundaryThreshold(after: 0), SpeechGate.silenceRMSThreshold)
    }

    func testUnresolvedSpeechAtLimitIsRetainedWithoutInventingBoundary() throws {
        var assembler = MinutesAudioAssembler()
        let count = MinutesAudioAssembler.sampleLimit
        let speech = [Float](repeating: 0.08, count: count)
        assembler.append(window(0, samples: speech))
        if case .unresolved = assembler.next(final: false) {} else { XCTFail("Expected unresolved limit") }
        let audio = try XCTUnwrap(assembler.takeUnresolved())
        XCTAssertEqual(audio.audioRange, 0..<count)
        XCTAssertEqual(audio.clip.samples, speech)
    }

    func testShortPauseNearLimitSplitsWithoutRemovingSamples() {
        var assembler = MinutesAudioAssembler()
        let voice = [Float](repeating: 0.05, count: 434 * 480)
        let shortPause = [Float](repeating: 0.007, count: 8 * 480)
        let continuedVoice = [Float](repeating: 0.03, count: 67 * 480)
        let first = voice + shortPause
        assembler.append(window(0, samples: first))
        guard case .waiting = assembler.next(final: false) else {
            return XCTFail("The normal boundary still requires a longer pause")
        }

        let second = continuedVoice + shortPause
        assembler.append(window(first.count, samples: second))
        guard case let .utterance(clip, speech, _) = assembler.next(final: false) else {
            return XCTFail("Expected shorter recognition pause near the capacity limit")
        }
        XCTAssertEqual(clip.clip.samples, first + second)
        XCTAssertEqual(speech.upperBound, first.count + second.count - shortPause.count)

        let tail = continuedVoice + [Float](repeating: 0, count: 4_800)
        assembler.append(window(clip.audioRange.upperBound, samples: tail))
        guard case let .utterance(nextClip, _, _) = assembler.next(final: true) else {
            return XCTFail("Expected continuation after the boundary")
        }
        XCTAssertEqual(nextClip.audioRange.lowerBound, clip.audioRange.upperBound)
        XCTAssertEqual(nextClip.clip.samples, tail)
    }

    func testCapacityLookbackPreservesBothSidesAndUsesAQuieterThresholdEarly() {
        let early = 150 * 480
        let late = 300 * 480
        let pause = 10 * 480
        let limit = MinutesAudioAssembler.sampleLimit
        for (earlyLevel, expectedStart): (Float, Int) in [(0.004, early), (0.006, late)] {
            var assembler = MinutesAudioAssembler()
            var samples = [Float](repeating: 0.08, count: limit)
            samples.replaceSubrange(early..<(early + pause), with: repeatElement(earlyLevel, count: pause))
            samples.replaceSubrange(late..<(late + pause), with: repeatElement(0.007, count: pause))
            assembler.append(window(0, samples: Array(samples.dropLast())))
            guard case .waiting = assembler.next(final: false) else {
                return XCTFail("The earlier pause must only be used at capacity")
            }

            assembler.append(window(limit - 1, samples: Array(samples.suffix(1))))
            guard case let .utterance(first, firstSpeech, _) = assembler.next(final: false) else {
                return XCTFail("Expected a boundary at the earlier quiet interval")
            }
            let split = expectedStart + pause
            XCTAssertEqual(firstSpeech, 0..<expectedStart)
            XCTAssertEqual(first.audioRange, 0..<split)
            XCTAssertEqual(first.clip.samples, Array(samples[..<split]))
            guard case let .utterance(second, _, _) = assembler.next(final: true) else {
                return XCTFail("Expected the original tail after the boundary")
            }
            XCTAssertEqual(second.audioRange, split..<limit)
            XCTAssertEqual(second.clip.samples, Array(samples[split...]))
            XCTAssertNil(assembler.takeUnresolved())
        }
    }

    private func window(_ start: Int, samples: [Float]) -> ContinuousAudioWindow {
        .init(audioRange: start..<(start + samples.count), clip: AudioClip(samples: samples))
    }
}
