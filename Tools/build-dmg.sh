#!/bin/zsh
# Builds a DMG without a paid developer account. The app is signed ad hoc and not notarized,
# so people have to allow it in System Settings the first time. For a notarized build see release.sh.
set -euo pipefail

ROOT="${0:A:h:h}"
OUT="${ROOT}/build/free-release"
DERIVED="${ROOT}/build/DerivedData"
STAGE="${OUT}/dmg"
# Set PACKAGES to reuse Swift packages that are already downloaded.
PACKAGES="${PACKAGES:-${DERIVED}/SourcePackages}"

rm -rf "${ROOT}/build/free-release"
mkdir -p "${STAGE}"

# An ad hoc signature has no team, and the hardened runtime would refuse to load the
# frameworks because of that. Leaving out the base entitlements removes debugger access.
xcodebuild -project "${ROOT}/WallpaperExtractor.xcodeproj" -scheme WallpaperExtractor \
  -configuration Release -destination 'platform=macOS,arch=arm64' -derivedDataPath "${DERIVED}" \
  -clonedSourcePackagesDirPath "${PACKAGES}" \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= \
  ENABLE_HARDENED_RUNTIME=NO CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  COMPILER_INDEX_STORE_ENABLE=NO clean build > "${OUT}/build.log" 2>&1 \
  || { grep -E "error:" "${OUT}/build.log" | sort -u; exit 1; }

APP="${STAGE}/Wallpaper Silicon.app"
ditto "${DERIVED}/Build/Products/Release/Wallpaper Silicon.app" "${APP}"

if find "${APP}" \( -type d -iname assets -o -type f \( \
  -name 'scene.pkg' -o -name '*.frag' -o -name '*.vert' \) \) -print -quit | grep -q .; then
  print -u2 "Refusing release: Wallpaper Engine files are present in the app."
  exit 1
fi
codesign --verify --deep --strict "${APP}"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${APP}/Contents/Info.plist")"
DMG="${OUT}/Wallpaper-Silicon-${VERSION}.dmg"
# Set DMGBUILD to use an installed dmgbuild (https://github.com/dmgbuild/dmgbuild).
if [[ -z "${DMGBUILD:-}" ]]; then
  python3 -m venv "${OUT}/dmgbuild"
  "${OUT}/dmgbuild/bin/pip" install --quiet dmgbuild==2.0.0
  DMGBUILD="${OUT}/dmgbuild/bin/dmgbuild"
fi
"${DMGBUILD}" -s "${ROOT}/Tools/dmg/settings.py" -D root="${ROOT}" -D app="${APP}" \
  "Wallpaper Silicon" "${DMG}"

MOUNT="$(mktemp -d)"
hdiutil attach -quiet -nobrowse -readonly -mountpoint "${MOUNT}" "${DMG}"
trap 'hdiutil detach -quiet "${MOUNT}"' EXIT
codesign --verify --deep --strict "${MOUNT}/Wallpaper Silicon.app"
"${ROOT}/Tools/make-appcast.sh" "${DMG}" "${MOUNT}/Wallpaper Silicon.app" \
  "${PACKAGES}/artifacts/sparkle/Sparkle/bin"
shasum -a 256 "${DMG}"
