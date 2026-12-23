# Contributing

Thanks for helping. Small, focused pull requests are easiest to review. For a larger change, please open an issue first.

By contributing, you agree that your work is licensed under the [GNU General Public License, version 3](LICENSE), like the rest of the project.

## Build

Follow [Build it yourself](README.md#build-it-yourself) in the README. The Xcode project and scheme are still named `WallpaperExtractor`, after the app this one grew out of.

| Folder | Contents |
| --- | --- |
| `WallpaperExtractor/Launch` | Main window, setup, library, Discover and settings |
| `WallpaperExtractor/Player` | Loading and playing scenes, videos and web wallpapers |
| `WallpaperExtractor/MetalRenderer` | The Metal compositor |
| `WallpaperExtractor/ShaderCompiler`, `ShaderCompiler` | GLSL translation and the service it runs in |
| `WallpaperExtractor/SteamIntegration` | SteamCMD and Steam's website |
| `WallpaperExtractor/Core` | Library database, playlists and migration |
| `Tools` | Release script and helper tools |

`Tools/setup_compiler.sh` rebuilds the bundled glslang and SPIRV-Cross tools from source.

## Test

```sh
xcodebuild -project WallpaperExtractor.xcodeproj -scheme WallpaperExtractor \
  -destination 'platform=macOS,arch=arm64' \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= test
```

Some rendering tests use wallpapers installed from the Workshop. Without them, those tests are skipped or fail because the wallpaper is missing. The other tests need nothing extra.

## Never commit

- Wallpaper Engine files, or wallpapers and textures from the Workshop
- Steam names, passwords, codes or session files
- Signing keys, or paths from your own Mac

## Reporting a wallpaper that looks wrong

Include its Workshop link, a screenshot, your Mac model and macOS version, and any warnings shown in its preview.
