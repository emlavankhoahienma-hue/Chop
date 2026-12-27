import XCTest
import Foundation
import os
@testable import Chop

final class PerformanceBaselineTests: XCTestCase {

    func testMeasurePerStagePipelineTimings48MPTo4K() async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("ChopPerfBench_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: workDir)
            CheckpointStore.clearAllExportCheckpoints()
        }

        // Generate 4 distinct 48MP Display P3 HEIC templates with real motion shifts
        var templateURLs: [URL] = []
        for idx in 0..<4 {
            let url = workDir.appendingPathComponent("perf_48mp_\(idx).heic")
            try MemoryAndSpeedProbe.writeSynthetic48MPImageSync(
                to: url,
                shiftX: idx * 140,
                shiftY: idx * 90,
                width: 8064,
                height: 6048
            )
            templateURLs.append(url)
        }

        try? await Task.sleep(for: .milliseconds(200))
        let baseDate = Date(timeIntervalSince1970: 1_766_800_000)
        let frameCount = 28 // > 25 pairs so segmentation + passthrough stitch are also measured
        let items: [FrameSourceItem] = (0..<frameCount).map { i in
            let ts = baseDate.timeIntervalSince1970 + Double(i) * 0.10
            return FrameSourceItem(
                id: "perf_\(i)",
                kind: .stagedFile(url: templateURLs[i % templateURLs.count]),
                creationDate: Date(timeIntervalSince1970: ts),
                exactTimestamp: ts,
                originalFilename: String(format: "PERF_%04d.HEIC", i),
                pickerOrderIndex: i,
                pixelWidth: 8064,
                pixelHeight: 6048,
                isBurstMember: true
            )
        }

        // Benchmark A: 4K60 with smooth Optical Flow ON
        var smoothConfig = ExportConfiguration()
        smoothConfig.quality = .high
        smoothConfig.aspectRatio = .original
        smoothConfig.smoothInterpolation = true
        smoothConfig.speed = .normal
        smoothConfig.loopStyle = .forward
        smoothConfig.trimStartIndex = 0
        smoothConfig.trimEndIndex = frameCount - 1

        let peakSmoothLock = OSAllocatedUnfairLock<Double>(initialState: MemoryAndSpeedProbe.currentFootprintMB())
        let exporterA = SegmentedVideoExporter()
        let outSmooth = try await exporterA.export(
            items: items,
            configuration: smoothConfig,
            resumeCheckpoint: nil,
            onProgress: { _ in
                let mb = MemoryAndSpeedProbe.currentFootprintMB()
                peakSmoothLock.withLock { peak in
                    if mb > peak { peak = mb }
                }
            }
        )
        defer { try? fm.removeItem(at: outSmooth.videoURL) }

        let peakSmoothMB = peakSmoothLock.withLock { $0 }

        let s = outSmooth.stageTimings
        print(String(
            format: "PERF_BENCH_SMOOTH frames=%d out=%dx%d total=%.1fms decode=%.1fms flow=%.1fms warp=%.1fms encode=%.1fms stitch=%.1fms peakRAM=%.1fMB",
            frameCount, outSmooth.outputWidth, outSmooth.outputHeight,
            s.totalMs, s.decodeMs, s.opticalFlowMs, s.metalWarpMs, s.encodeAppendMs, s.stitchMs, peakSmoothMB
        ))
        XCTAssertLessThan(peakSmoothMB, 420.0)
        XCTAssertGreaterThan(outSmooth.totalWrittenFrames, 120)

        // Benchmark B: 4K60 with smooth OFF (isolates Decode + Encode throughput)
        var rawConfig = smoothConfig
        rawConfig.smoothInterpolation = false
        let exporterB = SegmentedVideoExporter()
        let outRaw = try await exporterB.export(
            items: items,
            configuration: rawConfig,
            resumeCheckpoint: nil,
            onProgress: { _ in }
        )
        defer { try? fm.removeItem(at: outRaw.videoURL) }

        let r = outRaw.stageTimings
        print(String(
            format: "PERF_BENCH_RAW frames=%d out=%dx%d total=%.1fms decode=%.1fms encode=%.1fms stitch=%.1fms",
            frameCount, outRaw.outputWidth, outRaw.outputHeight,
            r.totalMs, r.decodeMs, r.encodeAppendMs, r.stitchMs
        ))
        XCTAssertGreaterThan(outRaw.totalWrittenFrames, 120)
    }
}
