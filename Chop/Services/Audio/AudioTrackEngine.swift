import Foundation
@preconcurrency import AVFoundation
import CoreMedia

enum AudioTrackError: LocalizedError, Equatable, Sendable {
    case drmProtected
    case noAudioTrack
    case unreadableFile
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .drmProtected:
            return "Tệp nhạc này bị khoá bản quyền nên không thể dùng. Hãy chọn tệp MP3, M4A hoặc WAV không khoá bản quyền."
        case .noAudioTrack:
            return "Tệp đã chọn không có âm thanh."
        case .unreadableFile:
            return "Không đọc được tệp âm thanh."
        case let .exportFailed(reason):
            return "Không xử lý được âm thanh (\(reason))."
        }
    }
}

enum AudioTrackEngine {
    private static let drmExtensions: Set<String> = ["m4p", "aa", "aax", "drm"]
    private static let audioStagingDirName = "ChopStagedAudio"

    static var audioStagingDirectory: URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(audioStagingDirName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func validateAssetPlayableAudio(_ asset: AVURLAsset, fileExtension: String) async throws -> (audioTrack: AVAssetTrack, durationSeconds: Double) {
        if drmExtensions.contains(fileExtension.lowercased()) {
            throw AudioTrackError.drmProtected
        }

        let hasProtected = (try? await asset.load(.hasProtectedContent)) ?? false
        if hasProtected {
            throw AudioTrackError.drmProtected
        }

        let isReadable = (try? await asset.load(.isReadable)) ?? false
        let isExportable = (try? await asset.load(.isExportable)) ?? true
        if !isReadable || !isExportable {
            let tracks = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
            if !tracks.isEmpty {
                throw AudioTrackError.drmProtected
            }
            throw AudioTrackError.unreadableFile
        }

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        guard let audioTrack = audioTracks.first else {
            throw AudioTrackError.noAudioTrack
        }

        let duration = try await asset.load(.duration)
        let seconds = duration.seconds
        guard seconds.isFinite && seconds > 0.05 else {
            throw AudioTrackError.unreadableFile
        }
        return (audioTrack, seconds)
    }

    static func importAudio(from sourceURL: URL, displayName: String? = nil) async throws -> AudioTrackConfiguration {
        let ext = sourceURL.pathExtension.lowercased()
        if drmExtensions.contains(ext) {
            throw AudioTrackError.drmProtected
        }

        let asset = AVURLAsset(url: sourceURL)
        let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        if !videoTracks.isEmpty {
            return try await extractAudioFromVideo(videoURL: sourceURL, displayName: displayName)
        }

        let (_, durationSeconds) = try await validateAssetPlayableAudio(asset, fileExtension: ext)
        let safeExt = ext.isEmpty ? "m4a" : ext
        let stagedURL = audioStagingDirectory.appendingPathComponent("audio_\(UUID().uuidString).\(safeExt)")
        try? FileManager.default.removeItem(at: stagedURL)
        try FileManager.default.copyItem(at: sourceURL, to: stagedURL)

        let stagedAsset = AVURLAsset(url: stagedURL)
        let waveform = await extractWaveform(from: stagedAsset, sampleCount: 72)
        let label = cleanDisplayName(displayName ?? sourceURL.deletingPathExtension().lastPathComponent)

        return AudioTrackConfiguration(
            sourceURL: stagedURL,
            displayName: label,
            sourceDurationSeconds: durationSeconds,
            extractedFromVideo: false,
            waveformSamples: waveform
        )
    }

    static func extractAudioFromVideo(videoURL: URL, displayName: String? = nil) async throws -> AudioTrackConfiguration {
        let ext = videoURL.pathExtension.lowercased()
        let sourceAsset = AVURLAsset(url: videoURL)
        let (audioTrack, _) = try await validateAssetPlayableAudio(sourceAsset, fileExtension: ext)

        let composition = AVMutableComposition()
        guard let compAudio = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw AudioTrackError.exportFailed("Không tạo được track âm thanh")
        }

        let trackRange = try await audioTrack.load(.timeRange)
        try compAudio.insertTimeRange(trackRange, of: audioTrack, at: .zero)

        let extractedURL = audioStagingDirectory.appendingPathComponent("extracted_\(UUID().uuidString).m4a")
        try? FileManager.default.removeItem(at: extractedURL)

        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioTrackError.exportFailed("Không khởi tạo được bộ tách M4A")
        }
        exporter.outputURL = extractedURL
        exporter.outputFileType = .m4a

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously {
                continuation.resume()
            }
        }

        guard exporter.status == .completed else {
            let errMsg = exporter.error?.localizedDescription ?? "status=\(exporter.status.rawValue)"
            throw AudioTrackError.exportFailed(errMsg)
        }

        let extractedAsset = AVURLAsset(url: extractedURL)
        let finalDur = try await extractedAsset.load(.duration).seconds
        let waveform = await extractWaveform(from: extractedAsset, sampleCount: 72)
        let rawName = displayName ?? videoURL.deletingPathExtension().lastPathComponent
        let label = cleanDisplayName(rawName.isEmpty ? "Âm thanh đã tách" : rawName)

        return AudioTrackConfiguration(
            sourceURL: extractedURL,
            displayName: label,
            sourceDurationSeconds: max(0.1, finalDur),
            extractedFromVideo: true,
            waveformSamples: waveform
        )
    }

    static func prepareShareableAudioCopy(for config: AudioTrackConfiguration) throws -> URL {
        let safeBase = config.displayName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = safeBase.isEmpty ? "AmThanhChop" : safeBase
        let ext = config.sourceURL.pathExtension.isEmpty ? "m4a" : config.sourceURL.pathExtension
        let outURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(stem).\(ext)")
        try? FileManager.default.removeItem(at: outURL)
        try FileManager.default.copyItem(at: config.sourceURL, to: outURL)
        return outURL
    }

    static func buildAudioComposition(
        for config: AudioTrackConfiguration,
        targetDuration: CMTime
    ) async throws -> (composition: AVMutableComposition, audioMix: AVMutableAudioMix, appliedDuration: CMTime) {
        let asset = AVURLAsset(url: config.sourceURL)
        let (audioTrack, sourceDur) = try await validateAssetPlayableAudio(
            asset,
            fileExtension: config.sourceURL.pathExtension
        )

        let composition = AVMutableComposition()
        guard let compTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw AudioTrackError.exportFailed("Không tạo được track trộn âm thanh")
        }

        let timescale: CMTimeScale = 600
        let targetCM = CMTimeConvertScale(targetDuration, timescale: timescale, method: .roundHalfAwayFromZero)
        let trimStart = CMTime(seconds: max(0, min(sourceDur - 0.1, config.trimStartSeconds)), preferredTimescale: timescale)
        let trimEnd = CMTime(seconds: max(config.trimStartSeconds + 0.1, min(sourceDur, config.trimEndSeconds)), preferredTimescale: timescale)
        let segmentDuration = CMTimeSubtract(trimEnd, trimStart)

        var cursor: CMTime = .zero
        switch config.lengthBehavior {
        case .trimToVideo:
            let insertDur = CMTimeMinimum(segmentDuration, targetCM)
            if insertDur > .zero {
                try compTrack.insertTimeRange(CMTimeRange(start: trimStart, duration: insertDur), of: audioTrack, at: .zero)
                cursor = insertDur
            }
        case .loopToVideo:
            while cursor < targetCM {
                let remaining = CMTimeSubtract(targetCM, cursor)
                let sliceDur = CMTimeMinimum(segmentDuration, remaining)
                if sliceDur <= .zero { break }
                try compTrack.insertTimeRange(CMTimeRange(start: trimStart, duration: sliceDur), of: audioTrack, at: cursor)
                cursor = CMTimeAdd(cursor, sliceDur)
            }
        }

        let params = makeAudioMixParameters(
            for: compTrack,
            totalDuration: cursor,
            volume: config.volume,
            fadeInSeconds: config.fadeInSeconds,
            fadeOutSeconds: config.fadeOutSeconds
        )
        let mix = AVMutableAudioMix()
        mix.inputParameters = [params]
        return (composition, mix, cursor)
    }

    static func makeAudioMixParameters(
        for track: AVCompositionTrack,
        totalDuration: CMTime,
        volume: Float,
        fadeInSeconds: Double,
        fadeOutSeconds: Double
    ) -> AVMutableAudioMixInputParameters {
        let params = AVMutableAudioMixInputParameters(track: track)
        let clampedVol = max(0.0, min(1.0, volume))
        let totalSecs = max(0, totalDuration.seconds)
        let timescale: CMTimeScale = 600

        params.setVolume(clampedVol, at: .zero)

        let maxFade = totalSecs * 0.45
        let actualFadeIn = min(max(0, fadeInSeconds), maxFade)
        let actualFadeOut = min(max(0, fadeOutSeconds), maxFade)

        if actualFadeIn > 0.02 {
            let range = CMTimeRange(
                start: .zero,
                duration: CMTime(seconds: actualFadeIn, preferredTimescale: timescale)
            )
            params.setVolumeRamp(fromStartVolume: 0.0, toEndVolume: clampedVol, timeRange: range)
        }

        if actualFadeOut > 0.02 {
            let fadeStart = CMTime(seconds: max(0, totalSecs - actualFadeOut), preferredTimescale: timescale)
            let range = CMTimeRange(
                start: fadeStart,
                duration: CMTime(seconds: actualFadeOut, preferredTimescale: timescale)
            )
            params.setVolumeRamp(fromStartVolume: clampedVol, toEndVolume: 0.0, timeRange: range)
        }

        return params
    }

    /// Renders trimmed/looped/faded audio to AAC `.m4a` so it can be muxed cleanly with lossless HEVC passthrough.
    static func exportMixedAudio(
        for config: AudioTrackConfiguration,
        targetDuration: CMTime,
        to outputURL: URL
    ) async throws -> CMTime {
        let (composition, audioMix, appliedDuration) = try await buildAudioComposition(
            for: config,
            targetDuration: targetDuration
        )
        try? FileManager.default.removeItem(at: outputURL)

        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw AudioTrackError.exportFailed("Không khởi tạo được bộ xuất M4A")
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = .m4a
        exporter.audioMix = audioMix

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exporter.exportAsynchronously {
                continuation.resume()
            }
        }

        guard exporter.status == .completed else {
            let msg = exporter.error?.localizedDescription ?? "status=\(exporter.status.rawValue)"
            throw AudioTrackError.exportFailed(msg)
        }
        return appliedDuration
    }

    static func extractWaveform(from asset: AVAsset, sampleCount: Int = 72) async -> [Float] {
        let count = max(16, sampleCount)
        do {
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                return Array(repeating: 0.25, count: count)
            }
            let reader = try AVAssetReader(asset: asset)
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsNonInterleaved: false,
                AVSampleRateKey: 8000,
                AVNumberOfChannelsKey: 1
            ]
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else {
                return Array(repeating: 0.25, count: count)
            }
            reader.add(output)
            guard reader.startReading() else {
                return Array(repeating: 0.25, count: count)
            }

            var downsampledPeaks: [Float] = []
            downsampledPeaks.reserveCapacity(count * 8)

            while let sampleBuffer = output.copyNextSampleBuffer() {
                autoreleasepool {
                    guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
                    var length = 0
                    var dataPtr: UnsafeMutablePointer<Int8>?
                    guard CMBlockBufferGetDataPointer(blockBuffer, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &dataPtr) == kCMBlockBufferNoErr,
                          let base = dataPtr, length >= 2 else {
                        return
                    }
                    let sampleTotal = length / 2
                    let int16Ptr = UnsafeRawPointer(base).assumingMemoryBound(to: Int16.self)
                    let strideStep = max(1, sampleTotal / 32)
                    var idx = 0
                    while idx < sampleTotal {
                        let end = min(sampleTotal, idx + strideStep)
                        var sumSq: Double = 0
                        for j in idx..<end {
                            let norm = Double(int16Ptr[j]) / 32768.0
                            sumSq += norm * norm
                        }
                        let rms = Float(sqrt(sumSq / Double(max(1, end - idx))))
                        downsampledPeaks.append(rms)
                        idx = end
                    }
                }
            }

            guard !downsampledPeaks.isEmpty else {
                return Array(repeating: 0.2, count: count)
            }

            var buckets = [Float](repeating: 0, count: count)
            for b in 0..<count {
                let lo = b * downsampledPeaks.count / count
                let hi = max(lo + 1, (b + 1) * downsampledPeaks.count / count)
                var maxVal: Float = 0
                for idx in lo..<min(hi, downsampledPeaks.count) {
                    if downsampledPeaks[idx] > maxVal { maxVal = downsampledPeaks[idx] }
                }
                buckets[b] = maxVal
            }

            let globalMax = max(0.05, buckets.max() ?? 1.0)
            return buckets.map { max(0.08, min(1.0, $0 / globalMax)) }
        } catch {
            return Array(repeating: 0.25, count: count)
        }
    }

    private static func cleanDisplayName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Nhạc nền" : trimmed
    }
}
