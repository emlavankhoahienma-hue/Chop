import XCTest
import CoreVideo
import CoreGraphics
@testable import Chop

final class OpticalFlowCoordinateTests: XCTestCase {

    func testMovingSquareHalfwayInterpolationCentroidAndPSNR() throws {
        let engine = try OpticalFlowEngine()
        let pool = try PixelBufferPoolBox(width: 512, height: 512, capacity: 4)

        let frameA = try pool.dequeueBuffer()
        let frameB = try pool.dequeueBuffer()
        let groundTruth = try pool.dequeueBuffer()
        let interpolated = try pool.dequeueBuffer()

        drawSquare(in: frameA, topLeftX: 100, topLeftY: 100, size: 64)
        drawSquare(in: frameB, topLeftX: 120, topLeftY: 116, size: 64)
        drawSquare(in: groundTruth, topLeftX: 110, topLeftY: 108, size: 64)

        let flowResult = try engine.computeFlowPairSync(
            frameA: frameA,
            frameB: frameB,
            accuracy: .high,
            maxAnalysisLongEdge: 512
        )
        XCTAssertFalse(flowResult.sceneCutTriggered, "Smooth square translation should not trigger scene cut")

        if let f01 = flowResult.flow01 {
            let sample = OpticalFlowEngine.sampleFlowVector(in: f01, x: 132, y: 132)
            print("OpticalFlowCoordinateTests sampled flow01 at (132,132): dx=\(sample.x), dy=\(sample.y)")
        }

        try engine.warpFrameSync(
            frameA: frameA,
            frameB: frameB,
            flowResult: flowResult,
            alpha: 0.5,
            into: interpolated
        )

        let centroid = computeBrightCentroid(in: interpolated)
        let expectedCenterX = 110.0 + 31.5
        let expectedCenterY = 108.0 + 31.5
        let errX = abs(centroid.x - expectedCenterX)
        let errY = abs(centroid.y - expectedCenterY)
        let dist = hypot(errX, errY)

        let psnr = computePSNR(interpolated, groundTruth)
        print("OpticalFlowCoordinateTests centroid=(\(centroid.x), \(centroid.y)), expected=(\(expectedCenterX), \(expectedCenterY)), dist=\(dist)px, PSNR=\(psnr)dB")

        XCTAssertLessThanOrEqual(dist, 1.5, "Interpolated centroid error \(dist)px exceeds 1.5px (check Vision<->Metal Y sign)")
        XCTAssertGreaterThan(psnr, 30.0, "PSNR \(psnr)dB must exceed 30dB")
    }

    func testAbruptSceneCutDisablesWarpAndPreservesCrispSourceFrame() throws {
        let engine = try OpticalFlowEngine()
        let pool = try PixelBufferPoolBox(width: 512, height: 512, capacity: 3)

        let frameA = try pool.dequeueBuffer()
        let frameB = try pool.dequeueBuffer()
        let output = try pool.dequeueBuffer()

        drawHorizontalStripes(in: frameA)
        drawHighContrastCircle(in: frameB)

        let flowResult = try engine.computeFlowPairSync(
            frameA: frameA,
            frameB: frameB,
            accuracy: .medium,
            maxAnalysisLongEdge: 512
        )
        XCTAssertGreaterThan(flowResult.sceneDifference, OpticalFlowEngine.sceneCutL1Threshold)
        XCTAssertTrue(flowResult.sceneCutTriggered, "Distinct scene pair must trigger Tier-1 scene cut")

        try engine.warpFrameSync(
            frameA: frameA,
            frameB: frameB,
            flowResult: flowResult,
            alpha: 0.3,
            into: output
        )

        let psnrVsA = computePSNR(output, frameA)
        XCTAssertGreaterThan(psnrVsA, 50.0, "Scene cut at alpha=0.3 must fall back cleanly to crisp frameA")
    }

    private func drawSquare(in buffer: CVPixelBuffer, topLeftX: Int, topLeftY: Int, size: Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let inside = (x >= topLeftX && x < topLeftX + size && y >= topLeftY && y < topLeftY + size)
                let val: UInt8
                if inside {
                    // Symmetric 2D texture inside the bright square avoids aperture ambiguity while keeping exact center
                    let dx = abs(Double(x - topLeftX) - Double(size - 1) * 0.5)
                    let dy = abs(Double(y - topLeftY) - Double(size - 1) * 0.5)
                    let pattern = 205.0 + 35.0 * cos(dx * 0.45) * cos(dy * 0.45)
                    val = UInt8(max(165, min(245, Int(pattern.rounded()))))
                } else {
                    val = 20
                }
                let offset = x * 4
                row[offset] = val
                row[offset + 1] = val
                row[offset + 2] = val
                row[offset + 3] = 255
            }
        }
    }

    private func drawHorizontalStripes(in buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            let val: UInt8 = ((y / 16) % 2 == 0) ? 245 : 15
            for x in 0..<width {
                let offset = x * 4
                row[offset] = val
                row[offset + 1] = val
                row[offset + 2] = val
                row[offset + 3] = 255
            }
        }
    }

    private func drawHighContrastCircle(in buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let cx = Double(width) * 0.5
        let cy = Double(height) * 0.5
        let radiusSq = 180.0 * 180.0

        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let dx = Double(x) - cx
                let dy = Double(y) - cy
                let inside = (dx * dx + dy * dy) <= radiusSq
                let offset = x * 4
                row[offset] = inside ? 20 : 240
                row[offset + 1] = inside ? 20 : 240
                row[offset + 2] = inside ? 240 : 20
                row[offset + 3] = 255
            }
        }
    }

    private func computeBrightCentroid(in buffer: CVPixelBuffer) -> CGPoint {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return .zero }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)

        var sumX = 0.0
        var sumY = 0.0
        var weight = 0.0
        for y in 0..<height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let luma = Double(row[x * 4 + 1])
                if luma > 128.0 {
                    let w = luma - 20.0
                    sumX += Double(x) * w
                    sumY += Double(y) * w
                    weight += w
                }
            }
        }
        guard weight > 0 else { return .zero }
        return CGPoint(x: sumX / weight, y: sumY / weight)
    }

    private func computePSNR(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        guard let baseA = CVPixelBufferGetBaseAddress(a),
              let baseB = CVPixelBufferGetBaseAddress(b) else {
            return 0
        }
        let width = CVPixelBufferGetWidth(a)
        let height = CVPixelBufferGetHeight(a)
        let strideA = CVPixelBufferGetBytesPerRow(a)
        let strideB = CVPixelBufferGetBytesPerRow(b)

        var mse = 0.0
        for y in 0..<height {
            let rowA = baseA.advanced(by: y * strideA).assumingMemoryBound(to: UInt8.self)
            let rowB = baseB.advanced(by: y * strideB).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let off = x * 4
                for c in 0..<3 {
                    let diff = Double(rowA[off + c]) - Double(rowB[off + c])
                    mse += diff * diff
                }
            }
        }
        mse /= Double(width * height * 3)
        if mse <= 1e-9 { return 99.0 }
        return 10.0 * log10((255.0 * 255.0) / mse)
    }
}
