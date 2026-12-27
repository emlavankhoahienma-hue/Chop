import Foundation
@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Photos
import UIKit
import VideoToolbox
import os

struct ExportProgressUpdate: Sendable {
    let completedPairs: Int
    let totalPairs: Int
    let fractionCompleted: Double
    let estimatedRemainingSeconds: Double?
    let isThermalThrottling: Bool
    let resumedFromPhotoIndex: Int?
}

struct StageTimingBreakdown: Codable, Sendable, Equatable {
    var decodeMs: Double = 0
    var sceneCheckMs: Double = 0
    var opticalFlowMs: Double = 0
    var metalWarpMs: Double = 0
    var encodeAppendMs: Double = 0
    var audioMixMs: Double = 0
    var stitchMs: Double = 0
    var totalMs: Double = 0
}

struct ExportJobOutput: Sendable {
    let videoURL: URL
    let outputWidth: Int
    let outputHeight: Int
    let totalWrittenFrames: Int64
    let durationSeconds: Double
    let originalCreationDate: Date?
    let completedSegmentCount: Int
    let stageTimings: StageTimingBreakdown
}

enum SegmentedExportError: LocalizedError, Sendable {
    case cancelled
    case pausedForBackground(checkpoint: ExportCheckpoint)
    case writerSetupFailed(String)
    case encodingFailed(String)
    case stitchFailed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return "Đã hủy xuất video."
        case .pausedForBackground:
            return "Đã tạm lưu tiến trình khi ứng dụng chuyển xuống nền."
        case let .writerSetupFailed(detail):
            return "Không khởi tạo được bộ mã hóa video (\(detail))."
        case let .encodingFailed(detail):
            return "Lỗi trong quá trình mã hóa khung hình (\(detail))."
        case let .stitchFailed(detail):
            return "Không thể ghép các phân đoạn video (\(detail))."
        }
    }
}

private struct SegmentEncodingSpec {
    let segmentIndex: Int
    let startPairIndex: Int
    let endPairIndexExclusive: Int
    let includeTrailingHold: Bool
    let segmentURL: URL
}

final class SegmentedVideoExporter: @unchecked Sendable {
    static let pairsPerSegment: Int = 25

    private let decoderOverride: ImageDownsampleDecoder?
    private let gate: GPUExecutionGate
    private let thermalGuard: DiskAndThermalGuard

    private let cancelLock = OSAllocatedUnfairLock(initialState: false)

    init(
        decoder: ImageDownsampleDecoder? = nil,
        gate: GPUExecutionGate = .shared,
        thermalGuard: DiskAndThermalGuard = .shared
    ) {
        self.decoderOverride = decoder
        self.gate = gate
        self.thermalGuard = thermalGuard
    }

    func cancel() {
        cancelLock.withLock { $0 = true }
    }

    private var isCancelled: Bool {
        cancelLock.withLock { $0 } || Task.isCancelled
    }

    func export(
        items: [FrameSourceItem],
        configuration: ExportConfiguration,
        resumeCheckpoint: ExportCheckpoint? = nil,
        onProgress: @escaping @Sendable (ExportProgressUpdate) -> Void
    ) async throws -> ExportJobOutput {
        cancelLock.withLock { $0 = false }

        let plan = try TimelineSequenceBuilder.build(items: items, configuration: configuration, forExport: true)
        let estimatedBytes = configuration.estimatedFileSizeBytes(durationSeconds: plan.durationSeconds)
        try thermalGuard.checkDiskSpace(estimatedOutputBytes: estimatedBytes)

        let jobID = resumeCheckpoint?.jobID ?? UUID().uuidString
        let jobDir = CheckpointStore.jobDirectory(jobID: jobID)
        try FileManager.default.createDirectory(at: jobDir, withIntermediateDirectories: true)

        let firstSourceSize = items[plan.trimmedIndices.first ?? 0].pixelSize
        let initialSize: CGSize
        if let cp = resumeCheckpoint {
            initialSize = CGSize(width: cp.outputWidth, height: cp.outputHeight)
        } else {
            initialSize = configuration.aspectRatio.targetSize(
                for: configuration.quality,
                sourcePixelSize: firstSourceSize
            )
        }

        let originalCreationDate: Date? = {
            if let cpDate = resumeCheckpoint?.originalCreationDate {
                return cpDate
            }
            guard configuration.preserveOriginalCreationDate else { return nil }
            let firstIdx = plan.trimmedIndices.first ?? 0
            return items[firstIdx].creationDate
        }()

        let activeDecoder = decoderOverride ?? ImageDownsampleDecoder(use16BitWorkingFormat: configuration.quality.is10Bit)
        let assetCache = BurstLibraryService.shared.fetchExistingAssets(for: items)
        let flowEngine = configuration.smoothInterpolation ? (try? OpticalFlowEngine(decoder: activeDecoder, gate: gate)) : nil

        let totalPairs = plan.pairs.count
        var nextPairIndex = resumeCheckpoint?.nextPairIndex ?? 0
        var writtenFrames: Int64 = resumeCheckpoint?.writtenFrameCount ?? 0
        var completedSegmentNames: [String] = resumeCheckpoint?.completedSegmentNames ?? []
        let resumedStartPhoto = resumeCheckpoint != nil ? (nextPairIndex + 1) : nil

        var resolvedWidth = Int(initialSize.width)
        var resolvedHeight = Int(initialSize.height)

        var segmentCounter = completedSegmentNames.count
        let emaLock = OSAllocatedUnfairLock<Double?>(initialState: nil)
        let exportClock = ContinuousClock()
        let exportStartInstant = exportClock.now
        var accumulatedTimings = StageTimingBreakdown()

        let bgTaskFlag = OSAllocatedUnfairLock(initialState: UIBackgroundTaskIdentifier.invalid)
        let lifecycleToken = gate.addLifecycleObserver(
            onBackground: {
                DispatchQueue.main.async {
                    let taskID = UIApplication.shared.beginBackgroundTask(withName: "ChopFlushSegment") {
                        let existing = bgTaskFlag.withLock { id -> UIBackgroundTaskIdentifier in
                            let current = id
                            id = .invalid
                            return current
                        }
                        if existing != .invalid {
                            UIApplication.shared.endBackgroundTask(existing)
                        }
                    }
                    bgTaskFlag.withLock { $0 = taskID }
                }
            },
            onForeground: {}
        )

        defer {
            gate.removeLifecycleObserver(lifecycleToken)
            let pendingID = bgTaskFlag.withLock { id -> UIBackgroundTaskIdentifier in
                let current = id
                id = .invalid
                return current
            }
            if pendingID != .invalid {
                DispatchQueue.main.async {
                    UIApplication.shared.endBackgroundTask(pendingID)
                }
            }
            flowEngine?.flushCaches()
            activeDecoder.clearCaches()
        }

        let sourcePoolCapacity = 3
        var sourcePool = try PixelBufferPoolBox(
            width: resolvedWidth,
            height: resolvedHeight,
            pixelFormat: kCVPixelFormatType_32BGRA,
            capacity: sourcePoolCapacity
        )
        var warpStagingBuffer: CVPixelBuffer? = configuration.quality.is10Bit
            ? try createSingleStagingBuffer(width: resolvedWidth, height: resolvedHeight)
            : nil

        while nextPairIndex < totalPairs {
            if isCancelled {
                CheckpointStore.removeJob(jobID: jobID)
                throw SegmentedExportError.cancelled
            }

            if gate.isBackgrounded {
                let checkpoint = ExportCheckpoint(
                    jobID: jobID,
                    configuration: configuration,
                    sourceItems: items,
                    outputWidth: resolvedWidth,
                    outputHeight: resolvedHeight,
                    nextPairIndex: nextPairIndex,
                    writtenFrameCount: writtenFrames,
                    completedSegmentNames: completedSegmentNames,
                    createdAt: Date(),
                    originalCreationDate: originalCreationDate
                )
                try? CheckpointStore.save(checkpoint)
                throw SegmentedExportError.pausedForBackground(checkpoint: checkpoint)
            }

            let segEnd = min(totalPairs, nextPairIndex + Self.pairsPerSegment)
            let isLastSegment = (segEnd == totalPairs)
            let segmentName = String(format: "seg_%03d.mov", segmentCounter)
            let segmentURL = jobDir.appendingPathComponent(segmentName)
            try? FileManager.default.removeItem(at: segmentURL)

            let spec = SegmentEncodingSpec(
                segmentIndex: segmentCounter,
                startPairIndex: nextPairIndex,
                endPairIndexExclusive: segEnd,
                includeTrailingHold: isLastSegment && plan.trailingHoldSteps > 0,
                segmentURL: segmentURL
            )

            let (writer, videoInput, adaptor, actualSize, actualUses10Bit) = try createSegmentWriterWithFallback(
                url: segmentURL,
                preferredSize: CGSize(width: resolvedWidth, height: resolvedHeight),
                quality: configuration.quality,
                creationDate: originalCreationDate
            )

            if Int(actualSize.width) != resolvedWidth || Int(actualSize.height) != resolvedHeight {
                resolvedWidth = Int(actualSize.width)
                resolvedHeight = Int(actualSize.height)
                sourcePool.flush()
                sourcePool = try PixelBufferPoolBox(
                    width: resolvedWidth,
                    height: resolvedHeight,
                    pixelFormat: kCVPixelFormatType_32BGRA,
                    capacity: sourcePoolCapacity
                )
                warpStagingBuffer = actualUses10Bit
                    ? try createSingleStagingBuffer(width: resolvedWidth, height: resolvedHeight)
                    : nil
            }

            do {
                let (segmentFrames, segTiming) = try await encodeSegment(
                    spec: spec,
                    plan: plan,
                    items: items,
                    assetCache: assetCache,
                    decoder: activeDecoder,
                    configuration: configuration,
                    writer: writer,
                    videoInput: videoInput,
                    adaptor: adaptor,
                    sourcePool: sourcePool,
                    warpStagingBuffer: warpStagingBuffer,
                    flowEngine: flowEngine,
                    outputSize: actualSize,
                    uses10BitAdaptor: actualUses10Bit,
                    onPairFinished: { [thermalGuard = self.thermalGuard] completedPairIdx, pairElapsed in
                        let currentEma: Double? = emaLock.withLock { state in
                            if completedPairIdx >= 5 {
                                if let prev = state {
                                    state = 0.25 * pairElapsed + 0.75 * prev
                                } else {
                                    state = pairElapsed
                                }
                            }
                            return state
                        }
                        let remainingPairs = max(0, totalPairs - completedPairIdx)
                        let eta = currentEma.map { $0 * Double(remainingPairs) }
                        let thermalPolicy = thermalGuard.policy(for: configuration.quality)
                        onProgress(ExportProgressUpdate(
                            completedPairs: completedPairIdx,
                            totalPairs: totalPairs,
                            fractionCompleted: min(0.97, Double(completedPairIdx) / Double(max(1, totalPairs))),
                            estimatedRemainingSeconds: eta,
                            isThermalThrottling: thermalPolicy.isThrottling,
                            resumedFromPhotoIndex: resumedStartPhoto
                        ))
                    },
                    clock: exportClock
                )

                accumulatedTimings.decodeMs += segTiming.decodeMs
                accumulatedTimings.opticalFlowMs += segTiming.opticalFlowMs
                accumulatedTimings.metalWarpMs += segTiming.metalWarpMs
                accumulatedTimings.encodeAppendMs += segTiming.encodeAppendMs

                completedSegmentNames.append(segmentName)
                segmentCounter += 1
                nextPairIndex = segEnd
                writtenFrames += segmentFrames

                sourcePool.flush()
                flowEngine?.flushCaches()
                activeDecoder.clearCaches()

                let checkpoint = ExportCheckpoint(
                    jobID: jobID,
                    configuration: configuration,
                    sourceItems: items,
                    outputWidth: resolvedWidth,
                    outputHeight: resolvedHeight,
                    nextPairIndex: nextPairIndex,
                    writtenFrameCount: writtenFrames,
                    completedSegmentNames: completedSegmentNames,
                    createdAt: Date(),
                    originalCreationDate: originalCreationDate
                )
                try CheckpointStore.save(checkpoint)

                // Re-verify remaining disk headroom after every 25-pair segment
                let remainingFraction = Double(max(0, totalPairs - nextPairIndex)) / Double(max(1, totalPairs))
                if remainingFraction > 0.05 {
                    try thermalGuard.checkDiskSpace(
                        estimatedOutputBytes: Int64(Double(estimatedBytes) * remainingFraction)
                    )
                }
            } catch GPUExecutionError.applicationInBackground {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: segmentURL)
                let checkpoint = ExportCheckpoint(
                    jobID: jobID,
                    configuration: configuration,
                    sourceItems: items,
                    outputWidth: resolvedWidth,
                    outputHeight: resolvedHeight,
                    nextPairIndex: nextPairIndex,
                    writtenFrameCount: writtenFrames,
                    completedSegmentNames: completedSegmentNames,
                    createdAt: Date(),
                    originalCreationDate: originalCreationDate
                )
                try? CheckpointStore.save(checkpoint)
                throw SegmentedExportError.pausedForBackground(checkpoint: checkpoint)
            } catch {
                writer.cancelWriting()
                try? FileManager.default.removeItem(at: segmentURL)
                if isCancelled {
                    CheckpointStore.removeJob(jobID: jobID)
                    throw SegmentedExportError.cancelled
                }
                if case SegmentedExportError.cancelled = error {
                    CheckpointStore.removeJob(jobID: jobID)
                }
                throw error
            }
        }

        sourcePool.flush()
        warpStagingBuffer = nil
        flowEngine?.flushCaches()

        onProgress(ExportProgressUpdate(
            completedPairs: totalPairs,
            totalPairs: totalPairs,
            fractionCompleted: 0.98,
            estimatedRemainingSeconds: 1.0,
            isThermalThrottling: thermalGuard.policy(for: configuration.quality).isThrottling,
            resumedFromPhotoIndex: resumedStartPhoto
        ))

        let segmentURLs = completedSegmentNames.map { jobDir.appendingPathComponent($0) }
        let finalURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("chop_export_\(jobID).mov")
        try? FileManager.default.removeItem(at: finalURL)

        let stitchStart = exportClock.now
        try await stitchSegmentsPassthrough(
            segmentURLs: segmentURLs,
            outputURL: finalURL,
            creationDate: originalCreationDate
        )
        accumulatedTimings.stitchMs = Self.elapsedMs(from: stitchStart, to: exportClock.now)
        accumulatedTimings.totalMs = Self.elapsedMs(from: exportStartInstant, to: exportClock.now)

        CheckpointStore.removeJob(jobID: jobID)

        onProgress(ExportProgressUpdate(
            completedPairs: totalPairs,
            totalPairs: totalPairs,
            fractionCompleted: 1.0,
            estimatedRemainingSeconds: 0,
            isThermalThrottling: false,
            resumedFromPhotoIndex: resumedStartPhoto
        ))

        return ExportJobOutput(
            videoURL: finalURL,
            outputWidth: resolvedWidth,
            outputHeight: resolvedHeight,
            totalWrittenFrames: writtenFrames,
            durationSeconds: Double(writtenFrames) / Double(TimelinePlan.fps),
            originalCreationDate: originalCreationDate,
            completedSegmentCount: segmentURLs.count,
            stageTimings: accumulatedTimings
        )
    }

    static func elapsedMs(from start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: end)
        return (Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18) * 1000.0
    }

    private func encodeSegment(
        spec: SegmentEncodingSpec,
        plan: TimelinePlan,
        items: [FrameSourceItem],
        assetCache: [String: PHAsset],
        decoder: ImageDownsampleDecoder,
        configuration: ExportConfiguration,
        writer: AVAssetWriter,
        videoInput: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        sourcePool: PixelBufferPoolBox,
        warpStagingBuffer: CVPixelBuffer?,
        flowEngine: OpticalFlowEngine?,
        outputSize: CGSize,
        uses10BitAdaptor: Bool,
        onPairFinished: @escaping @Sendable (Int, Double) -> Void,
        clock: ContinuousClock
    ) async throws -> (Int64, StageTimingBreakdown) {
        writer.startSession(atSourceTime: .zero)

        let writerQueue = DispatchQueue(label: "com.chopapp.exporter.writer.\(spec.segmentIndex)", qos: .userInitiated)
        let aspectFill = !configuration.aspectRatio.usesAspectFit
        let is10Bit = uses10BitAdaptor
        let useSmoothing = configuration.smoothInterpolation && flowEngine != nil

        // Bounded pull-driven queue: VideoToolbox requests media data on writerQueue without busy polling
        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Int64, StageTimingBreakdown), Error>) in
            let state = SegmentPullState(
                spec: spec,
                plan: plan,
                items: items,
                assetCache: assetCache,
                decoder: decoder,
                sourcePool: sourcePool,
                warpStagingBuffer: warpStagingBuffer,
                flowEngine: flowEngine,
                outputSize: outputSize,
                aspectFill: aspectFill,
                is10Bit: is10Bit,
                useSmoothing: useSmoothing,
                quality: configuration.quality,
                gate: self.gate,
                thermalGuard: self.thermalGuard,
                isCancelledCheck: { [weak self] in self?.isCancelled ?? true },
                onPairFinished: onPairFinished,
                clock: clock
            )

            videoInput.requestMediaDataWhenReady(on: writerQueue) {
                guard !state.hasFinished else { return }
                do {
                    let done = try state.drainWhileReady(videoInput: videoInput, adaptor: adaptor)
                    if done {
                        state.markFinished()
                        videoInput.markAsFinished()
                        writer.finishWriting {
                            if writer.status == .completed {
                                continuation.resume(returning: (state.segmentWrittenFrames, state.timings))
                            } else {
                                let msg = writer.error?.localizedDescription ?? "status=\(writer.status.rawValue)"
                                continuation.resume(throwing: SegmentedExportError.encodingFailed(msg))
                            }
                        }
                    }
                } catch {
                    state.markFinished()
                    videoInput.markAsFinished()
                    continuation.resume(throwing: error)
                }
            }
        }

        return result
    }

    private func createSegmentWriterWithFallback(
        url: URL,
        preferredSize: CGSize,
        quality: ExportQuality,
        creationDate: Date?
    ) throws -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor, CGSize, Bool) {
        var candidateSize = preferredSize
        var lastError: Error = SegmentedExportError.writerSetupFailed("Không tìm được cấu hình phần cứng phù hợp")

        while true {
            let configs = candidateEncoderSettings(size: candidateSize, quality: quality)
            for config in configs {
                try? FileManager.default.removeItem(at: url)
                do {
                    let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
                    if let creationDate {
                        let item = AVMutableMetadataItem()
                        item.identifier = .quickTimeMetadataCreationDate
                        item.value = ISO8601DateFormatter().string(from: creationDate) as NSString
                        writer.metadata = [item]
                    }

                    guard writer.canApply(outputSettings: config.videoSettings, forMediaType: .video) else {
                        continue
                    }

                    let input = AVAssetWriterInput(mediaType: .video, outputSettings: config.videoSettings)
                    input.expectsMediaDataInRealTime = false

                    guard writer.canAdd(input) else { continue }
                    writer.add(input)

                    let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                        assetWriterInput: input,
                        sourcePixelBufferAttributes: config.pixelBufferAttributes
                    )
                    guard writer.startWriting() else {
                        if let err = writer.error { lastError = err }
                        writer.cancelWriting()
                        continue
                    }
                    return (writer, input, adaptor, candidateSize, config.is10Bit)
                } catch {
                    lastError = error
                }
            }

            if let smaller = AspectRatioOption.fallbackSize(from: candidateSize) {
                candidateSize = smaller
            } else {
                throw lastError
            }
        }
    }

    private func candidateEncoderSettings(
        size: CGSize,
        quality: ExportQuality
    ) -> [(videoSettings: [String: Any], pixelBufferAttributes: [String: Any], is10Bit: Bool)] {
        let width = Int(size.width)
        let height = Int(size.height)
        let colorProperties: [String: Any] = [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
        ]

        func makePixelAttrs(format: OSType) -> [String: Any] {
            [
                kCVPixelBufferPixelFormatTypeKey as String: format,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
        }

        var list: [(videoSettings: [String: Any], pixelBufferAttributes: [String: Any], is10Bit: Bool)] = []

        if quality.is10Bit {
            let main10Settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: colorProperties,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: quality.targetBitrate,
                    AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main10_AutoLevel as String,
                    AVVideoMaxKeyFrameIntervalKey: quality.maxKeyFrameInterval,
                    AVVideoAllowFrameReorderingKey: false
                ]
            ]
            list.append((main10Settings, makePixelAttrs(format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange), true))
        }

        let main8Settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProperties,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: quality.targetBitrate,
                AVVideoProfileLevelKey: kVTProfileLevel_HEVC_Main_AutoLevel as String,
                AVVideoMaxKeyFrameIntervalKey: quality.maxKeyFrameInterval,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        list.append((main8Settings, makePixelAttrs(format: kCVPixelFormatType_32BGRA), false))

        #if targetEnvironment(simulator)
        let simH264Settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: colorProperties,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: min(quality.targetBitrate, 50_000_000),
                AVVideoMaxKeyFrameIntervalKey: quality.maxKeyFrameInterval,
                AVVideoAllowFrameReorderingKey: false
            ]
        ]
        list.append((simH264Settings, makePixelAttrs(format: kCVPixelFormatType_32BGRA), false))
        #endif

        return list
    }

    private func createSingleStagingBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let created = buffer else {
            throw ImageDecodeError.pixelBufferAllocationFailed
        }
        ImageDownsampleDecoder.attachDisplayP3ColorSpace(to: created)
        return created
    }

    private func stitchSegmentsPassthrough(
        segmentURLs: [URL],
        outputURL: URL,
        creationDate: Date?
    ) async throws {
        guard !segmentURLs.isEmpty else {
            throw SegmentedExportError.stitchFailed("Không có phân đoạn nào để ghép")
        }

        if segmentURLs.count == 1 {
            try FileManager.default.moveItem(at: segmentURLs[0], to: outputURL)
            return
        }

        let composition = AVMutableComposition()
        guard let compositionTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw SegmentedExportError.stitchFailed("Không tạo được track video ghép nối")
        }

        var cursor: CMTime = .zero
        for segURL in segmentURLs {
            let asset = AVURLAsset(url: segURL)
            let tracks = try await asset.loadTracks(withMediaType: .video)
            guard let track = tracks.first else { continue }
            let timeRange = try await track.load(.timeRange)
            try compositionTrack.insertTimeRange(timeRange, of: track, at: cursor)
            cursor = CMTimeAdd(cursor, timeRange.duration)
        }

        guard let exportSession = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw SegmentedExportError.stitchFailed("Không khởi tạo được AVAssetExportSession Passthrough")
        }

        exportSession.outputURL = outputURL
        exportSession.outputFileType = .mov
        exportSession.shouldOptimizeForNetworkUse = false

        if let creationDate {
            let item = AVMutableMetadataItem()
            item.identifier = .quickTimeMetadataCreationDate
            item.value = ISO8601DateFormatter().string(from: creationDate) as NSString
            exportSession.metadata = [item]
        }

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            exportSession.exportAsynchronously {
                continuation.resume()
            }
        }

        guard exportSession.status == .completed else {
            let msg = exportSession.error?.localizedDescription ?? "status=\(exportSession.status.rawValue)"
            throw SegmentedExportError.stitchFailed(msg)
        }
    }
}

private final class SegmentPullState: @unchecked Sendable {
    private let spec: SegmentEncodingSpec
    private let plan: TimelinePlan
    private let items: [FrameSourceItem]
    private let assetCache: [String: PHAsset]
    private let decoder: ImageDownsampleDecoder
    private let sourcePool: PixelBufferPoolBox
    private let warpStagingBuffer: CVPixelBuffer?
    private let flowEngine: OpticalFlowEngine?
    private let outputSize: CGSize
    private let aspectFill: Bool
    private let is10Bit: Bool
    private let useSmoothing: Bool
    private let quality: ExportQuality
    private let gate: GPUExecutionGate
    private let thermalGuard: DiskAndThermalGuard
    private let isCancelledCheck: () -> Bool
    private let onPairFinished: @Sendable (Int, Double) -> Void
    private let clock: ContinuousClock

    private var currentPairIndex: Int
    private var currentPairSpecs: [TimelineFrameSpec] = []
    private var currentSpecCursor: Int = 0
    private var trailingHoldRemaining: Int

    private var currentSourceIndex: Int = -1
    private var currentSourceBuffer: CVPixelBuffer?
    private var currentTargetIndex: Int = -1
    private var currentTargetBuffer: CVPixelBuffer?
    private var currentFlowResult: OpticalFlowPairResult?
    private var pairStartInstant: ContinuousClock.Instant?

    private(set) var segmentWrittenFrames: Int64 = 0
    private(set) var hasFinished: Bool = false
    private(set) var timings = StageTimingBreakdown()

    func markFinished() {
        hasFinished = true
    }

    init(
        spec: SegmentEncodingSpec,
        plan: TimelinePlan,
        items: [FrameSourceItem],
        assetCache: [String: PHAsset],
        decoder: ImageDownsampleDecoder,
        sourcePool: PixelBufferPoolBox,
        warpStagingBuffer: CVPixelBuffer?,
        flowEngine: OpticalFlowEngine?,
        outputSize: CGSize,
        aspectFill: Bool,
        is10Bit: Bool,
        useSmoothing: Bool,
        quality: ExportQuality,
        gate: GPUExecutionGate,
        thermalGuard: DiskAndThermalGuard,
        isCancelledCheck: @escaping () -> Bool,
        onPairFinished: @escaping @Sendable (Int, Double) -> Void,
        clock: ContinuousClock
    ) {
        self.spec = spec
        self.plan = plan
        self.items = items
        self.assetCache = assetCache
        self.decoder = decoder
        self.sourcePool = sourcePool
        self.warpStagingBuffer = warpStagingBuffer
        self.flowEngine = flowEngine
        self.outputSize = outputSize
        self.aspectFill = aspectFill
        self.is10Bit = is10Bit
        self.useSmoothing = useSmoothing
        self.quality = quality
        self.gate = gate
        self.thermalGuard = thermalGuard
        self.isCancelledCheck = isCancelledCheck
        self.onPairFinished = onPairFinished
        self.clock = clock
        self.currentPairIndex = spec.startPairIndex
        self.trailingHoldRemaining = spec.includeTrailingHold ? plan.trailingHoldSteps : 0
    }

    func drainWhileReady(
        videoInput: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) throws -> Bool {
        while videoInput.isReadyForMoreMediaData {
            let segmentDone: Bool = try autoreleasepool {
                if isCancelledCheck() {
                    throw SegmentedExportError.cancelled
                }
                try gate.checkPermitted()

                if currentPairIndex < spec.endPairIndexExclusive {
                    if currentSpecCursor >= currentPairSpecs.count {
                        try preparePair(at: currentPairIndex)
                    }

                    let frameSpec = currentPairSpecs[currentSpecCursor]
                    try appendSingleFrame(frameSpec: frameSpec, adaptor: adaptor)
                    currentSpecCursor += 1

                    if currentSpecCursor >= currentPairSpecs.count {
                        let elapsed: Double
                        if let start = pairStartInstant {
                            let d = start.duration(to: clock.now)
                            elapsed = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
                        } else {
                            elapsed = 0.1
                        }
                        currentPairIndex += 1
                        currentFlowResult = nil
                        onPairFinished(currentPairIndex, elapsed)
                    }

                    let policy = thermalGuard.policy(for: quality)
                    if policy.cooldownMillisecondsEvery5Frames > 0 && (segmentWrittenFrames % 5 == 0) {
                        Thread.sleep(forTimeInterval: Double(policy.cooldownMillisecondsEvery5Frames) / 1000.0)
                    }
                    return false
                }

                if trailingHoldRemaining > 0, let holdIndex = plan.trailingHoldIndex {
                    let holdBuffer = try ensureBuffer(forItemIndex: holdIndex)
                    try appendExactBuffer(holdBuffer, adaptor: adaptor)
                    trailingHoldRemaining -= 1
                    return false
                }

                currentSourceBuffer = nil
                currentTargetBuffer = nil
                currentFlowResult = nil
                return true
            }

            if segmentDone {
                return true
            }
        }
        return false
    }

    private func preparePair(at pairIndex: Int) throws {
        let pair = plan.pairs[pairIndex]
        pairStartInstant = clock.now
        currentPairSpecs = plan.frameSpecsForPair(at: pairIndex)
        currentSpecCursor = 0

        // Rolling reuse: previous target becomes new source without re-decoding
        if currentTargetIndex == pair.sourceIndex, let reused = currentTargetBuffer {
            currentSourceIndex = pair.sourceIndex
            currentSourceBuffer = reused
            currentTargetIndex = -1
            currentTargetBuffer = nil
        } else if currentSourceIndex != pair.sourceIndex {
            currentSourceBuffer = nil
            currentSourceBuffer = try decodeItemSync(at: pair.sourceIndex)
            currentSourceIndex = pair.sourceIndex
        }

        if currentTargetIndex != pair.targetIndex {
            currentTargetBuffer = nil
            currentTargetBuffer = try decodeItemSync(at: pair.targetIndex)
            currentTargetIndex = pair.targetIndex
        }

        let needsInterpolatedFrames = useSmoothing && currentPairSpecs.contains { !$0.isExactSourceFrame }
        if needsInterpolatedFrames,
           let engine = flowEngine,
           let srcBuf = currentSourceBuffer,
           let dstBuf = currentTargetBuffer {
            let policy = thermalGuard.policy(for: quality)
            let t0 = clock.now
            currentFlowResult = try engine.computeFlowPairSync(
                frameA: srcBuf,
                frameB: dstBuf,
                accuracy: policy.flowAccuracy
            )
            timings.opticalFlowMs += SegmentedVideoExporter.elapsedMs(from: t0, to: clock.now)
        } else {
            currentFlowResult = nil
        }
    }

    private func appendSingleFrame(
        frameSpec: TimelineFrameSpec,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) throws {
        guard let srcBuf = currentSourceBuffer, let dstBuf = currentTargetBuffer else {
            throw ImageDecodeError.pixelBufferAllocationFailed
        }

        // Tier 3: k=0 (and hold frames, or when smoothing disabled) write exact source frame without resampling
        if frameSpec.isExactSourceFrame || !useSmoothing || currentFlowResult == nil {
            let exactBuf = (frameSpec.exactFrameIndex == currentTargetIndex) ? dstBuf : srcBuf
            try appendExactBuffer(exactBuf, adaptor: adaptor)
            return
        }

        guard let flowEngine, let flowResult = currentFlowResult else {
            let fallbackBuf = frameSpec.alpha < 0.5 ? srcBuf : dstBuf
            try appendExactBuffer(fallbackBuf, adaptor: adaptor)
            return
        }

        guard let pool = adaptor.pixelBufferPool else {
            throw ImageDecodeError.pixelBufferAllocationFailed
        }

        var rawOutBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &rawOutBuffer) == kCVReturnSuccess,
              let outBuffer = rawOutBuffer else {
            throw ImageDecodeError.pixelBufferAllocationFailed
        }

        let warpStart = clock.now
        if is10Bit, let staging = warpStagingBuffer {
            try flowEngine.warpFrameSync(
                frameA: srcBuf,
                frameB: dstBuf,
                flowResult: flowResult,
                alpha: frameSpec.alpha,
                into: staging
            )
            decoder.renderPixelBuffer(staging, to: outBuffer)
        } else {
            try flowEngine.warpFrameSync(
                frameA: srcBuf,
                frameB: dstBuf,
                flowResult: flowResult,
                alpha: frameSpec.alpha,
                into: outBuffer
            )
        }
        timings.metalWarpMs += SegmentedVideoExporter.elapsedMs(from: warpStart, to: clock.now)

        try appendPreparedPixelBuffer(outBuffer, adaptor: adaptor)
    }

    private func appendExactBuffer(
        _ sourceBuffer: CVPixelBuffer,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) throws {
        if !is10Bit {
            ImageDownsampleDecoder.attachDisplayP3ColorSpace(to: sourceBuffer)
            try appendPreparedPixelBuffer(sourceBuffer, adaptor: adaptor)
            return
        }

        guard let pool = adaptor.pixelBufferPool else {
            throw ImageDecodeError.pixelBufferAllocationFailed
        }
        var rawOutBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &rawOutBuffer) == kCVReturnSuccess,
              let outBuffer = rawOutBuffer else {
            throw ImageDecodeError.pixelBufferAllocationFailed
        }
        decoder.renderPixelBuffer(sourceBuffer, to: outBuffer)
        try appendPreparedPixelBuffer(outBuffer, adaptor: adaptor)
    }

    private func appendPreparedPixelBuffer(
        _ pixelBuffer: CVPixelBuffer,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) throws {
        let t0 = clock.now
        let pts = CMTime(
            value: segmentWrittenFrames * TimelinePlan.frameDurationValue,
            timescale: TimelinePlan.timescale
        )
        guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
            throw SegmentedExportError.encodingFailed("adaptor.append thất bại tại khung \(segmentWrittenFrames)")
        }
        timings.encodeAppendMs += SegmentedVideoExporter.elapsedMs(from: t0, to: clock.now)
        segmentWrittenFrames += 1
    }

    private func ensureBuffer(forItemIndex itemIndex: Int) throws -> CVPixelBuffer {
        if currentSourceIndex == itemIndex, let buf = currentSourceBuffer {
            return buf
        }
        if currentTargetIndex == itemIndex, let buf = currentTargetBuffer {
            return buf
        }
        let decoded = try decodeItemSync(at: itemIndex)
        currentTargetIndex = itemIndex
        currentTargetBuffer = decoded
        return decoded
    }

    private func decodeItemSync(at itemIndex: Int) throws -> CVPixelBuffer {
        let t0 = clock.now
        defer { timings.decodeMs += SegmentedVideoExporter.elapsedMs(from: t0, to: clock.now) }
        let buffer = try sourcePool.dequeueBuffer()
        let item = items[itemIndex]

        if let url = item.stagedFileURL {
            try decoder.decodeURLSync(url: url, targetSize: outputSize, aspectFill: aspectFill, into: buffer)
            return buffer
        }

        guard let asset = BurstLibraryService.shared.resolveAsset(for: item, assetCache: assetCache) else {
            throw ImageDecodeError.photoAssetMissing
        }

        // Layer 1: Direct file URL on writerQueue (zero full-file Data copy in RAM)
        let editSem = DispatchSemaphore(value: 0)
        var resolvedURL: URL?
        let editOptions = PHContentEditingInputRequestOptions()
        editOptions.isNetworkAccessAllowed = true
        editOptions.canHandleAdjustmentData = { _ in true }
        asset.requestContentEditingInput(with: editOptions) { input, _ in
            resolvedURL = input?.fullSizeImageURL
            editSem.signal()
        }
        editSem.wait()

        if let url = resolvedURL {
            try decoder.decodeURLSync(url: url, targetSize: outputSize, aspectFill: aspectFill, into: buffer)
            return buffer
        }

        // Layer 2: Stream PHAssetResource directly to a short-lived temp file (works on all burst sub-assets)
        let resources = PHAssetResource.assetResources(for: asset)
        if let resource = resources.first(where: { $0.type == .fullSizePhoto })
            ?? resources.first(where: { $0.type == .photo })
            ?? resources.first(where: { $0.type == .alternatePhoto })
            ?? resources.first {
            let ext = (resource.originalFilename as NSString).pathExtension
            let safeExt = ext.isEmpty ? "heic" : ext
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("chop_exp_res_\(UUID().uuidString).\(safeExt)")
            defer { try? FileManager.default.removeItem(at: tempURL) }

            let resOptions = PHAssetResourceRequestOptions()
            resOptions.isNetworkAccessAllowed = true
            let resSem = DispatchSemaphore(value: 0)
            var resError: Error?
            PHAssetResourceManager.default().writeData(for: resource, toFile: tempURL, options: resOptions) { error in
                resError = error
                resSem.signal()
            }
            resSem.wait()

            if resError == nil, FileManager.default.fileExists(atPath: tempURL.path) {
                try decoder.decodeURLSync(url: tempURL, targetSize: outputSize, aspectFill: aspectFill, into: buffer)
                return buffer
            }
        }

        // Layer 3: PHImageManager data fallback
        var fallbackData: Data?
        var fallbackError: Error?
        let imgOptions = PHImageRequestOptions()
        imgOptions.isSynchronous = true
        imgOptions.isNetworkAccessAllowed = true
        imgOptions.deliveryMode = .highQualityFormat
        imgOptions.version = .current
        PHImageManager.default().requestImageDataAndOrientation(for: asset, options: imgOptions) { data, _, _, info in
            fallbackData = data
            fallbackError = info?[PHImageErrorKey] as? Error
        }
        if let fallbackError { throw fallbackError }
        guard let data = fallbackData else { throw ImageDecodeError.invalidImageSource }
        try decoder.decodeDataSync(data: data, targetSize: outputSize, aspectFill: aspectFill, into: buffer)
        return buffer
    }
}
