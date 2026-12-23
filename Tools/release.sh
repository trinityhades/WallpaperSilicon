#!/bin/zsh
set -euo pipefail

: "${DEVELOPER_ID_APPLICATION:?Set DEVELOPER_ID_APPLICATION to the Developer ID Application identity}"
: "${NOTARY_KEYCHAIN_PROFILE:?Set NOTARY_KEYCHAIN_PROFILE to a notarytool keychain profile}"
: "${SPARKLE_FEED_URL:?Set SPARKLE_FEED_URL to the HTTPS appcast URL}"
: "${SPARKLE_PUBLIC_ED_KEY:?Set SPARKLE_PUBLIC_ED_KEY to the Sparkle EdDSA public key}"
: "${SPARKLE_PRIVATE_KEY_FILE:?Set SPARKLE_PRIVATE_KEY_FILE to the protected Sparkle private key file}"
: "${SPARKLE_SIGN_UPDATE:?Set SPARKLE_SIGN_UPDATE to Sparkle's sign_update executable}"
SENTRY_DSN="${SENTRY_DSN:-}"

ROOT="${0:A:h:h}"
BUILD_DIR="${ROOT}/build/release"
ARCHIVE="${BUILD_DIR}/Wallpaper Silicon.xcarchive"
EXPORT_DIR="${BUILD_DIR}/export"
DMG="${BUILD_DIR}/Wallpaper-Silicon.dmg"
APP="${EXPORT_DIR}/Wallpaper Silicon.app"
DMG_ROOT="${BUILD_DIR}/dmg"

rm -rf "${BUILD_DIR}"
mkdir -p "${EXPORT_DIR}"

xcodebuild archive \
  -project "${ROOT}/WallpaperExtractor.xcodeproj" \
  -scheme WallpaperExtractor \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "${ARCHIVE}" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  SPARKLE_FEED_URL="${SPARKLE_FEED_URL}" \
  SPARKLE_PUBLIC_ED_KEY="${SPARKLE_PUBLIC_ED_KEY}" \
  SENTRY_DSN="${SENTRY_DSN}" \
  CODE_SIGN_IDENTITY="${DEVELOPER_ID_APPLICATION}"

xcodebuild -exportArchive \
  -archivePath "${ARCHIVE}" \
  -exportPath "${EXPORT_DIR}" \
  -exportOptionsPlist "${ROOT}/Tools/ExportOptions.plist"

if find "${APP}" \( -type d -iname assets -o -type f \( \
  -name 'scene.pkg' -o -name '*.frag' -o -name '*.vert' \) \) -print -quit | grep -q .; then
  print -u2 "Refusing release: a Wallpaper Engine asset or shader corpus is present in the app bundle."
  exit 1
fi

codesign --verify --deep --strict --verbose=2 "${APP}"
mkdir -p "${DMG_ROOT}"
cp -R "${APP}" "${DMG_ROOT}/"
cp "${ROOT}/LICENSE" "${DMG_ROOT}/LICENSE.txt"
cp "${ROOT}/PRIVACY.md" "${DMG_ROOT}/Privacy Policy.md"
cp "${ROOT}/THIRD_PARTY_NOTICES.md" "${DMG_ROOT}/Third-Party Notices.md"
cp -R "${ROOT}/ThirdPartyLicenses" "${DMG_ROOT}/Third-Party Licenses"
cp "${ROOT}/Tools/SBOM.spdx.json" "${DMG_ROOT}/SBOM.spdx.json"
ln -s /Applications "${DMG_ROOT}/Applications"
hdiutil create -volname "Wallpaper Silicon" -srcfolder "${DMG_ROOT}" -ov -format UDZO "${DMG}"
xcrun notarytool submit "${DMG}" --keychain-profile "${NOTARY_KEYCHAIN_PROFILE}" --wait
xcrun stapler staple "${DMG}"
xcrun stapler validate "${DMG}"
codesign --verify --deep --strict --verbose=2 "${APP}"
spctl --assess --type execute --verbose=4 "${APP}"
spctl --assess --type open --context context:primary-signature --verbose=4 "${DMG}"

SPARKLE_SIGNATURE=$("${SPARKLE_SIGN_UPDATE}" \
  --ed-key-file "${SPARKLE_PRIVATE_KEY_FILE}" -p "${DMG}")
"${SPARKLE_SIGN_UPDATE}" --verify "${DMG}" "${SPARKLE_SIGNATURE}"

print "Release verified: ${DMG}"
print "Sparkle enclosure: sparkle:edSignature=\"${SPARKLE_SIGNATURE}\" length=\"$(stat -f %z "${DMG}")\""
