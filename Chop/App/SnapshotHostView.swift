import SwiftUI
import CoreMedia
import CoreVideo

enum SnapshotLaunchMode {
    static var screenName: String? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-UI_SNAPSHOT_SCREEN"), idx + 1 < args.count else {
            return nil
        }
        return args[idx + 1]
    }

    static var demoDirectoryURL: URL? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-UI_SNAPSHOT_DIR"), idx + 1 < args.count else {
            return nil
        }
        return URL(fileURLWithPath: args[idx + 1], isDirectory: true)
    }

    static var forcedColorScheme: ColorScheme? {
        let args = ProcessInfo.processInfo.arguments
        guard let idx = args.firstIndex(of: "-UI_SNAPSHOT_THEME"), idx + 1 < args.count else {
            return nil
        }
        switch args[idx + 1] {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    static func loadDemoFrameItems() -> [FrameSourceItem] {
        guard let dir = demoDirectoryURL else { return [] }
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil))?
            .filter { ["png", "jpg", "jpeg", "heic"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []

        let base = Date(timeIntervalSince1970: 1_766_800_000).timeIntervalSince1970
        return files.enumerated().map { idx, url in
            let ts = base + Double(idx) * 0.10
            return FrameSourceItem(
                id: url.path,
                kind: .stagedFile(url: url),
                creationDate: Date(timeIntervalSince1970: ts),
                exactTimestamp: ts,
                originalFilename: url.lastPathComponent,
                pickerOrderIndex: idx,
                pixelWidth: 540,
                pixelHeight: 720,
                isBurstMember: true
            )
        }
    }

    static func loadDemoLibraryBursts() -> [LibraryDemoBurst] {
        let items = loadDemoFrameItems()
        guard !items.isEmpty else { return [] }
        let specs: [(Int, String)] = [
            (64, "Hôm nay"),
            (128, "Hôm nay"),
            (42, "Hôm nay"),
            (215, "Hôm qua"),
            (89, "Hôm qua"),
            (54, "Hôm qua"),
            (310, "Tháng 12, 2026"),
            (48, "Tháng 12, 2026"),
            (96, "Tháng 12, 2026")
        ]
        return specs.enumerated().map { idx, spec in
            let url = items[idx % items.count].stagedFileURL ?? URL(fileURLWithPath: "/")
            return LibraryDemoBurst(id: "demo_\(idx)", imageURL: url, count: spec.0, sectionTitle: spec.1)
        }
    }

    static func loadDemoAudioConfig() -> AudioTrackConfiguration {
        let dir = demoDirectoryURL ?? FileManager.default.temporaryDirectory
        let audioURL = dir.appendingPathComponent("demo_audio.m4a")
        let wave: [Float] = (0..<72).map { i in
            let x = Double(i) / 72.0
            let v = 0.25 + 0.65 * abs(sin(x * 14.0)) * (0.6 + 0.4 * cos(x * 5.0))
            return Float(min(1.0, max(0.12, v)))
        }
        return AudioTrackConfiguration(
            sourceURL: audioURL,
            displayName: "Chiều thu Hà Nội",
            sourceDurationSeconds: 12.0,
            extractedFromVideo: true,
            trimStartSeconds: 1.5,
            trimEndSeconds: 9.2,
            volume: 0.80,
            fadeInSeconds: 0.5,
            fadeOutSeconds: 1.0,
            lengthBehavior: .trimToVideo,
            waveformSamples: wave
        )
    }

    static func loadDemoVideoClips() -> [VideoClipItem] {
        let dir = demoDirectoryURL ?? FileManager.default.temporaryDirectory
        let clipA = dir.appendingPathComponent("demo_clip_1.mov")
        let clipB = dir.appendingPathComponent("demo_clip_2.mov")
        let clipC = dir.appendingPathComponent("demo_clip_3.mov")
        let existing = [clipA, clipB, clipC].filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty {
            return existing.enumerated().map { idx, url in
                VideoClipItem(
                    sourceURL: url,
                    displayName: "Đoạn \(idx + 1)",
                    sourceDuration: CMTime(seconds: idx == 1 ? 2.0 : 2.5, preferredTimescale: 600),
                    naturalSize: CGSize(width: 540, height: 720),
                    nominalFrameRate: 60,
                    hasAudio: idx != 2
                )
            }
        }
        return [
            VideoClipItem(
                sourceURL: clipA,
                displayName: "Đoạn 1",
                sourceDuration: CMTime(seconds: 3.2, preferredTimescale: 600),
                naturalSize: CGSize(width: 540, height: 720),
                nominalFrameRate: 60,
                hasAudio: true
            ),
            VideoClipItem(
                sourceURL: clipB,
                displayName: "Đoạn 2",
                sourceDuration: CMTime(seconds: 2.5, preferredTimescale: 600),
                naturalSize: CGSize(width: 720, height: 540),
                nominalFrameRate: 30,
                hasAudio: true
            ),
            VideoClipItem(
                sourceURL: clipC,
                displayName: "Đoạn 3",
                sourceDuration: CMTime(seconds: 4.1, preferredTimescale: 600),
                naturalSize: CGSize(width: 540, height: 720),
                nominalFrameRate: 60,
                hasAudio: false
            )
        ]
    }
}

struct SnapshotHostView: View {
    let screen: String
    @Binding var appearanceRaw: String
    @Binding var defaultQualityRaw: String
    @Binding var preserveOriginalDate: Bool

    @State private var demoConfig = ExportConfiguration(
        speed: .normal,
        loopStyle: .forward,
        smoothInterpolation: true,
        aspectRatio: .original,
        quality: .high,
        trimStartIndex: 0,
        trimEndIndex: 7,
        preserveOriginalCreationDate: true
    )

    @State private var demoAudio: AudioTrackConfiguration? = SnapshotLaunchMode.loadDemoAudioConfig()

    var body: some View {
        let demoItems = SnapshotLaunchMode.loadDemoFrameItems()
        Group {
            switch screen {
            case "library":
                LibraryView(
                    appearanceRaw: $appearanceRaw,
                    defaultQualityRaw: $defaultQualityRaw,
                    preserveOriginalDate: $preserveOriginalDate,
                    demoBursts: SnapshotLaunchMode.loadDemoLibraryBursts()
                )
            case "library_empty":
                LibraryView(
                    appearanceRaw: $appearanceRaw,
                    defaultQualityRaw: $defaultQualityRaw,
                    preserveOriginalDate: $preserveOriginalDate,
                    demoBursts: nil
                )
            case "editor":
                NavigationStack {
                    EditorPreviewView(
                        items: demoItems,
                        defaultQuality: .high,
                        defaultKeepOriginalDate: true,
                        initialAudioTrack: SnapshotLaunchMode.loadDemoAudioConfig()
                    )
                }
            case "audio":
                AudioSheet(
                    audioTrack: $demoAudio,
                    videoDurationSeconds: 5.3
                )
            case "timeline":
                NavigationStack {
                    VideoTimelineView(
                        initialClips: SnapshotLaunchMode.loadDemoVideoClips(),
                        initialAudioTrack: SnapshotLaunchMode.loadDemoAudioConfig()
                    )
                }
            case "format":
                FormatQualitySheet(
                    configuration: $demoConfig,
                    sourcePixelSize: CGSize(width: 3024, height: 4032),
                    durationSeconds: 5.3
                )
            case "export_done":
                ZStack {
                    ChopTheme.Colors.previewCanvas.ignoresSafeArea()
                    ExportProgressSheet(
                        items: demoItems,
                        configuration: demoConfig,
                        previewCompletedMetadata: ExportedVideoMetadata(
                            width: 2496,
                            height: 3328,
                            nominalFrameRate: 60,
                            durationSeconds: 5.3,
                            fileSizeBytes: 24_800_000,
                            codecFourCC: "hvc1",
                            colorPrimaries: kCVImageBufferColorPrimaries_P3_D65 as String,
                            hasAudio: true,
                            audioDurationSeconds: 5.3
                        ),
                        onOpenCutStitch: { _ in },
                        onAdjustAnother: {},
                        onFallbackStandardQuality: {}
                    )
                }
            case "settings":
                SettingsSheet(
                    appearanceRaw: $appearanceRaw,
                    defaultQualityRaw: $defaultQualityRaw,
                    preserveOriginalDate: $preserveOriginalDate
                )
            default:
                LibraryView(
                    appearanceRaw: $appearanceRaw,
                    defaultQualityRaw: $defaultQualityRaw,
                    preserveOriginalDate: $preserveOriginalDate,
                    demoBursts: SnapshotLaunchMode.loadDemoLibraryBursts()
                )
            }
        }
    }
}
