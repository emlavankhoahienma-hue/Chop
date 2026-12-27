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
    @State private var showExportSheet = false
    @State private var sourcesMissing = false
    @State private var corruptBannerVisible = false
    @State private var feedbackCounter = 0
    @State private var photoRelay = PhotoChangeRelay()

    init(
        items: [FrameSourceItem],
        defaultQuality: ExportQuality,
        defaultKeepOriginalDate: Bool
    ) {
        self.items = items
        self.defaultQuality = defaultQuality
        self.defaultKeepOriginalDate = defaultKeepOriginalDate

        var initialConfig = ExportConfiguration()
        initialConfig.quality = defaultQuality
        initialConfig.preserveOriginalCreationDate = defaultKeepOriginalDate
        initialConfig.trimStartIndex = 0
        initialConfig.trimEndIndex = max(1, items.count - 1)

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
        return "\(start)–\(end) / \(items.count)"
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
                    .foregroundStyle(.primary)
            }
            ToolbarItem(placement: .topBarTrailing) {
                if canReset && !sourcesMissing {
                    Button("Đặt lại") {
                        resetConfiguration()
                    }
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                }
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
        .sheet(isPresented: $showExportSheet) {
            ExportProgressSheet(
                items: items,
                configuration: controller.configuration,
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
            // Media Preview Stage
            ZStack {
                ChopTheme.Colors.previewCanvas

                MetalPreviewView(
                    controller: controller,
                    aspectRatio: controller.configuration.aspectRatio
                )
                .aspectRatio(previewAspectRatioValue, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
                .padding(.horizontal, ChopTheme.Spacing.md)
                .padding(.vertical, ChopTheme.Spacing.md)
                .contentShape(Rectangle())
                .onTapGesture {
                    controller.isPlaying.toggle()
                    feedbackCounter += 1
                }

                if !controller.isFirstFrameReady {
                    ProgressView()
                        .tint(.primary)
                } else if !controller.isPlaying {
                    Image(systemName: "play.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 52, height: 52)
                        .background(.ultraThinMaterial)
                        .clipShape(Circle())
                        .allowsHitTesting(false)
                }

                VStack(spacing: ChopTheme.Spacing.xs) {
                    if corruptBannerVisible && controller.skippedCorruptCount > 0 {
                        statusPill("Đã bỏ qua \(controller.skippedCorruptCount) ảnh lỗi dữ liệu")
                    } else if controller.isSmoothingPreview && controller.isFirstFrameReady {
                        statusPill("Đang làm mượt xem trước...")
                    }
                    Spacer()
                }
                .padding(.top, ChopTheme.Spacing.md)
                .allowsHitTesting(false)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Unified Clean Editing Deck
            VStack(spacing: ChopTheme.Spacing.md) {
                HStack(spacing: ChopTheme.Spacing.sm) {
                    Button {
                        controller.isPlaying.toggle()
                        feedbackCounter += 1
                    } label: {
                        Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 34, height: 34)
                            .background(ChopTheme.Colors.secondarySurface)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: 36, alignment: .leading)

                    Text("\(formatTimecode(controller.currentPlaybackSeconds)) / \(formatTimecode(controller.activeDurationSeconds))")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)

                    Spacer()

                    Text(trimRangeLabel)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                TrimScrubBar(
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

                toolControlStrip

                Button("Lưu video") {
                    controller.isPlaying = false
                    showExportSheet = true
                }
                .buttonStyle(ChopPrimaryButtonStyle())
                .padding(.top, ChopTheme.Spacing.xs)
            }
            .padding(.horizontal, ChopTheme.Spacing.lg)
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

    private var toolControlStrip: some View {
        HStack(spacing: ChopTheme.Spacing.sm) {
            EditorToolButton(
                icon: "gauge.with.needle",
                label: controller.configuration.speed.label,
                isActive: controller.configuration.speed != .normal
            ) {
                controller.configuration.speed = controller.configuration.speed.next()
                controller.rebuildTimeline()
                feedbackCounter += 1
            }

            EditorToolButton(
                icon: "repeat",
                label: controller.configuration.loopStyle.label,
                isActive: controller.configuration.loopStyle != .forward
            ) {
                controller.configuration.loopStyle = controller.configuration.loopStyle.next()
                controller.rebuildTimeline()
                feedbackCounter += 1
            }

            EditorToolButton(
                icon: "waveform.path",
                label: controller.configuration.smoothInterpolation ? "Mượt" : "Gốc",
                isActive: controller.configuration.smoothInterpolation
            ) {
                controller.configuration.smoothInterpolation.toggle()
                controller.rebuildTimeline()
                feedbackCounter += 1
            }

            EditorToolButton(
                icon: "aspectratio",
                label: "\(controller.configuration.quality.shortLabel) · \(controller.configuration.aspectRatio.label)",
                isActive: controller.configuration.aspectRatio != .original || controller.configuration.quality != defaultQuality
            ) {
                showFormatSheet = true
                feedbackCounter += 1
            }
        }
    }

    private func statusPill(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, ChopTheme.Spacing.md)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())
    }

    private var missingSourcesView: some View {
        VStack(spacing: ChopTheme.Spacing.lg) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 60, height: 60)
                .background(ChopTheme.Colors.secondarySurface)
                .clipShape(Circle())

            VStack(spacing: ChopTheme.Spacing.xs) {
                Text("Ảnh gốc không còn trong Thư viện")
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("Loạt ảnh này có thể đã bị xóa khỏi ứng dụng Ảnh.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button("Quay về Thư viện") {
                dismiss()
            }
            .buttonStyle(ChopPrimaryButtonStyle())
            .frame(maxWidth: 240)
        }
        .padding(ChopTheme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ChopTheme.Colors.background)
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
                    }
                }
            }
        }
        PHPhotoLibrary.shared().register(photoRelay)
    }
}

private struct EditorToolButton: View {
    let icon: String
    let label: String
    let isActive: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.6))
                Text(label)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.65))
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 54)
            .padding(.horizontal, ChopTheme.Spacing.xs)
            .background(isActive ? ChopTheme.Colors.activePillSurface : ChopTheme.Colors.secondarySurface)
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}

private struct TrimScrubBar: View {
    let totalCount: Int
    let thumbnails: [UIImage]
    @Binding var trimStartIndex: Int
    @Binding var trimEndIndex: Int
    let playheadProgress: Double
    let onScrubBegin: () -> Void
    let onScrubChange: (Double) -> Void
    let onScrubEnd: () -> Void

    @State private var isDragging = false

    private let barHeight: CGFloat = 48
    private let handleWidth: CGFloat = 15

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
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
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

                // Dimmed excluded regions
                if leftHandleX > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.60))
                        .frame(width: leftHandleX + 2, height: barHeight)
                        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
                        .allowsHitTesting(false)
                }

                if totalWidth - (rightHandleX + handleWidth) > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.60))
                        .frame(width: max(0, totalWidth - (rightHandleX + handleWidth)) + 2, height: barHeight)
                        .offset(x: rightHandleX + handleWidth - 2)
                        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
                        .allowsHitTesting(false)
                }

                // Subtle top & bottom trim rails in single accent color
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

                // Crisp high-contrast playhead capsule
                Capsule()
                    .fill(Color.white)
                    .overlay {
                        Capsule()
                            .strokeBorder(Color.black.opacity(0.35), lineWidth: 0.5)
                    }
                    .frame(width: 3, height: barHeight - 6)
                    .offset(x: max(leftHandleX + handleWidth, min(rightHandleX - 3, playheadX)))
                    .allowsHitTesting(false)

                // Left trim handle
                trimHandle(isLeft: true)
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

                // Right trim handle
                trimHandle(isLeft: false)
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
        }
        .frame(height: barHeight)
    }

    private func trimHandle(isLeft: Bool) -> some View {
        ZStack {
            UnevenRoundedRectangle(
                topLeadingRadius: isLeft ? ChopTheme.Radius.sm : 2,
                bottomLeadingRadius: isLeft ? ChopTheme.Radius.sm : 2,
                bottomTrailingRadius: isLeft ? 2 : ChopTheme.Radius.sm,
                topTrailingRadius: isLeft ? 2 : ChopTheme.Radius.sm,
                style: .continuous
            )
            .fill(ChopTheme.Colors.accent)

            Capsule()
                .fill(Color.white.opacity(0.95))
                .frame(width: 2.5, height: 16)
        }
        .frame(width: handleWidth, height: barHeight)
        .contentShape(Rectangle().inset(by: -15))
    }
}
