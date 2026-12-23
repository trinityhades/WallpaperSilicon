import Foundation

struct SceneShaderPropertySpec {
    let name: String
    let label: String?
    let kind: String?
    let material: String?
    let combo: String?
    let defaultValue: SceneJSONValue?
    let range: ClosedRange<Double>?
    let annotations: [String: SceneJSONValue]
}

struct SceneShaderMetadata {
    private var propertiesByLookupKey: [String: SceneShaderPropertySpec] = [:]
    private var uniforms: [String: SceneShaderPropertySpec] = [:]

    static let empty = SceneShaderMetadata()

    var isEmpty: Bool {
        propertiesByLookupKey.isEmpty
    }

    var fingerprint: String {
        propertiesByLookupKey
            .sorted { $0.key < $1.key }
            .map { key, value in
                "\(key)=\(value.annotations.stableSceneDescription)"
            }
            .joined(separator: "|")
    }

    static func parse(source: String) -> SceneShaderMetadata {
        var metadata = SceneShaderMetadata()

        source.enumerateLines { line, _ in
            guard let annotation = Self.parseAnnotation(from: line) else { return }
            let uniformName = Self.uniformName(in: line)
            guard let spec = Self.makeSpec(annotation: annotation, uniformName: uniformName) else {
                return
            }
            metadata.insert(spec)
        }

        return metadata
    }

    static func merged(_ metadata: [SceneShaderMetadata]) -> SceneShaderMetadata {
        var merged = SceneShaderMetadata()
        for item in metadata where !item.isEmpty {
            for (key, value) in item.propertiesByLookupKey {
                merged.propertiesByLookupKey[key] = value
            }
            merged.uniforms.merge(item.uniforms) { _, new in new }
        }
        return merged
    }

    func property(for keys: [String]) -> SceneShaderPropertySpec? {
        lookup(keys: keys)
    }

    func value(for keys: [String]) -> SceneJSONValue? {
        lookup(keys: keys)?.defaultValue
    }

    private func lookup(keys: [String]) -> SceneShaderPropertySpec? {
        for key in keys {
            let normalized = Self.normalizeKey(key)
            if let spec = propertiesByLookupKey[normalized] {
                return spec
            }
        }
        return nil
    }

    /// The annotation written on this uniform's own declaration.
    func uniform(named name: String) -> SceneShaderPropertySpec? {
        uniforms[name.lowercased()]
    }

    private mutating func insert(_ spec: SceneShaderPropertySpec) {
        uniforms[spec.name.lowercased()] = spec
        for key in lookupKeys(for: spec) {
            propertiesByLookupKey[key] = spec
        }
    }

    private func lookupKeys(for spec: SceneShaderPropertySpec) -> [String] {
        var keys: [String] = []
        keys.append(Self.normalizeKey(spec.name))
        if let material = spec.material {
            keys.append(Self.normalizeKey(material))
        }
        if let combo = spec.combo {
            keys.append(Self.normalizeKey(combo))
        }
        if let label = spec.label {
            keys.append(Self.normalizeKey(label))
        }
        return keys.filter { !$0.isEmpty }
    }

    private static func parseAnnotation(from line: String) -> [String: SceneJSONValue]? {
        guard let commentRange = line.range(of: "//") else { return nil }
        let comment = line[commentRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        let jsonText: String

        if comment.hasPrefix("[COMBO]") || comment.hasPrefix("[OFF_COMBO]") || comment.hasPrefix("[COMBO_OFF]") {
            guard let braceIndex = comment.firstIndex(of: "{") else { return nil }
            jsonText = String(comment[braceIndex...])
        } else if comment.first == "{" {
            jsonText = String(comment)
        } else {
            return nil
        }

        guard let data = jsonText.data(using: .utf8) else { return nil }
        return try? JSONDecoder.decodeLenient([String: SceneJSONValue].self, from: data)
    }

    private static func makeSpec(
        annotation: [String: SceneJSONValue],
        uniformName: String?
    ) -> SceneShaderPropertySpec? {
        let name = uniformName
            ?? annotation["material"]?.flexibleString
            ?? annotation["combo"]?.flexibleString
            ?? annotation["name"]?.flexibleString
        guard let name, !name.isEmpty else { return nil }

        let defaultValue = annotation["default"] ?? annotation["value"]
        let rangeValues = annotation["range"]?.vectorValue ?? []
        let range: ClosedRange<Double>?
        if rangeValues.count >= 2 {
            range = min(rangeValues[0], rangeValues[1])...max(rangeValues[0], rangeValues[1])
        } else {
            range = nil
        }

        return SceneShaderPropertySpec(
            name: name,
            label: annotation["label"]?.flexibleString,
            kind: annotation["type"]?.flexibleString,
            material: annotation["material"]?.flexibleString,
            combo: annotation["combo"]?.flexibleString,
            defaultValue: defaultValue,
            range: range,
            annotations: annotation)
    }

    private static func uniformName(in line: String) -> String? {
        let pattern = "^\\s*uniform\\s+\\w+\\s+([A-Za-z_][A-Za-z0-9_]*)(?:\\s*\\[[^\\]]+\\])?\\s*;"
        guard let regex = try? NSRegularExpression(pattern: pattern),
            let match = regex.firstMatch(
                in: line,
                range: NSRange(line.startIndex..<line.endIndex, in: line)),
            match.numberOfRanges > 1,
            let range = Range(match.range(at: 1), in: line)
        else {
            return nil
        }
        return String(line[range])
    }

    private static func normalizeKey(_ key: String) -> String {
        key.lowercased().unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }
}

extension JSONDecoder {
    /// Wallpaper Engine tolerates comments and trailing commas in its JSON files.
    static func decodeLenient<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch let strictError {
            let decoder = JSONDecoder()
            decoder.allowsJSON5 = true
            guard let value = try? decoder.decode(type, from: data) else { throw strictError }
            return value
        }
    }
}
