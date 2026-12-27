import SwiftUI
import UIKit

struct SettingsSheet: View {
    @Binding var appearanceRaw: String
    @Binding var defaultQualityRaw: String
    @Binding var preserveOriginalDate: Bool

    @Environment(\.dismiss) private var dismiss

    @State private var cacheBytes: Int64 = CheckpointStore.cacheSizeBytes()
    @State private var isRunningBenchmark = false
    @State private var benchmarkProgress: Double = 0
    @State private var benchmarkStatus: String = ""
    @State private var benchmarkReport: BenchmarkReport?
    @State private var benchmarkError: String?
    @State private var benchmarkTask: Task<Void, Never>?
    @State private var copiedFeedback = false

    private var cacheSizeText: String {
        if cacheBytes <= 0 {
            return "0 MB"
        }
        let mb = Double(cacheBytes) / (1024.0 * 1024.0)
        if mb < 0.1 {
            return "< 0.1 MB"
        }
        return String(format: "%.1f MB", mb)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Giao diện") {
                    Picker("Chế độ màu", selection: $appearanceRaw) {
                        ForEach(AppAppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                }

                Section("Xuất video") {
                    Picker("Chất lượng mặc định", selection: $defaultQualityRaw) {
                        ForEach(ExportQuality.allCases) { quality in
                            Text("\(quality.title) (\(quality.shortLabel))").tag(quality.rawValue)
                        }
                    }
                    .pickerStyle(.menu)

                    Toggle("Giữ ngày giờ chụp gốc cho video", isOn: $preserveOriginalDate)
                }

                Section("Bộ nhớ đệm tạm") {
                    HStack {
                        Text("Đang chiếm dụng")
                        Spacer()
                        Text(cacheSizeText)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    Button("Dọn ngay") {
                        CheckpointStore.clearTemporaryMedia()
                        CheckpointStore.clearAllExportCheckpoints()
                        cacheBytes = CheckpointStore.cacheSizeBytes()
                    }
                    .foregroundStyle(cacheBytes > 0 ? Color.primary : Color.secondary)
                    .disabled(cacheBytes <= 0)
                }

                Section {
                    if isRunningBenchmark {
                        VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                            HStack {
                                Text(benchmarkStatus)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(Int((benchmarkProgress * 100).rounded()))%")
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(.primary)
                            }
                            ProgressView(value: benchmarkProgress)
                                .tint(ChopTheme.Colors.accent)

                            Button("Hủy bài đo") {
                                benchmarkTask?.cancel()
                                isRunningBenchmark = false
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.top, ChopTheme.Spacing.xs)
                        }
                        .padding(.vertical, ChopTheme.Spacing.xs)
                    } else {
                        Button("Chạy bài đo 200 ảnh 48MP") {
                            startBenchmark()
                        }
                        .foregroundStyle(.primary)
                    }

                    if let error = benchmarkError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if let report = benchmarkReport {
                        benchmarkReportRows(report)
                    }
                } header: {
                    Text("Kiểm tra hiệu năng máy")
                } footer: {
                    Text("Tạo 4 mẫu ảnh 48MP Display P3 trong thư mục tạm, xuất thử chuỗi 200 ảnh sang 4K 60fps có nội suy, đo đỉnh RAM (phys_footprint) rồi tự xóa sạch.")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Cài đặt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xong") {
                        dismiss()
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                }
            }
            .onAppear {
                cacheBytes = CheckpointStore.cacheSizeBytes()
            }
            .onDisappear {
                benchmarkTask?.cancel()
            }
        }
    }

    @ViewBuilder
    private func benchmarkReportRows(_ report: BenchmarkReport) -> some View {
        VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
            metricRow("Thiết bị", report.deviceModel)
            metricRow("Nhiệt độ", "\(report.thermalStart) → \(report.thermalEnd)")
            metricRow("Kích thước", "\(report.outputWidth)×\(report.outputHeight)")
            metricRow("Tổng thời gian", String(format: "%.1f giây", report.elapsedSeconds))
            metricRow("Tốc độ xử lý", String(format: "%.1f ms/ảnh • %.1f fps 4K", report.msPerSourcePhoto, report.outputFramesPerSecond))
            metricRow("RAM nền", String(format: "%.1f MB", report.baselineMemoryMB))
            metricRow("RAM đỉnh (phys_footprint)", String(format: "%.1f MB", report.peakMemoryMB))
            metricRow("RAM sau dọn dẹp", String(format: "%.1f MB (%+.1f MB)", report.postCleanupMemoryMB, report.memoryDeltaAfterCleanupMB))

            Button(copiedFeedback ? "Đã sao chép báo cáo" : "Sao chép văn bản báo cáo") {
                UIPasteboard.general.string = report.formattedSummaryText
                copiedFeedback = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copiedFeedback = false
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.top, ChopTheme.Spacing.xs)
        }
        .padding(.vertical, ChopTheme.Spacing.xs)
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer(minLength: ChopTheme.Spacing.md)
            Text(value)
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func startBenchmark() {
        benchmarkTask?.cancel()
        benchmarkError = nil
        benchmarkReport = nil
        benchmarkProgress = 0
        benchmarkStatus = "Đang khởi tạo..."
        isRunningBenchmark = true

        benchmarkTask = Task {
            do {
                let report = try await MemoryAndSpeedProbe.runBuiltIn200x48MPBenchmark { fraction, status in
                    Task { @MainActor in
                        benchmarkProgress = fraction
                        benchmarkStatus = status
                    }
                }
                await MainActor.run {
                    benchmarkReport = report
                    isRunningBenchmark = false
                    cacheBytes = CheckpointStore.cacheSizeBytes()
                }
            } catch is CancellationError {
                await MainActor.run {
                    isRunningBenchmark = false
                    cacheBytes = CheckpointStore.cacheSizeBytes()
                }
            } catch {
                await MainActor.run {
                    benchmarkError = error.localizedDescription
                    isRunningBenchmark = false
                    cacheBytes = CheckpointStore.cacheSizeBytes()
                }
            }
        }
    }
}
