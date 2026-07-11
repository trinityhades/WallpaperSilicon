# Wallpaper Silicon Privacy Policy

Wallpaper Silicon stores its library, playlists, compiled artifacts, display assignments, and playback state locally under the user's Application Support directory. External imports retain a security-scoped bookmark so the app can reopen content selected by the user.

Steam authentication is performed by SteamCMD. Passwords are not persisted unless the user explicitly enables Keychain storage. Steam credentials, Steam Guard codes, command output containing secrets, account identifiers, local paths, wallpaper titles, wallpaper content, and screenshots must never be included in diagnostics.

Crash and performance diagnostics are optional and disabled by default. When enabled, Wallpaper Silicon sends scrubbed technical crash and performance data to the configured Sentry project. The setting can be disabled at any time, which closes the diagnostics client for the remainder of the process.

Update checks use the configured Sparkle appcast. Wallpaper Silicon does not operate an incoming network listener; web wallpapers load through a private in-process URL scheme.

This policy is a launch-ready technical baseline and must receive legal review before public distribution.
