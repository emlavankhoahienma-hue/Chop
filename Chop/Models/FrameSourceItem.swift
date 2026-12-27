import Foundation
import CoreGraphics

enum FrameSourceKind: Codable, Hashable, Sendable {
    case photoAsset(localIdentifier: String)
    case stagedFile(url: URL)
}

struct FrameSourceItem: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let kind: FrameSourceKind
    var creationDate: Date?
    var exactTimestamp: Double?
    let originalFilename: String?
    let pickerOrderIndex: Int
    let pixelWidth: Int
    let pixelHeight: Int
    var isBurstMember: Bool
    var burstIdentifier: String? = nil

    var localIdentifier: String? {
        if case let .photoAsset(localIdentifier) = kind {
            return localIdentifier
        }
        return nil
    }

    var stagedFileURL: URL? {
        if case let .stagedFile(url) = kind {
            return url
        }
        return nil
    }

    var pixelSize: CGSize {
        CGSize(width: max(1, pixelWidth), height: max(1, pixelHeight))
    }

    var effectiveTimestamp: Double? {
        exactTimestamp ?? creationDate?.timeIntervalSince1970
    }
}

struct BurstGroupSummary: Identifiable, Hashable, Sendable {
    let id: String
    let coverAssetIdentifier: String
    let assetCount: Int
    let creationDate: Date?
    let isLimitedPartial: Bool
}
