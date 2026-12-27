import Foundation
import Combine
import MediaPlayer

/// Owned by the app, not a window. A restored (paused) queue must not take over
/// another app's system controls before the user actually starts playback.
@MainActor
final class SystemPlayback: ObservableObject {
    let library: MusicLibrary
    private var changes: AnyCancellable?
    private var audioChanges: AnyCancellable?
    private var audioProgress: MusicLibrary.VideoProgress?
    private var targets: [(MPRemoteCommand, Any)] = []
    private var scheduled = false
    private var generation = 0

    init(library: MusicLibrary) {
        self.library = library
        changes = library.objectWillChange.sink { [weak self] in self?.scheduleRefresh() }
    }

    private func scheduleRefresh() {
        guard !scheduled else { return }
        scheduled = true
        // Published values change after objectWillChange. Coalesce changes
        // from one transition (e.g. pause local -> open video).
        DispatchQueue.main.async { [weak self] in
            self?.scheduled = false
            self?.refresh()
        }
    }

    private func refresh() {
        let progress = library.video != nil && library.videoProgress.usesAudio ? library.videoProgress : nil
        if progress !== audioProgress {
            releaseControls()
            audioProgress = progress
            audioChanges = progress.flatMap { audio in
                audio.$state.combineLatest(audio.$duration)
                    .sink { [weak self] _ in self?.scheduleRefresh() }
            }
        }
        if let progress, let song = library.video {
            refreshAudio(song, progress: progress)
            return
        }
        guard library.video == nil, let song = library.current, library.duration > 0,
              library.playing || !targets.isEmpty else {
            releaseControls()
            return
        }
        let center = MPRemoteCommandCenter.shared()
        if targets.isEmpty {
            bind(center.playCommand) { music, _ in if !music.playing { music.toggle() } }
            bind(center.pauseCommand) { music, _ in music.pause() }
            bind(center.togglePlayPauseCommand) { music, _ in music.toggle() }
            bind(center.previousTrackCommand) { music, _ in music.step(forward: false) }
            bind(center.nextTrackCommand) { music, _ in music.step(forward: true) }
            bind(center.changePlaybackPositionCommand) { music, position in
                if let position { music.seek(to: position) }
            }
        }
        center.previousTrackCommand.isEnabled = library.queue.neighbor(forward: false) != nil
        center.nextTrackCommand.isEnabled = library.queue.neighbor(forward: true) != nil
        publish(song, duration: library.duration, elapsed: library.elapsed, playing: library.playing)
    }

    private func refreshAudio(_ song: Track, progress: MusicLibrary.VideoProgress) {
        guard progress.duration > 0, progress.state != .failed,
              progress.state == .playing || !targets.isEmpty else {
            releaseControls()
            return
        }
        let center = MPRemoteCommandCenter.shared()
        if targets.isEmpty {
            bind(center.playCommand) { music, _ in
                let audio = music.videoProgress
                if audio.state == .paused || audio.state == .ended { audio.toggle?() }
            }
            bind(center.pauseCommand) { music, _ in
                let audio = music.videoProgress
                if audio.state == .playing || audio.state == .buffering { audio.toggle?() }
            }
            bind(center.togglePlayPauseCommand) { music, _ in music.videoProgress.toggle?() }
            bind(center.previousTrackCommand) { music, _ in music.stepVideo(forward: false) }
            bind(center.nextTrackCommand) { music, _ in music.stepVideo(forward: true) }
            bind(center.changePlaybackPositionCommand) { music, position in
                if let position { music.videoProgress.seek(to: position) }
            }
        }
        let index = library.videoRows.firstIndex { $0.id == song.id } ?? 0
        center.previousTrackCommand.isEnabled = index > 0
        center.nextTrackCommand.isEnabled = index + 1 < library.videoRows.count
        publish(song, duration: progress.duration, elapsed: progress.elapsed, playing: progress.state == .playing)
    }

    private func publish(_ song: Track, duration: Double, elapsed: Double, playing: Bool) {
        let info = MPNowPlayingInfoCenter.default()
        var values: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0
        ]
        if let album = song.album { values[MPMediaItemPropertyAlbumTitle] = album }
        info.nowPlayingInfo = values
        #if os(macOS)
        info.playbackState = playing ? .playing : .paused
        #endif
    }

    private func bind(_ command: MPRemoteCommand, action: @escaping @MainActor (MusicLibrary, Double?) -> Void) {
        let session = generation
        command.isEnabled = true
        let token = command.addTarget { [weak self] event in
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor [weak self] in
                guard let self, session == self.generation else { return }
                if let audio = self.audioProgress {
                    guard self.library.video != nil, self.library.videoProgress === audio else { return }
                } else if self.library.video != nil || self.library.current == nil { return }
                action(self.library, position)
            }
            return .success
        }
        targets.append((command, token))
    }

    private func releaseControls() {
        guard !targets.isEmpty else { return }
        generation += 1
        for (command, token) in targets {
            command.removeTarget(token)
            command.isEnabled = true
        }
        targets.removeAll()
        let info = MPNowPlayingInfoCenter.default()
        #if os(macOS)
        info.playbackState = .stopped
        #endif
        info.nowPlayingInfo = nil
    }
}
