import Foundation
import CoreMedia

enum AudioLengthBehavior: String, CaseIterable, Codable, Identifiable, Sendable {
    case trimToVideo
    case loopToVideo

    var id: String { rawValue }

    var label: String {
        switch self {
        case .trimToVideo: return "Tự cắt"
        case .loopToVideo: return "Lặp lại"
        }
    }
}

struct AudioTrackConfiguration: Codable, Equatable, Sendable {
    let id: UUID
    let sourceURL: URL
    let displayName: String
    let sourceDurationSeconds: Double
    let extractedFromVideo: Bool
    var trimStartSeconds: Double
    var trimEndSeconds: Double
    var volume: Float
    var fadeInSeconds: Double
    var fadeOutSeconds: Double
    var lengthBehavior: AudioLengthBehavior
    let waveformSamples: [Float]

    init(
        id: UUID = UUID(),
        sourceURL: URL,
        displayName: String,
        sourceDurationSeconds: Double,
        extractedFromVideo: Bool,
        trimStartSeconds: Double = 0,
        trimEndSeconds: Double? = nil,
        volume: Float = 0.85,
        fadeInSeconds: Double = 0.5,
        fadeOutSeconds: Double = 1.0,
        lengthBehavior: AudioLengthBehavior = .trimToVideo,
        waveformSamples: [Float] = []
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.displayName = displayName
        let safeDur = max(0.2, sourceDurationSeconds)
        self.sourceDurationSeconds = safeDur
        self.extractedFromVideo = extractedFromVideo
        let clampedStart = max(0, min(safeDur - 0.1, trimStartSeconds))
        let requestedEnd = trimEndSeconds ?? safeDur
        let clampedEnd = max(clampedStart + 0.1, min(safeDur, requestedEnd))
        self.trimStartSeconds = clampedStart
        self.trimEndSeconds = clampedEnd
        self.volume = max(0, min(1, volume))
        self.fadeInSeconds = max(0, min(5.0, fadeInSeconds))
        self.fadeOutSeconds = max(0, min(5.0, fadeOutSeconds))
        self.lengthBehavior = lengthBehavior
        self.waveformSamples = waveformSamples
    }

    var selectedDurationSeconds: Double {
        max(0.1, trimEndSeconds - trimStartSeconds)
    }

    func effectiveOutputDurationSeconds(forVideoDuration videoDuration: Double) -> Double {
        let safeVideo = max(0.1, videoDuration)
        switch lengthBehavior {
        case .trimToVideo:
            return min(selectedDurationSeconds, safeVideo)
        case .loopToVideo:
            return safeVideo
        }
    }
}
