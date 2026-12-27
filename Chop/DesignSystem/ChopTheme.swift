import SwiftUI
import UIKit

enum ChopTheme {
    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
    }

    enum Radius {
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
    }

    enum Metrics {
        static let primaryButtonHeight: CGFloat = 48
        static let minTouchTarget: CGFloat = 44
        static let hairlineWidth: CGFloat = 0.5
    }

    enum Colors {
        static let background = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.961, green: 0.961, blue: 0.969, alpha: 1),
            dark: UIColor(red: 0.055, green: 0.055, blue: 0.063, alpha: 1)
        ))

        static let previewCanvas = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.918, green: 0.918, blue: 0.937, alpha: 1),
            dark: UIColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 1)
        ))

        static let surface = Color(uiColor: dynamicColor(
            light: UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1),
            dark: UIColor(red: 0.110, green: 0.110, blue: 0.118, alpha: 1)
        ))

        static let secondarySurface = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.918, green: 0.918, blue: 0.933, alpha: 1),
            dark: UIColor(red: 0.173, green: 0.173, blue: 0.180, alpha: 1)
        ))

        static let primaryActionBackground = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.067, green: 0.067, blue: 0.075, alpha: 1),
            dark: UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1)
        ))

        static let primaryActionForeground = Color(uiColor: dynamicColor(
            light: UIColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1),
            dark: UIColor(red: 0.067, green: 0.067, blue: 0.075, alpha: 1)
        ))

        static let accent = Color(uiColor: dynamicColor(
            light: UIColor(red: 0.839, green: 0.286, blue: 0.188, alpha: 1),
            dark: UIColor(red: 0.898, green: 0.353, blue: 0.251, alpha: 1)
        ))

        static let hairline = Color.primary.opacity(0.08)

        private static func dynamicColor(light: UIColor, dark: UIColor) -> UIColor {
            UIColor { traits in
                traits.userInterfaceStyle == .dark ? dark : light
            }
        }
    }
}

enum AppAppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "Tự động theo máy"
        case .light: return "Sáng"
        case .dark: return "Tối"
        }
    }

    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

struct ChopPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(ChopTheme.Colors.primaryActionForeground)
            .frame(maxWidth: .infinity)
            .frame(minHeight: ChopTheme.Metrics.primaryButtonHeight)
            .padding(.horizontal, ChopTheme.Spacing.lg)
            .background(
                ChopTheme.Colors.primaryActionBackground
                    .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1.0) : 0.35)
            )
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
    }
}

struct ChopSecondaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.primary.opacity(isEnabled ? 1.0 : 0.4))
            .frame(maxWidth: .infinity)
            .frame(minHeight: ChopTheme.Metrics.minTouchTarget)
            .padding(.horizontal, ChopTheme.Spacing.md)
            .background(
                ChopTheme.Colors.secondarySurface
                    .opacity(configuration.isPressed ? 0.75 : 1.0)
            )
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
    }
}
