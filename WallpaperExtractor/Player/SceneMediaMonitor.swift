import Foundation

/// Tells scene scripts what Music or Spotify is playing. Both apps broadcast track changes on this
/// Mac; nothing is requested from them and no permission is needed. Cover art is not part of it.
final class SceneMediaMonitor {
    static let shared = SceneMediaMonitor()

    private struct Listener { weak var runtime: SceneScriptRuntime? }
    private var listeners: [Listener] = []
    private var observers: [NSObjectProtocol] = []
    private var playback: [String: Any] = ["type": "mediaPlaybackChanged", "data": ["state": 0]]
    private var properties: [String: Any]?

    /// What a newly started scene needs to know.
    var currentEvents: [[String: Any]] {
        [["type": "mediaStatusChanged", "data": ["enabled": true]], playback] + (properties.map { [$0] } ?? [])
    }

    func add(_ runtime: SceneScriptRuntime) {
        listeners.removeAll { $0.runtime == nil || $0.runtime === runtime }
        listeners.append(Listener(runtime: runtime))
        guard observers.isEmpty else { return }
        for name in ["com.apple.Music.playerInfo", "com.spotify.client.PlaybackStateChanged"] {
            observers.append(DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main) { [weak self] note in
                let info = note.userInfo ?? [:]
                let texts = ["Name", "Artist", "Album", "Album Artist", "Genre", "Player State"].map { info[$0] as? String ?? "" }
                MainActor.assumeIsolated { self?.receive(texts) }
            })
        }
    }

    /// `texts`: title, artist, album, album artist, genre, player state.
    func receive(_ texts: [String]) {
        let state = texts[5] == "Playing" ? 1 : texts[5] == "Paused" ? 2 : 0
        playback = ["type": "mediaPlaybackChanged", "data": ["state": state]]
        properties = state == 0 ? nil : ["type": "mediaPropertiesChanged", "data": ["title": texts[0], "artist": texts[1],
            "subTitle": "", "albumTitle": texts[2], "albumArtist": texts[3].isEmpty ? texts[1] : texts[3],
            "genres": texts[4], "contentType": "music"]]
        for listener in listeners {
            if let properties { listener.runtime?.postMediaEvent(properties) }
            listener.runtime?.postMediaEvent(playback)
        }
    }
}
