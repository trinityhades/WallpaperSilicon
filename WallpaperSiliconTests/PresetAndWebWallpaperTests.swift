import Foundation
import WebKit
import XCTest
@testable import WallpaperSilicon

@MainActor
final class PresetAndWebWallpaperTests: XCTestCase {
    private var workshop: URL!

    override func setUp() async throws {
        workshop = FileManager.default.temporaryDirectory.appendingPathComponent("Presets-\(UUID().uuidString)")
        try write("100", """
            {"title":"Preset","dependency":"200","preset":{"speed":7,"gone":1,"empty":null},"contentrating":"Mature"}
            """)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: workshop)
    }

    private func write(_ id: String, _ json: String) throws {
        let folder = workshop.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: folder.appendingPathComponent("project.json"))
    }

    private func writeBase() throws {
        try write("200", """
            {"title":"Base","type":"Web","file":"index.html","general":{"properties":{
              "speed":{"type":"slider","value":2,"min":0,"max":9},"empty":{"type":"bool","value":true},
              "tint":{"type":"color","value":"1 0 0"}}}}
            """)
        try Data("<html></html>".utf8).write(to: workshop.appendingPathComponent("200/index.html"))
    }

    private func preset() throws -> WallpaperProject {
        try WallpaperProjectLoader.loadProject(at: workshop.appendingPathComponent("100"))
    }

    func testPresetNeedsItsBaseThenPlaysItWithItsOwnSettings() throws {
        XCTAssertEqual(try preset().missingPresetBaseID, "200")
        XCTAssertNil(try preset().presetBase)
        try writeBase()
        XCTAssertNil(try preset().missingPresetBaseID)
        let base = try XCTUnwrap(preset().presetBase)
        XCTAssertEqual(base.kind, .web)
        XCTAssertEqual(base.title, "Preset")
        let definitions = base.userPropertyDefinitions
        XCTAssertEqual(definitions["speed"]?["value"] as? Int, 7)
        XCTAssertEqual(definitions["empty"]?["value"] as? Bool, true)
        XCTAssertEqual(definitions["tint"]?["value"] as? String, "1 0 0")
        XCTAssertNil(definitions["gone"])
        let plain = try WallpaperProjectLoader.loadProject(at: workshop.appendingPathComponent("200"))
        XCTAssertEqual(plain.userPropertyDefinitions["speed"]?["value"] as? Int, 2)
        XCTAssertNotEqual(plain.settingsKey, base.settingsKey)
    }

    func testDependencyMustBeAWorkshopID() throws {
        try write("100", #"{"title":"Preset","dependency":"../200","preset":{}}"#)
        XCTAssertNil(try preset().presetBaseID)
        try write("100", #"{"title":"Preset","dependency":200,"preset":{}}"#)
        XCTAssertEqual(try preset().presetBaseID, "200")
    }

    func testShaderRewritesNarrowConstructorsAndKeepLoops() throws {
        let output = try WallpaperShaderPreprocessor().preprocess(WallpaperShaderCompileRequest(
            stage: .fragment, source: """
                void main() {
                vec3 color = vec4(0.1, 0.2, 0.3, 1.0);
                for (int i = 0; i < int(float(NCOLORS) * 0.25); ++i) color.r += 0.1;
                color *= (color.r > 0.5) * 2.0;
                gl_FragColor = vec4(color, 1.0);
                }
                """, sourcePath: "test.frag", entryPoint: "main", comboValues: ["NCOLORS": 8], includeSources: [:]))
        XCTAssertTrue(output.contains("vec3 color = vec4(0.1, 0.2, 0.3, 1.0).rgb;"), output)
        XCTAssertTrue(output.contains("for (int i = 0;"), output)
        XCTAssertTrue(output.contains("float(color.r > 0.5) * 2.0"), output)
    }

    func testShaderSpreadsNumbersOverColorsAndNarrowsBlends() throws {
        let output = try WallpaperShaderPreprocessor().preprocess(WallpaperShaderCompileRequest(
            stage: .fragment, source: """
                float level(vec3 color) { return color.r; }
                void main() {
                vec2 radial = 0.0, center = vec2(1.0, 0.0) * 2.0;
                vec4 albedo = vec4(0.1, 0.2, 0.3, 1.0);
                vec3 shifted = albedo.rgb;
                albedo.rgb = level(albedo.rgb);
                albedo.rgb = level(albedo.rgb) * shifted;
                albedo.rgb = mix(albedo, shifted, 0.5);
                gl_FragColor = vec4(max(0, albedo.rgb), albedo.a);
                }
                """, sourcePath: "test.frag", entryPoint: "main", comboValues: [:], includeSources: [:]))
        XCTAssertTrue(output.contains("vec2 radial = vec2(0.0), center = vec2(1.0, 0.0) * 2.0;"), output)
        XCTAssertTrue(output.contains("albedo.rgb = vec3(level(albedo.rgb));"), output)
        XCTAssertTrue(output.contains("albedo.rgb = level(albedo.rgb) * shifted;"), output)
        XCTAssertTrue(output.contains("mix(albedo.rgb, shifted, 0.5)"), output)
        XCTAssertTrue(output.contains("max(vec3(0), albedo.rgb)"), output)
    }

    func testAgeRatingFilterShowsEveryChosenRating() {
        var filter = AgeRatingFilter()
        let all: [WallpaperAgeRating?] = [.everyone, .questionable, .mature, nil]
        XCTAssertEqual(all.filter(filter.matches), all)
        XCTAssertEqual(all.filter(AgeRatingFilter.standard.matches), [.everyone])
        filter.chosen = [.mature]
        XCTAssertEqual(all.filter(filter.matches), [.mature])
        filter.chosen = [.mature, .everyone]
        XCTAssertEqual(all.filter(filter.matches), [.everyone, .mature])
        XCTAssertEqual(filter.names, ["Everyone", "Mature"])
        filter.chosen = [nil]
        XCTAssertEqual(all.filter(filter.matches), [nil])
    }

    func testAgeRatingsIgnoreCaseAndUnknownValues() {
        XCTAssertEqual(WallpaperAgeRating(projectValue: "mature "), .mature)
        XCTAssertEqual(WallpaperAgeRating(projectValue: "Everyone"), .everyone)
        XCTAssertNil(WallpaperAgeRating(projectValue: "Other"))
        XCTAssertNil(WallpaperAgeRating(projectValue: nil))
    }

    func testWebPageReceivesSettingsAndSound() async throws {
        try writeBase()
        let project = try XCTUnwrap(preset().presetBase)
        let configuration = WKWebViewConfiguration()
        let heard = expectation(description: "The page asked for sound")
        configuration.userContentController.addUserScript(WKUserScript(
            source: WebWallpaperBridge.script(for: project), injectionTime: .atDocumentStart, forMainFrameOnly: true))
        configuration.userContentController.add(Handler { heard.fulfill() }, name: WebWallpaperBridge.audioMessage)
        let webView = WKWebView(frame: .init(x: 0, y: 0, width: 100, height: 100), configuration: configuration)
        webView.loadHTMLString("""
            <script>
            window.wallpaperPropertyListener = { applyUserProperties(p) { window.speed = p.speed.value; } };
            window.wallpaperRegisterAudioListener(a => { window.sound = [a.length, a[0], a[64]]; });
            </script>
            """, baseURL: nil)
        await fulfillment(of: [heard], timeout: 20)
        for _ in 0..<100 {
            if try await webView.evaluateJavaScript("window.speed || 0") as? Int == 7 { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let speed = try await webView.evaluateJavaScript("window.speed || 0") as? Int
        XCTAssertEqual(speed, 7)
        let spectrum = SceneAudioSpectrum(left: [Double](repeating: 0.5, count: 64), right: [Double](repeating: 0.25, count: 64))
        _ = try await webView.evaluateJavaScript(WebWallpaperBridge.audioCall(spectrum) + "0")
        let sound = try await webView.evaluateJavaScript("window.sound") as? [Double]
        XCTAssertEqual(sound, [128, 0.5, 0.25])
    }

    private final class Handler: NSObject, WKScriptMessageHandler {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) { action() }
    }

    /// Listing the home folder's children made macOS ask about Desktop, Downloads and more.
    func testSharedAssetsAreFoundWithoutLookingIntoOtherFolders() {
        let home = URL(fileURLWithPath: "/Users/someone")
        let steam = home.appendingPathComponent("Library/Application Support/Steam/steamapps")
        let roots = DefaultWallpaperAssetSettings.sharedRoots(above: steam.appendingPathComponent("workshop/content/431960/1"))
            .map(\.path)
        XCTAssertTrue(roots.contains(steam.appendingPathComponent("common/wallpaper_engine/assets").path))
        for name in ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures"] {
            XCTAssertFalse(roots.contains { $0.hasPrefix(home.appendingPathComponent(name).path) }, name)
        }
    }
}
