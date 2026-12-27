import Foundation
@preconcurrency import AVFoundation
import CoreMedia

@MainActor
final class SyncedAudioPreviewPlayer {
    private let player = AVPlayer()
    private var currentSignature: String?
    private var appliedDurationSeconds: Double = 0
    private var lastSyncedVideoTime: Double = -1
    private var isPrepared = false

    init() {
        player.automaticallyWaitsToMinimizeStalling = false
    }

    func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)
    }

    func update(configuration: AudioTrackConfiguration?, videoDurationSeconds: Double) {
        guard let config = configuration else {
            stopAndClear()
            return
        }

        let signature = "\(config.id.uuidString)|\(config.trimStartSeconds)|\(config.trimEndSeconds)|\(config.volume)|\(config.fadeInSeconds)|\(config.fadeOutSeconds)|\(config.lengthBehavior.rawValue)|\(String(format: "%.2f", videoDurationSeconds))"
        guard signature != currentSignature else { return }
        currentSignature = signature
        configureAudioSession()

        let targetCM = CMTime(seconds: max(0.2, videoDurationSeconds), preferredTimescale: 600)
        Task { [weak self] in
            guard let self else { return }
            do {
                let (composition, audioMix, applied) = try await AudioTrackEngine.buildAudioComposition(
                    for: config,
                    targetDuration: targetCM
                )
                let item = AVPlayerItem(asset: composition)
                item.audioMix = audioMix
                await MainActor.run {
                    guard self.currentSignature == signature else { return }
                    self.appliedDurationSeconds = applied.seconds
                    self.player.replaceCurrentItem(with: item)
                    self.isPrepared = true
                    self.lastSyncedVideoTime = -1
                }
            } catch {
                await MainActor.run {
                    self.stopAndClear()
                }
            }
        }
    }

    func sync(videoTimeSeconds: Double, isPlaying: Bool) {
        guard isPrepared else { return }

        let targetTime = max(0, videoTimeSeconds)
        if targetTime >= appliedDurationSeconds {
            if player.rate != 0 {
                player.pause()
            }
            lastSyncedVideoTime = targetTime
            return
        }

        let loopedBack = (lastSyncedVideoTime >= 0 && targetTime + 0.15 < lastSyncedVideoTime)
        let currentAudioTime = player.currentTime().seconds
        let drift = abs((currentAudioTime.isFinite ? currentAudioTime : 0) - targetTime)

        if !isPlaying {
            if player.rate != 0 {
                player.pause()
            }
            if drift > 0.04 {
                let cm = CMTime(seconds: targetTime, preferredTimescale: 600)
                player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        } else {
            if loopedBack || drift > 0.12 || lastSyncedVideoTime < 0 {
                let cm = CMTime(seconds: targetTime, preferredTimescale: 600)
                player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if player.rate == 0 {
                player.play()
            }
        }

        lastSyncedVideoTime = targetTime
    }

    func pause() {
        if player.rate != 0 {
            player.pause()
        }
    }

    func stopAndClear() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentSignature = nil
        appliedDurationSeconds = 0
        lastSyncedVideoTime = -1
        isPrepared = false
    }
}
