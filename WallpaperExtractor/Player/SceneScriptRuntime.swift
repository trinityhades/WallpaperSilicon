import AVFoundation
import Combine
import Foundation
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

enum SceneScriptPropertyKind: Equatable {
    case slider(min: Double, max: Double, integer: Bool)
    case checkbox
    case text
}

enum SceneScriptPropertyValue: Equatable {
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

    var id: String { name }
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
    @Published var values: [String: [String: SceneScriptPropertyValue]] = [:]
    @Published var enabled = true
    @Published private(set) var audioBands = Array(repeating: 0.0, count: 16)

    private var smoothValues: [String: Double] = [:]
    private var lastSampleTimes: [String: TimeInterval] = [:]
    private let lock = NSLock()

    var stateFingerprint: String {
        let valueFingerprint = values
            .sorted { $0.key < $1.key }
            .map { groupID, groupValues in
                let properties = groupValues
                    .sorted { $0.key < $1.key }
                    .map { "\($0.key)=\($0.value.fingerprint)" }
                    .joined(separator: ",")
                return "\(groupID){\(properties)}"
            }
            .joined(separator: "|")
        let bandFingerprint = audioBands
            .prefix(4)
            .map { String(format: "%.2f", $0) }
            .joined(separator: ",")
        return "\(enabled ? "on" : "off"):\(valueFingerprint):\(bandFingerprint)"
    }

    func configure(controls newControls: [SceneScriptControlGroup]) {
        controls = newControls
        var nextValues: [String: [String: SceneScriptPropertyValue]] = [:]

        for control in newControls {
            var groupValues = values[control.id] ?? [:]
            for property in control.properties where groupValues[property.name] == nil {
                groupValues[property.name] = property.defaultValue
            }
            nextValues[control.id] = groupValues
        }

        values = nextValues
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

    func scriptedDouble(from value: SceneJSONValue, at time: TimeInterval) -> Double? {
        guard enabled,
            let scriptValue = SceneScriptValue(value: value),
            scriptValue.kind == .audioScale
        else {
            return nil
        }

        let scriptValues = values[scriptValue.id] ?? [:]
        let frequency = Int(
            (scriptValues["frequency"]?.numberValue
                ?? scriptValue.propertyValue(named: "frequency")?.numberValue
                ?? 0).rounded())
        let smoothing = scriptValues["smoothing"]?.numberValue
            ?? scriptValue.propertyValue(named: "smoothing")?.numberValue
            ?? 15
        let minValue = scriptValues["minvalue"]?.numberValue
            ?? scriptValue.propertyValue(named: "minvalue")?.numberValue
            ?? 0.8
        let maxValue = scriptValues["maxvalue"]?.numberValue
            ?? scriptValue.propertyValue(named: "maxvalue")?.numberValue
            ?? 1.2
        let baseValue = scriptValue.baseNumber ?? 0
        let bandIndex = max(0, min(audioBands.count - 1, frequency))
        let target = audioBands.indices.contains(bandIndex) ? audioBands[bandIndex] : 0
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
        id = "script-\([script, parsedScriptProperties.stableSceneDescription, parsedBaseValue?.stableSceneDescription ?? ""].joined(separator: "|").sceneStableHash)"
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
            properties = scriptProperties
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
        properties.append(contentsOf: blocks(named: "addSlider", in: script).compactMap {
            sliderProperty(from: $0, savedValues: savedValues)
        })
        properties.append(contentsOf: blocks(named: "addCheckbox", in: script).compactMap {
            checkboxProperty(from: $0, savedValues: savedValues)
        })
        properties.append(contentsOf: blocks(named: "addText", in: script).compactMap {
            textProperty(from: $0, savedValues: savedValues)
        })
        return properties
    }

    static func displayLabel(for rawLabel: String) -> String {
        let localizations: [String: String] = [
            "ui_editor_properties_audio_frequency": "Audio frequency",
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

        let trimmed = rawLabel
            .replacingOccurrences(of: "ui_editor_properties_", with: "")
            .replacingOccurrences(of: "_", with: " ")
        return trimmed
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
        let defaultNumber = savedValues[name]?.doubleValue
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
        let defaultValue = savedValues[name]?.boolValue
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
        let defaultValue = savedValues[name]?.flexibleString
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
            in: block)
            .flatMap(Double.init)
    }

    private static func boolField(_ name: String, in block: String) -> Bool? {
        guard let value = firstMatch(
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
