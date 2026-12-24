import Combine
import Foundation
import SwiftUI

#if canImport(Sentry)
import Sentry
#endif

#if canImport(Sparkle)
import Sparkle
#endif

@MainActor
final class ReleaseServices: ObservableObject {
    static let shared = ReleaseServices()

    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var lastUpdateCheck: Date?
    private var diagnosticsStarted = false

#if canImport(Sparkle)
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )
#endif

    private init() {}

    func configure() {
        configureUpdates()
        configureDiagnostics(
            enabled: UserDefaults.standard.bool(forKey: "WallpaperSilicon.diagnosticsConsent")
        )
    }

    func setAutomaticUpdateChecks(_ enabled: Bool) {
#if canImport(Sparkle)
        updaterController.updater.automaticallyChecksForUpdates = enabled
#endif
    }

    func setAutomaticUpdateInstalls(_ enabled: Bool) {
#if canImport(Sparkle)
        updaterController.updater.automaticallyDownloadsUpdates = enabled
#endif
    }

    func checkForUpdates() {
#if canImport(Sparkle)
        updaterController.checkForUpdates(nil)
#endif
    }

    func configureDiagnostics(enabled: Bool) {
#if canImport(Sentry)
        guard enabled else {
            if diagnosticsStarted {
                SentrySDK.close()
                diagnosticsStarted = false
            }
            return
        }

        guard !diagnosticsStarted,
              let dsn = Bundle.main.object(forInfoDictionaryKey: "WallpaperSiliconSentryDSN") as? String,
              !dsn.isEmpty else { return }

        SentrySDK.start { options in
            options.dsn = dsn
            options.sendDefaultPii = false
            options.enableAutoSessionTracking = true
            options.enableAppHangTracking = true
            options.tracesSampleRate = 0.05
            options.beforeBreadcrumb = { _ in nil }
            options.beforeSend = { event in
                event.user = nil
                event.extra = nil
                event.tags = nil
                return event
            }
        }
        diagnosticsStarted = true
#endif
    }

    private func configureUpdates() {
#if canImport(Sparkle)
        // The library window calls this again each time it opens.
        guard !canCheckForUpdates else { return }
        // Sparkle shows an error at launch when it has an address but no key.
        let info = Bundle.main.infoDictionary ?? [:]
        guard ["SUFeedURL", "SUPublicEDKey"].allSatisfy({ (info[$0] as? String)?.isEmpty == false }) else { return }

        let defaults = UserDefaults.standard, updater = updaterController.updater
        updater.automaticallyChecksForUpdates = defaults.object(
            forKey: "WallpaperSilicon.checksForUpdates") as? Bool ?? true
        updater.automaticallyDownloadsUpdates = defaults.object(
            forKey: "WallpaperSilicon.installsUpdates") as? Bool ?? true
        updaterController.startUpdater()
        updater.publisher(for: \.lastUpdateCheckDate).assign(to: &$lastUpdateCheck)
        canCheckForUpdates = true
#endif
    }
}
