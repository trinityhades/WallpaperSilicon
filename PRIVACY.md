# Wallpaper Silicon Privacy Policy

Wallpaper Silicon stores its library, playlists, compiled artifacts, display assignments, and playback state locally under the user's Application Support directory. External imports retain a security-scoped bookmark so the app can reopen content selected by the user.

Steam authentication is performed by SteamCMD, which keeps its own saved session on this Mac. The password is handed to SteamCMD when it starts, so other software running under the same user could see it while a sign-in is in progress. Passwords are not persisted unless the user explicitly enables Keychain storage.

Browsing the Workshop and syncing subscriptions use Steam's website inside the app. Signing in there is separate from SteamCMD; the website's cookies stay in the app's own web storage and can be cleared under Settings › Steam. Steam credentials, Steam Guard codes, command output containing secrets, account identifiers, local paths, wallpaper titles, wallpaper content, and screenshots must never be included in diagnostics.

Crash and performance diagnostics are optional and disabled by default. When enabled, Wallpaper Silicon sends scrubbed technical crash and performance data to the configured Sentry project. The setting can be disabled at any time, which closes the diagnostics client for the remainder of the process.

Audio-reactive wallpapers can follow the sound the Mac is playing. This is off by default and additionally requires macOS permission. While it is on and a visible wallpaper uses it, Wallpaper Silicon keeps less than half a second of system output in memory to measure its frequency spectrum. The sound is never written to disk, included in diagnostics, or sent anywhere, and the microphone is not used.

Wallpapers that show the current song get its title from what Music and Spotify announce on this Mac. For the album cover, Wallpaper Silicon asks the Music app, which requires macOS permission. This happens only while such a wallpaper runs. The song and cover are never written to disk or sent anywhere.

The app looks for updates on its GitHub releases page once a day and installs them automatically. Both can be turned off in Settings. GitHub receives the request and its IP address, as with any download; no information about you or your library is sent. Wallpaper Silicon does not operate an incoming network listener; web wallpapers load through a private in-process URL scheme.
