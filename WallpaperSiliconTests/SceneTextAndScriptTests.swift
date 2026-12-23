import AppKit
import XCTest
@testable import WallpaperSilicon

@MainActor
final class SceneTextAndScriptTests: XCTestCase {
    private func layout(_ text: String, points: Double = 32, width: Double? = nil, rows: Int? = nil) -> SceneTextLayout {
        SceneTextLayout(text, font: .fallback, pointSize: points, maximumWidth: width, maximumRows: rows)
    }

    /// Wallpaper Engine saved an unpadded 615x149 box for "Text Layer" in Arial at 32 points
    /// (scene 3579005074 stores 679x217 with 32 pixels of padding on each side).
    func testTextIsMeasuredInPointsAt300DPI() {
        let box = layout("Text Layer").size
        XCTAssertEqual(box.width, 615, accuracy: 3)
        XCTAssertEqual(box.height, 153, accuracy: 4)
        XCTAssertEqual(layout("Text Layer", points: 16).size.width, box.width / 2, accuracy: 2)
    }

    func testTextWrapsAndLimitsRows() {
        let single = layout("Text Layer"), wrapped = layout("Text Layer", width: 500)
        XCTAssertEqual(wrapped.lines.count, 2)
        XCTAssertEqual(wrapped.size.height, single.size.height * 2, accuracy: 0.01)
        XCTAssertLessThanOrEqual(wrapped.size.width, 500)
        XCTAssertEqual(layout("Text Layer", width: 500, rows: 1).lines.count, 1)
        XCTAssertEqual(layout("a\nb\nc").lines.count, 3)
        XCTAssertTrue(layout("\0").lines.isEmpty, "Scripts return NUL to hide a text.")
    }

    func testRasterizedTextUsesStraightAlphaWithoutDarkEdges() throws {
        let bitmap = try XCTUnwrap(layout("O", points: 8).rasterize(color: SIMD3(1, 0, 0), padding: 4, scale: 1, alignment: nil))
        var covered = 0
        for index in stride(from: 0, to: bitmap.pixels.count, by: 4) {
            XCTAssertGreaterThan(bitmap.pixels[index + 2], 245)
            if bitmap.pixels[index + 3] > 200 { covered += 1 }
        }
        XCTAssertGreaterThan(covered, 20)
    }

    private func start(_ objects: String, properties: [SceneScriptProperty] = []) async throws -> (SceneScriptRuntime, () -> [String]) {
        let program = try XCTUnwrap(SceneScriptProgram(sceneData: Data("{\"objects\":[\(objects)]}".utf8), groupID: { _ in nil }))
        let runtime = SceneScriptRuntime()
        runtime.waitsForScripts = true
        runtime.configure(controls: [SceneScriptControlGroup(id: "project-user-properties", title: "", target: "", kind: "Project", properties: properties)])
        let log = Log()
        runtime.scriptMessageHandler = { log.lines.append($0) }
        let started = await runtime.startScripts(program)
        XCTAssertTrue(started)
        return (runtime, { log.lines })
    }
    private final class Log { var lines: [String] = [] }

    private func object(_ id: Int, _ name: String, _ fields: [String: Any]) throws -> String {
        var fields = fields
        fields["id"] = id; fields["name"] = name
        return String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
    }

    func testClockScriptFollowsTheWallClockAndItsUserProperty() async throws {
        let script = """
        'use strict';
        export var scriptProperties = createScriptProperties()
            .addCheckbox({name: 'use24hFormat', label: '', value: true}).addText({name: 'delimiter', label: '', value: ':'}).finish();
        export function update(value) {
            let time = new Date(); var hours = time.getHours();
            if (!scriptProperties.use24hFormat) { hours %= 12; if (hours == 0) hours = 12; }
            return ("00" + hours).slice(-2) + scriptProperties.delimiter + ("00" + time.getMinutes()).slice(-2);
        }
        """
        let clock = try object(7, "Anything", ["text": ["value": "12:34", "script": script,
            "scriptproperties": ["use24hFormat": ["user": "h24", "value": true], "delimiter": "."]]])
        let (runtime, log) = try await start(clock,
            properties: [SceneScriptProperty(name: "h24", label: "", kind: .checkbox, defaultValue: .bool(true))])
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: 15, minute: 4)))
        runtime.wallClockProvider = { date }
        runtime.beginFrame(at: 1)
        XCTAssertEqual(runtime.layerValue(7, "text"), .text("15.04"))
        runtime.values["project-user-properties"]?["h24"] = .bool(false)
        runtime.beginFrame(at: 2)
        XCTAssertEqual(runtime.layerValue(7, "text"), .text("03.04"))
        runtime.wallClockProvider = { date.addingTimeInterval(60) }
        runtime.beginFrame(at: 3)
        XCTAssertEqual(runtime.layerValue(7, "text"), .text("03.05"))
        XCTAssertEqual(log(), [])
    }

    func testScriptsShareStateMoveOtherLayersAndReceiveClicks() async throws {
        let source = try object(1, "Source", ["origin": "10 20 0", "angles": ["value": "0 0 0",
            "script": "export function update(v) { v.z = 90; shared.offset = 5; return v; }"]])
        let mover = try object(2, "Mover", ["visible": ["value": true, "script": """
            import * as WEMath from 'WEMath';
            export function update(v) {
                const other = thisScene.getLayer('Source');
                other.origin = other.origin.add(new Vec3(shared.offset, 0, 0));
                return WEMath.mix(0, 2, 0.5) === 1;
            }
            export function cursorClick(event) { thisLayer.alpha = 0.25; }
            """]])
        let (runtime, log) = try await start(source + "," + mover)
        XCTAssertEqual(try XCTUnwrap(runtime.layerValue(1, "angles")?.vectorValue)[2], .pi / 2, accuracy: 0.0001)
        XCTAssertEqual(runtime.layerValue(1, "origin"), .vector([15, 20, 0]))
        runtime.beginFrame(at: 1)
        XCTAssertEqual(runtime.layerValue(1, "origin"), .vector([20, 20, 0]))
        XCTAssertTrue(runtime.handlesCursor(objectID: 2))
        XCTAssertFalse(runtime.handlesCursor(objectID: 1))
        runtime.postCursorEvent("cursorClick", objectID: 2)
        runtime.beginFrame(at: 2)
        XCTAssertEqual(runtime.layerValue(2, "alpha"), .number(0.25))
        XCTAssertEqual(log(), [])
    }

    func testAFailingOrEndlessScriptDoesNotStopTheOthers() async throws {
        let bad = try object(1, "Bad", ["text": ["value": "", "script": "export function update() { return missing.value; }"]])
        let endless = try object(2, "Endless", ["text": ["value": "", "script": "export function update() { while (true) {} }"]])
        let good = try object(3, "Good", ["text": ["value": "", "script": "export function update() { return 'fine'; }"]])
        let (runtime, log) = try await start([bad, endless, good].joined(separator: ","))
        runtime.beginFrame(at: 1)
        XCTAssertEqual(runtime.layerValue(3, "text"), .text("fine"))
        XCTAssertTrue(log().contains { $0.contains("Bad") })
        XCTAssertTrue(log().contains { $0.contains("Endless") && $0.contains("too long") })
    }

    func testSongTitleComesFromMediaEvents() async throws {
        let title = try object(4, "Song", ["text": ["value": "Placeholder",
            "script": "var t = ''; export function update() { return t; } export function mediaPropertiesChanged(e) { t = e.title + ' - ' + e.artist; }"]])
        let (runtime, _) = try await start(title)
        runtime.beginFrame(at: 1)
        XCTAssertEqual(runtime.layerValue(4, "text"), .text(""))
        SceneMediaMonitor.shared.receive(["Song", "Artist", "Album", "", "", "Playing"])
        runtime.beginFrame(at: 2)
        XCTAssertEqual(runtime.layerValue(4, "text"), .text("Song - Artist"))
        SceneMediaMonitor.shared.receive(["", "", "", "", "", "Stopped"])
    }
}
