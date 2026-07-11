# Wallpaper Silicon

Wallpaper Silicon is an Apple Silicon-native macOS wallpaper application for a personal Wallpaper Engine library. It indexes local projects, synchronizes subscribed Steam Workshop items through SteamCMD, restores per-display playback, and keeps package inspection and export in Advanced Tools.

## Requirements

- Apple Silicon Mac
- macOS 15 or later
- A licensed Steam copy of Wallpaper Engine for Wallpaper Engine runtime assets and Workshop access
- Xcode 16 or later to build from source

Wallpaper Silicon does not bundle Wallpaper Engine or its proprietary asset corpus. Onboarding can copy the required assets from the user's licensed Steam installation into `~/Library/Application Support/Wallpaper Silicon/Assets/<version>`.

## Product experience

- **Library** indexes managed, Workshop, and security-scoped external wallpapers with search, favorites, compatibility, and download status.
- **Discover** signs into SteamCMD, handles Steam Guard, synchronizes subscriptions, and downloads Workshop items.
- **Playlists** support sequential or shuffled playback, global or per-display assignment, persisted position, and ten-second preloading.
- **Advanced Tools** retains `.pkg` inspection, extraction/export, and renderer diagnostics.
- Closing the main window leaves desktop playback and menu-bar controls running.

Video projects use AVFoundation. Web projects use an in-process `wallpapersilicon://` WebKit scheme rather than a localhost server. Scene projects use the native renderer and report `ready`, `degraded`, or `failed` compatibility instead of hiding unsupported effects.

## Build

```sh
xcodebuild \
  -project WallpaperExtractor.xcodeproj \
  -scheme WallpaperExtractor \
  -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  build
```

Sparkle and Sentry are exact-pinned Swift package dependencies. Configure `SUFeedURL`, `SUPublicEDKey`, and `WallpaperSiliconSentryDSN` only in signed release configuration. Diagnostics are off until the user explicitly opts in.

## Distribution

`Tools/release.sh` archives an arm64 Developer ID build, creates a DMG, submits it with `notarytool`, staples it, and verifies it with `codesign` and Gatekeeper. It expects signing identifiers and App Store Connect notary credentials from the environment; no credentials belong in the repository.

## Legal

Wallpaper Silicon is not affiliated with or endorsed by Wallpaper Engine, Valve Corporation, or Steam. Wallpaper Engine and Steam are trademarks of their respective owners. Users are responsible for owning the necessary licenses and respecting Workshop creators' rights. See [PRIVACY.md](PRIVACY.md) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES).

Licensed under the GNU General Public License, version 3. See [LICENSE](LICENSE).
