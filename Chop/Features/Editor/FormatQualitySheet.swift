import SwiftUI

struct FormatQualitySheet: View {
    @Binding var configuration: ExportConfiguration
    let sourcePixelSize: CGSize
    let durationSeconds: Double

    @Environment(\.dismiss) private var dismiss

    private var resolvedOutputSize: CGSize {
        configuration.aspectRatio.targetSize(for: configuration.quality, sourcePixelSize: sourcePixelSize)
    }

    private var estimatedMegabytesText: String {
        let bytes = configuration.estimatedFileSizeBytes(durationSeconds: durationSeconds)
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "~%.0f MB", max(1.0, mb))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ChopTheme.Spacing.lg) {
            HStack {
                Text("Tỉ lệ & Chất lượng")
                    .font(.headline)
                Spacer()
                Button("Xong") {
                    dismiss()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.primary)
                .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: ChopTheme.Metrics.minTouchTarget)
            }

            VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                Text("Tỉ lệ khung hình")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                Picker("Tỉ lệ khung hình", selection: $configuration.aspectRatio) {
                    ForEach(AspectRatioOption.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                Text("Chất lượng xuất")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                Picker("Chất lượng xuất", selection: $configuration.quality) {
                    ForEach(ExportQuality.allCases) { quality in
                        Text(quality.title).tag(quality)
                    }
                }
                .pickerStyle(.segmented)
            }

            HStack(spacing: ChopTheme.Spacing.sm) {
                Text("\(Int(resolvedOutputSize.width))×\(Int(resolvedOutputSize.height))")
                Text("•")
                Text(configuration.quality.shortLabel)
                Text("•")
                Text("Ước tính \(estimatedMegabytesText)")
            }
            .font(.footnote.monospacedDigit())
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, ChopTheme.Spacing.xs)
        }
        .padding(.horizontal, ChopTheme.Spacing.xl)
        .padding(.top, ChopTheme.Spacing.lg)
        .padding(.bottom, ChopTheme.Spacing.xl)
        .background(ChopTheme.Colors.surface)
        .presentationDetents([.height(270)])
        .presentationDragIndicator(.visible)
    }
}
