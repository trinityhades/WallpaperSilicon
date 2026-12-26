import Foundation
import XCTest
@testable import WallpaperSilicon

/// Runs the real sign-in and download code against a script that prints SteamCMD's own phrases.
/// Keychain access is in memory under XCTest, so no real account is read or replaced.
@MainActor
final class SteamSignInTests: XCTestCase {
    private var folder: URL!
    private var defaults: UserDefaults!
    private let suite = "SteamSignInTests"

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("SteamSignInTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        UserDefaults.standard.removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
        Keychain.delete(service: "WallpaperSilicon", account: "steam.username")
        Keychain.delete(service: "WallpaperSilicon", account: "steam.password")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: folder)
    }

    /// - Parameter script: Body of a shell script standing in for SteamCMD.
    private func makeManager(_ script: String) throws -> SteamCMDManager {
        let tool = folder.appendingPathComponent("steamcmd")
        try "#!/bin/bash\n\(script)\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let manager = SteamCMDManager(defaults: defaults)
        manager.setSteamCMDPath(tool)
        return manager
    }

    private func signInOutcome(_ work: () async throws -> Void) async -> SteamLoginOutcome? {
        do {
            try await work()
            return .signedIn
        } catch SteamCMDError.signIn(let outcome) {
            return outcome
        } catch {
            XCTFail("Unexpected error: \(error)")
            return nil
        }
    }

    // MARK: Output

    func testApprovedPhoneSignInCountsAsSignedIn() {
        let output = """
            This account is protected by a Steam Guard mobile authenticator.
            Please confirm the login in the Steam Mobile app on your phone.
            Waiting for confirmation...
            Waiting for confirmation...OK
            Waiting for client config...OK
            Waiting for user info...OK
            """
        XCTAssertEqual(SteamOutputParser.loginOutcome(in: output), .signedIn)
    }

    func testLoginOutcomesAreToldApart() {
        let expected: [(String, SteamLoginOutcome)] = [
            ("FAILED (Invalid Password)", .invalidPassword),
            ("FAILED (Rate Limit Exceeded)", .rateLimited),
            ("FAILED (Two-factor code mismatch)", .guardCodeRejected),
            ("Please confirm the login in the Steam Mobile app on your phone.\nTimed out waiting for confirmation.",
                .approvalTimedOut),
            ("Cached credentials not found.\nFAILED (No cached credentials and @NoPromptForPassword is set)",
                .sessionExpired),
            ("This computer has not been authenticated for your account using Steam Guard.",
                .guardCodeNeeded(.email)),
            ("Account logon denied, need two-factor code", .guardCodeNeeded(.authenticator)),
            ("FAILED (No Connection)", .offline),
            ("Loading Steam API...OK", .unknown),
        ]
        for (output, outcome) in expected {
            XCTAssertEqual(SteamOutputParser.loginOutcome(in: output), outcome, output)
        }
    }

    func testDownloadOutputIsParsed() {
        let output = """
             Update state (0x61) downloading, progress: 12.50 (125 / 1000)
             Update state (0x61) downloading, progress: 42.00 (420 / 1000)
            Success. Downloaded item 123456789 to "/tmp/With Space/123456789" (10 bytes)
            ERROR! Download item 987654321 failed (Access Denied).
            """
        XCTAssertEqual(SteamOutputParser.transferProgress(in: output),
            SteamTransferProgress(fraction: 0.42, completedBytes: 420, totalBytes: 1000))
        XCTAssertEqual(SteamOutputParser.downloadedItems(in: output)["123456789"]?.path,
            "/tmp/With Space/123456789")
        XCTAssertEqual(SteamOutputParser.failedItems(in: output), ["987654321": "Access Denied"])
        XCTAssertNotNil(SteamOutputParser.appFailure(
            in: "ERROR! Failed to install app '431960' (No subscription)"))
    }

    /// Both wordings were captured from SteamCMD for an item that does not exist.
    func testMissingItemsGetTheSameAnswerHoweverSteamSaysIt() throws {
        for output in [
            "Downloading item 1111111111 ...\r\nERROR! Download item 1111111111 failed (File Not Found).Unloading Steam API...OK\r\n",
            "Downloading item 1111111111 ...\r\nERROR! Failed to get install info for item 1111111111.Unloading Steam API...OK\r\n",
        ] {
            let reason = try XCTUnwrap(SteamOutputParser.failedItems(in: output)["1111111111"])
            XCTAssertTrue(SteamOutputParser.itemFailureMessage(reason).contains("isn’t on the Workshop"))
        }
    }

    func testSyncSaysHowManySubscriptionsItChecked() {
        XCTAssertTrue(SteamSyncResult(alreadyInLibrary: 40).message.contains("40"))
        XCTAssertEqual(SteamSyncResult(downloaded: 5, alreadyInLibrary: 35).message, "Added 5 wallpapers.")
    }

    func testWorkshopLinksAreValidated() throws {
        let manager = try makeManager("exit 0")
        XCTAssertEqual(try manager.parseWorkshopURL(" 2360329512 "), "2360329512")
        XCTAssertEqual(
            try manager.parseWorkshopURL("https://steamcommunity.com/sharedfiles/filedetails/?id=2360329512"),
            "2360329512")
        for value in ["", "hello", "https://example.com/?id=2360329512",
            "https://steamcommunity.com/sharedfiles/filedetails/?id=+quit"] {
            XCTAssertThrowsError(try manager.parseWorkshopURL(value), value)
        }
    }

    // MARK: Rosetta

    func testOnlyIntelProgramsNeedRosetta() throws {
        #if arch(arm64)
        /// A bare 64-bit Mach-O header for one processor type.
        func program(_ name: String, cpu: UInt32) throws -> URL {
            let url = folder.appendingPathComponent(name)
            let header: [UInt32] = [0xfeed_facf, cpu, 3, 2, 0, 0, 0, 0]
            try header.withUnsafeBytes { Data($0) }.write(to: url)
            return url
        }
        let intel = try program("steamcmd", cpu: 0x0100_0007)
        let arm = try program("native", cpu: 0x0100_000c)
        let script = folder.appendingPathComponent("wrapper")
        try "#!/bin/bash\n".write(to: script, atomically: true, encoding: .utf8)

        XCTAssertTrue(Rosetta.isMissing(for: intel, isInstalled: false))
        XCTAssertTrue(Rosetta.isMissing(
            for: folder.appendingPathComponent("steamcmd.sh"), isInstalled: false))
        XCTAssertFalse(Rosetta.isMissing(for: intel, isInstalled: true))
        XCTAssertFalse(Rosetta.isMissing(for: arm, isInstalled: false))
        XCTAssertFalse(Rosetta.isMissing(for: script, isInstalled: false))
        #endif
    }

    // MARK: Signing in

    func testPasswordSignInRemembersTheAccount() async throws {
        let manager = try makeManager("""
            [ "$2" = me ] && [ "$3" = right ] && { echo "Waiting for user info...OK"; exit 0; }
            echo "FAILED (Invalid Password)"; exit 5
            """)
        let wrong = await signInOutcome { try await manager.login(username: "me", password: "wrong") }
        XCTAssertEqual(wrong, .invalidPassword)
        XCTAssertFalse(manager.isLoggedIn)
        XCTAssertEqual(manager.username, "", "A failed attempt must not replace the account")

        let right = await signInOutcome { try await manager.login(username: " me ", password: "right") }
        XCTAssertEqual(right, .signedIn)
        XCTAssertTrue(manager.isLoggedIn)
        XCTAssertEqual(manager.username, "me")
        XCTAssertEqual(manager.loginPhase, .idle)
        XCTAssertTrue(SteamCMDManager(defaults: defaults).isLoggedIn, "The session should survive a relaunch")
    }

    /// SteamCMD stops at a prompt no one can answer; the app has to end it and ask for the code.
    func testEmailCodePromptEndsTheAttemptThenAcceptsTheCode() async throws {
        let manager = try makeManager("""
            if [ "$1" = "+set_steam_guard_code" ]; then
              [ "$2" = ABCDE ] && { echo "Waiting for user info...OK"; exit 0; }
              echo "FAILED (Invalid Login Auth Code)"; exit 5
            fi
            echo "This computer has not been authenticated for your account using Steam Guard."
            printf "Steam Guard code:"; sleep 30
            """)
        let start = Date()
        let first = await signInOutcome { try await manager.login(username: "me", password: "p1ssword") }
        XCTAssertEqual(first, .guardCodeNeeded(.email))
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)

        let wrong = await signInOutcome {
            try await manager.login(username: "me", password: "p1ssword", steamGuardCode: "WRONG")
        }
        XCTAssertEqual(wrong, .guardCodeRejected)
        let right = await signInOutcome {
            try await manager.login(username: "me", password: "p1ssword", steamGuardCode: "ABCDE")
        }
        XCTAssertEqual(right, .signedIn)
    }

    func testPhoneApprovalIsReportedWhileWaitingAndCanBeCancelled() async throws {
        let manager = try makeManager("""
            [ -t 1 ] || { echo "no terminal"; exit 1; }
            echo "Please confirm the login in the Steam Mobile app on your phone."
            sleep 30; echo "Waiting for user info...OK"
            """)
        let attempt = Task { try await manager.login(username: "me", password: "p1ssword") }
        for _ in 0..<100 where manager.loginPhase != .awaitingPhoneApproval {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(manager.loginPhase, .awaitingPhoneApproval)

        let start = Date()
        await manager.cancelCurrentOperation()
        do {
            try await attempt.value
            XCTFail("A cancelled sign-in must not succeed")
        } catch SteamProcessRunnerError.cancelled {
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
        XCTAssertEqual(manager.loginPhase, .idle)
        XCTAssertFalse(manager.isLoggedIn)
    }

    func testRestartRequestIsHonored() async throws {
        let manager = try makeManager("""
            marker="$(dirname "$0")/restarted"
            [ -f "$marker" ] || { touch "$marker"; exit 42; }
            echo "Waiting for user info...OK"
            """)
        let outcome = await signInOutcome { try await manager.login(username: "me", password: "p") }
        XCTAssertEqual(outcome, .signedIn)
    }

    func testExpiredSessionDuringDownloadSignsOut() async throws {
        let manager = try makeManager("""
            [ "$1" = "+@NoPromptForPassword" ] && { echo "Waiting for user info...OK"; exit 0; }
            echo "Cached credentials not found."; exit 5
            """)
        try await manager.loginWithCachedCredentials(username: "me")
        XCTAssertTrue(manager.isLoggedIn)
        let outcome = await signInOutcome {
            _ = try await manager.downloadWorkshopItem(workshopID: "123456789")
        }
        XCTAssertEqual(outcome, .sessionExpired)
        XCTAssertFalse(manager.isLoggedIn)
        XCTAssertFalse(manager.isDownloading)
        XCTAssertNil(manager.activity)
    }

    func testDownloadUsesTheFolderSteamReports() async throws {
        let item = folder.appendingPathComponent("saved item")
        let manager = try makeManager("""
            echo "Waiting for user info...OK"
            [ "$3" = "+workshop_download_item" ] || exit 0
            mkdir -p "\(item.path)"
            echo "Success. Downloaded item $5 to \\"\(item.path)\\" (10 bytes) "
            """)
        try await manager.login(username: "me", password: "p")
        let url = try await manager.downloadWorkshopItem(workshopID: "123456789")
        XCTAssertEqual(url.path, item.path)
    }
}
