import Foundation
import CoreVideo
import ImageIO
import Metal
import MetalKit
import Photos
import QuartzCore
import SwiftUI
import UIKit
import os

final class PreviewFrameLRUCache: @unchecked Sendable {
    private struct Entry {
        let buffer: CVPixelBuffer
        let byteSize: Int
    }

    private let maxBytes: Int
    private let lock = OSAllocatedUnfairLock(initialState: CacheState())

    private struct CacheState {
        var entries: [Int: Entry] = [:]
        var accessOrder: [Int] = []
        var totalBytes: Int = 0
    }

    init(maxMegabytes: Int = 48) {
        self.maxBytes = maxMegabytes * 1024 * 1024
    }

    func buffer(forIndex index: Int) -> CVPixelBuffer? {
        lock.withLock { state in
            guard let entry = state.entries[index] else { return nil }
            if let pos = state.accessOrder.firstIndex(of: index) {
                state.accessOrder.remove(at: pos)
            }
            state.accessOrder.append(index)
            return entry.buffer
        }
    }

    func insert(_ buffer: CVPixelBuffer, forIndex index: Int) {
        let bytes = CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer)
        lock.withLock { state in
            if let existing = state.entries.removeValue(forKey: index) {
                state.totalBytes -= existing.byteSize
                state.accessOrder.removeAll { $0 == index }
            }
            state.entries[index] = Entry(buffer: buffer, byteSize: bytes)
            state.accessOrder.append(index)
            state.totalBytes += bytes

            while state.totalBytes > maxBytes, !state.accessOrder.isEmpty {
                let oldest = state.accessOrder.removeFirst()
                if let removed = state.entries.removeValue(forKey: oldest) {
                    state.totalBytes -= removed.byteSize
                }
            }
        }
    }

    func currentBytes() -> Int {
        lock.withLock { $0.totalBytes }
    }

    func clear() {
        lock.withLock { state in
            state.entries.removeAll()
            state.accessOrder.removeAll()
            state.totalBytes = 0
        }
    }
}

private struct PreviewFlowKey: Hashable, Sendable {
    let sourceIndex: Int
    let targetIndex: Int
}

final class PreviewFlowLRUCache: @unchecked Sendable {
    private struct State {
        var entries: [PreviewFlowKey: OpticalFlowPairResult] = [:]
        var order: [PreviewFlowKey] = []
    }

    private let maxEntries: Int
    private let lock = OSAllocatedUnfairLock(initialState: State())

    init(maxEntries: Int = 6) {
        self.maxEntries = maxEntries
    }

    func flow(from src: Int, to dst: Int) -> OpticalFlowPairResult? {
        let key = PreviewFlowKey(sourceIndex: src, targetIndex: dst)
        return lock.withLock { state in
            guard let value = state.entries[key] else { return nil }
            if let idx = state.order.firstIndex(of: key) {
                state.order.remove(at: idx)
            }
            state.order.append(key)
            return value
        }
    }

    func insert(_ result: OpticalFlowPairResult, from src: Int, to dst: Int) {
        let key = PreviewFlowKey(sourceIndex: src, targetIndex: dst)
        lock.withLock { state in
            state.entries[key] = result
            state.order.removeAll { $0 == key }
            state.order.append(key)
            while state.order.count > maxEntries, !state.order.isEmpty {
                let oldest = state.order.removeFirst()
                state.entries.removeValue(forKey: oldest)
            }
        }
    }

    func clear() {
        lock.withLock { state in
            state.entries.removeAll()
            state.order.removeAll()
        }
    }
}

private struct PreviewQuadUniforms {
    var scale: SIMD2<Float>
    var pad: SIMD2<Float> = .zero
}

@MainActor
@Observable
final class PreviewPlaybackController {
    var items: [FrameSourceItem]
    var configuration: ExportConfiguration
    var isPlaying: Bool = true
    var currentFrameIndex: Int = 0
    var isSmoothingPreview: Bool = false
    var isFirstFrameReady: Bool = false
    var skippedCorruptCount: Int = 0
    var filmstripThumbnails: [UIImage] = []
    var currentPlan: TimelinePlan?

    let previewLongEdge: Int
    let frameCache = PreviewFrameLRUCache(maxMegabytes: 48)
    let flowCache = PreviewFlowLRUCache(maxEntries: 6)

    @ObservationIgnored private let decoder = ImageDownsampleDecoder()
    @ObservationIgnored private let audioPlayer = SyncedAudioPreviewPlayer()
    @ObservationIgnored private var flowEngine: OpticalFlowEngine?
    @ObservationIgnored private var assetCache: [String: PHAsset] = [:]
    @ObservationIgnored private let invalidIndicesLock = OSAllocatedUnfairLock(initialState: Set<Int>())
    @ObservationIgnored private let inFlightLock = OSAllocatedUnfairLock(initialState: Set<Int>())
    @ObservationIgnored private let decodeSemaphore = AsyncSemaphore(value: 2)
    @ObservationIgnored private var decodeTask: Task<Void, Never>?
    @ObservationIgnored private var flowTask: Task<Void, Never>?
    @ObservationIgnored private var filmstripTask: Task<Void, Never>?
    @ObservationIgnored private var lastTickTime: CFTimeInterval = 0
    @ObservationIgnored private var frameAccumulator: Double = 0
    @ObservationIgnored private var previewTargetSize: CGSize = CGSize(width: 720, height: 540)
    @ObservationIgnored private var lastValidBuffer: CVPixelBuffer?

    init(items: [FrameSourceItem], configuration: ExportConfiguration) {
        self.items = items
        self.configuration = configuration
        self.previewLongEdge = items.count > 40 ? 540 : 720
        self.assetCache = BurstLibraryService.shared.fetchExistingAssets(for: items)
        self.flowEngine = try? OpticalFlowEngine(decoder: decoder)
        self.previewTargetSize = Self.computePreviewBufferSize(
            firstItemSize: items.first?.pixelSize ?? CGSize(width: 4032, height: 3024),
            longEdge: self.previewLongEdge
        )
        rebuildTimeline()
    }

    var primarySourcePixelSize: CGSize {
        items.first?.pixelSize ?? CGSize(width: 4032, height: 3024)
    }

    var trimmedFrameCount: Int {
        max(0, configuration.trimEndIndex - configuration.trimStartIndex + 1)
    }

    var activeDurationSeconds: Double {
        currentPlan?.durationSeconds ?? 0
    }

    var currentPlaybackSeconds: Double {
        Double(currentFrameIndex) / Double(TimelinePlan.fps)
    }

    var normalizedPlayheadProgress: Double {
        guard let plan = currentPlan, plan.totalFrameCount > 1 else { return 0 }
        return Double(currentFrameIndex) / Double(plan.totalFrameCount - 1)
    }

    func start() {
        loadFirstFrameAndWarmCache()
        loadFilmstripThumbnails()
        audioPlayer.update(configuration: configuration.audioTrack, videoDurationSeconds: activeDurationSeconds)
    }

    func stop() {
        audioPlayer.stopAndClear()
        decodeTask?.cancel()
        flowTask?.cancel()
        filmstripTask?.cancel()
        frameCache.clear()
        flowCache.clear()
        inFlightLock.withLock { $0.removeAll() }
        lastValidBuffer = nil
        flowEngine?.flushCaches()
    }

    func pauseAudio() {
        audioPlayer.pause()
    }

    func rebuildTimeline() {
        currentPlan = try? TimelineSequenceBuilder.build(
            items: items,
            configuration: configuration,
            forExport: false
        )
        if let plan = currentPlan, currentFrameIndex >= plan.totalFrameCount {
            currentFrameIndex = 0
        }
        audioPlayer.update(configuration: configuration.audioTrack, videoDurationSeconds: activeDurationSeconds)
        prefetchLookahead(aroundPlanFrame: currentFrameIndex)
        restartBackgroundFlowPrecompute()
    }

    func scrub(toNormalizedProgress progress: Double) {
        guard let plan = currentPlan, plan.totalFrameCount > 0 else { return }
        let clamped = max(0, min(1, progress))
        currentFrameIndex = Int((clamped * Double(plan.totalFrameCount - 1)).rounded())
        audioPlayer.sync(videoTimeSeconds: currentPlaybackSeconds, isPlaying: false)
        prefetchLookahead(aroundPlanFrame: currentFrameIndex)
    }

    func advancePlaybackIfNeeded(timestamp: CFTimeInterval) -> TimelineFrameSpec? {
        guard let plan = currentPlan, plan.totalFrameCount > 0 else { return nil }

        if isPlaying {
            if lastTickTime == 0 {
                lastTickTime = timestamp
            } else {
                let dt = min(0.1, max(0, timestamp - lastTickTime))
                lastTickTime = timestamp
                frameAccumulator += dt * Double(TimelinePlan.fps)
                let step = Int(frameAccumulator)
                if step > 0 {
                    frameAccumulator -= Double(step)
                    currentFrameIndex = (currentFrameIndex + step) % plan.totalFrameCount
                }
            }
        } else {
            lastTickTime = timestamp
        }

        audioPlayer.sync(videoTimeSeconds: currentPlaybackSeconds, isPlaying: isPlaying)
        let spec = plan.frameSpec(at: currentFrameIndex)
        prefetchLookahead(aroundPlanFrame: currentFrameIndex)
        return spec
    }

    func resolveBuffer(forIndex index: Int) -> CVPixelBuffer? {
        if let buf = frameCache.buffer(forIndex: index) {
            lastValidBuffer = buf
            return buf
        }
        for offset in 1...8 {
            if index - offset >= 0, let prev = frameCache.buffer(forIndex: index - offset) {
                lastValidBuffer = prev
                return prev
            }
            if index + offset < items.count, let next = frameCache.buffer(forIndex: index + offset) {
                lastValidBuffer = next
                return next
            }
        }
        return lastValidBuffer
    }

    func cachedFlow(from src: Int, to dst: Int) -> OpticalFlowPairResult? {
        guard configuration.smoothInterpolation else { return nil }
        return flowCache.flow(from: src, to: dst)
    }

    func opticalFlowEngine() -> OpticalFlowEngine? {
        flowEngine
    }

    private func loadFirstFrameAndWarmCache() {
        decodeTask?.cancel()
        let itemsSnapshot = items
        let assetsSnapshot = assetCache
        let targetSize = previewTargetSize
        let startIdx = max(0, min(itemsSnapshot.count - 1, configuration.trimStartIndex))

        decodeTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self, !itemsSnapshot.isEmpty else { return }

            // Decode the very first frame immediately so preview renders in < 100ms
            if let firstBuf = await self.decodeSinglePreviewFrame(
                item: itemsSnapshot[startIdx],
                assetCache: assetsSnapshot,
                targetSize: targetSize
            ) {
                self.frameCache.insert(firstBuf, forIndex: startIdx)
                await MainActor.run {
                    self.lastValidBuffer = firstBuf
                    self.isFirstFrameReady = true
                }
            } else {
                self.markInvalidIndex(startIdx)
            }

            // Warm initial sliding window around trim start within 48MB LRU budget
            let windowLimit = min(itemsSnapshot.count, 32)
            for offset in 1..<windowLimit {
                if Task.isCancelled { return }
                let idx = (startIdx + offset) % itemsSnapshot.count
                if self.frameCache.buffer(forIndex: idx) != nil || self.isInvalidIndex(idx) {
                    continue
                }
                if !self.tryClaimInFlight(idx) { continue }
                let decoded = await self.decodeSinglePreviewFrame(
                    item: itemsSnapshot[idx],
                    assetCache: assetsSnapshot,
                    targetSize: targetSize
                )
                self.releaseInFlight(idx)

                if let buf = decoded {
                    self.frameCache.insert(buf, forIndex: idx)
                    let ready = await self.isFirstFrameReady
                    if !ready {
                        await MainActor.run {
                            self.lastValidBuffer = buf
                            self.isFirstFrameReady = true
                        }
                    }
                } else {
                    self.markInvalidIndex(idx)
                }
            }

            await MainActor.run {
                self.isFirstFrameReady = true
                self.restartBackgroundFlowPrecompute()
            }
        }
    }

    private func prefetchLookahead(aroundPlanFrame frameIndex: Int) {
        guard let plan = currentPlan, !plan.pairs.isEmpty else { return }
        let currentSpec = plan.frameSpec(at: frameIndex)

        var candidateIndices: [Int] = []
        candidateIndices.reserveCapacity(14)

        func appendIfNeeded(_ idx: Int) {
            guard idx >= 0 && idx < items.count else { return }
            guard !candidateIndices.contains(idx) else { return }
            guard frameCache.buffer(forIndex: idx) == nil else { return }
            guard !isInvalidIndex(idx) else { return }
            if tryClaimInFlight(idx) {
                candidateIndices.append(idx)
            }
        }

        appendIfNeeded(currentSpec.sourceIndex)
        appendIfNeeded(currentSpec.targetIndex)

        // Prefetch up to 10 pairs ahead in the active timeline direction (works for Forward, Reverse, Boomerang)
        let pairCount = plan.pairs.count
        for step in 1...min(10, pairCount) {
            let pair = plan.pairs[(currentSpec.pairIndex + step) % pairCount]
            appendIfNeeded(pair.sourceIndex)
            appendIfNeeded(pair.targetIndex)
            if candidateIndices.count >= 8 { break }
        }

        guard !candidateIndices.isEmpty else { return }

        let itemsSnapshot = items
        let assetsSnapshot = assetCache
        let targetSize = previewTargetSize

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            for idx in candidateIndices {
                defer { self.releaseInFlight(idx) }
                if Task.isCancelled { continue }
                await self.decodeSemaphore.wait()
                let buf = await self.decodeSinglePreviewFrame(
                    item: itemsSnapshot[idx],
                    assetCache: assetsSnapshot,
                    targetSize: targetSize
                )
                await self.decodeSemaphore.signal()

                if let buf {
                    self.frameCache.insert(buf, forIndex: idx)
                    let ready = await self.isFirstFrameReady
                    if !ready {
                        await MainActor.run {
                            self.lastValidBuffer = buf
                            self.isFirstFrameReady = true
                        }
                    }
                } else {
                    self.markInvalidIndex(idx)
                }
            }
        }
    }

    private func restartBackgroundFlowPrecompute() {
        flowTask?.cancel()
        guard configuration.smoothInterpolation,
              let plan = currentPlan,
              let engine = flowEngine else {
            isSmoothingPreview = false
            return
        }

        let pairsToWarm = Array(plan.pairs.prefix(6))
        guard !pairsToWarm.isEmpty else {
            isSmoothingPreview = false
            return
        }

        let allCached = pairsToWarm.allSatisfy { flowCache.flow(from: $0.sourceIndex, to: $0.targetIndex) != nil }
        if allCached {
            isSmoothingPreview = false
            return
        }

        isSmoothingPreview = true
        let itemsSnapshot = items
        let assetsSnapshot = assetCache
        let targetSize = previewTargetSize

        flowTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            for pair in pairsToWarm {
                if Task.isCancelled { break }
                if self.flowCache.flow(from: pair.sourceIndex, to: pair.targetIndex) != nil {
                    continue
                }

                let bufA: CVPixelBuffer?
                if let cached = self.frameCache.buffer(forIndex: pair.sourceIndex) {
                    bufA = cached
                } else {
                    bufA = await self.decodeSinglePreviewFrame(
                        item: itemsSnapshot[pair.sourceIndex],
                        assetCache: assetsSnapshot,
                        targetSize: targetSize
                    )
                    if let bufA { self.frameCache.insert(bufA, forIndex: pair.sourceIndex) }
                }

                let bufB: CVPixelBuffer?
                if let cached = self.frameCache.buffer(forIndex: pair.targetIndex) {
                    bufB = cached
                } else {
                    bufB = await self.decodeSinglePreviewFrame(
                        item: itemsSnapshot[pair.targetIndex],
                        assetCache: assetsSnapshot,
                        targetSize: targetSize
                    )
                    if let bufB { self.frameCache.insert(bufB, forIndex: pair.targetIndex) }
                }

                guard let a = bufA, let b = bufB else { continue }
                if let result = try? engine.computeFlowPairSync(
                    frameA: a,
                    frameB: b,
                    accuracy: .low,
                    maxAnalysisLongEdge: 480
                ) {
                    self.flowCache.insert(result, from: pair.sourceIndex, to: pair.targetIndex)
                }
            }
            await MainActor.run {
                self.isSmoothingPreview = false
            }
        }
    }

    private func loadFilmstripThumbnails() {
        filmstripTask?.cancel()
        let itemsSnapshot = items
        let assetsSnapshot = assetCache
        let slotCount = min(10, itemsSnapshot.count)
        guard slotCount > 0 else { return }

        filmstripTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var thumbs: [UIImage] = []
            thumbs.reserveCapacity(slotCount)

            for slot in 0..<slotCount {
                if Task.isCancelled { return }
                let idx: Int
                if slotCount == 1 {
                    idx = 0
                } else {
                    idx = Int((Double(slot) / Double(slotCount - 1) * Double(itemsSnapshot.count - 1)).rounded())
                }
                let item = itemsSnapshot[min(itemsSnapshot.count - 1, idx)]
                if let asset = BurstLibraryService.shared.resolveAsset(for: item, assetCache: assetsSnapshot) {
                    if let img = await BurstLibraryService.shared.loadThumbnail(
                        for: asset,
                        targetSize: CGSize(width: 140, height: 140)
                    ) {
                        thumbs.append(img)
                    }
                } else if let url = item.stagedFileURL,
                          let img = Self.loadSmallFileThumbnailSync(url: url, maxPixel: 140) {
                    thumbs.append(img)
                }
            }

            let finalThumbs = thumbs
            await MainActor.run {
                self.filmstripThumbnails = finalThumbs
            }
        }
    }

    private nonisolated func tryClaimInFlight(_ index: Int) -> Bool {
        inFlightLock.withLock { set in
            set.insert(index).inserted
        }
    }

    private nonisolated func releaseInFlight(_ index: Int) {
        inFlightLock.withLock { set in
            set.remove(index)
        }
    }

    private nonisolated func isInvalidIndex(_ index: Int) -> Bool {
        invalidIndicesLock.withLock { $0.contains(index) }
    }

    private nonisolated func markInvalidIndex(_ index: Int) {
        let totalInvalid = invalidIndicesLock.withLock { set -> Int in
            set.insert(index)
            return set.count
        }
        Task { @MainActor [weak self] in
            self?.skippedCorruptCount = totalInvalid
        }
    }

    private nonisolated func decodeSinglePreviewFrame(
        item: FrameSourceItem,
        assetCache: [String: PHAsset],
        targetSize: CGSize
    ) async -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Int(targetSize.width),
            kCVPixelBufferHeightKey: Int(targetSize.height),
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            Int(targetSize.width),
            Int(targetSize.height),
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        ) == kCVReturnSuccess, let buffer = pixelBuffer else {
            return nil
        }

        // Fast preview path: use iOS hardware thumbnail/medium cache for PhotoKit assets (~5ms/frame)
        if let asset = BurstLibraryService.shared.resolveAsset(for: item, assetCache: assetCache) {
            let requestSize = CGSize(
                width: max(targetSize.width * 1.5, 640),
                height: max(targetSize.height * 1.5, 640)
            )
            if let uiImage = await BurstLibraryService.shared.loadPreviewUIImage(for: asset, targetSize: requestSize),
               (try? decoder.renderUIImageSync(uiImage, targetSize: targetSize, aspectFill: false, into: buffer)) != nil {
                return buffer
            }
        }

        do {
            try await decoder.decodeItem(
                item,
                assetCache: assetCache,
                targetSize: targetSize,
                aspectFill: false,
                into: buffer
            )
            return buffer
        } catch {
            return nil
        }
    }

    private nonisolated static func loadSmallFileThumbnailSync(url: URL, maxPixel: Int) -> UIImage? {
        autoreleasepool {
            let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary) else { return nil }
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCache: false
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else { return nil }
            return UIImage(cgImage: cg)
        }
    }

    private static func computePreviewBufferSize(firstItemSize: CGSize, longEdge: Int) -> CGSize {
        let w = max(1.0, Double(firstItemSize.width))
        let h = max(1.0, Double(firstItemSize.height))
        let scale = Double(longEdge) / max(w, h)
        let outW = max(128, (Int((w * scale).rounded()) / 2) * 2)
        let outH = max(128, (Int((h * scale).rounded()) / 2) * 2)
        return CGSize(width: outW, height: outH)
    }
}

struct MetalPreviewView: UIViewRepresentable {
    let controller: PreviewPlaybackController
    let aspectRatio: AspectRatioOption

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller, aspectRatio: aspectRatio)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView()
        view.device = MTLCreateSystemDefaultDevice()
        view.preferredFramesPerSecond = 60
        view.enableSetNeedsDisplay = false
        view.isPaused = false
        view.framebufferOnly = true
        view.isOpaque = false
        view.backgroundColor = .clear
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        if let metalLayer = view.layer as? CAMetalLayer {
            metalLayer.colorspace = ImageDownsampleDecoder.displayP3ColorSpace
            metalLayer.isOpaque = false
        }
        view.delegate = context.coordinator
        context.coordinator.configure(view: view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.aspectRatio = aspectRatio
        context.coordinator.controller = controller
    }

    static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        uiView.isPaused = true
        coordinator.teardown()
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        var controller: PreviewPlaybackController
        var aspectRatio: AspectRatioOption

        private var device: MTLDevice?
        private var commandQueue: MTLCommandQueue?
        private var renderPipeline: MTLRenderPipelineState?
        private var warpPipeline: MTLComputePipelineState?
        private var textureCache: CVMetalTextureCache?
        private var warpOutputTexture: MTLTexture?
        private var lifecycleToken: UUID?
        private weak var mtkView: MTKView?

        init(controller: PreviewPlaybackController, aspectRatio: AspectRatioOption) {
            self.controller = controller
            self.aspectRatio = aspectRatio
        }

        func configure(view: MTKView) {
            self.mtkView = view
            guard let device = view.device,
                  let queue = device.makeCommandQueue(),
                  let library = device.makeDefaultLibrary(),
                  let vFunc = library.makeFunction(name: "previewVertex"),
                  let fFunc = library.makeFunction(name: "previewFragment") else {
                return
            }

            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vFunc
            desc.fragmentFunction = fFunc
            desc.colorAttachments[0].pixelFormat = view.colorPixelFormat

            self.device = device
            self.commandQueue = queue
            self.renderPipeline = try? device.makeRenderPipelineState(descriptor: desc)
            if let warpFunc = library.makeFunction(name: "bidirectionalWarp") {
                self.warpPipeline = try? device.makeComputePipelineState(function: warpFunc)
            }

            var cache: CVMetalTextureCache?
            if CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess {
                self.textureCache = cache
            }

            lifecycleToken = GPUExecutionGate.shared.addLifecycleObserver(
                onBackground: { [weak view] in
                    DispatchQueue.main.async { view?.isPaused = true }
                },
                onForeground: { [weak view] in
                    DispatchQueue.main.async { view?.isPaused = false }
                }
            )
        }

        func teardown() {
            if let token = lifecycleToken {
                GPUExecutionGate.shared.removeLifecycleObserver(token)
                lifecycleToken = nil
            }
            warpOutputTexture = nil
            if let cache = textureCache {
                CVMetalTextureCacheFlush(cache, 0)
            }
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard !GPUExecutionGate.shared.isBackgrounded else { return }
            let drawableSize = view.drawableSize
            guard drawableSize.width >= 2, drawableSize.height >= 2 else { return }

            guard let commandQueue,
                  let renderPipeline,
                  let drawable = view.currentDrawable,
                  let passDesc = view.currentRenderPassDescriptor else {
                return
            }

            let now = CACurrentMediaTime()
            let spec = MainActor.assumeIsolated { controller.advancePlaybackIfNeeded(timestamp: now) }

            let bufA = spec.flatMap { s in MainActor.assumeIsolated { controller.resolveBuffer(forIndex: s.sourceIndex) } }
            let bufB = spec.flatMap { s in MainActor.assumeIsolated { controller.resolveBuffer(forIndex: s.targetIndex) } }
            let flow = spec.flatMap { s in MainActor.assumeIsolated { controller.cachedFlow(from: s.sourceIndex, to: s.targetIndex) } }
            let smooth = MainActor.assumeIsolated { controller.configuration.smoothInterpolation }

            guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }

            guard let spec,
                  let primaryBuf = (spec.alpha < 0.5 ? (bufA ?? bufB) : (bufB ?? bufA)),
                  let primaryTex = makeTexture(from: primaryBuf, format: .bgra8Unorm) else {
                // Present transparent clear pass until first frame arrives so background blends cleanly
                if let clearEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) {
                    clearEncoder.endEncoding()
                }
                commandBuffer.present(drawable)
                _ = GPUExecutionGate.shared.registerAndCommitPreviewBuffer(commandBuffer)
                return
            }

            var displayTexture: MTLTexture = primaryTex

            if smooth,
               !spec.isExactSourceFrame,
               let flow,
               !flow.sceneCutTriggered,
               let f01 = flow.flow01,
               let f10 = flow.flow10,
               let bufA,
               let bufB,
               let texA = makeTexture(from: bufA, format: .bgra8Unorm),
               let texB = makeTexture(from: bufB, format: .bgra8Unorm),
               let texF01 = makeTexture(from: f01, format: .rg16Float),
               let texF10 = makeTexture(from: f10, format: .rg16Float),
               let warpPipeline,
               let outTex = ensureWarpOutputTexture(width: texA.width, height: texA.height),
               let computeEncoder = commandBuffer.makeComputeCommandEncoder() {
                let flowW = CVPixelBufferGetWidth(f01)
                let flowH = CVPixelBufferGetHeight(f01)
                let diagonal = sqrt(Float(flowW * flowW + flowH * flowH))
                let refScale720 = min(1.0, 1280.0 / Float(max(1, max(flowW, flowH))))
                var warpUniforms = FlowWarpUniforms(
                    alpha: spec.alpha,
                    flowWidth: Float(flowW),
                    flowHeight: Float(flowH),
                    flowYSign: OpticalFlowEngine.flowYAxisSign,
                    diagonalPixels: diagonal,
                    refScale720: refScale720,
                    disableWarp: 0
                )

                computeEncoder.setComputePipelineState(warpPipeline)
                computeEncoder.setTexture(texA, index: 0)
                computeEncoder.setTexture(texB, index: 1)
                computeEncoder.setTexture(texF01, index: 2)
                computeEncoder.setTexture(texF10, index: 3)
                computeEncoder.setTexture(outTex, index: 4)
                computeEncoder.setBytes(&warpUniforms, length: MemoryLayout<FlowWarpUniforms>.stride, index: 0)

                let w = warpPipeline.threadExecutionWidth
                let h = max(1, warpPipeline.maxTotalThreadsPerThreadgroup / w)
                let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
                let groups = MTLSize(
                    width: (outTex.width + w - 1) / w,
                    height: (outTex.height + h - 1) / h,
                    depth: 1
                )
                computeEncoder.dispatchThreadgroups(groups, threadsPerThreadgroup: threadsPerGroup)
                computeEncoder.endEncoding()
                displayTexture = outTex
            }

            let texAspect = Float(displayTexture.width) / max(1, Float(displayTexture.height))
            let viewAspect = Float(drawableSize.width) / max(1, Float(drawableSize.height))
            let quadScale: SIMD2<Float>
            if aspectRatio.usesAspectFit {
                if texAspect > viewAspect {
                    quadScale = SIMD2<Float>(1.0, viewAspect / texAspect)
                } else {
                    quadScale = SIMD2<Float>(texAspect / viewAspect, 1.0)
                }
            } else {
                if texAspect > viewAspect {
                    quadScale = SIMD2<Float>(texAspect / viewAspect, 1.0)
                } else {
                    quadScale = SIMD2<Float>(1.0, viewAspect / texAspect)
                }
            }

            var uniforms = PreviewQuadUniforms(scale: quadScale)
            if let renderEncoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDesc) {
                renderEncoder.setRenderPipelineState(renderPipeline)
                renderEncoder.setVertexBytes(&uniforms, length: MemoryLayout<PreviewQuadUniforms>.stride, index: 0)
                renderEncoder.setFragmentTexture(displayTexture, index: 0)
                renderEncoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                renderEncoder.endEncoding()
            }

            commandBuffer.present(drawable)
            _ = GPUExecutionGate.shared.registerAndCommitPreviewBuffer(commandBuffer)
        }

        private func ensureWarpOutputTexture(width: Int, height: Int) -> MTLTexture? {
            if let existing = warpOutputTexture,
               existing.width == width,
               existing.height == height {
                return existing
            }
            guard let device else { return nil }
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.shaderWrite, .shaderRead]
            desc.storageMode = .private
            warpOutputTexture = device.makeTexture(descriptor: desc)
            return warpOutputTexture
        }

        private func makeTexture(from pixelBuffer: CVPixelBuffer, format: MTLPixelFormat) -> MTLTexture? {
            guard let cache = textureCache else { return nil }
            var cvTex: CVMetalTexture?
            let status = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                cache,
                pixelBuffer,
                nil,
                format,
                CVPixelBufferGetWidth(pixelBuffer),
                CVPixelBufferGetHeight(pixelBuffer),
                0,
                &cvTex
            )
            guard status == kCVReturnSuccess, let cvTex else { return nil }
            return CVMetalTextureGetTexture(cvTex)
        }
    }
}
