import Foundation
import CoreVideo
import Metal
import Vision
import os

struct FlowWarpUniforms {
    var alpha: Float
    var flowWidth: Float
    var flowHeight: Float
    var flowYSign: Float
    var diagonalPixels: Float
    var refScale720: Float
    var disableWarp: UInt32
    var pad0: UInt32 = 0
}

struct OpticalFlowPairResult {
    let flow01: CVPixelBuffer?
    let flow10: CVPixelBuffer?
    let sceneCutTriggered: Bool
    let sceneDifference: Float
    let meanMotionRatio: Float
    let flowWidth: Int
    let flowHeight: Int
}

enum OpticalFlowError: LocalizedError, Sendable {
    case metalSetupFailed
    case visionFlowFailed
    case textureCreationFailed

    var errorDescription: String? {
        switch self {
        case .metalSetupFailed:
            return "Không khởi tạo được pipeline xử lý đồ họa."
        case .visionFlowFailed:
            return "Không phân tích được chuyển động giữa hai khung hình."
        case .textureCreationFailed:
            return "Không ánh xạ được bộ đệm ảnh sang Metal."
        }
    }
}

final class OpticalFlowEngine: @unchecked Sendable {
    static let defaultMaxAnalysisLongEdge: Int = 1280
    static let sceneCutL1Threshold: Float = 0.32
    static let maxMeanFlowDiagonalRatio: Float = 0.12

    // Vision VNGenerateOpticalFlowRequest returns top-left image-space pixel shifts (+dx right, +dy down)
    static let flowYAxisSign: Float = 1.0
    private static let rev2SupportedLock = OSAllocatedUnfairLock(initialState: true)

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let warpPipelineState: MTLComputePipelineState
    private var textureCache: CVMetalTextureCache
    private let decoder: ImageDownsampleDecoder
    private let gate: GPUExecutionGate

    private var flowInputPool: PixelBufferPoolBox?
    private var flowPoolSize: (Int, Int) = (0, 0)

    init(
        device: MTLDevice? = MTLCreateSystemDefaultDevice(),
        decoder: ImageDownsampleDecoder? = nil,
        gate: GPUExecutionGate = .shared
    ) throws {
        guard let device, let queue = device.makeCommandQueue() else {
            throw OpticalFlowError.metalSetupFailed
        }
        guard let library = device.makeDefaultLibrary(),
              let kernel = library.makeFunction(name: "bidirectionalWarp") else {
            throw OpticalFlowError.metalSetupFailed
        }

        var cache: CVMetalTextureCache?
        let status = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        guard status == kCVReturnSuccess, let textureCache = cache else {
            throw OpticalFlowError.metalSetupFailed
        }

        self.device = device
        self.commandQueue = queue
        self.warpPipelineState = try device.makeComputePipelineState(function: kernel)
        self.textureCache = textureCache
        self.decoder = decoder ?? ImageDownsampleDecoder(device: device)
        self.gate = gate
    }

    func prepareFlowInputSync(
        from frame: CVPixelBuffer,
        maxAnalysisLongEdge: Int = OpticalFlowEngine.defaultMaxAnalysisLongEdge
    ) throws -> CVPixelBuffer {
        try gate.checkPermitted()
        return try autoreleasepool {
            let srcW = CVPixelBufferGetWidth(frame)
            let srcH = CVPixelBufferGetHeight(frame)
            let (analysisW, analysisH) = Self.analysisDimensions(
                sourceWidth: srcW,
                sourceHeight: srcH,
                maxLongEdge: maxAnalysisLongEdge
            )
            if analysisW == srcW && analysisH == srcH {
                return frame
            }
            let pool = try ensureFlowInputPool(width: analysisW, height: analysisH)
            let downscaled = try pool.dequeueBuffer()
            decoder.downsampleForFlowSync(source: frame, into: downscaled)
            return downscaled
        }
    }

    func computeFlowPairFromDownscaledSync(
        inputA: CVPixelBuffer,
        inputB: CVPixelBuffer,
        accuracy: VNGenerateOpticalFlowRequest.ComputationAccuracy = .medium
    ) throws -> OpticalFlowPairResult {
        try gate.checkPermitted()

        return try autoreleasepool {
            let analysisW = CVPixelBufferGetWidth(inputA)
            let analysisH = CVPixelBufferGetHeight(inputA)

            // Fast O(1) strided scene-cut & static-frame gate on already-downscaled buffers (~0.1ms)
            let sceneDiff = decoder.computeSceneDifferenceFastSync(frameA: inputA, frameB: inputB)
            if sceneDiff > Self.sceneCutL1Threshold || sceneDiff < 0.0012 {
                return OpticalFlowPairResult(
                    flow01: nil,
                    flow10: nil,
                    sceneCutTriggered: true,
                    sceneDifference: sceneDiff,
                    meanMotionRatio: 0,
                    flowWidth: analysisW,
                    flowHeight: analysisH
                )
            }

            try gate.checkPermitted()
            let flow01 = try runSingleOpticalFlowSync(from: inputA, to: inputB, accuracy: accuracy)
            try gate.checkPermitted()
            let flow10 = try runSingleOpticalFlowSync(from: inputB, to: inputA, accuracy: accuracy)

            let flowW = CVPixelBufferGetWidth(flow01)
            let flowH = CVPixelBufferGetHeight(flow01)
            let diagonal = sqrt(Float(flowW * flowW + flowH * flowH))
            let meanMag = Self.measureMeanFlowMagnitude(flow01)
            let meanRatio = meanMag / max(1.0, diagonal)

            if meanRatio > Self.maxMeanFlowDiagonalRatio {
                return OpticalFlowPairResult(
                    flow01: nil,
                    flow10: nil,
                    sceneCutTriggered: true,
                    sceneDifference: sceneDiff,
                    meanMotionRatio: meanRatio,
                    flowWidth: flowW,
                    flowHeight: flowH
                )
            }

            return OpticalFlowPairResult(
                flow01: flow01,
                flow10: flow10,
                sceneCutTriggered: false,
                sceneDifference: sceneDiff,
                meanMotionRatio: meanRatio,
                flowWidth: flowW,
                flowHeight: flowH
            )
        }
    }

    func computeFlowPairSync(
        frameA: CVPixelBuffer,
        frameB: CVPixelBuffer,
        accuracy: VNGenerateOpticalFlowRequest.ComputationAccuracy = .medium,
        maxAnalysisLongEdge: Int = OpticalFlowEngine.defaultMaxAnalysisLongEdge
    ) throws -> OpticalFlowPairResult {
        let inputA = try prepareFlowInputSync(from: frameA, maxAnalysisLongEdge: maxAnalysisLongEdge)
        let inputB = try prepareFlowInputSync(from: frameB, maxAnalysisLongEdge: maxAnalysisLongEdge)
        return try computeFlowPairFromDownscaledSync(inputA: inputA, inputB: inputB, accuracy: accuracy)
    }

    func warpFrameSync(
        frameA: CVPixelBuffer,
        frameB: CVPixelBuffer,
        flowResult: OpticalFlowPairResult,
        alpha: Float,
        into outputPixelBuffer: CVPixelBuffer,
        flushTextureCache: Bool = true
    ) throws {
        try gate.checkPermitted()

        try autoreleasepool {
            guard let texA = makeTexture(from: frameA, pixelFormat: .bgra8Unorm),
                  let texB = makeTexture(from: frameB, pixelFormat: .bgra8Unorm),
                  let texOut = makeTexture(from: outputPixelBuffer, pixelFormat: .bgra8Unorm) else {
                throw OpticalFlowError.textureCreationFailed
            }

            let disableWarp: UInt32
            let texFlow01: MTLTexture
            let texFlow10: MTLTexture
            let flowW: Int
            let flowH: Int

            if !flowResult.sceneCutTriggered,
               let f01 = flowResult.flow01,
               let f10 = flowResult.flow10,
               let tf01 = makeTexture(from: f01, pixelFormat: .rg16Float),
               let tf10 = makeTexture(from: f10, pixelFormat: .rg16Float) {
                disableWarp = 0
                texFlow01 = tf01
                texFlow10 = tf10
                flowW = CVPixelBufferGetWidth(f01)
                flowH = CVPixelBufferGetHeight(f01)
            } else {
                disableWarp = 1
                texFlow01 = texA
                texFlow10 = texB
                flowW = max(1, flowResult.flowWidth)
                flowH = max(1, flowResult.flowHeight)
            }

            let diagonal = sqrt(Float(flowW * flowW + flowH * flowH))
            let refScale720 = min(1.0, 1280.0 / Float(max(1, max(flowW, flowH))))

            var uniforms = FlowWarpUniforms(
                alpha: alpha,
                flowWidth: Float(flowW),
                flowHeight: Float(flowH),
                flowYSign: Self.flowYAxisSign,
                diagonalPixels: diagonal,
                refScale720: refScale720,
                disableWarp: disableWarp
            )

            try gate.performMetalWork(on: commandQueue) { commandBuffer in
                guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
                    throw OpticalFlowError.metalSetupFailed
                }
                encoder.setComputePipelineState(warpPipelineState)
                encoder.setTexture(texA, index: 0)
                encoder.setTexture(texB, index: 1)
                encoder.setTexture(texFlow01, index: 2)
                encoder.setTexture(texFlow10, index: 3)
                encoder.setTexture(texOut, index: 4)
                encoder.setBytes(&uniforms, length: MemoryLayout<FlowWarpUniforms>.stride, index: 0)

                let width = texOut.width
                let height = texOut.height
                let w = warpPipelineState.threadExecutionWidth
                let h = max(1, warpPipelineState.maxTotalThreadsPerThreadgroup / w)
                let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
                let threadsPerGrid = MTLSize(width: width, height: height, depth: 1)

                if device.supportsFamily(.apple4) {
                    encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerGroup)
                } else {
                    let groups = MTLSize(
                        width: (width + w - 1) / w,
                        height: (height + h - 1) / h,
                        depth: 1
                    )
                    encoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
                }
                encoder.endEncoding()
            }

            ImageDownsampleDecoder.attachDisplayP3ColorSpace(to: outputPixelBuffer)
            if flushTextureCache {
                CVMetalTextureCacheFlush(textureCache, 0)
            }
        }
    }

    func flushTextureCache() {
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    func flushCaches() {
        flowInputPool?.flush()
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    static func sampleFlowVector(in flowBuffer: CVPixelBuffer, x: Int, y: Int) -> SIMD2<Float> {
        CVPixelBufferLockBaseAddress(flowBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(flowBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(flowBuffer)
        let height = CVPixelBufferGetHeight(flowBuffer)
        guard let base = CVPixelBufferGetBaseAddress(flowBuffer),
              x >= 0, x < width, y >= 0, y < height else {
            return .zero
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(flowBuffer)
        let rowPtr = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt16.self)
        let dx = halfToFloat(rowPtr[x * 2])
        let dy = halfToFloat(rowPtr[x * 2 + 1])
        return SIMD2<Float>(dx, dy)
    }

    private func runSingleOpticalFlowSync(
        from source: CVPixelBuffer,
        to target: CVPixelBuffer,
        accuracy: VNGenerateOpticalFlowRequest.ComputationAccuracy
    ) throws -> CVPixelBuffer {
        func execute(revision: Int) throws -> CVPixelBuffer {
            let request = VNGenerateOpticalFlowRequest(
                targetedCVPixelBuffer: target,
                orientation: .up,
                options: [:]
            )
            request.revision = revision
            request.computationAccuracy = accuracy
            request.outputPixelFormat = kCVPixelFormatType_TwoComponent16Half

            let handler = VNImageRequestHandler(cvPixelBuffer: source, orientation: .up, options: [:])
            try handler.perform([request])

            guard let observation = request.results?.first as? VNPixelBufferObservation else {
                throw OpticalFlowError.visionFlowFailed
            }
            return observation.pixelBuffer
        }

        // Prefer ML Revision 2 on real devices; cache fallback to Revision 1 if Espresso weights are absent (e.g. Simulator)
        if Self.rev2SupportedLock.withLock({ $0 }) {
            do {
                return try execute(revision: VNGenerateOpticalFlowRequestRevision2)
            } catch {
                let fallback = try execute(revision: VNGenerateOpticalFlowRequestRevision1)
                Self.rev2SupportedLock.withLock { $0 = false }
                return fallback
            }
        }
        return try execute(revision: VNGenerateOpticalFlowRequestRevision1)
    }

    private func ensureFlowInputPool(width: Int, height: Int) throws -> PixelBufferPoolBox {
        if let existing = flowInputPool, flowPoolSize == (width, height) {
            return existing
        }
        let pool = try PixelBufferPoolBox(width: width, height: height, pixelFormat: kCVPixelFormatType_32BGRA, capacity: 4)
        flowInputPool = pool
        flowPoolSize = (width, height)
        return pool
    }

    private func makeTexture(from pixelBuffer: CVPixelBuffer, pixelFormat: MTLPixelFormat) -> MTLTexture? {
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        var cvTexture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            textureCache,
            pixelBuffer,
            nil,
            pixelFormat,
            width,
            height,
            0,
            &cvTexture
        )
        guard status == kCVReturnSuccess, let cvTexture else { return nil }
        return CVMetalTextureGetTexture(cvTexture)
    }

    static func analysisDimensions(sourceWidth: Int, sourceHeight: Int, maxLongEdge: Int) -> (Int, Int) {
        let longEdge = max(sourceWidth, sourceHeight)
        if longEdge <= maxLongEdge {
            return (max(2, (sourceWidth / 2) * 2), max(2, (sourceHeight / 2) * 2))
        }
        let scale = Double(maxLongEdge) / Double(longEdge)
        let w = max(64, (Int((Double(sourceWidth) * scale).rounded()) / 2) * 2)
        let h = max(64, (Int((Double(sourceHeight) * scale).rounded()) / 2) * 2)
        return (w, h)
    }

    private static func measureMeanFlowMagnitude(_ flowBuffer: CVPixelBuffer) -> Float {
        CVPixelBufferLockBaseAddress(flowBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(flowBuffer, .readOnly) }

        guard let base = CVPixelBufferGetBaseAddress(flowBuffer) else { return 0 }
        let width = CVPixelBufferGetWidth(flowBuffer)
        let height = CVPixelBufferGetHeight(flowBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(flowBuffer)
        let step = 4

        var sum: Double = 0
        var count: Int = 0
        var y = 0
        while y < height {
            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt16.self)
            var x = 0
            while x < width {
                let dx = Double(halfToFloat(row[x * 2]))
                let dy = Double(halfToFloat(row[x * 2 + 1]))
                if dx.isFinite && dy.isFinite {
                    sum += hypot(dx, dy)
                    count += 1
                }
                x += step
            }
            y += step
        }
        guard count > 0 else { return 0 }
        return Float(sum / Double(count))
    }

    private static func halfToFloat(_ h: UInt16) -> Float {
        let sign = UInt32((h >> 15) & 0x1)
        let exp = UInt32((h >> 10) & 0x1F)
        let mant = UInt32(h & 0x03FF)
        let bits: UInt32
        if exp == 0 {
            if mant == 0 {
                bits = sign << 31
            } else {
                var m = mant
                var e: UInt32 = 127 - 14
                while (m & 0x0400) == 0 {
                    m <<= 1
                    e -= 1
                }
                m &= 0x03FF
                bits = (sign << 31) | (e << 23) | (m << 13)
            }
        } else if exp == 31 {
            bits = (sign << 31) | (0xFF << 23) | (mant << 13)
        } else {
            bits = (sign << 31) | ((exp + (127 - 15)) << 23) | (mant << 13)
        }
        return Float(bitPattern: bits)
    }
}
