import Foundation

/// How Steam wants the account owner to prove a new sign-in.
nonisolated enum SteamGuardMethod: Equatable, Sendable {
    case email
    case authenticator
}

/// What a SteamCMD run says about the account session. Phrases come from SteamCMD's own strings.
nonisolated enum SteamLoginOutcome: Equatable, Sendable {
    case signedIn
    case invalidPassword
    case guardCodeNeeded(SteamGuardMethod)
    case guardCodeRejected
    case approvalTimedOut
    case sessionExpired
    case rateLimited
    case offline
    case unknown

    var message: String {
        switch self {
        case .signedIn:
            return "Signed in to Steam."
        case .invalidPassword:
            return "That account name or password isn’t right. Use your Steam account name, not your display name or email."
        case .guardCodeNeeded(.email):
            return "Steam emailed you a code. Enter it to finish signing in."
        case .guardCodeNeeded(.authenticator):
            return "Enter the current code from the Steam Mobile app."
        case .guardCodeRejected:
            return "That code didn’t work. Codes change every 30 seconds, so try the newest one."
        case .approvalTimedOut:
            return "The request on your phone expired before it was approved. Try again, or enter a code instead."
        case .sessionExpired:
            return "Your saved Steam session has expired. Sign in again to continue."
        case .rateLimited:
            return "Steam is limiting sign-in attempts right now. Wait a few minutes before trying again."
        case .offline:
            return "Steam couldn’t be reached. Check your internet connection and try again."
        case .unknown:
            return "Steam didn’t confirm the sign-in. Try again in a moment."
        }
    }
}

nonisolated struct SteamTransferProgress: Equatable, Sendable {
    var fraction: Double
    var completedBytes: Int64?
    var totalBytes: Int64?
}

nonisolated enum SteamOutputParser {
    /// Success is checked first: an approved phone sign-in prints both "Steam Guard" and "OK".
    static func loginOutcome(in output: String) -> SteamLoginOutcome {
        let text = output.lowercased()
        if text.contains("logged in ok")
            || text.range(of: #"waiting for user info\.*\s*ok"#, options: .regularExpression) != nil
        {
            return .signedIn
        }
        if text.contains("rate limit exceeded") || text.contains("logindeniedthrottle") {
            return .rateLimited
        }
        if text.contains("code mismatch") || text.contains("guard code was invalid")
            || text.contains("invalid login auth code")
        {
            return .guardCodeRejected
        }
        if text.contains("timed out waiting for confirmation") { return .approvalTimedOut }
        if text.contains("invalid password") { return .invalidPassword }
        if text.contains("cached credentials not found") || text.contains("no cached credentials")
            || text.contains("cached credential is invalid") || text.contains("no cached login")
            || text.contains("cannot renew its token")
        {
            return .sessionExpired
        }
        if text.contains("mobile authenticator") || text.contains("two-factor") {
            return .guardCodeNeeded(.authenticator)
        }
        if text.contains("has not been authenticated") || text.contains("account logon denied")
            || text.contains("steam guard code:")
        {
            return .guardCodeNeeded(.email)
        }
        if text.contains("no connection") || text.contains("network connection")
            || text.contains("(timeout)") || text.contains("service unavailable")
        {
            return .offline
        }
        return .unknown
    }

    /// Steam is waiting for a tap in the Steam Mobile app.
    static func isAwaitingPhoneApproval(_ output: String) -> Bool {
        output.localizedCaseInsensitiveContains("confirm the login in the steam mobile app")
    }

    /// Steam is waiting for typed input, which a background process never receives.
    static func isPromptingForCode(_ output: String) -> Bool {
        let tail = output.suffix(200).lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return tail.hasSuffix("steam guard code:") || tail.hasSuffix("two-factor code:")
    }

    static func transferProgress(in output: String) -> SteamTransferProgress? {
        let tail = String(output.suffix(2_000))
        if let match = lastMatch(#"progress: ([0-9.]+) \((\d+) / (\d+)\)"#, in: tail),
            let percent = Double(match[0])
        {
            return SteamTransferProgress(
                fraction: min(1, max(0, percent / 100)),
                completedBytes: Int64(match[1]), totalBytes: Int64(match[2]))
        }
        // SteamCMD updating itself: "[ 42%] Downloading update (…)".
        if let match = lastMatch(#"\[\s*(\d+)%\]"#, in: tail), let percent = Double(match[0]) {
            return SteamTransferProgress(fraction: min(1, max(0, percent / 100)))
        }
        return nil
    }

    /// Workshop item ID → folder, for every item SteamCMD says it saved.
    static func downloadedItems(in output: String) -> [String: URL] {
        var items: [String: URL] = [:]
        for match in matches(#"Success\. Downloaded item (\d+) to "([^"]+)""#, in: output) {
            items[match[0]] = URL(fileURLWithPath: match[1])
        }
        return items
    }

    /// Workshop item ID → reason, for every item SteamCMD could not save.
    static func failedItems(in output: String) -> [String: String] {
        var items: [String: String] = [:]
        for match in matches(#"ERROR! Download item (\d+) failed \(([^)]*)\)"#, in: output) {
            items[match[0]] = match[1]
        }
        // Asked again for an item that does not exist, Steam reports it this way instead.
        for match in matches(#"ERROR! Failed to get install info for item (\d+)"#, in: output) {
            items[match[0]] = "File Not Found"
        }
        return items
    }

    static func appFailure(in output: String) -> String? {
        if output.range(of: #"ERROR! .*No subscription"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        {
            return "This Steam account doesn’t own Wallpaper Engine. Sign in with the account that does."
        }
        if output.localizedCaseInsensitiveContains("not enough disk space")
            || output.localizedCaseInsensitiveContains("disk write failure")
        {
            return "Steam couldn’t save the files. Check that this Mac has enough free space."
        }
        if output.range(of: #"ERROR! (Failed to install app|App '?\d+'? state is)"#,
            options: [.regularExpression, .caseInsensitive]) != nil
        {
            return "Steam couldn’t finish downloading Wallpaper Engine. Try again in a moment."
        }
        return nil
    }

    static func itemFailureMessage(_ reason: String) -> String {
        switch reason.lowercased() {
        case "access denied", "no subscription":
            return "Steam won’t download this item. Sign in with the account that owns Wallpaper Engine."
        case "file not found", "no match":
            return "This item isn’t on the Workshop. It may have been removed or made private."
        case "timeout", "no connection":
            return "Steam stopped responding during the download. Try again."
        default:
            return "Steam couldn’t download this item. Try again in a moment."
        }
    }

    private static func lastMatch(_ pattern: String, in text: String) -> [String]? {
        matches(pattern, in: text).last
    }

    private static func matches(_ pattern: String, in text: String) -> [[String]] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let source = text as NSString
        return expression.matches(in: text, range: NSRange(location: 0, length: source.length))
            .map { match in
                (1..<match.numberOfRanges).map { index in
                    let range = match.range(at: index)
                    return range.location == NSNotFound ? "" : source.substring(with: range)
                }
            }
    }
}
