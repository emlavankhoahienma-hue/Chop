import Foundation

struct ExportCheckpoint: Codable, Sendable {
    let jobID: String
    let configuration: ExportConfiguration
    let sourceItems: [FrameSourceItem]
    let outputWidth: Int
    let outputHeight: Int
    let nextPairIndex: Int
    let writtenFrameCount: Int64
    let completedSegmentNames: [String]
    let createdAt: Date
    let originalCreationDate: Date?
}

enum CheckpointStore {
    private static let checkpointFolderName = "ExportCheckpoint"
    private static let stagingFolderName = "ChopStagedPicker"
    private static let benchmarkFolderName = "ChopBenchmark"

    static var checkpointRootDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent(checkpointFolderName, isDirectory: true)
    }

    static var stagedPickerDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(stagingFolderName, isDirectory: true)
    }

    static var benchmarkDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(benchmarkFolderName, isDirectory: true)
    }

    static func jobDirectory(jobID: String) -> URL {
        checkpointRootDirectory.appendingPathComponent(jobID, isDirectory: true)
    }

    static func checkpointFileURL(jobID: String) -> URL {
        jobDirectory(jobID: jobID).appendingPathComponent("checkpoint.json")
    }

    static func save(_ checkpoint: ExportCheckpoint) throws {
        let dir = jobDirectory(jobID: checkpoint.jobID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(checkpoint)
        try data.write(to: checkpointFileURL(jobID: checkpoint.jobID), options: [.atomic])
    }

    static func loadLatestCheckpoint() -> ExportCheckpoint? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: checkpointRootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let checkpoints: [ExportCheckpoint] = entries.compactMap { dir in
            let fileURL = dir.appendingPathComponent("checkpoint.json")
            guard let data = try? Data(contentsOf: fileURL) else { return nil }
            return try? decoder.decode(ExportCheckpoint.self, from: data)
        }

        return checkpoints.sorted { $0.createdAt > $1.createdAt }.first
    }

    static func loadCheckpoint(jobID: String) -> ExportCheckpoint? {
        let fileURL = checkpointFileURL(jobID: jobID)
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(ExportCheckpoint.self, from: data)
    }

    static func removeJob(jobID: String) {
        try? FileManager.default.removeItem(at: jobDirectory(jobID: jobID))
    }

    static func clearAllExportCheckpoints() {
        try? FileManager.default.removeItem(at: checkpointRootDirectory)
    }

    static func clearTemporaryMedia(excludingActiveJobID: String? = nil) {
        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
        if let items = try? fm.contentsOfDirectory(at: tempDir, includingPropertiesForKeys: nil) {
            for item in items {
                let name = item.lastPathComponent
                if name == stagingFolderName || name == benchmarkFolderName || name == "ChopStagedAudio" || name.hasPrefix("chop_export_") || name.hasPrefix("chop_res_") || name.hasPrefix("chop_exp_res_") || name.hasPrefix("chop_vid_") || name.hasPrefix("chop_mix_") || name.hasPrefix("chop_cut_") || name.hasPrefix("Chop_") {
                    try? fm.removeItem(at: item)
                }
            }
        }
        if let jobs = try? fm.contentsOfDirectory(at: checkpointRootDirectory, includingPropertiesForKeys: nil) {
            for jobDir in jobs where jobDir.lastPathComponent != excludingActiveJobID {
                try? fm.removeItem(at: jobDir)
            }
        }
    }

    static func cleanupStaleArtifactsOnLaunch(maxAgeSeconds: TimeInterval = 24 * 60 * 60) {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-maxAgeSeconds)

        try? fm.removeItem(at: benchmarkDirectory)

        if let jobs = try? fm.contentsOfDirectory(
            at: checkpointRootDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) {
            for jobDir in jobs {
                let values = try? jobDir.resourceValues(forKeys: [.contentModificationDateKey])
                let modified = values?.contentModificationDate ?? .distantPast
                if modified < cutoff {
                    try? fm.removeItem(at: jobDir)
                }
            }
        }

        if let tempItems = try? fm.contentsOfDirectory(
            at: fm.temporaryDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey]
        ) {
            for item in tempItems {
                let name = item.lastPathComponent
                if name.hasPrefix("chop_export_") || name.hasPrefix("chop_res_") || name.hasPrefix("chop_exp_res_") || name.hasPrefix("chop_vid_") || name.hasPrefix("chop_mix_") || name.hasPrefix("chop_cut_") || name.hasPrefix("Chop_") || name == stagingFolderName || name == "ChopStagedAudio" {
                    let values = try? item.resourceValues(forKeys: [.contentModificationDateKey])
                    let modified = values?.contentModificationDate ?? .distantPast
                    if modified < cutoff {
                        try? fm.removeItem(at: item)
                    }
                }
            }
        }
    }

    static func cacheSizeBytes() -> Int64 {
        let fm = FileManager.default
        var total: Int64 = 0
        let roots = [checkpointRootDirectory, stagedPickerDirectory, benchmarkDirectory, AudioTrackEngine.audioStagingDirectory]
        for root in roots {
            total += directorySize(at: root, fm: fm)
        }
        if let tempItems = try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: [.fileSizeKey]) {
            for item in tempItems where item.lastPathComponent.hasPrefix("chop_export_") || item.lastPathComponent.hasPrefix("chop_vid_") || item.lastPathComponent.hasPrefix("chop_cut_") || item.lastPathComponent.hasPrefix("Chop_") {
                total += directorySize(at: item, fm: fm)
            }
        }
        return total
    }

    private static func directorySize(at url: URL, fm: FileManager) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return Int64(size)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var sum: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                sum += Int64(values?.fileSize ?? 0)
            }
        }
        return sum
    }
}
