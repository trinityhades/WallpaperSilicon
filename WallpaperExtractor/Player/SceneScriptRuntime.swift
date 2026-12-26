import AVFoundation
import Combine
import Foundation
import Darwin
import SwiftUI

enum SceneDiagnosticSeverity: String, CaseIterable {
    case info
    case warning
    case error

    var title: String {
        switch self {
        case .info:
            return "Info"
        case .warning:
            return "Warnings"
        case .error:
            return "Errors"
        }
    }

    var systemImage: String {
        switch self {
        case .info:
            return "info.circle"
        case .warning:
            return "exclamationmark.triangle"
        case .error:
            return "xmark.octagon"
        }
    }
}

struct ScenePlayerDiagnostic: Identifiable, Equatable {
    let id = UUID()
    let severity: SceneDiagnosticSeverity
    let stage: String
    let message: String
}

final class ScenePlayerDiagnostics: ObservableObject {
    @Published private(set) var entries: [ScenePlayerDiagnostic] = []

    func reset() {
        entries.removeAll()
    }

    func info(_ stage: String, _ message: String) {
        add(.info, stage: stage, message: message)
    }

    func warning(_ stage: String, _ message: String) {
        add(.warning, stage: stage, message: message)
    }

    func error(_ stage: String, _ message: String) {
        add(.error, stage: stage, message: message)
    }

    func add(_ severity: SceneDiagnosticSeverity, stage: String, message: String) {
        let diagnostic = ScenePlayerDiagnostic(severity: severity, stage: stage, message: message)
        entries.append(diagnostic)
        print("[ScenePlayer][\(severity.rawValue.uppercased())][\(stage)] \(message)")
    }

    func count(for severity: SceneDiagnosticSeverity) -> Int {
        entries.filter { $0.severity == severity }.count
    }

    var failureReport: String {
        let failures = entries.filter { $0.severity == .warning || $0.severity == .error }
        guard !failures.isEmpty else {
            return "Scene player diagnostics: no warnings or errors."
        }

        return failures.map { diagnostic in
            "[\(diagnostic.severity.rawValue.uppercased())] \(diagnostic.stage): \(diagnostic.message)"
        }
        .joined(separator: "\n")
    }
}

struct SceneEffectTimingEntry: Identifiable {
    let id: String
    let averageMilliseconds: Double
    let share: Double
    let samples: Int
}

final class SceneEffectTimingProfiler: ObservableObject {
    @Published private(set) var topEntries: [SceneEffectTimingEntry] = []

    private struct SampleStats {
        var emaNanoseconds: Double
        var samples: Int
    }

    private let lock = NSLock()
    private var statsByID: [String: SampleStats] = [:]
    private var lastPublishNanoseconds: UInt64 = 0
    private var isPublishing = false

    private let smoothingFactor = 0.18
    private let publishIntervalNanoseconds: UInt64 = 250_000_000

    func record(kind: SceneEffectKind, elapsedNanoseconds: UInt64) {
        record(id: kind.timingLabel, elapsedNanoseconds: elapsedNanoseconds)
    }

    func record(id: String, elapsedNanoseconds: UInt64) {
        guard elapsedNanoseconds > 0, !id.isEmpty else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        var snapshotToPublish: [SceneEffectTimingEntry]? = nil

        lock.lock()
        if let existing = statsByID[id] {
            let elapsed = Double(elapsedNanoseconds)
            let smoothed =
                (existing.emaNanoseconds * (1 - smoothingFactor))
                + (elapsed * smoothingFactor)
            statsByID[id] = SampleStats(
                emaNanoseconds: smoothed,
                samples: min(existing.samples + 1, 100_000))
        } else {
            statsByID[id] = SampleStats(emaNanoseconds: Double(elapsedNanoseconds), samples: 1)
        }

        let shouldPublish =
            !isPublishing
            && (now &- lastPublishNanoseconds >= publishIntervalNanoseconds)
        if shouldPublish {
            isPublishing = true
            lastPublishNanoseconds = now
            snapshotToPublish = snapshotLocked()
        }
        lock.unlock()

        guard let snapshotToPublish else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.topEntries = snapshotToPublish
            self.lock.lock()
            self.isPublishing = false
            self.lock.unlock()
        }
    }

    func reset() {
        lock.lock()
        statsByID.removeAll()
        lastPublishNanoseconds = 0
        isPublishing = false
        lock.unlock()
        topEntries = []
    }

    private func snapshotLocked() -> [SceneEffectTimingEntry] {
        let total = statsByID.values.reduce(0.0) { $0 + $1.emaNanoseconds }
        guard total > 0 else { return [] }

        return
            statsByID
            .map { id, stats in
                SceneEffectTimingEntry(
                    id: id,
                    averageMilliseconds: stats.emaNanoseconds / 1_000_000,
                    share: stats.emaNanoseconds / total,
                    samples: stats.samples)
            }
            .sorted { $0.averageMilliseconds > $1.averageMilliseconds }
            .prefix(8)
            .map { $0 }
    }
}

struct SceneFrameTimingEntry: Identifiable {
    let id: String
    let averageMilliseconds: Double
    let share: Double
    let samples: Int
}

final class SceneFrameTimingProfiler: ObservableObject {
    @Published private(set) var frameAverageMilliseconds: Double = 0
    @Published private(set) var cadenceFrameMilliseconds: Double = 0
    @Published private(set) var cadenceFPS: Double = 0
    @Published private(set) var stageEntries: [SceneFrameTimingEntry] = []

    private struct SampleStats {
        var emaNanoseconds: Double
        var samples: Int
    }

    private struct Snapshot {
        let frameAverageMilliseconds: Double
        let cadenceFrameMilliseconds: Double
        let stageEntries: [SceneFrameTimingEntry]
    }

    private let lock = NSLock()
    private var stageStats: [String: SampleStats] = [:]
    private var frameStats = SampleStats(emaNanoseconds: 0, samples: 0)
    private var cadenceStats = SampleStats(emaNanoseconds: 0, samples: 0)
    private var lastTickSeconds: TimeInterval?
    private var lastPublishNanoseconds: UInt64 = 0
    private var isPublishing = false

    private let smoothingFactor = 0.2
    private let publishIntervalNanoseconds: UInt64 = 250_000_000

    func recordFrame(elapsedNanoseconds: UInt64) {
        recordSample(id: "frame", elapsedNanoseconds: elapsedNanoseconds, isFrameSample: true)
    }

    func recordTick(timestampSeconds: TimeInterval) {
        let now = DispatchTime.now().uptimeNanoseconds
        var snapshot: Snapshot? = nil

        lock.lock()
        defer { lock.unlock() }

        if let lastTickSeconds {
            let delta = timestampSeconds - lastTickSeconds
            if delta > 0, delta < 1 {
                let elapsedNanoseconds = UInt64(delta * 1_000_000_000)
                cadenceStats = updatedStats(cadenceStats, elapsedNanoseconds: elapsedNanoseconds)
            }
        }
        self.lastTickSeconds = timestampSeconds

        let shouldPublish =
            !isPublishing
            && (now &- lastPublishNanoseconds >= publishIntervalNanoseconds)
        if shouldPublish {
            isPublishing = true
            lastPublishNanoseconds = now
            snapshot = snapshotLocked()
        }

        guard let snapshot else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.frameAverageMilliseconds = snapshot.frameAverageMilliseconds
            self.cadenceFrameMilliseconds = snapshot.cadenceFrameMilliseconds
            self.cadenceFPS =
                snapshot.cadenceFrameMilliseconds > 0
                ? 1_000 / snapshot.cadenceFrameMilliseconds
                : 0
            self.stageEntries = snapshot.stageEntries
            self.lock.lock()
            self.isPublishing = false
            self.lock.unlock()
        }
    }

    func record(stage: String, elapsedNanoseconds: UInt64) {
        guard !stage.isEmpty else { return }
        recordSample(id: stage, elapsedNanoseconds: elapsedNanoseconds, isFrameSample: false)
    }

    func reset() {
        lock.lock()
        stageStats.removeAll()
        frameStats = SampleStats(emaNanoseconds: 0, samples: 0)
        cadenceStats = SampleStats(emaNanoseconds: 0, samples: 0)
        lastTickSeconds = nil
        lastPublishNanoseconds = 0
        isPublishing = false
        lock.unlock()
        frameAverageMilliseconds = 0
        cadenceFrameMilliseconds = 0
        cadenceFPS = 0
        stageEntries = []
    }

    private func recordSample(id: String, elapsedNanoseconds: UInt64, isFrameSample: Bool) {
        guard elapsedNanoseconds > 0 else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        var snapshot: Snapshot? = nil

        lock.lock()
        if isFrameSample {
            frameStats = updatedStats(frameStats, elapsedNanoseconds: elapsedNanoseconds)
        } else {
            let existing = stageStats[id] ?? SampleStats(emaNanoseconds: 0, samples: 0)
            stageStats[id] = updatedStats(existing, elapsedNanoseconds: elapsedNanoseconds)
        }

        let shouldPublish =
            !isPublishing
            && (now &- lastPublishNanoseconds >= publishIntervalNanoseconds)
        if shouldPublish {
            isPublishing = true
            lastPublishNanoseconds = now
            snapshot = snapshotLocked()
        }
        lock.unlock()

        guard let snapshot else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.frameAverageMilliseconds = snapshot.frameAverageMilliseconds
            self.cadenceFrameMilliseconds = snapshot.cadenceFrameMilliseconds
            self.cadenceFPS =
                snapshot.cadenceFrameMilliseconds > 0
                ? 1_000 / snapshot.cadenceFrameMilliseconds
                : 0
            self.stageEntries = snapshot.stageEntries
            self.lock.lock()
            self.isPublishing = false
            self.lock.unlock()
        }
    }

    private func updatedStats(_ stats: SampleStats, elapsedNanoseconds: UInt64) -> SampleStats {
        let elapsed = Double(elapsedNanoseconds)
        if stats.samples == 0 {
            return SampleStats(emaNanoseconds: elapsed, samples: 1)
        }
        let smoothed =
            (stats.emaNanoseconds * (1 - smoothingFactor))
            + (elapsed * smoothingFactor)
        return SampleStats(
            emaNanoseconds: smoothed,
            samples: min(stats.samples + 1, 100_000))
    }

    private func snapshotLocked() -> Snapshot {
        let totalStageNanoseconds = stageStats.values.reduce(0.0) { $0 + $1.emaNanoseconds }
        let entries: [SceneFrameTimingEntry] =
            stageStats
            .map { stage, stats in
                SceneFrameTimingEntry(
                    id: stage,
                    averageMilliseconds: stats.emaNanoseconds / 1_000_000,
                    share: totalStageNanoseconds > 0
                        ? stats.emaNanoseconds / totalStageNanoseconds : 0,
                    samples: stats.samples)
            }
            .sorted { $0.averageMilliseconds > $1.averageMilliseconds }
            .prefix(8)
            .map { $0 }

        return Snapshot(
            frameAverageMilliseconds: frameStats.emaNanoseconds / 1_000_000,
            cadenceFrameMilliseconds: cadenceStats.emaNanoseconds / 1_000_000,
            stageEntries: entries)
    }
}

extension SceneEffectKind {
    var timingLabel: String {
        switch self {
        case .shake:
            return "shake"
        case .pulse:
            return "pulse"
        case .scroll:
            return "scroll"
        case .water:
            return "water"
        case .waterFlow:
            return "waterFlow"
        case .foliage:
            return "foliage"
        case .blur:
            return "blur"
        case .tint:
            return "tint"
        case .vhs:
            return "vhs"
        case .filmGrain:
            return "filmGrain"
        case .shine:
            return "shine"
        case .godRays:
            return "godRays"
        case .lightShafts:
            return "lightShafts"
        case .iris:
            return "iris"
        case .refraction:
            return "refraction"
        case .blend:
            return "blend"
        case .nitro:
            return "nitro"
        case .spin:
            return "spin"
        case .chromatic:
            return "chromatic"
        case .contrast:
            return "contrast"
        case .xray:
            return "xray"
        case .generic:
            return "generic"
        case .skew:
            return "skew"
        case .caustics:
            return "caustic"
        case .shimmer:
            return "shimmer"
        case .audioBar:
            return "audioBar"
        case .fluidSimulation:
            return "fluidSimulation"
        }
    }
}

enum SceneScriptPropertyKind: Equatable {
    case slider(min: Double, max: Double, integer: Bool)
    case checkbox
    case choice(options: [String: String])
    case color
    case file
    case text
}

enum SceneScriptPropertyValue: Equatable, Codable {
    case number(Double)
    case bool(Bool)
    case text(String)

    var numberValue: Double? {
        switch self {
        case .number(let value):
            return value
        case .bool(let value):
            return value ? 1 : 0
        case .text(let value):
            return Double(value)
        }
    }

    var boolValue: Bool? {
        switch self {
        case .number(let value):
            return value != 0
        case .bool(let value):
            return value
        case .text(let value):
            switch value.lowercased() {
            case "true", "yes", "1":
                return true
            case "false", "no", "0":
                return false
            default:
                return nil
            }
        }
    }

    var textValue: String {
        switch self {
        case .number(let value):
            return value.rounded() == value ? String(Int(value)) : String(value)
        case .bool(let value):
            return value ? "true" : "false"
        case .text(let value):
            return value
        }
    }

    var fingerprint: String {
        switch self {
        case .number(let value):
            return String(format: "n%.4f", value)
        case .bool(let value):
            return value ? "b1" : "b0"
        case .text(let value):
            return "t\(value)"
        }
    }
}

struct SceneScriptProperty: Identifiable, Equatable {
    let name: String
    let label: String
    let kind: SceneScriptPropertyKind
    let defaultValue: SceneScriptPropertyValue

    var condition: String? = nil
    var id: String { name }

    func isVisible(runtime: SceneScriptRuntime) -> Bool {
        guard let condition else { return true }
        let pattern = #"^\s*(\w+)\.value\s*(!=|==)\s*([\w.-]+)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(in: condition, range: NSRange(condition.startIndex..., in: condition)) else { return true }
        let source = condition as NSString
        guard let value = runtime.propertyValue(named: source.substring(with: match.range(at:1))) else { return true }
        let expected = source.substring(with: match.range(at:3))
        let equal = value.numberValue.flatMap { actual in Double(expected).map { actual == $0 } }
            ?? (value.textValue == expected)
        return source.substring(with: match.range(at:2)) == "!=" ? !equal : equal
    }
}

struct SceneScriptControlGroup: Identifiable, Equatable {
    let id: String
    let title: String
    let target: String
    let kind: String
    let properties: [SceneScriptProperty]

    var displayTitle: String {
        target.isEmpty ? title : "\(title) - \(target)"
    }
}

final class SceneScriptRuntime: ObservableObject {
    @Published private(set) var controls: [SceneScriptControlGroup] = []
    @Published var values: [String: [String: SceneScriptPropertyValue]] = [:] {
        didSet {
            propertiesChanged = true
            if !isLoadingValues { saveValues() }
        }
    }
    /// The wallpaper the values belong to. Many wallpapers reuse the same property names
    /// (`newproperty`, `parallax`), so values must never carry over from one to another.
    private var projectKey: String?
    private var isLoadingValues = false
    /// Where changed values are kept between launches; nil keeps them in memory only.
    var valueStore: UserDefaults? = NSClassFromString("XCTestCase") == nil ? .standard : nil
    private static let valuesDidChange = Notification.Name("SceneScriptRuntime.valuesDidChange")
    private var valuesObserver: AnyCancellable?

    init() {
        // The preview and the desktop show the same wallpaper with separate runtimes.
        valuesObserver = NotificationCenter.default.publisher(for: Self.valuesDidChange).sink { [weak self] note in
            guard let self, note.object as AnyObject? !== self,
                let key = note.userInfo?["key"] as? String, key == self.projectKey else { return }
            self.loadValues(for: self.controls, keepingCurrent: false)
        }
    }

    private var storeKey: String? { projectKey.map { "sceneProperties." + $0 } }

    private func saveValues() {
        guard let valueStore, let storeKey else { return }
        // Only what differs from the author's defaults, so an updated wallpaper brings its new ones.
        var changed = savedValues()
        for control in controls {
            let current = values[control.id] ?? [:]
            changed[control.id] = Dictionary(uniqueKeysWithValues: control.properties.compactMap { property in
                current[property.name].flatMap { $0 == property.defaultValue ? nil : (property.name, $0) }
            })
        }
        changed = changed.filter { !$0.value.isEmpty }
        guard changed != savedValues() else { return }
        valueStore.set(changed.isEmpty ? nil : try? JSONEncoder().encode(changed), forKey: storeKey)
        NotificationCenter.default.post(name: Self.valuesDidChange, object: self, userInfo: ["key": projectKey ?? ""])
    }

    private func savedValues() -> [String: [String: SceneScriptPropertyValue]] {
        guard let storeKey, let data = valueStore?.data(forKey: storeKey) else { return [:] }
        return (try? JSONDecoder().decode([String: [String: SceneScriptPropertyValue]].self, from: data)) ?? [:]
    }

    private func loadValues(for controls: [SceneScriptControlGroup], keepingCurrent: Bool) {
        let saved = savedValues()
        var next: [String: [String: SceneScriptPropertyValue]] = [:]
        for control in controls {
            let current = keepingCurrent ? values[control.id] ?? [:] : [:]
            for property in control.properties {
                next[control.id, default: [:]][property.name] = current[property.name]
                    ?? saved[control.id]?[property.name] ?? property.defaultValue
            }
        }
        isLoadingValues = true
        values = next
        isLoadingValues = false
    }
    @Published var enabled = true
    /// Bands estimated from the wallpaper's own sound tracks.
    @Published private(set) var audioBands = Array(repeating: 0.0, count: 16)
    /// The live system spectrum, or nil while it is not available. It changes
    /// every frame, so it deliberately does not publish to SwiftUI.
    private(set) var audioSpectrum: SceneAudioSpectrum?
    private var scriptAudioBands: [String: (resolution: Int, band: Int)] = [:]

    var currentAudioBands: [Double] { audioSpectrum?.bands(16, .average) ?? audioBands }

    func setAudioSpectrum(_ spectrum: SceneAudioSpectrum?) { audioSpectrum = spectrum }

    /// Properties currently set by scripts, by object ID and property name.
    private var layerOutputs: [Int: [String: SceneScriptOutput]] = [:]
    private var userSettingsAtScriptChoice: [Int: Bool] = [:]
    private var scriptOutputs: [String: SceneScriptOutput] = [:]
    private var engine: SceneScriptEngine?
    private var animatedSources: [String: SceneJSONValue] = [:]
    private var pendingEvents: [[String: Any]] = []
    private var propertiesChanged = false
    private var lastCursor = CGPoint.zero
    private(set) var nativeFrameSerial: UInt64 = 0
    var wallClockProvider: () -> Date = { Date() }
    var cursorScenePosition = CGPoint.zero
    /// Offscreen renders wait for the scripts, so each frame shows its own results.
    var waitsForScripts = false
    var scriptMessageHandler: ((String) -> Void)?

    var runsScripts: Bool { engine != nil }

    /// Starts the scene's scripts; false when they could not be started.
    func startScripts(_ program: SceneScriptProgram?) async -> Bool {
        engine = nil
        layerOutputs.removeAll(); userSettingsAtScriptChoice.removeAll(); scriptOutputs.removeAll(); pendingEvents.removeAll(); audioSpectrum = nil
        guard let program, program.hasScripts else { return true }
        animatedSources = program.animatedBindings.compactMapValues { try? JSONDecoder().decode(SceneJSONValue.self, from: $0) }
        let next = SceneScriptEngine(program: program)
        propertiesChanged = false
        guard await next.start(properties: scriptProperties(), date: wallClockProvider()) else { return false }
        engine = next
        adoptScriptOutputs()
        for event in SceneMediaMonitor.shared.currentEvents { pendingEvents.append(event) }
        SceneMediaMonitor.shared.add(self, usesCovers: program.usesCovers)
        return true
    }

    func scriptOutput(_ key: String) -> SceneScriptOutput? { enabled ? scriptOutputs[key] : nil }

    func layerValue(_ objectID: Int?, _ property: String) -> SceneScriptOutput? {
        guard enabled, let objectID, let values = layerOutputs[objectID] else { return nil }
        return values[property]
    }

    /// What a script decided about an object's visibility. The last writer wins: once the user
    /// changes the setting bound to the object, that holds until the script decides anew.
    func scriptVisibility(_ objectID: Int?, userSetting: Bool?) -> Bool? {
        guard let objectID, let value = layerValue(objectID, "visible")?.boolValue else { return nil }
        guard let userSetting else { return value }
        guard let known = userSettingsAtScriptChoice[objectID] else {
            userSettingsAtScriptChoice[objectID] = userSetting
            return value
        }
        return known == userSetting ? value : nil
    }

    func handlesCursor(objectID: Int?) -> Bool {
        guard enabled, let engine, let objectID else { return false }
        return engine.handlers.contains { $0.key != "cursorMove" && $0.value.contains(objectID) }
    }

    func postCursorEvent(_ type: String, objectID: Int) {
        guard engine != nil, enabled else { return }
        pendingEvents.append(["type": type, "layer": objectID])
    }

    func postMediaEvent(_ event: [String: Any]) {
        guard engine != nil else { return }
        pendingEvents.append(event)
    }

    /// Picks up finished script results and hands the scripts this frame's input.
    func beginFrame(at time: Double, screen: CGSize? = nil, cursorIsDown: Bool = false) {
        nativeFrameSerial &+= 1
        guard let engine, enabled else { return }
        adoptScriptOutputs()
        var fields: [String: Any] = ["cursor": [cursorScenePosition.x, cursorScenePosition.y,
            cursorScenePosition.x, cursorScenePosition.y, cursorIsDown]]
        if let screen { fields["screen"] = [screen.width, screen.height] }
        var events = pendingEvents
        if cursorScenePosition != lastCursor { events.append(["type": "cursorMove"]) }
        fields["events"] = events
        if propertiesChanged { fields["properties"] = scriptProperties() }
        if !engine.audioResolutions.isEmpty {
            fields["audio"] = Dictionary(uniqueKeysWithValues: engine.audioResolutions.map { resolution in
                (String(resolution), ["left": bands(resolution, .left), "right": bands(resolution, .right),
                    "average": bands(resolution, .average)])
            })
        }
        if !animatedSources.isEmpty {
            fields["animated"] = Dictionary(uniqueKeysWithValues: animatedSources.compactMap { key, source in
                source.sampledVector(at: scriptOutputs["@animation/" + key]?.doubleValue ?? time)
                    .map { (key, $0.count == 1 ? $0[0] as Any : $0 as Any) }
            })
        }
        // A frame the scripts were too busy for keeps its events for the next one.
        if engine.submit(.init(time: time, date: wallClockProvider(), fields: fields), waiting: waitsForScripts) {
            pendingEvents.removeAll(); propertiesChanged = false; lastCursor = cursorScenePosition
        }
        if waitsForScripts { adoptScriptOutputs() }
    }

    private func adoptScriptOutputs() {
        guard let (values, messages) = engine?.takeOutputs() else { return }
        for (key, value) in values {
            scriptOutputs[key] = value
            let parts = key.split(separator: "/")
            if parts.count == 2, let id = Int(parts[0]) {
                layerOutputs[id, default: [:]][String(parts[1])] = value
                if parts[1] == "visible" { userSettingsAtScriptChoice[id] = nil }
            }
        }
        messages.forEach { scriptMessageHandler?($0) }
    }

    private func bands(_ resolution: Int, _ channel: SceneAudioSpectrum.Channel) -> [Double] {
        if let audioSpectrum { return audioSpectrum.bands(resolution, channel) }
        return (0..<resolution).map { audioBands[$0 * audioBands.count / resolution] }
    }

    /// User properties and Scene Tools overrides in the form the script engine reads.
    private func scriptProperties() -> [String: Any] {
        func plain(_ value: SceneScriptPropertyValue) -> Any {
            switch value { case .number(let n): return n; case .bool(let b): return b; case .text(let t): return t }
        }
        var user: [String: Any] = [:], groups: [String: Any] = [:]
        for control in controls {
            let current = values[control.id] ?? [:]
            if control.id.hasPrefix("script-") {
                // Only values changed in Scene Tools; the rest follow the scene and its user properties.
                groups[control.id] = current.filter { name, value in
                    control.properties.first { $0.name == name }?.defaultValue != value
                }.mapValues(plain)
                continue
            }
            for property in control.properties {
                let value = current[property.name] ?? property.defaultValue
                if case .choice = property.kind { user[property.name] = ["value": value.textValue] }
                else { user[property.name] = ["value": plain(value), "color": property.kind == .color] }
            }
        }
        return ["user": user, "groups": groups]
    }

    private var smoothValues: [String: Double] = [:]
    private var lastSampleTimes: [String: TimeInterval] = [:]
    private let lock = NSLock()

    var stateFingerprint: String {
        let valueFingerprint =
            values
            .sorted { $0.key < $1.key }
            .map { groupID, groupValues in
                let properties =
                    groupValues
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key)=\($0.value.fingerprint)" }
                    .joined(separator: ",")
                return "\(groupID){\(properties)}"
            }
            .joined(separator: "|")
        let bandFingerprint =
            currentAudioBands
            .prefix(4)
            .map { String(format: "%.2f", $0) }
            .joined(separator: ",")
        return "\(enabled ? "on" : "off"):\(valueFingerprint):\(bandFingerprint)"
    }

    func configure(controls newControls: [SceneScriptControlGroup], project: String? = nil) {
        let sameProject = project == projectKey
        projectKey = project
        controls = newControls
        loadValues(for: newControls, keepingCurrent: sameProject)
        lock.lock()
        smoothValues = smoothValues.filter { smoothValue in
            newControls.contains { $0.id == smoothValue.key }
        }
        lastSampleTimes = lastSampleTimes.filter { sampleTime in
            newControls.contains { $0.id == sampleTime.key }
        }
        lock.unlock()
    }

    func resetControlValues() {
        var resetValues: [String: [String: SceneScriptPropertyValue]] = [:]
        for control in controls {
            resetValues[control.id] = Dictionary(
                uniqueKeysWithValues: control.properties.map { ($0.name, $0.defaultValue) })
        }
        values = resetValues
        lock.lock()
        smoothValues.removeAll()
        lastSampleTimes.removeAll()
        lock.unlock()
    }

    func setAudioLevel(_ level: Double, peak: Double, at date: Date = Date()) {
        let base = clamped(level, 0, 1)
        let peakValue = clamped(peak, 0, 1)
        let time = date.timeIntervalSinceReferenceDate
        var nextBands: [Double] = []
        nextBands.reserveCapacity(16)
        for index in 0..<16 {
            let bandBias = 1 - Double(index) * 0.025
            let bandRate = 0.9 + Double(index) * 0.07
            let phase = time * bandRate + Double(index) * 0.61
            let motion = 0.5 + 0.5 * sin(phase)
            let bandValue = base * bandBias + peakValue * motion * 0.18
            nextBands.append(clamped(bandValue, 0, 1))
        }
        audioBands = nextBands
    }

    func decayAudio() {
        audioBands = audioBands.map { $0 * 0.86 }
    }

    func propertyValue(groupID: String, name: String) -> SceneScriptPropertyValue? {
        values[groupID]?[name]
    }

    func propertyValue(named name: String) -> SceneScriptPropertyValue? {
        for control in controls {
            guard control.properties.contains(where: { $0.name == name }) else {
                continue
            }
            if let value = values[control.id]?[name] {
                return value
            }
        }
        return nil
    }

    func scriptedDouble(from value: SceneJSONValue, at time: TimeInterval) -> Double? {
        // A running engine is authoritative; this estimate only covers scenes without one.
        guard enabled, engine == nil,
            let scriptValue = SceneScriptValue(value: value),
            scriptValue.kind == .audioScale
        else {
            return nil
        }

        let scriptValues = values[scriptValue.id] ?? [:]
        let authoredFrequency = (scriptValues["frequency"]?.numberValue
            ?? scriptValue.propertyValue(named: "frequency")?.numberValue).map { Int($0.rounded()) }
        let frequency = authoredFrequency ?? 0
        let smoothing =
            scriptValues["smoothing"]?.numberValue
            ?? scriptValue.propertyValue(named: "smoothing")?.numberValue
            ?? 15
        let minValue =
            scriptValues["minvalue"]?.numberValue
            ?? scriptValue.propertyValue(named: "minvalue")?.numberValue
            ?? 0.8
        let maxValue =
            scriptValues["maxvalue"]?.numberValue
            ?? scriptValue.propertyValue(named: "maxvalue")?.numberValue
            ?? 1.2
        let baseValue = scriptValue.baseNumber ?? 0
        let bandIndex = max(0, min(audioBands.count - 1, frequency))
        let target: Double
        if let audioSpectrum {
            let source = audioSource(of: scriptValue)
            let bands = audioSpectrum.bands(source.resolution, .average)
            target = bands[max(0, min(bands.count - 1, authoredFrequency ?? source.band))]
        } else {
            target = audioBands.indices.contains(bandIndex) ? audioBands[bandIndex] : 0
        }
        let smoothed = smoothedAudioValue(
            id: scriptValue.id,
            target: target,
            smoothing: smoothing,
            time: time)

        return baseValue * (smoothed * (maxValue - minValue) + minValue)
    }

    func scriptedVector(from value: SceneJSONValue, at time: TimeInterval) -> [Double]? {
        guard let scalar = scriptedDouble(from: value, at: time) else { return nil }
        if var vector = SceneScriptValue(value: value)?.baseVector, !vector.isEmpty {
            vector[0] = scalar
            return vector
        }
        return [scalar]
    }

    /// Which band a script without a frequency slider reads, taken from
    /// `registerAudioBuffers(<resolution>)` and `average[<band>]`.
    private func audioSource(of value: SceneScriptValue) -> (resolution: Int, band: Int) {
        lock.lock()
        defer { lock.unlock() }
        if let cached = scriptAudioBands[value.id] { return cached }
        let script = value.script
        func capture(_ pattern: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                let match = regex.firstMatch(in: script, range: NSRange(script.startIndex..., in: script)),
                let range = Range(match.range(at: 1), in: script) else { return nil }
            return String(script[range])
        }
        func number(_ token: String?) -> Int? {
            guard let token else { return nil }
            return Int(token) ?? capture(#"\b(?:let|var|const)\s+\#(token)\s*=\s*(\d+)"#).flatMap { Int($0) }
        }
        let resolution = number(capture(#"registerAudioBuffers\(\s*(?:engine\.AUDIO_RESOLUTION_)?(\w+)\s*\)"#)) ?? 16
        let result = (resolution: [16, 32, 64].contains(resolution) ? resolution : 16,
            band: number(capture(#"\baverage\[\s*(\w+)\s*\]"#)) ?? 0)
        scriptAudioBands[value.id] = result
        return result
    }

    private func smoothedAudioValue(
        id: String,
        target: Double,
        smoothing: Double,
        time: TimeInterval
    ) -> Double {
        lock.lock()
        defer { lock.unlock() }

        let previous = smoothValues[id] ?? 0
        let lastTime = lastSampleTimes[id] ?? time
        let deltaTime = clamped(time - lastTime, 1.0 / 120.0, 1.0 / 10.0)
        let response = clamped(deltaTime * max(0, smoothing), 0, 1)
        let next = min(1, previous + (target - previous) * response)
        smoothValues[id] = next
        lastSampleTimes[id] = time
        return next
    }
}

enum SceneScriptValueKind {
    case audioScale
    case unknown
}

struct SceneScriptValue {
    let id: String
    let script: String
    let scriptProperties: [String: SceneJSONValue]
    let baseValue: SceneJSONValue?
    let kind: SceneScriptValueKind

    init?(value: SceneJSONValue) {
        guard let object = value.objectValue,
            let script = object["script"]?.flexibleString,
            !script.isEmpty
        else {
            return nil
        }

        let parsedScriptProperties = object["scriptproperties"]?.objectValue ?? [:]
        let parsedBaseValue = object["value"]
        let parsedKind: SceneScriptValueKind =
            script.contains("registerAudioBuffers") || script.contains("audioBuffer.average")
            ? .audioScale
            : .unknown
        self.script = script
        scriptProperties = parsedScriptProperties
        baseValue = parsedBaseValue
        kind = parsedKind
        id =
            "script-\([script, parsedScriptProperties.stableSceneDescription, parsedBaseValue?.stableSceneDescription ?? ""].joined(separator: "|").sceneStableHash)"
    }

    var baseNumber: Double? {
        baseValue?.doubleValue ?? baseValue?.vectorValue?.first
    }

    var baseVector: [Double]? {
        baseValue?.vectorValue
    }

    func propertyValue(named name: String) -> SceneScriptPropertyValue? {
        guard let raw = scriptProperties[name] else { return nil }
        if let number = raw.doubleValue {
            return .number(number)
        }
        if let bool = raw.boolValue {
            return .bool(bool)
        }
        if let text = raw.flexibleString {
            return .text(text)
        }
        return nil
    }

    func controlGroup(title: String, target: String) -> SceneScriptControlGroup {
        let parsedProperties = SceneScriptPropertyParser.properties(
            from: script,
            savedValues: scriptProperties)
        let properties: [SceneScriptProperty]
        if parsedProperties.isEmpty {
            properties =
                scriptProperties
                .sorted { $0.key < $1.key }
                .compactMap { key, value in
                    guard let defaultValue = SceneScriptPropertyValue(sceneValue: value) else {
                        return nil
                    }
                    return SceneScriptProperty(
                        name: key,
                        label: SceneScriptPropertyParser.displayLabel(for: key),
                        kind: .slider(
                            min: 0,
                            max: max(1, (defaultValue.numberValue ?? 1) * 2),
                            integer: false),
                        defaultValue: defaultValue)
                }
        } else {
            properties = parsedProperties
        }

        return SceneScriptControlGroup(
            id: id,
            title: title,
            target: target,
            kind: kind == .audioScale ? "Audio scale" : "SceneScript",
            properties: properties)
    }
}

extension SceneScriptPropertyValue {
    init?(sceneValue: SceneJSONValue) {
        if let number = sceneValue.doubleValue {
            self = .number(number)
        } else if let bool = sceneValue.boolValue {
            self = .bool(bool)
        } else if let text = sceneValue.flexibleString {
            self = .text(text)
        } else {
            return nil
        }
    }
}

enum SceneScriptPropertyParser {
    static func properties(
        from script: String,
        savedValues: [String: SceneJSONValue]
    ) -> [SceneScriptProperty] {
        var properties: [SceneScriptProperty] = []
        properties.append(
            contentsOf: blocks(named: "addSlider", in: script).compactMap {
                sliderProperty(from: $0, savedValues: savedValues)
            })
        properties.append(
            contentsOf: blocks(named: "addCheckbox", in: script).compactMap {
                checkboxProperty(from: $0, savedValues: savedValues)
            })
        properties.append(
            contentsOf: blocks(named: "addText", in: script).compactMap {
                textProperty(from: $0, savedValues: savedValues)
            })
        return properties
    }

    static func displayLabel(for rawLabel: String) -> String {
        let localizations: [String: String] = [
            "ui_editor_properties_audio_frequency": "Audio frequency",
            "ui_browse_context_menu_default": "Default",
            "ui_editor_gizmo_rotate": "Rotation",
            "ui_editor_properties_proportional_size": "Size",
            "ui_editor_properties_scale": "Display ratio",
            "ui_browse_monitors_posititon": "Vertical position",
            "ui_editor_effect_xray_title": "X-Ray image or video",
            "ui_editor_character_separation_view_background": "Background image or video",
            "ui_editor_welcome_modal_resize_toggle_label": "Scale",
            "ui_editor_properties_edges": "Border",
            "ui_editor_properties_alpha": "Opacity",
            "ui_editor_effect_local_contrast_title": "Local contrast",
            "ui_browse_properties_brightness": "Brightness",
            "ui_editor_properties_monochrome": "Monochrome",
            "ui_browse_properties_scheme_color": "Scheme color",
            "ui_editor_properties_audio_response": "Audio response",
            "ui_editor_properties_min": "Minimum",
            "ui_editor_properties_max": "Maximum",
            "ui_editor_properties_use_24h_format": "Use 24-hour time",
            "ui_editor_properties_show_seconds": "Show seconds",
            "ui_editor_properties_delimiter": "Delimiter",
        ]
        if let localized = localizations[rawLabel] {
            return localized
        }

        let trimmed =
            rawLabel
            .replacingOccurrences(of: "ui_editor_properties_", with: "")
            .replacingOccurrences(of: "_", with: " ")
        return
            trimmed
            .split(separator: " ")
            .map { word in
                word.prefix(1).uppercased() + String(word.dropFirst())
            }
            .joined(separator: " ")
    }

    private static func sliderProperty(
        from block: String,
        savedValues: [String: SceneJSONValue]
    ) -> SceneScriptProperty? {
        guard let name = stringField("name", in: block) else { return nil }
        let defaultNumber =
            savedValues[name]?.doubleValue
            ?? numberField("value", in: block)
            ?? 0
        let lowerBound = numberField("min", in: block) ?? min(0, defaultNumber)
        let upperBound = numberField("max", in: block) ?? max(1, defaultNumber * 2)
        let normalizedLowerBound = min(lowerBound, upperBound)
        let normalizedUpperBound = max(lowerBound, upperBound)
        return SceneScriptProperty(
            name: name,
            label: displayLabel(for: stringField("label", in: block) ?? name),
            kind: .slider(
                min: normalizedLowerBound,
                max: normalizedUpperBound,
                integer: boolField("integer", in: block) ?? false),
            defaultValue: .number(defaultNumber))
    }

    private static func checkboxProperty(
        from block: String,
        savedValues: [String: SceneJSONValue]
    ) -> SceneScriptProperty? {
        guard let name = stringField("name", in: block) else { return nil }
        let defaultValue =
            savedValues[name]?.boolValue
            ?? boolField("value", in: block)
            ?? false
        return SceneScriptProperty(
            name: name,
            label: displayLabel(for: stringField("label", in: block) ?? name),
            kind: .checkbox,
            defaultValue: .bool(defaultValue))
    }

    private static func textProperty(
        from block: String,
        savedValues: [String: SceneJSONValue]
    ) -> SceneScriptProperty? {
        guard let name = stringField("name", in: block) else { return nil }
        let defaultValue =
            savedValues[name]?.flexibleString
            ?? stringField("value", in: block)
            ?? ""
        return SceneScriptProperty(
            name: name,
            label: displayLabel(for: stringField("label", in: block) ?? name),
            kind: .text,
            defaultValue: .text(defaultValue))
    }

    private static func blocks(named methodName: String, in script: String) -> [String] {
        let marker = ".\(methodName)({"
        var blocks: [String] = []
        var searchStart = script.startIndex

        while let markerRange = script.range(of: marker, range: searchStart..<script.endIndex) {
            var depth = 1
            var index = markerRange.upperBound
            while index < script.endIndex {
                let character = script[index]
                if character == "{" {
                    depth += 1
                } else if character == "}" {
                    depth -= 1
                    if depth == 0 {
                        blocks.append(String(script[markerRange.upperBound..<index]))
                        searchStart = script.index(after: index)
                        break
                    }
                }
                index = script.index(after: index)
            }
            if depth != 0 {
                break
            }
        }

        return blocks
    }

    private static func stringField(_ name: String, in block: String) -> String? {
        firstMatch(
            pattern: "\(name)\\s*:\\s*['\\\"]([^'\\\"]+)['\\\"]",
            in: block)
    }

    private static func numberField(_ name: String, in block: String) -> Double? {
        firstMatch(
            pattern: "\(name)\\s*:\\s*(-?[0-9]+(?:\\.[0-9]+)?)",
            in: block
        )
        .flatMap(Double.init)
    }

    private static func boolField(_ name: String, in block: String) -> Bool? {
        guard
            let value = firstMatch(
                pattern: "\(name)\\s*:\\s*(true|false)",
                in: block)?.lowercased()
        else {
            return nil
        }
        return value == "true"
    }

    private static func firstMatch(pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
            match.numberOfRanges > 1,
            let captureRange = Range(match.range(at: 1), in: text)
        else {
            return nil
        }
        return String(text[captureRange])
    }
}

extension AVAudioPlayer {
    func normalizedMeterLevels() -> (average: Double, peak: Double) {
        updateMeters()
        let averagePower = averagePower(forChannel: 0)
        let peakPower = peakPower(forChannel: 0)
        return (
            average: Self.normalizedPower(averagePower),
            peak: Self.normalizedPower(peakPower)
        )
    }

    private static func normalizedPower(_ value: Float) -> Double {
        guard value.isFinite else { return 0 }
        let clampedPower = max(-60, min(0, Double(value)))
        return pow(10, clampedPower / 45)
    }
}

extension Dictionary where Key == String, Value == SceneJSONValue {
    var stableSceneDescription: String {
        sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value.stableSceneDescription)" }
            .joined(separator: ",")
    }
}

extension SceneJSONValue {
    var stableSceneDescription: String {
        switch self {
        case .string(let value):
            return "s:\(value)"
        case .double(let value):
            return "n:\(value)"
        case .bool(let value):
            return value ? "b:true" : "b:false"
        case .array(let values):
            return "a:[\(values.map(\.stableSceneDescription).joined(separator: ","))]"
        case .object(let values):
            return "o:{\(values.stableSceneDescription)}"
        case .null:
            return "null"
        }
    }
}

extension String {
    var sceneStableHash: Int {
        unicodeScalars.reduce(2_166_136_261) { hash, scalar in
            (hash ^ Int(scalar.value)) &* 16_777_619
        }
    }
}

private func clamped(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
    min(max(value, lower), upper)
}
