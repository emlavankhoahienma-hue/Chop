import SwiftUI
@preconcurrency import AVFoundation
import CoreMedia
import UniformTypeIdentifiers
import UIKit

struct VideoTimelineView: View {
    let initialClips: [VideoClipItem]
    let initialAudioTrack: AudioTrackConfiguration?

    @Environment(\.dismiss) private var dismiss

    @State private var reducer: VideoTimelineReducer
    @State private var player = AVPlayer()
    @State private var isPlaying = false
    @State private var currentTimeSeconds: Double = 0
    @State private var clipThumbnails: [UUID: [UIImage]] = [:]
    @State private var stagePosterImage: UIImage?
    @State private var isPlayerReadyForDisplay = false
    @State private var isRebuildingPlayer = false
    @State private var timeObserver: Any?

    @State private var showAddPhotosVideo = false
    @State private var showAddFilesVideo = false
    @State private var showAddVideoMenu = false
    @State private var showAudioSheet = false
    @State private var showReorderSheet = false
    @State private var showExportModal = false
    @State private var exportSingleClipOnly = false
    @State private var exportProgress: Double = 0
    @State private var isExporting = false
    @State private var exportError: String?
    @State private var exportedMetadata: ExportedVideoMetadata?
    @State private var exportedFileURL: URL?
    @State private var showShareSheet = false
    @State private var statusBanner: String?
    @State private var feedbackCount = 0

    init(initialClips: [VideoClipItem], initialAudioTrack: AudioTrackConfiguration? = nil) {
        self.initialClips = initialClips
        self.initialAudioTrack = initialAudioTrack
        _reducer = State(initialValue: VideoTimelineReducer(initialClips: initialClips, audioTrack: initialAudioTrack))
    }

    private var totalSeconds: Double {
        max(0.05, reducer.totalDuration.seconds)
    }

    private var selectedPlacement: ClipTimelinePlacement? {
        guard let id = reducer.selectedClipID else { return reducer.placements.first }
        return reducer.placements.first(where: { $0.clip.id == id }) ?? reducer.placements.first
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top Video Stage (CapCut proportions — video is the star)
            videoStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Precision Multi-Track Timeline Deck
            VStack(spacing: ChopTheme.Spacing.md) {
                playbackReadoutBar

                timelineTracksView

                contextualActionRail
            }
            .padding(.top, ChopTheme.Spacing.md)
            .padding(.bottom, ChopTheme.Spacing.md)
            .background(ChopTheme.Colors.surface)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(ChopTheme.Colors.hairline)
                    .frame(height: ChopTheme.Metrics.hairlineWidth)
            }
        }
        .background(ChopTheme.Colors.previewCanvas.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: ChopTheme.Spacing.md) {
                    Button {
                        performUndo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(reducer.canUndo ? ChopTheme.Colors.primaryInk : ChopTheme.Colors.secondaryInk.opacity(0.4))
                            .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: ChopTheme.Metrics.minTouchTarget)
                    }
                    .disabled(!reducer.canUndo)
                    .accessibilityLabel("Hoàn tác")

                    Button {
                        performRedo()
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(reducer.canRedo ? ChopTheme.Colors.primaryInk : ChopTheme.Colors.secondaryInk.opacity(0.4))
                            .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: ChopTheme.Metrics.minTouchTarget)
                    }
                    .disabled(!reducer.canRedo)
                    .accessibilityLabel("Làm lại")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Lưu") {
                    startTimelineExport(singleClip: false)
                }
                .buttonStyle(ChopAccentPillButtonStyle())
            }
        }
        .confirmationDialog("Thêm video", isPresented: $showAddVideoMenu, titleVisibility: .visible) {
            Button("Từ Ảnh") { showAddPhotosVideo = true }
            Button("Từ Tệp") { showAddFilesVideo = true }
            Button("Huỷ", role: .cancel) {}
        }
        .sheet(isPresented: $showAddPhotosVideo) {
            PhotosVideoPicker(allowsMultiple: true) { result in
                handleImportedVideos(result)
            }
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showAddFilesVideo) {
            MediaDocumentPicker(contentTypes: [.movie, .mpeg4Movie, .quickTimeMovie]) { result in
                switch result {
                case let .success(url):
                    handleImportedVideos(.success([url]))
                case let .failure(error):
                    showBanner(error.localizedDescription)
                }
            }
        }
        .sheet(isPresented: $showAudioSheet) {
            AudioSheet(
                audioTrack: Binding(
                    get: { reducer.audioTrack },
                    set: { newTrack in
                        reducer.setAudioTrack(newTrack)
                        rebuildPlayerComposition(seekTo: currentTimeSeconds)
                    }
                ),
                videoDurationSeconds: totalSeconds
            )
        }
        .sheet(isPresented: $showReorderSheet) {
            ClipReorderSheet(
                clips: reducer.clips,
                thumbnails: clipThumbnails
            ) { from, to in
                reducer.moveClips(fromOffsets: from, toOffset: to)
                rebuildPlayerComposition(seekTo: 0)
            }
        }
        .sheet(isPresented: $showExportModal, onDismiss: {
            if let url = exportedFileURL {
                try? FileManager.default.removeItem(at: url)
                exportedFileURL = nil
            }
        }) {
            timelineExportSheet
        }
        .sheet(isPresented: $showShareSheet) {
            if let url = exportedFileURL {
                ActivityShareSheet(items: [url])
            }
        }
        .onAppear {
            configureAudioSession()
            rebuildPlayerComposition(seekTo: 0)
            loadThumbnailsForAllClips()
        }
        .onDisappear {
            teardownPlayer()
        }
        .sensoryFeedback(.selection, trigger: feedbackCount)
    }

    private var stageAspectRatio: CGFloat {
        guard let first = reducer.clips.first else { return 3.0 / 4.0 }
        let sz = first.orientedDisplaySize
        return max(0.35, min(2.8, sz.width / max(1, sz.height)))
    }

    private var videoStage: some View {
        ZStack {
            ChopTheme.Colors.previewCanvas

            GeometryReader { geo in
                let availW = max(1, geo.size.width - ChopTheme.Spacing.md * 2)
                let availH = max(1, geo.size.height - ChopTheme.Spacing.sm * 2)
                let ratio = stageAspectRatio
                let fitW = min(availW, availH * ratio)
                let fitH = fitW / ratio

                ZStack {
                    if !isPlayerReadyForDisplay, let poster = stagePosterImage ?? activeClipPosterImage {
                        Image(uiImage: poster)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: fitW, height: fitH)
                            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
                    }

                    VideoPlayerSurface(
                        player: player,
                        cornerRadius: ChopTheme.Radius.sm,
                        onReadyForDisplayChange: { ready in
                            isPlayerReadyForDisplay = ready
                        }
                    )
                    .frame(width: fitW, height: fitH)
                }
                .position(x: geo.size.width * 0.5, y: geo.size.height * 0.5)
                .contentShape(Rectangle())
                .onTapGesture {
                    togglePlayback()
                }
            }

            if isRebuildingPlayer {
                ProgressView()
                    .tint(ChopTheme.Colors.primaryInk)
            }

            if let banner = statusBanner {
                VStack {
                    Text(banner)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                        .padding(.horizontal, ChopTheme.Spacing.md)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial)
                        .clipShape(Capsule())
                        .padding(.top, ChopTheme.Spacing.md)
                    Spacer()
                }
            }
        }
    }

    private var playbackReadoutBar: some View {
        HStack(spacing: ChopTheme.Spacing.md) {
            Button {
                togglePlayback()
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
                    .frame(width: 34, height: 34)
                    .background(ChopTheme.Colors.secondarySurface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: 36, alignment: .leading)

            Text("\(formatFrameTime(currentTimeSeconds)) / \(formatFrameTime(totalSeconds))")
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(ChopTheme.Colors.secondaryInk)

            Spacer()

            if let active = selectedPlacement {
                Text("Đoạn \(active.index + 1)/\(reducer.clips.count)")
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
            }
        }
        .padding(.horizontal, ChopTheme.Spacing.lg)
    }

    private var timelineTracksView: some View {
        VStack(spacing: ChopTheme.Spacing.sm) {
            // Direct frame-accurate scrubber across full timeline
            TimelineScrubStrip(
                progress: totalSeconds > 0 ? min(1, max(0, currentTimeSeconds / totalSeconds)) : 0,
                placements: reducer.placements,
                selectedClipID: reducer.selectedClipID,
                thumbnails: clipThumbnails,
                onSelectClip: { clipID in
                    reducer.selectClip(id: clipID)
                    feedbackCount += 1
                },
                onScrubFraction: { frac in
                    pausePlayback()
                    let t = frac * totalSeconds
                    seek(toSeconds: t)
                },
                onTrimSelected: { clipID, newStart, newEnd in
                    pausePlayback()
                    reducer.trimClip(id: clipID, newStart: newStart, newEnd: newEnd, recordUndo: true)
                    rebuildPlayerComposition(seekTo: min(currentTimeSeconds, reducer.totalDuration.seconds))
                },
                onTapAddVideo: {
                    showAddVideoMenu = true
                }
            )
            .padding(.horizontal, ChopTheme.Spacing.lg)

            // Audio Lane directly beneath video clips
            Button {
                pausePlayback()
                showAudioSheet = true
            } label: {
                HStack(spacing: ChopTheme.Spacing.sm) {
                    Image(systemName: "music.note")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(reducer.audioTrack != nil ? ChopTheme.Colors.accent : ChopTheme.Colors.secondaryInk)

                    if let audio = reducer.audioTrack {
                        Text(audio.displayName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ChopTheme.Colors.primaryInk)
                            .lineLimit(1)
                        Spacer()
                        Text("\(Int((audio.volume * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    } else {
                        Text("Thêm nhạc")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)
                        Spacer()
                    }
                }
                .padding(.horizontal, ChopTheme.Spacing.md)
                .frame(height: 34)
                .background(ChopTheme.Colors.secondarySurface)
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.xs, style: .continuous))
            }
            .buttonStyle(.plain)
            .padding(.horizontal, ChopTheme.Spacing.lg)
        }
    }

    private var contextualActionRail: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: ChopTheme.Spacing.sm) {
                timelineToolButton(icon: "scissors", label: "Chia") {
                    splitAtCurrentPlayhead()
                }

                timelineToolButton(
                    icon: "trash",
                    label: "Xoá",
                    disabled: reducer.clips.count <= 1
                ) {
                    deleteSelectedClip()
                }

                timelineToolButton(
                    icon: "arrow.left.arrow.right",
                    label: "Thứ tự",
                    disabled: reducer.clips.count <= 1
                ) {
                    pausePlayback()
                    showReorderSheet = true
                }

                timelineToolButton(icon: "plus.rectangle.on.rectangle", label: "Thêm video") {
                    pausePlayback()
                    showAddVideoMenu = true
                }

                timelineToolButton(icon: "music.note", label: "Âm thanh") {
                    pausePlayback()
                    showAudioSheet = true
                }

                if let selected = reducer.selectedClip, selected.hasAudio {
                    timelineToolButton(
                        icon: selected.isMuted ? "speaker.slash" : "speaker.wave.2",
                        label: selected.isMuted ? "Bật tiếng" : "Tắt tiếng"
                    ) {
                        reducer.toggleMute(id: selected.id)
                        rebuildPlayerComposition(seekTo: currentTimeSeconds)
                        feedbackCount += 1
                    }
                }

                timelineToolButton(icon: "square.and.arrow.up", label: "Xuất đoạn") {
                    startTimelineExport(singleClip: true)
                }
            }
            .padding(.horizontal, ChopTheme.Spacing.lg)
        }
    }

    private func timelineToolButton(
        icon: String,
        label: String,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(disabled ? ChopTheme.Colors.secondaryInk.opacity(0.35) : ChopTheme.Colors.primaryInk)
                Text(label)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(disabled ? ChopTheme.Colors.secondaryInk.opacity(0.35) : ChopTheme.Colors.secondaryInk)
                    .lineLimit(1)
            }
            .frame(minWidth: 62, minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var timelineExportSheet: some View {
        VStack(spacing: ChopTheme.Spacing.lg) {
            if isExporting {
                VStack(spacing: ChopTheme.Spacing.md) {
                    Text("\(Int((exportProgress * 100).rounded()))%")
                        .font(.system(size: 36, weight: .semibold).monospacedDigit())
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                    Text(exportSingleClipOnly ? "Đang xuất đoạn đã chọn..." : "Đang xuất video...")
                        .font(.subheadline)
                        .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(ChopTheme.Colors.secondarySurface)
                            Capsule()
                                .fill(ChopTheme.Colors.accent)
                                .frame(width: max(8, geo.size.width * CGFloat(exportProgress)))
                        }
                    }
                    .frame(height: 5)
                }
            } else if let error = exportError {
                VStack(spacing: ChopTheme.Spacing.md) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.title2)
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                        .frame(width: 52, height: 52)
                        .background(ChopTheme.Colors.secondarySurface)
                        .clipShape(Circle())
                    Text("Không xuất được video")
                        .font(.headline)
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(ChopTheme.Colors.secondaryInk)
                        .multilineTextAlignment(.center)
                    Button("Đóng") {
                        showExportModal = false
                    }
                    .buttonStyle(ChopSecondaryButtonStyle())
                }
            } else if let meta = exportedMetadata {
                VStack(spacing: ChopTheme.Spacing.md) {
                    Image(systemName: "checkmark")
                        .font(.title2.weight(.medium))
                        .foregroundStyle(ChopTheme.Colors.accentForeground)
                        .frame(width: 52, height: 52)
                        .background(ChopTheme.Colors.accent)
                        .clipShape(Circle())
                    Text("Đã lưu vào Ảnh")
                        .font(.headline)
                    Text(meta.formattedSummaryLine)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    Button("Xong") {
                        showExportModal = false
                    }
                    .buttonStyle(ChopPrimaryButtonStyle())
                    Button("Chia sẻ") {
                        showShareSheet = true
                    }
                    .buttonStyle(ChopSecondaryButtonStyle())
                }
            }
        }
        .padding(ChopTheme.Spacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ChopTheme.Colors.surface)
        .presentationDetents([.height(310)])
        .interactiveDismissDisabled(isExporting)
    }

    // MARK: - Actions

    private func splitAtCurrentPlayhead() {
        pausePlayback()
        let time = CMTime(seconds: currentTimeSeconds, preferredTimescale: VideoClipItem.timelineTimescale)
        if reducer.split(at: time) {
            feedbackCount += 1
            rebuildPlayerComposition(seekTo: currentTimeSeconds)
            loadThumbnailsForAllClips()
        } else {
            showBanner("Di chuyển kim đến giữa đoạn để chia")
        }
    }

    private func deleteSelectedClip() {
        guard let id = reducer.selectedClip?.id else { return }
        pausePlayback()
        if reducer.deleteClip(id: id) {
            feedbackCount += 1
            let nextTime = min(currentTimeSeconds, max(0, reducer.totalDuration.seconds - 0.05))
            rebuildPlayerComposition(seekTo: nextTime)
        }
    }

    private func performUndo() {
        pausePlayback()
        if reducer.undo() {
            feedbackCount += 1
            rebuildPlayerComposition(seekTo: min(currentTimeSeconds, reducer.totalDuration.seconds))
            loadThumbnailsForAllClips()
        }
    }

    private func performRedo() {
        pausePlayback()
        if reducer.redo() {
            feedbackCount += 1
            rebuildPlayerComposition(seekTo: min(currentTimeSeconds, reducer.totalDuration.seconds))
            loadThumbnailsForAllClips()
        }
    }

    private func handleImportedVideos(_ result: Result<[URL], Error>) {
        switch result {
        case let .failure(error):
            showBanner(error.localizedDescription)
        case let .success(urls):
            Task {
                var newClips: [VideoClipItem] = []
                for url in urls {
                    do {
                        let clip = try await VideoTimelineEngine.inspectClip(at: url)
                        newClips.append(clip)
                    } catch {
                        await MainActor.run { showBanner(error.localizedDescription) }
                    }
                }
                guard !newClips.isEmpty else { return }
                await MainActor.run {
                    reducer.appendClips(newClips)
                    rebuildPlayerComposition(seekTo: currentTimeSeconds)
                    loadThumbnailsForAllClips()
                }
            }
        }
    }

    private func startTimelineExport(singleClip: Bool) {
        pausePlayback()
        let clipsToExport: [VideoClipItem]
        let audioToApply: AudioTrackConfiguration?
        if singleClip, let selected = reducer.selectedClip {
            clipsToExport = [selected]
            audioToApply = nil
        } else {
            clipsToExport = reducer.clips
            audioToApply = reducer.audioTrack
        }

        exportSingleClipOnly = singleClip
        exportProgress = 0
        exportError = nil
        exportedMetadata = nil
        isExporting = true
        showExportModal = true

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("chop_cut_\(UUID().uuidString).mov")

        Task {
            do {
                let metadata = try await VideoTimelineEngine.exportTimeline(
                    clips: clipsToExport,
                    audioTrackConfig: audioToApply,
                    outputURL: outURL
                ) { prog in
                    Task { @MainActor in
                        exportProgress = prog
                    }
                }
                try? await PhotoLibrarySaver.saveVideoToLibrary(at: outURL, creationDate: nil)
                await MainActor.run {
                    exportedFileURL = outURL
                    exportedMetadata = metadata
                    isExporting = false
                }
            } catch {
                await MainActor.run {
                    exportError = error.localizedDescription
                    isExporting = false
                }
            }
        }
    }

    // MARK: - Live AVPlayer Composition

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
    }

    private var activeClipPosterImage: UIImage? {
        if let active = selectedPlacement, let first = clipThumbnails[active.clip.id]?.first {
            return first
        }
        if let firstClip = reducer.clips.first, let first = clipThumbnails[firstClip.id]?.first {
            return first
        }
        return nil
    }

    private func rebuildPlayerComposition(seekTo seconds: Double) {
        let clipsSnapshot = reducer.clips
        let audioSnapshot = reducer.audioTrack
        isRebuildingPlayer = true

        Task {
            do {
                let built = try await VideoTimelineEngine.buildComposition(
                    clips: clipsSnapshot,
                    audioTrackConfig: audioSnapshot
                )
                let clamped = max(0, min(seconds, built.totalDuration.seconds))
                let posterGen = AVAssetImageGenerator(asset: built.composition)
                posterGen.videoComposition = built.videoComposition
                posterGen.maximumSize = CGSize(width: 960, height: 960)
                posterGen.requestedTimeToleranceBefore = CMTime(value: 30, timescale: 600)
                posterGen.requestedTimeToleranceAfter = CMTime(value: 30, timescale: 600)
                let posterTime = CMTime(seconds: clamped, preferredTimescale: VideoClipItem.timelineTimescale)
                let posterUIImage: UIImage? = (try? await posterGen.image(at: posterTime).image).map { UIImage(cgImage: $0) }

                let item = AVPlayerItem(asset: built.composition)
                item.videoComposition = built.videoComposition
                item.audioMix = built.audioMix

                await MainActor.run {
                    if let posterUIImage {
                        stagePosterImage = posterUIImage
                    }
                    removeTimeObserver()
                    player.replaceCurrentItem(with: item)
                    installTimeObserver()
                    seek(toSeconds: clamped)
                    isRebuildingPlayer = false
                }
            } catch {
                await MainActor.run {
                    isRebuildingPlayer = false
                    showBanner(error.localizedDescription)
                }
            }
        }
    }

    private func installTimeObserver() {
        let interval = CMTime(value: 1, timescale: 30)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { time in
            MainActor.assumeIsolated {
                let secs = time.seconds.isFinite ? max(0, time.seconds) : 0
                currentTimeSeconds = secs
                if isPlaying && secs >= totalSeconds - 0.03 {
                    seek(toSeconds: 0)
                    player.play()
                }
            }
        }
    }

    private func removeTimeObserver() {
        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
    }

    private func teardownPlayer() {
        player.pause()
        removeTimeObserver()
        player.replaceCurrentItem(with: nil)
    }

    private func togglePlayback() {
        if isPlaying {
            pausePlayback()
        } else {
            if currentTimeSeconds >= totalSeconds - 0.05 {
                seek(toSeconds: 0)
            }
            player.play()
            isPlaying = true
        }
    }

    private func pausePlayback() {
        player.pause()
        isPlaying = false
    }

    private func seek(toSeconds seconds: Double) {
        let clamped = max(0, min(totalSeconds, seconds))
        currentTimeSeconds = clamped
        let cm = CMTime(seconds: clamped, preferredTimescale: VideoClipItem.timelineTimescale)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func loadThumbnailsForAllClips() {
        let missingClips = reducer.clips.filter { clipThumbnails[$0.id] == nil }
        guard !missingClips.isEmpty else { return }
        Task.detached(priority: .utility) {
            for clip in missingClips {
                let imgs = await VideoTimelineEngine.generateFilmstrip(for: clip, thumbnailCount: 5, targetHeight: 88)
                await MainActor.run {
                    clipThumbnails[clip.id] = imgs
                }
            }
        }
    }

    private func showBanner(_ text: String) {
        statusBanner = text
        Task {
            try? await Task.sleep(for: .seconds(3))
            if statusBanner == text { statusBanner = nil }
        }
    }

    private func formatFrameTime(_ seconds: Double) -> String {
        let s = max(0, seconds)
        let mins = Int(s) / 60
        let secs = Int(s) % 60
        let frames = Int(((s - floor(s)) * 60.0).rounded()) % 60
        return String(format: "%02d:%02d.%02d", mins, secs, frames)
    }
}

private struct VideoPlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    let cornerRadius: CGFloat
    let onReadyForDisplayChange: (Bool) -> Void

    func makeUIView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.onReadyChange = onReadyForDisplayChange
        view.configure(player: player, cornerRadius: cornerRadius)
        return view
    }

    func updateUIView(_ uiView: PlayerContainerView, context: Context) {
        uiView.onReadyChange = onReadyForDisplayChange
        uiView.configure(player: player, cornerRadius: cornerRadius)
    }

    final class PlayerContainerView: UIView {
        let playerLayer = AVPlayerLayer()
        var onReadyChange: ((Bool) -> Void)?
        private var readyObservation: NSKeyValueObservation?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            layer.masksToBounds = true
            layer.cornerCurve = .continuous
            playerLayer.videoGravity = .resizeAspect
            layer.addSublayer(playerLayer)
            readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                let ready = layer.isReadyForDisplay
                DispatchQueue.main.async {
                    self?.onReadyChange?(ready)
                }
            }
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        deinit {
            readyObservation?.invalidate()
        }

        func configure(player: AVPlayer, cornerRadius: CGFloat) {
            if playerLayer.player !== player {
                playerLayer.player = player
            }
            if layer.cornerRadius != cornerRadius {
                layer.cornerRadius = cornerRadius
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}

private struct TimelineScrubStrip: View {
    let progress: Double
    let placements: [ClipTimelinePlacement]
    let selectedClipID: UUID?
    let thumbnails: [UUID: [UIImage]]
    let onSelectClip: (UUID) -> Void
    let onScrubFraction: (Double) -> Void
    let onTrimSelected: (UUID, CMTime, CMTime) -> Void
    let onTapAddVideo: () -> Void

    private let trackHeight: CGFloat = 54

    var body: some View {
        VStack(spacing: ChopTheme.Spacing.sm) {
            GeometryReader { geo in
                let totalW = max(80, geo.size.width)
                let addBtnWidth: CGFloat = 38
                let clipsWidth = max(60, totalW - addBtnWidth - 8)
                let totalDur = max(0.05, placements.last?.endTime.seconds ?? 1.0)

                ZStack(alignment: .leading) {
                    HStack(spacing: 3) {
                        ForEach(placements, id: \.clip.id) { item in
                            let ratio = max(0.08, item.clip.trimmedDurationSeconds / totalDur)
                            let blockW = max(36, clipsWidth * CGFloat(ratio) - 3)
                            let isSelected = item.clip.id == (selectedClipID ?? placements.first?.clip.id)

                            ZStack(alignment: .bottomLeading) {
                                HStack(spacing: 0) {
                                    let imgs = thumbnails[item.clip.id] ?? []
                                    if imgs.isEmpty {
                                        Rectangle().fill(ChopTheme.Colors.secondarySurface)
                                    } else {
                                        ForEach(Array(imgs.enumerated()), id: \.offset) { _, img in
                                            Image(uiImage: img)
                                                .resizable()
                                                .aspectRatio(contentMode: .fill)
                                                .frame(maxWidth: .infinity, maxHeight: trackHeight)
                                                .clipped()
                                        }
                                    }
                                }
                                .frame(width: blockW, height: trackHeight)
                                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.xs, style: .continuous))

                                Text(String(format: "%.1fs", item.clip.trimmedDurationSeconds))
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 2)
                                    .background(Color.black.opacity(0.6))
                                    .clipShape(Capsule())
                                    .padding(4)
                            }
                            .overlay {
                                RoundedRectangle(cornerRadius: ChopTheme.Radius.xs, style: .continuous)
                                    .strokeBorder(isSelected ? ChopTheme.Colors.accent : Color.clear, lineWidth: 2)
                            }
                            .onTapGesture {
                                onSelectClip(item.clip.id)
                            }
                        }

                        Button(action: onTapAddVideo) {
                            Image(systemName: "plus")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(ChopTheme.Colors.primaryInk)
                                .frame(width: addBtnWidth, height: trackHeight)
                                .background(ChopTheme.Colors.secondarySurface)
                                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.xs, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 2)
                            .onChanged { value in
                                let frac = max(0, min(1, value.location.x / max(1, clipsWidth)))
                                onScrubFraction(Double(frac))
                            }
                    )

                    // Signature playhead needle
                    Capsule()
                        .fill(ChopTheme.Colors.accent)
                        .frame(width: 2.5, height: trackHeight + 8)
                        .offset(x: CGFloat(progress) * clipsWidth)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: trackHeight + 8)

            // Precision trim slider for the currently selected clip
            if let active = placements.first(where: { $0.clip.id == (selectedClipID ?? placements.first?.clip.id) })?.clip {
                SelectedClipTrimRow(clip: active) { newStart, newEnd in
                    onTrimSelected(active.id, newStart, newEnd)
                }
            }
        }
    }
}

private struct SelectedClipTrimRow: View {
    let clip: VideoClipItem
    let onCommit: (CMTime, CMTime) -> Void

    var body: some View {
        let total = max(0.05, clip.sourceDuration.seconds)
        let startSec = clip.trimStart.seconds
        let endSec = clip.trimEnd.seconds

        HStack(spacing: ChopTheme.Spacing.md) {
            Button {
                let nextStart = CMTime(seconds: max(0, startSec - 0.1), preferredTimescale: 600)
                onCommit(nextStart, clip.trimEnd)
            } label: {
                Image(systemName: "minus")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
                    .frame(width: 28, height: 28)
                    .background(ChopTheme.Colors.secondarySurface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(startSec <= 0.01)

            Text("Đầu \(String(format: "%.1fs", startSec))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(ChopTheme.Colors.secondaryInk)

            Button {
                let nextStart = CMTime(seconds: min(endSec - 0.1, startSec + 0.1), preferredTimescale: 600)
                onCommit(nextStart, clip.trimEnd)
            } label: {
                Image(systemName: "plus")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
                    .frame(width: 28, height: 28)
                    .background(ChopTheme.Colors.secondarySurface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(endSec - startSec <= 0.15)

            Spacer()

            Button {
                let nextEnd = CMTime(seconds: max(startSec + 0.1, endSec - 0.1), preferredTimescale: 600)
                onCommit(clip.trimStart, nextEnd)
            } label: {
                Image(systemName: "minus")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
                    .frame(width: 28, height: 28)
                    .background(ChopTheme.Colors.secondarySurface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(endSec - startSec <= 0.15)

            Text("Cuối \(String(format: "%.1fs", endSec))")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(ChopTheme.Colors.secondaryInk)

            Button {
                let nextEnd = CMTime(seconds: min(total, endSec + 0.1), preferredTimescale: 600)
                onCommit(clip.trimStart, nextEnd)
            } label: {
                Image(systemName: "plus")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
                    .frame(width: 28, height: 28)
                    .background(ChopTheme.Colors.secondarySurface)
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(endSec >= total - 0.01)
        }
    }
}

private struct ClipReorderSheet: View {
    let clips: [VideoClipItem]
    let thumbnails: [UUID: [UIImage]]
    let onMove: (IndexSet, Int) -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(Array(clips.enumerated()), id: \.element.id) { idx, clip in
                    HStack(spacing: ChopTheme.Spacing.md) {
                        Group {
                            if let thumb = thumbnails[clip.id]?.first {
                                Image(uiImage: thumb)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            } else {
                                Rectangle().fill(ChopTheme.Colors.secondarySurface)
                            }
                        }
                        .frame(width: 52, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Đoạn \(idx + 1)")
                                .font(.subheadline.weight(.semibold))
                            Text(String(format: "%.1fs · %d×%d", clip.trimmedDurationSeconds, Int(clip.orientedDisplaySize.width), Int(clip.orientedDisplaySize.height)))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(ChopTheme.Colors.secondaryInk)
                        }
                    }
                }
                .onMove(perform: onMove)
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Đổi thứ tự")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xong") { dismiss() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
