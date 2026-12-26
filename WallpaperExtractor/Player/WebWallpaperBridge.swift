import Foundation

/// The parts of Wallpaper Engine's web API that pages rely on: the author's settings and the sound
/// spectrum. See https://docs.wallpaperengine.io/en/web/overview.html
nonisolated enum WebWallpaperBridge {
    /// Posted by the page when it starts listening to sound.
    static let audioMessage = "wallpaperAudio"

    /// Runs before the page's own scripts.
    static func script(for project: WallpaperProject) -> String {
        let properties = project.userPropertyDefinitions.compactMapValues { definition -> [String: Any]? in
            guard let value = definition["value"], !(value is NSNull) else { return nil }
            return definition.filter { ["type", "text", "order", "min", "max", "options"].contains($0.key) }
                .merging(["value": value]) { $1 }
        }
        return """
            (function() {
                const properties = \(json(properties));
                const listeners = [];
                window.wallpaperRegisterAudioListener = function(callback) {
                    if (typeof callback !== 'function') return;
                    listeners.push(callback);
                    window.webkit.messageHandlers.\(audioMessage).postMessage(true);
                };
                window.__receiveWallpaperAudio = function(bands) {
                    for (const callback of listeners) {
                        try { callback(bands.slice()); } catch (e) { console.error(e); }
                    }
                };
                // Pages set the listener while loading, or replace it when they are done.
                let served;
                function deliver() {
                    const listener = window.wallpaperPropertyListener;
                    if (!listener || listener === served) return;
                    served = listener;
                    try { if (listener.applyGeneralProperties) listener.applyGeneralProperties({ fps: 60 }); }
                    catch (e) { console.error(e); }
                    try { if (listener.applyUserProperties) listener.applyUserProperties(properties); }
                    catch (e) { console.error(e); }
                }
                window.addEventListener('load', function() { setTimeout(deliver, 0); setTimeout(deliver, 1000); });
            })();
            """
    }

    /// 64 bands of the left channel, then 64 of the right.
    static func audioCall(_ spectrum: SceneAudioSpectrum) -> String {
        let bands = (spectrum.bands(64, .left) + spectrum.bands(64, .right))
            .map { ($0 * 10_000).rounded() / 10_000 }
        return "window.__receiveWallpaperAudio && window.__receiveWallpaperAudio(\(json(bands)));"
    }

    private static func json(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
            let data = try? JSONSerialization.data(withJSONObject: value),
            let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
