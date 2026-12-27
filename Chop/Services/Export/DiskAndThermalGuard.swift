import Foundation
import Vision
import os

struct DiskSpaceCheckResult: Sendable {
    let availableBytes: Int64
    let requiredBytes: Int64

    var isSufficient: Bool {
        availableBytes >= requiredBytes
    }
}

enum DiskGuardError: LocalizedError, Sendable {
    case insufficientSpace(requiredBytes: Int64, availableBytes: Int64)

    var errorDescription: String? {
        switch self {
        case let .insufficientSpace(requiredBytes, availableBytes):
            let reqMB = max(1, Int((Double(requiredBytes) / (1024 * 1024)).rounded()))
            let availMB = max(0, Int((Double(availableBytes) / (1024 * 1024)).rounded()))
            return "Bộ nhớ máy không đủ (cần ~\(reqMB) MB trống, hiện còn \(availMB) MB)."
        }
    }
}

struct ThermalPolicy: Sendable {
    let thermalState: ProcessInfo.ThermalState
    let decodeConcurrency: Int
    let flowAccuracy: VNGenerateOpticalFlowRequest.ComputationAccuracy
    let cooldownMillisecondsEvery5Frames: UInt64
    let isThrottling: Bool
}

final class DiskAndThermalGuard: @unchecked Sendable {
    static let shared = DiskAndThermalGuard()
    static let requiredHeadroomMultiplier: Double = 2.5

    private let lock = OSAllocatedUnfairLock(initialState: ProcessInfo.processInfo.thermalState)
    private var token: NSObjectProtocol?

    var currentThermalState: ProcessInfo.ThermalState {
        lock.withLock { $0 }
    }

    private init() {
        token = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            let next = ProcessInfo.processInfo.thermalState
            self?.lock.withLock { $0 = next }
        }
    }

    deinit {
        if let token {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func policy(for quality: ExportQuality) -> ThermalPolicy {
        let state = currentThermalState
        switch state {
        case .nominal, .fair:
            return ThermalPolicy(
                thermalState: state,
                decodeConcurrency: 2,
                flowAccuracy: quality == .maximum ? .high : .medium,
                cooldownMillisecondsEvery5Frames: 0,
                isThrottling: false
            )
        case .serious:
            return ThermalPolicy(
                thermalState: state,
                decodeConcurrency: 1,
                flowAccuracy: .low,
                cooldownMillisecondsEvery5Frames: 0,
                isThrottling: true
            )
        case .critical:
            return ThermalPolicy(
                thermalState: state,
                decodeConcurrency: 1,
                flowAccuracy: .low,
                cooldownMillisecondsEvery5Frames: 120,
                isThrottling: true
            )
        @unknown default:
            return ThermalPolicy(
                thermalState: state,
                decodeConcurrency: 1,
                flowAccuracy: .medium,
                cooldownMillisecondsEvery5Frames: 0,
                isThrottling: false
            )
        }
    }

    func availableDiskSpaceBytes() -> Int64 {
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        if let values = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        if let values = try? homeURL.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity {
            return Int64(capacity)
        }
        return Int64.max
    }

    func checkDiskSpace(estimatedOutputBytes: Int64) throws {
        let required = max(25 * 1024 * 1024, Int64((Double(estimatedOutputBytes) * Self.requiredHeadroomMultiplier).rounded()))
        let available = availableDiskSpaceBytes()
        if available < required {
            throw DiskGuardError.insufficientSpace(requiredBytes: required, availableBytes: available)
        }
    }
}
