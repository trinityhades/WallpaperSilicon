import Foundation
import WebKit

/// The steamcommunity.com sign-in kept by the app's web views. Steam treats it separately from
/// the SteamCMD session, and reading a subscription list needs it.
@MainActor
enum SteamWebSession {
    static let signInURL = URL(string: "https://steamcommunity.com/login/home/?goto=app%2F431960%2Fworkshop%2F")!

    static func isSignedIn() async -> Bool {
        let cookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        return cookies.contains { cookie in
            cookie.name == "steamLoginSecure" && !cookie.value.isEmpty
                && cookie.domain.hasSuffix("steamcommunity.com")
                && (cookie.expiresDate ?? .distantFuture) > Date()
        }
    }

    static func signOut() async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await store.dataRecords(ofTypes: types).filter {
            $0.displayName.contains("steamcommunity") || $0.displayName.contains("steampowered")
        }
        await store.removeData(ofTypes: types, for: records)
    }
}
