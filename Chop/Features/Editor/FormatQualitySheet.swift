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
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: ChopTheme.Spacing.xl) {
                    VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                        Text("Tỉ lệ")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)

                        HStack(spacing: ChopTheme.Spacing.xs) {
                            ForEach(AspectRatioOption.allCases) { option in
                                let isSelected = configuration.aspectRatio == option
                                Button {
                                    configuration.aspectRatio = option
                                } label: {
                                    Text(option.label)
                                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? ChopTheme.Colors.accentForeground : ChopTheme.Colors.primaryInk)
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: 38)
                                        .background(isSelected ? ChopTheme.Colors.accent : ChopTheme.Colors.surface)
                                        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.sm, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                        Text("Chất lượng")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)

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
                                                .foregroundStyle(ChopTheme.Colors.primaryInk)
                                            Text(quality.detailSubtitle)
                                                .font(.caption)
                                                .foregroundStyle(ChopTheme.Colors.secondaryInk)
                                        }
                                        Spacer()
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.system(size: 20))
                                            .foregroundStyle(isSelected ? ChopTheme.Colors.accent : ChopTheme.Colors.secondaryInk.opacity(0.35))
                                    }
                                    .padding(.horizontal, ChopTheme.Spacing.md)
                                    .frame(minHeight: 54)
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
                        .background(ChopTheme.Colors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: ChopTheme.Radius.md, style: .continuous))
                    }

                    HStack {
                        Text("Đầu ra")
                            .font(.footnote)
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)
                        Spacer()
                        Text(String(
                            format: "%d×%d · %@",
                            Int(resolvedOutputSize.width),
                            Int(resolvedOutputSize.height),
                            estimatedMegabytesText
                        ))
                            .font(.footnote.weight(.medium).monospacedDigit())
                            .foregroundStyle(ChopTheme.Colors.primaryInk)
                    }
                    .padding(.horizontal, ChopTheme.Spacing.xs)
                }
                .padding(.horizontal, ChopTheme.Spacing.lg)
                .padding(.top, ChopTheme.Spacing.md)
                .padding(.bottom, ChopTheme.Spacing.xl)
            }
            .background(ChopTheme.Colors.background.ignoresSafeArea())
            .navigationTitle("Khung hình")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xong") { dismiss() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                }
            }
        }
        .presentationDetents([.height(420), .medium])
        .presentationDragIndicator(.visible)
    }
}
