import Foundation
import ImageIO
import Photos

actor AsyncSemaphore {
    private var count: Int
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(value: Int) {
        self.count = max(1, value)
    }

    func wait() async {
        if count > 0 {
            count -= 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func signal() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            count += 1
        }
    }
}

enum SubsecondTimestampSorter {
    struct SortKey: Comparable, Sendable {
        let epochSecondsWithSubsec: Double
        let filenameTrailingNumber: Int?
        let pickerOrderIndex: Int
        let uniqueID: String

        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            if abs(lhs.epochSecondsWithSubsec - rhs.epochSecondsWithSubsec) > 1e-6 {
                return lhs.epochSecondsWithSubsec < rhs.epochSecondsWithSubsec
            }
            switch (lhs.filenameTrailingNumber, rhs.filenameTrailingNumber) {
            case let (l?, r?) where l != r:
                return l < r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                break
            }
            if lhs.pickerOrderIndex != rhs.pickerOrderIndex {
                return lhs.pickerOrderIndex < rhs.pickerOrderIndex
            }
            return lhs.uniqueID < rhs.uniqueID
        }
    }

    /// Reads EXIF subsecond timestamps only for dense clusters (< 2.0s apart) or items lacking timestamps, then sorts deterministically.
    static func sortItems(_ items: [FrameSourceItem]) async -> [FrameSourceItem] {
        guard items.count > 1 else { return items }

        var enriched = items
        let indicesNeedingExif = indicesRequiringExtendedExif(enriched)

        if !indicesNeedingExif.isEmpty {
            let assetMap = BurstLibraryService.shared.fetchExistingAssets(for: enriched)
            let semaphore = AsyncSemaphore(value: 2)

            await withTaskGroup(of: (Int, Double?).self) { group in
                for index in indicesNeedingExif {
                    let item = enriched[index]
                    let asset = item.localIdentifier.flatMap { assetMap[$0] }
                    group.addTask {
                        await semaphore.wait()
                        defer { Task { await semaphore.signal() } }

                        if let url = item.stagedFileURL {
                            return (index, readExifTimestampSync(url: url))
                        }
                        if let asset {
                            let url = await resolveOriginalFileURL(for: asset)
                            let ts = url.flatMap { readExifTimestampSync(url: $0) }
                            return (index, ts)
                        }
                        return (index, nil)
                    }
                }

                for await (index, timestamp) in group {
                    if let timestamp {
                        enriched[index].exactTimestamp = timestamp
                        if enriched[index].creationDate == nil {
                            enriched[index].creationDate = Date(timeIntervalSince1970: timestamp)
                        }
                    }
                }
            }
        }

        return sortSynchronously(enriched)
    }

    static func sortSynchronously(_ items: [FrameSourceItem]) -> [FrameSourceItem] {
        items.sorted { makeSortKey(for: $0) < makeSortKey(for: $1) }
    }

    static func makeSortKey(for item: FrameSourceItem) -> SortKey {
        let timestamp = item.effectiveTimestamp ?? Double.greatestFiniteMagnitude
        let trailing = extractTrailingNumber(from: item.originalFilename)
        return SortKey(
            epochSecondsWithSubsec: timestamp,
            filenameTrailingNumber: trailing,
            pickerOrderIndex: item.pickerOrderIndex,
            uniqueID: item.id
        )
    }

    static func indicesRequiringExtendedExif(_ items: [FrameSourceItem]) -> [Int] {
        var needed = Set<Int>()
        var timestamped: [(Int, Double)] = []
        timestamped.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            if let date = item.creationDate {
                timestamped.append((index, date.timeIntervalSince1970))
            } else {
                needed.insert(index)
            }
        }

        timestamped.sort { $0.1 < $1.1 }
        if timestamped.count >= 2 {
            for i in 0..<(timestamped.count - 1) {
                let t0 = timestamped[i].1
                let t1 = timestamped[i + 1].1
                let delta = abs(t1 - t0)
                if delta < 2.0 {
                    // Skip slow EXIF file opens on large bursts when PhotoKit already provides distinct fractional seconds
                    let t0HasSubsec = abs(t0 - t0.rounded()) > 0.0005
                    let t1HasSubsec = abs(t1 - t1.rounded()) > 0.0005
                    if delta < 0.001 || !t0HasSubsec || !t1HasSubsec {
                        needed.insert(timestamped[i].0)
                        needed.insert(timestamped[i + 1].0)
                    }
                }
            }
        }
        return needed.sorted()
    }

    static func readExifTimestampSync(url: URL) -> Double? {
        autoreleasepool {
            let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                return nil
            }
            return parseExifTimestamp(from: properties)
        }
    }

    static func parseExifTimestamp(
        from imageProperties: [CFString: Any],
        fallbackTimeZone: TimeZone = .current
    ) -> Double? {
        guard let exif = imageProperties[kCGImagePropertyExifDictionary] as? [CFString: Any] else {
            return nil
        }

        let dateString = (exif[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (exif[kCGImagePropertyExifDateTimeDigitized] as? String)
        let offsetString = (exif[kCGImagePropertyExifOffsetTimeOriginal] as? String)
            ?? (exif[kCGImagePropertyExifOffsetTimeDigitized] as? String)
            ?? (exif[kCGImagePropertyExifOffsetTime] as? String)
        let subsecString = (exif[kCGImagePropertyExifSubsecTimeOriginal] as? String)
            ?? (exif[kCGImagePropertyExifSubsecTimeDigitized] as? String)
            ?? (exif[kCGImagePropertyExifSubsecTime] as? String)

        return parseExifTimestamp(
            dateTimeOriginal: dateString,
            offsetTimeOriginal: offsetString,
            subsecTimeOriginal: subsecString,
            fallbackTimeZone: fallbackTimeZone
        )
    }

    static func parseExifTimestamp(
        dateTimeOriginal: String?,
        offsetTimeOriginal: String?,
        subsecTimeOriginal: String?,
        fallbackTimeZone: TimeZone = .current
    ) -> Double? {
        guard let rawDate = dateTimeOriginal?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawDate.isEmpty else {
            return nil
        }

        let timeZone = parseOffsetTimeZone(offsetTimeOriginal) ?? fallbackTimeZone
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"

        guard let baseDate = formatter.date(from: rawDate) else {
            return nil
        }

        let fractional = parseSubsecondFraction(subsecTimeOriginal)
        return baseDate.timeIntervalSince1970 + fractional
    }

    /// Parses EXIF subsecond digits as a decimal fraction ("45" -> 0.45s, "045" -> 0.045s).
    static func parseSubsecondFraction(_ raw: String?) -> Double {
        guard let raw else { return 0.0 }
        let digits = raw.filter { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty else { return 0.0 }
        return Double("0." + digits) ?? 0.0
    }

    static func parseOffsetTimeZone(_ offsetString: String?) -> TimeZone? {
        guard let trimmed = offsetString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        if trimmed == "Z" || trimmed == "z" {
            return TimeZone(secondsFromGMT: 0)
        }
        let sign: Int
        if trimmed.hasPrefix("+") {
            sign = 1
        } else if trimmed.hasPrefix("-") {
            sign = -1
        } else {
            return nil
        }
        let body = trimmed.dropFirst()
        let parts = body.split(separator: ":")
        let hours: Int
        let minutes: Int
        if parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]) {
            hours = h
            minutes = m
        } else if body.count == 4,
                  let h = Int(body.prefix(2)),
                  let m = Int(body.suffix(2)) {
            hours = h
            minutes = m
        } else {
            return nil
        }
        return TimeZone(secondsFromGMT: sign * (hours * 3600 + minutes * 60))
    }

    static func extractTrailingNumber(from filename: String?) -> Int? {
        guard let filename, !filename.isEmpty else { return nil }
        let stem = (filename as NSString).deletingPathExtension
        var digits = ""
        for ch in stem.reversed() {
            if ch.isASCII && ch.isNumber {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            }
        }
        guard !digits.isEmpty else { return nil }
        return Int(String(digits.reversed()))
    }

    private static func resolveOriginalFileURL(for asset: PHAsset) async -> URL? {
        await withCheckedContinuation { continuation in
            let options = PHContentEditingInputRequestOptions()
            options.isNetworkAccessAllowed = false
            // Return true so PhotoKit provides the raw original file URL without re-rendering adjustments
            options.canHandleAdjustmentData = { _ in true }

            asset.requestContentEditingInput(with: options) { input, _ in
                continuation.resume(returning: input?.fullSizeImageURL)
            }
        }
    }
}
