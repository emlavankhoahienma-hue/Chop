import XCTest
@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
@testable import Chop

final class VideoTimelineEditorTests: XCTestCase {

    func testReducerSplitTrimDeleteReorderUndoRedoAreExactAndNonDestructive() {
        let clipA = VideoClipItem(
            sourceURL: URL(fileURLWithPath: "/tmp/a.mov"),
            displayName: "A",
            sourceDuration: CMTime(value: 1800, timescale: 600), // 3.0s
            naturalSize: CGSize(width: 1080, height: 1920),
            nominalFrameRate: 60,
            hasAudio: true
        )
        let clipB = VideoClipItem(
            sourceURL: URL(fileURLWithPath: "/tmp/b.mov"),
            displayName: "B",
            sourceDuration: CMTime(value: 1200, timescale: 600), // 2.0s
            naturalSize: CGSize(width: 1920, height: 1080),
            nominalFrameRate: 30,
            hasAudio: false
        )

        var reducer = VideoTimelineReducer(initialClips: [clipA, clipB])
        XCTAssertEqual(reducer.totalDuration.value, 3000)
        XCTAssertFalse(reducer.canUndo)

        // Frame-accurate split at 1.25s inside clipA
        let splitSuccess = reducer.split(at: CMTime(value: 750, timescale: 600))
        XCTAssertTrue(splitSuccess)
        XCTAssertEqual(reducer.clips.count, 3)
        // Exact tick conservation: left + right == original clipA duration
        XCTAssertEqual(reducer.clips[0].trimmedDuration.value + reducer.clips[1].trimmedDuration.value, 1800)
        XCTAssertEqual(reducer.totalDuration.value, 3000)
        XCTAssertTrue(reducer.canUndo)

        // Reorder clip 2 (clipB) to index 0
        reducer.moveClips(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        XCTAssertEqual(reducer.clips[0].displayName, "B")

        // Delete middle clip
        let deleted = reducer.deleteClip(id: reducer.clips[1].id)
        XCTAssertTrue(deleted)
        XCTAssertEqual(reducer.clips.count, 2)

        // Undo delete -> 3 clips restored
        XCTAssertTrue(reducer.undo())
        XCTAssertEqual(reducer.clips.count, 3)
        XCTAssertTrue(reducer.canRedo)

        // Undo reorder -> original order after split restored
        XCTAssertTrue(reducer.undo())
        XCTAssertEqual(reducer.clips[0].displayName, "A")

        // Undo split -> back to 2 clips
        XCTAssertTrue(reducer.undo())
        XCTAssertEqual(reducer.clips.count, 2)
        XCTAssertEqual(reducer.totalDuration.value, 3000)

        // Redo split
        XCTAssertTrue(reducer.redo())
        XCTAssertEqual(reducer.clips.count, 3)

        // Cannot delete down to 0 clips
        reducer.deleteClip(id: reducer.clips[2].id)
        reducer.deleteClip(id: reducer.clips[1].id)
        XCTAssertEqual(reducer.clips.count, 1)
        XCTAssertFalse(reducer.deleteClip(id: reducer.clips[0].id))
    }

    func testHeterogeneousStitchDifferentSizesRotatedOrientationMixedFPSAndAudioSync() async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("ChopTimelineTest_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        // Clip 1: Portrait 480x640 @ 60fps, silent, 1.0s
        let clip1URL = workDir.appendingPathComponent("clip1_portrait_60fps.mov")
        try await Self.writeSyntheticVideo(
            to: clip1URL,
            width: 480,
            height: 640,
            fps: 60,
            durationSeconds: 1.0,
            preferredTransform: .identity,
            audioFrequencyHz: nil
        )

        // Clip 2: Landscape raw 640x480 with 90-degree clockwise preferredTransform (visually portrait 480x640!) @ 30fps + 660Hz audio, 1.2s
        let clip2URL = workDir.appendingPathComponent("clip2_rotated90_30fps_audio.mov")
        let rotate90 = CGAffineTransform(rotationAngle: .pi / 2).translatedBy(x: 0, y: -480)
        try await Self.writeSyntheticVideo(
            to: clip2URL,
            width: 640,
            height: 480,
            fps: 30,
            durationSeconds: 1.2,
            preferredTransform: rotate90,
            audioFrequencyHz: 660.0
        )

        // Clip 3: Landscape 800x448 @ 24fps + 880Hz audio, 1.0s
        let clip3URL = workDir.appendingPathComponent("clip3_wide_24fps_audio.mov")
        try await Self.writeSyntheticVideo(
            to: clip3URL,
            width: 800,
            height: 448,
            fps: 24,
            durationSeconds: 1.0,
            preferredTransform: .identity,
            audioFrequencyHz: 880.0
        )

        let item1 = try await VideoTimelineEngine.inspectClip(at: clip1URL, displayName: "Clip 1")
        let item2 = try await VideoTimelineEngine.inspectClip(at: clip2URL, displayName: "Clip 2")
        let item3 = try await VideoTimelineEngine.inspectClip(at: clip3URL, displayName: "Clip 3")

        XCTAssertEqual(item1.orientedDisplaySize.width, 480, accuracy: 2)
        XCTAssertEqual(item1.orientedDisplaySize.height, 640, accuracy: 2)
        XCTAssertEqual(item2.orientedDisplaySize.width, 480, accuracy: 2, "Rotated 640x480 clip must report portrait display width 480")
        XCTAssertEqual(item2.orientedDisplaySize.height, 640, accuracy: 2, "Rotated 640x480 clip must report portrait display height 640")
        XCTAssertTrue(item2.hasAudio)
        XCTAssertTrue(item3.hasAudio)

        // Trim Clip 2 to [0.2s .. 1.0s] (0.8s), split Clip 3 at 0.5s and keep second half (0.5s)
        var reducer = VideoTimelineReducer(initialClips: [item1, item2, item3])
        reducer.trimClip(
            id: item2.id,
            newStart: CMTime(seconds: 0.2, preferredTimescale: 600),
            newEnd: CMTime(seconds: 1.0, preferredTimescale: 600)
        )
        // Total so far: 1.0 + 0.8 + 1.0 = 2.8s. Split Clip 3 at timelineTime = 2.3s
        XCTAssertTrue(reducer.split(at: CMTime(seconds: 2.3, preferredTimescale: 600)))
        XCTAssertEqual(reducer.clips.count, 4)
        // Delete first half of Clip 3 (index 2) -> remaining duration = 1.0 + 0.8 + 0.5 = 2.3s
        XCTAssertTrue(reducer.deleteClip(id: reducer.clips[2].id))
        XCTAssertEqual(reducer.clips.count, 3)

        // Full heterogeneous multi-clip export
        let stitchedURL = workDir.appendingPathComponent("stitched_full.mov")
        let stitchedMeta = try await VideoTimelineEngine.exportTimeline(
            clips: reducer.clips,
            audioTrackConfig: nil,
            outputURL: stitchedURL,
            onProgress: { _ in }
        )

        XCTAssertEqual(stitchedMeta.width, 480)
        XCTAssertEqual(stitchedMeta.height, 640)
        XCTAssertEqual(stitchedMeta.durationSeconds, 2.3, accuracy: 0.12)
        XCTAssertGreaterThan(stitchedMeta.nominalFrameRate, 50.0)
        XCTAssertTrue(stitchedMeta.hasAudio, "Stitched video must preserve audio from Clip 2 and Clip 3")

        // Verify audio is silent during Clip 1 (first 1.0s) and audible during Clips 2 & 3 (synced!)
        let rms = try await AudioPipelineTests.measureAudioRMSProfile(url: stitchedURL, bucketCount: 5)
        XCTAssertEqual(rms.count, 5)
        XCTAssertLessThan(rms[0], 0.02, "First bucket (silent Clip 1) must stay silent")
        XCTAssertGreaterThan(rms[3], 0.05, "Later bucket (Clip 2/3 audio) must be audible and in sync")

        // Export individual selected clip (0.5s tail of Clip 3) and verify original Clip 3 untouched
        let singleClipURL = workDir.appendingPathComponent("single_clip.mov")
        let singleMeta = try await VideoTimelineEngine.exportTimeline(
            clips: [reducer.clips[2]],
            audioTrackConfig: nil,
            outputURL: singleClipURL,
            onProgress: { _ in }
        )
        XCTAssertEqual(singleMeta.durationSeconds, 0.5, accuracy: 0.10)
        XCTAssertTrue(singleMeta.hasAudio)

        let origClip3Check = try await VideoTimelineEngine.inspectClip(at: clip3URL)
        XCTAssertEqual(origClip3Check.sourceDuration.seconds, 1.0, accuracy: 0.08, "Original video file must never be mutated")
    }

    func testNon16Aligned540x720ClipRendersEdgeToEdgeWithoutBlackLetterboxBars() async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("ChopTimelineAspect_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: workDir) }

        let clipURL = workDir.appendingPathComponent("portrait_540x720.mov")
        try await Self.writeSyntheticVideo(
            to: clipURL,
            width: 540,
            height: 720,
            fps: 30,
            durationSeconds: 1.0,
            preferredTransform: .identity,
            audioFrequencyHz: nil
        )

        let item = try await VideoTimelineEngine.inspectClip(at: clipURL)
        let built = try await VideoTimelineEngine.buildComposition(clips: [item], audioTrackConfig: nil)
        XCTAssertEqual(built.renderSize.width, 540)
        XCTAssertEqual(built.renderSize.height, 720)

        let gen = AVAssetImageGenerator(asset: built.composition)
        gen.videoComposition = built.videoComposition
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        let cg = try await gen.image(at: .zero).image
        XCTAssertEqual(cg.width, 540)
        XCTAssertEqual(cg.height, 720)

        // Verify top edge (y=4) and bottom edge (y=715) are painted (not black letterbox bars)
        let bytesPerRow = cg.width * 4
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * cg.height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        rgba.withUnsafeMutableBytes { ptr in
            if let base = ptr.baseAddress,
               let ctx = CGContext(
                data: base,
                width: cg.width,
                height: cg.height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
               ) {
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            }
        }
        let topR = rgba[(4 * cg.width + cg.width / 2) * 4]
        let botR = rgba[(715 * cg.width + cg.width / 2) * 4]
        XCTAssertGreaterThan(Int(topR), 100, "Top edge must contain video pixels without black bar")
        XCTAssertGreaterThan(Int(botR), 100, "Bottom edge must contain video pixels without black bar")
    }

    private static func writeSyntheticVideo(
        to url: URL,
        width: Int,
        height: Int,
        fps: Int32,
        durationSeconds: Double,
        preferredTransform: CGAffineTransform,
        audioFrequencyHz: Double?
    ) async throws {
        let videoOnlyURL = audioFrequencyHz == nil
            ? url
            : url.deletingLastPathComponent().appendingPathComponent("tmp_vid_\(UUID().uuidString).mov")
        defer {
            if videoOnlyURL != url { try? FileManager.default.removeItem(at: videoOnlyURL) }
        }
        try? FileManager.default.removeItem(at: videoOnlyURL)

        let writer = try AVAssetWriter(outputURL: videoOnlyURL, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        input.transform = preferredTransform
        writer.add(input)

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attrs)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)

        let totalFrames = Int((durationSeconds * Double(fps)).rounded())
        guard let pool = adaptor.pixelBufferPool else {
            throw NSError(domain: "VideoTimelineEditorTests", code: 1)
        }

        for frame in 0..<totalFrames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            var rawBuf: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &rawBuf)
            guard let buf = rawBuf else { continue }
            CVPixelBufferLockBaseAddress(buf, [])
            if let base = CVPixelBufferGetBaseAddress(buf) {
                let stride = CVPixelBufferGetBytesPerRow(buf)
                let shade = UInt8(40 + (frame * 3) % 180)
                for y in 0..<height {
                    let row = base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)
                    for x in 0..<width {
                        row[x * 4] = shade
                        row[x * 4 + 1] = 110
                        row[x * 4 + 2] = 220
                        row[x * 4 + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            let pts = CMTime(value: CMTimeValue(frame), timescale: fps)
            XCTAssertTrue(adaptor.append(buf, withPresentationTime: pts))
        }

        input.markAsFinished()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writer.finishWriting { cont.resume() }
        }
        XCTAssertEqual(writer.status, .completed)

        guard let freq = audioFrequencyHz else { return }

        let wavURL = url.deletingLastPathComponent().appendingPathComponent("tmp_aud_\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }
        try AudioPipelineTests.writeSineWaveWAV(to: wavURL, durationSeconds: durationSeconds, frequencyHz: freq)

        let m4aURL = url.deletingLastPathComponent().appendingPathComponent("tmp_aud_\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: m4aURL) }
        let audCfg = try await AudioTrackEngine.importAudio(from: wavURL)
        defer { try? FileManager.default.removeItem(at: audCfg.sourceURL) }
        _ = try await AudioTrackEngine.exportMixedAudio(
            for: audCfg,
            targetDuration: CMTime(seconds: durationSeconds, preferredTimescale: 600),
            to: m4aURL
        )

        let comp = AVMutableComposition()
        let vAsset = AVURLAsset(url: videoOnlyURL)
        let aAsset = AVURLAsset(url: m4aURL)
        let loadedVTracks = try await vAsset.loadTracks(withMediaType: .video)
        let loadedATracks = try await aAsset.loadTracks(withMediaType: .audio)
        let vTrack = try XCTUnwrap(loadedVTracks.first)
        let aTrack = try XCTUnwrap(loadedATracks.first)
        let vRange = try await vTrack.load(.timeRange)

        let compV = try XCTUnwrap(comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid))
        let compA = try XCTUnwrap(comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        compV.preferredTransform = preferredTransform
        try compV.insertTimeRange(vRange, of: vTrack, at: .zero)
        let aRange = try await aTrack.load(.timeRange)
        try compA.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(vRange.duration, aRange.duration)), of: aTrack, at: .zero)

        try? FileManager.default.removeItem(at: url)
        let exp = try XCTUnwrap(AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough))
        exp.outputURL = url
        exp.outputFileType = .mov
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exp.exportAsynchronously { cont.resume() }
        }
        XCTAssertEqual(exp.status, .completed)
    }
}
