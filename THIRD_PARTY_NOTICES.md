# Third-Party Notices

Wallpaper Silicon includes or builds on the software below. The full license texts are in [ThirdPartyLicenses](ThirdPartyLicenses) and go into every packaged release.

| Software | Version | Use | License |
| --- | --- | --- | --- |
| [glslang](https://github.com/KhronosGroup/glslang) | 16.3.0 | Bundled tool that compiles GLSL to SPIR-V | [Several, mostly BSD-style](ThirdPartyLicenses/glslang.txt) |
| [SPIRV-Tools](https://github.com/KhronosGroup/SPIRV-Tools) | as pinned by glslang | Built into glslang | [Apache 2.0](ThirdPartyLicenses/SPIRV-Tools.txt) |
| [SPIRV-Headers](https://github.com/KhronosGroup/SPIRV-Headers) | as pinned by glslang | Built into glslang | [MIT-style](ThirdPartyLicenses/SPIRV-Headers.txt) |
| [SPIRV-Cross](https://github.com/KhronosGroup/SPIRV-Cross) | vulkan-sdk-1.4.350.0 | Bundled tool that turns SPIR-V into Metal | [Apache 2.0](ThirdPartyLicenses/SPIRV-Cross.txt) |
| [Sparkle](https://github.com/sparkle-project/Sparkle) | 2.9.2 | App updates | [MIT and others](ThirdPartyLicenses/Sparkle.txt) |
| [Sentry Cocoa](https://github.com/getsentry/sentry-cocoa) | 8.46.0 | Optional diagnostics | [MIT](ThirdPartyLicenses/Sentry-Cocoa.txt) |
| [RePKG](https://github.com/notscuffed/repkg) | | Reference for the package and texture formats | [MIT](ThirdPartyLicenses/RePKG.txt) |

`Tools/setup_compiler.sh` builds the two bundled tools from their official sources.

Wallpaper Engine, Steam and Valve are trademarks of their respective owners. Wallpaper Silicon is an independent, unofficial app and is not endorsed by them.
