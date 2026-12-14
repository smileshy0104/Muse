import Foundation
import Combine
import MediaPlayer

/// Owned by the app, not a window. A restored (paused) queue must not take over
/// another app's system controls before the user actually starts local playback.
@MainActor
final class SystemPlayback: ObservableObject {
    let library: MusicLibrary
    private var changes: AnyCancellable?
    private var targets: [(MPRemoteCommand, Any)] = []
    private var scheduled = false
    private var generation = 0

    init(library: MusicLibrary) {
        self.library = library
        changes = library.objectWillChange.sink { [weak self] in
            guard let self, !self.scheduled else { return }
            self.scheduled = true
            // Published values change after objectWillChange. Coalesce changes
            // from one transition (e.g. pause local -> open video).
            DispatchQueue.main.async { [weak self] in
                self?.scheduled = false
                self?.refresh()
            }
        }
    }

    private func refresh() {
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
        let info = MPNowPlayingInfoCenter.default()
        var values: [String: Any] = [
            MPMediaItemPropertyTitle: song.title,
            MPMediaItemPropertyArtist: song.artist,
            MPMediaItemPropertyPlaybackDuration: library.duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: library.elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: library.playing ? 1.0 : 0.0
        ]
        if let album = song.album { values[MPMediaItemPropertyAlbumTitle] = album }
        info.nowPlayingInfo = values
        #if os(macOS)
        info.playbackState = library.playing ? .playing : .paused
        #endif
    }

    private func bind(_ command: MPRemoteCommand, action: @escaping @MainActor (MusicLibrary, Double?) -> Void) {
        let session = generation
        command.isEnabled = true
        let token = command.addTarget { [weak self] event in
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor [weak self] in
                guard let self, session == self.generation, self.library.video == nil,
                      self.library.current != nil else { return }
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
