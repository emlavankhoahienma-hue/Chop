import SwiftUI
import UIKit

struct ExportProgressSheet: View {
    let items: [FrameSourceItem]
    let configuration: ExportConfiguration
    let initialCheckpoint: ExportCheckpoint?
    let previewCompletedMetadata: ExportedVideoMetadata?
    let onOpenCutStitch: ((URL) -> Void)?
    let onAdjustAnother: () -> Void
    let onFallbackStandardQuality: () -> Void

    @Environment(\.dismiss) private var dismiss

    private enum Phase {
        case checking
        case exporting
        case pausedInBackground
        case completed(videoURL: URL, metadata: ExportedVideoMetadata)
        case photoPermissionDenied(videoURL: URL, metadata: ExportedVideoMetadata)
        case insufficientDisk(message: String, standardMB: Int)
        case failed(String)
    }

    @State private var phase: Phase = .checking
    @State private var activeConfig: ExportConfiguration
    @State private var progressFraction: Double = 0
    @State private var completedPairs: Int = 0
    @State private var totalPairs: Int = 0
    @State private var etaSeconds: Double?
    @State private var isThermalThrottling: Bool = false
    @State private var resumedPhotoIndex: Int?
    @State private var exporter = SegmentedVideoExporter()
    @State private var exportTask: Task<Void, Never>?
    @State private var pendingCheckpoint: ExportCheckpoint?
    @State private var exportedTempURL: URL?
    @State private var showShareSheet = false
    @State private var successTrigger = 0
    @State private var lifecycleObserverID: UUID?

    init(
        items: [FrameSourceItem],
        configuration: ExportConfiguration,
        initialCheckpoint: ExportCheckpoint? = nil,
        previewCompletedMetadata: ExportedVideoMetadata? = nil,
        onOpenCutStitch: ((URL) -> Void)? = nil,
        onAdjustAnother: @escaping () -> Void,
        onFallbackStandardQuality: @escaping () -> Void
    ) {
        self.items = items
        self.configuration = configuration
        self.initialCheckpoint = initialCheckpoint
        self.previewCompletedMetadata = previewCompletedMetadata
        self.onOpenCutStitch = onOpenCutStitch
        self.onAdjustAnother = onAdjustAnother
        self.onFallbackStandardQuality = onFallbackStandardQuality
        _activeConfig = State(initialValue: configuration)
        _pendingCheckpoint = State(initialValue: initialCheckpoint)
    }

    private var isActiveExport: Bool {
        switch phase {
        case .checking, .exporting, .pausedInBackground:
            return true
        default:
            return false
        }
    }

    var body: some View {
        VStack(spacing: ChopTheme.Spacing.lg) {
            switch phase {
            case .checking:
                checkingView
            case .exporting:
                exportingView
            case .pausedInBackground:
                pausedView
            case let .completed(videoURL, metadata):
                completedView(videoURL: videoURL, metadata: metadata)
            case let .photoPermissionDenied(_, metadata):
                permissionDeniedView(metadata: metadata)
            case let .insufficientDisk(message, standardMB):
                insufficientDiskView(message: message, standardMB: standardMB)
            case let .failed(message):
                failedView(message: message)
            }
        }
        .padding(.horizontal, ChopTheme.Spacing.xl)
        .padding(.top, ChopTheme.Spacing.xl)
        .padding(.bottom, ChopTheme.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ChopTheme.Colors.surface)
        .presentationDetents([.height(330)])
        .presentationDragIndicator(isActiveExport ? .hidden : .visible)
        .interactiveDismissDisabled(isActiveExport)
        .sensoryFeedback(.success, trigger: successTrigger)
        .sheet(isPresented: $showShareSheet) {
            if let url = exportedTempURL {
                ActivityShareSheet(items: [url])
            }
        }
        .onAppear {
            if let demoMeta = previewCompletedMetadata {
                let dummy = FileManager.default.temporaryDirectory.appendingPathComponent("demo.mov")
                phase = .completed(videoURL: dummy, metadata: demoMeta)
                return
            }
            registerForegroundResume()
            startExport(checkpoint: initialCheckpoint)
        }
        .onDisappear {
            if let token = lifecycleObserverID {
                GPUExecutionGate.shared.removeLifecycleObserver(token)
                lifecycleObserverID = nil
            }
            exportTask?.cancel()
            cleanupExportedTempFile()
        }
    }

    private func stateIconBadge(_ systemName: String, accented: Bool = false) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(accented ? ChopTheme.Colors.accentForeground : ChopTheme.Colors.primaryInk)
            .frame(width: 52, height: 52)
            .background(accented ? ChopTheme.Colors.accent : ChopTheme.Colors.secondarySurface)
            .clipShape(Circle())
    }

    private var checkingView: some View {
        VStack(spacing: ChopTheme.Spacing.md) {
            ProgressView()
                .tint(ChopTheme.Colors.primaryInk)
            Text("Đang chuẩn bị...")
                .font(.subheadline)
                .foregroundStyle(ChopTheme.Colors.secondaryInk)
        }
    }

    private var exportingView: some View {
        VStack(spacing: ChopTheme.Spacing.md) {
            VStack(spacing: ChopTheme.Spacing.xs) {
                Text("\(Int((progressFraction * 100).rounded()))%")
                    .font(.system(size: 36, weight: .semibold).monospacedDigit())
                    .foregroundStyle(ChopTheme.Colors.primaryInk)

                Text(exportDetailLine)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    .multilineTextAlignment(.center)
            }

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(ChopTheme.Colors.secondarySurface)
                    Capsule()
                        .fill(ChopTheme.Colors.accent)
                        .frame(width: max(8, geo.size.width * CGFloat(progressFraction)))
                }
            }
            .frame(height: 5)
            .padding(.top, ChopTheme.Spacing.xs)

            if isThermalThrottling {
                Text("Đang giảm tốc độ để giữ mát máy")
                    .font(.caption)
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
            }

            Spacer(minLength: ChopTheme.Spacing.sm)

            Button("Huỷ") {
                cancelExportAndDismiss()
            }
            .buttonStyle(ChopSecondaryButtonStyle())
        }
    }

    private var exportDetailLine: String {
        if let resumed = resumedPhotoIndex, completedPairs <= resumed + 1 {
            return "Tiếp tục từ ảnh \(resumed) / \(max(1, totalPairs))"
        }
        let base = "Ảnh \(completedPairs) / \(max(1, totalPairs))"
        if let eta = etaSeconds, eta >= 1.0 {
            return "\(base) · Còn ~\(Int(eta.rounded()))s"
        }
        return base
    }

    private var pausedView: some View {
        VStack(spacing: ChopTheme.Spacing.md) {
            ProgressView()
                .tint(ChopTheme.Colors.primaryInk)
            Text("Đã tạm lưu tiến trình")
                .font(.subheadline)
                .foregroundStyle(ChopTheme.Colors.secondaryInk)
        }
    }

    private func completedView(videoURL: URL, metadata: ExportedVideoMetadata) -> some View {
        VStack(spacing: ChopTheme.Spacing.md) {
            stateIconBadge("checkmark", accented: true)

            VStack(spacing: ChopTheme.Spacing.xs) {
                Text("Đã lưu vào Ảnh")
                    .font(.headline)
                Text(metadata.formattedSummaryLine)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
            }

            Spacer(minLength: 4)

            VStack(spacing: ChopTheme.Spacing.sm) {
                if let onOpenCutStitch {
                    Button("Cắt ghép") {
                        onOpenCutStitch(videoURL)
                    }
                    .buttonStyle(ChopPrimaryButtonStyle())

                    HStack(spacing: ChopTheme.Spacing.sm) {
                        Button("Chia sẻ") {
                            showShareSheet = true
                        }
                        .buttonStyle(ChopSecondaryButtonStyle())

                        Button("Xong") {
                            dismiss()
                        }
                        .buttonStyle(ChopSecondaryButtonStyle())
                    }
                } else {
                    Button("Xong") {
                        dismiss()
                    }
                    .buttonStyle(ChopPrimaryButtonStyle())

                    HStack(spacing: ChopTheme.Spacing.sm) {
                        Button("Chia sẻ") {
                            showShareSheet = true
                        }
                        .buttonStyle(ChopSecondaryButtonStyle())

                        Button("Chỉnh tiếp") {
                            onAdjustAnother()
                        }
                        .buttonStyle(ChopSecondaryButtonStyle())
                    }
                }
            }
        }
    }

    private func permissionDeniedView(metadata: ExportedVideoMetadata) -> some View {
        VStack(spacing: ChopTheme.Spacing.md) {
            stateIconBadge("folder")

            VStack(spacing: ChopTheme.Spacing.xs) {
                Text("Chưa có quyền lưu Ảnh")
                    .font(.headline)
                Text(metadata.formattedSummaryLine)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
            }

            Spacer(minLength: 4)

            VStack(spacing: ChopTheme.Spacing.sm) {
                Button("Lưu vào Tệp") {
                    showShareSheet = true
                }
                .buttonStyle(ChopPrimaryButtonStyle())

                Button("Cài đặt quyền") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .buttonStyle(ChopSecondaryButtonStyle())
            }
        }
    }

    private func insufficientDiskView(message: String, standardMB: Int) -> some View {
        VStack(spacing: ChopTheme.Spacing.md) {
            stateIconBadge("externaldrive")

            VStack(spacing: ChopTheme.Spacing.xs) {
                Text("Không đủ bộ nhớ")
                    .font(.headline)
                Text(message)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    .multilineTextAlignment(.center)
            }

            Spacer(minLength: 4)

            VStack(spacing: ChopTheme.Spacing.sm) {
                if activeConfig.quality != .standard {
                    Button("Xuất 1080p (~\(standardMB) MB)") {
                        activeConfig.quality = .standard
                        onFallbackStandardQuality()
                        startExport(checkpoint: nil)
                    }
                    .buttonStyle(ChopPrimaryButtonStyle())
                }

                Button("Đóng") {
                    dismiss()
                }
                .buttonStyle(ChopSecondaryButtonStyle())
            }
        }
    }

    private func failedView(message: String) -> some View {
        VStack(spacing: ChopTheme.Spacing.md) {
            stateIconBadge("exclamationmark.triangle")

            VStack(spacing: ChopTheme.Spacing.xs) {
                Text("Không xuất được video")
                    .font(.headline)
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
            }

            Spacer(minLength: 4)

            VStack(spacing: ChopTheme.Spacing.sm) {
                Button("Thử lại") {
                    startExport(checkpoint: pendingCheckpoint)
                }
                .buttonStyle(ChopPrimaryButtonStyle())

                Button("Đóng") {
                    dismiss()
                }
                .buttonStyle(ChopSecondaryButtonStyle())
            }
        }
    }

    private func startExport(checkpoint: ExportCheckpoint?) {
        exportTask?.cancel()
        phase = .checking
        if checkpoint == nil {
            progressFraction = 0
            completedPairs = 0
            etaSeconds = nil
            resumedPhotoIndex = nil
        }

        let currentItems = items
        let currentCfg = activeConfig
        let newExporter = SegmentedVideoExporter()
        exporter = newExporter

        exportTask = Task {
            do {
                let plan = try TimelineSequenceBuilder.build(
                    items: currentItems,
                    configuration: currentCfg,
                    forExport: true
                )
                await MainActor.run {
                    totalPairs = plan.pairs.count
                    phase = .exporting
                }

                let output = try await newExporter.export(
                    items: currentItems,
                    configuration: currentCfg,
                    resumeCheckpoint: checkpoint,
                    onProgress: { update in
                        Task { @MainActor in
                            progressFraction = update.fractionCompleted
                            completedPairs = update.completedPairs
                            totalPairs = update.totalPairs
                            etaSeconds = update.estimatedRemainingSeconds
                            isThermalThrottling = update.isThermalThrottling
                            resumedPhotoIndex = update.resumedFromPhotoIndex
                        }
                    }
                )

                let metadata = try await PhotoLibrarySaver.inspectExportedVideo(at: output.videoURL)

                await MainActor.run {
                    exportedTempURL = output.videoURL
                    pendingCheckpoint = nil
                }

                do {
                    try await PhotoLibrarySaver.saveVideoToLibrary(
                        at: output.videoURL,
                        creationDate: output.originalCreationDate
                    )
                    await MainActor.run {
                        phase = .completed(videoURL: output.videoURL, metadata: metadata)
                        successTrigger += 1
                    }
                } catch PhotoSaveError.permissionDenied {
                    await MainActor.run {
                        phase = .photoPermissionDenied(videoURL: output.videoURL, metadata: metadata)
                    }
                }
            } catch let DiskGuardError.insufficientSpace(requiredBytes, availableBytes) {
                var stdCfg = currentCfg
                stdCfg.quality = .standard
                let duration = (try? TimelineSequenceBuilder.build(items: currentItems, configuration: stdCfg, forExport: true).durationSeconds) ?? 5.0
                let stdBytes = stdCfg.estimatedFileSizeBytes(durationSeconds: duration)
                let stdMB = max(1, Int((Double(stdBytes) / (1024 * 1024)).rounded()))
                let err = DiskGuardError.insufficientSpace(requiredBytes: requiredBytes, availableBytes: availableBytes)
                await MainActor.run {
                    phase = .insufficientDisk(message: err.localizedDescription, standardMB: stdMB)
                }
            } catch let SegmentedExportError.pausedForBackground(savedCheckpoint) {
                await MainActor.run {
                    pendingCheckpoint = savedCheckpoint
                    phase = .pausedInBackground
                }
            } catch SegmentedExportError.cancelled {
                await MainActor.run {
                    dismiss()
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    phase = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func registerForegroundResume() {
        lifecycleObserverID = GPUExecutionGate.shared.addLifecycleObserver(
            onBackground: {},
            onForeground: {
                Task { @MainActor in
                    if case .pausedInBackground = phase, let cp = pendingCheckpoint {
                        startExport(checkpoint: cp)
                    }
                }
            }
        )
    }

    private func cancelExportAndDismiss() {
        exporter.cancel()
        exportTask?.cancel()
        if let cp = pendingCheckpoint {
            CheckpointStore.removeJob(jobID: cp.jobID)
            pendingCheckpoint = nil
        }
        CheckpointStore.clearAllExportCheckpoints()
        cleanupExportedTempFile()
        dismiss()
    }

    private func cleanupExportedTempFile() {
        if let url = exportedTempURL {
            try? FileManager.default.removeItem(at: url)
            exportedTempURL = nil
        }
    }
}

struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
