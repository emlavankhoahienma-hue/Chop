import SwiftUI
import UniformTypeIdentifiers
import AVFoundation

struct AudioSheet: View {
    @Binding var audioTrack: AudioTrackConfiguration?
    let videoDurationSeconds: Double

    @Environment(\.dismiss) private var dismiss

    @State private var showFilePicker = false
    @State private var showPhotoVideoPicker = false
    @State private var isImporting = false
    @State private var errorMessage: String?
    @State private var isPreviewingAudio = false
    @State private var shareAudioURL: URL?
    @State private var previewPlayer = SyncedAudioPreviewPlayer()
    @State private var previewTimerTask: Task<Void, Never>?
    @State private var previewElapsed: Double = 0

    private let fadeChoices: [Double] = [0, 0.5, 1.0, 2.0]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ChopTheme.Spacing.lg) {
                    if let error = errorMessage {
                        HStack(alignment: .top, spacing: ChopTheme.Spacing.sm) {
                            Image(systemName: "lock.slash")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(ChopTheme.Colors.accent)
                                .padding(.top, 2)
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(ChopTheme.Colors.primaryInk)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .padding(ChopTheme.Spacing.md)
                        .background(ChopTheme.Colors.secondarySurface)
                        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
                    }

                    if isImporting {
                        HStack(spacing: ChopTheme.Spacing.md) {
                            ProgressView()
                                .tint(ChopTheme.Colors.primaryInk)
                            Text("Đang tách âm thanh...")
                                .font(.subheadline)
                                .foregroundStyle(ChopTheme.Colors.secondaryInk)
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, ChopTheme.Spacing.xl)
                    } else if let track = audioTrack {
                        loadedTrackEditor(track)
                    } else {
                        sourcePickerSection
                    }
                }
                .padding(.horizontal, ChopTheme.Spacing.lg)
                .padding(.top, ChopTheme.Spacing.md)
                .padding(.bottom, ChopTheme.Spacing.xxl)
            }
            .background(ChopTheme.Colors.background.ignoresSafeArea())
            .navigationTitle("Âm thanh")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if audioTrack != nil {
                        Button("Xoá") {
                            stopPreview()
                            audioTrack = nil
                            errorMessage = nil
                        }
                        .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xong") {
                        stopPreview()
                        dismiss()
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
                }
            }
        }
        .tint(ChopTheme.Colors.primaryInk)
        .sheet(isPresented: $showFilePicker) {
            MediaDocumentPicker(contentTypes: [.audio, .movie, .mpeg4Movie, .quickTimeMovie]) { result in
                handlePickedFile(result)
            }
        }
        .sheet(isPresented: $showPhotoVideoPicker) {
            PhotosVideoPicker(allowsMultiple: false) { result in
                switch result {
                case let .success(urls):
                    if let url = urls.first {
                        importMedia(url: url, fromPhotosVideo: true)
                    }
                case let .failure(error):
                    errorMessage = error.localizedDescription
                }
            }
            .ignoresSafeArea()
        }
        .sheet(item: Binding(
            get: { shareAudioURL.map { ShareURLBox(url: $0) } },
            set: { if $0 == nil { shareAudioURL = nil } }
        )) { box in
            ActivityShareSheet(items: [box.url])
        }
        .onDisappear {
            stopPreview()
        }
    }

    private var sourcePickerSection: some View {
        VStack(spacing: 0) {
            sourceRow(icon: "folder", title: "Chọn từ Tệp") {
                errorMessage = nil
                showFilePicker = true
            }
            hairlineDivider
            sourceRow(icon: "film", title: "Tách từ video trong Ảnh") {
                errorMessage = nil
                showPhotoVideoPicker = true
            }
            hairlineDivider
            sourceRow(icon: "doc.badge.plus", title: "Tách từ video trong Tệp") {
                errorMessage = nil
                showFilePicker = true
            }
        }
        .background(ChopTheme.Colors.surface)
        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
    }

    private func sourceRow(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: ChopTheme.Spacing.md) {
                Image(systemName: icon)
                    .font(.body.weight(.medium))
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
                    .frame(width: 24)
                Text(title)
                    .font(.body)
                    .foregroundStyle(ChopTheme.Colors.primaryInk)
                    .multilineTextAlignment(.leading)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
            }
            .padding(.horizontal, ChopTheme.Spacing.lg)
            .frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func loadedTrackEditor(_ track: AudioTrackConfiguration) -> some View {
        VStack(alignment: .leading, spacing: ChopTheme.Spacing.lg) {
            // Track identity + Audition toggle
            HStack(spacing: ChopTheme.Spacing.md) {
                Button {
                    toggleAudition(for: track)
                } label: {
                    Image(systemName: isPreviewingAudio ? "pause.fill" : "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChopTheme.Colors.accentForeground)
                        .frame(width: 40, height: 40)
                        .background(ChopTheme.Colors.accent)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: ChopTheme.Metrics.minTouchTarget)

                VStack(alignment: .leading, spacing: 2) {
                    Text(track.displayName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                        .lineLimit(1)
                    Text("\(formatSec(track.trimStartSeconds)) – \(formatSec(track.trimEndSeconds)) · Gốc \(formatSec(track.sourceDurationSeconds))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(ChopTheme.Colors.secondaryInk)
                }

                Spacer()

                Button("Đổi") {
                    stopPreview()
                    showFilePicker = true
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(ChopTheme.Colors.primaryInk)
                .frame(minHeight: ChopTheme.Metrics.minTouchTarget)
            }

            // Real Waveform Trimmer
            WaveformTrimView(
                samples: track.waveformSamples,
                duration: track.sourceDurationSeconds,
                trimStart: Binding(
                    get: { audioTrack?.trimStartSeconds ?? 0 },
                    set: { val in
                        audioTrack?.trimStartSeconds = val
                        refreshPreviewIfPlaying()
                    }
                ),
                trimEnd: Binding(
                    get: { audioTrack?.trimEndSeconds ?? track.sourceDurationSeconds },
                    set: { val in
                        audioTrack?.trimEndSeconds = val
                        refreshPreviewIfPlaying()
                    }
                )
            )

            // Controls group
            VStack(spacing: 0) {
                // Volume
                VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                    HStack {
                        Text("Âm lượng")
                            .font(.subheadline)
                            .foregroundStyle(ChopTheme.Colors.primaryInk)
                        Spacer()
                        Text("\(Int((track.volume * 100).rounded()))%")
                            .font(.subheadline.weight(.medium).monospacedDigit())
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(audioTrack?.volume ?? 0.85) },
                            set: { val in
                                audioTrack?.volume = Float(val)
                                refreshPreviewIfPlaying()
                            }
                        ),
                        in: 0...1
                    )
                    .tint(ChopTheme.Colors.accent)
                }
                .padding(ChopTheme.Spacing.md)

                hairlineDivider

                // Fade In
                fadeRow(
                    title: "Nhỏ dần đầu",
                    selection: Binding(
                        get: { audioTrack?.fadeInSeconds ?? 0 },
                        set: { val in
                            audioTrack?.fadeInSeconds = val
                            refreshPreviewIfPlaying()
                        }
                    )
                )

                hairlineDivider

                // Fade Out
                fadeRow(
                    title: "Nhỏ dần cuối",
                    selection: Binding(
                        get: { audioTrack?.fadeOutSeconds ?? 0 },
                        set: { val in
                            audioTrack?.fadeOutSeconds = val
                            refreshPreviewIfPlaying()
                        }
                    )
                )

                hairlineDivider

                // Length behavior
                HStack {
                    Text("Khớp video")
                        .font(.subheadline)
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                    Spacer()
                    HStack(spacing: 4) {
                        ForEach(AudioLengthBehavior.allCases) { mode in
                            let active = track.lengthBehavior == mode
                            Button {
                                audioTrack?.lengthBehavior = mode
                                refreshPreviewIfPlaying()
                            } label: {
                                Text(mode.label)
                                    .font(.caption.weight(active ? .semibold : .regular))
                                    .foregroundStyle(active ? ChopTheme.Colors.accentForeground : ChopTheme.Colors.primaryInk)
                                    .padding(.horizontal, 12)
                                    .frame(minHeight: 32)
                                    .background(active ? ChopTheme.Colors.accent : ChopTheme.Colors.secondarySurface)
                                    .clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(ChopTheme.Spacing.md)
            }
            .background(ChopTheme.Colors.surface)
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))

            if track.extractedFromVideo {
                Button {
                    if let url = try? AudioTrackEngine.prepareShareableAudioCopy(for: track) {
                        shareAudioURL = url
                    }
                } label: {
                    Label("Lưu âm thanh", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(ChopSecondaryButtonStyle())
            }
        }
    }

    private func fadeRow(title: String, selection: Binding<Double>) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(ChopTheme.Colors.primaryInk)
            Spacer()
            HStack(spacing: 4) {
                ForEach(fadeChoices, id: \.self) { sec in
                    let active = abs(selection.wrappedValue - sec) < 0.05
                    Button {
                        selection.wrappedValue = sec
                    } label: {
                        Text(sec == 0 ? "Tắt" : (sec == 0.5 ? "0.5s" : "\(Int(sec))s"))
                            .font(.caption.weight(active ? .semibold : .regular).monospacedDigit())
                            .foregroundStyle(active ? ChopTheme.Colors.accentForeground : ChopTheme.Colors.primaryInk)
                            .padding(.horizontal, 10)
                            .frame(minHeight: 30)
                            .background(active ? ChopTheme.Colors.accent : ChopTheme.Colors.secondarySurface)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(ChopTheme.Spacing.md)
    }

    private var hairlineDivider: some View {
        Rectangle()
            .fill(ChopTheme.Colors.hairline)
            .frame(height: ChopTheme.Metrics.hairlineWidth)
            .padding(.leading, ChopTheme.Spacing.md)
    }

    private func handlePickedFile(_ result: Result<URL, Error>) {
        switch result {
        case let .success(url):
            importMedia(url: url, fromPhotosVideo: false)
        case let .failure(error):
            errorMessage = error.localizedDescription
        }
    }

    private func importMedia(url: URL, fromPhotosVideo: Bool) {
        isImporting = true
        errorMessage = nil
        stopPreview()

        Task {
            do {
                let imported: AudioTrackConfiguration
                if fromPhotosVideo {
                    imported = try await AudioTrackEngine.extractAudioFromVideo(videoURL: url)
                } else {
                    imported = try await AudioTrackEngine.importAudio(from: url)
                }
                await MainActor.run {
                    audioTrack = imported
                    isImporting = false
                }
            } catch {
                await MainActor.run {
                    errorMessage = error.localizedDescription
                    isImporting = false
                }
            }
        }
    }

    private func toggleAudition(for track: AudioTrackConfiguration) {
        if isPreviewingAudio {
            stopPreview()
            return
        }
        isPreviewingAudio = true
        previewElapsed = 0
        let targetDur = max(1.0, videoDurationSeconds)
        previewPlayer.update(configuration: track, videoDurationSeconds: targetDur)

        previewTimerTask?.cancel()
        previewTimerTask = Task {
            let start = ContinuousClock.now
            while !Task.isCancelled {
                let d = start.duration(to: ContinuousClock.now)
                let secs = Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
                let looped = secs.truncatingRemainder(dividingBy: targetDur)
                await MainActor.run {
                    previewElapsed = looped
                    previewPlayer.sync(videoTimeSeconds: looped, isPlaying: true)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func refreshPreviewIfPlaying() {
        guard isPreviewingAudio, let track = audioTrack else { return }
        previewPlayer.update(configuration: track, videoDurationSeconds: max(1.0, videoDurationSeconds))
    }

    private func stopPreview() {
        previewTimerTask?.cancel()
        previewTimerTask = nil
        previewPlayer.stopAndClear()
        isPreviewingAudio = false
    }

    private func formatSec(_ seconds: Double) -> String {
        let s = max(0, seconds)
        let m = Int(s) / 60
        let rem = s - Double(m * 60)
        return String(format: "%d:%04.1f", m, rem)
    }
}

private struct ShareURLBox: Identifiable {
    let id = UUID()
    let url: URL
}

struct WaveformTrimView: View {
    let samples: [Float]
    let duration: Double
    @Binding var trimStart: Double
    @Binding var trimEnd: Double

    private let barHeight: CGFloat = 58
    private let handleWidth: CGFloat = 14

    var body: some View {
        GeometryReader { geo in
            let totalWidth = max(handleWidth * 3, geo.size.width)
            let innerWidth = totalWidth - handleWidth * 2
            let safeDur = max(0.2, duration)
            let startFrac = CGFloat(max(0, min(1, trimStart / safeDur)))
            let endFrac = CGFloat(max(0, min(1, trimEnd / safeDur)))

            let leftX = startFrac * innerWidth
            let rightX = handleWidth + endFrac * innerWidth

            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous)
                    .fill(ChopTheme.Colors.surface)

                HStack(alignment: .center, spacing: 2) {
                    let bars = samples.isEmpty ? Array(repeating: Float(0.35), count: 48) : samples
                    ForEach(Array(bars.enumerated()), id: \.offset) { idx, level in
                        let frac = CGFloat(idx) / CGFloat(max(1, bars.count - 1))
                        let inRange = frac >= startFrac && frac <= endFrac
                        Capsule()
                            .fill(inRange ? ChopTheme.Colors.accent : ChopTheme.Colors.secondaryInk.opacity(0.28))
                            .frame(maxWidth: .infinity)
                            .frame(height: max(6, CGFloat(level) * (barHeight - 16)))
                    }
                }
                .padding(.horizontal, handleWidth + 4)

                // Trim rail & handles
                VStack {
                    Rectangle()
                        .fill(ChopTheme.Colors.accent)
                        .frame(height: 2)
                    Spacer()
                    Rectangle()
                        .fill(ChopTheme.Colors.accent)
                        .frame(height: 2)
                }
                .frame(width: max(0, (rightX + handleWidth) - leftX), height: barHeight)
                .offset(x: leftX)
                .allowsHitTesting(false)

                handleView(isLeft: true)
                    .offset(x: leftX)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let frac = max(0, min(1, value.location.x / max(1, innerWidth)))
                                let proposed = Double(frac) * safeDur
                                trimStart = max(0, min(trimEnd - 0.5, proposed))
                            }
                    )

                handleView(isLeft: false)
                    .offset(x: rightX)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                let frac = max(0, min(1, (value.location.x - handleWidth) / max(1, innerWidth)))
                                let proposed = Double(frac) * safeDur
                                trimEnd = max(trimStart + 0.5, min(safeDur, proposed))
                            }
                    )
            }
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
        }
        .frame(height: barHeight)
    }

    private func handleView(isLeft: Bool) -> some View {
        ZStack {
            Rectangle()
                .fill(ChopTheme.Colors.accent)
            Capsule()
                .fill(Color.white)
                .frame(width: 2.5, height: 18)
        }
        .frame(width: handleWidth, height: barHeight)
        .contentShape(Rectangle().inset(by: -14))
    }
}
