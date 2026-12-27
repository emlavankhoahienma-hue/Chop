import SwiftUI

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
                pixelWidth: 720,
                pixelHeight: 960,
                isBurstMember: true
            )
        }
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

    var body: some View {
        let demoItems = SnapshotLaunchMode.loadDemoFrameItems()
        Group {
            switch screen {
            case "library":
                LibraryView(
                    appearanceRaw: $appearanceRaw,
                    defaultQualityRaw: $defaultQualityRaw,
                    preserveOriginalDate: $preserveOriginalDate
                )
            case "editor":
                NavigationStack {
                    EditorPreviewView(
                        items: demoItems,
                        defaultQuality: .high,
                        defaultKeepOriginalDate: true
                    )
                }
            case "format":
                ZStack {
                    ChopTheme.Colors.previewCanvas.ignoresSafeArea()
                    FormatQualitySheet(
                        configuration: $demoConfig,
                        sourcePixelSize: CGSize(width: 3024, height: 4032),
                        durationSeconds: 5.3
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
                    preserveOriginalDate: $preserveOriginalDate
                )
            }
        }
    }
}
