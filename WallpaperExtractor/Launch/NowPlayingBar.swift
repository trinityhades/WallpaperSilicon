import AppKit
import SwiftUI

/// What is on the desktop right now, shown under every tab.
struct NowPlayingBar: View {
    @EnvironmentObject private var library: WallpaperLibraryModel
    @EnvironmentObject private var router: AppRouter
    @ObservedObject private var player = WallpaperDesktopPlayer.shared
    @ObservedObject private var playback = PlaylistPlaybackCoordinator.shared
    @AppStorage("wallpaperPlayerMuted") private var muted = false

    var body: some View {
        if player.isActive {
            HStack(spacing: 12) {
                WallpaperThumbnailView(url: player.activeProject?.previewURL)
                    .frame(width: 56, height: 35)
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                VStack(alignment: .leading, spacing: 1) {
                    Text(player.activeProject?.title ?? "Wallpaper").fontWeight(.medium).lineLimit(1)
                    status.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                if playback.activePlaylistID != nil {
                    button("Previous wallpaper", "backward.fill") { playback.previous() }
                    button("Next wallpaper", "forward.fill") { playback.next() }
                }
                button(muted ? "Unmute" : "Mute", muted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                    muted.toggle()
                }
                button("Display and playback settings", "slider.horizontal.3") {
                    router.sheet = .displaySettings
                }
                button("Stop wallpaper", "stop.fill") {
                    playback.stop()
                    player.stop()
                }
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
    }

    @ViewBuilder private var status: some View {
        if let id = playback.activePlaylistID,
            let playlist = library.playlists.first(where: { $0.id == id }) {
            if let next = playback.nextTransitionAt {
                Text("\(playlist.name) · changes in \(next, style: .relative)")
            } else {
                Text(playlist.name)
            }
        } else {
            Text("On your desktop. It keeps playing when you close this window.")
        }
    }

    private func button(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 26, height: 24).contentShape(Rectangle())
        }
        .help(title)
        .accessibilityLabel(title)
    }
}
