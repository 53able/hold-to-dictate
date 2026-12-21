import Foundation

func gate(_ samples: [Float]) -> Bool {
    WhisperKitTranscriber.isSilent(samples)
}
