import Foundation
import CoreGraphics
import CoreImage
import CoreVideo
import ImageIO
import Metal
import Photos

enum ImageDecodeError: LocalizedError, Sendable {
    case invalidImageSource
    case thumbnailCreationFailed
    case pixelBufferAllocationFailed
    case photoAssetMissing

    var errorDescription: String? {
        switch self {
        case .invalidImageSource:
            return "Không đọc được dữ liệu ảnh."
        case .thumbnailCreationFailed:
            return "Không giải mã được khung hình từ ảnh nguồn."
        case .pixelBufferAllocationFailed:
            return "Không cấp phát được bộ đệm khung hình."
        case .photoAssetMissing:
            return "Ảnh gốc không còn tồn tại trong Thư viện Ảnh."
        }
    }
}

final class PixelBufferPoolBox: @unchecked Sendable {
    let pool: CVPixelBufferPool
    let width: Int
    let height: Int
    let pixelFormat: OSType

    init(width: Int, height: Int, pixelFormat: OSType = kCVPixelFormatType_32BGRA, capacity: Int = 4) throws {
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat

        let poolAttributes: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: max(1, capacity),
            kCVPixelBufferPoolMaximumBufferAgeKey: 0
        ]
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]

        var createdPool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            poolAttributes as CFDictionary,
            pixelAttributes as CFDictionary,
            &createdPool
        )
        guard status == kCVReturnSuccess, let pool = createdPool else {
            throw ImageDecodeError.pixelBufferAllocationFailed
        }
        self.pool = pool
    }

    func dequeueBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        guard status == kCVReturnSuccess, let pixelBuffer = buffer else {
            throw ImageDecodeError.pixelBufferAllocationFailed
        }
        ImageDownsampleDecoder.attachDisplayP3ColorSpace(to: pixelBuffer)
        return pixelBuffer
    }

    func flush() {
        CVPixelBufferPoolFlush(pool, .excessBuffers)
    }
}

final class ImageDownsampleDecoder: @unchecked Sendable {
    static let displayP3ColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()

    let metalDevice: MTLDevice?
    let ciContext: CIContext

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice(), use16BitWorkingFormat: Bool = false) {
        self.metalDevice = device
        let options: [CIContextOption: Any] = [
            .workingColorSpace: Self.displayP3ColorSpace,
            .cacheIntermediates: false,
            .workingFormat: use16BitWorkingFormat ? CIFormat.RGBAh : CIFormat.RGBA8
        ]
        if let device {
            self.ciContext = CIContext(mtlDevice: device, options: options)
        } else {
            self.ciContext = CIContext(options: options)
        }
    }

    func clearCaches() {
        ciContext.clearCaches()
    }

    static func attachDisplayP3ColorSpace(to pixelBuffer: CVPixelBuffer) {
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_P3_D65,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferTransferFunctionKey,
            kCVImageBufferTransferFunction_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            pixelBuffer,
            kCVImageBufferCGColorSpaceKey,
            Self.displayP3ColorSpace,
            .shouldPropagate
        )
    }

    func decodeItem(
        _ item: FrameSourceItem,
        assetCache: [String: PHAsset],
        targetSize: CGSize,
        aspectFill: Bool,
        into pixelBuffer: CVPixelBuffer
    ) async throws {
        if let url = item.stagedFileURL {
            try decodeURLSync(url: url, targetSize: targetSize, aspectFill: aspectFill, into: pixelBuffer)
            return
        }

        guard let localID = item.localIdentifier else {
            throw ImageDecodeError.photoAssetMissing
        }
        let asset = assetCache[localID]
            ?? PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject
        guard let asset else {
            throw ImageDecodeError.photoAssetMissing
        }

        if let localURL = await resolveOriginalURL(for: asset) {
            try decodeURLSync(url: localURL, targetSize: targetSize, aspectFill: aspectFill, into: pixelBuffer)
            return
        }

        let imageData = try await requestImageDataFallback(for: asset)
        try decodeDataSync(data: imageData, targetSize: targetSize, aspectFill: aspectFill, into: pixelBuffer)
    }

    func decodeURLSync(
        url: URL,
        targetSize: CGSize,
        aspectFill: Bool,
        into pixelBuffer: CVPixelBuffer
    ) throws {
        try autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                throw ImageDecodeError.invalidImageSource
            }
            try decodeImageSourceSync(source, targetSize: targetSize, aspectFill: aspectFill, into: pixelBuffer)
        }
    }

    func decodeDataSync(
        data: Data,
        targetSize: CGSize,
        aspectFill: Bool,
        into pixelBuffer: CVPixelBuffer
    ) throws {
        try autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
                throw ImageDecodeError.invalidImageSource
            }
            try decodeImageSourceSync(source, targetSize: targetSize, aspectFill: aspectFill, into: pixelBuffer)
        }
    }

    func downsampleForFlowSync(source: CVPixelBuffer, into destination: CVPixelBuffer) {
        autoreleasepool {
            let srcW = CGFloat(CVPixelBufferGetWidth(source))
            let srcH = CGFloat(CVPixelBufferGetHeight(source))
            let dstW = CGFloat(CVPixelBufferGetWidth(destination))
            let dstH = CGFloat(CVPixelBufferGetHeight(destination))

            let image = CIImage(cvPixelBuffer: source)
            let sx = dstW / max(1, srcW)
            let sy = dstH / max(1, srcH)
            let scaled = image.transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            let targetRect = CGRect(x: 0, y: 0, width: dstW, height: dstH)
            ciContext.render(scaled, to: destination, bounds: targetRect, colorSpace: Self.displayP3ColorSpace)
            Self.attachDisplayP3ColorSpace(to: destination)
        }
    }

    /// Computes normalized mean L1 luma difference in [0, 1] at 64x64 for Tier-1 scene-cut detection.
    func computeSceneDifference64x64Sync(frameA: CVPixelBuffer, frameB: CVPixelBuffer) -> Float {
        autoreleasepool {
            let dim = 64
            let byteCount = dim * dim * 4
            var bufA = [UInt8](repeating: 0, count: byteCount)
            var bufB = [UInt8](repeating: 0, count: byteCount)

            let rect = CGRect(x: 0, y: 0, width: dim, height: dim)
            let imgA = CIImage(cvPixelBuffer: frameA)
            let imgB = CIImage(cvPixelBuffer: frameB)

            let scaleA = CGAffineTransform(
                scaleX: CGFloat(dim) / max(1, imgA.extent.width),
                y: CGFloat(dim) / max(1, imgA.extent.height)
            )
            let scaleB = CGAffineTransform(
                scaleX: CGFloat(dim) / max(1, imgB.extent.width),
                y: CGFloat(dim) / max(1, imgB.extent.height)
            )

            bufA.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress {
                    ciContext.render(
                        imgA.transformed(by: scaleA),
                        toBitmap: base,
                        rowBytes: dim * 4,
                        bounds: rect,
                        format: .RGBA8,
                        colorSpace: Self.displayP3ColorSpace
                    )
                }
            }
            bufB.withUnsafeMutableBytes { ptr in
                if let base = ptr.baseAddress {
                    ciContext.render(
                        imgB.transformed(by: scaleB),
                        toBitmap: base,
                        rowBytes: dim * 4,
                        bounds: rect,
                        format: .RGBA8,
                        colorSpace: Self.displayP3ColorSpace
                    )
                }
            }

            var totalDiff: Double = 0
            let pixelCount = dim * dim
            for i in 0..<pixelCount {
                let offset = i * 4
                let lumaA = 0.2126 * Double(bufA[offset]) + 0.7152 * Double(bufA[offset + 1]) + 0.0722 * Double(bufA[offset + 2])
                let lumaB = 0.2126 * Double(bufB[offset]) + 0.7152 * Double(bufB[offset + 1]) + 0.0722 * Double(bufB[offset + 2])
                totalDiff += abs(lumaA - lumaB) / 255.0
            }
            return Float(totalDiff / Double(pixelCount))
        }
    }

    func renderPixelBuffer(_ source: CVPixelBuffer, to destination: CVPixelBuffer) {
        autoreleasepool {
            let dstW = CGFloat(CVPixelBufferGetWidth(destination))
            let dstH = CGFloat(CVPixelBufferGetHeight(destination))
            let rect = CGRect(x: 0, y: 0, width: dstW, height: dstH)
            let image = CIImage(cvPixelBuffer: source)
            ciContext.render(image, to: destination, bounds: rect, colorSpace: Self.displayP3ColorSpace)
            Self.attachDisplayP3ColorSpace(to: destination)
        }
    }

    private func decodeImageSourceSync(
        _ source: CGImageSource,
        targetSize: CGSize,
        aspectFill: Bool,
        into pixelBuffer: CVPixelBuffer
    ) throws {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawW = CGFloat((props?[kCGImagePropertyPixelWidth] as? Int) ?? Int(targetSize.width))
        let rawH = CGFloat((props?[kCGImagePropertyPixelHeight] as? Int) ?? Int(targetSize.height))
        let orientation = (props?[kCGImagePropertyOrientation] as? Int) ?? 1
        let swapsAxes = (orientation >= 5 && orientation <= 8)
        let orientedW = max(1, swapsAxes ? rawH : rawW)
        let orientedH = max(1, swapsAxes ? rawW : rawH)

        let maxThumbPixelSize: Int
        if aspectFill {
            let coverScale = max(targetSize.width / orientedW, targetSize.height / orientedH)
            let neededLong = ceil(max(orientedW, orientedH) * min(1.0, coverScale))
            maxThumbPixelSize = max(Int(max(targetSize.width, targetSize.height)), Int(neededLong))
        } else {
            maxThumbPixelSize = max(1, Int(ceil(max(targetSize.width, targetSize.height))))
        }

        var thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxThumbPixelSize,
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: false
        ]

        if let uti = CGImageSourceGetType(source) as String?, Self.supportsSubsampleUTI(uti) {
            let safeRatio = aspectFill
                ? min(orientedW / max(1, targetSize.width), orientedH / max(1, targetSize.height))
                : max(orientedW / max(1, targetSize.width), orientedH / max(1, targetSize.height))
            if safeRatio >= 4.0 {
                thumbOptions[kCGImageSourceSubsampleFactor] = 4
            } else if safeRatio >= 2.0 {
                thumbOptions[kCGImageSourceSubsampleFactor] = 2
            }
        }

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
            throw ImageDecodeError.thumbnailCreationFailed
        }

        let targetRect = CGRect(origin: .zero, size: targetSize)
        let ciImage = CIImage(cgImage: cgImage)
        let srcExtent = ciImage.extent
        let scaleX = targetSize.width / max(1, srcExtent.width)
        let scaleY = targetSize.height / max(1, srcExtent.height)
        let scale = aspectFill ? max(scaleX, scaleY) : min(scaleX, scaleY)

        let scaledW = srcExtent.width * scale
        let scaledH = srcExtent.height * scale
        let tx = (targetSize.width - scaledW) * 0.5 - srcExtent.origin.x * scale
        let ty = (targetSize.height - scaledH) * 0.5 - srcExtent.origin.y * scale

        let transformed = ciImage
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale).concatenating(CGAffineTransform(translationX: tx, y: ty)))
            .cropped(to: targetRect)

        let background = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: targetRect)
        let composited = transformed.composited(over: background)

        ciContext.render(
            composited,
            to: pixelBuffer,
            bounds: targetRect,
            colorSpace: Self.displayP3ColorSpace
        )
        Self.attachDisplayP3ColorSpace(to: pixelBuffer)
    }

    private static func supportsSubsampleUTI(_ uti: String) -> Bool {
        let lower = uti.lowercased()
        return lower.contains("jpeg") ||
            lower.contains("heic") ||
            lower.contains("heif") ||
            lower.contains("tiff") ||
            lower.contains("png")
    }

    private func resolveOriginalURL(for asset: PHAsset) async -> URL? {
        await withCheckedContinuation { continuation in
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = false
            options.canHandleAdjustmentData = { _ in true }
            asset.requestContentEditingInput(with: options) { input, _ in
                continuation.resume(returning: input?.fullSizeImageURL)
            }
        }
    }

    private func requestImageDataFallback(for asset: PHAsset) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = false
            options.deliveryMode = .highQualityFormat
            options.version = .current

            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                if let error = info?[PHImageErrorKey] as? Error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let data else {
                    continuation.resume(throwing: ImageDecodeError.invalidImageSource)
                    return
                }
                continuation.resume(returning: data)
            }
        }
    }
}
