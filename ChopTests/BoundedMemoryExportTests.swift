import XCTest
import AVFoundation
import CoreMedia
import CoreVideo
import os
@testable import Chop

final class BoundedMemoryExportTests: XCTestCase {

    func testExportEighty48MPReferencesKeepsPhysicalFootprintUnder420MBAndCleansUp() async throws {
        CheckpointStore.clearAllExportCheckpoints()
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("Chop48MPTest_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: workDir)
            CheckpointStore.clearAllExportCheckpoints()
        }

        let imageURL = workDir.appendingPathComponent("synthetic_48mp.heic")
        try MemoryAndSpeedProbe.writeSynthetic48MPImageSync(to: imageURL, shiftX: 0, shiftY: 0)
        XCTAssertTrue(fm.fileExists(atPath: imageURL.path))

        // Let the one-time synthetic image generator memory settle before measuring export footprint
        try? await Task.sleep(for: .milliseconds(250))

        let originDate = Date(timeIntervalSince1970: 1_766_800_000)
        let items: [FrameSourceItem] = (0..<80).map { idx in
            let ts = originDate.timeIntervalSince1970 + Double(idx) * 0.10
            return FrameSourceItem(
                id: "mp48_\(idx)",
                kind: .stagedFile(url: imageURL),
                creationDate: Date(timeIntervalSince1970: ts),
                exactTimestamp: ts,
                originalFilename: String(format: "IMG_%04d.HEIC", idx),
                pickerOrderIndex: idx,
                pixelWidth: 8064,
                pixelHeight: 6048,
                isBurstMember: true
            )
        }

        var config = ExportConfiguration()
        config.quality = .high
        config.aspectRatio = .original
        config.smoothInterpolation = false
        config.speed = .normal
        config.loopStyle = .forward
        config.trimStartIndex = 0
        config.trimEndIndex = items.count - 1
        config.preserveOriginalCreationDate = true

        let beforeExportMB = MemoryAndSpeedProbe.currentFootprintMB()
        let peakLock = OSAllocatedUnfairLock<Double>(initialState: beforeExportMB)

        let exporter = SegmentedVideoExporter()
        let output = try await exporter.export(
            items: items,
            configuration: config,
            resumeCheckpoint: nil,
            onProgress: { _ in
                let mb = MemoryAndSpeedProbe.currentFootprintMB()
                peakLock.withLock { peak in
                    if mb > peak { peak = mb }
                }
            }
        )
        defer { try? fm.removeItem(at: output.videoURL) }

        let finalSample = MemoryAndSpeedProbe.currentFootprintMB()
        let recordedPeakMB = peakLock.withLock { peak -> Double in
            if finalSample > peak { peak = finalSample }
            return peak
        }

        print("BoundedMemoryExportTests before=\(String(format: "%.1f", beforeExportMB)) MB, peak=\(String(format: "%.1f", recordedPeakMB)) MB, after=\(String(format: "%.1f", finalSample)) MB")
        XCTAssertLessThan(recordedPeakMB, 420.0, "Peak phys_footprint \(recordedPeakMB) MB exceeded 420 MB ceiling")

        let meta = try await PhotoLibrarySaver.inspectExportedVideo(at: output.videoURL)
        XCTAssertEqual(meta.width % 16, 0, "Output width \(meta.width) must be divisible by 16")
        XCTAssertEqual(meta.height % 16, 0, "Output height \(meta.height) must be divisible by 16")
        XCTAssertGreaterThan(meta.nominalFrameRate, 55.0)
        XCTAssertEqual(meta.colorPrimaries, kCVImageBufferColorPrimaries_P3_D65 as String)
        XCTAssertGreaterThan(meta.fileSizeBytes, 0)
        XCTAssertGreaterThanOrEqual(output.completedSegmentCount, 3)

        // Verify checkpoint directory cleaned to 0 bytes after completion
        let remainingCheckpointSize = CheckpointStore.loadLatestCheckpoint()
        XCTAssertNil(remainingCheckpointSize, "Completed export must clean up checkpoint metadata")
    }

    func testBackgroundSuspensionAtPhoto60SavesTwoSegmentsAndResumesCleanlyTo100() async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("ChopResumeTest_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: workDir)
            CheckpointStore.clearAllExportCheckpoints()
            GPUExecutionGate.shared.handleWillEnterForeground()
        }

        let imgA = workDir.appendingPathComponent("a.jpg")
        let imgB = workDir.appendingPathComponent("b.jpg")
        try MemoryAndSpeedProbe.writeSynthetic48MPImageSync(to: imgA, shiftX: 0, shiftY: 0, width: 640, height: 480)
        try MemoryAndSpeedProbe.writeSynthetic48MPImageSync(to: imgB, shiftX: 20, shiftY: 12, width: 640, height: 480)

        // 101 source frames -> 100 consecutive pairs = 4 segments of 25 pairs
        let baseDate = Date(timeIntervalSince1970: 1_766_800_000)
        let items: [FrameSourceItem] = (0..<101).map { idx in
            let ts = baseDate.timeIntervalSince1970 + Double(idx) * 0.10
            return FrameSourceItem(
                id: "resume_\(idx)",
                kind: .stagedFile(url: idx % 2 == 0 ? imgA : imgB),
                creationDate: Date(timeIntervalSince1970: ts),
                exactTimestamp: ts,
                originalFilename: String(format: "R_%04d.JPG", idx),
                pickerOrderIndex: idx,
                pixelWidth: 640,
                pixelHeight: 480,
                isBurstMember: true
            )
        }

        var config = ExportConfiguration()
        config.quality = .standard
        config.aspectRatio = .classic4x3
        config.smoothInterpolation = false
        config.speed = .double
        config.loopStyle = .forward
        config.trimStartIndex = 0
        config.trimEndIndex = items.count - 1

        let expectedPlan = try TimelineSequenceBuilder.build(items: items, configuration: config, forExport: true)

        let triggeredLock = OSAllocatedUnfairLock<Bool>(initialState: false)

        let exporter1 = SegmentedVideoExporter()
        var savedCheckpoint: ExportCheckpoint?

        do {
            _ = try await exporter1.export(
                items: items,
                configuration: config,
                resumeCheckpoint: nil,
                onProgress: { update in
                    let shouldTrigger = triggeredLock.withLock { triggered -> Bool in
                        guard !triggered && update.completedPairs >= 55 else { return false }
                        triggered = true
                        return true
                    }

                    if shouldTrigger {
                        GPUExecutionGate.shared.handleDidEnterBackground()
                    }
                }
            )
            XCTFail("Expected export to pause safely when entering background at photo 60/100")
        } catch let SegmentedExportError.pausedForBackground(checkpoint) {
            savedCheckpoint = checkpoint
        }

        let checkpoint = try XCTUnwrap(savedCheckpoint)
        XCTAssertEqual(checkpoint.completedSegmentNames.count, 2, "First 2 segments (50 pairs) must be preserved")
        XCTAssertEqual(checkpoint.nextPairIndex, 50, "Must resume cleanly at pair 50 (photo 51)")

        // Return to foreground and finish the remaining 50 pairs
        GPUExecutionGate.shared.handleWillEnterForeground()

        let exporter2 = SegmentedVideoExporter()
        let finalOutput = try await exporter2.export(
            items: items,
            configuration: config,
            resumeCheckpoint: checkpoint,
            onProgress: { _ in }
        )
        defer { try? fm.removeItem(at: finalOutput.videoURL) }

        XCTAssertEqual(finalOutput.completedSegmentCount, 4)
        XCTAssertEqual(Int(finalOutput.totalWrittenFrames), expectedPlan.totalFrameCount)

        let meta = try await PhotoLibrarySaver.inspectExportedVideo(at: finalOutput.videoURL)
        XCTAssertEqual(meta.durationSeconds, expectedPlan.durationSeconds, accuracy: 0.10)
        XCTAssertNil(CheckpointStore.loadLatestCheckpoint())
    }
}
