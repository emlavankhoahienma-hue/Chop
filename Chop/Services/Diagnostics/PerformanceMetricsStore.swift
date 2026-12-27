import Foundation
import os

struct ExportTimingRecord: Codable, Identifiable, Sendable, Equatable {
    let id: UUID
    let date: Date
    let deviceModel: String
    let isSimulator: Bool
    let sourcePhotoCount: Int
    let outputFrameCount: Int
    let outputWidth: Int
    let outputHeight: Int
    let smoothEnabled: Bool
    let hasAudio: Bool
    let stageTimings: StageTimingBreakdown
    let peakMemoryMB: Double

    var msPerSourcePhoto: Double {
        guard sourcePhotoCount > 0 else { return 0 }
        return stageTimings.totalMs / Double(sourcePhotoCount)
    }

    var outputFPS: Double {
        let secs = stageTimings.totalMs / 1000.0
        guard secs > 0.001 else { return 0 }
        return Double(outputFrameCount) / secs
    }

    var formattedText: String {
        let envTag = isSimulator ? "Simulator" : "iPhone"
        return """
        \(deviceModel) (\(envTag)) · \(sourcePhotoCount) ảnh → \(outputWidth)×\(outputHeight)
        Tổng: \(String(format: "%.2fs", stageTimings.totalMs / 1000.0)) (\(String(format: "%.0f ms/ảnh", msPerSourcePhoto))) · RAM đỉnh: \(String(format: "%.0f MB", peakMemoryMB))
        Giải mã: \(String(format: "%.0f ms", stageTimings.decodeMs)) · Nội suy: \(String(format: "%.0f ms", stageTimings.opticalFlowMs)) · Warp: \(String(format: "%.0f ms", stageTimings.metalWarpMs)) · Âm thanh: \(String(format: "%.0f ms", stageTimings.audioMixMs)) · Ghép: \(String(format: "%.0f ms", stageTimings.stitchMs))
        """
    }
}

final class PerformanceMetricsStore: @unchecked Sendable {
    static let shared = PerformanceMetricsStore()

    private let lock = OSAllocatedUnfairLock(initialState: [ExportTimingRecord]())
    private let maxRecords = 30
    private let storageURL: URL

    private init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = appSupport.appendingPathComponent("ChopMetrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storageURL = dir.appendingPathComponent("timing_history.json")
        loadFromDisk()
    }

    func allRecords() -> [ExportTimingRecord] {
        lock.withLock { $0 }
    }

    func record(_ entry: ExportTimingRecord) {
        let snapshot: [ExportTimingRecord] = lock.withLock { list in
            list.insert(entry, at: 0)
            if list.count > maxRecords {
                list.removeLast(list.count - maxRecords)
            }
            return list
        }
        saveToDisk(snapshot)
    }

    func clear() {
        lock.withLock { $0.removeAll() }
        try? FileManager.default.removeItem(at: storageURL)
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([ExportTimingRecord].self, from: data) {
            lock.withLock { $0 = decoded }
        }
    }

    private func saveToDisk(_ records: [ExportTimingRecord]) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(records) {
            try? data.write(to: storageURL, options: [.atomic])
        }
    }
}
