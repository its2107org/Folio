import Foundation
import AVFoundation
import MediaPlayer
import Observation
import UIKit

enum AudioSettings {
    static var rate: Double {
        get { let r = UserDefaults.standard.double(forKey: "audioRate"); return r > 0 ? r : 1 }
        set { UserDefaults.standard.set(newValue, forKey: "audioRate") }
    }
}

/// Plays audiobooks, with the lock screen controls, speed and a sleep timer.
@MainActor
@Observable
final class AudioPlayer {
    static let shared = AudioPlayer()

    private(set) var bookID: String?
    private(set) var manifest: AudioManifest?
    private(set) var isPlaying = false
    var time: Double = 0
    var rate: Double = AudioSettings.rate { didSet { AudioSettings.rate = rate; if isPlaying { player?.rate = Float(rate) }; updateNowPlaying() } }
    var sleepEndsAt: Date?
    var sleepAtChapterEnd = false { didSet { armChapterSleep() } }

    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var observer: Any?
    @ObservationIgnored private var lastSave = Date.distantPast
    @ObservationIgnored private var commandsReady = false
    @ObservationIgnored private var statusWatch: NSKeyValueObservation?
    @ObservationIgnored private var chapterSleepObserver: Any?
    @ObservationIgnored private var sessionWatchers: [NSObjectProtocol] = []
    /// Something changed here (listening, a seek, a pause) that hasn't been saved yet. Saving only then means a
    /// paused copy never stamps an old position as new and overwrites progress from another device.
    @ObservationIgnored private var dirty = false
    /// When the system last paused us (a call can do that just before its interruption notice arrives).
    @ObservationIgnored private var systemPausedAt: Date?

    var duration: Double { manifest?.duration ?? 0 }
    var chapterIndex: Int {
        guard let ch = manifest?.chapters else { return 0 }
        return max(0, (ch.lastIndex { $0.start <= time + 0.5 }) ?? 0)
    }
    var chapterTitle: String { manifest?.chapters[safe: chapterIndex]?.title ?? "" }
    var chapterEnd: Double {
        guard let ch = manifest?.chapters else { return duration }
        return ch[safe: chapterIndex + 1]?.start ?? duration
    }

    func load(_ record: BookRecord) {
        guard bookID != record.id else { return }
        save()
        stop()
        guard let manifest = AudioImporter.loadManifest(record.id) else { return }
        let file = Store.originalURL(record.id, ext: record.originalExtension)
        let item = AVPlayerItem(url: file)
        item.audioTimePitchAlgorithm = .timeDomain
        let p = AVPlayer(playerItem: item)
        p.automaticallyWaitsToMinimizeStalling = false
        player = p
        bookID = record.id
        self.manifest = manifest
        let start = Library.shared.state(record.id).locator.audioTime ?? 0
        time = start
        p.seek(to: CMTime(seconds: start, preferredTimescale: 600))
        observer = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] t in
            MainActor.assumeIsolated { self?.tick(t.seconds) }
        }
        NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.isPlaying = false
                self?.dirty = true
                if let id = self?.bookID { Library.shared.setFinished(id, true) }
                self?.save()
            }
        }
        // Keep the play button honest when something else pauses the audio (a call, Siri, headphones out).
        statusWatch = p.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            let paused = player.timeControlStatus == .paused
            Task { @MainActor in
                guard let self, self.player === player else { return }
                if paused && self.isPlaying {
                    self.isPlaying = false
                    self.systemPausedAt = Date()
                    self.dirty = true
                    self.save()
                    self.updateNowPlaying()
                }
            }
        }
        setUpCommands()
        watchSession()
        updateNowPlaying()
    }

    private func tick(_ t: Double) {
        guard t.isFinite else { return }
        if isPlaying, abs(t - time) > 0.01 { dirty = true }
        time = t
        if let end = sleepEndsAt, Date() >= end { pause(); sleepEndsAt = nil }
        // Only save while playing, so a paused copy never overwrites newer progress from another device.
        if isPlaying, Date().timeIntervalSince(lastSave) > 5 { save() }
    }

    /// Stop exactly at the end of this chapter, whatever the speed (checking twice a second missed it at 2x and 3x).
    private func armChapterSleep() {
        if let o = chapterSleepObserver { player?.removeTimeObserver(o) }
        chapterSleepObserver = nil
        guard sleepAtChapterEnd, let player else { return }
        let end = max(time + 0.1, chapterEnd - 0.25)
        chapterSleepObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: CMTime(seconds: end, preferredTimescale: 600))], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.sleepAtChapterEnd else { return }
                self.pause()
                self.sleepAtChapterEnd = false
            }
        }
    }

    private func watchSession() {
        guard sessionWatchers.isEmpty else { return }
        let nc = NotificationCenter.default
        sessionWatchers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { n in
            let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            let options = AVAudioSession.InterruptionOptions(rawValue: (n.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0)
            MainActor.assumeIsolated {
                let player = AudioPlayer.shared
                switch type {
                case .began?:
                    let justPaused = player.systemPausedAt.map { Date().timeIntervalSince($0) < 1.5 } ?? false
                    if player.isPlaying || justPaused { player.resumeAfterInterruption = true }
                    if player.isPlaying { player.dirty = true }
                    player.isPlaying = false
                    player.save()
                    player.updateNowPlaying()
                case .ended?:
                    if player.resumeAfterInterruption, options.contains(.shouldResume) { player.play() }
                    player.resumeAfterInterruption = false
                default: break
                }
            }
        })
        sessionWatchers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { n in
            let reason = (n.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init)
            MainActor.assumeIsolated {
                // Headphones unplugged: iPhone pauses; make sure Folio agrees.
                if reason == .oldDeviceUnavailable {
                    if AudioPlayer.shared.isPlaying { AudioPlayer.shared.pause() }
                    // Headphones out during a call: don't start playing out loud when the call ends.
                    AudioPlayer.shared.resumeAfterInterruption = false
                    AudioPlayer.shared.systemPausedAt = nil
                }
            }
        })
    }

    @ObservationIgnored private var resumeAfterInterruption = false

    func play() {
        guard let player else { return }
        // Listened further on another device while this one was paused? Pick up from there.
        if !isPlaying, let id = bookID, let synced = Library.shared.state(id).locator.audioTime, abs(synced - time) > 2 {
            time = synced
            player.seek(to: CMTime(seconds: synced, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            if sleepAtChapterEnd { armChapterSleep() }
            // Don't let the first tick (which may still report the old spot) save it.
            lastSave = Date()
        }
        // Back after a pause: a few seconds again, to pick up the thread.
        if !isPlaying, let id = bookID, let last = Library.shared.state(id).lastReadAt {
            let back = Self.rewind(afterPause: Date().timeIntervalSince(last))
            // The chapter really being heard: just before the next one starts still counts as this one.
            let start = manifest?.chapters.last { $0.start <= time + 0.05 }?.start ?? 0
            let to = max(time - back, start, 0)
            if back > 0, to < time {
                time = to
                player.seek(to: CMTime(seconds: to, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                if sleepAtChapterEnd { armChapterSleep() }
            }
        }
        systemPausedAt = nil
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, policy: .longFormAudio)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.playImmediately(atRate: Float(rate))
        isPlaying = true
        if let id = bookID { Library.shared.markOpened(id) }
        updateNowPlaying()
    }

    /// How far to go back when listening starts again. (Moving the place by hand counts as listening, so a spot you
    /// chose is where it starts.)
    static func rewind(afterPause seconds: Double) -> Double {
        switch seconds {
        case ..<20: 0
        case ..<300: 3
        case ..<3600: 10
        default: 20
        }
    }

    func pause() {
        player?.pause()
        if isPlaying { dirty = true }
        resumeAfterInterruption = false
        systemPausedAt = nil
        isPlaying = false
        save()
        updateNowPlaying()
    }

    func toggle() { isPlaying ? pause() : play() }

    func seek(to t: Double) {
        let clamped = max(0, min(duration - 0.5, t))
        time = clamped
        player?.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        dirty = true
        save()
        updateNowPlaying()
        if sleepAtChapterEnd { armChapterSleep() }
    }

    func skip(_ seconds: Double) { seek(to: time + seconds) }

    func goToChapter(_ i: Int) {
        guard let c = manifest?.chapters[safe: i] else { return }
        seek(to: c.start)
    }

    func setSleep(minutes: Int?) {
        sleepAtChapterEnd = false
        sleepEndsAt = minutes.map { Date().addingTimeInterval(Double($0) * 60) }
    }

    func stop() {
        if let observer { player?.removeTimeObserver(observer) }
        observer = nil
        if let o = chapterSleepObserver { player?.removeTimeObserver(o) }
        chapterSleepObserver = nil
        statusWatch = nil
        sleepAtChapterEnd = false
        sleepEndsAt = nil
        resumeAfterInterruption = false
        systemPausedAt = nil
        dirty = false
        player?.pause()
        player = nil
        isPlaying = false
        bookID = nil
        manifest = nil
    }

    func save() {
        guard dirty, let id = bookID, duration > 0 else { return }
        dirty = false
        lastSave = Date()
        let t = time, d = duration
        Library.shared.updateState(id) {
            $0.locator.audioTime = t
            $0.progress = min(1, t / d)
        }
    }

    // MARK: - Lock screen and headphones

    private func setUpCommands() {
        guard !commandsReady else { return }
        commandsReady = true
        let c = MPRemoteCommandCenter.shared()
        c.playCommand.addTarget { _ in MainActor.assumeIsolated { AudioPlayer.shared.play() }; return .success }
        c.pauseCommand.addTarget { _ in MainActor.assumeIsolated { AudioPlayer.shared.pause() }; return .success }
        c.togglePlayPauseCommand.addTarget { _ in MainActor.assumeIsolated { AudioPlayer.shared.toggle() }; return .success }
        c.skipForwardCommand.preferredIntervals = [30]
        c.skipBackwardCommand.preferredIntervals = [15]
        c.skipForwardCommand.addTarget { _ in MainActor.assumeIsolated { AudioPlayer.shared.skip(30) }; return .success }
        c.skipBackwardCommand.addTarget { _ in MainActor.assumeIsolated { AudioPlayer.shared.skip(-15) }; return .success }
        c.changePlaybackPositionCommand.addTarget { e in
            if let e = e as? MPChangePlaybackPositionCommandEvent { MainActor.assumeIsolated { AudioPlayer.shared.seek(to: e.positionTime) } }
            return .success
        }
    }

    fileprivate func updateNowPlaying() {
        guard let id = bookID, let manifest else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: manifest.title,
            MPMediaItemPropertyArtist: manifest.author,
            MPMediaItemPropertyPlaybackDuration: manifest.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: time,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? rate : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate
        ]
        if let image = UIImage(contentsOfFile: Store.coverURL(id).path) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
