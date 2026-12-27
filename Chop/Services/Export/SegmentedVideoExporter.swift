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
            return "Đã huỷ xuất video."
        case .pausedForBackground:
            return "Đã tạm lưu tiến trình khi chuyển sang nền."
        case let .writerSetupFailed(detail):
            return "Không khởi tạo được bộ mã hoá video (\(detail))."
        case let .encodingFailed(detail):
            return "Lỗi khi mã hoá khung hình (\(detail))."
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

private struct PreparedPairPayload {
    let pairIndex: Int
    let sourceIndex: Int
    let targetIndex: Int
    let sourceBuffer: CVPixelBuffer
    let targetBuffer: CVPixelBuffer
    let flowResult: OpticalFlowPairResult?
    let decodeMs: Double
    let flowMs: Double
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
        recordMetrics: Bool = true,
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
        let peakMemLock = OSAllocatedUnfairLock<Double>(initialState: MemoryAndSpeedProbe.currentFootprintMB())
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

        // Fixed 4-buffer pool allows 2 active frames + 1 lookahead frame without exceeding ~320MB RAM
        let sourcePoolCapacity = 4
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
                        let sampleMB = MemoryAndSpeedProbe.currentFootprintMB()
                        peakMemLock.withLock { peak in
                            if sampleMB > peak { peak = sampleMB }
                        }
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
                            fractionCompleted: min(0.95, Double(completedPairIdx) / Double(max(1, totalPairs))),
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

        // Optional audio mix step (pre-renders trimmed/looped/faded M4A so video mux stays lossless passthrough)
        var mixedAudioURL: URL?
        if let audioConfig = configuration.audioTrack {
            onProgress(ExportProgressUpdate(
                completedPairs: totalPairs,
                totalPairs: totalPairs,
                fractionCompleted: 0.96,
                estimatedRemainingSeconds: 1.0,
                isThermalThrottling: false,
                resumedFromPhotoIndex: resumedStartPhoto
            ))
            let audioStart = exportClock.now
            let tempAudioURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("chop_mix_\(jobID).m4a")
            let targetDuration = CMTime(
                value: writtenFrames * TimelinePlan.frameDurationValue,
                timescale: TimelinePlan.timescale
            )
            _ = try await AudioTrackEngine.exportMixedAudio(
                for: audioConfig,
                targetDuration: targetDuration,
                to: tempAudioURL
            )
            mixedAudioURL = tempAudioURL
            accumulatedTimings.audioMixMs = Self.elapsedMs(from: audioStart, to: exportClock.now)
        }
        defer {
            if let mixedAudioURL {
                try? FileManager.default.removeItem(at: mixedAudioURL)
            }
        }

        onProgress(ExportProgressUpdate(
            completedPairs: totalPairs,
            totalPairs: totalPairs,
            fractionCompleted: 0.98,
            estimatedRemainingSeconds: 0.5,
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
            mixedAudioURL: mixedAudioURL,
            outputURL: finalURL,
            creationDate: originalCreationDate
        )
        accumulatedTimings.stitchMs = Self.elapsedMs(from: stitchStart, to: exportClock.now)
        accumulatedTimings.totalMs = Self.elapsedMs(from: exportStartInstant, to: exportClock.now)

        CheckpointStore.removeJob(jobID: jobID)

        if recordMetrics {
            #if targetEnvironment(simulator)
            let isSim = true
            #else
            let isSim = false
            #endif
            let record = ExportTimingRecord(
                id: UUID(),
                date: Date(),
                deviceModel: MemoryAndSpeedProbe.deviceModelIdentifier(),
                isSimulator: isSim,
                sourcePhotoCount: plan.trimmedIndices.count,
                outputFrameCount: Int(writtenFrames),
                outputWidth: resolvedWidth,
                outputHeight: resolvedHeight,
                smoothEnabled: configuration.smoothInterpolation,
                hasAudio: configuration.audioTrack != nil,
                stageTimings: accumulatedTimings,
                peakMemoryMB: peakMemLock.withLock { $0 }
            )
            PerformanceMetricsStore.shared.record(record)
        }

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

        // Bounded producer overlaps ImageIO decode + 1280px downscale + Vision flow while AVAssetWriter encodes
        let prefetcher = BoundedSegmentPrefetcher(
            spec: spec,
            plan: plan,
            items: items,
            assetCache: assetCache,
            decoder: decoder,
            sourcePool: sourcePool,
            flowEngine: flowEngine,
            outputSize: outputSize,
            aspectFill: aspectFill,
            useSmoothing: useSmoothing,
            quality: configuration.quality,
            gate: self.gate,
            thermalGuard: self.thermalGuard,
            isCancelledCheck: { [weak self] in self?.isCancelled ?? true },
            clock: clock
        )
        prefetcher.start()

        let result = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Int64, StageTimingBreakdown), Error>) in
            let state = SegmentPullState(
                spec: spec,
                plan: plan,
                prefetcher: prefetcher,
                decoder: decoder,
                warpStagingBuffer: warpStagingBuffer,
                flowEngine: flowEngine,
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
                        prefetcher.stop()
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
                    prefetcher.stop()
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
        mixedAudioURL: URL?,
        outputURL: URL,
        creationDate: Date?
    ) async throws {
        guard !segmentURLs.isEmpty else {
            throw SegmentedExportError.stitchFailed("Không có phân đoạn nào để ghép")
        }

        if segmentURLs.count == 1 && mixedAudioURL == nil {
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

        if let audioURL = mixedAudioURL {
            let audioAsset = AVURLAsset(url: audioURL)
            let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
            if let audioTrack = audioTracks.first,
               let compAudioTrack = composition.addMutableTrack(
                withMediaType: .audio,
                preferredTrackID: kCMPersistentTrackID_Invalid
               ) {
                let audioRange = try await audioTrack.load(.timeRange)
                let clampedDur = CMTimeMinimum(audioRange.duration, cursor)
                if clampedDur > .zero {
                    try compAudioTrack.insertTimeRange(
                        CMTimeRange(start: audioRange.start, duration: clampedDur),
                        of: audioTrack,
                        at: .zero
                    )
                }
            }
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

/// Bounded lookahead producer built on NSCondition (zero DispatchSemaphore deinit traps).
/// Decodes up to 2 frames concurrently via thread-safe CGContext while overlapping Vision flow and AVAssetWriter encoding.
private final class BoundedSegmentPrefetcher: @unchecked Sendable {
    private let spec: SegmentEncodingSpec
    private let plan: TimelinePlan
    private let items: [FrameSourceItem]
    private let assetCache: [String: PHAsset]
    private let decoder: ImageDownsampleDecoder
    private let sourcePool: PixelBufferPoolBox
    private let flowEngine: OpticalFlowEngine?
    private let outputSize: CGSize
    private let aspectFill: Bool
    private let useSmoothing: Bool
    private let quality: ExportQuality
    private let gate: GPUExecutionGate
    private let thermalGuard: DiskAndThermalGuard
    private let isCancelledCheck: () -> Bool
    private let clock: ContinuousClock

    private let producerQueue = DispatchQueue(label: "com.chopapp.exporter.prefetch", qos: .userInitiated)
    private let decodeQueue = DispatchQueue(label: "com.chopapp.exporter.decode", qos: .userInitiated, attributes: .concurrent)
    private let condition = NSCondition()
    // Max 1 prepared pair buffered ahead + 1 in-flight lookahead decode -> strictly <= 4 live 4K buffers
    private let maxBufferedPairs = 1

    private var readyPairs: [PreparedPairPayload] = []
    private var trailingHoldBuffer: CVPixelBuffer?
    private var trailingHoldIndex: Int?
    private var terminalError: Error?
    private var producerFinished: Bool = false
    private var stopped: Bool = false

    private final class PendingFrameDecode: @unchecked Sendable {
        let itemIndex: Int
        let group = DispatchGroup()
        let resultLock = OSAllocatedUnfairLock<Result<(CVPixelBuffer, Double), Error>?>(initialState: nil)

        init(itemIndex: Int) {
            self.itemIndex = itemIndex
        }
    }

    init(
        spec: SegmentEncodingSpec,
        plan: TimelinePlan,
        items: [FrameSourceItem],
        assetCache: [String: PHAsset],
        decoder: ImageDownsampleDecoder,
        sourcePool: PixelBufferPoolBox,
        flowEngine: OpticalFlowEngine?,
        outputSize: CGSize,
        aspectFill: Bool,
        useSmoothing: Bool,
        quality: ExportQuality,
        gate: GPUExecutionGate,
        thermalGuard: DiskAndThermalGuard,
        isCancelledCheck: @escaping () -> Bool,
        clock: ContinuousClock
    ) {
        self.spec = spec
        self.plan = plan
        self.items = items
        self.assetCache = assetCache
        self.decoder = decoder
        self.sourcePool = sourcePool
        self.flowEngine = flowEngine
        self.outputSize = outputSize
        self.aspectFill = aspectFill
        self.useSmoothing = useSmoothing
        self.quality = quality
        self.gate = gate
        self.thermalGuard = thermalGuard
        self.isCancelledCheck = isCancelledCheck
        self.clock = clock
    }

    func start() {
        producerQueue.async { [self] in
            self.runProducerLoop()
        }
    }

    func stop() {
        condition.lock()
        stopped = true
        readyPairs.removeAll()
        trailingHoldBuffer = nil
        condition.broadcast()
        condition.unlock()
    }

    func nextPreparedPair() throws -> PreparedPairPayload? {
        condition.lock()
        defer { condition.unlock() }

        while readyPairs.isEmpty && terminalError == nil && !producerFinished && !stopped {
            condition.wait()
        }

        if !readyPairs.isEmpty {
            let payload = readyPairs.removeFirst()
            condition.broadcast()
            return payload
        }
        if let err = terminalError {
            throw err
        }
        return nil
    }

    func resolveTrailingHoldBuffer(for index: Int) throws -> CVPixelBuffer {
        condition.lock()
        let cached = (trailingHoldIndex == index) ? trailingHoldBuffer : nil
        condition.unlock()
        if let cached {
            return cached
        }
        return try decodeItemSync(at: index)
    }

    private func isStoppedFlag() -> Bool {
        condition.lock()
        let flag = stopped
        condition.unlock()
        return flag
    }

    private func launchAsyncDecode(itemIndex: Int) -> PendingFrameDecode {
        let task = PendingFrameDecode(itemIndex: itemIndex)
        task.group.enter()
        decodeQueue.async { [self] in
            defer { task.group.leave() }
            if self.isStoppedFlag() || self.isCancelledCheck() {
                task.resultLock.withLock { $0 = .failure(SegmentedExportError.cancelled) }
                return
            }
            let t0 = self.clock.now
            do {
                let buf = try self.decodeItemSync(at: itemIndex)
                let ms = SegmentedVideoExporter.elapsedMs(from: t0, to: self.clock.now)
                task.resultLock.withLock { $0 = .success((buf, ms)) }
            } catch {
                task.resultLock.withLock { $0 = .failure(error) }
            }
        }
        return task
    }

    private func collectPendingDecode(_ pending: PendingFrameDecode) throws -> (CVPixelBuffer, Double) {
        let waitStart = clock.now
        pending.group.wait()
        let waitMs = SegmentedVideoExporter.elapsedMs(from: waitStart, to: clock.now)
        guard let result = pending.resultLock.withLock({ $0 }) else {
            throw SegmentedExportError.cancelled
        }
        switch result {
        case let .success((buf, _)):
            return (buf, waitMs)
        case let .failure(err):
            throw err
        }
    }

    private func runProducerLoop() {
        var prevSourceIdx: Int = -1
        var prevSourceBuf: CVPixelBuffer?
        var prevSourceFlowBuf: CVPixelBuffer?
        var prevTargetIdx: Int = -1
        var prevTargetBuf: CVPixelBuffer?
        var prevTargetFlowBuf: CVPixelBuffer?
        var pendingDecode: PendingFrameDecode?

        defer {
            pendingDecode?.group.wait()
            pendingDecode = nil
        }

        do {
            for pairIndex in spec.startPairIndex..<spec.endPairIndexExclusive {
                condition.lock()
                while readyPairs.count >= maxBufferedPairs && !stopped {
                    condition.wait()
                }
                let shouldStop = stopped
                condition.unlock()

                if shouldStop || isCancelledCheck() {
                    throw SegmentedExportError.cancelled
                }
                try gate.checkPermitted()

                let pair = plan.pairs[pairIndex]
                let specs = plan.frameSpecsForPair(at: pairIndex)
                let needsFlow = useSmoothing && flowEngine != nil && specs.contains { !$0.isExactSourceFrame }
                let allowParallelDecode = thermalGuard.policy(for: quality).maxConcurrentDecodes >= 2

                var pairDecodeMs: Double = 0
                var pairFlowMs: Double = 0

                let srcBuf: CVPixelBuffer
                var srcFlowBuf: CVPixelBuffer?
                let dstBuf: CVPixelBuffer
                var dstFlowBuf: CVPixelBuffer?

                // Resolve source & target (decoding both concurrently when neither is cached)
                let cachedSrc: (CVPixelBuffer, CVPixelBuffer?)? = {
                    if prevTargetIdx == pair.sourceIndex, let b = prevTargetBuf {
                        return (b, prevTargetFlowBuf)
                    }
                    if prevSourceIdx == pair.sourceIndex, let b = prevSourceBuf {
                        return (b, prevSourceFlowBuf)
                    }
                    return nil
                }()

                let cachedDst: (CVPixelBuffer, CVPixelBuffer?)? = {
                    if prevTargetIdx == pair.targetIndex, let b = prevTargetBuf {
                        return (b, prevTargetFlowBuf)
                    }
                    if prevSourceIdx == pair.targetIndex, let b = prevSourceBuf {
                        return (b, prevSourceFlowBuf)
                    }
                    return nil
                }()

                // Lookahead index for pairIndex + 1 to overlap decode with current pair's decode or flow
                let nextLookaheadIdx: Int? = {
                    guard allowParallelDecode, pairIndex + 1 < spec.endPairIndexExclusive else { return nil }
                    let candidate = plan.pairs[pairIndex + 1].targetIndex
                    guard candidate != pair.sourceIndex, candidate != pair.targetIndex else { return nil }
                    return candidate
                }()

                // Discard any stale lookahead whose index isn't needed for this pair
                if let stale = pendingDecode, stale.itemIndex != pair.sourceIndex && stale.itemIndex != pair.targetIndex {
                    stale.group.wait()
                    pendingDecode = nil
                }

                if let src = cachedSrc, let dst = cachedDst {
                    srcBuf = src.0
                    srcFlowBuf = src.1
                    dstBuf = dst.0
                    dstFlowBuf = dst.1
                } else if cachedSrc == nil && cachedDst == nil && pair.sourceIndex != pair.targetIndex && allowParallelDecode {
                    // Cold start: decode both source and target simultaneously on 2 cores
                    let tBatch = clock.now
                    let dstTask = launchAsyncDecode(itemIndex: pair.targetIndex)
                    do {
                        srcBuf = try decodeItemSync(at: pair.sourceIndex)
                    } catch {
                        dstTask.group.wait()
                        throw error
                    }
                    srcFlowBuf = nil
                    let (decodedDst, _) = try collectPendingDecode(dstTask)
                    dstBuf = decodedDst
                    dstFlowBuf = nil
                    pairDecodeMs += SegmentedVideoExporter.elapsedMs(from: tBatch, to: clock.now)
                } else {
                    if let src = cachedSrc {
                        srcBuf = src.0
                        srcFlowBuf = src.1
                    } else if let pending = pendingDecode, pending.itemIndex == pair.sourceIndex {
                        pendingDecode = nil
                        let (buf, waitMs) = try collectPendingDecode(pending)
                        srcBuf = buf
                        srcFlowBuf = nil
                        pairDecodeMs += waitMs
                    } else {
                        let t0 = clock.now
                        srcBuf = try decodeItemSync(at: pair.sourceIndex)
                        srcFlowBuf = nil
                        pairDecodeMs += SegmentedVideoExporter.elapsedMs(from: t0, to: clock.now)
                    }

                    if let dst = cachedDst {
                        dstBuf = dst.0
                        dstFlowBuf = dst.1
                    } else if pair.targetIndex == pair.sourceIndex {
                        dstBuf = srcBuf
                        dstFlowBuf = srcFlowBuf
                    } else if let pending = pendingDecode, pending.itemIndex == pair.targetIndex {
                        pendingDecode = nil
                        let (buf, waitMs) = try collectPendingDecode(pending)
                        dstBuf = buf
                        dstFlowBuf = nil
                        pairDecodeMs += waitMs
                    } else {
                        // Overlap decoding pair's target with lookahead decode of pair+1's target (2-worker concurrency)
                        if let lookahead = nextLookaheadIdx, pendingDecode == nil && !needsFlow {
                            pendingDecode = launchAsyncDecode(itemIndex: lookahead)
                        }
                        let t0 = clock.now
                        dstBuf = try decodeItemSync(at: pair.targetIndex)
                        dstFlowBuf = nil
                        pairDecodeMs += SegmentedVideoExporter.elapsedMs(from: t0, to: clock.now)
                    }
                }

                // Overlap next pair's decode with Vision Optical Flow (smooth) or AVAssetWriter encoding (raw)
                if let lookahead = nextLookaheadIdx, pendingDecode == nil {
                    pendingDecode = launchAsyncDecode(itemIndex: lookahead)
                }

                var flowResult: OpticalFlowPairResult?
                if needsFlow, let engine = flowEngine {
                    let tFlow = clock.now
                    let downA: CVPixelBuffer
                    if let existingA = srcFlowBuf {
                        downA = existingA
                    } else {
                        downA = try engine.prepareFlowInputSync(from: srcBuf)
                        srcFlowBuf = downA
                    }
                    let downB: CVPixelBuffer
                    if let existingB = dstFlowBuf {
                        downB = existingB
                    } else {
                        downB = try engine.prepareFlowInputSync(from: dstBuf)
                        dstFlowBuf = downB
                    }
                    let policy = thermalGuard.policy(for: quality)
                    flowResult = try engine.computeFlowPairFromDownscaledSync(
                        inputA: downA,
                        inputB: downB,
                        accuracy: policy.flowAccuracy
                    )
                    pairFlowMs += SegmentedVideoExporter.elapsedMs(from: tFlow, to: clock.now)
                }

                prevSourceIdx = pair.sourceIndex
                prevSourceBuf = srcBuf
                prevSourceFlowBuf = srcFlowBuf
                prevTargetIdx = pair.targetIndex
                prevTargetBuf = dstBuf
                prevTargetFlowBuf = dstFlowBuf

                let payload = PreparedPairPayload(
                    pairIndex: pairIndex,
                    sourceIndex: pair.sourceIndex,
                    targetIndex: pair.targetIndex,
                    sourceBuffer: srcBuf,
                    targetBuffer: dstBuf,
                    flowResult: flowResult,
                    decodeMs: pairDecodeMs,
                    flowMs: pairFlowMs
                )

                condition.lock()
                if !stopped {
                    readyPairs.append(payload)
                }
                condition.broadcast()
                condition.unlock()
            }

            if spec.includeTrailingHold, let holdIdx = plan.trailingHoldIndex {
                if holdIdx == prevTargetIdx, let reused = prevTargetBuf {
                    condition.lock()
                    trailingHoldIndex = holdIdx
                    trailingHoldBuffer = reused
                    condition.unlock()
                }
            }

            condition.lock()
            producerFinished = true
            condition.broadcast()
            condition.unlock()
        } catch {
            condition.lock()
            terminalError = error
            producerFinished = true
            condition.broadcast()
            condition.unlock()
        }
    }

    private func decodeItemSync(at itemIndex: Int) throws -> CVPixelBuffer {
        let buffer = try sourcePool.dequeueBuffer()
        let item = items[itemIndex]

        if let url = item.stagedFileURL {
            try decoder.decodeURLSync(url: url, targetSize: outputSize, aspectFill: aspectFill, into: buffer)
            return buffer
        }

        guard let asset = BurstLibraryService.shared.resolveAsset(for: item, assetCache: assetCache) else {
            throw ImageDecodeError.photoAssetMissing
        }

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

private final class SegmentPullState: @unchecked Sendable {
    private let spec: SegmentEncodingSpec
    private let plan: TimelinePlan
    private let prefetcher: BoundedSegmentPrefetcher
    private let decoder: ImageDownsampleDecoder
    private let warpStagingBuffer: CVPixelBuffer?
    private let flowEngine: OpticalFlowEngine?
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

    private var activePayload: PreparedPairPayload?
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
        prefetcher: BoundedSegmentPrefetcher,
        decoder: ImageDownsampleDecoder,
        warpStagingBuffer: CVPixelBuffer?,
        flowEngine: OpticalFlowEngine?,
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
        self.prefetcher = prefetcher
        self.decoder = decoder
        self.warpStagingBuffer = warpStagingBuffer
        self.flowEngine = flowEngine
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
                        try pullNextPreparedPair()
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
                        activePayload = nil
                        flowEngine?.flushTextureCache()
                        onPairFinished(currentPairIndex, elapsed)
                    }

                    let policy = thermalGuard.policy(for: quality)
                    if policy.cooldownMillisecondsEvery5Frames > 0 && (segmentWrittenFrames % 5 == 0) {
                        Thread.sleep(forTimeInterval: Double(policy.cooldownMillisecondsEvery5Frames) / 1000.0)
                    }
                    return false
                }

                if trailingHoldRemaining > 0, let holdIndex = plan.trailingHoldIndex {
                    let holdBuffer = try prefetcher.resolveTrailingHoldBuffer(for: holdIndex)
                    try appendExactBuffer(holdBuffer, adaptor: adaptor)
                    trailingHoldRemaining -= 1
                    return false
                }

                activePayload = nil
                return true
            }

            if segmentDone {
                return true
            }
        }
        return false
    }

    private func pullNextPreparedPair() throws {
        pairStartInstant = clock.now
        guard let payload = try prefetcher.nextPreparedPair() else {
            throw SegmentedExportError.encodingFailed("Thiếu dữ liệu khung hình giải mã trước")
        }
        activePayload = payload
        timings.decodeMs += payload.decodeMs
        timings.opticalFlowMs += payload.flowMs
        currentPairSpecs = plan.frameSpecsForPair(at: currentPairIndex)
        currentSpecCursor = 0
    }

    private func appendSingleFrame(
        frameSpec: TimelineFrameSpec,
        adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) throws {
        guard let payload = activePayload else {
            throw ImageDecodeError.pixelBufferAllocationFailed
        }

        if frameSpec.isExactSourceFrame || !useSmoothing || payload.flowResult == nil {
            let exactBuf = (frameSpec.exactFrameIndex == payload.targetIndex) ? payload.targetBuffer : payload.sourceBuffer
            try appendExactBuffer(exactBuf, adaptor: adaptor)
            return
        }

        guard let flowEngine, let flowResult = payload.flowResult else {
            let fallbackBuf = frameSpec.alpha < 0.5 ? payload.sourceBuffer : payload.targetBuffer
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
                frameA: payload.sourceBuffer,
                frameB: payload.targetBuffer,
                flowResult: flowResult,
                alpha: frameSpec.alpha,
                into: staging,
                flushTextureCache: false
            )
            decoder.renderPixelBuffer(staging, to: outBuffer)
        } else {
            try flowEngine.warpFrameSync(
                frameA: payload.sourceBuffer,
                frameB: payload.targetBuffer,
                flowResult: flowResult,
                alpha: frameSpec.alpha,
                into: outBuffer,
                flushTextureCache: false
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
}
