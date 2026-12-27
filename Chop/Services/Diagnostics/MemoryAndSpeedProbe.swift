import Foundation
import CoreGraphics
import Darwin
import ImageIO
import UniformTypeIdentifiers
import UIKit

struct BenchmarkReport: Sendable {
    let deviceModel: String
    let thermalStart: String
    let thermalEnd: String
    let sourcePhotoCount: Int
    let outputFrameCount: Int
    let elapsedSeconds: Double
    let msPerSourcePhoto: Double
    let outputFramesPerSecond: Double
    let baselineMemoryMB: Double
    let peakMemoryMB: Double
    let postCleanupMemoryMB: Double
    let outputWidth: Int
    let outputHeight: Int
    let stageTimings: StageTimingBreakdown

    var memoryDeltaAfterCleanupMB: Double {
        postCleanupMemoryMB - baselineMemoryMB
    }

    var formattedSummaryText: String {
        """
        Báo cáo tốc độ Chớp (200 ảnh 48MP → 4K 60fps)
        Thiết bị: \(deviceModel)
        Nhiệt độ: \(thermalStart) → \(thermalEnd)
        Kích thước: \(outputWidth)×\(outputHeight) (\(outputFrameCount) khung)
        Tổng thời gian: \(String(format: "%.1f giây", elapsedSeconds)) (\(String(format: "%.1f ms/ảnh · %.1f khung 4K/s", msPerSourcePhoto, outputFramesPerSecond)))
        Chi tiết: Giải mã \(String(format: "%.0f ms", stageTimings.decodeMs)) · Nội suy \(String(format: "%.0f ms", stageTimings.opticalFlowMs)) · Warp \(String(format: "%.0f ms", stageTimings.metalWarpMs)) · Ghép \(String(format: "%.0f ms", stageTimings.stitchMs))
        RAM nền: \(String(format: "%.1f MB", baselineMemoryMB)) · RAM đỉnh: \(String(format: "%.1f MB", peakMemoryMB)) · Sau dọn: \(String(format: "%.1f MB (%+.1f MB)", postCleanupMemoryMB, memoryDeltaAfterCleanupMB))
        """
    }
}

enum MemoryAndSpeedProbe {
    /// Measures true iOS Jetsam memory metric (`task_vm_info_data_t.phys_footprint`), capturing CVPixelBuffer/IOSurface/Metal.
    static func currentFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride
        )
        let result: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }

    static func currentFootprintMB() -> Double {
        Double(currentFootprintBytes()) / (1024.0 * 1024.0)
    }

    static func deviceModelIdentifier() -> String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        let identifier = mirror.children.reduce(into: "") { partial, element in
            guard let value = element.value as? Int8, value != 0 else { return }
            partial.append(String(UnicodeScalar(UInt8(value))))
        }
        return identifier.isEmpty ? UIDevice.current.model : identifier
    }

    static func thermalStateLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "Bình thường (Nominal)"
        case .fair: return "Ấm nhẹ (Fair)"
        case .serious: return "Nóng (Serious)"
        case .critical: return "Rất nóng (Critical)"
        @unknown default: return "Không xác định"
        }
    }

    /// Generates a synthetic 48MP (8064x6048) Display P3 HEIC/JPEG file using mmap so OS reclaims the buffer immediately.
    static func writeSynthetic48MPImageSync(
        to url: URL,
        shiftX: Int,
        shiftY: Int,
        width: Int = 8064,
        height: Int = 6048
    ) throws {
        try autoreleasepool {
            let bytesPerRow = width * 4
            let byteCount = bytesPerRow * height
            guard let rawPtr = mmap(nil, byteCount, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
                  rawPtr != MAP_FAILED else {
                throw ImageDecodeError.pixelBufferAllocationFailed
            }
            let region = MappedRegionBox(ptr: rawPtr, length: byteCount)

            let colorSpace = ImageDownsampleDecoder.displayP3ColorSpace
            let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue
            guard let ctx = CGContext(
                data: region.ptr,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else {
                throw ImageDecodeError.pixelBufferAllocationFailed
            }

            ctx.setFillColor(red: 0.14, green: 0.16, blue: 0.20, alpha: 1.0)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

            let sx = Double(width) / 8064.0
            let sy = Double(height) / 6048.0

            ctx.setFillColor(red: 0.22, green: 0.25, blue: 0.30, alpha: 1.0)
            let stripStep = max(24, Int((320.0 * sx).rounded()))
            let stripWidth = max(10, Int((120.0 * sx).rounded()))
            for strip in stride(from: 0, to: width, by: stripStep) {
                ctx.fill(CGRect(x: strip, y: 0, width: stripWidth, height: height))
            }

            ctx.setFillColor(red: 0.88, green: 0.32, blue: 0.22, alpha: 1.0)
            ctx.fill(CGRect(
                x: (2400.0 + Double(shiftX)) * sx,
                y: (1800.0 + Double(shiftY)) * sy,
                width: 1400.0 * sx,
                height: 1400.0 * sy
            ))

            ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.98, alpha: 1.0)
            ctx.fillEllipse(in: CGRect(
                x: (4200.0 + Double(shiftX * 2)) * sx,
                y: (2200.0 - Double(shiftY)) * sy,
                width: 900.0 * sx,
                height: 900.0 * sy
            ))

            let retainedBox = Unmanaged.passRetained(region).toOpaque()
            guard let provider = CGDataProvider(
                dataInfo: retainedBox,
                data: region.ptr,
                size: region.length,
                releaseData: { info, _, _ in
                    if let info {
                        Unmanaged<MappedRegionBox>.fromOpaque(info).release()
                    }
                }
            ) else {
                Unmanaged<MappedRegionBox>.fromOpaque(retainedBox).release()
                throw ImageDecodeError.thumbnailCreationFailed
            }

            guard let cgImage = CGImage(
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bitsPerPixel: 32,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                    provider: provider,
                    decode: nil,
                    shouldInterpolate: false,
                    intent: .defaultIntent
                  ) else {
                throw ImageDecodeError.thumbnailCreationFailed
            }

            let targetType: CFString = (url.pathExtension.lowercased() == "heic")
                ? UTType.heic.identifier as CFString
                : UTType.jpeg.identifier as CFString

            let dest: CGImageDestination
            if let primary = CGImageDestinationCreateWithURL(url as CFURL, targetType, 1, nil) {
                dest = primary
            } else if let fallback = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
                dest = fallback
            } else {
                throw ImageDecodeError.invalidImageSource
            }

            let options: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: 0.82
            ]
            CGImageDestinationAddImage(dest, cgImage, options as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw ImageDecodeError.invalidImageSource
            }
        }
    }

    static func runBuiltIn200x48MPBenchmark(
        onProgress: @escaping @Sendable (_ fraction: Double, _ status: String) -> Void
    ) async throws -> BenchmarkReport {
        let fm = FileManager.default
        let dir = CheckpointStore.benchmarkDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: dir)
            CheckpointStore.clearTemporaryMedia()
        }

        onProgress(0.02, "Đang tạo 4 mẫu ảnh 48MP Display P3...")
        var templateURLs: [URL] = []
        let shifts = [(0, 0), (160, 80), (320, 160), (480, 240)]
        for (idx, shift) in shifts.enumerated() {
            try Task.checkCancellation()
            let fileURL = dir.appendingPathComponent("bench_48mp_\(idx).heic")
            try writeSynthetic48MPImageSync(to: fileURL, shiftX: shift.0, shiftY: shift.1)
            templateURLs.append(fileURL)
            onProgress(0.02 + 0.08 * Double(idx + 1) / Double(shifts.count), "Đã tạo mẫu \(idx + 1)/4 (48MP)")
        }

        // Let temporary image creation memory settle before measuring baseline
        try? await Task.sleep(for: .milliseconds(150))
        let baselineMB = currentFootprintMB()
        let thermalStart = thermalStateLabel(ProcessInfo.processInfo.thermalState)

        let totalPhotos = 200
        let baseEpoch = Date().timeIntervalSince1970 - 30.0
        let items: [FrameSourceItem] = (0..<totalPhotos).map { i in
            let url = templateURLs[i % templateURLs.count]
            let ts = baseEpoch + Double(i) * 0.10
            return FrameSourceItem(
                id: "bench_\(i)",
                kind: .stagedFile(url: url),
                creationDate: Date(timeIntervalSince1970: ts),
                exactTimestamp: ts,
                originalFilename: String(format: "BENCH_%04d.HEIC", i),
                pickerOrderIndex: i,
                pixelWidth: 8064,
                pixelHeight: 6048,
                isBurstMember: true
            )
        }

        var config = ExportConfiguration()
        config.quality = .high
        config.aspectRatio = .original
        config.smoothInterpolation = true
        config.speed = .normal
        config.loopStyle = .forward
        config.trimStartIndex = 0
        config.trimEndIndex = totalPhotos - 1

        let peakBox = PeakMemoryTracker(initialMB: baselineMB)
        let samplerTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                peakBox.record(currentFootprintMB())
                try? await Task.sleep(for: .milliseconds(100))
            }
        }

        let clock = ContinuousClock()
        let startInstant = clock.now
        let exporter = SegmentedVideoExporter()
        let output: ExportJobOutput

        do {
            output = try await exporter.export(
                items: items,
                configuration: config,
                resumeCheckpoint: nil,
                onProgress: { update in
                    peakBox.record(currentFootprintMB())
                    let mapped = 0.10 + 0.88 * update.fractionCompleted
                    onProgress(mapped, "Đang đo \(update.completedPairs)/\(update.totalPairs) ảnh 48MP...")
                }
            )
        } catch {
            samplerTask.cancel()
            throw error
        }

        let duration = startInstant.duration(to: clock.now)
        samplerTask.cancel()

        let elapsedSeconds = Double(duration.components.seconds) +
            Double(duration.components.attoseconds) / 1e18

        try? fm.removeItem(at: output.videoURL)
        try? fm.removeItem(at: dir)
        try? await Task.sleep(for: .milliseconds(250))

        let postCleanupMB = currentFootprintMB()
        let thermalEnd = thermalStateLabel(ProcessInfo.processInfo.thermalState)
        onProgress(1.0, "Hoàn tất bài đo")

        let safeElapsed = max(0.001, elapsedSeconds)
        return BenchmarkReport(
            deviceModel: deviceModelIdentifier(),
            thermalStart: thermalStart,
            thermalEnd: thermalEnd,
            sourcePhotoCount: totalPhotos,
            outputFrameCount: Int(output.totalWrittenFrames),
            elapsedSeconds: elapsedSeconds,
            msPerSourcePhoto: (safeElapsed * 1000.0) / Double(totalPhotos),
            outputFramesPerSecond: Double(output.totalWrittenFrames) / safeElapsed,
            baselineMemoryMB: baselineMB,
            peakMemoryMB: peakBox.peakMB(),
            postCleanupMemoryMB: postCleanupMB,
            outputWidth: output.outputWidth,
            outputHeight: output.outputHeight,
            stageTimings: output.stageTimings
        )
    }
}

private final class MappedRegionBox {
    let ptr: UnsafeMutableRawPointer
    let length: Int

    init(ptr: UnsafeMutableRawPointer, length: Int) {
        self.ptr = ptr
        self.length = length
    }

    deinit {
        munmap(ptr, length)
    }
}

private final class PeakMemoryTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: Double

    init(initialMB: Double) {
        self.peak = initialMB
    }

    func record(_ mb: Double) {
        lock.lock()
        if mb > peak { peak = mb }
        lock.unlock()
    }

    func peakMB() -> Double {
        lock.lock()
        defer { lock.unlock() }
        return peak
    }
}
