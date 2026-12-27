import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Photos

enum PhotoSaveError: LocalizedError, Sendable {
    case permissionDenied
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Chưa có quyền lưu thẳng vào Ảnh"
        case let .saveFailed(detail):
            return "Không lưu được video vào Thư viện Ảnh (\(detail))."
        }
    }
}

struct ExportedVideoMetadata: Sendable {
    let width: Int
    let height: Int
    let nominalFrameRate: Float
    let durationSeconds: Double
    let fileSizeBytes: Int64
    let codecFourCC: String
    let colorPrimaries: String?
    let hasAudio: Bool
    let audioDurationSeconds: Double

    var formattedSummaryLine: String {
        let mb = Double(fileSizeBytes) / (1024.0 * 1024.0)
        let fpsInt = max(1, Int(nominalFrameRate.rounded()))
        let audioTag = hasAudio ? " · Có nhạc" : ""
        return String(format: "%d×%d · %dfps · %.1fs · %.1f MB%@", width, height, fpsInt, durationSeconds, mb, audioTag)
    }
}

enum PhotoLibrarySaver {
    static func saveVideoToLibrary(
        at videoURL: URL,
        creationDate: Date?
    ) async throws {
        var status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        }
        guard status == .authorized || status == .limited else {
            throw PhotoSaveError.permissionDenied
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .video, fileURL: videoURL, options: nil)
                if let creationDate {
                    request.creationDate = creationDate
                }
            }
        } catch {
            throw PhotoSaveError.saveFailed(error.localizedDescription)
        }
    }

    static func inspectExportedVideo(at url: URL) async throws -> ExportedVideoMetadata {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = tracks.first else {
            throw SegmentedExportError.encodingFailed("Video đầu ra không có track hình ảnh")
        }

        let naturalSize = try await track.load(.naturalSize)
        let nominalFPS = try await track.load(.nominalFrameRate)
        let formatDescriptions = try await track.load(.formatDescriptions)

        var fourCCString = "unknown"
        var colorPrimaries: String?

        if let desc = formatDescriptions.first {
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            fourCCString = Self.fourCCString(from: subType)
            if let extensions = CMFormatDescriptionGetExtensions(desc) as? [CFString: Any] {
                colorPrimaries = extensions[kCVImageBufferColorPrimariesKey] as? String
            }
        }

        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let hasAudio = !audioTracks.isEmpty
        var audioDuration: Double = 0
        if let firstAudio = audioTracks.first,
           let range = try? await firstAudio.load(.timeRange) {
            audioDuration = max(0, range.duration.seconds)
        }

        return ExportedVideoMetadata(
            width: Int(abs(naturalSize.width).rounded()),
            height: Int(abs(naturalSize.height).rounded()),
            nominalFrameRate: nominalFPS,
            durationSeconds: max(0, duration.seconds),
            fileSizeBytes: fileSize,
            codecFourCC: fourCCString,
            colorPrimaries: colorPrimaries,
            hasAudio: hasAudio,
            audioDurationSeconds: audioDuration
        )
    }

    private static func fourCCString(from code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? String(code)
    }
}
