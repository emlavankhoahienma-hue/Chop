import SwiftUI
import Photos

private final class PhotoChangeRelay: NSObject, PHPhotoLibraryChangeObserver {
    var onChange: (() -> Void)?

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        DispatchQueue.main.async { [weak self] in
            self?.onChange?()
        }
    }
}

struct EditorPreviewView: View {
    let items: [FrameSourceItem]
    let defaultQuality: ExportQuality
    let defaultKeepOriginalDate: Bool

    @Environment(\.dismiss) private var dismiss

    @State private var controller: PreviewPlaybackController
    @State private var showFormatSheet = false
    @State private var showAudioSheet = false
    @State private var showExportSheet = false
    @State private var timelineClipsToEdit: [VideoClipItem]?
    @State private var sourcesMissing = false
    @State private var corruptBannerVisible = false
    @State private var feedbackCounter = 0
    @State private var photoRelay = PhotoChangeRelay()

    init(
        items: [FrameSourceItem],
        defaultQuality: ExportQuality,
        defaultKeepOriginalDate: Bool,
        initialAudioTrack: AudioTrackConfiguration? = nil
    ) {
        self.items = items
        self.defaultQuality = defaultQuality
        self.defaultKeepOriginalDate = defaultKeepOriginalDate

        var initialConfig = ExportConfiguration()
        initialConfig.quality = defaultQuality
        initialConfig.preserveOriginalCreationDate = defaultKeepOriginalDate
        initialConfig.trimStartIndex = 0
        initialConfig.trimEndIndex = max(1, items.count - 1)
        initialConfig.audioTrack = initialAudioTrack

        _controller = State(initialValue: PreviewPlaybackController(items: items, configuration: initialConfig))
    }

    private var exportDurationEstimate: Double {
        (try? TimelineSequenceBuilder.build(
            items: items,
            configuration: controller.configuration,
            forExport: true
        ).durationSeconds) ?? controller.activeDurationSeconds
    }

    private var previewAspectRatioValue: CGFloat {
        let src = controller.primarySourcePixelSize
        switch controller.configuration.aspectRatio {
        case .original:
            return max(0.45, min(2.2, src.width / max(1, src.height)))
        case .vertical9x16:
            return 9.0 / 16.0
        case .square1x1:
            return 1.0
        case .wide16x9:
            return 16.0 / 9.0
        case .classic4x3:
            return 4.0 / 3.0
        }
    }

    private var canReset: Bool {
        !controller.configuration.isDefault(
            totalCount: items.count,
            defaultQuality: defaultQuality,
            defaultKeepDate: defaultKeepOriginalDate
        )
    }

    private var trimRangeLabel: String {
        let start = controller.configuration.trimStartIndex + 1
        let end = controller.configuration.trimEndIndex + 1
        if start == 1 && end == items.count {
            return "\(items.count) ảnh"
        }
        return "\(start)–\(end)"
    }

    var body: some View {
        Group {
            if sourcesMissing {
                missingSourcesView
            } else {
                editorContent
            }
        }
        .background(ChopTheme.Colors.previewCanvas.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("\(controller.trimmedFrameCount) ảnh · \(String(format: "%.1fs", exportDurationEstimate))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
            }
            ToolbarItem(placement: .topBarTrailing) {
                if canReset && !sourcesMissing {
                    Button("Đặt lại") {
                        resetConfiguration()
                    }
                    .font(.subheadline)
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
                }
            }
        }
        .navigationDestination(isPresented: Binding(
            get: { timelineClipsToEdit != nil },
            set: { if !$0 { timelineClipsToEdit = nil } }
        )) {
            if let clips = timelineClipsToEdit {
                VideoTimelineView(initialClips: clips, initialAudioTrack: nil)
            }
        }
        .sheet(isPresented: $showFormatSheet) {
            FormatQualitySheet(
                configuration: Binding(
                    get: { controller.configuration },
                    set: { updated in
                        controller.configuration = updated
                        controller.rebuildTimeline()
                    }
                ),
                sourcePixelSize: controller.primarySourcePixelSize,
                durationSeconds: exportDurationEstimate
            )
        }
        .sheet(isPresented: $showAudioSheet) {
            AudioSheet(
                audioTrack: Binding(
                    get: { controller.configuration.audioTrack },
                    set: { updated in
                        controller.configuration.audioTrack = updated
                        controller.rebuildTimeline()
                    }
                ),
                videoDurationSeconds: exportDurationEstimate
            )
        }
        .sheet(isPresented: $showExportSheet) {
            ExportProgressSheet(
                items: items,
                configuration: controller.configuration,
                onOpenCutStitch: { renderedVideoURL in
                    showExportSheet = false
                    openVideoInCutStitch(url: renderedVideoURL)
                },
                onAdjustAnother: {
                    showExportSheet = false
                },
                onFallbackStandardQuality: {
                    controller.configuration.quality = .standard
                    controller.rebuildTimeline()
                }
            )
        }
        .onAppear {
            controller.start()
            registerPhotoObserver()
        }
        .onDisappear {
            controller.stop()
            PHPhotoLibrary.shared().unregisterChangeObserver(photoRelay)
        }
        .onChange(of: controller.skippedCorruptCount) { _, newValue in
            guard newValue > 0 else { return }
            corruptBannerVisible = true
            Task {
                try? await Task.sleep(for: .seconds(3))
                corruptBannerVisible = false
            }
        }
        .sensoryFeedback(.selection, trigger: feedbackCounter)
    }

    private var editorContent: some View {
        VStack(spacing: 0) {
            // Maximum Full-Bleed Preview Stage
            ZStack {
                ChopTheme.Colors.previewCanvas

                MetalPreviewView(
                    controller: controller,
                    aspectRatio: controller.configuration.aspectRatio
                )
                .aspectRatio(previewAspectRatioValue, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
                .padding(.horizontal, ChopTheme.Spacing.md)
                .padding(.vertical, ChopTheme.Spacing.sm)
                .contentShape(Rectangle())
                .onTapGesture {
                    controller.isPlaying.toggle()
                    feedbackCounter += 1
                }

                if !controller.isFirstFrameReady {
                    ProgressView()
                        .tint(ChopTheme.Colors.primaryInk)
                } else if !controller.isPlaying {
                    Image(systemName: "play.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                        .frame(width: 48, height: 48)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                        .allowsHitTesting(false)
                }

                if let audio = controller.configuration.audioTrack {
                    VStack {
                        Spacer()
                        HStack {
                            Button {
                                controller.isPlaying = false
                                controller.pauseAudio()
                                showAudioSheet = true
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "music.note")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(ChopTheme.Colors.accent)
                                    Text(audio.displayName)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, ChopTheme.Spacing.md)
                                .padding(.vertical, 6)
                                .background(.ultraThinMaterial)
                                .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            Spacer()
                        }
                        .padding(.horizontal, ChopTheme.Spacing.lg)
                        .padding(.bottom, ChopTheme.Spacing.md)
                    }
                }

                if corruptBannerVisible && controller.skippedCorruptCount > 0 {
                    VStack {
                        Text("Bỏ qua \(controller.skippedCorruptCount) ảnh lỗi")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ChopTheme.Colors.primaryInk)
                            .padding(.horizontal, ChopTheme.Spacing.md)
                            .padding(.vertical, 6)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .padding(.top, ChopTheme.Spacing.md)
                        Spacer()
                    }
                    .allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Halide-Inspired Precision Bottom Instrument Deck
            VStack(spacing: ChopTheme.Spacing.md) {
                HStack(spacing: ChopTheme.Spacing.sm) {
                    Button {
                        controller.isPlaying.toggle()
                        feedbackCounter += 1
                    } label: {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(ChopTheme.Colors.primaryInk)
                            .frame(width: 32, height: 32)
                            .background(ChopTheme.Colors.secondarySurface)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: 34, alignment: .leading)

                    Text("\(formatTimecode(controller.currentPlaybackSeconds)) / \(formatTimecode(controller.activeDurationSeconds))")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(ChopTheme.Colors.secondaryInk)

                    Spacer()

                    Text(trimRangeLabel)
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(ChopTheme.Colors.secondaryInk)
                }
                .padding(.horizontal, ChopTheme.Spacing.lg)

                FlushTrimScrubBar(
                    totalCount: items.count,
                    thumbnails: controller.filmstripThumbnails,
                    trimStartIndex: Binding(
                        get: { controller.configuration.trimStartIndex },
                        set: { value in
                            controller.configuration.trimStartIndex = value
                            controller.rebuildTimeline()
                        }
                    ),
                    trimEndIndex: Binding(
                        get: { controller.configuration.trimEndIndex },
                        set: { value in
                            controller.configuration.trimEndIndex = value
                            controller.rebuildTimeline()
                        }
                    ),
                    playheadProgress: controller.normalizedPlayheadProgress,
                    onScrubBegin: {
                        controller.isPlaying = false
                    },
                    onScrubChange: { normalized in
                        controller.scrub(toNormalizedProgress: normalized)
                    },
                    onScrubEnd: {
                        controller.isPlaying = true
                    }
                )
                .padding(.horizontal, ChopTheme.Spacing.lg)

                instrumentControlRail

                Button("Lưu") {
                    controller.isPlaying = false
                    controller.pauseAudio()
                    showExportSheet = true
                }
                .buttonStyle(ChopPrimaryButtonStyle())
                .padding(.horizontal, ChopTheme.Spacing.lg)
            }
            .padding(.top, ChopTheme.Spacing.md)
            .padding(.bottom, ChopTheme.Spacing.lg)
            .background(ChopTheme.Colors.surface)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(ChopTheme.Colors.hairline)
                    .frame(height: ChopTheme.Metrics.hairlineWidth)
            }
        }
    }

    /// Halide-style borderless tactile instrument strip (horizontal scroll-safe for large Dynamic Type).
    private var instrumentControlRail: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: ChopTheme.Spacing.sm) {
                HalideInstrumentButton(
                    icon: "gauge.with.needle",
                    label: controller.configuration.speed.label,
                    isHighlighted: controller.configuration.speed != .normal
                ) {
                    controller.configuration.speed = controller.configuration.speed.next()
                    controller.rebuildTimeline()
                    feedbackCounter += 1
                }

                HalideInstrumentButton(
                    icon: "repeat",
                    label: controller.configuration.loopStyle.label,
                    isHighlighted: controller.configuration.loopStyle != .forward
                ) {
                    controller.configuration.loopStyle = controller.configuration.loopStyle.next()
                    controller.rebuildTimeline()
                    feedbackCounter += 1
                }

                HalideInstrumentButton(
                    icon: "waveform.path",
                    label: controller.configuration.smoothInterpolation ? "Mượt" : "Gốc",
                    isHighlighted: controller.configuration.smoothInterpolation
                ) {
                    controller.configuration.smoothInterpolation.toggle()
                    controller.rebuildTimeline()
                    feedbackCounter += 1
                }

                HalideInstrumentButton(
                    icon: "music.note",
                    label: controller.configuration.audioTrack != nil ? "Đã thêm" : "Nhạc",
                    isHighlighted: controller.configuration.audioTrack != nil
                ) {
                    controller.isPlaying = false
                    controller.pauseAudio()
                    showAudioSheet = true
                    feedbackCounter += 1
                }

                HalideInstrumentButton(
                    icon: "aspectratio",
                    label: controller.configuration.aspectRatio == .original
                        ? controller.configuration.quality.shortLabel
                        : controller.configuration.aspectRatio.label,
                    isHighlighted: controller.configuration.aspectRatio != .original || controller.configuration.quality != defaultQuality
                ) {
                    showFormatSheet = true
                    feedbackCounter += 1
                }
            }
            .padding(.horizontal, ChopTheme.Spacing.lg)
        }
    }

    private var missingSourcesView: some View {
        VStack(spacing: ChopTheme.Spacing.lg) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(ChopTheme.Colors.primaryInk)
                .frame(width: 56, height: 56)
                .background(ChopTheme.Colors.secondarySurface)
                .clipShape(Circle())

            Text("Không còn ảnh gốc")
                .font(.headline)

            Button("Quay lại") {
                dismiss()
            }
            .buttonStyle(ChopPrimaryButtonStyle())
            .frame(maxWidth: 220)
        }
        .padding(ChopTheme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ChopTheme.Colors.background)
    }

    private func openVideoInCutStitch(url: URL) {
        // Keep an independent read-only copy so post-render editing is non-destructive
        let persistedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("chop_vid_\(UUID().uuidString).mov")
        do {
            try? FileManager.default.removeItem(at: persistedURL)
            try FileManager.default.copyItem(at: url, to: persistedURL)
        } catch {
            return
        }

        Task {
            if let clip = try? await VideoTimelineEngine.inspectClip(at: persistedURL, displayName: "Chớp") {
                await MainActor.run {
                    timelineClipsToEdit = [clip]
                }
            }
        }
    }

    private func formatTimecode(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let mins = Int(clamped) / 60
        let secs = clamped - Double(mins * 60)
        if mins > 0 {
            return String(format: "%d:%04.1f", mins, secs)
        }
        return String(format: "%.1fs", secs)
    }

    private func resetConfiguration() {
        var reset = ExportConfiguration()
        reset.quality = defaultQuality
        reset.preserveOriginalCreationDate = defaultKeepOriginalDate
        reset.trimStartIndex = 0
        reset.trimEndIndex = max(1, items.count - 1)
        controller.configuration = reset
        controller.rebuildTimeline()
        feedbackCounter += 1
    }

    private func registerPhotoObserver() {
        let hasPhotoKitItems = items.contains { $0.localIdentifier != nil }
        guard hasPhotoKitItems else { return }

        photoRelay.onChange = { [items] in
            Task.detached(priority: .utility) {
                let remaining = BurstLibraryService.shared.countExistingItems(in: items)
                if remaining < 2 {
                    await MainActor.run {
                        sourcesMissing = true
                        controller.isPlaying = false
                        controller.pauseAudio()
                    }
                }
            }
        }
        PHPhotoLibrary.shared().register(photoRelay)
    }
}

private struct HalideInstrumentButton: View {
    let icon: String
    let label: String
    let isHighlighted: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(isHighlighted ? ChopTheme.Colors.primaryInk : ChopTheme.Colors.secondaryInk)
                Text(label)
                    .font(.caption.weight(isHighlighted ? .semibold : .regular).monospacedDigit())
                    .foregroundStyle(isHighlighted ? ChopTheme.Colors.primaryInk : ChopTheme.Colors.secondaryInk)
                    .lineLimit(1)
                Circle()
                    .fill(isHighlighted ? ChopTheme.Colors.accent : Color.clear)
                    .frame(width: 4, height: 4)
            }
            .frame(minWidth: 64, minHeight: 50)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Edge-to-edge clipped filmstrip trim bar with flush accent handles (zero corner overhang).
private struct FlushTrimScrubBar: View {
    let totalCount: Int
    let thumbnails: [UIImage]
    @Binding var trimStartIndex: Int
    @Binding var trimEndIndex: Int
    let playheadProgress: Double
    let onScrubBegin: () -> Void
    let onScrubChange: (Double) -> Void
    let onScrubEnd: () -> Void

    @State private var isDragging = false

    private let barHeight: CGFloat = 44
    private let handleWidth: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let totalWidth = max(handleWidth * 3, geo.size.width)
            let innerWidth = totalWidth - handleWidth * 2
            let maxIndex = max(1, totalCount - 1)
            let startFrac = CGFloat(trimStartIndex) / CGFloat(maxIndex)
            let endFrac = CGFloat(trimEndIndex) / CGFloat(maxIndex)

            let leftHandleX = startFrac * innerWidth
            let rightHandleX = handleWidth + endFrac * innerWidth
            let activeSpanWidth = max(2, rightHandleX - (leftHandleX + handleWidth))
            let playheadX = (leftHandleX + handleWidth) + CGFloat(playheadProgress) * activeSpanWidth

            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    if thumbnails.isEmpty {
                        Rectangle()
                            .fill(ChopTheme.Colors.secondarySurface)
                    } else {
                        ForEach(Array(thumbnails.enumerated()), id: \.offset) { _, image in
                            Image(uiImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(maxWidth: .infinity, maxHeight: barHeight)
                                .clipped()
                        }
                    }
                }
                .frame(width: totalWidth, height: barHeight)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                onScrubBegin()
                            }
                            let span = max(1, rightHandleX - (leftHandleX + handleWidth))
                            let rel = (value.location.x - (leftHandleX + handleWidth)) / span
                            onScrubChange(Double(max(0, min(1, rel))))
                        }
                        .onEnded { _ in
                            isDragging = false
                            onScrubEnd()
                        }
                )

                // Dimmed inactive spans
                if leftHandleX > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.62))
                        .frame(width: leftHandleX, height: barHeight)
                        .allowsHitTesting(false)
                }

                let trailingWidth = max(0, totalWidth - (rightHandleX + handleWidth))
                if trailingWidth > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.62))
                        .frame(width: trailingWidth, height: barHeight)
                        .offset(x: rightHandleX + handleWidth)
                        .allowsHitTesting(false)
                }

                // Flush top & bottom accent borders strictly inside active span
                VStack {
                    Rectangle()
                        .fill(ChopTheme.Colors.accent)
                        .frame(height: 2)
                    Spacer()
                    Rectangle()
                        .fill(ChopTheme.Colors.accent)
                        .frame(height: 2)
                }
                .frame(width: max(0, (rightHandleX + handleWidth) - leftHandleX), height: barHeight)
                .offset(x: leftHandleX)
                .allowsHitTesting(false)

                // Playhead needle
                Capsule()
                    .fill(Color.white)
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.black.opacity(0.35), lineWidth: 0.5)
                    }
                    .frame(width: 2.5, height: barHeight - 6)
                    .offset(x: max(leftHandleX + handleWidth, min(rightHandleX - 2.5, playheadX)))
                    .allowsHitTesting(false)

                // Left handle
                handleCap
                    .offset(x: leftHandleX)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if !isDragging {
                                    isDragging = true
                                    onScrubBegin()
                                }
                                let frac = max(0, min(1, value.location.x / max(1, innerWidth)))
                                let proposed = Int((frac * CGFloat(maxIndex)).rounded())
                                let clamped = max(0, min(trimEndIndex - 1, proposed))
                                if clamped != trimStartIndex {
                                    trimStartIndex = clamped
                                }
                                onScrubChange(0)
                            }
                            .onEnded { _ in
                                isDragging = false
                                onScrubEnd()
                            }
                    )

                // Right handle
                handleCap
                    .offset(x: rightHandleX)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                if !isDragging {
                                    isDragging = true
                                    onScrubBegin()
                                }
                                let frac = max(0, min(1, (value.location.x - handleWidth) / max(1, innerWidth)))
                                let proposed = Int((frac * CGFloat(maxIndex)).rounded())
                                let clamped = max(trimStartIndex + 1, min(maxIndex, proposed))
                                if clamped != trimEndIndex {
                                    trimEndIndex = clamped
                                }
                                onScrubChange(1)
                            }
                            .onEnded { _ in
                                isDragging = false
                                onScrubEnd()
                            }
                    )
            }
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.xs, style: .continuous))
        }
        .frame(height: barHeight)
    }

    private var handleCap: some View {
        ZStack {
            Rectangle()
                .fill(ChopTheme.Colors.accent)
            Capsule()
                .fill(Color.white)
                .frame(width: 2, height: 14)
        }
        .frame(width: handleWidth, height: barHeight)
        .contentShape(Rectangle().inset(by: -14))
    }
}
