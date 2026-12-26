<div align="center">

<img src="docs/images/icon.png" width="128" alt="Wallpaper Silicon icon">

# Wallpaper Silicon

**Your Wallpaper Engine library, playing natively on Apple silicon.**

[![macOS 15+](https://img.shields.io/badge/macOS-15%2B-000000?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Apple silicon](https://img.shields.io/badge/Apple%20silicon-arm64-555555?logo=apple&logoColor=white)](#requirements)
[![Swift 6](https://img.shields.io/badge/Swift-6-FA7343?logo=swift&logoColor=white)](https://swift.org)
[![License](https://img.shields.io/badge/license-GPLv3-blue.svg)](LICENSE)

<img src="docs/images/hero.jpg" alt="The Wallpaper Silicon library over the Dream Space wallpaper">

</div>

Wallpaper Silicon is a macOS app that plays [Wallpaper Engine](https://www.wallpaperengine.io) scenes, videos and web wallpapers on your desktop. It downloads them from the Steam Workshop with your own account and draws scenes with a renderer written for Metal.

It is the successor to [Wallpaper Extractor](https://github.com/trinityhades/WallpaperExtractor), which could download Workshop projects and unpack them. The package and texture code from that app is what made this one possible, and it lives on here as the [Package Inspector](#package-inspector).

> [!NOTE]
> This is an independent project, not affiliated with Wallpaper Engine or Valve. You need your own licensed copy of Wallpaper Engine on Steam. No Wallpaper Engine files are included.

## See it move

| Falling petals, embers and smoke | Neon, rain and a live clock |
| :---: | :---: |
| <img src="docs/images/scene-sakura.gif" alt="A burning sakura tree with drifting petals and embers"> | <img src="docs/images/scene-lofi-cafe.gif" alt="A lofi cafe at night in the rain"> |

Recorded from the app's own desktop window.

### Change a wallpaper while it plays

Scenes come with their author's options. Change them from the menu bar and the desktop follows straight away.

<img src="docs/images/live-options.gif" alt="Switching a wallpaper's background and tint from the menu bar panel">

## Features

- **Scenes, videos and web wallpapers** in one library, with search, favorites, sorting and live previews.
- **Steam Workshop built in.** Browse, download with progress, add a wallpaper from its link, or sync your subscriptions. Sign-in supports Steam Guard codes and phone approval.
- **Live customization.** Colors, switches, sliders and images from the wallpaper's author, saved per wallpaper.
- **Menu bar control.** Close the main window and the wallpaper keeps playing.
- **Playlists**, in order or shuffled, for all displays or a chosen one.
- **Reacts to sound and mouse.** Audio visualizers can follow what your Mac is playing. This is off by default and the sound never leaves your Mac.
- **Easy on the machine.** Quality adapts to load, and rendering pauses when the wallpaper is hidden, the screen locks or the Mac sleeps.
- **Import** a project folder or `.pkg` by dropping it on the window. Press <kbd>⌘</kbd><kbd>K</kbd> for the command palette.

<table>
<tr>
<td width="68%"><img src="docs/images/library-light.png" alt="The library in light mode"></td>
<td width="32%"><img src="docs/images/menu-bar.png" alt="The menu bar panel"></td>
</tr>
<tr>
<td align="center">Library</td>
<td align="center">Menu bar panel</td>
</tr>
</table>

### Package Inspector

Look inside any `.pkg`, preview its textures and export what you need as PNG, MP4 or the original files.

<img src="docs/images/package-inspector.png" alt="The Package Inspector showing the contents of a scene package">

## Requirements

- A Mac with Apple silicon
- macOS 15 or later
- Wallpaper Engine on your Steam account, for Workshop downloads and the shared files that scenes need

## Install

1. Download the DMG from the [latest release](https://github.com/trinityhades/WallpaperSilicon/releases/latest).
2. Open it and drag **Wallpaper Silicon** to **Applications**.
3. Open the app. macOS will say it could not be checked. Click **Done**.
4. Go to **System Settings › Privacy & Security**, scroll down and click **Open Anyway**, then confirm.

You only do steps 3 and 4 once per download. They are needed because the app is not notarized by Apple, which requires a paid developer account. Only download it from this page. If you would rather not allow it, build it yourself.

The app updates itself from version 1.0.2 on. You can turn that off or check by hand under **Settings › General**. If you have an older version, download the new one once.

### Build it yourself

You need Xcode 26 or later.

```sh
git clone https://github.com/trinityhades/WallpaperSilicon.git
cd WallpaperSilicon
open WallpaperExtractor.xcodeproj
```

In Xcode, choose your own team under **Signing & Capabilities** for the `WallpaperExtractor` and `ShaderCompiler` targets, then press <kbd>⌘</kbd><kbd>R</kbd>.

You can also build from Terminal without a developer account:

```sh
xcodebuild -project WallpaperExtractor.xcodeproj -scheme WallpaperExtractor \
  -configuration Release -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath build/DerivedData \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= build
```

The app is then in `build/DerivedData/Build/Products/Release`. To make a DMG like the one in the releases, run `Tools/build-dmg.sh`.

## First launch

Setup walks you through three things. Each can be skipped and finished later in Settings.

1. **Connect Steam.** The app can install SteamCMD, Valve's download tool, for you. SteamCMD is Intel-only, so setup also installs Apple's Rosetta if your Mac doesn't have it.
2. **Get the scene files.** Scenes use shared files from Wallpaper Engine. The app downloads them with your account or uses a copy you already have.
3. **Pick a wallpaper.**

Steam's website keeps its own sign-in, so syncing private subscriptions asks you to sign in there once as well.

## What works, and what doesn't yet

Many Workshop scenes play well, but this is not a perfect copy of Wallpaper Engine. Particle paths differ slightly, and HDR bloom and some kinds of lighting are missing. Previews tell you when a wallpaper uses something unsupported. [docs/STATUS.md](docs/STATUS.md) has the details.

## How it works

| Part | Approach |
| --- | --- |
| Scenes | One Metal compositor per display, with multipass effects, puppet animation, particles, text and bloom |
| Shaders | Wallpaper Engine GLSL is translated on your Mac by glslang and SPIRV-Cross, in a separate process |
| Scene scripts | JavaScriptCore |
| Videos | AVFoundation |
| Web wallpapers | WebKit through a private in-app address, with no local server |
| Library | SQLite, stored on your Mac |

## Contributing

Bug reports and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) covers building, tests and what to put in a report. Please report security problems as described in [SECURITY.md](SECURITY.md).

## Support

If you enjoy the app, you can [buy me a coffee](https://buymeacoffee.com/trinityhades), or 1 MB of Mac RAM.

## Credits

- [RePKG](https://github.com/notscuffed/repkg) for documenting the package and texture formats
- [glslang](https://github.com/KhronosGroup/glslang) and [SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross) for shader translation
- [Sparkle](https://sparkle-project.org) for updates and [Sentry](https://sentry.io) for optional crash reports

The wallpapers in these images belong to their creators and are not part of this repository or its license:
[Dream Space](https://steamcommunity.com/sharedfiles/filedetails/?id=3080186362),
[The burning Sakura](https://steamcommunity.com/sharedfiles/filedetails/?id=1322444489),
[Lofi Cafe](https://steamcommunity.com/sharedfiles/filedetails/?id=2370927443) (artwork by [Bogdan MB0sco](https://www.artstation.com/mb0sco)),
[Windows Flow](https://steamcommunity.com/sharedfiles/filedetails/?id=2982864188),
[HyugaのGhost](https://steamcommunity.com/sharedfiles/filedetails/?id=3479521040),
[Chuva](https://steamcommunity.com/sharedfiles/filedetails/?id=3190546057),
[Highway In The Clouds](https://steamcommunity.com/sharedfiles/filedetails/?id=2798072874) by VISUALDON,
[Neon Fuel Stop](https://steamcommunity.com/sharedfiles/filedetails/?id=3701043281),
[Pastel Dreams](https://steamcommunity.com/sharedfiles/filedetails/?id=3247487228),
[Red&Blue](https://steamcommunity.com/sharedfiles/filedetails/?id=1852578046),
[Blue sky flight](https://steamcommunity.com/sharedfiles/filedetails/?id=2553418404) and
[Moving DVD logo](https://steamcommunity.com/sharedfiles/filedetails/?id=1596338075).
If one is yours and you would like it removed, please open an issue.

## License

Copyright © 2025-2026 Trinity Hades. Licensed under the [GNU General Public License, version 3](LICENSE).

You may use, change and share this app, including commercially. If you distribute it or a modified version, you must do so under the same license and provide the source code. It comes with no warranty.

Bundled tools and libraries keep their own licenses, listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). See also the [privacy policy](PRIVACY.md).

Wallpaper Engine, Steam and Valve are trademarks of their respective owners. Please respect the rights of Workshop creators.
