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
                .foregroundStyle(.primary)
                .frame(minWidth: ChopTheme.Metrics.minTouchTarget, minHeight: ChopTheme.Metrics.minTouchTarget, alignment: .trailing)
            }

            VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                Text("Tỉ lệ khung hình")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)

                HStack(spacing: ChopTheme.Spacing.xs) {
                    ForEach(AspectRatioOption.allCases) { option in
                        let isSelected = configuration.aspectRatio == option
                        Button {
                            configuration.aspectRatio = option
                        } label: {
                            Text(option.label)
                                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(isSelected ? ChopTheme.Colors.primaryActionForeground : Color.primary.opacity(0.75))
                                .frame(maxWidth: .infinity)
                                .frame(height: 36)
                                .background(
                                    isSelected
                                        ? ChopTheme.Colors.primaryActionBackground
                                        : Color.clear
                                )
                                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm - 2, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(3)
                .background(ChopTheme.Colors.secondarySurface)
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
            }

            VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                Text("Chất lượng xuất")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)

                VStack(spacing: 0) {
                    ForEach(Array(ExportQuality.allCases.enumerated()), id: \.element.id) { index, quality in
                        let isSelected = configuration.quality == quality
                        Button {
                            configuration.quality = quality
                        } label: {
                            HStack(spacing: ChopTheme.Spacing.md) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(quality.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(quality.detailSubtitle)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.system(size: 20, weight: .regular))
                                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.24))
                            }
                            .padding(.horizontal, ChopTheme.Spacing.md)
                            .frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < ExportQuality.allCases.count - 1 {
                            Rectangle()
                                .fill(ChopTheme.Colors.hairline)
                                .frame(height: ChopTheme.Metrics.hairlineWidth)
                                .padding(.leading, ChopTheme.Spacing.md)
                        }
                    }
                }
                .background(ChopTheme.Colors.secondarySurface)
                .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
            }

            HStack {
                Text("Đầu ra")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(resolvedOutputSize.width))×\(Int(resolvedOutputSize.height)) · 60fps · \(estimatedMegabytesText)")
                    .font(.footnote.weight(.medium).monospacedDigit())
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, ChopTheme.Spacing.md)
            .padding(.vertical, ChopTheme.Spacing.sm + 2)
            .background(ChopTheme.Colors.secondarySurface.opacity(0.6))
            .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
        }
        .padding(.horizontal, ChopTheme.Spacing.xl)
        .padding(.top, ChopTheme.Spacing.md)
        .padding(.bottom, ChopTheme.Spacing.xl)
        .background(ChopTheme.Colors.surface)
        .presentationDetents([.height(420), .medium])
        .presentationDragIndicator(.visible)
    }
}
