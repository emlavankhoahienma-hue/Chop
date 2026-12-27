import SwiftUI
import UniformTypeIdentifiers
import PhotosUI
import UIKit

struct MediaDocumentPicker: UIViewControllerRepresentable {
    let contentTypes: [UTType]
    let onPick: (Result<URL, Error>) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (Result<URL, Error>) -> Void

        init(onPick: @escaping (Result<URL, Error>) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let sourceURL = urls.first else { return }
            let didAccess = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if didAccess { sourceURL.stopAccessingSecurityScopedResource() }
            }

            let ext = sourceURL.pathExtension.lowercased()
            if ["m4p", "aa", "aax", "drm"].contains(ext) {
                onPick(.failure(AudioTrackError.drmProtected))
                return
            }

            let destDir = AudioTrackEngine.audioStagingDirectory
            let filename = "\(UUID().uuidString)_\(sourceURL.lastPathComponent)"
            let destURL = destDir.appendingPathComponent(filename)
            do {
                try? FileManager.default.removeItem(at: destURL)
                try FileManager.default.copyItem(at: sourceURL, to: destURL)
                onPick(.success(destURL))
            } catch {
                onPick(.failure(error))
            }
        }
    }
}

struct PhotosVideoPicker: UIViewControllerRepresentable {
    let allowsMultiple: Bool
    let onPick: (Result<[URL], Error>) -> Void

    init(allowsMultiple: Bool = false, onPick: @escaping (Result<[URL], Error>) -> Void) {
        self.allowsMultiple = allowsMultiple
        self.onPick = onPick
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .videos
        config.selection = .ordered
        config.selectionLimit = allowsMultiple ? 10 : 1
        config.preferredAssetRepresentationMode = .current

        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (Result<[URL], Error>) -> Void

        init(onPick: @escaping (Result<[URL], Error>) -> Void) {
            self.onPick = onPick
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else { return }

            Task {
                var urls: [URL] = []
                do {
                    for result in results {
                        if let url = try await Self.copyVideoRepresentation(from: result.itemProvider) {
                            urls.append(url)
                        }
                    }
                    await MainActor.run {
                        if urls.isEmpty {
                            self.onPick(.failure(AudioTrackError.unreadableFile))
                        } else {
                            self.onPick(.success(urls))
                        }
                    }
                } catch {
                    await MainActor.run {
                        self.onPick(.failure(error))
                    }
                }
            }
        }

        private static func copyVideoRepresentation(from provider: NSItemProvider) async throws -> URL? {
            guard provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) else {
                return nil
            }
            return try await withCheckedThrowingContinuation { continuation in
                provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { tempURL, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let tempURL else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let ext = tempURL.pathExtension.isEmpty ? "mov" : tempURL.pathExtension
                    let dest = FileManager.default.temporaryDirectory
                        .appendingPathComponent("chop_vid_\(UUID().uuidString).\(ext)")
                    do {
                        try? FileManager.default.removeItem(at: dest)
                        try FileManager.default.copyItem(at: tempURL, to: dest)
                        continuation.resume(returning: dest)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }
}
