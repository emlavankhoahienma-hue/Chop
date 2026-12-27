import SwiftUI
import Photos
import PhotosUI
import UniformTypeIdentifiers
import UIKit

struct LibraryDemoBurst: Identifiable {
    let id: String
    let imageURL: URL
    let count: Int
    let sectionTitle: String
}

struct LibraryView: View {
    @Binding var appearanceRaw: String
    @Binding var defaultQualityRaw: String
    @Binding var preserveOriginalDate: Bool
    var demoBursts: [LibraryDemoBurst]? = nil

    @State private var authStatus: PHAuthorizationStatus = BurstLibraryService.shared.authorizationStatus()
    @State private var burstGroups: [BurstGroupSummary] = []
    @State private var isLoadingLibrary = false
    @State private var downloadingBurstID: String?
    @State private var downloadProgress: (completed: Int, total: Int)?
    @State private var downloadTask: Task<Void, Never>?

    @State private var navigationPath = NavigationPath()
    @State private var showPhotoPicker = false
    @State private var showVideoCutMenu = false
    @State private var showPhotosVideoPicker = false
    @State private var showFilesVideoPicker = false
    @State private var showSettings = false
    @State private var showSinglePhotoAlert = false
    @State private var bannerMessage: String?
    @State private var detectedLimitedPartialBurst = false
    @State private var resumableCheckpoint: ExportCheckpoint?
    @State private var showResumeExportSheet = false

    // Apple Photos dense 3-column edge-to-edge grid
    private let gridColumns = [
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2),
        GridItem(.flexible(), spacing: 2)
    ]

    private var defaultQuality: ExportQuality {
        ExportQuality(rawValue: defaultQualityRaw) ?? .high
    }

    private var showLimitedBanner: Bool {
        demoBursts == nil && (authStatus == .limited || detectedLimitedPartialBurst || burstGroups.contains(where: \.isLimitedPartial))
    }

    private var groupedRealBursts: [(title: String, items: [BurstGroupSummary])] {
        let cal = Calendar.current
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "vi_VN")
        fmt.dateFormat = "'Tháng' M, yyyy"

        var buckets: [(title: String, items: [BurstGroupSummary])] = []
        for group in burstGroups {
            let title: String
            if let d = group.creationDate {
                if cal.isDateInToday(d) {
                    title = "Hôm nay"
                } else if cal.isDateInYesterday(d) {
                    title = "Hôm qua"
                } else {
                    title = fmt.string(from: d)
                }
            } else {
                title = "Gần đây"
            }

            if let idx = buckets.firstIndex(where: { $0.title == title }) {
                buckets[idx].items.append(group)
            } else {
                buckets.append((title, [group]))
            }
        }
        return buckets
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ZStack(alignment: .bottom) {
                ChopTheme.Colors.background
                    .ignoresSafeArea()

                mainContent

                if let message = bannerMessage {
                    Text(message)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, ChopTheme.Spacing.lg)
                        .padding(.vertical, ChopTheme.Spacing.md)
                        .background(ChopTheme.Colors.surface)
                        .clipShape(Capsule())
                        .padding(.horizontal, ChopTheme.Spacing.lg)
                        .padding(.bottom, 84)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationTitle("Chớp")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showVideoCutMenu = true
                    } label: {
                        Image(systemName: "scissors")
                            .font(.body.weight(.medium))
                            .foregroundStyle(ChopTheme.Colors.primaryInk)
                            .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: ChopTheme.Metrics.minTouchTarget)
                    }
                    .accessibilityLabel("Cắt ghép video")

                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                            .font(.body.weight(.medium))
                            .foregroundStyle(ChopTheme.Colors.primaryInk)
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
            .navigationDestination(for: VideoTimelineRoute.self) { route in
                VideoTimelineView(initialClips: route.clips)
            }
            .safeAreaInset(edge: .bottom) {
                if demoBursts != nil || authStatus == .authorized || authStatus == .limited {
                    floatingChoosePhotosBar
                }
            }
            .confirmationDialog("Cắt ghép video", isPresented: $showVideoCutMenu, titleVisibility: .visible) {
                Button("Chọn video từ Ảnh") { showPhotosVideoPicker = true }
                Button("Chọn video từ Tệp") { showFilesVideoPicker = true }
                Button("Huỷ", role: .cancel) {}
            }
            .sheet(isPresented: $showPhotoPicker) {
                OrderedPhotoPicker(
                    onComplete: { result in handlePickerResult(result) },
                    onCancel: {}
                )
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showPhotosVideoPicker) {
                PhotosVideoPicker(allowsMultiple: true) { result in
                    openSelectedVideosInTimeline(result)
                }
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showFilesVideoPicker) {
                MediaDocumentPicker(contentTypes: [.movie, .mpeg4Movie, .quickTimeMovie]) { result in
                    switch result {
                    case let .success(url):
                        openSelectedVideosInTimeline(.success([url]))
                    case let .failure(error):
                        showTemporaryBanner(error.localizedDescription)
                    }
                }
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
                        onAdjustAnother: { showResumeExportSheet = false },
                        onFallbackStandardQuality: {}
                    )
                }
            }
            .alert("Cần ít nhất 2 ảnh", isPresented: $showSinglePhotoAlert) {
                Button("Chọn lại") { showPhotoPicker = true }
                Button("Đóng", role: .cancel) {}
            }
            .onAppear {
                if demoBursts == nil {
                    refreshLibrary()
                    resumableCheckpoint = CheckpointStore.loadLatestCheckpoint()
                }
            }
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        if let demos = demoBursts {
            demoGridView(demos)
        } else {
            switch authStatus {
            case .notDetermined:
                permissionView(isDenied: false)
            case .denied, .restricted:
                permissionView(isDenied: true)
            case .authorized, .limited:
                if isLoadingLibrary && burstGroups.isEmpty {
                    loadingSkeletonGrid
                } else if burstGroups.isEmpty {
                    emptyBurstsView
                } else {
                    burstPhotoGridView
                }
            @unknown default:
                permissionView(isDenied: false)
            }
        }
    }

    private func permissionView(isDenied: Bool) -> some View {
        VStack(spacing: ChopTheme.Spacing.xl) {
            Spacer()

            Image("AppLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.lg, style: .continuous))

            VStack(spacing: ChopTheme.Spacing.xs) {
                Text("Thư viện Ảnh")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
                Text(isDenied ? "Bật quyền Ảnh trong Cài đặt" : "Cho phép để hiện loạt chụp liên tục")
                    .font(.subheadline)
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, ChopTheme.Spacing.xxl)

            VStack(spacing: ChopTheme.Spacing.md) {
                Button(isDenied ? "Mở Cài đặt" : "Cho phép") {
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

                Button("Chọn ảnh") {
                    showPhotoPicker = true
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ChopTheme.Colors.secondaryInk)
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
                        .padding(.horizontal, ChopTheme.Spacing.lg)
                }
                if showLimitedBanner {
                    limitedAccessNoticeBar
                        .padding(.horizontal, ChopTheme.Spacing.lg)
                }

                Spacer(minLength: 90)

                Image(systemName: "photo.stack")
                    .font(.system(size: 36, weight: .regular))
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)

                Text("Chưa có loạt chụp liên tục")
                    .font(.headline)
                    .foregroundStyle(ChopTheme.Colors.primaryInk)

                Text("Bấm Chọn ảnh bên dưới để ghép từ ảnh có sẵn.")
                    .font(.subheadline)
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, ChopTheme.Spacing.xxl)
            }
            .padding(.top, ChopTheme.Spacing.md)
        }
        .refreshable { refreshLibrary() }
    }

    private var burstPhotoGridView: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: ChopTheme.Spacing.lg) {
                if let cp = resumableCheckpoint {
                    resumeExportBanner(cp)
                        .padding(.horizontal, ChopTheme.Spacing.lg)
                }
                if showLimitedBanner {
                    limitedAccessNoticeBar
                        .padding(.horizontal, ChopTheme.Spacing.lg)
                }

                ForEach(groupedRealBursts, id: \.title) { section in
                    VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                        Text(section.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ChopTheme.Colors.primaryInk)
                            .padding(.horizontal, ChopTheme.Spacing.lg)

                        LazyVGrid(columns: gridColumns, spacing: 2) {
                            ForEach(section.items) { group in
                                BurstTileView(
                                    group: group,
                                    isDownloading: downloadingBurstID == group.id,
                                    downloadProgress: downloadingBurstID == group.id ? downloadProgress : nil
                                ) {
                                    handleBurstTap(group)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, ChopTheme.Spacing.xs)
            .padding(.bottom, ChopTheme.Spacing.xl)
        }
        .refreshable { refreshLibrary() }
    }

    private func demoGridView(_ demos: [LibraryDemoBurst]) -> some View {
        let sections = Dictionary(grouping: demos, by: \.sectionTitle)
        let orderedKeys = Array(NSOrderedSet(array: demos.map(\.sectionTitle))) as? [String] ?? []

        return ScrollView {
            LazyVStack(alignment: .leading, spacing: ChopTheme.Spacing.lg) {
                ForEach(orderedKeys, id: \.self) { key in
                    VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                        Text(key)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ChopTheme.Colors.primaryInk)
                            .padding(.horizontal, ChopTheme.Spacing.lg)

                        LazyVGrid(columns: gridColumns, spacing: 2) {
                            ForEach(sections[key] ?? []) { item in
                                ZStack(alignment: .bottomTrailing) {
                                    if let img = UIImage(contentsOfFile: item.imageURL.path) {
                                        Image(uiImage: img)
                                            .resizable()
                                            .aspectRatio(contentMode: .fill)
                                            .frame(minWidth: 0, maxWidth: .infinity)
                                            .aspectRatio(1, contentMode: .fit)
                                            .clipped()
                                    } else {
                                        Rectangle()
                                            .fill(ChopTheme.Colors.secondarySurface)
                                            .aspectRatio(1, contentMode: .fit)
                                    }

                                    Text("\(item.count)")
                                        .font(.caption2.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(Color.black.opacity(0.62))
                                        .clipShape(Capsule())
                                        .padding(6)
                                }
                            }
                        }
                    }
                }
            }
            .padding(.top, ChopTheme.Spacing.xs)
            .padding(.bottom, ChopTheme.Spacing.xl)
        }
    }

    private var loadingSkeletonGrid: some View {
        ScrollView {
            LazyVGrid(columns: gridColumns, spacing: 2) {
                ForEach(0..<12, id: \.self) { _ in
                    Rectangle()
                        .fill(ChopTheme.Colors.secondarySurface)
                        .aspectRatio(1, contentMode: .fit)
                }
            }
        }
    }

    private var limitedAccessNoticeBar: some View {
        HStack(spacing: ChopTheme.Spacing.md) {
            Text("Quyền Ảnh đang giới hạn")
                .font(.footnote)
                .foregroundStyle(ChopTheme.Colors.secondaryInk)
            Spacer()
            Button("Chọn thêm") {
                presentLimitedLibraryPicker()
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(ChopTheme.Colors.primaryInk)
            Button("Cài đặt") {
                openAppSettings()
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(ChopTheme.Colors.accent)
        }
        .padding(.horizontal, ChopTheme.Spacing.md)
        .padding(.vertical, ChopTheme.Spacing.sm + 2)
        .background(ChopTheme.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
    }

    private func resumeExportBanner(_ cp: ExportCheckpoint) -> some View {
        HStack(spacing: ChopTheme.Spacing.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Bản xuất chưa xong")
                    .font(.subheadline.weight(.semibold))
                Text("Đã xong \(cp.completedSegmentNames.count) phần")
                    .font(.caption)
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
            }
            Spacer()
            Button("Bỏ") {
                CheckpointStore.removeJob(jobID: cp.jobID)
                resumableCheckpoint = nil
            }
            .font(.subheadline)
            .foregroundStyle(ChopTheme.Colors.secondaryInk)
            Button("Tiếp tục") {
                showResumeExportSheet = true
            }
            .buttonStyle(ChopAccentPillButtonStyle())
        }
        .padding(ChopTheme.Spacing.md)
        .background(ChopTheme.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
    }

    private var floatingChoosePhotosBar: some View {
        HStack {
            Spacer()
            Button {
                showPhotoPicker = true
            } label: {
                Label("Chọn ảnh", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChopTheme.Colors.accentForeground)
                    .padding(.horizontal, ChopTheme.Spacing.xl)
                    .frame(height: 48)
                    .background(ChopTheme.Colors.accent)
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
            Spacer()
        }
        .padding(.vertical, ChopTheme.Spacing.md)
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
                        showTemporaryBanner("Quyền Ảnh giới hạn đang ẩn ảnh trong loạt này")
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

    private func openSelectedVideosInTimeline(_ result: Result<[URL], Error>) {
        switch result {
        case let .failure(error):
            showTemporaryBanner(error.localizedDescription)
        case let .success(urls):
            Task {
                var clips: [VideoClipItem] = []
                for url in urls {
                    do {
                        let clip = try await VideoTimelineEngine.inspectClip(at: url)
                        clips.append(clip)
                    } catch {
                        await MainActor.run { showTemporaryBanner(error.localizedDescription) }
                    }
                }
                guard !clips.isEmpty else { return }
                await MainActor.run {
                    navigationPath.append(VideoTimelineRoute(clips: clips))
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
            DispatchQueue.main.async { refreshLibrary() }
        }
    }
}

private struct EditorRoute: Hashable {
    let id = UUID()
    let items: [FrameSourceItem]

    static func == (lhs: EditorRoute, rhs: EditorRoute) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

private struct VideoTimelineRoute: Hashable {
    let id = UUID()
    let clips: [VideoClipItem]

    static func == (lhs: VideoTimelineRoute, rhs: VideoTimelineRoute) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

private struct BurstTileView: View {
    let group: BurstGroupSummary
    let isDownloading: Bool
    let downloadProgress: (completed: Int, total: Int)?
    let onTap: () -> Void

    @State private var thumbnail: UIImage?

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .bottomTrailing) {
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
                .aspectRatio(1, contentMode: .fit)
                .clipped()

                Text("\(group.assetCount)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.62))
                    .clipShape(Capsule())
                    .padding(6)

                if isDownloading {
                    ZStack {
                        Color.black.opacity(0.58)
                        VStack(spacing: 4) {
                            ProgressView()
                                .tint(.white)
                            if let progress = downloadProgress {
                                Text("\(progress.completed)/\(progress.total)")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .task(id: group.coverAssetIdentifier) {
            thumbnail = await BurstLibraryService.shared.loadThumbnail(
                forAssetIdentifier: group.coverAssetIdentifier,
                burstIdentifier: group.id,
                targetSize: CGSize(width: 300, height: 300)
            )
        }
    }
}
