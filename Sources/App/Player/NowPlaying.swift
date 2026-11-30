import AppKit
import MediaPlayer

/// The system's Now Playing entry (Control Center, the keyboard's play/pause key, AirPods / headphone buttons).
/// One player window at a time owns it: the one the user last played or brought to the front. Its commands are
/// applied to that player.
@MainActor final class NowPlaying {
    static let shared = NowPlaying()

    private(set) weak var active: PlayerWindowController?
    /// Command handlers we added. While any are registered macOS keeps routing the play/pause key here, so they
    /// are removed as soon as no player has a video (the key then goes back to Music, the browser, …).
    private var targets: [(MPRemoteCommand, Any)] = []
    private var last: (title: String, duration: Double, playing: Bool, live: Bool)?
    private var lastTime: Double = 0
    private var lastUpdate = Date.distantPast

    /// Make `player` the target of the system play/pause etc.
    func activate(_ player: PlayerWindowController) {
        if active !== player { active = player; last = nil }
        register()
        player.publishNowPlaying(force: true)
    }

    /// The player closed (or lost its video): stop advertising it.
    func resign(_ player: PlayerWindowController) {
        guard active === player else { return }
        active = nil
        last = nil
        let c = MPNowPlayingInfoCenter.default()
        c.nowPlayingInfo = nil
        c.playbackState = .stopped
        unregister()
    }

    private func unregister() {
        for (cmd, t) in targets { cmd.removeTarget(t); cmd.isEnabled = false }
        targets = []
    }

    /// Publish the active player's state. Cheap to call often: the system extrapolates the position from the
    /// rate, so this only writes when something changed or the clock drifted (a seek).
    func update(from player: PlayerWindowController, title: String, time: Double, duration: Double,
                playing: Bool, live: Bool, force: Bool = false) {
        guard active === player else { return }
        let expected = lastTime + (last?.playing == true ? Date().timeIntervalSince(lastUpdate) : 0)
        let same = last.map { $0.title == title && $0.duration == duration && $0.playing == playing && $0.live == live } ?? false
        if !force, same, abs(time - expected) < 1.5 { return }
        last = (title, duration, playing, live)
        lastTime = time
        lastUpdate = Date()

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: live,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if !live, duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = max(0, time)
        }
        let c = MPNowPlayingInfoCenter.default()
        c.nowPlayingInfo = info
        c.playbackState = playing ? .playing : .paused
        let cc = MPRemoteCommandCenter.shared()
        cc.changePlaybackPositionCommand.isEnabled = !live
        cc.skipForwardCommand.isEnabled = !live
        cc.skipBackwardCommand.isEnabled = !live
    }

    private func register() {
        guard targets.isEmpty else { return }
        let cc = MPRemoteCommandCenter.shared()
        func on(_ cmd: MPRemoteCommand, _ run: @escaping @MainActor (PlayerWindowController, MPRemoteCommandEvent) -> Bool) {
            cmd.isEnabled = true
            let t = cmd.addTarget { [weak self] e in
                MainActor.assumeIsolated {
                    guard let p = self?.active, run(p, e) else { return .noActionableNowPlayingItem }
                    return .success
                }
            }
            targets.append((cmd, t))
        }
        on(cc.togglePlayPauseCommand) { p, _ in p.remoteSetPlaying(nil) }
        on(cc.playCommand) { p, _ in p.remoteSetPlaying(true) }
        on(cc.pauseCommand) { p, _ in p.remoteSetPlaying(false) }
        cc.skipForwardCommand.preferredIntervals = [NSNumber(value: Settings.shared.seekStep)]
        cc.skipBackwardCommand.preferredIntervals = [NSNumber(value: Settings.shared.seekStep)]
        on(cc.skipForwardCommand) { p, e in p.remoteSkip((e as? MPSkipIntervalCommandEvent)?.interval ?? Settings.shared.seekStep) }
        on(cc.skipBackwardCommand) { p, e in p.remoteSkip(-((e as? MPSkipIntervalCommandEvent)?.interval ?? Settings.shared.seekStep)) }
        on(cc.changePlaybackPositionCommand) { p, e in
            guard let e = e as? MPChangePlaybackPositionCommandEvent else { return false }
            return p.remoteSeek(to: e.positionTime)
        }
        // Not a playlist player.
        cc.nextTrackCommand.isEnabled = false
        cc.previousTrackCommand.isEnabled = false
    }
}
