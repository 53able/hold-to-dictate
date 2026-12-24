import AVFoundation
import DictationCore
import XCTest
@testable import VoiceInputCore

final class MinutesAudioExportTests: XCTestCase {
    func testCompleteWAVReplacesDestinationInClipOrder() throws {
        try withDestination { destination in
            try MinutesAudioExport.write([
                AudioClip(samples: [0.125, -0.25]),
                AudioClip(samples: [0.5, -0.75, 0.25])
            ], to: destination, isAuthorized: { true })

            let file = try AVAudioFile(forReading: destination)
            XCTAssertEqual(file.length, 5)
            XCTAssertEqual(file.processingFormat.sampleRate, 16_000)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 5))
            try file.read(into: buffer)
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            XCTAssertEqual(Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength))),
                           [0.125, -0.25, 0.5, -0.75, 0.25])
        }
    }

    func testInvalidClipRetainsPriorFileAndRemovesTemporaryOutput() throws {
        try withDestination { destination in
            XCTAssertThrowsError(try MinutesAudioExport.write([
                AudioClip(samples: [0.125]),
                AudioClip(samples: [0.25], sampleRate: 8_000)
            ], to: destination, isAuthorized: { true }))
            XCTAssertEqual(try Data(contentsOf: destination), Data("existing".utf8))
        }
    }

    func testAuthorizationLossBeforePublishRetainsPriorFile() throws {
        try withDestination { destination in
            var checks = 0
            XCTAssertThrowsError(try MinutesAudioExport.write([
                AudioClip(samples: [0.125])
            ], to: destination, isAuthorized: {
                checks += 1
                return checks < 3
            }))
            XCTAssertEqual(checks, 3)
            XCTAssertEqual(try Data(contentsOf: destination), Data("existing".utf8))
        }
    }

    private func withDestination(_ body: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }

        let destination = directory.appendingPathComponent("recovery.wav")
        try Data("existing".utf8).write(to: destination)
        try body(destination)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: directory.path), ["recovery.wav"])
    }
}
