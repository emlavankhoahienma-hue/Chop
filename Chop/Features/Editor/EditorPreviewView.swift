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
            return max(0.4, min(2.4, src.width / max(1, src.height)))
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

    var body: some View {
        Group {
            if sourcesMissing {
                missingSourcesView
            } else {
                editorContent
            }
        }
        .background(ChopTheme.Colors.background.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text("\(controller.trimmedFrameCount) ảnh • \(String(format: "%.1fs", exportDurationEstimate))")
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
            ZStack {
                ChopTheme.Colors.previewCanvas

                MetalPreviewView(
                    controller: controller,
                    aspectRatio: controller.configuration.aspectRatio
                )
                .aspectRatio(previewAspectRatioValue, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
                .padding(ChopTheme.Spacing.md)
                .onTapGesture {
                    controller.isPlaying.toggle()
                    feedbackCounter += 1
                }

                if !controller.isFirstFrameReady {
                    ProgressView()
                        .tint(.primary)
                }

                if corruptBannerVisible && controller.skippedCorruptCount > 0 {
                    VStack {
                        Text("Đã bỏ qua \(controller.skippedCorruptCount) ảnh lỗi dữ liệu")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, ChopTheme.Spacing.md)
                            .padding(.vertical, ChopTheme.Spacing.sm)
                            .background(.ultraThinMaterial)
                            .clipShape(Capsule())
                            .padding(.top, ChopTheme.Spacing.md)
                        Spacer()
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: ChopTheme.Spacing.md) {
                if controller.isSmoothingPreview {
                    Text("Đang làm mượt xem trước...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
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

                controlChipRow

                Button("Lưu video") {
                    controller.isPlaying = false
                    showExportSheet = true
                }
                .buttonStyle(ChopPrimaryButtonStyle())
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

    private var controlChipRow: some View {
        HStack(spacing: ChopTheme.Spacing.sm) {
            EditorControlChip(
                icon: "gauge.with.needle",
                title: "Tốc độ",
                value: controller.configuration.speed.label
            ) {
                controller.configuration.speed = controller.configuration.speed.next()
                controller.rebuildTimeline()
                feedbackCounter += 1
            }

            EditorControlChip(
                icon: "repeat",
                title: "Lặp",
                value: controller.configuration.loopStyle.label
            ) {
                controller.configuration.loopStyle = controller.configuration.loopStyle.next()
                controller.rebuildTimeline()
                feedbackCounter += 1
            }

            EditorControlChip(
                icon: "waveform.path",
                title: "Làm mượt",
                value: controller.configuration.smoothInterpolation ? "Bật" : "Tắt"
            ) {
                controller.configuration.smoothInterpolation.toggle()
                controller.rebuildTimeline()
                feedbackCounter += 1
            }

            EditorControlChip(
                icon: "aspectratio",
                title: controller.configuration.quality.shortLabel,
                value: controller.configuration.aspectRatio.label
            ) {
                showFormatSheet = true
                feedbackCounter += 1
            }
        }
    }

    private var missingSourcesView: some View {
        VStack(spacing: ChopTheme.Spacing.lg) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 36, weight: .regular))
                .foregroundStyle(.secondary)

            Text("Ảnh gốc không còn trong Thư viện")
                .font(.headline)
                .multilineTextAlignment(.center)

            Button("Quay về Thư viện") {
                dismiss()
            }
            .buttonStyle(ChopPrimaryButtonStyle())
            .frame(maxWidth: 240)
        }
        .padding(ChopTheme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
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
            let remaining = BurstLibraryService.shared.countExistingItems(in: items)
            if remaining < 2 {
                sourcesMissing = true
                controller.isPlaying = false
            }
        }
        PHPhotoLibrary.shared().register(photoRelay)
    }
}

private struct EditorControlChip: View {
    let icon: String
    let title: String
    let value: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                Text(value)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(minHeight: 54)
            .padding(.horizontal, ChopTheme.Spacing.xs)
            .background(ChopTheme.Colors.secondarySurface)
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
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

    private let barHeight: CGFloat = 46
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

                // Dimmed excluded prefix & suffix
                Rectangle()
                    .fill(Color.black.opacity(0.55))
                    .frame(width: max(0, leftHandleX), height: barHeight)
                    .allowsHitTesting(false)

                Rectangle()
                    .fill(Color.black.opacity(0.55))
                    .frame(width: max(0, totalWidth - (rightHandleX + handleWidth)), height: barHeight)
                    .offset(x: rightHandleX + handleWidth)
                    .allowsHitTesting(false)

                // Top & bottom trim rails in single accent color
                VStack {
                    Rectangle()
                        .fill(ChopTheme.Colors.accent)
                        .frame(height: 2.5)
                    Spacer()
                    Rectangle()
                        .fill(ChopTheme.Colors.accent)
                        .frame(height: 2.5)
                }
                .frame(width: max(0, (rightHandleX + handleWidth) - leftHandleX), height: barHeight)
                .offset(x: leftHandleX)
                .allowsHitTesting(false)

                // Playhead needle
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: barHeight - 4)
                    .offset(x: playheadX)
                    .allowsHitTesting(false)

                // Left trim handle
                trimHandle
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
                trimHandle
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

    private var trimHandle: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(ChopTheme.Colors.accent)
            Capsule()
                .fill(Color.white)
                .frame(width: 2.5, height: 16)
        }
        .frame(width: handleWidth, height: barHeight)
        .contentShape(Rectangle().inset(by: -15))
    }
}
