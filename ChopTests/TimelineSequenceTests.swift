import XCTest
import CoreGraphics
@testable import Chop

final class TimelineSequenceTests: XCTestCase {

    private func makeItems(count: Int, deltaSeconds: Double, isBurst: Bool = true) -> [FrameSourceItem] {
        (0..<count).map { idx in
            let ts = 1_766_800_000.0 + Double(idx) * deltaSeconds
            return FrameSourceItem(
                id: "item_\(idx)",
                kind: .photoAsset(localIdentifier: "id_\(idx)"),
                creationDate: Date(timeIntervalSince1970: ts),
                exactTimestamp: ts,
                originalFilename: String(format: "IMG_%04d.HEIC", idx),
                pickerOrderIndex: idx,
                pixelWidth: 4032,
                pixelHeight: 3024,
                isBurstMember: isBurst
            )
        }
    }

    func testZeroAndOnePhotosAreRejectedCleanly() {
        let config = ExportConfiguration(trimStartIndex: 0, trimEndIndex: 0)

        XCTAssertThrowsError(try TimelineSequenceBuilder.build(items: [], configuration: config, forExport: true)) { error in
            XCTAssertEqual(error as? TimelineError, .insufficientFrames(count: 0))
        }

        let single = makeItems(count: 1, deltaSeconds: 0.1)
        XCTAssertThrowsError(try TimelineSequenceBuilder.build(items: single, configuration: config, forExport: true)) { error in
            XCTAssertEqual(error as? TimelineError, .insufficientFrames(count: 1))
        }
    }

    func testTwoPhotosBoomerangBuildsBothDirectionsAndAtLeastThreeSecondsOnExport() throws {
        let items = makeItems(count: 2, deltaSeconds: 0.10, isBurst: true)
        var config = ExportConfiguration()
        config.loopStyle = .boomerang
        config.trimStartIndex = 0
        config.trimEndIndex = 1

        let previewPlan = try TimelineSequenceBuilder.build(items: items, configuration: config, forExport: false)
        XCTAssertEqual(previewPlan.pairs.map { [$0.sourceIndex, $0.targetIndex] }, [[0, 1], [1, 0]])

        let exportPlan = try TimelineSequenceBuilder.build(items: items, configuration: config, forExport: true)
        XCTAssertGreaterThanOrEqual(exportPlan.durationSeconds, 3.0)
        XCTAssertEqual(exportPlan.pairs[0].sourceIndex, 0)
        XCTAssertEqual(exportPlan.pairs[0].targetIndex, 1)
        XCTAssertEqual(exportPlan.pairs[1].sourceIndex, 1)
        XCTAssertEqual(exportPlan.pairs[1].targetIndex, 0)
    }

    func testFivePhotosBoomerangHasNoDuplicateApexKeyframes() throws {
        let items = makeItems(count: 5, deltaSeconds: 0.10, isBurst: true)
        var config = ExportConfiguration()
        config.loopStyle = .boomerang
        config.trimStartIndex = 0
        config.trimEndIndex = 4

        let plan = try TimelineSequenceBuilder.build(items: items, configuration: config, forExport: false)
        let pairEdges = plan.pairs.map { ($0.sourceIndex, $0.targetIndex) }
        let expectedEdges = [(0, 1), (1, 2), (2, 3), (3, 4), (4, 3), (3, 2), (2, 1), (1, 0)]
        XCTAssertEqual(pairEdges.count, expectedEdges.count)
        for (actual, expected) in zip(pairEdges, expectedEdges) {
            XCTAssertEqual(actual.0, expected.0)
            XCTAssertEqual(actual.1, expected.1)
        }

        // Verify exact source frame indices never repeat consecutively across pair boundaries
        let exactSourceRun = plan.pairs.map(\.sourceIndex)
        for i in 1..<exactSourceRun.count {
            XCTAssertNotEqual(exactSourceRun[i], exactSourceRun[i - 1])
        }
    }

    func testDiscretePhotosThreeDaysApartUseClampedFixedCadence() throws {
        let threeDays = 3.0 * 24.0 * 3600.0
        let items = makeItems(count: 5, deltaSeconds: threeDays, isBurst: false)
        var config = ExportConfiguration()
        config.speed = .normal
        config.trimStartIndex = 0
        config.trimEndIndex = 4

        let plan = try TimelineSequenceBuilder.build(items: items, configuration: config, forExport: true)
        XCTAssertFalse(plan.usesBurstCadence)
        // 0.12s * 60fps = 7 frames per pair
        for pair in plan.pairs {
            XCTAssertEqual(pair.totalSteps, 7)
        }
        XCTAssertLessThan(plan.durationSeconds, 2.0)
    }

    func testTrimAndReverseAndTwoHundredItems() throws {
        let items = makeItems(count: 200, deltaSeconds: 0.10, isBurst: true)
        var config = ExportConfiguration()
        config.loopStyle = .reverse
        config.trimStartIndex = 10
        config.trimEndIndex = 20

        let plan = try TimelineSequenceBuilder.build(items: items, configuration: config, forExport: true)
        XCTAssertEqual(plan.trimmedIndices.count, 11)
        XCTAssertEqual(plan.pairs.first?.sourceIndex, 20)
        XCTAssertEqual(plan.pairs.first?.targetIndex, 19)
        XCTAssertEqual(plan.pairs.last?.targetIndex, 10)
        XCTAssertEqual(plan.trailingHoldIndex, 10)
    }

    func testHardwareTargetSizesAreEvenAndWithinHEVCLevel51Ceiling() {
        let pairs: [(AspectRatioOption, ExportQuality, CGSize)] = [
            (.original, .high, CGSize(width: 8064, height: 6048)),
            (.original, .high, CGSize(width: 3024, height: 4032)),
            (.original, .maximum, CGSize(width: 4032, height: 3024)),
            (.vertical9x16, .high, CGSize(width: 4032, height: 3024)),
            (.wide16x9, .high, CGSize(width: 4032, height: 3024)),
            (.square1x1, .high, CGSize(width: 4032, height: 3024)),
            (.original, .high, CGSize(width: 5000, height: 2100))
        ]

        for (aspect, quality, srcSize) in pairs {
            let out = aspect.targetSize(for: quality, sourcePixelSize: srcSize)
            let w = Int(out.width)
            let h = Int(out.height)
            XCTAssertEqual(w % 16, 0, "Width \(w) must be divisible by 16 for 4K \(aspect)")
            XCTAssertEqual(h % 16, 0, "Height \(h) must be divisible by 16 for 4K \(aspect)")
            XCTAssertLessThanOrEqual(w * h, 8_912_896, "Must stay under HEVC Level 5.1 pixel ceiling")
        }
    }
}
