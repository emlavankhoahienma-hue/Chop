import Foundation
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import UIKit

enum VideoTimelineError: LocalizedError, Sendable {
    case emptyTimeline
    case noVideoTrack
    case drmProtected
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyTimeline:
            return "Chưa có đoạn video nào để xuất."
        case .noVideoTrack:
            return "Tệp này không có hình ảnh video."
        case .drmProtected:
            return "Video này bị khoá bản quyền nên không thể chỉnh sửa."
        case let .exportFailed(reason):
            return "Không xuất được video (\(reason))."
        }
    }
}

struct BuiltTimelineComposition {
    let composition: AVMutableComposition
    let videoComposition: AVMutableVideoComposition
    let audioMix: AVMutableAudioMix?
    let renderSize: CGSize
    let targetFPS: Int32
    let totalDuration: CMTime
}

enum VideoTimelineEngine {
    static func inspectClip(at url: URL, displayName: String? = nil) async throws -> VideoClipItem {
        let asset = AVURLAsset(url: url)
        let hasProtected = (try? await asset.load(.hasProtectedContent)) ?? false
        if hasProtected {
            throw VideoTimelineError.drmProtected
        }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else {
            throw VideoTimelineError.noVideoTrack
        }

        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFPS = try await videoTrack.load(.nominalFrameRate)
        let timeRange = try await videoTrack.load(.timeRange)
        let assetDuration = try await asset.load(.duration)
        let effectiveDuration = timeRange.duration.seconds > 0.05 ? timeRange.duration : assetDuration

        let audioTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
        let label = displayName ?? url.deletingPathExtension().lastPathComponent

        return VideoClipItem(
            sourceURL: url,
            displayName: label.isEmpty ? "Video" : label,
            sourceDuration: effectiveDuration,
            naturalSize: naturalSize,
            preferredTransform: preferredTransform,
            nominalFrameRate: nominalFPS > 1 ? nominalFPS : 30,
            hasAudio: !audioTracks.isEmpty,
            isMuted: false
        )
    }

    static func generateFilmstrip(
        for clip: VideoClipItem,
        thumbnailCount: Int = 6,
        targetHeight: CGFloat = 96
    ) async -> [UIImage] {
        let count = max(1, min(12, thumbnailCount))
        let asset = AVURLAsset(url: clip.sourceURL)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: targetHeight * 2.0, height: targetHeight * 2.0)
        generator.requestedTimeToleranceBefore = CMTime(value: 60, timescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(value: 60, timescale: 600)

        var images: [UIImage] = []
        images.reserveCapacity(count)

        let span = max(0.05, clip.trimmedDurationSeconds)
        for idx in 0..<count {
            let fraction = count == 1 ? 0.0 : Double(idx) / Double(count - 1)
            let targetSec = clip.trimStart.seconds + fraction * span
            let time = CMTime(seconds: targetSec, preferredTimescale: 600)
            if let cg = try? await generator.image(at: time).image {
                images.append(UIImage(cgImage: cg))
            }
        }
        return images
    }

    /// Normalizes heterogeneous clips (different sizes, preferredTransforms/orientations, frame rates 24/30/60fps,
    /// mixed silent/audio tracks + optional background music) into a frame-accurate P3 AVMutableVideoComposition.
    static func buildComposition(
        clips: [VideoClipItem],
        audioTrackConfig: AudioTrackConfiguration?,
        preferredRenderSize: CGSize? = nil
    ) async throws -> BuiltTimelineComposition {
        guard !clips.isEmpty else {
            throw VideoTimelineError.emptyTimeline
        }

        let timescale = VideoClipItem.timelineTimescale
        let renderSize: CGSize
        if let preferred = preferredRenderSize {
            renderSize = alignEven16Size(preferred)
        } else {
            renderSize = computeTargetRenderSize(from: clips[0].orientedDisplaySize)
        }

        let maxClipFPS = clips.map(\.nominalFrameRate).max() ?? 30
        let targetFPS: Int32 = maxClipFPS >= 48 ? 60 : (maxClipFPS >= 28 ? 30 : 24)

        let composition = AVMutableComposition()
        guard let compVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw VideoTimelineError.exportFailed("Không tạo được track hình ảnh")
        }

        var compClipAudioTrack: AVMutableCompositionTrack?
        var instructions: [AVMutableVideoCompositionInstruction] = []
        var audioMixParams: [AVMutableAudioMixInputParameters] = []
        var cursor: CMTime = .zero

        for clip in clips {
            let asset = AVURLAsset(url: clip.sourceURL)
            let vTracks = try await asset.loadTracks(withMediaType: .video)
            guard let sourceVideoTrack = vTracks.first else { continue }

            let sourceRange = CMTimeRange(start: clip.trimStart, duration: clip.trimmedDuration)
            try compVideoTrack.insertTimeRange(sourceRange, of: sourceVideoTrack, at: cursor)

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: cursor, duration: clip.trimmedDuration)
            instruction.backgroundColor = CGColor(red: 0, green: 0, blue: 0, alpha: 1)

            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideoTrack)
            let fitTransform = normalizedAspectFitTransform(
                naturalSize: clip.naturalSize,
                preferredTransform: clip.preferredTransform,
                renderSize: renderSize
            )
            layerInstruction.setTransform(fitTransform, at: cursor)
            instruction.layerInstructions = [layerInstruction]
            instructions.append(instruction)

            if clip.hasAudio && !clip.isMuted {
                let aTracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
                if let sourceAudioTrack = aTracks.first {
                    if compClipAudioTrack == nil {
                        compClipAudioTrack = composition.addMutableTrack(
                            withMediaType: .audio,
                            preferredTrackID: kCMPersistentTrackID_Invalid
                        )
                    }
                    if let targetAudioTrack = compClipAudioTrack {
                        let trackDur = (try? await sourceAudioTrack.load(.timeRange).duration) ?? clip.sourceDuration
                        let clampedAudioDur = CMTimeMinimum(clip.trimmedDuration, CMTimeMaximum(.zero, CMTimeSubtract(trackDur, clip.trimStart)))
                        if clampedAudioDur > .zero {
                            try targetAudioTrack.insertTimeRange(
                                CMTimeRange(start: clip.trimStart, duration: clampedAudioDur),
                                of: sourceAudioTrack,
                                at: cursor
                            )
                        }
                    }
                }
            }

            cursor = CMTimeAdd(cursor, clip.trimmedDuration)
        }

        if let clipAudio = compClipAudioTrack {
            let params = AVMutableAudioMixInputParameters(track: clipAudio)
            params.setVolume(1.0, at: .zero)
            audioMixParams.append(params)
        }

        if let bgConfig = audioTrackConfig {
            let bgAsset = AVURLAsset(url: bgConfig.sourceURL)
            let (bgAudioTrack, bgSourceDur) = try await AudioTrackEngine.validateAssetPlayableAudio(
                bgAsset,
                fileExtension: bgConfig.sourceURL.pathExtension
            )
            if let compBgTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) {
                let trimStart = CMTime(seconds: max(0, min(bgSourceDur - 0.1, bgConfig.trimStartSeconds)), preferredTimescale: timescale)
                let trimEnd = CMTime(seconds: max(bgConfig.trimStartSeconds + 0.1, min(bgSourceDur, bgConfig.trimEndSeconds)), preferredTimescale: timescale)
                let segDur = CMTimeSubtract(trimEnd, trimStart)

                var audioCursor: CMTime = .zero
                switch bgConfig.lengthBehavior {
                case .trimToVideo:
                    let dur = CMTimeMinimum(segDur, cursor)
                    if dur > .zero {
                        try compBgTrack.insertTimeRange(CMTimeRange(start: trimStart, duration: dur), of: bgAudioTrack, at: .zero)
                        audioCursor = dur
                    }
                case .loopToVideo:
                    while audioCursor < cursor {
                        let remaining = CMTimeSubtract(cursor, audioCursor)
                        let slice = CMTimeMinimum(segDur, remaining)
                        if slice <= .zero { break }
                        try compBgTrack.insertTimeRange(CMTimeRange(start: trimStart, duration: slice), of: bgAudioTrack, at: audioCursor)
                        audioCursor = CMTimeAdd(audioCursor, slice)
                    }
                }

                let bgParams = AudioTrackEngine.makeAudioMixParameters(
                    for: compBgTrack,
                    totalDuration: audioCursor,
                    volume: bgConfig.volume,
                    fadeInSeconds: bgConfig.fadeInSeconds,
                    fadeOutSeconds: bgConfig.fadeOutSeconds
                )
                audioMixParams.append(bgParams)
            }
        }

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = instructions
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: targetFPS)
        videoComposition.colorPrimaries = AVVideoColorPrimaries_P3_D65
        videoComposition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        videoComposition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let finalAudioMix: AVMutableAudioMix?
        if !audioMixParams.isEmpty {
            let mix = AVMutableAudioMix()
            mix.inputParameters = audioMixParams
            finalAudioMix = mix
        } else {
            finalAudioMix = nil
        }

        return BuiltTimelineComposition(
            composition: composition,
            videoComposition: videoComposition,
            audioMix: finalAudioMix,
            renderSize: renderSize,
            targetFPS: targetFPS,
            totalDuration: cursor
        )
    }

    static func exportTimeline(
        clips: [VideoClipItem],
        audioTrackConfig: AudioTrackConfiguration?,
        outputURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> ExportedVideoMetadata {
        let built = try await buildComposition(clips: clips, audioTrackConfig: audioTrackConfig)
        try? FileManager.default.removeItem(at: outputURL)

        let presets: [String]
        #if targetEnvironment(simulator)
        presets = [AVAssetExportPresetHighestQuality, AVAssetExportPreset1920x1080]
        #else
        presets = [AVAssetExportPresetHEVCHighestQuality, AVAssetExportPresetHighestQuality]
        #endif

        var selectedSession: AVAssetExportSession?
        for preset in presets {
            if let session = AVAssetExportSession(asset: built.composition, presetName: preset) {
                selectedSession = session
                break
            }
        }
        guard let session = selectedSession else {
            throw VideoTimelineError.exportFailed("Không khởi tạo được bộ xuất video")
        }

        session.outputURL = outputURL
        session.outputFileType = .mov
        session.videoComposition = built.videoComposition
        session.audioMix = built.audioMix
        session.shouldOptimizeForNetworkUse = false

        let pollTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                let p = Double(session.progress)
                onProgress(min(0.99, max(0, p)))
                try? await Task.sleep(for: .milliseconds(80))
            }
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            session.exportAsynchronously {
                continuation.resume()
            }
        }
        pollTask.cancel()

        guard session.status == .completed else {
            let reason = session.error?.localizedDescription ?? "status=\(session.status.rawValue)"
            throw VideoTimelineError.exportFailed(reason)
        }

        onProgress(1.0)
        return try await PhotoLibrarySaver.inspectExportedVideo(at: outputURL)
    }

    /// Computes exact orientation-correct aspect-fit transform mapping any clip orientation into `renderSize`.
    static func normalizedAspectFitTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform {
        let transformedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let orientedW = max(1, abs(transformedRect.width))
        let orientedH = max(1, abs(transformedRect.height))

        let toOrigin = CGAffineTransform(translationX: -transformedRect.origin.x, y: -transformedRect.origin.y)
        let scale = min(renderSize.width / orientedW, renderSize.height / orientedH)
        let scaleTx = CGAffineTransform(scaleX: scale, y: scale)
        let centerX = (renderSize.width - orientedW * scale) * 0.5
        let centerY = (renderSize.height - orientedH * scale) * 0.5
        let centerTx = CGAffineTransform(translationX: centerX, y: centerY)

        return preferredTransform
            .concatenating(toOrigin)
            .concatenating(scaleTx)
            .concatenating(centerTx)
    }

    static func computeTargetRenderSize(from orientedSize: CGSize) -> CGSize {
        let w = max(320.0, Double(orientedSize.width))
        let h = max(320.0, Double(orientedSize.height))
        let maxLong = 3840.0
        let maxArea = 8_294_400.0
        let scale = min(1.0, min(maxLong / max(w, h), sqrt(maxArea / (w * h))))
        return alignEven16Size(CGSize(width: w * scale, height: h * scale))
    }

    private static func alignEven16Size(_ size: CGSize) -> CGSize {
        let srcW = max(320.0, Double(size.width))
        let srcH = max(320.0, Double(size.height))
        let w = max(320, (Int(srcW.rounded(.down)) / 16) * 16)
        let idealH = Double(w) * (srcH / srcW)
        let h = max(320, Int((idealH / 16.0).rounded()) * 16)
        return CGSize(width: w, height: h)
    }
}
