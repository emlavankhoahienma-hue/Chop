import SwiftUI
import Photos
import PhotosUI
import UniformTypeIdentifiers
import ImageIO

struct OrderedPhotoPickerResult: Sendable {
    let items: [FrameSourceItem]
    let detectedLimitedPartialBurst: Bool
}

struct OrderedPhotoPicker: UIViewControllerRepresentable {
    let onComplete: (Result<OrderedPhotoPickerResult, Error>) -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onComplete: onComplete, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        // Must pass PHPhotoLibrary.shared() so result.assetIdentifier is populated
        var config = PHPickerConfiguration(photoLibrary: PHPhotoLibrary.shared())
        config.selection = .ordered
        config.selectionLimit = 0
        config.filter = .any(of: [.images, .bursts])
        config.preferredAssetRepresentationMode = .current

        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onComplete: (Result<OrderedPhotoPickerResult, Error>) -> Void
        private let onCancel: () -> Void

        init(
            onComplete: @escaping (Result<OrderedPhotoPickerResult, Error>) -> Void,
            onCancel: @escaping () -> Void
        ) {
            self.onComplete = onComplete
            self.onCancel = onCancel
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else {
                onCancel()
                return
            }

            Task {
                do {
                    let resolved = try await Self.resolvePickerResults(results)
                    await MainActor.run {
                        self.onComplete(.success(resolved))
                    }
                } catch {
                    await MainActor.run {
                        self.onComplete(.failure(error))
                    }
                }
            }
        }

        private static func resolvePickerResults(_ results: [PHPickerResult]) async throws -> OrderedPhotoPickerResult {
            let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            let canUsePhotoKit = (status == .authorized || status == .limited)

            var assetIDs: [String] = []
            var fallbackResults: [(Int, PHPickerResult)] = []

            for (index, result) in results.enumerated() {
                if canUsePhotoKit, let assetID = result.assetIdentifier {
                    assetIDs.append(assetID)
                } else {
                    fallbackResults.append((index, result))
                }
            }

            var finalItems: [FrameSourceItem] = []
            var detectedLimitedPartial = false

            if !assetIDs.isEmpty {
                let expanded = BurstLibraryService.shared.expandPickedAssetIdentifiers(assetIDs)
                finalItems.append(contentsOf: expanded.items)
                detectedLimitedPartial = expanded.detectedLimitedPartialBurst
            }

            if !fallbackResults.isEmpty {
                let sessionDir = CheckpointStore.stagedPickerDirectory
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: sessionDir, withIntermediateDirectories: true)

                for (pickerIndex, pickerResult) in fallbackResults {
                    if let staged = try await copyStagedImage(
                        from: pickerResult.itemProvider,
                        toDirectory: sessionDir,
                        pickerOrderIndex: pickerIndex
                    ) {
                        finalItems.append(staged)
                    }
                }
            }

            return OrderedPhotoPickerResult(
                items: finalItems,
                detectedLimitedPartialBurst: detectedLimitedPartial
            )
        }

        private static func copyStagedImage(
            from provider: NSItemProvider,
            toDirectory directory: URL,
            pickerOrderIndex: Int
        ) async throws -> FrameSourceItem? {
            guard provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) else {
                return nil
            }
            let suggestedName = provider.suggestedName

            return try await withCheckedThrowingContinuation { continuation in
                provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { tempURL, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let tempURL else {
                        continuation.resume(returning: nil)
                        return
                    }
                    // Copy synchronously inside callback before system removes tempURL
                    let ext = tempURL.pathExtension.isEmpty ? "heic" : tempURL.pathExtension
                    let filename = String(format: "%04d_%@.%@", pickerOrderIndex, UUID().uuidString, ext)
                    let destinationURL = directory.appendingPathComponent(filename)
                    do {
                        try FileManager.default.copyItem(at: tempURL, to: destinationURL)
                        let meta = Self.readBasicImageMetadataSync(url: destinationURL)
                        let item = FrameSourceItem(
                            id: destinationURL.path,
                            kind: .stagedFile(url: destinationURL),
                            creationDate: meta.creationDate,
                            exactTimestamp: meta.exactTimestamp,
                            originalFilename: suggestedName ?? tempURL.lastPathComponent,
                            pickerOrderIndex: pickerOrderIndex,
                            pixelWidth: meta.width,
                            pixelHeight: meta.height,
                            isBurstMember: false
                        )
                        continuation.resume(returning: item)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }

        private nonisolated static func readBasicImageMetadataSync(
            url: URL
        ) -> (width: Int, height: Int, creationDate: Date?, exactTimestamp: Double?) {
            autoreleasepool {
                let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
                guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
                      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                    return (1920, 1440, nil, nil)
                }
                let rawW = (props[kCGImagePropertyPixelWidth] as? Int) ?? 1920
                let rawH = (props[kCGImagePropertyPixelHeight] as? Int) ?? 1440
                let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
                let swapsAxes = (orientation >= 5 && orientation <= 8)
                let width = swapsAxes ? rawH : rawW
                let height = swapsAxes ? rawW : rawH
                let exact = SubsecondTimestampSorter.parseExifTimestamp(from: props)
                let date = exact.map { Date(timeIntervalSince1970: $0) }
                return (width, height, date, exact)
            }
        }
    }
}
