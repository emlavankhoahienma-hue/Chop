import Foundation
import Photos
import UIKit

enum BurstLibraryError: LocalizedError, Sendable {
    case iCloudOffline
    case cancelled
    case burstNotFound
    case insufficientPhotos

    var errorDescription: String? {
        switch self {
        case .iCloudOffline:
            return "Không tải được ảnh từ iCloud khi ngoại tuyến. Hãy chọn ảnh đã lưu sẵn trên máy."
        case .cancelled:
            return "Đã hủy tải loạt ảnh."
        case .burstNotFound:
            return "Không tìm thấy loạt chụp trong Thư viện Ảnh."
        case .insufficientPhotos:
            return "Cần ít nhất 2 ảnh để tạo chuyển động"
        }
    }
}

final class BurstLibraryService: @unchecked Sendable {
    static let shared = BurstLibraryService()

    private let imageManager = PHCachingImageManager()

    func authorizationStatus() -> PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    func requestReadWriteAuthorization() async -> PHAuthorizationStatus {
        await PHPhotoLibrary.requestAuthorization(for: .readWrite)
    }

    func fetchBurstGroups() -> [BurstGroupSummary] {
        let status = authorizationStatus()
        guard status == .authorized || status == .limited else {
            return []
        }

        let collections = PHAssetCollection.fetchAssetCollections(
            with: .smartAlbum,
            subtype: .smartAlbumBursts,
            options: nil
        )
        guard let burstAlbum = collections.firstObject else {
            return []
        }

        let albumOptions = PHFetchOptions()
        albumOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        albumOptions.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)

        let representatives = PHAsset.fetchAssets(in: burstAlbum, options: albumOptions)
        var seenBurstIDs = Set<String>()
        var results: [BurstGroupSummary] = []
        results.reserveCapacity(representatives.count)

        let allBurstOptions = PHFetchOptions()
        allBurstOptions.includeAllBurstAssets = true
        allBurstOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

        representatives.enumerateObjects { asset, _, _ in
            guard let burstID = asset.burstIdentifier, !seenBurstIDs.contains(burstID) else {
                return
            }
            seenBurstIDs.insert(burstID)
            let burstAssets = PHAsset.fetchAssets(withBurstIdentifier: burstID, options: allBurstOptions)
            let count = max(1, burstAssets.count)
            let isLimitedPartial = (status == .limited) && asset.representsBurst && (burstAssets.count <= 1)

            results.append(BurstGroupSummary(
                id: burstID,
                coverAssetIdentifier: asset.localIdentifier,
                assetCount: count,
                creationDate: asset.creationDate,
                isLimitedPartial: isLimitedPartial
            ))
        }

        return results
    }

    func fetchAllFrames(inBurstIdentifier burstID: String) -> [FrameSourceItem] {
        let options = PHFetchOptions()
        options.includeAllBurstAssets = true
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

        let assets = PHAsset.fetchAssets(withBurstIdentifier: burstID, options: options)
        var items: [FrameSourceItem] = []
        items.reserveCapacity(assets.count)

        assets.enumerateObjects { asset, index, _ in
            items.append(Self.makeFrameSourceItem(from: asset, pickerOrderIndex: index, isBurstMember: true))
        }
        return items
    }

    func expandPickedAssetIdentifiers(_ identifiers: [String]) -> (items: [FrameSourceItem], detectedLimitedPartialBurst: Bool) {
        guard !identifiers.isEmpty else { return ([], false) }
        let status = authorizationStatus()

        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        var assetByID: [String: PHAsset] = [:]
        fetched.enumerateObjects { asset, _, _ in
            assetByID[asset.localIdentifier] = asset
        }

        let allBurstOptions = PHFetchOptions()
        allBurstOptions.includeAllBurstAssets = true
        allBurstOptions.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]

        var result: [FrameSourceItem] = []
        var seenAssetIDs = Set<String>()
        var detectedLimitedPartial = false
        var orderCounter = 0

        for identifier in identifiers {
            guard let asset = assetByID[identifier] else { continue }
            if asset.representsBurst, let burstID = asset.burstIdentifier {
                let burstAssets = PHAsset.fetchAssets(withBurstIdentifier: burstID, options: allBurstOptions)
                if status == .limited && burstAssets.count <= 1 {
                    detectedLimitedPartial = true
                }
                burstAssets.enumerateObjects { member, _, _ in
                    guard seenAssetIDs.insert(member.localIdentifier).inserted else { return }
                    result.append(Self.makeFrameSourceItem(
                        from: member,
                        pickerOrderIndex: orderCounter,
                        isBurstMember: true
                    ))
                    orderCounter += 1
                }
            } else {
                guard seenAssetIDs.insert(asset.localIdentifier).inserted else { continue }
                result.append(Self.makeFrameSourceItem(
                    from: asset,
                    pickerOrderIndex: orderCounter,
                    isBurstMember: asset.burstIdentifier != nil
                ))
                orderCounter += 1
            }
        }

        return (result, detectedLimitedPartial)
    }

    func fetchExistingAssets(for items: [FrameSourceItem]) -> [String: PHAsset] {
        let ids = items.compactMap(\.localIdentifier)
        guard !ids.isEmpty else { return [:] }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var map: [String: PHAsset] = [:]
        result.enumerateObjects { asset, _, _ in
            map[asset.localIdentifier] = asset
        }
        return map
    }

    func countExistingItems(in items: [FrameSourceItem]) -> Int {
        let localIDs = items.compactMap(\.localIdentifier)
        var count = 0
        if !localIDs.isEmpty {
            count += PHAsset.fetchAssets(withLocalIdentifiers: localIDs, options: nil).count
        }
        for item in items {
            if let url = item.stagedFileURL, FileManager.default.fileExists(atPath: url.path) {
                count += 1
            }
        }
        return count
    }

    func loadThumbnail(
        forAssetIdentifier localIdentifier: String,
        targetSize: CGSize
    ) async -> UIImage? {
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil)
        guard let asset = fetched.firstObject else { return nil }
        return await loadThumbnail(for: asset, targetSize: targetSize)
    }

    func loadThumbnail(for asset: PHAsset, targetSize: CGSize) async -> UIImage? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = true
            options.isSynchronous = false

            var resumed = false
            imageManager.requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFill,
                options: options
            ) { image, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                let isCancelled = (info?[PHImageCancelledKey] as? Bool) ?? false
                let hasError = info?[PHImageErrorKey] != nil
                if !resumed && (!isDegraded || isCancelled || hasError || image == nil) {
                    resumed = true
                    continuation.resume(returning: image)
                }
            }
        }
    }

    /// Checks whether all PhotoKit assets are available locally; downloads iCloud originals with progress & cancellation.
    func ensureLocalAvailability(
        for items: [FrameSourceItem],
        onProgress: @escaping @Sendable (_ completed: Int, _ total: Int) -> Void
    ) async throws {
        let assetMap = fetchExistingAssets(for: items)
        let photoAssets = items.compactMap { $0.localIdentifier.flatMap { assetMap[$0] } }
        guard !photoAssets.isEmpty else { return }

        var missingAssets: [PHAsset] = []
        for asset in photoAssets {
            try Task.checkCancellation()
            if !isAssetLocallyAvailable(asset) {
                missingAssets.append(asset)
            }
        }

        guard !missingAssets.isEmpty else { return }

        let totalMissing = missingAssets.count
        onProgress(0, totalMissing)

        for (index, asset) in missingAssets.enumerated() {
            try Task.checkCancellation()
            try await downloadAssetFromCloud(asset)
            onProgress(index + 1, totalMissing)
        }
    }

    func isAssetLocallyAvailable(_ asset: PHAsset) -> Bool {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let primary = resources.first(where: {
            $0.type == .fullSizePhoto || $0.type == .photo || $0.type == .alternatePhoto
        }) ?? resources.first else {
            return true
        }
        if let locallyAvailable = primary.value(forKey: "locallyAvailable") as? Bool {
            return locallyAvailable
        }
        return true
    }

    private func downloadAssetFromCloud(_ asset: PHAsset) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let options = PHContentEditingInputRequestOptions()
                options.isNetworkAccessAllowed = true
                options.canHandleAdjustmentData = { _ in true }

                asset.requestContentEditingInput(with: options) { input, info in
                    if let cancelled = info[PHContentEditingInputCancelledKey] as? Bool, cancelled {
                        continuation.resume(throwing: BurstLibraryError.cancelled)
                        return
                    }
                    if let error = info[PHContentEditingInputErrorKey] as? NSError {
                        if error.domain == NSURLErrorDomain || error.code == 3164 {
                            continuation.resume(throwing: BurstLibraryError.iCloudOffline)
                        } else {
                            continuation.resume(throwing: BurstLibraryError.iCloudOffline)
                        }
                        return
                    }
                    if input?.fullSizeImageURL != nil {
                        continuation.resume(returning: ())
                    } else {
                        continuation.resume(throwing: BurstLibraryError.iCloudOffline)
                    }
                }
            }
        } onCancel: {
            // Task cancellation propagates immediately between downloads
        }
    }

    static func makeFrameSourceItem(
        from asset: PHAsset,
        pickerOrderIndex: Int,
        isBurstMember: Bool
    ) -> FrameSourceItem {
        let filename = PHAssetResource.assetResources(for: asset).first?.originalFilename
        return FrameSourceItem(
            id: asset.localIdentifier,
            kind: .photoAsset(localIdentifier: asset.localIdentifier),
            creationDate: asset.creationDate,
            exactTimestamp: asset.creationDate?.timeIntervalSince1970,
            originalFilename: filename,
            pickerOrderIndex: pickerOrderIndex,
            pixelWidth: asset.pixelWidth,
            pixelHeight: asset.pixelHeight,
            isBurstMember: isBurstMember
        )
    }
}
