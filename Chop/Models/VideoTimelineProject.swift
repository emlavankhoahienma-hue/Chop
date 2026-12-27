import Foundation
import CoreGraphics
import CoreMedia

struct VideoClipItem: Identifiable, Equatable, Sendable {
    static let timelineTimescale: CMTimeScale = 600
    static let minimumClipDuration: CMTime = CMTime(value: 10, timescale: 600) // 1 frame at 60fps

    let id: UUID
    let sourceURL: URL
    let displayName: String
    let sourceDuration: CMTime
    var trimStart: CMTime
    var trimEnd: CMTime
    let naturalSize: CGSize
    let preferredTransform: CGAffineTransform
    let nominalFrameRate: Float
    let hasAudio: Bool
    var isMuted: Bool

    init(
        id: UUID = UUID(),
        sourceURL: URL,
        displayName: String,
        sourceDuration: CMTime,
        trimStart: CMTime = .zero,
        trimEnd: CMTime? = nil,
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform = .identity,
        nominalFrameRate: Float = 60,
        hasAudio: Bool = false,
        isMuted: Bool = false
    ) {
        self.id = id
        self.sourceURL = sourceURL
        self.displayName = displayName
        let normDur = CMTimeConvertScale(
            CMTimeMaximum(sourceDuration, Self.minimumClipDuration),
            timescale: Self.timelineTimescale,
            method: .roundHalfAwayFromZero
        )
        self.sourceDuration = normDur
        let rawStart = CMTimeConvertScale(trimStart, timescale: Self.timelineTimescale, method: .roundHalfAwayFromZero)
        let clampedStart = CMTimeMaximum(.zero, CMTimeMinimum(rawStart, CMTimeSubtract(normDur, Self.minimumClipDuration)))
        let rawEnd = CMTimeConvertScale(trimEnd ?? normDur, timescale: Self.timelineTimescale, method: .roundHalfAwayFromZero)
        let clampedEnd = CMTimeMaximum(CMTimeAdd(clampedStart, Self.minimumClipDuration), CMTimeMinimum(rawEnd, normDur))
        self.trimStart = clampedStart
        self.trimEnd = clampedEnd
        self.naturalSize = naturalSize
        self.preferredTransform = preferredTransform
        self.nominalFrameRate = max(1, nominalFrameRate)
        self.hasAudio = hasAudio
        self.isMuted = isMuted
    }

    var trimmedDuration: CMTime {
        CMTimeMaximum(Self.minimumClipDuration, CMTimeSubtract(trimEnd, trimStart))
    }

    var trimmedDurationSeconds: Double {
        max(0, trimmedDuration.seconds)
    }

    var orientedDisplaySize: CGSize {
        let transformed = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        return CGSize(width: max(2, abs(transformed.width)), height: max(2, abs(transformed.height)))
    }
}

struct VideoTimelineSnapshot: Equatable, Sendable {
    var clips: [VideoClipItem]
    var selectedClipID: UUID?
    var audioTrack: AudioTrackConfiguration?
}

struct ClipTimelinePlacement: Equatable, Sendable {
    let clip: VideoClipItem
    let index: Int
    let startTime: CMTime
    let endTime: CMTime
}

/// Pure, deterministic non-destructive editor reducer with full Undo/Redo support.
struct VideoTimelineReducer: Sendable {
    private(set) var current: VideoTimelineSnapshot
    private(set) var undoStack: [VideoTimelineSnapshot] = []
    private(set) var redoStack: [VideoTimelineSnapshot] = []
    let maxHistoryDepth: Int

    init(initialClips: [VideoClipItem], audioTrack: AudioTrackConfiguration? = nil, maxHistoryDepth: Int = 50) {
        self.current = VideoTimelineSnapshot(
            clips: initialClips,
            selectedClipID: initialClips.first?.id,
            audioTrack: audioTrack
        )
        self.maxHistoryDepth = max(5, maxHistoryDepth)
    }

    var clips: [VideoClipItem] { current.clips }
    var selectedClipID: UUID? { current.selectedClipID }
    var audioTrack: AudioTrackConfiguration? { current.audioTrack }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    var selectedClip: VideoClipItem? {
        if let id = current.selectedClipID, let match = current.clips.first(where: { $0.id == id }) {
            return match
        }
        return current.clips.first
    }

    var totalDuration: CMTime {
        current.clips.reduce(.zero) { CMTimeAdd($0, $1.trimmedDuration) }
    }

    var placements: [ClipTimelinePlacement] {
        var result: [ClipTimelinePlacement] = []
        result.reserveCapacity(current.clips.count)
        var cursor: CMTime = .zero
        for (idx, clip) in current.clips.enumerated() {
            let end = CMTimeAdd(cursor, clip.trimmedDuration)
            result.append(ClipTimelinePlacement(clip: clip, index: idx, startTime: cursor, endTime: end))
            cursor = end
        }
        return result
    }

    func placement(at timelineTime: CMTime) -> ClipTimelinePlacement? {
        let t = CMTimeConvertScale(timelineTime, timescale: VideoClipItem.timelineTimescale, method: .roundHalfAwayFromZero)
        for p in placements {
            if t >= p.startTime && t < p.endTime {
                return p
            }
        }
        return placements.last
    }

    mutating func selectClip(id: UUID?) {
        current.selectedClipID = id
    }

    mutating func trimClip(id: UUID, newStart: CMTime, newEnd: CMTime, recordUndo: Bool = true) {
        guard let idx = current.clips.firstIndex(where: { $0.id == id }) else { return }
        let clip = current.clips[idx]
        let timescale = VideoClipItem.timelineTimescale
        let fps = max(1, Int32(clip.nominalFrameRate.rounded()))
        let frameTicks = max(Int64(1), Int64(timescale / fps))

        let snappedStartVal = (CMTimeConvertScale(newStart, timescale: timescale, method: .roundHalfAwayFromZero).value / frameTicks) * frameTicks
        let snappedEndVal = (CMTimeConvertScale(newEnd, timescale: timescale, method: .roundHalfAwayFromZero).value / frameTicks) * frameTicks

        let clampedStart = CMTimeMaximum(
            .zero,
            CMTimeMinimum(
                CMTime(value: snappedStartVal, timescale: timescale),
                CMTimeSubtract(clip.sourceDuration, VideoClipItem.minimumClipDuration)
            )
        )
        let clampedEnd = CMTimeMaximum(
            CMTimeAdd(clampedStart, VideoClipItem.minimumClipDuration),
            CMTimeMinimum(CMTime(value: snappedEndVal, timescale: timescale), clip.sourceDuration)
        )

        if clampedStart == clip.trimStart && clampedEnd == clip.trimEnd {
            return
        }
        if recordUndo { pushUndoSnapshot() }
        current.clips[idx].trimStart = clampedStart
        current.clips[idx].trimEnd = clampedEnd
    }

    /// Splits the clip at `timelineTime` snapped to exact frame boundary without losing or repeating frames.
    @discardableResult
    mutating func split(at timelineTime: CMTime) -> Bool {
        guard let hit = placement(at: timelineTime) else { return false }
        let timescale = VideoClipItem.timelineTimescale
        let fps = max(1, Int32(hit.clip.nominalFrameRate.rounded()))
        let frameTicks = max(Int64(1), Int64(timescale / fps))

        let localOffset = CMTimeSubtract(
            CMTimeConvertScale(timelineTime, timescale: timescale, method: .roundHalfAwayFromZero),
            hit.startTime
        )
        let snappedOffsetTicks = (localOffset.value / frameTicks) * frameTicks
        let snappedOffset = CMTime(value: snappedOffsetTicks, timescale: timescale)

        let minSlice = CMTime(value: max(frameTicks, VideoClipItem.minimumClipDuration.value), timescale: timescale)
        let remainingAfter = CMTimeSubtract(hit.clip.trimmedDuration, snappedOffset)
        guard snappedOffset >= minSlice && remainingAfter >= minSlice else {
            return false
        }

        let splitSourcePoint = CMTimeAdd(hit.clip.trimStart, snappedOffset)
        pushUndoSnapshot()

        var leftClip = hit.clip
        leftClip.trimEnd = splitSourcePoint

        let rightClip = VideoClipItem(
            id: UUID(),
            sourceURL: hit.clip.sourceURL,
            displayName: hit.clip.displayName,
            sourceDuration: hit.clip.sourceDuration,
            trimStart: splitSourcePoint,
            trimEnd: hit.clip.trimEnd,
            naturalSize: hit.clip.naturalSize,
            preferredTransform: hit.clip.preferredTransform,
            nominalFrameRate: hit.clip.nominalFrameRate,
            hasAudio: hit.clip.hasAudio,
            isMuted: hit.clip.isMuted
        )

        current.clips[hit.index] = leftClip
        current.clips.insert(rightClip, at: hit.index + 1)
        current.selectedClipID = rightClip.id
        return true
    }

    @discardableResult
    mutating func deleteClip(id: UUID) -> Bool {
        guard current.clips.count > 1,
              let idx = current.clips.firstIndex(where: { $0.id == id }) else {
            return false
        }
        pushUndoSnapshot()
        current.clips.remove(at: idx)
        let nextIdx = min(idx, current.clips.count - 1)
        current.selectedClipID = current.clips[nextIdx].id
        return true
    }

    mutating func moveClips(fromOffsets source: IndexSet, toOffset destination: Int) {
        guard !source.isEmpty else { return }
        var reordered = current.clips
        let moving = source.sorted().map { reordered[$0] }
        for index in source.sorted(by: >) {
            reordered.remove(at: index)
        }
        let adjustedDest = destination - source.filter { $0 < destination }.count
        let clampedDest = max(0, min(reordered.count, adjustedDest))
        reordered.insert(contentsOf: moving, at: clampedDest)
        guard reordered != current.clips else { return }
        pushUndoSnapshot()
        current.clips = reordered
    }

    mutating func appendClips(_ newClips: [VideoClipItem]) {
        guard !newClips.isEmpty else { return }
        pushUndoSnapshot()
        current.clips.append(contentsOf: newClips)
        current.selectedClipID = newClips.last?.id
    }

    mutating func toggleMute(id: UUID) {
        guard let idx = current.clips.firstIndex(where: { $0.id == id }) else { return }
        pushUndoSnapshot()
        current.clips[idx].isMuted.toggle()
    }

    mutating func setAudioTrack(_ track: AudioTrackConfiguration?) {
        guard current.audioTrack != track else { return }
        pushUndoSnapshot()
        current.audioTrack = track
    }

    @discardableResult
    mutating func undo() -> Bool {
        guard let previous = undoStack.popLast() else { return false }
        redoStack.append(current)
        current = previous
        return true
    }

    @discardableResult
    mutating func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        undoStack.append(current)
        current = next
        return true
    }

    private mutating func pushUndoSnapshot() {
        undoStack.append(current)
        if undoStack.count > maxHistoryDepth {
            undoStack.removeFirst()
        }
        redoStack.removeAll()
    }
}
