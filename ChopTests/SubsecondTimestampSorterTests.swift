import XCTest
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics
@testable import Chop

final class SubsecondTimestampSorterTests: XCTestCase {

    func testSubsecondFractionParsingUsesDecimalNotation() {
        XCTAssertEqual(SubsecondTimestampSorter.parseSubsecondFraction("05"), 0.05, accuracy: 1e-6)
        XCTAssertEqual(SubsecondTimestampSorter.parseSubsecondFraction("098"), 0.098, accuracy: 1e-6)
        XCTAssertEqual(SubsecondTimestampSorter.parseSubsecondFraction("12"), 0.12, accuracy: 1e-6)
        XCTAssertEqual(SubsecondTimestampSorter.parseSubsecondFraction("4"), 0.4, accuracy: 1e-6)
        XCTAssertEqual(SubsecondTimestampSorter.parseSubsecondFraction("45"), 0.45, accuracy: 1e-6)
        XCTAssertEqual(SubsecondTimestampSorter.parseSubsecondFraction("045"), 0.045, accuracy: 1e-6)
        XCTAssertEqual(SubsecondTimestampSorter.parseSubsecondFraction("452"), 0.452, accuracy: 1e-6)
        XCTAssertEqual(SubsecondTimestampSorter.parseSubsecondFraction(" 12a "), 0.12, accuracy: 1e-6)
        XCTAssertEqual(SubsecondTimestampSorter.parseSubsecondFraction(nil), 0.0, accuracy: 1e-6)
    }

    func testOffsetTimeZoneRespectsExplicitAndFallbackTimeZone() throws {
        let tzPlus7 = try XCTUnwrap(TimeZone(secondsFromGMT: 7 * 3600))
        let withOffset = try XCTUnwrap(SubsecondTimestampSorter.parseExifTimestamp(
            dateTimeOriginal: "2026:12:27 10:00:00",
            offsetTimeOriginal: "+07:00",
            subsecTimeOriginal: "25",
            fallbackTimeZone: TimeZone(secondsFromGMT: 0)!
        ))
        let withFallback = try XCTUnwrap(SubsecondTimestampSorter.parseExifTimestamp(
            dateTimeOriginal: "2026:12:27 10:00:00",
            offsetTimeOriginal: nil,
            subsecTimeOriginal: "25",
            fallbackTimeZone: tzPlus7
        ))
        XCTAssertEqual(withOffset, withFallback, accuracy: 1e-6)
    }

    func testTwentyPhotosSameSecondWithMixedSubsecondsMissingExifAndFilenameTieBreak() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ChopExifTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        struct Spec {
            let label: String
            let filename: String
            let subsec: String?
            let includeExif: Bool
            let pickerOrder: Int
        }

        // 20 synthetic images intentionally scrambled
        let specs: [Spec] = [
            Spec(label: "0.452", filename: "IMG_0020.jpg", subsec: "452", includeExif: true, pickerOrder: 0),
            Spec(label: "no_exif_B", filename: "IMG_0099.jpg", subsec: nil, includeExif: false, pickerOrder: 1),
            Spec(label: "0.05", filename: "IMG_0001.jpg", subsec: "05", includeExif: true, pickerOrder: 2),
            Spec(label: "0.4_tie10", filename: "IMG_0010.jpg", subsec: "4", includeExif: true, pickerOrder: 3),
            Spec(label: "0.098", filename: "IMG_0002.jpg", subsec: "098", includeExif: true, pickerOrder: 4),
            Spec(label: "0.12", filename: "IMG_0003.jpg", subsec: "12", includeExif: true, pickerOrder: 5),
            Spec(label: "0.4_tie09", filename: "IMG_0009.jpg", subsec: "4", includeExif: true, pickerOrder: 6),
            Spec(label: "0.01", filename: "IMG_0000.jpg", subsec: "01", includeExif: true, pickerOrder: 7),
            Spec(label: "0.15", filename: "IMG_0004.jpg", subsec: "15", includeExif: true, pickerOrder: 8),
            Spec(label: "0.20", filename: "IMG_0005.jpg", subsec: "20", includeExif: true, pickerOrder: 9),
            Spec(label: "0.25", filename: "IMG_0006.jpg", subsec: "25", includeExif: true, pickerOrder: 10),
            Spec(label: "0.30", filename: "IMG_0007.jpg", subsec: "30", includeExif: true, pickerOrder: 11),
            Spec(label: "0.35", filename: "IMG_0008.jpg", subsec: "35", includeExif: true, pickerOrder: 12),
            Spec(label: "0.50", filename: "IMG_0011.jpg", subsec: "50", includeExif: true, pickerOrder: 13),
            Spec(label: "0.55", filename: "IMG_0012.jpg", subsec: "55", includeExif: true, pickerOrder: 14),
            Spec(label: "0.60", filename: "IMG_0013.jpg", subsec: "60", includeExif: true, pickerOrder: 15),
            Spec(label: "0.65", filename: "IMG_0014.jpg", subsec: "65", includeExif: true, pickerOrder: 16),
            Spec(label: "0.70", filename: "IMG_0015.jpg", subsec: "70", includeExif: true, pickerOrder: 17),
            Spec(label: "0.75", filename: "IMG_0016.jpg", subsec: "75", includeExif: true, pickerOrder: 18),
            Spec(label: "no_exif_A", filename: "IMG_0050.jpg", subsec: nil, includeExif: false, pickerOrder: 19)
        ]

        let baseCreation = Date(timeIntervalSince1970: 1_766_800_000)
        var items: [FrameSourceItem] = []

        for spec in specs {
            let fileURL = tempDir.appendingPathComponent(spec.filename)
            try writeSyntheticJPEG(
                to: fileURL,
                dateTimeOriginal: spec.includeExif ? "2026:12:27 09:41:10" : nil,
                offsetTimeOriginal: spec.includeExif ? "+07:00" : nil,
                subsecTimeOriginal: spec.subsec
            )
            items.append(FrameSourceItem(
                id: spec.label,
                kind: .stagedFile(url: fileURL),
                creationDate: spec.includeExif ? baseCreation : nil,
                exactTimestamp: nil,
                originalFilename: spec.filename,
                pickerOrderIndex: spec.pickerOrder,
                pixelWidth: 32,
                pixelHeight: 32,
                isBurstMember: true
            ))
        }

        let sorted = await SubsecondTimestampSorter.sortItems(items)
        let orderedLabels = sorted.map(\.id)

        let expected: [String] = [
            "0.01", "0.05", "0.098", "0.12", "0.15", "0.20", "0.25", "0.30", "0.35",
            "0.4_tie09", "0.4_tie10", "0.452", "0.50", "0.55", "0.60", "0.65", "0.70", "0.75",
            "no_exif_A", "no_exif_B"
        ]
        XCTAssertEqual(orderedLabels, expected)
    }

    func testDistinctFractionalCreationDatesSkipRedundantExifScan() {
        let base = 1_766_800_000.0
        let items = (0..<10).map { i in
            let ts = base + Double(i) * 0.11 + 0.037
            return FrameSourceItem(
                id: "burst_\(i)",
                kind: .photoAsset(localIdentifier: "id_\(i)"),
                creationDate: Date(timeIntervalSince1970: ts),
                exactTimestamp: ts,
                originalFilename: "IMG_\(i).HEIC",
                pickerOrderIndex: i,
                pixelWidth: 3024,
                pixelHeight: 4032,
                isBurstMember: true,
                burstIdentifier: "BURST-UUID-1"
            )
        }
        let needed = SubsecondTimestampSorter.indicesRequiringExtendedExif(items)
        XCTAssertTrue(needed.isEmpty, "Distinct sub-second burst dates should skip expensive file opens")
    }

    func testFrameSourceItemCodablePreservesBurstIdentifier() throws {
        let original = FrameSourceItem(
            id: "asset_1",
            kind: .photoAsset(localIdentifier: "asset_1"),
            creationDate: Date(timeIntervalSince1970: 1_766_800_000.25),
            exactTimestamp: 1_766_800_000.25,
            originalFilename: "IMG_0001.HEIC",
            pickerOrderIndex: 0,
            pixelWidth: 3024,
            pixelHeight: 4032,
            isBurstMember: true,
            burstIdentifier: "BURST-402"
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(FrameSourceItem.self, from: data)
        XCTAssertEqual(decoded.burstIdentifier, "BURST-402")
        XCTAssertEqual(decoded.localIdentifier, "asset_1")
    }

    private func writeSyntheticJPEG(
        to url: URL,
        dateTimeOriginal: String?,
        offsetTimeOriginal: String?,
        subsecTimeOriginal: String?
    ) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: 32,
            height: 32,
            bitsPerComponent: 8,
            bytesPerRow: 32 * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = ctx.makeImage() else {
            throw NSError(domain: "Test", code: 1)
        }

        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "Test", code: 2)
        }

        var properties: [CFString: Any] = [:]
        if let dateTimeOriginal {
            var exif: [CFString: Any] = [
                kCGImagePropertyExifDateTimeOriginal: dateTimeOriginal
            ]
            if let offsetTimeOriginal {
                exif[kCGImagePropertyExifOffsetTimeOriginal] = offsetTimeOriginal
            }
            if let subsecTimeOriginal {
                exif[kCGImagePropertyExifSubsecTimeOriginal] = subsecTimeOriginal
            }
            properties[kCGImagePropertyExifDictionary] = exif
        }

        CGImageDestinationAddImage(dest, cgImage, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}
