#!/bin/zsh
# Writes appcast.xml next to a DMG, which is what installed apps read to find the update.
# Upload both to the GitHub release: make-appcast.sh <dmg> <app> <folder with Sparkle's tools>
# The signing key comes from the login keychain, or from the file named by SPARKLE_KEY_FILE.
set -euo pipefail

DMG="$1" APP="$2" TOOLS="$3"
ROOT="${0:A:h:h}"
URL="${DOWNLOAD_URL:-https://github.com/trinityhades/WallpaperSilicon/releases/download}"
info() { /usr/libexec/PlistBuddy -c "Print :$1" "${APP}/Contents/Info.plist"; }

PUBLIC_KEY="$(info SUPublicEDKey)"
if [[ -z "${PUBLIC_KEY}" ]]; then
  print -u2 "No update feed written: SPARKLE_PUBLIC_ED_KEY is empty in the project."
  exit 0
fi
if [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then
  KEY=(--ed-key-file "${SPARKLE_KEY_FILE}")
else
  KEY=(--account wallpaper-silicon)
  # An update signed with another key would be refused by every installed app.
  [[ "$("${TOOLS}/generate_keys" --account wallpaper-silicon -p)" == "${PUBLIC_KEY}" ]] \
    || { print -u2 "The signing key does not match the one in the app."; exit 1; }
fi

VERSION="$(info CFBundleShortVersionString)"
SIGNATURE="$("${TOOLS}/sign_update" "${KEY[@]}" -p "${DMG}")"
NOTES="${ROOT}/docs/releases/${VERSION}.md"
cat > "${DMG:h}/appcast.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Wallpaper Silicon</title>
    <item>
      <title>${VERSION}</title>
      <pubDate>$(LC_ALL=C date -R)</pubDate>
      <sparkle:version>$(info CFBundleVersion)</sparkle:version>
      <sparkle:shortVersionString>${VERSION}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>$(info LSMinimumSystemVersion)</sparkle:minimumSystemVersion>
      <sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
      <description sparkle:format="markdown"><![CDATA[$(cat "${NOTES}")]]></description>
      <enclosure url="${URL}/v${VERSION}/${DMG:t}" length="$(stat -f %z "${DMG}")" type="application/octet-stream" sparkle:edSignature="${SIGNATURE}"/>
    </item>
  </channel>
</rss>
XML
xmllint --noout "${DMG:h}/appcast.xml"
