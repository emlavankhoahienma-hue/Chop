import SwiftUI

@main
struct ChopApp: App {
    @AppStorage("chop.appearanceMode") private var appearanceRaw: String = AppAppearanceMode.system.rawValue
    @AppStorage("chop.defaultQuality") private var defaultQualityRaw: String = ExportQuality.high.rawValue
    @AppStorage("chop.preserveOriginalDate") private var preserveOriginalDate: Bool = true

    init() {
        _ = GPUExecutionGate.shared
        _ = DiskAndThermalGuard.shared
        CheckpointStore.cleanupStaleArtifactsOnLaunch()
    }

    private var appearanceMode: AppAppearanceMode {
        AppAppearanceMode(rawValue: appearanceRaw) ?? .system
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let snapshotScreen = SnapshotLaunchMode.screenName {
                    SnapshotHostView(
                        screen: snapshotScreen,
                        appearanceRaw: $appearanceRaw,
                        defaultQualityRaw: $defaultQualityRaw,
                        preserveOriginalDate: $preserveOriginalDate
                    )
                } else {
                    LibraryView(
                        appearanceRaw: $appearanceRaw,
                        defaultQualityRaw: $defaultQualityRaw,
                        preserveOriginalDate: $preserveOriginalDate
                    )
                }
            }
            .tint(ChopTheme.Colors.primaryInk)
            .preferredColorScheme(SnapshotLaunchMode.forcedColorScheme ?? appearanceMode.preferredColorScheme)
        }
    }
}
