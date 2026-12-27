import SwiftUI
import UIKit

struct SettingsSheet: View {
    @Binding var appearanceRaw: String
    @Binding var defaultQualityRaw: String
    @Binding var preserveOriginalDate: Bool

    @Environment(\.dismiss) private var dismiss

    @State private var cacheBytes: Int64 = CheckpointStore.cacheSizeBytes()
    @State private var timingRecords: [ExportTimingRecord] = PerformanceMetricsStore.shared.allRecords()
    @State private var isRunningBenchmark = false
    @State private var benchmarkProgress: Double = 0
    @State private var benchmarkStatus: String = ""
    @State private var benchmarkReport: BenchmarkReport?
    @State private var benchmarkError: String?
    @State private var benchmarkTask: Task<Void, Never>?
    @State private var copiedFeedback = false

    private var cacheSizeText: String {
        if cacheBytes <= 0 { return "0 MB" }
        let mb = Double(cacheBytes) / (1024.0 * 1024.0)
        return mb < 0.1 ? "< 0.1 MB" : String(format: "%.1f MB", mb)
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

                    Toggle("Giữ ngày chụp gốc", isOn: $preserveOriginalDate)
                        .tint(ChopTheme.Colors.accent)
                }

                Section("Bộ nhớ tạm") {
                    HStack {
                        Text("Đang dùng")
                        Spacer()
                        Text(cacheSizeText)
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)
                            .monospacedDigit()
                    }

                    Button("Dọn") {
                        CheckpointStore.clearTemporaryMedia()
                        CheckpointStore.clearAllExportCheckpoints()
                        cacheBytes = CheckpointStore.cacheSizeBytes()
                    }
                    .foregroundStyle(cacheBytes > 0 ? ChopTheme.Colors.accent : ChopTheme.Colors.secondaryInk)
                    .disabled(cacheBytes <= 0)
                }

                Section("Tốc độ xử lý") {
                    if isRunningBenchmark {
                        VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
                            HStack {
                                Text(benchmarkStatus)
                                    .font(.footnote)
                                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
                                Spacer()
                                Text("\(Int((benchmarkProgress * 100).rounded()))%")
                                    .font(.footnote.monospacedDigit())
                            }
                            ProgressView(value: benchmarkProgress)
                                .tint(ChopTheme.Colors.accent)

                            Button("Huỷ") {
                                benchmarkTask?.cancel()
                                isRunningBenchmark = false
                            }
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)
                        }
                        .padding(.vertical, ChopTheme.Spacing.xs)
                    } else {
                        Button("Đo tốc độ 200 ảnh") {
                            startBenchmark()
                        }
                        .foregroundStyle(ChopTheme.Colors.accent)
                    }

                    if let error = benchmarkError {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)
                    }

                    if let report = benchmarkReport {
                        benchmarkReportRows(report)
                    }

                    NavigationLink {
                        TimingHistoryView(records: $timingRecords)
                    } label: {
                        HStack {
                            Text("Lịch sử đo trên máy")
                            Spacer()
                            Text("\(timingRecords.count)")
                                .foregroundStyle(ChopTheme.Colors.secondaryInk)
                                .monospacedDigit()
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Cài đặt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xong") { dismiss() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(ChopTheme.Colors.primaryInk)
                }
            }
            .onAppear {
                cacheBytes = CheckpointStore.cacheSizeBytes()
                timingRecords = PerformanceMetricsStore.shared.allRecords()
            }
            .onDisappear {
                benchmarkTask?.cancel()
            }
        }
        .tint(ChopTheme.Colors.primaryInk)
    }

    @ViewBuilder
    private func benchmarkReportRows(_ report: BenchmarkReport) -> some View {
        VStack(alignment: .leading, spacing: ChopTheme.Spacing.sm) {
            metricRow("Máy", report.deviceModel)
            metricRow("Nhiệt độ", "\(report.thermalStart) → \(report.thermalEnd)")
            metricRow("Thời gian", String(format: "%.1fs (%.0f ms/ảnh)", report.elapsedSeconds, report.msPerSourcePhoto))
            metricRow("RAM đỉnh", String(format: "%.0f MB", report.peakMemoryMB))

            Button(copiedFeedback ? "Đã sao chép" : "Sao chép kết quả") {
                UIPasteboard.general.string = report.formattedSummaryText
                copiedFeedback = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copiedFeedback = false
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(ChopTheme.Colors.accent)
            .padding(.top, ChopTheme.Spacing.xs)
        }
        .padding(.vertical, ChopTheme.Spacing.xs)
    }

    private func metricRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.footnote)
                .foregroundStyle(ChopTheme.Colors.secondaryInk)
            Spacer(minLength: ChopTheme.Spacing.md)
            Text(value)
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(ChopTheme.Colors.primaryInk)
                .multilineTextAlignment(.trailing)
        }
    }

    private func startBenchmark() {
        benchmarkTask?.cancel()
        benchmarkError = nil
        benchmarkReport = nil
        benchmarkProgress = 0
        benchmarkStatus = "Đang chuẩn bị..."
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
                    timingRecords = PerformanceMetricsStore.shared.allRecords()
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

private struct TimingHistoryView: View {
    @Binding var records: [ExportTimingRecord]
    @State private var copiedID: UUID?

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "vi_VN")
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        List {
            if records.isEmpty {
                Text("Chưa có lần xuất nào được ghi lại.")
                    .font(.subheadline)
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
            } else {
                ForEach(records) { rec in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("\(rec.sourcePhotoCount) ảnh · \(rec.outputWidth)×\(rec.outputHeight)")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                            Spacer()
                            Text(String(format: "%.2fs", rec.stageTimings.totalMs / 1000.0))
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(ChopTheme.Colors.accent)
                        }

                        Text("\(Self.dateFmt.string(from: rec.date)) · \(rec.deviceModel) · RAM \(String(format: "%.0f MB", rec.peakMemoryMB))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(ChopTheme.Colors.secondaryInk)

                        Text(String(
                            format: "Giải mã %.0fms · Nội suy %.0fms · Warp %.0fms · Âm thanh %.0fms · Ghép %.0fms",
                            rec.stageTimings.decodeMs,
                            rec.stageTimings.opticalFlowMs,
                            rec.stageTimings.metalWarpMs,
                            rec.stageTimings.audioMixMs,
                            rec.stageTimings.stitchMs
                        ))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(ChopTheme.Colors.secondaryInk)

                        Button(copiedID == rec.id ? "Đã sao chép" : "Sao chép") {
                            UIPasteboard.general.string = rec.formattedText
                            copiedID = rec.id
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(ChopTheme.Colors.accent)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Lịch sử tốc độ")
        .toolbar {
            if !records.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xoá") {
                        PerformanceMetricsStore.shared.clear()
                        records = []
                    }
                    .foregroundStyle(ChopTheme.Colors.secondaryInk)
                }
            }
        }
    }
}
