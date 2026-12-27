import SwiftUI
import Photos
import PhotosUI
import UIKit

struct LibraryView: View {
    @Binding var appearanceRaw: String
    @Binding var defaultQualityRaw: String
    @Binding var preserveOriginalDate: Bool

    @State private var authStatus: PHAuthorizationStatus = BurstLibraryService.shared.authorizationStatus()
    @State private var burstGroups: [BurstGroupSummary] = []
    @State private var isLoadingLibrary = false
    @State private var downloadingBurstID: String?
    @State private var downloadProgress: (completed: Int, total: Int)?
    @State private var downloadTask: Task<Void, Never>?

    @State private var navigationPath = NavigationPath()
    @State private var showPhotoPicker = false
    @State private var showSettings = false
    @State private var showSinglePhotoAlert = false
    @State private var bannerMessage: String?
    @State private var detectedLimitedPartialBurst = false
    @State private var resumableCheckpoint: ExportCheckpoint?
    @State private var showResumeExportSheet = false

    private let gridColumns = [
        GridItem(.flexible(), spacing: ChopTheme.Spacing.md),
        GridItem(.flexible(), spacing: ChopTheme.Spacing.md)
    ]

    private var defaultQuality: ExportQuality {
        ExportQuality(rawValue: defaultQualityRaw) ?? .high
    }

    private var showLimitedBanner: Bool {
        authStatus == .limited || detectedLimitedPartialBurst || burstGroups.contains(where: \.isLimitedPartial)
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ZStack(alignment: .bottom) {
                ChopTheme.Colors.background
                    .ignoresSafeArea()

                mainContent

                if let message = bannerMessage {
                    toastBanner(message)
                        .padding(.horizontal, ChopTheme.Spacing.lg)
                        .padding(.bottom, 84)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("Chớp")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.body.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: ChopTheme.Metrics.minTouchTarget)
                    }
                    .accessibilityLabel("Cài đặt")
                }
            }
            .navigationDestination(for: EditorRoute.self) { route in
                EditorPreviewView(
                    items: route.items,
                    defaultQuality: defaultQuality,
                    defaultKeepOriginalDate: preserveOriginalDate
                )
            }
            .safeAreaInset(edge: .bottom) {
                if authStatus == .authorized || authStatus == .limited {
                    bottomPickerBar
                }
            }
            .sheet(isPresented: $showPhotoPicker) {
                OrderedPhotoPicker(
                    onComplete: { result in
                        handlePickerResult(result)
                    },
                    onCancel: {}
                )
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showSettings) {
                SettingsSheet(
                    appearanceRaw: $appearanceRaw,
                    defaultQualityRaw: $defaultQualityRaw,
                    preserveOriginalDate: $preserveOriginalDate
                )
            }
            .sheet(isPresented: $showResumeExportSheet, onDismiss: {
                resumableCheckpoint = CheckpointStore.loadLatestCheckpoint()
            }) {
                if let cp = resumableCheckpoint {
                    ExportProgressSheet(
                        items: cp.sourceItems,
                        configuration: cp.configuration,
                        initialCheckpoint: cp,
                        onAdjustAnother: {
                            showResumeExportSheet = false
                        },
                        onFallbackStandardQuality: {}
                    )
                }
            }
            .alert("Cần ít nhất 2 ảnh để tạo chuyển động", isPresented: $showSinglePhotoAlert) {
                Button("Chọn lại") {
                    showPhotoPicker = true
                }
                Button("Đóng", role: .cancel) {}
            } message: {
                Text("Hãy chọn từ 2 ảnh trở lên hoặc chạm vào một loạt chụp liên tục.")
            }
            .onAppear {
                refreshLibrary()
                resumableCheckpoint = CheckpointStore.loadLatestCheckpoint()
            }
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        switch authStatus {
        case .notDetermined:
            onboardingPermissionView(isDenied: false)
        case .denied, .restricted:
            onboardingPermissionView(isDenied: true)
        case .authorized, .limited:
            if isLoadingLibrary && burstGroups.isEmpty {
                loadingGridSkeleton
            } else if burstGroups.isEmpty {
                emptyBurstsView
            } else {
                burstGridView
            }
        @unknown default:
            onboardingPermissionView(isDenied: false)
        }
    }

    private func onboardingPermissionView(isDenied: Bool) -> some View {
        VStack(spacing: ChopTheme.Spacing.lg) {
            Spacer()

            Image("AppLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 68, height: 68)
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.lg, style: .continuous))

            VStack(spacing: ChopTheme.Spacing.sm) {
                Text("Ghép loạt ảnh thành video mượt")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)

                Text(isDenied
                     ? "Chớp chưa được cấp quyền đọc Thư viện Ảnh. Bạn có thể bật trong Cài đặt hoặc chọn ảnh lẻ trực tiếp."
                     : "Xử lý hoàn toàn trên máy, không cần mạng.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, ChopTheme.Spacing.xxl)

            VStack(spacing: ChopTheme.Spacing.md) {
                Button(isDenied ? "Mở Cài đặt quyền Ảnh" : "Cho phép truy cập Ảnh") {
                    if isDenied {
                        openAppSettings()
                    } else {
                        Task {
                            let nextStatus = await BurstLibraryService.shared.requestReadWriteAuthorization()
                            await MainActor.run {
                                authStatus = nextStatus
                                refreshLibrary()
                            }
                        }
                    }
                }
                .buttonStyle(ChopPrimaryButtonStyle())

                Button("Chỉ chọn vài ảnh lẻ") {
                    showPhotoPicker = true
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minHeight: ChopTheme.Metrics.minTouchTarget)
            }
            .padding(.horizontal, ChopTheme.Spacing.xxl)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyBurstsView: some View {
        ScrollView {
            VStack(spacing: ChopTheme.Spacing.lg) {
                if let cp = resumableCheckpoint {
                    resumeExportBanner(cp)
                }
                if showLimitedBanner {
                    limitedAccessNoticeCard
                }

                Spacer(minLength: 60)

                Image(systemName: "square.stack.3d.forward.dottedline")
                    .font(.system(size: 40, weight: .regular))
                    .foregroundStyle(.secondary)

                VStack(spacing: ChopTheme.Spacing.sm) {
                    Text("Chưa có loạt chụp liên tục nào")
                        .font(.headline)
                        .multilineTextAlignment(.center)

                    Text("Trong Camera, kéo nút chụp sang trái để chụp liên tục, hoặc chọn nhiều ảnh rời bên dưới.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, ChopTheme.Spacing.xl)

                Button("Chọn ảnh từ Thư viện") {
                    showPhotoPicker = true
                }
                .buttonStyle(ChopPrimaryButtonStyle())
                .frame(maxWidth: 260)
            }
            .padding(.horizontal, ChopTheme.Spacing.lg)
            .padding(.top, ChopTheme.Spacing.md)
        }
        .refreshable {
            refreshLibrary()
        }
    }

    private var burstGridView: some View {
        ScrollView {
            VStack(spacing: ChopTheme.Spacing.md) {
                if let cp = resumableCheckpoint {
                    resumeExportBanner(cp)
                }

                if showLimitedBanner {
                    limitedAccessNoticeCard
                }

                LazyVGrid(columns: gridColumns, spacing: ChopTheme.Spacing.md) {
                    ForEach(burstGroups) { group in
                        BurstCardView(
                            group: group,
                            isDownloading: downloadingBurstID == group.id,
                            downloadProgress: downloadingBurstID == group.id ? downloadProgress : nil
                        ) {
                            handleBurstTap(group)
                        }
                    }
                }
            }
            .padding(.horizontal, ChopTheme.Spacing.lg)
            .padding(.top, ChopTheme.Spacing.sm)
            .padding(.bottom, ChopTheme.Spacing.xl)
        }
        .refreshable {
            refreshLibrary()
        }
    }

    private var loadingGridSkeleton: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: ChopTheme.Spacing.md) {
                ForEach(0..<6, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                        RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous)
                            .fill(ChopTheme.Colors.secondarySurface)
                            .aspectRatio(4.0 / 3.0, contentMode: .fit)
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(ChopTheme.Colors.secondarySurface)
                            .frame(width: 96, height: 12)
                    }
                }
            }
            .padding(.horizontal, ChopTheme.Spacing.lg)
            .padding(.top, ChopTheme.Spacing.sm)
        }
    }

    private var limitedAccessNoticeCard: some View {
        VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
            Text("Đang để quyền ảnh giới hạn — iOS có thể ẩn các ảnh phụ trong loạt chụp")
                .font(.footnote)
                .foregroundStyle(.secondary)

            HStack(spacing: ChopTheme.Spacing.sm) {
                Button("Mở Cài đặt") {
                    openAppSettings()
                }
                .buttonStyle(ChopSecondaryButtonStyle())

                Button("Chọn thêm") {
                    presentLimitedLibraryPicker()
                }
                .buttonStyle(ChopSecondaryButtonStyle())
            }
        }
        .padding(ChopTheme.Spacing.md)
        .background(ChopTheme.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous)
                .strokeBorder(ChopTheme.Colors.hairline, lineWidth: ChopTheme.Metrics.hairlineWidth)
        }
    }

    private func resumeExportBanner(_ cp: ExportCheckpoint) -> some View {
        VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
            Text("Có bản xuất đang dang dở từ lần trước")
                .font(.subheadline.weight(.semibold))
            Text("Đã lưu \(cp.completedSegmentNames.count) phân đoạn. Mở tiếp để nối phần còn lại.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack(spacing: ChopTheme.Spacing.sm) {
                Button("Tiếp tục xuất") {
                    showResumeExportSheet = true
                }
                .buttonStyle(ChopPrimaryButtonStyle())

                Button("Bỏ qua") {
                    CheckpointStore.removeJob(jobID: cp.jobID)
                    resumableCheckpoint = nil
                }
                .buttonStyle(ChopSecondaryButtonStyle())
            }
        }
        .padding(ChopTheme.Spacing.md)
        .background(ChopTheme.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous)
                .strokeBorder(ChopTheme.Colors.hairline, lineWidth: ChopTheme.Metrics.hairlineWidth)
        }
    }

    private var bottomPickerBar: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(ChopTheme.Colors.hairline)
                .frame(height: ChopTheme.Metrics.hairlineWidth)

            Button {
                showPhotoPicker = true
            } label: {
                Label("Chọn ảnh rời", systemImage: "photo.on.rectangle.angled")
            }
            .buttonStyle(ChopPrimaryButtonStyle())
            .padding(.horizontal, ChopTheme.Spacing.lg)
            .padding(.vertical, ChopTheme.Spacing.md)
            .background(ChopTheme.Colors.surface)
        }
    }

    private func toastBanner(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, ChopTheme.Spacing.lg)
            .padding(.vertical, ChopTheme.Spacing.md)
            .background(ChopTheme.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous)
                    .strokeBorder(ChopTheme.Colors.hairline, lineWidth: ChopTheme.Metrics.hairlineWidth)
            }
    }

    private func refreshLibrary() {
        let status = BurstLibraryService.shared.authorizationStatus()
        authStatus = status
        guard status == .authorized || status == .limited else {
            burstGroups = []
            return
        }

        isLoadingLibrary = true
        Task.detached(priority: .userInitiated) {
            let groups = BurstLibraryService.shared.fetchBurstGroups()
            await MainActor.run {
                burstGroups = groups
                isLoadingLibrary = false
            }
        }
    }

    private func handleBurstTap(_ group: BurstGroupSummary) {
        if downloadingBurstID == group.id {
            downloadTask?.cancel()
            downloadingBurstID = nil
            downloadProgress = nil
            return
        }

        downloadTask?.cancel()
        downloadingBurstID = group.id
        downloadProgress = nil

        downloadTask = Task.detached(priority: .userInitiated) {
            let rawItems = BurstLibraryService.shared.fetchAllFrames(inBurstIdentifier: group.id)
            if rawItems.count < 2 {
                await MainActor.run {
                    downloadingBurstID = nil
                    downloadProgress = nil
                    if group.isLimitedPartial {
                        detectedLimitedPartialBurst = true
                        showTemporaryBanner("Quyền Ảnh giới hạn đang ẩn các ảnh phụ trong loạt chụp này.")
                    } else {
                        showSinglePhotoAlert = true
                    }
                }
                return
            }

            do {
                try await BurstLibraryService.shared.ensureLocalAvailability(for: rawItems) { completed, total in
                    Task { @MainActor in
                        downloadProgress = (completed, total)
                    }
                }
                let sorted = await SubsecondTimestampSorter.sortItems(rawItems)
                await MainActor.run {
                    downloadingBurstID = nil
                    downloadProgress = nil
                    navigationPath.append(EditorRoute(items: sorted))
                }
            } catch BurstLibraryError.cancelled {
                await MainActor.run {
                    downloadingBurstID = nil
                    downloadProgress = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    downloadingBurstID = nil
                    downloadProgress = nil
                }
            } catch {
                await MainActor.run {
                    downloadingBurstID = nil
                    downloadProgress = nil
                    showTemporaryBanner(error.localizedDescription)
                }
            }
        }
    }

    private func handlePickerResult(_ result: Result<OrderedPhotoPickerResult, Error>) {
        switch result {
        case let .failure(error):
            showTemporaryBanner(error.localizedDescription)
        case let .success(picked):
            if picked.detectedLimitedPartialBurst {
                detectedLimitedPartialBurst = true
            }
            if picked.items.count < 2 {
                showSinglePhotoAlert = true
                return
            }
            Task.detached(priority: .userInitiated) {
                do {
                    try await BurstLibraryService.shared.ensureLocalAvailability(for: picked.items) { _, _ in }
                    let sorted = await SubsecondTimestampSorter.sortItems(picked.items)
                    await MainActor.run {
                        navigationPath.append(EditorRoute(items: sorted))
                    }
                } catch {
                    await MainActor.run {
                        showTemporaryBanner(error.localizedDescription)
                    }
                }
            }
        }
    }

    private func showTemporaryBanner(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            bannerMessage = text
        }
        Task {
            try? await Task.sleep(for: .seconds(4))
            await MainActor.run {
                if bannerMessage == text {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        bannerMessage = nil
                    }
                }
            }
        }
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func presentLimitedLibraryPicker() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rootVC = scene.windows.first?.rootViewController else {
            return
        }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: rootVC) { _ in
            DispatchQueue.main.async {
                refreshLibrary()
            }
        }
    }
}

private struct EditorRoute: Hashable {
    let id = UUID()
    let items: [FrameSourceItem]

    static func == (lhs: EditorRoute, rhs: EditorRoute) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

private struct BurstCardView: View {
    let group: BurstGroupSummary
    let isDownloading: Bool
    let downloadProgress: (completed: Int, total: Int)?
    let onTap: () -> Void

    @State private var thumbnail: UIImage?

    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "vi_VN")
        fmt.doesRelativeDateFormatting = true
        fmt.dateStyle = .short
        fmt.timeStyle = .short
        return fmt
    }()

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                ZStack(alignment: .bottomLeading) {
                    Group {
                        if let thumbnail {
                            Image(uiImage: thumbnail)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            Rectangle()
                                .fill(ChopTheme.Colors.secondarySurface)
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .aspectRatio(4.0 / 3.0, contentMode: .fit)
                    .clipped()

                    Text("\(group.assetCount) ảnh")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .padding(.horizontal, ChopTheme.Spacing.sm)
                        .padding(.vertical, 4)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .padding(ChopTheme.Spacing.sm)

                    if isDownloading {
                        ZStack {
                            Color.black.opacity(0.55)
                            VStack(spacing: ChopTheme.Spacing.xs) {
                                ProgressView()
                                    .tint(.white)
                                if let progress = downloadProgress {
                                    Text("Đang tải từ iCloud (\(progress.completed)/\(progress.total))...")
                                        .font(.caption2.weight(.medium).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .multilineTextAlignment(.center)
                                } else {
                                    Text("Đang chuẩn bị...")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.white)
                                }
                                Text("Chạm để hủy")
                                    .font(.caption2)
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                            .padding(ChopTheme.Spacing.sm)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous)
                        .strokeBorder(ChopTheme.Colors.hairline, lineWidth: ChopTheme.Metrics.hairlineWidth)
                }

                Text(formattedDate)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .task(id: group.coverAssetIdentifier) {
            thumbnail = await BurstLibraryService.shared.loadThumbnail(
                forAssetIdentifier: group.coverAssetIdentifier,
                burstIdentifier: group.id,
                targetSize: CGSize(width: 420, height: 315)
            )
        }
    }

    private var formattedDate: String {
        guard let date = group.creationDate else { return "Loạt chụp liên tục" }
        return Self.dateFormatter.string(from: date)
    }
}
