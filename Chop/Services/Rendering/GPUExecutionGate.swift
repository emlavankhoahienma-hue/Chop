import Foundation
import Metal
import UIKit
import os

enum GPUExecutionError: LocalizedError, Sendable {
    case applicationInBackground
    case metalUnavailable
    case commandBufferCreationFailed

    var errorDescription: String? {
        switch self {
        case .applicationInBackground:
            return "Ứng dụng đang ở nền, tạm dừng tác vụ GPU."
        case .metalUnavailable:
            return "Không khởi tạo được thiết bị đồ họa Metal."
        case .commandBufferCreationFailed:
            return "Không tạo được hàng đợi lệnh GPU."
        }
    }
}

final class GPUExecutionGate: @unchecked Sendable {
    static let shared = GPUExecutionGate()

    private struct GateState {
        var isBackgrounded: Bool = false
        var activeCommandBuffers: [MTLCommandBuffer] = []
        var backgroundObservers: [UUID: @Sendable () -> Void] = [:]
        var foregroundObservers: [UUID: @Sendable () -> Void] = [:]
    }

    private let lock = OSAllocatedUnfairLock(initialState: GateState())
    private var notificationTokens: [NSObjectProtocol] = []

    var isBackgrounded: Bool {
        lock.withLock { $0.isBackgrounded }
    }

    private init() {
        let center = NotificationCenter.default
        // queue: nil runs synchronously before UIApplication finishes transitioning to background
        let bgToken = center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleDidEnterBackground()
        }
        let fgToken = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleWillEnterForeground()
        }
        notificationTokens = [bgToken, fgToken]
    }

    deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func checkPermitted() throws {
        let blocked = lock.withLock { $0.isBackgrounded }
        if blocked {
            throw GPUExecutionError.applicationInBackground
        }
    }

    @discardableResult
    func addLifecycleObserver(
        onBackground: @escaping @Sendable () -> Void,
        onForeground: @escaping @Sendable () -> Void
    ) -> UUID {
        let id = UUID()
        lock.withLock { state in
            state.backgroundObservers[id] = onBackground
            state.foregroundObservers[id] = onForeground
        }
        return id
    }

    func removeLifecycleObserver(_ id: UUID) {
        lock.withLock { state in
            state.backgroundObservers.removeValue(forKey: id)
            state.foregroundObservers.removeValue(forKey: id)
        }
    }

    func performMetalWork<T>(
        on queue: MTLCommandQueue,
        _ encode: (MTLCommandBuffer) throws -> T
    ) throws -> T {
        let commandBuffer: MTLCommandBuffer = try lock.withLock { state in
            if state.isBackgrounded {
                throw GPUExecutionError.applicationInBackground
            }
            guard let buffer = queue.makeCommandBuffer() else {
                throw GPUExecutionError.commandBufferCreationFailed
            }
            state.activeCommandBuffers.append(buffer)
            return buffer
        }

        defer {
            lock.withLock { state in
                state.activeCommandBuffers.removeAll { $0 === commandBuffer }
            }
        }

        let result = try encode(commandBuffer)
        if commandBuffer.status == .notEnqueued {
            commandBuffer.commit()
        }
        commandBuffer.waitUntilCompleted()
        return result
    }

    func registerAndCommitPreviewBuffer(_ commandBuffer: MTLCommandBuffer) -> Bool {
        let allowed = lock.withLock { state -> Bool in
            guard !state.isBackgrounded else { return false }
            state.activeCommandBuffers.append(commandBuffer)
            return true
        }
        guard allowed else { return false }

        commandBuffer.addCompletedHandler { [weak self] finished in
            self?.lock.withLock { state in
                state.activeCommandBuffers.removeAll { $0 === finished }
            }
        }
        commandBuffer.commit()
        return true
    }

    func handleDidEnterBackground() {
        let snapshot: ([MTLCommandBuffer], [@Sendable () -> Void]) = lock.withLock { state in
            state.isBackgrounded = true
            let buffers = state.activeCommandBuffers
            state.activeCommandBuffers.removeAll()
            let observers = Array(state.backgroundObservers.values)
            return (buffers, observers)
        }

        for buffer in snapshot.0 {
            if buffer.status == .committed || buffer.status == .scheduled || buffer.status == .enqueued {
                buffer.waitUntilCompleted()
            }
        }

        for observer in snapshot.1 {
            observer()
        }
    }

    func handleWillEnterForeground() {
        let observers: [@Sendable () -> Void] = lock.withLock { state in
            state.isBackgrounded = false
            return Array(state.foregroundObservers.values)
        }
        for observer in observers {
            observer()
        }
    }
}
