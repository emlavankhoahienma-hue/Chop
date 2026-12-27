import XCTest
@preconcurrency import AVFoundation
import CoreMedia
@testable import Chop

final class AudioPipelineTests: XCTestCase {

    func testDRMExtensionIsRejectedWithClearVietnameseError() async {
        let fakeM4P = FileManager.default.temporaryDirectory.appendingPathComponent("protected_song.m4p")
        try? Data("dummy".utf8).write(to: fakeM4P)
        defer { try? FileManager.default.removeItem(at: fakeM4P) }

        do {
            _ = try await AudioTrackEngine.importAudio(from: fakeM4P)
            XCTFail("Expected DRM-protected .m4p file to be rejected")
        } catch let error as AudioTrackError {
            XCTAssertEqual(error, .drmProtected)
            XCTAssertTrue(error.localizedDescription.contains("khoá bản quyền"))
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }
    }

    func testImportWaveformLoopFadeAndMuxIntoBurstVideoExport() async throws {
        let fm = FileManager.default
        let workDir = fm.temporaryDirectory.appendingPathComponent("ChopAudioTest_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: workDir)
            CheckpointStore.clearAllExportCheckpoints()
        }

        // 1. Synthesize a 1.2s stereo 440Hz WAV file
        let wavURL = workDir.appendingPathComponent("tone_440.wav")
        try Self.writeSineWaveWAV(to: wavURL, durationSeconds: 1.2, frequencyHz: 440.0)

        let imported = try await AudioTrackEngine.importAudio(from: wavURL, displayName: "Giai điệu thử")
        defer { try? fm.removeItem(at: imported.sourceURL) }

        XCTAssertEqual(imported.sourceDurationSeconds, 1.2, accuracy: 0.08)
        XCTAssertFalse(imported.extractedFromVideo)
        XCTAssertEqual(imported.waveformSamples.count, 72)
        XCTAssertGreaterThan(imported.waveformSamples.max() ?? 0, 0.5)

        // 2. Configure loop + fade-in/out over a 2.5s burst video
        var audioCfg = imported
        audioCfg.trimStartSeconds = 0.1
        audioCfg.trimEndSeconds = 1.0 // 0.9s slice looped to cover ~2.5s video
        audioCfg.volume = 0.85
        audioCfg.fadeInSeconds = 0.4
        audioCfg.fadeOutSeconds = 0.4
        audioCfg.lengthBehavior = .loopToVideo

        // 3. Create 24 small burst photos (~2.4s video at 1x)
        let imgA = workDir.appendingPathComponent("a.jpg")
        let imgB = workDir.appendingPathComponent("b.jpg")
        try MemoryAndSpeedProbe.writeSynthetic48MPImageSync(to: imgA, shiftX: 0, shiftY: 0, width: 640, height: 480)
        try MemoryAndSpeedProbe.writeSynthetic48MPImageSync(to: imgB, shiftX: 30, shiftY: 16, width: 640, height: 480)

        let base = Date(timeIntervalSince1970: 1_766_800_000).timeIntervalSince1970
        let items: [FrameSourceItem] = (0..<24).map { idx in
            let ts = base + Double(idx) * 0.10
            return FrameSourceItem(
                id: "aud_\(idx)",
                kind: .stagedFile(url: idx % 2 == 0 ? imgA : imgB),
                creationDate: Date(timeIntervalSince1970: ts),
                exactTimestamp: ts,
                originalFilename: String(format: "A_%04d.JPG", idx),
                pickerOrderIndex: idx,
                pixelWidth: 640,
                pixelHeight: 480,
                isBurstMember: true
            )
        }

        var config = ExportConfiguration()
        config.quality = .standard
        config.aspectRatio = .classic4x3
        config.smoothInterpolation = false
        config.trimStartIndex = 0
        config.trimEndIndex = items.count - 1
        config.audioTrack = audioCfg

        let exporter = SegmentedVideoExporter()
        let output = try await exporter.export(
            items: items,
            configuration: config,
            resumeCheckpoint: nil,
            recordMetrics: false,
            onProgress: { _ in }
        )
        defer { try? fm.removeItem(at: output.videoURL) }

        // 4. Inspect exported .mov: video + audio track synced + real non-silent PCM + fade-in verified!
        let meta = try await PhotoLibrarySaver.inspectExportedVideo(at: output.videoURL)
        XCTAssertTrue(meta.hasAudio, "Exported video must contain muxed audio track")
        XCTAssertEqual(meta.audioDurationSeconds, meta.durationSeconds, accuracy: 0.15, "Looped audio duration must match video duration")
        XCTAssertGreaterThan(meta.nominalFrameRate, 55.0)

        let rmsProfile = try await Self.measureAudioRMSProfile(url: output.videoURL, bucketCount: 6)
        XCTAssertEqual(rmsProfile.count, 6)
        let midRMS = (rmsProfile[2] + rmsProfile[3]) * 0.5
        XCTAssertGreaterThan(midRMS, 0.05, "Muxed audio middle section must be non-silent (RMS=\(midRMS))")
        XCTAssertLessThan(rmsProfile[0], midRMS, "Fade-in start bucket should be quieter than mid section")
        XCTAssertLessThan(rmsProfile[5], midRMS, "Fade-out end bucket should be quieter than mid section")

        // 5. Extract audio back out of the exported video and save standalone copy
        let extracted = try await AudioTrackEngine.extractAudioFromVideo(videoURL: output.videoURL, displayName: "Tách từ video")
        defer { try? fm.removeItem(at: extracted.sourceURL) }
        XCTAssertTrue(extracted.extractedFromVideo)
        XCTAssertEqual(extracted.sourceDurationSeconds, meta.durationSeconds, accuracy: 0.18)

        let shareCopy = try AudioTrackEngine.prepareShareableAudioCopy(for: extracted)
        defer { try? fm.removeItem(at: shareCopy) }
        XCTAssertTrue(fm.fileExists(atPath: shareCopy.path))
    }

    static func writeSineWaveWAV(to url: URL, durationSeconds: Double, frequencyHz: Double) throws {
        let sampleRate = 44100
        let channels = 2
        let bitsPerSample = 16
        let frameCount = Int(durationSeconds * Double(sampleRate))
        let dataByteCount = frameCount * channels * (bitsPerSample / 8)

        var data = Data()
        data.reserveCapacity(44 + dataByteCount)

        func appendASCII(_ s: String) { data.append(contentsOf: s.utf8) }
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        appendASCII("RIFF")
        appendLE32(UInt32(36 + dataByteCount))
        appendASCII("WAVE")
        appendASCII("fmt ")
        appendLE32(16)
        appendLE16(1) // PCM
        appendLE16(UInt16(channels))
        appendLE32(UInt32(sampleRate))
        appendLE32(UInt32(sampleRate * channels * (bitsPerSample / 8)))
        appendLE16(UInt16(channels * (bitsPerSample / 8)))
        appendLE16(UInt16(bitsPerSample))
        appendASCII("data")
        appendLE32(UInt32(dataByteCount))

        let twoPiF = 2.0 * Double.pi * frequencyHz
        for i in 0..<frameCount {
            let t = Double(i) / Double(sampleRate)
            let sample = Int16(max(-32767, min(32767, Int((sin(twoPiF * t) * 20000.0).rounded()))))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { bytes in
                data.append(contentsOf: bytes)
                data.append(contentsOf: bytes)
            }
        }
        try data.write(to: url)
    }

    static func measureAudioRMSProfile(url: URL, bucketCount: Int) async throws -> [Double] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            return []
        }
        let reader = try AVAssetReader(asset: asset)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        reader.add(output)
        XCTAssertTrue(reader.startReading())

        var samples: [Float] = []
        while let sb = output.copyNextSampleBuffer() {
            guard let bb = CMSampleBufferGetDataBuffer(sb) else { continue }
            var length = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &ptr) == kCMBlockBufferNoErr,
                  let base = ptr else { continue }
            let count = length / 2
            let i16 = UnsafeRawPointer(base).assumingMemoryBound(to: Int16.self)
            for i in 0..<count {
                samples.append(Float(i16[i]) / 32768.0)
            }
        }
        guard !samples.isEmpty else { return [] }

        return (0..<bucketCount).map { b in
            let lo = b * samples.count / bucketCount
            let hi = max(lo + 1, (b + 1) * samples.count / bucketCount)
            var sumSq = 0.0
            for idx in lo..<min(hi, samples.count) {
                let v = Double(samples[idx])
                sumSq += v * v
            }
            return sqrt(sumSq / Double(max(1, hi - lo)))
        }
    }
}
