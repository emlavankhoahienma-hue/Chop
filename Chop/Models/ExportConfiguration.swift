import Foundation
import CoreGraphics
import CoreMedia

enum PlaybackSpeed: Double, CaseIterable, Codable, Identifiable, Sendable {
    case half = 0.5
    case normal = 1.0
    case double = 2.0
    case quadruple = 4.0

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .half: return "0.5×"
        case .normal: return "1×"
        case .double: return "2×"
        case .quadruple: return "4×"
        }
    }

    func next() -> PlaybackSpeed {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .normal }
        return all[(idx + 1) % all.count]
    }
}

enum LoopStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case forward
    case boomerang
    case reverse

    var id: String { rawValue }

    var label: String {
        switch self {
        case .forward: return "Xuôi"
        case .boomerang: return "Boomerang"
        case .reverse: return "Ngược"
        }
    }

    func next() -> LoopStyle {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .forward }
        return all[(idx + 1) % all.count]
    }
}

enum AspectRatioOption: String, CaseIterable, Codable, Identifiable, Sendable {
    case original
    case vertical9x16
    case square1x1
    case wide16x9
    case classic4x3

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return "Gốc"
        case .vertical9x16: return "9:16"
        case .square1x1: return "1:1"
        case .wide16x9: return "16:9"
        case .classic4x3: return "4:3"
        }
    }

    var usesAspectFit: Bool {
        self == .original
    }

    func targetSize(for quality: ExportQuality, sourcePixelSize: CGSize) -> CGSize {
        let is4K = quality != .standard
        switch self {
        case .original:
            let srcW = max(1.0, Double(sourcePixelSize.width))
            let srcH = max(1.0, Double(sourcePixelSize.height))
            let ratio = srcW / srcH

            if ratio >= 1.25 && ratio <= 1.42 {
                return is4K ? CGSize(width: 3328, height: 2496) : CGSize(width: 1920, height: 1440)
            }
            if ratio >= 0.70 && ratio <= 0.80 {
                return is4K ? CGSize(width: 2496, height: 3328) : CGSize(width: 1440, height: 1920)
            }

            let maxLongEdge = is4K ? 3840.0 : 1920.0
            let maxArea = is4K ? 8_294_400.0 : 2_764_800.0
            let scaleEdge = min(1.0, maxLongEdge / max(srcW, srcH))
            let scaleArea = min(1.0, sqrt(maxArea / (srcW * srcH)))
            let scale: Double
            if max(srcW, srcH) < maxLongEdge && srcW * srcH < maxArea {
                let upEdge = maxLongEdge / max(srcW, srcH)
                let upArea = sqrt(maxArea / (srcW * srcH))
                scale = min(1.0, min(upEdge, upArea))
            } else {
                scale = min(scaleEdge, scaleArea)
            }
            let rawW = max(320, Int((srcW * scale).rounded(.down)))
            let rawH = max(320, Int((srcH * scale).rounded(.down)))
            let alignedW = max(320, (rawW / 16) * 16)
            let alignedH = max(320, (rawH / 16) * 16)
            return CGSize(width: alignedW, height: alignedH)

        case .vertical9x16:
            return is4K ? CGSize(width: 2160, height: 3840) : CGSize(width: 1080, height: 1920)

        case .wide16x9:
            return is4K ? CGSize(width: 3840, height: 2160) : CGSize(width: 1920, height: 1080)

        case .square1x1:
            return is4K ? CGSize(width: 2880, height: 2880) : CGSize(width: 1440, height: 1440)

        case .classic4x3:
            return is4K ? CGSize(width: 3328, height: 2496) : CGSize(width: 1920, height: 1440)
        }
    }

    static func fallbackSize(from current: CGSize) -> CGSize? {
        let w = Int(current.width)
        let h = Int(current.height)
        switch (w, h) {
        case (3328, 2496): return CGSize(width: 2880, height: 2160)
        case (2496, 3328): return CGSize(width: 2160, height: 2880)
        case (2880, 2880): return CGSize(width: 2160, height: 2160)
        case (3840, 2160): return CGSize(width: 1920, height: 1080)
        case (2160, 3840): return CGSize(width: 1080, height: 1920)
        case (2880, 2160): return CGSize(width: 1920, height: 1440)
        case (2160, 2880): return CGSize(width: 1440, height: 1920)
        default:
            guard max(w, h) > 1920 else { return nil }
            let nextW = max(320, ((Int(Double(w) * 0.75)) / 16) * 16)
            let nextH = max(320, ((Int(Double(h) * 0.75)) / 16) * 16)
            if nextW == w && nextH == h { return nil }
            return CGSize(width: nextW, height: nextH)
        }
    }
}

enum ExportQuality: String, CaseIterable, Codable, Identifiable, Sendable {
    case standard
    case high
    case maximum

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard: return "Chuẩn"
        case .high: return "Cao"
        case .maximum: return "Tối đa"
        }
    }

    var shortLabel: String {
        switch self {
        case .standard: return "1080p"
        case .high: return "4K"
        case .maximum: return "4K 10-bit"
        }
    }

    var detailSubtitle: String {
        switch self {
        case .standard: return "1080p · Nhẹ máy"
        case .high: return "4K · Nét cao"
        case .maximum: return "4K 10-bit · Chi tiết tối đa"
        }
    }

    var targetBitrate: Int {
        switch self {
        case .standard: return 18_000_000
        case .high: return 50_000_000
        case .maximum: return 100_000_000
        }
    }

    var is10Bit: Bool {
        self == .maximum
    }

    var maxKeyFrameInterval: Int {
        switch self {
        case .standard: return 60
        case .high: return 30
        case .maximum: return 15
        }
    }
}

struct ExportConfiguration: Codable, Equatable, Sendable {
    var speed: PlaybackSpeed = .normal
    var loopStyle: LoopStyle = .forward
    var smoothInterpolation: Bool = true
    var aspectRatio: AspectRatioOption = .original
    var quality: ExportQuality = .high
    var trimStartIndex: Int = 0
    var trimEndIndex: Int = 1
    var preserveOriginalCreationDate: Bool = true
    var audioTrack: AudioTrackConfiguration? = nil

    func isDefault(totalCount: Int, defaultQuality: ExportQuality, defaultKeepDate: Bool) -> Bool {
        speed == .normal &&
        loopStyle == .forward &&
        smoothInterpolation == true &&
        aspectRatio == .original &&
        quality == defaultQuality &&
        trimStartIndex == 0 &&
        trimEndIndex == max(0, totalCount - 1) &&
        preserveOriginalCreationDate == defaultKeepDate &&
        audioTrack == nil
    }

    func estimatedFileSizeBytes(durationSeconds: Double) -> Int64 {
        let clampedDuration = max(0.5, durationSeconds)
        // Average HEVC VBR size with container overhead (~80% of target cap)
        let bytesPerSecond = Double(quality.targetBitrate) / 8.0 * 0.80
        return max(1_000_000, Int64((bytesPerSecond * clampedDuration).rounded()))
    }
}

enum TimelineError: LocalizedError, Equatable, Sendable {
    case insufficientFrames(count: Int)

    var errorDescription: String? {
        switch self {
        case .insufficientFrames:
            return "Cần ít nhất 2 ảnh để tạo chuyển động"
        }
    }
}

struct TimelinePair: Equatable, Sendable {
    let sourceIndex: Int
    let targetIndex: Int
    let totalSteps: Int
    let holdStartSteps: Int
    let interpolatedSteps: Int
    let holdEndSteps: Int
}

struct TimelineFrameSpec: Equatable, Sendable {
    let pairIndex: Int
    let sourceIndex: Int
    let targetIndex: Int
    let alpha: Float
    let isExactSourceFrame: Bool
    let exactFrameIndex: Int
}

struct TimelinePlan: Equatable, Sendable {
    static let fps: Int = 60
    static let timescale: CMTimeScale = 600
    static let frameDurationValue: CMTimeValue = 10

    let trimmedIndices: [Int]
    let pairs: [TimelinePair]
    let trailingHoldIndex: Int?
    let trailingHoldSteps: Int
    let totalFrameCount: Int
    let repeatCycles: Int
    let usesBurstCadence: Bool

    var durationSeconds: Double {
        Double(totalFrameCount) / Double(Self.fps)
    }

    func frameSpec(at globalFrameIndex: Int) -> TimelineFrameSpec {
        let clamped = max(0, min(totalFrameCount - 1, globalFrameIndex))
        var cursor = 0
        for (pIdx, pair) in pairs.enumerated() {
            if clamped < cursor + pair.totalSteps {
                let local = clamped - cursor
                if local == 0 {
                    return TimelineFrameSpec(
                        pairIndex: pIdx,
                        sourceIndex: pair.sourceIndex,
                        targetIndex: pair.targetIndex,
                        alpha: 0,
                        isExactSourceFrame: true,
                        exactFrameIndex: pair.sourceIndex
                    )
                }
                if local <= pair.holdStartSteps {
                    return TimelineFrameSpec(
                        pairIndex: pIdx,
                        sourceIndex: pair.sourceIndex,
                        targetIndex: pair.targetIndex,
                        alpha: 0,
                        isExactSourceFrame: true,
                        exactFrameIndex: pair.sourceIndex
                    )
                }
                let interpEnd = pair.holdStartSteps + (pair.interpolatedSteps - 1)
                if local <= interpEnd && pair.interpolatedSteps > 1 {
                    let interpStep = local - pair.holdStartSteps
                    let alpha = Float(interpStep) / Float(pair.interpolatedSteps)
                    return TimelineFrameSpec(
                        pairIndex: pIdx,
                        sourceIndex: pair.sourceIndex,
                        targetIndex: pair.targetIndex,
                        alpha: alpha,
                        isExactSourceFrame: false,
                        exactFrameIndex: alpha < 0.5 ? pair.sourceIndex : pair.targetIndex
                    )
                }
                return TimelineFrameSpec(
                    pairIndex: pIdx,
                    sourceIndex: pair.sourceIndex,
                    targetIndex: pair.targetIndex,
                    alpha: 1,
                    isExactSourceFrame: true,
                    exactFrameIndex: pair.targetIndex
                )
            }
            cursor += pair.totalSteps
        }
        let holdIdx = trailingHoldIndex ?? (trimmedIndices.last ?? 0)
        return TimelineFrameSpec(
            pairIndex: max(0, pairs.count - 1),
            sourceIndex: holdIdx,
            targetIndex: holdIdx,
            alpha: 0,
            isExactSourceFrame: true,
            exactFrameIndex: holdIdx
        )
    }

    func frameSpecsForPair(at pairIndex: Int) -> [TimelineFrameSpec] {
        let pair = pairs[pairIndex]
        var specs: [TimelineFrameSpec] = []
        specs.reserveCapacity(pair.totalSteps)

        specs.append(TimelineFrameSpec(
            pairIndex: pairIndex,
            sourceIndex: pair.sourceIndex,
            targetIndex: pair.targetIndex,
            alpha: 0,
            isExactSourceFrame: true,
            exactFrameIndex: pair.sourceIndex
        ))

        if pair.holdStartSteps > 0 {
            for _ in 0..<pair.holdStartSteps {
                specs.append(TimelineFrameSpec(
                    pairIndex: pairIndex,
                    sourceIndex: pair.sourceIndex,
                    targetIndex: pair.targetIndex,
                    alpha: 0,
                    isExactSourceFrame: true,
                    exactFrameIndex: pair.sourceIndex
                ))
            }
        }

        if pair.interpolatedSteps > 1 {
            for step in 1..<pair.interpolatedSteps {
                let alpha = Float(step) / Float(pair.interpolatedSteps)
                specs.append(TimelineFrameSpec(
                    pairIndex: pairIndex,
                    sourceIndex: pair.sourceIndex,
                    targetIndex: pair.targetIndex,
                    alpha: alpha,
                    isExactSourceFrame: false,
                    exactFrameIndex: alpha < 0.5 ? pair.sourceIndex : pair.targetIndex
                ))
            }
        }

        if pair.holdEndSteps > 0 {
            for _ in 0..<pair.holdEndSteps {
                specs.append(TimelineFrameSpec(
                    pairIndex: pairIndex,
                    sourceIndex: pair.sourceIndex,
                    targetIndex: pair.targetIndex,
                    alpha: 1,
                    isExactSourceFrame: true,
                    exactFrameIndex: pair.targetIndex
                ))
            }
        }

        return specs
    }
}

enum TimelineSequenceBuilder {
    static func build(
        items: [FrameSourceItem],
        configuration: ExportConfiguration,
        forExport: Bool
    ) throws -> TimelinePlan {
        guard items.count >= 2 else {
            throw TimelineError.insufficientFrames(count: items.count)
        }
        let start = max(0, min(items.count - 1, configuration.trimStartIndex))
        let end = max(0, min(items.count - 1, configuration.trimEndIndex))
        guard end > start else {
            throw TimelineError.insufficientFrames(count: end == start ? 1 : 0)
        }

        let trimmedIndices = Array(start...end)
        let speed = max(0.1, configuration.speed.rawValue)

        var positiveDeltas: [Double] = []
        positiveDeltas.reserveCapacity(trimmedIndices.count - 1)
        for idx in 0..<(trimmedIndices.count - 1) {
            let t0 = items[trimmedIndices[idx]].effectiveTimestamp
            let t1 = items[trimmedIndices[idx + 1]].effectiveTimestamp
            if let t0, let t1, t1 > t0 {
                positiveDeltas.append(t1 - t0)
            }
        }

        let allBurst = trimmedIndices.allSatisfy { items[$0].isBurstMember }
        let medianDelta: Double? = {
            guard !positiveDeltas.isEmpty else { return nil }
            let sorted = positiveDeltas.sorted()
            let mid = sorted.count / 2
            if sorted.count % 2 == 1 {
                return sorted[mid]
            }
            return (sorted[mid - 1] + sorted[mid]) * 0.5
        }()

        let usesBurstCadence = allBurst || ((medianDelta ?? Double.infinity) <= 1.0)

        func makePair(from src: Int, to dst: Int) -> TimelinePair {
            let dtEffective: Double
            if usesBurstCadence,
               let tSrc = items[src].effectiveTimestamp,
               let tDst = items[dst].effectiveTimestamp {
                let rawDelta = abs(tDst - tSrc)
                if rawDelta > 0.0001 {
                    dtEffective = min(0.50, max(1.0 / 60.0, rawDelta / speed))
                } else {
                    dtEffective = min(0.50, max(1.0 / 60.0, 0.10 / speed))
                }
            } else {
                dtEffective = min(0.50, max(1.0 / 60.0, 0.12 / speed))
            }

            let totalSteps = max(1, Int((60.0 * dtEffective).rounded()))
            if totalSteps > 12 {
                let extra = totalSteps - 12
                let holdStart = extra / 2
                let holdEnd = extra - holdStart
                return TimelinePair(
                    sourceIndex: src,
                    targetIndex: dst,
                    totalSteps: totalSteps,
                    holdStartSteps: holdStart,
                    interpolatedSteps: 12,
                    holdEndSteps: holdEnd
                )
            }
            return TimelinePair(
                sourceIndex: src,
                targetIndex: dst,
                totalSteps: totalSteps,
                holdStartSteps: 0,
                interpolatedSteps: totalSteps,
                holdEndSteps: 0
            )
        }

        switch configuration.loopStyle {
        case .forward, .reverse:
            let ordered = configuration.loopStyle == .reverse ? Array(trimmedIndices.reversed()) : trimmedIndices
            var pairs: [TimelinePair] = []
            pairs.reserveCapacity(ordered.count - 1)
            for idx in 0..<(ordered.count - 1) {
                pairs.append(makePair(from: ordered[idx], to: ordered[idx + 1]))
            }
            let lastHoldSteps = min(12, max(1, pairs.last?.totalSteps ?? 6))
            let totalFrames = pairs.reduce(0) { $0 + $1.totalSteps } + lastHoldSteps
            return TimelinePlan(
                trimmedIndices: trimmedIndices,
                pairs: pairs,
                trailingHoldIndex: ordered.last,
                trailingHoldSteps: lastHoldSteps,
                totalFrameCount: totalFrames,
                repeatCycles: 1,
                usesBurstCadence: usesBurstCadence
            )

        case .boomerang:
            var singleCyclePairs: [TimelinePair] = []
            singleCyclePairs.reserveCapacity((trimmedIndices.count - 1) * 2)
            for idx in 0..<(trimmedIndices.count - 1) {
                singleCyclePairs.append(makePair(from: trimmedIndices[idx], to: trimmedIndices[idx + 1]))
            }
            for idx in stride(from: trimmedIndices.count - 1, to: 0, by: -1) {
                singleCyclePairs.append(makePair(from: trimmedIndices[idx], to: trimmedIndices[idx - 1]))
            }

            let singleCycleFrames = singleCyclePairs.reduce(0) { $0 + $1.totalSteps }
            let cycleDuration = Double(singleCycleFrames) / Double(TimelinePlan.fps)

            var repeatCycles = 1
            if forExport && cycleDuration > 0 && cycleDuration < 3.0 {
                // Repeat cycles so short clips reach >= 3.0s for social platforms
                let needed = Int(ceil(3.0 / cycleDuration))
                repeatCycles = max(1, min(20, needed))
            }

            var allPairs: [TimelinePair] = []
            allPairs.reserveCapacity(singleCyclePairs.count * repeatCycles)
            for _ in 0..<repeatCycles {
                allPairs.append(contentsOf: singleCyclePairs)
            }

            let closingHoldSteps = forExport ? 1 : 0
            let totalFrames = allPairs.reduce(0) { $0 + $1.totalSteps } + closingHoldSteps
            return TimelinePlan(
                trimmedIndices: trimmedIndices,
                pairs: allPairs,
                trailingHoldIndex: closingHoldSteps > 0 ? trimmedIndices.first : nil,
                trailingHoldSteps: closingHoldSteps,
                totalFrameCount: totalFrames,
                repeatCycles: repeatCycles,
                usesBurstCadence: usesBurstCadence
            )
        }
    }
}
