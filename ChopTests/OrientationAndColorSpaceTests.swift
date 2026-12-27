import XCTest
import CoreGraphics
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
@testable import Chop

final class OrientationAndColorSpaceTests: XCTestCase {

    func testAllEightExifOrientationsDecodeToUprightAsymmetricF() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChopOrientTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let dim = 128
        let uprightGrid = renderUprightLetterF(size: dim)

        let decoder = ImageDownsampleDecoder()
        let pool = try PixelBufferPoolBox(width: dim, height: dim, capacity: 2)

        // Decode orientation 1 as reference
        let refURL = tempDir.appendingPathComponent("orient_1.png")
        try writeOrientedPNG(pixels: uprightGrid, width: dim, height: dim, orientation: 1, to: refURL)
        let refBuffer = try pool.dequeueBuffer()
        try decoder.decodeURLSync(url: refURL, targetSize: CGSize(width: dim, height: dim), aspectFill: false, into: refBuffer)

        for orientation in 1...8 {
            let stored = inverseTransformPixels(upright: uprightGrid, size: dim, exifOrientation: orientation)
            let fileURL = tempDir.appendingPathComponent("orient_\(orientation).png")
            try writeOrientedPNG(pixels: stored, width: dim, height: dim, orientation: orientation, to: fileURL)

            let outBuffer = try pool.dequeueBuffer()
            try decoder.decodeURLSync(url: fileURL, targetSize: CGSize(width: dim, height: dim), aspectFill: false, into: outBuffer)

            let meanL1 = meanNormalizedL1Difference(outBuffer, refBuffer)
            XCTAssertLessThan(meanL1, 0.01, "EXIF orientation \(orientation) failed upright match (L1=\(meanL1))")

            let primaries = CVBufferCopyAttachment(outBuffer, kCVImageBufferColorPrimariesKey, nil) as? String
            XCTAssertEqual(primaries, kCVImageBufferColorPrimaries_P3_D65 as String)
        }
    }

    func testSRGBAndDisplayP3SourcesBothTagDisplayP3WithoutDistortion() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChopColorTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let srgbURL = tempDir.appendingPathComponent("portrait_srgb.png")
        let p3URL = tempDir.appendingPathComponent("landscape_p3.png")

        try writeSolidPNG(width: 240, height: 320, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, to: srgbURL)
        try writeSolidPNG(width: 320, height: 240, colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, to: p3URL)

        let decoder = ImageDownsampleDecoder()
        let pool = try PixelBufferPoolBox(width: 320, height: 240, capacity: 2)
        let bufA = try pool.dequeueBuffer()
        let bufB = try pool.dequeueBuffer()

        try decoder.decodeURLSync(url: srgbURL, targetSize: CGSize(width: 320, height: 240), aspectFill: false, into: bufA)
        try decoder.decodeURLSync(url: p3URL, targetSize: CGSize(width: 320, height: 240), aspectFill: false, into: bufB)

        let primA = CVBufferCopyAttachment(bufA, kCVImageBufferColorPrimariesKey, nil) as? String
        let primB = CVBufferCopyAttachment(bufB, kCVImageBufferColorPrimariesKey, nil) as? String
        XCTAssertEqual(primA, kCVImageBufferColorPrimaries_P3_D65 as String)
        XCTAssertEqual(primB, kCVImageBufferColorPrimaries_P3_D65 as String)

        // Portrait image fitted inside 320x240 landscape must leave black pillarbox bars on left/right edges
        let leftEdgeLuma = samplePixelLuma(in: bufA, x: 4, y: 120)
        let centerLuma = samplePixelLuma(in: bufA, x: 160, y: 120)
        XCTAssertLessThan(leftEdgeLuma, 5)
        XCTAssertGreaterThan(centerLuma, 80)
    }

    private func renderUprightLetterF(size: Int) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                let stem = (x >= 24 && x < 44 && y >= 16 && y < 112)
                let topBar = (x >= 24 && x < 104 && y >= 16 && y < 34)
                let midBar = (x >= 24 && x < 82 && y >= 54 && y < 70)
                let markerDot = (x >= 88 && x < 104 && y >= 92 && y < 108)
                pixels[y * size + x] = (stem || topBar || midBar || markerDot) ? 240 : 16
            }
        }
        return pixels
    }

    /// Generates raw stored pixels that, when transformed by `exifOrientation`, display identically to `upright`.
    private func inverseTransformPixels(upright: [UInt8], size: Int, exifOrientation: Int) -> [UInt8] {
        var stored = [UInt8](repeating: 0, count: size * size)
        let n = size - 1
        for sy in 0..<size {
            for sx in 0..<size {
                let (ux, uy): (Int, Int)
                switch exifOrientation {
                case 1: (ux, uy) = (sx, sy)
                case 2: (ux, uy) = (n - sx, sy)
                case 3: (ux, uy) = (n - sx, n - sy)
                case 4: (ux, uy) = (sx, n - sy)
                case 5: (ux, uy) = (sy, sx)
                case 6: (ux, uy) = (n - sy, sx)
                case 7: (ux, uy) = (n - sy, n - sx)
                case 8: (ux, uy) = (sy, n - sx)
                default: (ux, uy) = (sx, sy)
                }
                stored[sy * size + sx] = upright[uy * size + ux]
            }
        }
        return stored
    }

    private func writeOrientedPNG(pixels: [UInt8], width: Int, height: Int, orientation: Int, to url: URL) throws {
        var rgba = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let v = pixels[i]
            rgba[i * 4] = v
            rgba[i * 4 + 1] = v
            rgba[i * 4 + 2] = v
            rgba[i * 4 + 3] = 255
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
        let cgImage: CGImage = try rgba.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ), let img = ctx.makeImage() else {
                throw NSError(domain: "Test", code: 1)
            }
            return img
        }

        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Test", code: 2)
        }
        let props: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func writeSolidPNG(width: Int, height: Int, colorSpace: CGColorSpace, to url: URL) throws {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "Test", code: 3)
        }
        ctx.setFillColor(red: 0.85, green: 0.25, blue: 0.20, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let img = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Test", code: 4)
        }
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }

    private func meanNormalizedL1Difference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
        CVPixelBufferLockBaseAddress(a, .readOnly)
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(a, .readOnly)
            CVPixelBufferUnlockBaseAddress(b, .readOnly)
        }
        guard let baseA = CVPixelBufferGetBaseAddress(a),
              let baseB = CVPixelBufferGetBaseAddress(b) else { return 1.0 }
        let width = CVPixelBufferGetWidth(a)
        let height = CVPixelBufferGetHeight(a)
        let strideA = CVPixelBufferGetBytesPerRow(a)
        let strideB = CVPixelBufferGetBytesPerRow(b)

        var sum = 0.0
        for y in 0..<height {
            let rowA = baseA.advanced(by: y * strideA).assumingMemoryBound(to: UInt8.self)
            let rowB = baseB.advanced(by: y * strideB).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let off = x * 4
                sum += abs(Double(rowA[off + 1]) - Double(rowB[off + 1])) / 255.0
            }
        }
        return sum / Double(width * height)
    }

    private func samplePixelLuma(in buffer: CVPixelBuffer, x: Int, y: Int) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
        let off = x * 4
        return Int(0.2126 * Double(row[off + 2]) + 0.7152 * Double(row[off + 1]) + 0.0722 * Double(row[off]))
    }
}
