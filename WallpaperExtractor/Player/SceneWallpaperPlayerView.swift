import AVFoundation
import AppKit
import Combine
import CoreImage
import CoreText
import Metal
import MetalKit
import SwiftUI
import simd

enum SceneShaderStage: String {
    case fragment
    case vertex
}

struct SceneShaderSourceDescriptor {
    let stage: SceneShaderStage
    let path: String
}

struct SceneShaderPassDescriptor {
    let index: Int
    let shaderName: String
    let sources: [SceneShaderSourceDescriptor]
    let blending: String?
    let blendMode: BlendMode
    let textures: [String?]
    let combos: [String: SceneJSONValue]
    let constantShaderValues: [String: SceneJSONValue]
    let metadata: SceneShaderMetadata?

    var vertexSourcePath: String? {
        sources.first { $0.stage == .vertex }?.path
    }

    var fragmentSourcePath: String? {
        sources.first { $0.stage == .fragment }?.path
    }

    var fingerprint: String {
        let sourceFingerprint =
            sources
            .sorted { $0.stage.rawValue < $1.stage.rawValue }
            .map { "\($0.stage.rawValue):\($0.path.lowercased())" }
            .joined(separator: ",")
        let textureFingerprint = textures.enumerated()
            .compactMap { index, texture in
                guard let texture else { return nil }
                return "\(index):\(texture.lowercased())"
            }
            .joined(separator: ",")
        return [
            "shader=\(shaderName.lowercased())",
            "sources=\(sourceFingerprint)",
            "textures=\(textureFingerprint)",
            "combos=\(combos.stableSceneDescription)",
            "constants=\(constantShaderValues.stableSceneDescription)",
        ].joined(separator: "|")
    }
}

struct SceneShaderProgramDescriptor {
    let materialPath: String
    let passes: [SceneShaderPassDescriptor]

    var hasExecutablePasses: Bool {
        passes.contains { $0.fragmentSourcePath != nil && $0.vertexSourcePath != nil }
    }

    var fingerprint: String {
        let passFingerprint =
            passes
            .sorted { $0.index < $1.index }
            .map(\.fingerprint)
            .joined(separator: "||")
        return "material=\(materialPath.lowercased())|passes=\(passFingerprint)"
    }
}

struct SceneShaderSourceFile {
    let stage: SceneShaderStage
    let path: String
    let source: String
}

struct SceneShaderSourceBundle {
    let shaderName: String
    let materialPath: String
    let files: [SceneShaderSourceFile]
    let metadata: SceneShaderMetadata

    func file(for stage: SceneShaderStage) -> SceneShaderSourceFile? {
        files.first { $0.stage == stage }
    }

    func source(for stage: SceneShaderStage) -> String? {
        file(for: stage)?.source
    }

    func path(for stage: SceneShaderStage) -> String? {
        file(for: stage)?.path
    }
}

struct SceneShaderReflectionEntry: Hashable {
    enum Kind: String {
        case attribute
        case varying
        case uniform
        case sampler
    }

    let kind: Kind
    let stage: SceneShaderStage
    let typeName: String
    let name: String
    let arrayLength: Int?

    var fingerprint: String {
        [kind.rawValue, stage.rawValue, typeName, name, arrayLength.map(String.init) ?? ""]
            .joined(separator: ":")
    }
}

struct SceneShaderReflection {
    let attributes: [SceneShaderReflectionEntry]
    let varyings: [SceneShaderReflectionEntry]
    let uniforms: [SceneShaderReflectionEntry]
    let samplers: [SceneShaderReflectionEntry]
    let diagnostics: [String]

    static let empty = SceneShaderReflection(
        attributes: [],
        varyings: [],
        uniforms: [],
        samplers: [],
        diagnostics: [])

    var hasVertexStage: Bool {
        (attributes + varyings + uniforms + samplers).contains { $0.stage == .vertex }
    }

    var hasFragmentStage: Bool {
        (attributes + varyings + uniforms + samplers).contains { $0.stage == .fragment }
    }

    var hasBlockingDiagnostics: Bool {
        diagnostics.contains { $0.localizedCaseInsensitiveContains("missing") }
    }

    var isExecutableCandidate: Bool {
        hasVertexStage && hasFragmentStage && !hasBlockingDiagnostics
    }

    var fingerprint: String {
        let sections = [attributes, varyings, uniforms, samplers]
            .map { entries in
                entries
                    .sorted { $0.fingerprint < $1.fingerprint }
                    .map(\.fingerprint)
                    .joined(separator: ",")
            }
            .joined(separator: "|")
        let diagnosticsFingerprint = diagnostics.sorted().joined(separator: ",")
        return [sections, diagnosticsFingerprint].joined(separator: "|")
    }

    static func build(from sourcesByStage: [SceneShaderStage: String], diagnostics: [String] = [])
        -> SceneShaderReflection
    {
        var attributes: [SceneShaderReflectionEntry] = []
        var varyings: [SceneShaderReflectionEntry] = []
        var uniforms: [SceneShaderReflectionEntry] = []
        var samplers: [SceneShaderReflectionEntry] = []
        var mergedDiagnostics = diagnostics
        let fragmentSource = sourcesByStage[.fragment] ?? ""

        for (stage, source) in sourcesByStage {
            let declarations = parseDeclarations(in: source, stage: stage)
            attributes.append(contentsOf: declarations.filter { $0.kind == .attribute })
            varyings.append(contentsOf: declarations.filter { $0.kind == .varying })
            uniforms.append(contentsOf: declarations.filter { $0.kind == .uniform })
            samplers.append(contentsOf: declarations.filter { $0.kind == .sampler })
        }

        let vertexVaryings = Dictionary(
            uniqueKeysWithValues: varyings.filter { $0.stage == .vertex }.map { ($0.name, $0) })
        let fragmentVaryings = Dictionary(
            uniqueKeysWithValues: varyings.filter { $0.stage == .fragment }.map { ($0.name, $0) })
        for (name, fragmentVarying) in fragmentVaryings {
            guard isReferenced(name: name, in: fragmentSource) else { continue }
            guard let vertexVarying = vertexVaryings[name] else {
                mergedDiagnostics.append(
                    "varying mismatch: fragment expects \(name) but vertex stage does not emit it")
                continue
            }
            if vertexVarying.arrayLength != fragmentVarying.arrayLength
                || !areCompatibleVaryingTypes(
                    vertexVarying.typeName,
                    fragmentVarying.typeName,
                    varyingName: name)
            {
                mergedDiagnostics.append(
                    "varying mismatch: \(name) differs between vertex and fragment stages")
            }
        }

        return SceneShaderReflection(
            attributes: attributes,
            varyings: varyings,
            uniforms: uniforms,
            samplers: samplers,
            diagnostics: Array(Set(mergedDiagnostics)).sorted())
    }

    private static func parseDeclarations(in source: String, stage: SceneShaderStage)
        -> [SceneShaderReflectionEntry]
    {
        let patterns: [(SceneShaderReflectionEntry.Kind, String)] = [
            (
                .attribute,
                #"(?m)^\s*attribute\s+(?:(?:lowp|mediump|highp)\s+)?([A-Za-z_][A-Za-z0-9_]*)\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*\[(\d+)\])?\s*;"#
            ),
            (
                .varying,
                #"(?m)^\s*varying\s+(?:(?:lowp|mediump|highp)\s+)?([A-Za-z_][A-Za-z0-9_]*)\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*\[(\d+)\])?\s*;"#
            ),
            (
                .uniform,
                #"(?m)^\s*uniform\s+(?:(?:lowp|mediump|highp)\s+)?([A-Za-z_][A-Za-z0-9_]*)\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*\[(\d+)\])?\s*;"#
            ),
        ]

        var entries: [SceneShaderReflectionEntry] = []
        for (kind, pattern) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let fullRange = NSRange(source.startIndex..<source.endIndex, in: source)
            regex.enumerateMatches(in: source, range: fullRange) { match, _, _ in
                guard let match,
                    let typeRange = Range(match.range(at: 1), in: source),
                    let nameRange = Range(match.range(at: 2), in: source)
                else {
                    return
                }
                let typeName = String(source[typeRange])
                let name = String(source[nameRange])
                let arrayLength: Int?
                if match.numberOfRanges > 3,
                    let range = Range(match.range(at: 3), in: source)
                {
                    arrayLength = Int(source[range])
                } else {
                    arrayLength = nil
                }
                let entryKind: SceneShaderReflectionEntry.Kind =
                    typeName.lowercased().hasPrefix("sampler") ? .sampler : kind
                entries.append(
                    SceneShaderReflectionEntry(
                        kind: entryKind,
                        stage: stage,
                        typeName: typeName,
                        name: name,
                        arrayLength: arrayLength))
            }
        }
        return entries
    }

    private static func isReferenced(name: String, in source: String) -> Bool {
        guard
            let regex = try? NSRegularExpression(
                pattern: #"\b"# + NSRegularExpression.escapedPattern(for: name) + #"\b"#)
        else {
            return true
        }
        let matches = regex.matches(
            in: source, range: NSRange(source.startIndex..<source.endIndex, in: source))
        guard matches.count > 1 else { return false }

        // Check if the name is locally shadowed inside main() as a variable declaration.
        // e.g. "float timer = ..." inside main() means the global `varying vec4 timer`
        // is never actually read as a cross-stage value — the local shadows it.
        // Pattern: a type keyword immediately before the name (possibly with whitespace),
        // after accounting for the global `varying` declaration being one of the two hits.
        let shadowPattern = #"(?:float|vec[234]|mat[234]|int|bool|uint)\s+\b"#
            + NSRegularExpression.escapedPattern(for: name) + #"\s*[=;,)]"#
        if let shadowRegex = try? NSRegularExpression(pattern: shadowPattern) {
            let shadowMatches = shadowRegex.matches(
                in: source, range: NSRange(source.startIndex..<source.endIndex, in: source))
            // If every non-declaration occurrence is actually a shadow declaration,
            // the varying is only used in its own `varying` header line and a local decl.
            // Count how many remaining matches are not shadow declarations:
            let shadowRanges = shadowMatches.compactMap { Range($0.range, in: source) }
            let nonShadowCount = matches.filter { match in
                guard let matchRange = Range(match.range, in: source) else { return true }
                // A match at position p is a shadow if any shadow match starts just before p
                return !shadowRanges.contains(where: { shadowRange in
                    shadowRange.contains(matchRange.lowerBound)
                })
            }.count
            // If only 1 non-shadow hit exists (the varying declaration itself), skip it
            if nonShadowCount <= 1 { return false }
        }
        return true
    }

    private static func areCompatibleVaryingTypes(
        _ vertexType: String,
        _ fragmentType: String,
        varyingName: String
    ) -> Bool {
        let v = normalizedGLSLType(vertexType)
        let f = normalizedGLSLType(fragmentType)
        if v == f { return true }

        // Some workshop shaders declare texcoords with different vector widths
        // across stages but only read xy in practice.
        let name = varyingName.lowercased()
        if name.contains("texcoord") && isFloatVectorType(v) && isFloatVectorType(f) {
            return true
        }

        return false
    }

    private static func normalizedGLSLType(_ typeName: String) -> String {
        typeName
            .lowercased()
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isFloatVectorType(_ typeName: String) -> Bool {
        typeName == "vec2" || typeName == "vec3" || typeName == "vec4"
    }
}

struct SceneShaderUniformLayoutEntry {
    let name: String
    let typeName: String
    let arrayLength: Int?
    let stages: Set<SceneShaderStage>
    let offset: Int
    let size: Int
    let alignment: Int
    var matrixColumnStride: Int? = nil

    var fingerprint: String {
        [
            name.lowercased(),
            typeName.lowercased(),
            arrayLength.map(String.init) ?? "",
            stages.map(\.rawValue).sorted().joined(separator: ","),
            String(offset),
            String(size),
            String(alignment),
        ].joined(separator: ":")
    }
}

struct SceneShaderUniformLayout {
    let entries: [SceneShaderUniformLayoutEntry]
    let totalBufferSize: Int
    let diagnostics: [String]

    static func build(argument: MTLArgument, stage: SceneShaderStage) -> SceneShaderUniformLayout {
        let members = argument.bufferStructType?.members.sorted { $0.offset < $1.offset } ?? []
        var entries: [SceneShaderUniformLayoutEntry] = []
        var diagnostics: [String] = []
        for (index, member) in members.enumerated() {
            if member.name.range(of: #"^_m\d+_pad$"#, options: .regularExpression) != nil { continue }
            // SPIRV-Cross can wrap arrays in spvUnsafeArray<T, N> structs.
            let array = member.arrayType() ?? member.structType()?.memberByName("elements")?.arrayType()
            let type = array?.elementType ?? member.dataType
            guard let name = glslTypeName(forMetalDataType: type) else {
                diagnostics.append("unsupported Metal uniform: \(member.name)")
                continue
            }
            let end = index + 1 < members.count ? members[index + 1].offset : argument.bufferDataSize
            let size = array.map { $0.stride * $0.arrayLength } ?? (end - member.offset)
            guard size > 0, member.offset + size <= argument.bufferDataSize else { continue }
            entries.append(SceneShaderUniformLayoutEntry(name: member.name, typeName: name,
                arrayLength: array?.arrayLength, stages: [stage], offset: member.offset,
                size: size, alignment: 1,
                matrixColumnStride: name == "mat2" ? 8 : (name.hasPrefix("mat") ? 16 : nil)))
        }
        return SceneShaderUniformLayout(entries: entries, totalBufferSize: argument.bufferDataSize,
            diagnostics: diagnostics)
    }

    private static func glslTypeName(forMetalDataType type: MTLDataType) -> String? {
        switch type {
        case .float: return "float"
        case .float2: return "vec2"
        case .float3: return "vec3"
        case .float4: return "vec4"
        case .float2x2: return "mat2"
        case .float3x3: return "mat3"
        case .float4x4: return "mat4"
        case .int: return "int"
        case .int2: return "ivec2"
        case .int3: return "ivec3"
        case .int4: return "ivec4"
        case .uint: return "uint"
        case .uint2: return "uvec2"
        case .uint3: return "uvec3"
        case .uint4: return "uvec4"
        case .bool: return "bool"
        case .bool2: return "bvec2"
        case .bool3: return "bvec3"
        case .bool4: return "bvec4"
        default: return nil
        }
    }

    var fingerprint: String {
        [
            entries.map(\.fingerprint).joined(separator: "|"),
            String(totalBufferSize),
            diagnostics.sorted().joined(separator: ","),
        ].joined(separator: "#")
    }

    static func build(
        reflection: SceneShaderReflection,
        stage: SceneShaderStage? = nil
    ) -> SceneShaderUniformLayout {
        struct MergedDecl {
            var name: String
            var typeName: String
            var arrayLength: Int?
            var stages: Set<SceneShaderStage>
        }

        var diagnostics: [String] = []
        var mergedByName: [String: MergedDecl] = [:]

        for uniform in reflection.uniforms where stage == nil || uniform.stage == stage {
            let key = uniform.name.lowercased()
            if var existing = mergedByName[key] {
                if existing.typeName.lowercased() != uniform.typeName.lowercased()
                    || existing.arrayLength != uniform.arrayLength
                {
                    diagnostics.append(
                        "uniform mismatch: \(uniform.name) differs between shader stages")
                    continue
                }
                existing.stages.insert(uniform.stage)
                mergedByName[key] = existing
                continue
            }

            mergedByName[key] = MergedDecl(
                name: uniform.name,
                typeName: uniform.typeName,
                arrayLength: uniform.arrayLength,
                stages: [uniform.stage])
        }

        let sortedDecls = mergedByName.values.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }

        var offset = 0
        var entries: [SceneShaderUniformLayoutEntry] = []

        for decl in sortedDecls {
            guard let info = typeInfo(for: decl.typeName, arrayLength: decl.arrayLength) else {
                diagnostics.append("unsupported uniform type: \(decl.typeName) for \(decl.name)")
                continue
            }

            offset = align(offset, to: info.alignment)
            entries.append(
                SceneShaderUniformLayoutEntry(
                    name: decl.name,
                    typeName: decl.typeName,
                    arrayLength: decl.arrayLength,
                    stages: decl.stages,
                    offset: offset,
                    size: info.size,
                    alignment: info.alignment))
            offset += info.size
        }

        return SceneShaderUniformLayout(
            entries: entries,
            totalBufferSize: align(offset, to: 16),
            diagnostics: Array(Set(diagnostics)).sorted())
    }

    /// Source-based layout estimate retained for diagnostics. Draws use compiled
    /// pipeline reflection, which also handles packed fields and generated arrays.
    static func build(metalSource: String, stage: SceneShaderStage) -> SceneShaderUniformLayout? {
        let structPattern = #"struct\s+WallpaperSiliconUniforms\s*\{([\s\S]*?)\};"#
        guard let structRegex = try? NSRegularExpression(pattern: structPattern),
            let match = structRegex.firstMatch(
                in: metalSource,
                range: NSRange(metalSource.startIndex..<metalSource.endIndex, in: metalSource)),
            let bodyRange = Range(match.range(at: 1), in: metalSource)
        else { return nil }

        let body = String(metalSource[bodyRange])
        let fieldPattern = #"(?m)^\s*(float(?:[234](?:x[234])?)?|int[234]?|uint[234]?|bool[234]?)\s+([A-Za-z_]\w*)\s*(?:\[\s*(\d+)\s*\])?\s*;"#
        guard let fieldRegex = try? NSRegularExpression(pattern: fieldPattern) else {
            return nil
        }

        var offset = 0
        var entries: [SceneShaderUniformLayoutEntry] = []
        let bodyNSRange = NSRange(body.startIndex..<body.endIndex, in: body)
        for field in fieldRegex.matches(in: body, range: bodyNSRange) {
            guard let metalTypeRange = Range(field.range(at: 1), in: body),
                let nameRange = Range(field.range(at: 2), in: body)
            else { continue }
            let metalType = String(body[metalTypeRange])
            guard let typeName = glslTypeName(forMetalType: metalType) else { continue }
            let arrayLength = Range(field.range(at: 3), in: body)
                .flatMap { Int(body[$0]) }
            guard let info = typeInfo(for: typeName, arrayLength: arrayLength) else {
                continue
            }

            offset = align(offset, to: info.alignment)
            entries.append(SceneShaderUniformLayoutEntry(
                name: String(body[nameRange]),
                typeName: typeName,
                arrayLength: arrayLength,
                stages: [stage],
                offset: offset,
                size: info.size,
                alignment: info.alignment))
            offset += info.size
        }
        guard !entries.isEmpty else { return nil }
        return SceneShaderUniformLayout(
            entries: entries,
            totalBufferSize: align(offset, to: 16),
            diagnostics: [])
    }

    private static func glslTypeName(forMetalType type: String) -> String? {
        switch type.lowercased() {
        case "float": return "float"
        case "float2": return "vec2"
        case "float3": return "vec3"
        case "float4": return "vec4"
        case "float2x2": return "mat2"
        case "float3x3": return "mat3"
        case "float4x4": return "mat4"
        case "int": return "int"
        case "int2": return "ivec2"
        case "int3": return "ivec3"
        case "int4": return "ivec4"
        case "uint": return "uint"
        case "uint2": return "uvec2"
        case "uint3": return "uvec3"
        case "uint4": return "uvec4"
        case "bool": return "bool"
        case "bool2": return "bvec2"
        case "bool3": return "bvec3"
        case "bool4": return "bvec4"
        default: return nil
        }
    }

    private static func align(_ value: Int, to alignment: Int) -> Int {
        guard alignment > 1 else { return value }
        let remainder = value % alignment
        if remainder == 0 { return value }
        return value + alignment - remainder
    }

    private static func typeInfo(for typeName: String, arrayLength: Int?) -> (
        size: Int, alignment: Int
    )? {
        let lower = typeName.lowercased()

        let scalarLike: Set<String> = ["float", "int", "uint", "bool"]
        let base: (size: Int, alignment: Int)?
        switch lower {
        case _ where scalarLike.contains(lower):
            base = (size: 4, alignment: 4)
        case "vec2", "ivec2", "uvec2", "bvec2":
            base = (size: 8, alignment: 8)
        case "vec3", "vec4", "ivec3", "ivec4", "uvec3", "uvec4", "bvec3", "bvec4":
            base = (size: 16, alignment: 16)
        case "mat2":
            base = (size: 32, alignment: 16)
        case "mat3":
            base = (size: 48, alignment: 16)
        case "mat4":
            base = (size: 64, alignment: 16)
        default:
            base = nil
        }

        guard let base else { return nil }
        guard let arrayLength, arrayLength > 0 else {
            return base
        }

        let stride = align(base.size, to: 16)
        return (size: stride * arrayLength, alignment: 16)
    }
}

enum SceneShaderUniformValueSource: String {
    case constant
    case combo
    case metadataDefault
    case systemDefault
    case unresolved
}

struct SceneShaderUniformBindingEntry {
    let layout: SceneShaderUniformLayoutEntry
    let source: SceneShaderUniformValueSource
    let value: SceneJSONValue?

    var fingerprint: String {
        [
            layout.fingerprint,
            source.rawValue,
            value?.stableSceneDescription ?? "",
        ].joined(separator: "~")
    }
}

struct SceneShaderUniformBindings {
    let entries: [SceneShaderUniformBindingEntry]
    let diagnostics: [String]

    var fingerprint: String {
        [
            entries.map(\.fingerprint).joined(separator: "|"),
            diagnostics.sorted().joined(separator: ","),
        ].joined(separator: "#")
    }

    static func build(
        layout: SceneShaderUniformLayout,
        constants: [String: SceneJSONValue],
        combos: [String: SceneJSONValue],
        metadata: SceneShaderMetadata
    ) -> SceneShaderUniformBindings {
        var diagnostics: [String] = []
        let normalizedConstants = normalizedBindingMap(constants)
        let normalizedCombos = normalizedBindingMap(combos)

        let entries: [SceneShaderUniformBindingEntry] = layout.entries.map { entry in
            let lookupKeys = uniformLookupKeys(for: entry.name, metadata: metadata)
            if let value = firstValue(in: normalizedConstants, keys: lookupKeys) {
                return SceneShaderUniformBindingEntry(
                    layout: entry, source: .constant, value: value)
            }
            if let value = firstValue(in: normalizedCombos, keys: lookupKeys) {
                return SceneShaderUniformBindingEntry(layout: entry, source: .combo, value: value)
            }
            if let value = metadata.uniform(named: entry.name)?.defaultValue {
                return SceneShaderUniformBindingEntry(
                    layout: entry, source: .metadataDefault, value: value)
            }
            if let value = systemDefault(for: entry.name) {
                return SceneShaderUniformBindingEntry(
                    layout: entry, source: .systemDefault, value: value)
            }

            diagnostics.append("uniform unresolved: \(entry.name)")
            return SceneShaderUniformBindingEntry(layout: entry, source: .unresolved, value: nil)
        }

        return SceneShaderUniformBindings(
            entries: entries,
            diagnostics: Array(Set(diagnostics)).sorted())
    }

    private static func normalizedBindingMap(_ values: [String: SceneJSONValue]) -> [String:
        SceneJSONValue]
    {
        var normalized: [String: SceneJSONValue] = [:]
        for (key, value) in values {
            let normalizedKey = normalizedUniformName(key)
            if normalized[normalizedKey] == nil || key == normalizedKey {
                normalized[normalizedKey] = value
            }
        }
        return normalized
    }

    private static func firstValue(in map: [String: SceneJSONValue], keys: [String])
        -> SceneJSONValue?
    {
        for key in keys {
            if let value = map[key] {
                return value
            }
        }
        return nil
    }

    private static func uniformLookupKeys(for name: String, metadata: SceneShaderMetadata)
        -> [String]
    {
        var keys: [String] = []

        func appendKey(_ raw: String?) {
            guard let raw, !raw.isEmpty else { return }
            let normalized = normalizedUniformName(raw)
            guard !normalized.isEmpty, !keys.contains(normalized) else { return }
            keys.append(normalized)
        }

        // A setting is stored under the uniform's `material` name. That name comes first:
        // one uniform's own name can equal another uniform's setting.
        let stripped = strippedUniformPrefix(name)
        let property = metadata.uniform(named: name)
        appendKey(property?.material)
        appendKey(name)
        if property?.material == nil {
            appendKey(stripped)
            appendKey("g_\(stripped)")
        }
        appendKey(property?.combo)
        appendKey(property?.label)

        return keys
    }

    private static func strippedUniformPrefix(_ value: String) -> String {
        let lower = value.lowercased()
        if lower.hasPrefix("g_") || lower.hasPrefix("u_") {
            return String(lower.dropFirst(2))
        }
        return lower
    }

    private static func systemDefault(for name: String) -> SceneJSONValue? {
        let key = normalizedUniformName(name)
        let compactKey = key.replacingOccurrences(of: "_", with: "")
        switch key {
        case "g_time":
            return .double(0)
        case "g_direction":
            return .double(0)
        case "g_strength":
            return .double(0.1)
        case "g_animationspeed":
            return .double(0.15)
        case "g_scale":
            return .double(1)
        case "g_scrollspeed":
            return .double(0)
        case "g_ratio":
            return .double(1)
        case "g_flowspeed":
            return .double(1)
        case "g_flowamp":
            return .double(1)
        case "g_flowphasescale":
            return .double(2)
        case "g_multiply":
            return .double(1)
        case "g_alphamultiply":
            return .double(1)
        case "g_blendmode":
            return .double(2)
        case "g_amp":
            return .double(0.003)
        case "g_noisealpha":
            return .double(0.08)
        case "g_texelsize":
            return .array([.double(1.0 / 1920.0), .double(1.0 / 1080.0)])
        case "g_texturereductionscale":
            return .double(1)
        case "g_threshold":
            return .double(0.5)
        case "g_intensity":
            return .double(1)
        case "g_length":
            return .double(0.5)
        case "g_pulsethresholds":
            return .array([.double(0), .double(1)])
        case "g_tintcolor1", "g_tintcolor2":
            return .array([.double(1), .double(1), .double(1)])
        case "g_cloudlod":
            return .double(0)
        case "g_color1", "g_color2":
            return .array([.double(1), .double(1), .double(1)])
        case "g_screen":
            return .array([.double(1920), .double(1080), .double(1920.0 / 1080.0)])
        case "g_parallaxposition", "g_pointerposition", "g_pointerpositionlast":
            return .array([.double(0), .double(0)])
        case "g_pointerscale":
            return .double(1)
        case "g_scrollx", "g_scrolly":
            return .double(0)
        case "g_colorraysstart", "g_colorraysend":
            return .array([.double(1), .double(1), .double(1)])
        case "g_startangle", "g_endangle":
            return .double(0)
        case "g_radius":
            return .double(0.5)
        case "g_keyfuzz":
            return .double(0.1)
        case "g_noisepower":
            return .double(0.35)
        case "g_audiomultiply", "g_audiopower":
            return .double(1)
        case "g_audiospectrum16left", "g_audiospectrum16right":
            return .array(Array(repeating: .double(0), count: 16))
        case "g_audiospectrum32left", "g_audiospectrum32right":
            return .array(Array(repeating: .double(0), count: 32))
        case "g_audiospectrum64left", "g_audiospectrum64right":
            return .array(Array(repeating: .double(0), count: 64))
        // Caustics / shimmer / audio-bar workshop uniforms
        case "u_color1", "u_color2":
            return .array([.double(1), .double(1), .double(1)])
        case "u_scale":
            return .double(1)
        case "u_glow":
            return .double(0.4)
        case "u_amount":
            return .double(0.5)
        case "u_offset":
            return .double(0)
        case "u_timeoffsetscale":
            return .double(1)
        case "u_width":
            return .double(1)
        // Local contrast
        case "g_amount":
            return .double(1)
        // Fluid simulation
        case "g_frametime":
            return .double(0.016)
        case "g_pointerstate":
            return .array([.double(0), .double(0), .double(0), .double(0)])
        case "g_axis":
            return .array([.double(0), .double(0), .double(1)])
        case "u_constantvelocityangle":
            return .double(0)
        case "u_constantvelocitystrength":
            return .double(1)
        case "u_viscosity":
            return .double(0.1)
        case "u_axis":
            return .array([.double(0), .double(0), .double(1)])
        case "u_shiftvalue":
            return .double(0)
        case "u_scanlinewidth":
            return .double(1)
        case "u_radius":
            return .double(0.5)
        case "u_usernewposition":
            return .array([.double(0), .double(0)])
        case "u_colornormalize", "u_lumasaturation", "u_whiteadjustment":
            return .double(1)
        case "u_smooth", "g_smooth":
            return .double(1)
        case "u_channelmultiplier", "g_channelmultiplier":
            return .array([.double(1), .double(1), .double(1), .double(1)])
        case "u_aasmoothness", "u_baropacity":
            return .double(1)
        case "u_circleangles":
            return .array([.double(0), .double(6.28318530718)])
        // Fluid combine / chromatic aberration
        case "u_alpha":
            return .double(0.3)
        case "u_direction":
            return .array([.double(1), .double(0)])
        case "g_modelviewprojectionmatrix",
            "g_modelviewprojectionmatrixinverse",
            "g_effecttextureprojectionmatrix",
            "g_effecttextureprojectionmatrixinverse",
            "g_effectmodelviewprojectionmatrix":
            return .array([
                .double(1), .double(0), .double(0), .double(0),
                .double(0), .double(1), .double(0), .double(0),
                .double(0), .double(0), .double(1), .double(0),
                .double(0), .double(0), .double(0), .double(1),
            ])
        default:
            if compactKey == "gaxis" {
                return .array([.double(0), .double(0), .double(1)])
            }
            if compactKey == "gscrollx" || compactKey == "gscrolly" {
                return .double(0)
            }
            if compactKey == "gtexturereductionscale" {
                return .double(1)
            }
            if compactKey == "uusernewposition" {
                return .array([.double(0), .double(0)])
            }
            if compactKey == "uaasmoothness" || compactKey == "ubaropacity" {
                return .double(1)
            }
            if compactKey == "usmooth" || compactKey == "gsmooth" {
                return .double(1)
            }
            if compactKey == "uchannelmultiplier" || compactKey == "gchannelmultiplier" {
                return .array([.double(1), .double(1), .double(1), .double(1)])
            }
            if compactKey == "ucircleangles" {
                return .array([.double(0), .double(6.28318530718)])
            }
            if isTextureResolutionUniform(key) {
                return .array([.double(1), .double(1), .double(1), .double(1)])
            }
            return nil
        }
    }

    private static func normalizedUniformName(_ value: String) -> String {
        value
            .lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) || $0 == "_" }
            .map(String.init)
            .joined()
    }

    private static func isTextureResolutionUniform(_ key: String) -> Bool {
        guard key.hasPrefix("g_texture"), key.hasSuffix("resolution") else {
            return false
        }
        let middle =
            key
            .replacingOccurrences(of: "g_texture", with: "")
            .replacingOccurrences(of: "resolution", with: "")
        return !middle.isEmpty && middle.allSatisfy(\.isNumber)
    }
}

struct SceneShaderSamplerBinding {
    let name: String
    let textureIndex: Int
    let rawReference: String?
    let resolvedPath: String?

    var fingerprint: String {
        [
            name.lowercased(),
            String(textureIndex),
            rawReference?.lowercased() ?? "",
            resolvedPath?.lowercased() ?? "",
        ].joined(separator: ":")
    }

    static func resolve(
        reflection: SceneShaderReflection,
        rawTextureReferences: [Int: String],
        resolvedTexturePaths: [Int: String]
    ) -> [SceneShaderSamplerBinding] {
        reflection.samplers
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .enumerated()
            .map { samplerPosition, entry in
                let slot = textureSlot(for: entry.name) ?? samplerPosition
                return SceneShaderSamplerBinding(
                    name: entry.name,
                    textureIndex: slot,
                    rawReference: rawTextureReferences[slot],
                    resolvedPath: resolvedTexturePaths[slot])
            }
    }

    private static func textureSlot(for uniformName: String) -> Int? {
        let lower = uniformName.lowercased()
        guard lower.hasPrefix("g_texture") else { return nil }
        let suffix = lower.replacingOccurrences(of: "g_texture", with: "")
        return Int(suffix)
    }
}

struct SceneShaderPreprocessResult {
    let sourcesByStage: [SceneShaderStage: String]
    let reflection: SceneShaderReflection
    let diagnostics: [String]
}

enum SceneShaderFamily: String, CaseIterable, Hashable {
    case genericImage
    case blend
    case waterFlow
    case water
    case waterWaves
    case waterRipple
    case blur
    case blurPrecise
    case blurRadial
    case motionBlur
    case opacity
    case shake
    case vhs
    case filmGrain
    case foliage
    case iris
    case refraction
    case xray
    case godRays
    case lightShafts
    case caustics
    case shimmer
    case audioBar
    case depthParallax
    case localContrast
    case tint
    case fluidSimulation
    case shine
    case chromaticAberration
    case scroll
    case blendGradient
    case colorKey
    case fishEye
    case edgeDetection
    case cursorRipple
    case skew
    case rotate2D
    case clouds
    case fire
    case glitter
    case nitro
    case perspective
    case reflection
    case swing
    case transform
    case twirl
    case unsupported

    var supportStatus: SceneShaderSupportStatus {
        switch self {
        case .unsupported:
            return .unsupported(reason: "no native Metal mapping for shader family")
        default:
            return .nativeMapped(effectType: nativeEffectTypeName ?? rawValue)
        }
    }

    var nativeEffectTypeName: String? {
        switch self {
        case .genericImage: return "genericImage"
        case .blend: return "blend"
        case .waterFlow, .water: return "water"
        case .waterWaves: return "waterWaves"
        case .waterRipple: return "waterRipple"
        case .blur: return "blur"
        case .blurPrecise: return "blurPrecise"
        case .blurRadial: return "blurRadial"
        case .motionBlur: return "motionBlur"
        case .opacity: return "opacity"
        case .shake: return "shake"
        case .vhs: return "vhs"
        case .filmGrain: return "filmGrain"
        case .foliage: return "foliage"
        case .iris: return "iris"
        case .refraction: return "refraction"
        case .xray: return "xray"
        case .godRays: return "godRays"
        case .lightShafts: return "lightShafts"
        case .caustics: return "caustics"
        case .shimmer: return "shimmer"
        case .audioBar: return "audioBar"
        case .depthParallax: return "depthParallax"
        case .localContrast: return "contrast"
        case .tint: return "tint"
        case .fluidSimulation: return "fluidSimulation"
        case .shine: return "shine"
        case .chromaticAberration: return "chromatic"
        case .scroll: return "scroll"
        case .blendGradient: return "blendGradient"
        case .colorKey: return "colorKey"
        case .fishEye: return "fishEye"
        case .edgeDetection: return "edgeDetection"
        case .cursorRipple: return "cursorRipple"
        case .skew: return "skew"
        case .rotate2D: return "rotate2D"
        case .clouds: return "clouds"
        case .fire: return "fire"
        case .glitter: return "glitter"
        case .nitro: return "nitro"
        case .perspective: return "perspective"
        case .reflection: return "reflection"
        case .swing: return "swing"
        case .transform: return "transform"
        case .twirl: return "twirl"
        case .unsupported: return nil
        }
    }

    var mslKind: SceneShaderMSLTranslation.Kind {
        switch self {
        case .genericImage: return .genericImage
        case .blend, .blendGradient: return .blend
        case .waterFlow: return .waterFlow
        case .water, .waterWaves, .waterRipple: return .water
        case .blur, .blurPrecise, .blurRadial, .motionBlur: return .blur
        case .opacity: return .blend
        case .shake: return .shake
        case .vhs: return .vhs
        case .filmGrain: return .vhs
        case .foliage: return .foliage
        case .iris: return .iris
        case .refraction: return .refraction
        case .xray: return .xray
        case .godRays, .lightShafts: return .godRays
        case .caustics: return .caustics
        case .shimmer: return .shimmer
        case .audioBar: return .audioBar
        case .depthParallax: return .depthParallax
        case .localContrast: return .localContrast
        case .tint: return .tint
        case .fluidSimulation: return .fluidSimulation
        case .shine: return .shine
        case .chromaticAberration, .colorKey: return .chromaticAberration
        case .scroll: return .scroll
        case .clouds: return .blend
        case .fire, .glitter, .nitro, .perspective, .reflection, .swing, .transform, .twirl,
            .fishEye, .edgeDetection, .cursorRipple, .skew, .rotate2D:
            return .unsupported
        case .unsupported:
            return .unsupported
        }
    }

    static func classify(shaderName: String, vertexGLSL: String, fragmentGLSL: String)
        -> SceneShaderFamily
    {
        classify(
            name: shaderName,
            source: "\(vertexGLSL)\n\(fragmentGLSL)",
            preferGenericImage: SceneShaderMSLTranslator.isGenericImagePair(
                vertexGLSL: vertexGLSL,
                fragmentGLSL: fragmentGLSL))
    }

    static func classify(name: String, source: String = "", preferGenericImage: Bool = false)
        -> SceneShaderFamily
    {
        if preferGenericImage {
            return .genericImage
        }
        let lowerName = name.lowercased()
        let shaderBase = (lowerName as NSString).deletingPathExtension
            .replacingOccurrences(of: "shaders/", with: "")
        if ["generic", "generic2", "generic3", "generic4", "genericimage", "genericimage2",
            "genericimage3", "genericimage4", "genericparticle", "genericropeparticle"].contains(shaderBase)
        {
            return .genericImage
        }
        let normalizedSource = source.lowercased()
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")

        if lowerName.contains("blendgradient") { return .blendGradient }
        if lowerName.contains("colorkey") { return .colorKey }
        if lowerName.contains("fisheye") { return .fishEye }
        if lowerName.contains("edgedetection") || lowerName.contains("edge_detection") {
            return .edgeDetection
        }
        if lowerName.contains("cursorripple") || lowerName.contains("cursor_ripple") {
            return .cursorRipple
        }
        if lowerName.contains("waterwaves") { return .waterWaves }
        if lowerName.contains("waterripple") { return .waterRipple }
        if lowerName.contains("cloudmotion") || lowerName.contains("clouds") { return .clouds }
        if lowerName.contains("fire") || lowerName.contains("ember") || lowerName.contains("flame") {
            return .fire
        }
        if lowerName.contains("glitter") || lowerName.contains("sparkle") { return .glitter }
        if lowerName.contains("motionblur") || lowerName.contains("motion_blur") {
            return .motionBlur
        }
        if lowerName.contains("filmgrain") || lowerName.contains("film_grain") || lowerName.contains("grain") {
            return .filmGrain
        }
        if lowerName.contains("opacity") || lowerName.contains("empty") { return .opacity }
        if lowerName.contains("skew") { return .skew }
        if lowerName.contains("spin") || lowerName.contains("rotate2d") { return .rotate2D }
        if lowerName.contains("blurprecise") || lowerName.contains("blur_precise") {
            return .blurPrecise
        }
        if lowerName.contains("blurradial") || lowerName.contains("radialblur") {
            return .blurRadial
        }
        if lowerName.contains("nitro") { return .nitro }
        if lowerName.contains("perspective") { return .perspective }
        if lowerName.contains("reflection") || lowerName.contains("mirror") { return .reflection }
        if lowerName.contains("swing") { return .swing }
        if lowerName.contains("transform") { return .transform }
        if lowerName.contains("twirl") { return .twirl }
        if lowerName.contains("blend") { return .blend }
        if lowerName.contains("scroll") { return .scroll }
        if lowerName.contains("waterflow") || lowerName.contains("flow")
            || normalizedSource.contains("flowmap")
        {
            return .waterFlow
        }
        if lowerName.contains("water") || normalizedSource.contains("ripplestrength") {
            return .water
        }
        if lowerName.contains("caustics") { return .caustics }
        if lowerName.contains("shimmer") { return .shimmer }
        if lowerName.contains("audio") { return .audioBar }
        if lowerName.contains("depthparallax") || lowerName.contains("topographic") {
            return .depthParallax
        }
        if lowerName.contains("localcontrast") { return .localContrast }
        if lowerName.contains("fluidsimulation") || lowerName.contains("fluid_simulation") {
            return .fluidSimulation
        }
        if lowerName.contains("shine") { return .shine }
        if lowerName.contains("chromatic") { return .chromaticAberration }
        if lowerName.hasSuffix("/tint") || lowerName == "effects/tint" || lowerName.contains("/tint/") {
            return .tint
        }
        if lowerName.contains("blur") || normalizedSource.contains("gaussian") { return .blur }
        if lowerName.contains("sharpen") { return .blur }
        if lowerName.contains("pulse") { return .blend }
        if lowerName.contains("shake") { return .shake }
        if lowerName.contains("vhs") { return .vhs }
        if lowerName.contains("foliage") || lowerName.contains("leaf")
            || normalizedSource.contains("foliage")
        {
            return .foliage
        }
        if lowerName.contains("iris") || normalizedSource.contains("saccade") { return .iris }
        if lowerName.contains("refract") || lowerName.contains("refraction") {
            return .refraction
        }
        if lowerName.contains("xray") { return .xray }
        if lowerName.contains("god") || lowerName.contains("shaft") || normalizedSource.contains("ray") {
            return .godRays
        }
        return .unsupported
    }
}

enum SceneShaderSupportStatus {
    case nativeMapped(effectType: String)
    case sourceTranslated
    case unsupported(reason: String)
    case missingStage

    var rawValue: String {
        switch self {
        case .nativeMapped:
            return "native_mapped"
        case .sourceTranslated:
            return "source_translated"
        case .unsupported:
            return "unsupported"
        case .missingStage:
            return "missing_stage"
        }
    }

    var diagnostic: String? {
        switch self {
        case .nativeMapped, .sourceTranslated:
            return nil
        case .unsupported(let reason):
            return reason
        case .missingStage:
            return "missing vertex or fragment shader stage"
        }
    }
}

struct SceneShaderMSLTranslation {
    enum Kind: String {
        case genericImage
        case blend
        case waterFlow
        case water
        case blur
        case shake
        case vhs
        case foliage
        case iris
        case refraction
        case xray
        case godRays
        case caustics
        case shimmer
        case audioBar
        case depthParallax
        case localContrast
        case tint
        case fluidSimulation
        case shine
        case chromaticAberration
        case scroll
        case unsupported
        case missingStage
    }

    let kind: Kind
    let vertexSource: String?
    let fragmentSource: String?
    let diagnostics: [String]

    var isTranslatable: Bool {
        kind != .unsupported && kind != .missingStage
    }

    var fingerprint: String {
        [
            kind.rawValue,
            vertexSource ?? "",
            fragmentSource ?? "",
            diagnostics.sorted().joined(separator: ","),
        ].joined(separator: "#")
    }
}

enum SceneShaderMSLTranslator {
    static func translate(
        shaderName: String,
        sourcesByStage: [SceneShaderStage: String]
    ) -> SceneShaderMSLTranslation {
        guard let vertexGLSL = sourcesByStage[.vertex],
            let fragmentGLSL = sourcesByStage[.fragment]
        else {
            return SceneShaderMSLTranslation(
                kind: .missingStage,
                vertexSource: nil,
                fragmentSource: nil,
                diagnostics: ["missing shader stage for GLSL-to-MSL translation"])
        }

        // First milestone: compile-safe passthrough translation for generic image shaders.
        if isGenericImagePair(vertexGLSL: vertexGLSL, fragmentGLSL: fragmentGLSL) {
            let symbol = sanitizedSymbolName(shaderName)
            let msl = genericImageMSL(symbol: symbol)
            return SceneShaderMSLTranslation(
                kind: .genericImage,
                vertexSource: msl.vertex,
                fragmentSource: msl.fragment,
                diagnostics: [])
        }

        let family = SceneShaderFamily.classify(
            shaderName: shaderName,
            vertexGLSL: vertexGLSL,
            fragmentGLSL: fragmentGLSL)
        if family != .unsupported, family.mslKind != .unsupported {
            return SceneShaderMSLTranslation(
                kind: family.mslKind,
                vertexSource: nil,
                fragmentSource: nil,
                diagnostics: [])
        }

        let lowerShaderName = shaderName.lowercased()
        if lowerShaderName.hasPrefix("effects/") || lowerShaderName.contains("/effects/") {
            // Runtime effect shaders can still execute through the CI heuristic path.
            // Keep diagnostics quiet to avoid noisy false negatives when no direct MSL
            // translation exists yet.
            return SceneShaderMSLTranslation(
                kind: .unsupported,
                vertexSource: nil,
                fragmentSource: nil,
                diagnostics: [])
        }

        return SceneShaderMSLTranslation(
            kind: .unsupported,
            vertexSource: nil,
            fragmentSource: nil,
            diagnostics: [])
    }

    static func isGenericImagePair(vertexGLSL: String, fragmentGLSL: String) -> Bool {
        let normalizedVertex = normalize(vertexGLSL)
        let normalizedFragment = normalize(fragmentGLSL)
        let vertexPatternA = normalizedVertex.contains(
            "gl_position=g_modelviewprojectionmatrix*vec4(a_position,1.0);")
        let vertexPatternB =
            normalizedVertex.contains("v_texcoord=a_texcoord;")
            || normalizedVertex.contains("v_texcoord.xy=a_texcoord;")
        let fragmentPattern = normalizedFragment.contains(
            "gl_fragcolor=texture2d(g_texture0,v_texcoord")
        return vertexPatternA && vertexPatternB && fragmentPattern
    }

    private static func genericImageMSL(symbol: String) -> (vertex: String, fragment: String) {
        let vertex = """
            #include <metal_stdlib>
            using namespace metal;

            struct \(symbol)_VertexIn {
                float3 position [[attribute(0)]];
                float2 texCoord [[attribute(1)]];
            };

            struct \(symbol)_VertexOut {
                float4 position [[position]];
                float2 texCoord;
            };

            struct \(symbol)_Uniforms {
                float4x4 modelViewProjectionMatrix;
            };

            vertex \(symbol)_VertexOut \(symbol)_vertex_main(
                \(symbol)_VertexIn in [[stage_in]],
                constant \(symbol)_Uniforms& uniforms [[buffer(0)]])
            {
                \(symbol)_VertexOut out;
                out.position = uniforms.modelViewProjectionMatrix * float4(in.position, 1.0);
                out.texCoord = in.texCoord;
                return out;
            }
            """

        let fragment = """
            #include <metal_stdlib>
            using namespace metal;

            struct \(symbol)_VertexOut {
                float4 position [[position]];
                float2 texCoord;
            };

            fragment float4 \(symbol)_fragment_main(
                \(symbol)_VertexOut in [[stage_in]],
                texture2d<float> texture0 [[texture(0)]],
                sampler textureSampler [[sampler(0)]])
            {
                return texture0.sample(textureSampler, in.texCoord);
            }
            """

        return (vertex: vertex, fragment: fragment)
    }

    private static func normalize(_ source: String) -> String {
        source
            .lowercased()
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\t", with: "")
    }

    private static func sanitizedSymbolName(_ shaderName: String) -> String {
        let cleaned =
            shaderName
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: ".", with: "_")
            .lowercased()
        let filtered = cleaned.unicodeScalars.map { scalar -> String in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "_" ? String(scalar) : "_"
        }.joined()
        if filtered.first?.isNumber == true {
            return "shader_\(filtered)"
        }
        return filtered.isEmpty ? "shader_runtime" : filtered
    }

}

enum SceneShaderPreprocessor {
    static func preprocess(
        bundle: SceneShaderSourceBundle,
        combos: [String: SceneJSONValue],
        headerLookup: @escaping (_ includeName: String, _ shaderPath: String) -> String?
    ) -> SceneShaderPreprocessResult {
        var sourcesByStage: [SceneShaderStage: String] = [:]
        var diagnostics: [String] = []
        var effectiveCombos = comboDefaults(in: bundle)
        for (name, value) in combos {
            if let existing = effectiveCombos.keys.first(where: {
                $0.caseInsensitiveCompare(name) == .orderedSame
            }) {
                effectiveCombos[existing] = value
            } else {
                // Material JSON keys are normalized for lookup, but GLSL macros
                // are case-sensitive. A lowercase MASK alias replaces local
                // variables named `mask` and makes valid shaders fail to compile.
                effectiveCombos[name.uppercased()] = value
            }
        }
        let normalizedCombos = Dictionary(
            uniqueKeysWithValues: effectiveCombos.map { ($0.key.lowercased(), $0.value) })

        for file in bundle.files {
            let result = preprocessFile(
                source: file.source,
                stage: file.stage,
                shaderPath: file.path,
                combos: normalizedCombos,
                headerLookup: headerLookup,
                includeStack: [])
            let comboDefines = effectiveCombos
                .filter { !sourceDefinesMacro($0.key, source: result.source) }
                .sorted { $0.key < $1.key }
                .map { "#define \($0.key) \(comboScalar($0.value))" }
                .joined(separator: "\n")
            sourcesByStage[file.stage] = comboDefines.isEmpty
                ? result.source : comboDefines + "\n" + result.source
            diagnostics.append(contentsOf: result.diagnostics)
        }

        let reflection = SceneShaderReflection.build(from: sourcesByStage, diagnostics: diagnostics)
        return SceneShaderPreprocessResult(
            sourcesByStage: sourcesByStage,
            reflection: reflection,
            diagnostics: Array(Set(diagnostics)).sorted())
    }

    private static func comboDefaults(in bundle: SceneShaderSourceBundle)
        -> [String: SceneJSONValue]
    {
        var defaults: [String: SceneJSONValue] = [:]
        guard let regex = try? NSRegularExpression(
            pattern: #"\[COMBO\]\s*(\{[^\r\n]+\})"#) else { return defaults }
        for file in bundle.files {
            let range = NSRange(file.source.startIndex..<file.source.endIndex, in: file.source)
            for match in regex.matches(in: file.source, range: range) {
                guard let jsonRange = Range(match.range(at: 1), in: file.source),
                      let data = String(file.source[jsonRange]).data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let name = object["combo"] as? String,
                      let rawDefault = object["default"],
                      let value = sceneJSONValue(from: rawDefault) else { continue }
                defaults[name] = value
            }
        }
        return defaults
    }

    private static func sceneJSONValue(from value: Any) -> SceneJSONValue? {
        switch value {
        case let value as Bool: return .bool(value)
        case let value as NSNumber: return .double(value.doubleValue)
        case let value as String: return .string(value)
        default: return nil
        }
    }

    private static func sourceDefinesMacro(_ name: String, source: String) -> Bool {
        let pattern = #"(?m)^\s*#define\s+"#
            + NSRegularExpression.escapedPattern(for: name) + #"(?:\s|\()"#
        return source.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func preprocessFile(
        source: String,
        stage: SceneShaderStage,
        shaderPath: String,
        combos: [String: SceneJSONValue],
        headerLookup: @escaping (_ includeName: String, _ shaderPath: String) -> String?,
        includeStack: [String]
    ) -> (source: String, diagnostics: [String]) {
        var diagnostics: [String] = []
        var defines = Dictionary(
            uniqueKeysWithValues: combos.map { ($0.key.lowercased(), comboScalar($0.value)) })
        var output: [String] = []
        var stateStack: [ConditionalState] = []

        for rawLine in source.split(whereSeparator: \.isNewline).map(String.init) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)

            if let includeName = includeName(in: line) {
                guard currentBranchIsActive(stateStack) else { continue }
                if includeStack.contains(includeName.lowercased()) {
                    diagnostics.append("recursive include: \(includeName) from \(shaderPath)")
                    continue
                }
                guard let includeSource = headerLookup(includeName, shaderPath) else {
                    diagnostics.append("missing include: \(includeName) from \(shaderPath)")
                    continue
                }
                let includeResult = preprocessFile(
                    source: includeSource,
                    stage: stage,
                    shaderPath: includeName,
                    combos: combos,
                    headerLookup: headerLookup,
                    includeStack: includeStack + [includeName.lowercased()])
                output.append(includeResult.source)
                diagnostics.append(contentsOf: includeResult.diagnostics)
                continue
            }

            if let directive = conditionalDirective(in: line) {
                switch directive {
                case .ifValue(let expression):
                    let parentActive = currentBranchIsActive(stateStack)
                    let result = evaluate(expression: expression, defines: defines)
                    stateStack.append(
                        ConditionalState(
                            parentActive: parentActive, branchSatisfied: result,
                            branchActive: result && parentActive))
                case .ifdef(let name):
                    let parentActive = currentBranchIsActive(stateStack)
                    let result = defines[name.lowercased()] != nil
                    stateStack.append(
                        ConditionalState(
                            parentActive: parentActive, branchSatisfied: result,
                            branchActive: result && parentActive))
                case .ifndef(let name):
                    let parentActive = currentBranchIsActive(stateStack)
                    let result = defines[name.lowercased()] == nil
                    stateStack.append(
                        ConditionalState(
                            parentActive: parentActive, branchSatisfied: result,
                            branchActive: result && parentActive))
                case .elif(let expression):
                    guard var state = stateStack.popLast() else { continue }
                    let result =
                        !state.branchSatisfied && state.parentActive
                        && evaluate(expression: expression, defines: defines)
                    state.branchSatisfied = state.branchSatisfied || result
                    state.branchActive = result
                    stateStack.append(state)
                case .else:
                    guard var state = stateStack.popLast() else { continue }
                    let result = state.parentActive && !state.branchSatisfied
                    state.branchSatisfied = true
                    state.branchActive = result
                    stateStack.append(state)
                case .endif:
                    _ = stateStack.popLast()
                case .define(let name, let value):
                    guard currentBranchIsActive(stateStack) else { continue }
                    defines[name.lowercased()] = evaluateScalar(value, defines: defines)
                    // Keep active GLSL definitions in the flattened source. Wallpaper Engine
                    // headers use function-like macros (notably the four-argument
                    // BlendOpacity macro), and dropping them changes shader semantics.
                    output.append(rawLine)
                case .undef(let name):
                    guard currentBranchIsActive(stateStack) else { continue }
                    defines.removeValue(forKey: name.lowercased())
                    output.append(rawLine)
                }
                continue
            }

            guard currentBranchIsActive(stateStack) else { continue }
            output.append(rawLine)
        }

        if !stateStack.isEmpty {
            diagnostics.append("unterminated conditional block in \(shaderPath)")
        }

        return (output.joined(separator: "\n"), diagnostics)
    }

    private static func includeName(in line: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"^#include\s+["<]([^">]+)[">]"#),
            let match = regex.firstMatch(
                in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)),
            let range = Range(match.range(at: 1), in: line)
        else {
            return nil
        }
        return String(line[range])
    }

    private static func conditionalDirective(in line: String) -> ConditionalDirective? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let withoutHash = String(trimmed.dropFirst()).trimmingCharacters(
            in: .whitespacesAndNewlines)
        let pieces = withoutHash.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard let directiveToken = pieces.first else { return nil }
        let directive = directiveToken.lowercased()
        let rawRemainder = pieces.count > 1 ? String(pieces[1]) : ""
        let remainder =
            rawRemainder.components(separatedBy: "//").first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        switch directive {
        case "ifdef":
            return .ifdef(remainder)
        case "ifndef":
            return .ifndef(remainder)
        case "if":
            return .ifValue(remainder)
        case "elif":
            return .elif(remainder)
        case "else":
            return .else
        case "endif":
            return .endif
        case "define":
            let defineParts = remainder.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            let name = defineParts.first.map(String.init) ?? ""
            let value = defineParts.count > 1 ? String(defineParts[1]) : "1"
            return .define(name, value)
        case "undef":
            return .undef(remainder)
        default:
            return nil
        }
    }

    private static func currentBranchIsActive(_ states: [ConditionalState]) -> Bool {
        states.allSatisfy(\.branchActive)
    }

    private static func evaluate(expression: String, defines: [String: Int]) -> Bool {
        let expressionWithoutComment = expression.components(separatedBy: "//").first ?? expression
        let normalized =
            expressionWithoutComment
            .trimmingCharacters(
                in: CharacterSet.whitespacesAndNewlines.union(
                    CharacterSet(charactersIn: ";")))
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .lowercased()
        if normalized.isEmpty {
            return false
        }
        if normalized == "1" || normalized == "true" {
            return true
        }
        if normalized == "0" || normalized == "false" {
            return false
        }
        if normalized.hasPrefix("defined") {
            let name = normalized
                .replacingOccurrences(of: "defined", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: "() "))
            return defines[name] != nil
        }
        if normalized.hasPrefix("!") {
            return !evaluate(expression: String(normalized.dropFirst()), defines: defines)
        }
        if normalized.contains("||") {
            return normalized.components(separatedBy: "||").contains {
                evaluate(expression: $0, defines: defines)
            }
        }
        if normalized.contains("&&") {
            return normalized.components(separatedBy: "&&").allSatisfy {
                evaluate(expression: $0, defines: defines)
            }
        }
        for comparison in ["==", "!=", ">=", "<=", ">", "<"] {
            let pieces = normalized.components(separatedBy: comparison)
            if pieces.count == 2 {
                let lhs = evaluateScalar(pieces[0], defines: defines)
                let rhs = evaluateScalar(pieces[1], defines: defines)
                switch comparison {
                case "==": return lhs == rhs
                case "!=": return lhs != rhs
                case ">=": return lhs >= rhs
                case "<=": return lhs <= rhs
                case ">": return lhs > rhs
                default: return lhs < rhs
                }
            }
        }
        return evaluateScalar(normalized, defines: defines) != 0
    }

    private static func evaluateScalar(_ token: String, defines: [String: Int]) -> Int {
        let trimmed = token.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "()")))
        if let numeric = Int(trimmed) {
            return numeric
        }
        if let numeric = Double(trimmed) {
            return Int(numeric)
        }
        return defines[trimmed.lowercased()] ?? 0
    }

    private static func comboScalar(_ value: SceneJSONValue) -> Int {
        switch value {
        case .bool(let boolValue):
            return boolValue ? 1 : 0
        case .double(let number):
            return Int(number)
        case .string(let rawValue):
            let stringValue = rawValue.lowercased()
            if let integer = Int(stringValue) { return integer }
            return ["", "0", "false", "off", "disabled", "none"].contains(stringValue)
                ? 0 : 1
        case .object(let values):
            return values["value"].map(comboScalar) ?? 0
        case .array(let values):
            return values.first.map(comboScalar) ?? 0
        case .null:
            return 0
        }
    }

    private struct ConditionalState {
        let parentActive: Bool
        var branchSatisfied: Bool
        var branchActive: Bool
    }

    private enum ConditionalDirective {
        case ifValue(String)
        case ifdef(String)
        case ifndef(String)
        case elif(String)
        case `else`
        case endif
        case define(String, String)
        case undef(String)
    }
}

enum SceneShaderInterfaceLinker {
    private struct Declaration {
        let direction: String
        let type: String
        let name: String
        let arrayLength: Int
    }

    static func link(vertex: String, fragment: String) -> (vertex: String, fragment: String) {
        var linkedVertex = vertex
            .replacingOccurrences(
                of: #"(?m)^\s*varying\s+"#,
                with: "out ",
                options: .regularExpression)
            .replacingOccurrences(
                of: #"(?m)^\s*attribute\s+"#,
                with: "in ",
                options: .regularExpression)
        var linkedFragment = fragment.replacingOccurrences(
            of: #"(?m)^\s*varying\s+"#,
            with: "in ",
            options: .regularExpression)
        (linkedVertex, linkedFragment) = compactPackedVaryingArrays(
            vertex: linkedVertex,
            fragment: linkedFragment)
        let vertexDeclarations = declarations(in: linkedVertex)
        let fragmentDeclarations = declarations(in: linkedFragment)
        let fragmentInputs = fragmentDeclarations.filter { $0.direction == "in" }

        var locations: [String: Int] = [:]
        var nextLocation = 0
        for declaration in fragmentInputs {
            locations[declaration.name] = nextLocation
            nextLocation += declaration.arrayLength
        }

        for declaration in fragmentInputs {
            let location = locations[declaration.name] ?? 0
            linkedFragment = assignLocation(
                location,
                to: declaration,
                in: linkedFragment)
            if let vertexOutput = vertexDeclarations.first(where: {
                $0.direction == "out" && $0.name == declaration.name
            }) {
                linkedVertex = assignLocation(location, to: vertexOutput, in: linkedVertex)
                if vertexOutput.type != declaration.type {
                    linkedFragment = replaceType(
                        declaration.type,
                        with: vertexOutput.type,
                        for: declaration,
                        in: linkedFragment)
                }
            } else {
                let suffix = declaration.arrayLength > 1 ? "[\(declaration.arrayLength)]" : ""
                linkedVertex = "layout(location = \(location)) out \(declaration.type) \(declaration.name)\(suffix);\n"
                    + linkedVertex
                linkedVertex = initializeMissingOutput(declaration, in: linkedVertex)
            }
        }

        for declaration in vertexDeclarations where declaration.direction == "out"
            && locations[declaration.name] == nil
        {
            linkedVertex = assignLocation(nextLocation, to: declaration, in: linkedVertex)
            nextLocation += declaration.arrayLength
        }

        var vertexInputLocation = 0
        for declaration in vertexDeclarations where declaration.direction == "in" {
            linkedVertex = assignLocation(
                vertexInputLocation,
                to: declaration,
                in: linkedVertex)
            vertexInputLocation += declaration.arrayLength
        }
        var fragmentOutputLocation = 0
        for declaration in fragmentDeclarations where declaration.direction == "out" {
            linkedFragment = assignLocation(
                fragmentOutputLocation,
                to: declaration,
                in: linkedFragment)
            fragmentOutputLocation += declaration.arrayLength
        }
        return (linkedVertex, linkedFragment)
    }

    private static func compactPackedVaryingArrays(
        vertex: String,
        fragment: String
    ) -> (String, String) {
        let pattern = #"(?m)^\s*out\s+vec4\s+([A-Za-z_]\w*)\s*\[\s*([A-Za-z_]\w*|\d+)\s*\]\s*;"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return (vertex, fragment)
        }
        let defines = numericDefines(in: vertex)
        var linkedVertex = vertex
        var linkedFragment = fragment
        for match in regex.matches(
            in: vertex,
            range: NSRange(vertex.startIndex..<vertex.endIndex, in: vertex))
        {
            guard let nameRange = Range(match.range(at: 1), in: vertex),
                let extentRange = Range(match.range(at: 2), in: vertex)
            else { continue }
            let name = String(vertex[nameRange])
            let rawExtent = String(vertex[extentRange])
            guard let extent = Int(rawExtent) ?? defines[rawExtent],
                vertex.range(
                    of: #"\b"# + NSRegularExpression.escapedPattern(for: name)
                        + #"\s*\[[^\]]*(?:/\s*(?:u?int\s*\(\s*4\s*\)|4)|>>\s*(?:u?int\s*\(\s*2\s*\)|2))\s*\]"#,
                    options: .regularExpression) != nil
            else { continue }
            let packedExtent = max(1, (extent + 3) / 4)
            let declarationPattern = #"(?m)(\b(?:in|out)\s+vec4\s+"#
                + NSRegularExpression.escapedPattern(for: name)
                + #"\s*)\[\s*(?:[A-Za-z_]\w*|\d+)\s*\]"#
            linkedVertex = linkedVertex.replacingOccurrences(
                of: declarationPattern,
                with: "$1[\(packedExtent)]",
                options: .regularExpression)
            linkedFragment = linkedFragment.replacingOccurrences(
                of: declarationPattern,
                with: "$1[\(packedExtent)]",
                options: .regularExpression)
        }
        return (linkedVertex, linkedFragment)
    }

    private static func numericDefines(in source: String) -> [String: Int] {
        let pattern = #"(?m)^\s*#define\s+([A-Za-z_]\w*)\s+(\d+)\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [:] }
        var values: [String: Int] = [:]
        for match in regex.matches(
            in: source,
            range: NSRange(source.startIndex..<source.endIndex, in: source))
        {
            guard let nameRange = Range(match.range(at: 1), in: source),
                let valueRange = Range(match.range(at: 2), in: source),
                let value = Int(source[valueRange])
            else { continue }
            values[String(source[nameRange])] = value
        }
        return values
    }

    private static func declarations(in source: String) -> [Declaration] {
        let pattern = #"(?m)^\s*(?:layout\s*\([^\n;]+\)\s*)?(in|out)\s+([A-Za-z_]\w*)\s+([A-Za-z_]\w*)(?:\s*\[\s*(\d+)\s*\])?\s*;"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(
            in: source,
            range: NSRange(source.startIndex..<source.endIndex, in: source)
        ).compactMap { match in
            guard let directionRange = Range(match.range(at: 1), in: source),
                let typeRange = Range(match.range(at: 2), in: source),
                let nameRange = Range(match.range(at: 3), in: source)
            else { return nil }
            let count = Range(match.range(at: 4), in: source)
                .flatMap { Int(source[$0]) } ?? 1
            return Declaration(
                direction: String(source[directionRange]),
                type: String(source[typeRange]),
                name: String(source[nameRange]),
                arrayLength: count)
        }
    }

    private static func assignLocation(
        _ location: Int,
        to declaration: Declaration,
        in source: String
    ) -> String {
        let name = NSRegularExpression.escapedPattern(for: declaration.name)
        let pattern = #"(?m)^\s*(?:layout\s*\([^\n;]+\)\s*)?"#
            + declaration.direction + #"\s+([A-Za-z_]\w*)\s+"# + name
            + #"(\s*\[\s*\d+\s*\])?\s*;"#
        return source.replacingOccurrences(
            of: pattern,
            with: "layout(location = \(location)) \(declaration.direction) $1 \(declaration.name)$2;",
            options: .regularExpression)
    }

    private static func initializeMissingOutput(
        _ declaration: Declaration,
        in source: String
    ) -> String {
        guard declaration.arrayLength == 1 else { return source }
        let initializer = "\(declaration.name) = \(declaration.type)(0);"
        return source.replacingOccurrences(
            of: #"\bvoid\s+main\s*\(\s*\)\s*\{"#,
            with: "$0\n    \(initializer)",
            options: .regularExpression,
            range: source.startIndex..<source.endIndex)
    }

    private static func replaceType(
        _ oldType: String,
        with newType: String,
        for declaration: Declaration,
        in source: String
    ) -> String {
        let name = NSRegularExpression.escapedPattern(for: declaration.name)
        let pattern = #"(?m)(^\s*(?:layout\s*\([^\n;]+\)\s*)?"#
            + declaration.direction + #"\s+)"#
            + NSRegularExpression.escapedPattern(for: oldType)
            + #"(\s+"# + name + #"(?:\s*\[\s*\d+\s*\])?\s*;)"#
        return source.replacingOccurrences(
            of: pattern,
            with: "$1\(newType)$2",
            options: .regularExpression)
    }
}

enum SceneShaderPassInput: Hashable {
    case previous
    case target(String)

    var cacheDescription: String {
        switch self {
        case .previous:
            return "previous"
        case .target(let name):
            return "target:\(name.lowercased())"
        }
    }
}

enum SceneShaderPassBlend: String, Hashable {
    case opaque
    case translucent
    case additive
    case multiply
    case screen
}

struct SceneShaderRuntimePass {
    let index: Int
    let materialPath: String
    let shaderName: String
    let blendMode: BlendMode
    let blendOperation: SceneShaderPassBlend
    let outputTarget: String?
    let outputBuffer: SceneEffectBuffer
    let inputBindings: [Int: SceneShaderPassInput]
    let sourceBundle: SceneShaderSourceBundle
    let preprocessedSources: [SceneShaderStage: String]
    let reflection: SceneShaderReflection
    let mslTranslation: SceneShaderMSLTranslation
    let compiledVertex: WallpaperShaderCompileResult?
    let compiledFragment: WallpaperShaderCompileResult?
    let uniformLayout: SceneShaderUniformLayout
    let uniformBindings: SceneShaderUniformBindings
    let samplerBindings: [SceneShaderSamplerBinding]
    let combos: [String: SceneJSONValue]
    let constants: [String: SceneJSONValue]
    let rawTextureReferences: [Int: String]
    let resolvedTexturePaths: [Int: String]
    let textureContentsByIndex: [Int: SceneEffectTextureContent]
    var textureFlagsByIndex: [Int: UInt32] = [:]
    /// Slots the engine fills, such as `$mediaThumbnail`.
    var systemTextures: [Int: String] = [:]

    var isExecutableCandidate: Bool {
        preprocessedSources[.vertex] != nil
            && preprocessedSources[.fragment] != nil
    }

    var shaderFamily: SceneShaderFamily {
        guard let vertexSource = preprocessedSources[.vertex],
            let fragmentSource = preprocessedSources[.fragment]
        else {
            return .unsupported
        }
        return SceneShaderFamily.classify(
            shaderName: shaderName,
            vertexGLSL: vertexSource,
            fragmentGLSL: fragmentSource)
    }

    var supportStatus: SceneShaderSupportStatus {
        if !isExecutableCandidate {
            return .missingStage
        }
        if mslTranslation.vertexSource != nil && mslTranslation.fragmentSource != nil {
            return .sourceTranslated
        }
        if let diagnostic = baseDiagnostics.first(where: { $0.localizedCaseInsensitiveContains("missing") }) {
            return .unsupported(reason: diagnostic)
        }
        return shaderFamily.supportStatus
    }

    private var baseDiagnostics: [String] {
        Array(
            Set(
                reflection.diagnostics
                    + uniformLayout.diagnostics
                    + uniformBindings.diagnostics
                    + mslTranslation.diagnostics)
        )
        .sorted()
    }

    var diagnostics: [String] {
        var allDiagnostics = baseDiagnostics
        if let supportDiagnostic = supportStatus.diagnostic,
            !allDiagnostics.contains(supportDiagnostic)
        {
            allDiagnostics.append(supportDiagnostic)
        }
        return allDiagnostics.sorted()
    }

    var cacheKey: String {
        let textureFingerprint =
            resolvedTexturePaths
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value.lowercased())" }
            .joined(separator: ",")
        let rawTextureFingerprint =
            rawTextureReferences
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value.lowercased())" }
            .joined(separator: ",")
        let sourceFingerprint = sourceBundle.files
            .sorted { $0.path < $1.path }
            .map { "\($0.stage.rawValue):\($0.path.lowercased())" }
            .joined(separator: ",")
        let graphFingerprint = inputBindings
            .sorted { $0.key < $1.key }
            .map { "\($0.key):\($0.value.cacheDescription)" }
            .joined(separator: ",")
        return [
            "material=\(materialPath.lowercased())",
            "shader=\(shaderName.lowercased())",
            "blend=\(blendOperation.rawValue)",
            "output=\(outputTarget?.lowercased() ?? "final")@\(outputBuffer.scale),\(outputBuffer.fit ?? 0),\(outputBuffer.format ?? "")",
            "inputs=\(graphFingerprint)",
            "sources=\(sourceFingerprint)",
            "reflection=\(reflection.fingerprint)",
            "translation=\(mslTranslation.fingerprint)",
            "uniformLayout=\(uniformLayout.fingerprint)",
            "uniformBindings=\(uniformBindings.fingerprint)",
            "samplers=\(samplerBindings.map(\.fingerprint).joined(separator: ","))",
            "combos=\(combos.stableSceneDescription)",
            "constants=\(constants.stableSceneDescription)",
            "rawTextures=\(rawTextureFingerprint)",
            "textures=\(textureFingerprint)",
        ].joined(separator: "|")
    }
}

enum SceneBuiltinShaderHeaders {
    static func source(named includeName: String) -> String? {
        let normalized = normalizeName(includeName)
        if let source = sources[normalized] {
            return source
        }
        let base = normalizeName((normalized as NSString).deletingPathExtension)
        return sources[base] ?? sources["\(base).h"] ?? sources["\(base).glsl"]
    }

    private static let sources: [String: String] = [
        "common.h": """
        #define M_PI 3.14159265359
        #define M_PI_HALF 1.57079632679
        #define M_PI_2 6.28318530718
        #define SQRT_2 1.41421356237
        #define SQRT_3 1.73205080757
        #define CAST2(x) vec2(x)
        #define CAST3(x) vec3(x)
        #define CAST4(x) vec4(x)
        #define CAST3X3(x) mat3(x)
        vec2 rotateVec2(vec2 value, float angle) {
            float s = sin(angle);
            float c = cos(angle);
            return vec2(value.x * c - value.y * s, value.x * s + value.y * c);
        }
        vec2 rotateVec2(vec4 value, float angle) {
            return rotateVec2(value.xy, angle);
        }
        """,
        "common_blending.h": """
        #define BlendLinearDodge(base, blend) min((base) + (blend), 1.0)
        #define BlendOpacity(base, blend, blendFunction, opacity) mix((base), blendFunction((base), (blend)), clamp((opacity), 0.0, 1.0))
        vec3 ContrastSaturationBrightness(vec3 color, float brightness, float saturation, float contrast) {
            const vec3 luminance = vec3(0.2125, 0.7154, 0.0721);
            vec3 brightened = color * brightness;
            vec3 intensity = vec3(dot(brightened, luminance));
            vec3 saturated = mix(intensity, brightened, saturation);
            return mix(vec3(0.5), saturated, contrast);
        }
        vec3 ApplyBlending(int mode, vec3 base, vec3 overlay, float alpha) {
            return mix(base, overlay, clamp(alpha, 0.0, 1.0));
        }
        vec4 ApplyBlending(int mode, vec4 base, vec4 overlay, float alpha) {
            return mix(base, overlay, clamp(alpha, 0.0, 1.0));
        }
        """,
        "common_composite.h": """
        #define ApplyCompositeOffset(uv, resolution) (uv)
        #define ApplyComposite(base, overlay) (overlay)
        """,
        "common_fragment.h": """
        vec4 texSample2D(sampler2D image, vec2 uv) {
            return texture2D(image, uv);
        }
        vec4 texSample2DLod(sampler2D image, vec2 uv, float lod) {
            return textureLod(image, uv, lod);
        }
        vec3 DecompressNormal(vec4 normal) {
            normal.xy = normal.wy * 2.0 - vec2(0.965, 1.0);
            normal.z = sqrt(clamp(1.0 - dot(normal.xy, normal.xy), 0.0, 1.0));
            return normal.xyz;
        }
        vec4 DecompressNormalWithMask(vec4 normal) {
            float mask = normal.x;
            vec3 unpacked = DecompressNormal(normal);
            return vec4(unpacked, mask);
        }
        float greyscale(vec3 color) {
            return dot(color, vec3(0.2126, 0.7152, 0.0722));
        }
        """,
        "common_vertex.h": """
        vec4 mul(vec4 value, mat4 matrix) {
            return matrix * value;
        }
        """,
        "common_blur.h": """
        #define blur13a(uv, offset) texSample2D(g_Texture0, (uv))
        #define blur7a(uv, offset) texSample2D(g_Texture0, (uv))
        #define blur3a(uv, offset) texSample2D(g_Texture0, (uv))
        vec2 wallpaperSiliconBlurRotate(vec2 value, float angle) {
            vec2 cs = vec2(cos(angle), sin(angle));
            return vec2(
                value.x * cs.x - value.y * cs.y,
                value.x * cs.y + value.y * cs.x);
        }
        vec4 wallpaperSiliconBlurRadialSample(
            sampler2D source,
            vec2 uv,
            vec2 center,
            float amount,
            float offset
        ) {
            vec2 delta = uv - center;
            vec2 rotated = wallpaperSiliconBlurRotate(delta, offset * amount * 0.025);
            return texSample2D(source, center + rotated);
        }
        vec4 wallpaperSiliconBlurRadial13a(
            sampler2D source, vec2 uv, vec2 center, float amount
        ) {
            return texSample2D(source, uv) * 0.1976406529
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, 1.4091998771) * 0.2959855056
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, -1.4091998771) * 0.2959855056
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, 3.2979348080) * 0.0935333620
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, -3.2979348080) * 0.0935333620
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, 5.2062900777) * 0.0116608060
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, -5.2062900777) * 0.0116608060;
        }
        vec4 wallpaperSiliconBlurRadial7a(
            sampler2D source, vec2 uv, vec2 center, float amount
        ) {
            return wallpaperSiliconBlurRadialSample(source, uv, center, amount, 2.3515644035) * 0.2028175528
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, 0.4694337797) * 0.4044856615
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, -1.4091998771) * 0.3213933537
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, -3.0) * 0.0713034320;
        }
        vec4 wallpaperSiliconBlurRadial3a(
            sampler2D source, vec2 uv, vec2 center, float amount
        ) {
            return texSample2D(source, uv) * 0.5
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, 1.0) * 0.25
                + wallpaperSiliconBlurRadialSample(source, uv, center, amount, -1.0) * 0.25;
        }
        #define blurRadial13a(uv, center, amount) wallpaperSiliconBlurRadial13a(g_Texture0, (uv), (center), (amount))
        #define blurRadial7a(uv, center, amount) wallpaperSiliconBlurRadial7a(g_Texture0, (uv), (center), (amount))
        #define blurRadial3a(uv, center, amount) wallpaperSiliconBlurRadial3a(g_Texture0, (uv), (center), (amount))
        """,
        "common_fog.h": "",
        "common_foliage.h": "",
        "common_particles.h": "",
        "common_perspective.h": """
        mat3 squareToQuad(vec2 p0, vec2 p1, vec2 p2, vec2 p3) {
            return mat3(
                vec3(p1 - p0, 0.0),
                vec3(p3 - p0, 0.0),
                vec3(p0, 1.0));
        }
        """,
        "common_pbr.h": "",
        "common_pbr_2.h": """
        vec3 rgb2hsv(vec3 c) {
            vec4 K = vec4(0.0, -0.3333333333, 0.6666666667, -1.0);
            vec4 p = mix(vec4(c.bg, K.wz), vec4(c.gb, K.xy), step(c.b, c.g));
            vec4 q = mix(vec4(p.xyw, c.r), vec4(c.r, p.yzx), step(p.x, c.r));
            float d = q.x - min(q.w, q.y);
            return vec3(abs(q.z + (q.w - q.y) / (6.0 * d + 1e-10)), d / (q.x + 1e-10), q.x);
        }
        vec3 hsv2rgb(vec3 c) {
            vec3 p = abs(fract(c.xxx + vec3(0.0, 0.6666666667, 0.3333333333)) * 6.0 - 3.0);
            return c.z * mix(vec3(1.0), clamp(p - 1.0, 0.0, 1.0), c.y);
        }
        """,
    ]

    private static func normalizeName(_ value: String) -> String {
        value.replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }
}

@MainActor
struct SceneWallpaperPlayerView: View {
    let project: WallpaperProject
    let muted: Bool
    let showDebugUI: Bool
    let providedScriptRuntime: SceneScriptRuntime?
    let displayID: String?

    @StateObject private var model = SceneWallpaperModel()
    @StateObject private var ownedScriptRuntime = SceneScriptRuntime()
    @StateObject private var effectTimingProfiler = SceneEffectTimingProfiler()
    @StateObject private var frameTimingProfiler = SceneFrameTimingProfiler()
    @ObservedObject private var playbackPolicy = WallpaperPlaybackPolicyController.shared
    @Binding private var showsOptions: Bool
    @AppStorage("scenePreviewShowsDiagnostics") private var showsDiagnostics = false
    @AppStorage("sceneRenderShowBaseContent") private var showBaseContent = true
    @AppStorage("sceneRenderShowEffectOverlays") private var showEffectOverlays = true
    @AppStorage("sceneRenderShowParticles") private var showParticles = true
    @AppStorage("sceneRenderShowHoverInspector") private var showHoverInspector = false
    @AppStorage("sceneRenderShowLayerLab") private var showLayerLab = false
    @AppStorage("sceneRenderLayerLabTargetID") private var layerLabTargetID = ""
    @AppStorage("sceneRenderLayerLabEffectIndex") private var layerLabEffectIndex = 0
    @AppStorage("sceneRenderForceNormalBlend") private var forceNormalBlend = false
    @AppStorage("sceneRenderOverlayStrength") private var overlayStrength = 0.4
    @AppStorage("sceneRenderRayBlur") private var rayBlur = 0.5
    @AppStorage("sceneRenderCursorParallaxStrength") private var cursorParallaxStrength = 1.0
    @AppStorage("sceneRenderColorAdjustmentStrength") private var colorAdjustmentStrength = 0.35
    @AppStorage("sceneRenderTextScale") private var textScale = 1.0
    @AppStorage("sceneRenderPlaybackSpeed") private var playbackSpeed = 1.0
    @AppStorage("sceneRenderEnableDirectMetalShake") private var enableDirectMetalShake = true
    @AppStorage("sceneRenderDirectMetalAnimationRate") private var directMetalAnimationRate = 0.45
    @AppStorage("sceneRenderWallpaperFPS") private var wallpaperFPS = 60.0
    @AppStorage("sceneRenderWallpaperSchemeColor") private var wallpaperSchemeColorRaw = "0.12 0.08 1.0"
    @AppStorage("sceneRenderWallpaperScaleMode") private var wallpaperScaleModeRaw =
        SceneWallpaperScaleMode.cover.rawValue
    @AppStorage("sceneRenderWallpaperPosition") private var wallpaperPosition = 50.0
    @AppStorage("sceneRenderWallpaperVerticalPosition") private var wallpaperVerticalPosition = 50.0
    @AppStorage("sceneRenderWallpaperFlipHorizontally") private var wallpaperFlipHorizontally = false
    @AppStorage("sceneRenderWallpaperImageFilter") private var wallpaperImageFilterRaw =
        SceneWallpaperImageFilter.none.rawValue
    @AppStorage("sceneRenderWallpaperShowColorOptions") private var wallpaperShowColorOptions = false
#if DEBUG
    @AppStorage("WallpaperSilicon.debug.useLegacySceneRenderer") private var useLegacySceneRenderer = false
#endif
    @AppStorage(DefaultWallpaperAssetSettings.defaultsKey) private var defaultAssetRootPath = ""
    @AppStorage("sceneRenderTextureSelectionMode") private var textureSelectionModeRaw =
        SceneTextureSelectionMode.automatic.rawValue
    @State private var audioSettings = SceneAudioSettings()

    private func intBinding(_ key: String, global: Binding<Int>) -> Binding<Int> {
        Binding(
            get: {
                if let id = displayID,
                   let raw = WallpaperDisplaySettings.shared.double(forKey: key, displayID: id) {
                    return Int(raw)
                }
                return global.wrappedValue
            },
            set: { new in
                if let id = displayID {
                    WallpaperDisplaySettings.shared.setDouble(Double(new), forKey: key, displayID: id)
                } else {
                    global.wrappedValue = new
                }
            })
    }

    init(
        project: WallpaperProject, muted: Bool, showDebugUI: Bool = true,
        scriptRuntime: SceneScriptRuntime? = nil,
        displayID: String? = nil,
        showsOptions: Binding<Bool> = .constant(false)
    ) {
        _showsOptions = showsOptions
        self.project = project
        self.muted = muted
        self.showDebugUI = showDebugUI
        self.providedScriptRuntime = scriptRuntime
        self.displayID = displayID
    }

    // Per-display value helpers — prefer per-display storage when available,
    // otherwise fall back to the global AppStorage-backed value.
    private func boolValue(_ key: String, global: Bool) -> Bool {
        if let id = displayID, let v = WallpaperDisplaySettings.shared.bool(forKey: key, displayID: id) { return v }
        return global
    }

    private func doubleValue(_ key: String, global: Double) -> Double {
        if let id = displayID, let v = WallpaperDisplaySettings.shared.double(forKey: key, displayID: id) { return v }
        return global
    }

    private func stringValue(_ key: String, global: String) -> String {
        if let id = displayID, let v = WallpaperDisplaySettings.shared.string(forKey: key, displayID: id) { return v }
        return global
    }

    private func boolBinding(_ key: String, global: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { self.boolValue(key, global: global.wrappedValue) },
            set: { new in
                if let id = self.displayID {
                    WallpaperDisplaySettings.shared.setBool(new, forKey: key, displayID: id)
                } else {
                    global.wrappedValue = new
                }
            })
    }

    private func doubleBinding(_ key: String, global: Binding<Double>) -> Binding<Double> {
        Binding(
            get: { self.doubleValue(key, global: global.wrappedValue) },
            set: { new in
                if let id = self.displayID {
                    WallpaperDisplaySettings.shared.setDouble(new, forKey: key, displayID: id)
                } else {
                    global.wrappedValue = new
                }
            })
    }

    private func stringBinding(_ key: String, global: Binding<String>) -> Binding<String> {
        Binding(
            get: { self.stringValue(key, global: global.wrappedValue) },
            set: { new in
                if let id = self.displayID {
                    WallpaperDisplaySettings.shared.setString(new, forKey: key, displayID: id)
                } else {
                    global.wrappedValue = new
                }
            })
    }

    var body: some View {
        HStack(spacing: 0) {
            ZStack(alignment: .topLeading) {
                sceneContent

                if showDebugUI, showsOptions, showsDiagnostics, case .loaded(let document) = model.state {
                    VStack {
                        HStack {
                            SceneStatusView(document: document)
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(12)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if showDebugUI, showsOptions {
                Divider()
                SceneOptionsPanel(
                    showsDiagnostics: $showsDiagnostics,
                    showBaseContent: boolBinding("sceneRenderShowBaseContent", global: $showBaseContent),
                    showEffectOverlays: boolBinding("sceneRenderShowEffectOverlays", global: $showEffectOverlays),
                    showParticles: boolBinding("sceneRenderShowParticles", global: $showParticles),
                    showHoverInspector: boolBinding("sceneRenderShowHoverInspector", global: $showHoverInspector),
                    showLayerLab: boolBinding("sceneRenderShowLayerLab", global: $showLayerLab),
                    layerLabTargetID: stringBinding("sceneRenderLayerLabTargetID", global: $layerLabTargetID),
                    layerLabEffectIndex: intBinding("sceneRenderLayerLabEffectIndex", global: $layerLabEffectIndex),
                    forceNormalBlend: boolBinding("sceneRenderForceNormalBlend", global: $forceNormalBlend),
                    overlayStrength: doubleBinding("sceneRenderOverlayStrength", global: $overlayStrength),
                    rayBlur: doubleBinding("sceneRenderRayBlur", global: $rayBlur),
                    cursorParallaxStrength: doubleBinding("sceneRenderCursorParallaxStrength", global: $cursorParallaxStrength),
                    colorAdjustmentStrength: doubleBinding("sceneRenderColorAdjustmentStrength", global: $colorAdjustmentStrength),
                    textScale: doubleBinding("sceneRenderTextScale", global: $textScale),
                    playbackSpeed: doubleBinding("sceneRenderPlaybackSpeed", global: $playbackSpeed),
                    wallpaperSchemeColor: wallpaperSchemeColorBinding,
                    wallpaperScaleMode: wallpaperScaleModeBinding,
                    wallpaperPosition: doubleBinding("sceneRenderWallpaperPosition", global: $wallpaperPosition),
                    wallpaperVerticalPosition: doubleBinding("sceneRenderWallpaperVerticalPosition", global: $wallpaperVerticalPosition),
                    wallpaperFlipHorizontally: boolBinding("sceneRenderWallpaperFlipHorizontally", global: $wallpaperFlipHorizontally),
                    wallpaperImageFilter: wallpaperImageFilterBinding,
                    wallpaperShowColorOptions: boolBinding("sceneRenderWallpaperShowColorOptions", global: $wallpaperShowColorOptions),
                    enableDirectMetalShake: boolBinding("sceneRenderEnableDirectMetalShake", global: $enableDirectMetalShake),
                    directMetalAnimationRate: doubleBinding("sceneRenderDirectMetalAnimationRate", global: $directMetalAnimationRate),
                    textureSelectionMode: textureSelectionModeBinding,
                    labLayerTargets: labLayerTargets,
                    audioSettings: $audioSettings,
                    audioTracks: model.audioTracks,
                    scriptRuntime: providedScriptRuntime ?? ownedScriptRuntime,
                    effectTimingProfiler: effectTimingProfiler,
                    frameTimingProfiler: frameTimingProfiler,
                    reset: resetDebugSettings
                )
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .background(Color.black)
        .task(id: reloadKey) {
            let persistedAudioSettings = loadAudioSettings()
            if audioSettings != persistedAudioSettings {
                audioSettings = persistedAudioSettings
            }
            // Before loading, which starts the sound. Later changes arrive below.
            model.setMuted(muted)
            await model.load(
                project: project,
                textureSelectionMode: textureSelectionMode,
                scriptRuntime: providedScriptRuntime ?? ownedScriptRuntime,
                audioSettings: persistedAudioSettings)
        }
        .onChange(of: audioSettings) { _, newValue in
            saveAudioSettings(newValue)
            model.applyAudioSettings(newValue)
        }
        .onChange(of: muted) { _, newValue in
            model.setMuted(newValue)
        }
        .onDisappear {
            model.stopAudio()
        }
    }

    @ViewBuilder
    private var sceneContent: some View {
        switch model.state {
        case .idle, .loading:
            // The canvas behind this is black in light mode too.
            ProgressView("Loading scene…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.colorScheme, .dark)
        case .failed(let message):
            SceneMessageView(systemImage: "exclamationmark.triangle", message: message)
                .environment(\.colorScheme, .dark)
        case .loaded(let document):
#if DEBUG
            if useLegacySceneRenderer {
                SceneCanvasView(
                    document: document,
                    muted: muted,
                    debugSettings: debugSettings,
                    frameRate: effectiveFrameRate,
                    layerLabTargetID: $layerLabTargetID,
                    layerLabEffectIndex: $layerLabEffectIndex)
            } else {
                MetalSceneCanvasView(
                    document: document,
                    debugSettings: debugSettings,
                    frameRate: effectiveFrameRate,
                    muted: muted)
            }
#else
            MetalSceneCanvasView(
                document: document,
                debugSettings: debugSettings,
                frameRate: effectiveFrameRate,
                muted: muted)
#endif
        }
    }

    private var effectiveFrameRate: Double {
        if showDebugUI {
            return 30
        }
        let userCap = min(60, max(12, doubleValue("sceneRenderWallpaperFPS", global: wallpaperFPS)))
        return max(1, min(userCap, Double(playbackPolicy.budget.framesPerSecond)))
    }

    private var debugSettings: SceneRenderDebugSettings {
        let debugPanelExpanded = showDebugUI && showsOptions && showsDiagnostics
        let showBase = boolValue("sceneRenderShowBaseContent", global: showBaseContent)
        let showEffects = boolValue("sceneRenderShowEffectOverlays", global: showEffectOverlays)
        let showParts = boolValue("sceneRenderShowParticles", global: showParticles)
            && playbackPolicy.budget.particleScale > 0
        let hover = debugPanelExpanded ? boolValue("sceneRenderShowHoverInspector", global: showHoverInspector) : false
        let layerLab = debugPanelExpanded ? boolValue("sceneRenderShowLayerLab", global: showLayerLab) : false
        let layerTarget = stringValue("sceneRenderLayerLabTargetID", global: layerLabTargetID)
        let layerIndex = Int(doubleValue("sceneRenderLayerLabEffectIndex", global: Double(layerLabEffectIndex)))
        let forceBlend = boolValue("sceneRenderForceNormalBlend", global: forceNormalBlend)
        let overlay = doubleValue("sceneRenderOverlayStrength", global: overlayStrength)
        let rBlur = doubleValue("sceneRenderRayBlur", global: rayBlur)
        let parallax = doubleValue("sceneRenderCursorParallaxStrength", global: cursorParallaxStrength)
        let colorAdj = doubleValue("sceneRenderColorAdjustmentStrength", global: colorAdjustmentStrength)
        let tSize = doubleValue("sceneRenderTextScale", global: textScale)
        let pSpeed = max(0, doubleValue("sceneRenderPlaybackSpeed", global: playbackSpeed))
        let enableShake = boolValue("sceneRenderEnableDirectMetalShake", global: enableDirectMetalShake)
        let shakeRate = clamp(doubleValue("sceneRenderDirectMetalAnimationRate", global: directMetalAnimationRate), 0.1, 2.0)

        return SceneRenderDebugSettings(
            showBaseContent: showBase,
            showEffectOverlays: showEffects,
            showParticles: showParts,
            showHoverInspector: hover,
            showLayerLab: layerLab,
            layerLabTargetID: layerTarget,
            layerLabEffectIndex: layerIndex,
            forceNormalBlend: forceBlend,
            overlayStrength: overlay,
            rayBlur: rBlur,
            cursorParallaxStrength: parallax,
            colorAdjustmentStrength: colorAdj,
            textScale: tSize,
            playbackSpeed: pSpeed,
            wallpaperProperties: wallpaperPropertySettings,
            enableDirectMetalShake: enableShake,
            directMetalAnimationRate: shakeRate,
            scriptRuntime: providedScriptRuntime ?? ownedScriptRuntime,
            effectTimingProfiler: effectTimingProfiler,
            frameTimingProfiler: frameTimingProfiler)
    }

    private var labLayerTargets: [SceneLayerLabTarget] {
        guard case .loaded(let document) = model.state else { return [] }
        return document.layers.map {
            SceneLayerLabTarget(
                id: $0.id,
                title: $0.debugDisplayName,
                detail: $0.debugAssetPath ?? $0.id)
        }
    }

    private var textureSelectionMode: SceneTextureSelectionMode {
        let raw = displayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderTextureSelectionMode", displayID: $0) } ?? textureSelectionModeRaw
        return SceneTextureSelectionMode(rawValue: raw) ?? .automatic
    }

    private var textureSelectionModeBinding: Binding<SceneTextureSelectionMode> {
        Binding(
            get: { textureSelectionMode },
            set: { new in
                if let id = displayID {
                    WallpaperDisplaySettings.shared.setString(new.rawValue, forKey: "sceneRenderTextureSelectionMode", displayID: id)
                } else {
                    textureSelectionModeRaw = new.rawValue
                }
            })
    }

    private var wallpaperScaleMode: SceneWallpaperScaleMode {
        (SceneWallpaperScaleMode(rawValue: wallpaperScaleModeRaw) ?? .cover).normalizedForDisplay
    }

    private var wallpaperScaleModeBinding: Binding<SceneWallpaperScaleMode> {
        Binding(
            get: { wallpaperScaleMode },
            set: { new in
                if let id = displayID {
                    WallpaperDisplaySettings.shared.setString(new.rawValue, forKey: "sceneRenderWallpaperScaleMode", displayID: id)
                } else {
                    wallpaperScaleModeRaw = new.rawValue
                }
            })
    }

    private var wallpaperImageFilter: SceneWallpaperImageFilter {
        SceneWallpaperImageFilter(rawValue: wallpaperImageFilterRaw) ?? .none
    }

    private var wallpaperImageFilterBinding: Binding<SceneWallpaperImageFilter> {
        Binding(
            get: { wallpaperImageFilter },
            set: { new in
                if let id = displayID {
                    WallpaperDisplaySettings.shared.setString(new.rawValue, forKey: "sceneRenderWallpaperImageFilter", displayID: id)
                } else {
                    wallpaperImageFilterRaw = new.rawValue
                }
            })
    }

    private var wallpaperSchemeColorBinding: Binding<Color> {
        Binding(
            get: {
                let raw = displayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderWallpaperSchemeColor", displayID: $0) } ?? wallpaperSchemeColorRaw
                return sceneColor(from: raw)
            },
            set: { new in
                if let id = displayID {
                    WallpaperDisplaySettings.shared.setString(sceneColorString(from: new), forKey: "sceneRenderWallpaperSchemeColor", displayID: id)
                } else {
                    wallpaperSchemeColorRaw = sceneColorString(from: new)
                }
            })
    }

    private var wallpaperPropertySettings: SceneWallpaperPropertySettings {
        let schemeRaw = displayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderWallpaperSchemeColor", displayID: $0) } ?? wallpaperSchemeColorRaw
        let scaleRaw = displayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderWallpaperScaleMode", displayID: $0) } ?? wallpaperScaleModeRaw
        let positionVal = displayID.flatMap { WallpaperDisplaySettings.shared.double(forKey: "sceneRenderWallpaperPosition", displayID: $0) } ?? wallpaperPosition
        let verticalVal = displayID.flatMap { WallpaperDisplaySettings.shared.double(forKey: "sceneRenderWallpaperVerticalPosition", displayID: $0) } ?? wallpaperVerticalPosition
        let flipVal = displayID.flatMap { WallpaperDisplaySettings.shared.bool(forKey: "sceneRenderWallpaperFlipHorizontally", displayID: $0) } ?? wallpaperFlipHorizontally
        let imageFilterRaw = displayID.flatMap { WallpaperDisplaySettings.shared.string(forKey: "sceneRenderWallpaperImageFilter", displayID: $0) } ?? wallpaperImageFilterRaw
        let showColor = displayID.flatMap { WallpaperDisplaySettings.shared.bool(forKey: "sceneRenderWallpaperShowColorOptions", displayID: $0) } ?? wallpaperShowColorOptions

        return SceneWallpaperPropertySettings(
            schemeColor: sceneColor(from: schemeRaw),
            scaleMode: (SceneWallpaperScaleMode(rawValue: scaleRaw) ?? .cover).normalizedForDisplay,
            position: positionVal,
            flipHorizontally: flipVal,
            imageFilter: SceneWallpaperImageFilter(rawValue: imageFilterRaw) ?? .none,
            showColorOptions: showColor,
            verticalPosition: verticalVal)
    }

    private var reloadKey: String {
        [project.id, textureSelectionModeRaw, defaultAssetRootPath].joined(separator: "::")
    }

    private var audioSettingsDefaultsKey: String {
        let token = Data(project.id.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return "sceneAudioSettings.\(token)"
    }

    private func loadAudioSettings() -> SceneAudioSettings {
        guard let data = UserDefaults.standard.data(forKey: audioSettingsDefaultsKey) else {
            return SceneAudioSettings()
        }
        return (try? JSONDecoder().decode(SceneAudioSettings.self, from: data))
            ?? SceneAudioSettings()
    }

    private func saveAudioSettings(_ settings: SceneAudioSettings) {
        guard let data = try? JSONEncoder().encode(settings) else { return }
        UserDefaults.standard.set(data, forKey: audioSettingsDefaultsKey)
    }

    private func resetDebugSettings() {
        if let id = displayID {
            WallpaperDisplaySettings.shared.removeAll(for: id)
        } else {
            showBaseContent = true
            showEffectOverlays = true
            showParticles = true
            showHoverInspector = false
            showLayerLab = false
            layerLabTargetID = ""
            layerLabEffectIndex = 0
            forceNormalBlend = false
            overlayStrength = 0.4
            rayBlur = 0.5
            cursorParallaxStrength = 1.0
            colorAdjustmentStrength = 0.35
            textScale = 1.0
            playbackSpeed = 1.0
            wallpaperSchemeColorRaw = "0.12 0.08 1.0"
            wallpaperScaleModeRaw = SceneWallpaperScaleMode.cover.rawValue
            wallpaperPosition = 50
            wallpaperVerticalPosition = 50
            wallpaperFlipHorizontally = false
            wallpaperImageFilterRaw = SceneWallpaperImageFilter.none.rawValue
            wallpaperShowColorOptions = false
            enableDirectMetalShake = true
            directMetalAnimationRate = 0.45
            textureSelectionModeRaw = SceneTextureSelectionMode.automatic.rawValue
        }
        let runtime = providedScriptRuntime ?? ownedScriptRuntime
        runtime.enabled = true
        runtime.resetControlValues()
        effectTimingProfiler.reset()
        frameTimingProfiler.reset()
    }
}

enum SceneAudioPlaybackMode: String, Codable, CaseIterable, Identifiable {
    case off
    case single
    case multi

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off:
            return "Off"
        case .single:
            return "Single"
        case .multi:
            return "Multi"
        }
    }
}

struct SceneAudioTrackSettings: Codable, Hashable {
    var enabled = true
    var volume = 1.0
}

struct SceneAudioSettings: Codable, Hashable {
    var playbackMode: SceneAudioPlaybackMode = .single
    var maxTracks = 1
    var trackSettings: [String: SceneAudioTrackSettings] = [:]

    var resolvedMaxTracks: Int {
        max(1, min(12, maxTracks))
    }
}

struct SceneAudioTrackDescriptor: Identifiable, Hashable {
    let id: String
    let path: String
    let loop: Bool
    let defaultVolume: Double

    var title: String {
        (path as NSString).lastPathComponent
    }
}

struct SceneAudioControlPanel: View {
    @Binding var audioSettings: SceneAudioSettings
    let tracks: [SceneAudioTrackDescriptor]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Sound").font(.headline)

            Picker("Playback", selection: $audioSettings.playbackMode) {
                ForEach(SceneAudioPlaybackMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)

            if audioSettings.playbackMode == .multi {
                SceneDebugSliderRow(
                    title: "Max tracks",
                    value: maxTracksBinding,
                    range: 1...12,
                    format: "%.0f")
            }

            if tracks.isEmpty {
                Text("This wallpaper has no sound")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(tracks) { track in
                            VStack(alignment: .leading, spacing: 6) {
                                Toggle(isOn: trackEnabledBinding(track)) {
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(track.title)
                                            .lineLimit(1)
                                        Text(track.path)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }

                                SceneDebugSliderRow(
                                    title: "Volume",
                                    value: trackVolumeBinding(track),
                                    range: 0...2,
                                    format: "%.2f")
                            }
                            .padding(8)
                            .background(.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: 208)
            }
        }
    }

    private var maxTracksBinding: Binding<Double> {
        Binding(
            get: { Double(audioSettings.resolvedMaxTracks) },
            set: { audioSettings.maxTracks = Int($0.rounded()) })
    }

    private func trackEnabledBinding(_ track: SceneAudioTrackDescriptor) -> Binding<Bool> {
        Binding(
            get: {
                audioSettings.trackSettings[track.id]?.enabled ?? true
            },
            set: { newValue in
                var settings = audioSettings.trackSettings[track.id] ?? SceneAudioTrackSettings()
                settings.enabled = newValue
                audioSettings.trackSettings[track.id] = settings
            })
    }

    private func trackVolumeBinding(_ track: SceneAudioTrackDescriptor) -> Binding<Double> {
        Binding(
            get: {
                audioSettings.trackSettings[track.id]?.volume ?? 1
            },
            set: { newValue in
                var settings = audioSettings.trackSettings[track.id] ?? SceneAudioTrackSettings()
                settings.volume = max(0, min(2, newValue))
                audioSettings.trackSettings[track.id] = settings
            })
    }
}

private struct SceneMessageView: View {
    let systemImage: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text(message)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

final class SceneTransformSource {
    let objectID: Int?
    let fallbackCanvasSize: CGSize
    let originValue: SceneJSONValue?
    let scaleValue: SceneJSONValue?
    let anglesValue: SceneJSONValue?
    let parent: SceneTransformSource?
    var attachmentMatrix: ((Double, SceneRenderDebugSettings?) -> simd_float4x4?)?
    /// The object's own depth. Attached objects ignore it and move with the object they hang on.
    var authoredParallaxDepth = CGSize(width: 1, height: 1)

    func parallaxDepth(settings: SceneRenderDebugSettings?) -> CGSize {
        var root = self
        while let parent = root.parent { root = parent }
        guard let scripted = settings?.scriptRuntime?.layerValue(root.objectID, "parallaxDepth")?.vectorValue,
            let x = scripted.first else { return root.authoredParallaxDepth }
        return CGSize(width: x, height: scripted.count > 1 ? scripted[1] : x)
    }

    init(
        objectID: Int?,
        fallbackCanvasSize: CGSize,
        originValue: SceneJSONValue?,
        scaleValue: SceneJSONValue?,
        anglesValue: SceneJSONValue?,
        parent: SceneTransformSource?
    ) {
        self.objectID = objectID
        self.fallbackCanvasSize = fallbackCanvasSize
        self.originValue = originValue
        self.scaleValue = scaleValue
        self.anglesValue = anglesValue
        self.parent = parent
    }

    func resolvedTransform(
        at time: TimeInterval,
        settings: SceneRenderDebugSettings? = nil,
        visited: Set<Int> = []
    ) -> SceneObjectTransform {
        // A child without an authored origin sits on its parent, not at the canvas center.
        let fallbackOrigin: [Double] = parent == nil
            ? [Double(fallbackCanvasSize.width / 2), Double(fallbackCanvasSize.height / 2), 0]
            : [0, 0, 0]
        let runtime = settings?.scriptRuntime
        let originVector =
            runtime?.layerValue(objectID, "origin")?.vectorValue
            ?? originValue?.sampledVector(at: time, settings: settings, fallback: fallbackOrigin)
            ?? fallbackOrigin
        let scaleVector =
            runtime?.layerValue(objectID, "scale")?.vectorValue ?? scaleValue?.sampledVector(
                at: time,
                settings: settings,
                fallback: [1, 1, 1]) ?? [1, 1, 1]
        let angleVector =
            runtime?.layerValue(objectID, "angles")?.vectorValue ?? anglesValue?.sampledVector(
                at: time,
                settings: settings,
                fallback: [0, 0, 0]) ?? [0, 0, 0]

        var origin = CGPoint(
            x: originVector.value(at: 0, fallback: fallbackOrigin[0]),
            y: originVector.value(at: 1, fallback: fallbackOrigin[1]))
        var depth = originVector.value(at: 2, fallback: 0)
        var scale = CGSize(
            width: scaleVector.value(at: 0, fallback: 1),
            height: scaleVector.value(at: 1, fallback: 1))
        var rotation = sceneRotationRadians(angleVector.value(at: 2, fallback: 0))

        if let matrix = attachmentMatrix?(time, settings) {
            let local = matrix * SIMD4(Float(origin.x), Float(origin.y), Float(depth), 1)
            origin = CGPoint(x: Double(local.x), y: Double(local.y)); depth = Double(local.z)
            scale.width *= Double(simd_length(SIMD3(matrix.columns.0.x, matrix.columns.0.y, matrix.columns.0.z)))
            scale.height *= Double(simd_length(SIMD3(matrix.columns.1.x, matrix.columns.1.y, matrix.columns.1.z)))
            rotation += atan2(Double(matrix.columns.0.y), Double(matrix.columns.0.x))
        }

        if let parent,
            let parentID = parent.objectID,
            !visited.contains(parentID)
        {
            let parentTransform = parent.resolvedTransform(
                at: time,
                settings: settings,
                visited: visited.union([parentID]))
            let offset = rotateScenePoint(
                CGPoint(x: origin.x * parentTransform.scale.width,
                    y: origin.y * parentTransform.scale.height),
                radians: parentTransform.rotation)
            origin = CGPoint(
                x: parentTransform.origin.x + offset.x,
                y: parentTransform.origin.y + offset.y)
            depth += parentTransform.depth
            scale = CGSize(
                width: scale.width * parentTransform.scale.width,
                height: scale.height * parentTransform.scale.height)
            rotation += parentTransform.rotation
        }

        return SceneObjectTransform(
            origin: origin,
            displayOrigin: CGPoint(x: origin.x, y: fallbackCanvasSize.height - origin.y),
            scale: scale,
            rotation: rotation,
            depth: depth)
    }
}

enum SceneLoadState {
    case idle
    case loading
    case loaded(SceneRenderDocument)
    case failed(String)
}

nonisolated struct SceneShaderCorpusFailure: Codable, Hashable, Sendable {
    let layer: String
    let effect: String
    let passIndex: Int
    let shaderName: String
    let message: String
}

nonisolated struct SceneShaderCorpusResult: Codable, Hashable, Sendable {
    let projectPath: String
    let title: String
    let passCount: Int
    let compiledPassCount: Int
    let failures: [SceneShaderCorpusFailure]
    let loadFailure: String?

    var succeeded: Bool { loadFailure == nil && failures.isEmpty }
}

struct SceneObjectTransform {
    let origin: CGPoint
    let displayOrigin: CGPoint
    let scale: CGSize
    let rotation: Double
    let depth: Double
}

struct ScenePerspectiveProjection {
    let canvasSize: CGSize
    let focalLength: Double

    func scaleFactor(forDepth depth: Double) -> Double {
        let denominator = max(focalLength * 0.1, focalLength + depth)
        return focalLength / denominator
    }
}

struct SceneLayerResolvedState {
    let origin: CGPoint
    let size: CGSize
    let rotation: Double
    let opacity: Double
    let flipX: Bool
    let flipY: Bool
}

struct SceneLayerRuntimeState {
    var offset = CGSize.zero
    var scale = CGSize(width: 1, height: 1)
    var rotation = 0.0
    var opacity = 1.0
    var blur: CGFloat = 0
    var brightness = 0.0
    var contrast = 1.0
    var saturation = 1.0
    var tint: Color?
}

struct SceneRenderDocument {
    let startedAt: Date
    let canvasSize: CGSize
    let backgroundColor: Color
    let sceneSettings: SceneSceneSettings
    let cameraTransforms: SceneCameraTransforms?
    let perspectiveFocalLength: Double
    let layers: [SceneRenderLayer]
    let particleSystems: [SceneParticleSystem]
    let objectCount: Int
    let particleCount: Int
    let effectCount: Int
    let soundCount: Int
    let diagnostics: ScenePlayerDiagnostics
    /// Whether any authored script reads the sound spectrum.
    var hasAudioScripts = false
    var lights: [SceneLight] = []
    /// The light every lit surface receives.
    var ambientLight = SIMD3<Float>(repeating: 0)

    /// Whether anything in the scene reacts to sound, so capture is worth running.
    var usesAudioSpectrum: Bool {
        hasAudioScripts
            || particleSystems.contains(where: \.respondsToAudio)
            || layers.contains { layer in
                layer.effects.contains { effect in
                    effect.shaderPasses.contains { pass in
                        pass.uniformBindings.entries.contains {
                            SceneAudioSpectrum.uniform(named: $0.layout.name) != nil
                        }
                    }
                }
            }
    }

    var videoLayerCount: Int {
        layers.filter { $0.isVideo }.count
    }

    var supportedObjectCount: Int {
        layers.count + particleSystems.count + soundCount
    }

    func restarted(
        at date: Date = Date(),
        diagnostics replacementDiagnostics: ScenePlayerDiagnostics? = nil
    ) -> SceneRenderDocument {
        SceneRenderDocument(
            startedAt: date,
            canvasSize: canvasSize,
            backgroundColor: backgroundColor,
            sceneSettings: sceneSettings,
            cameraTransforms: cameraTransforms,
            perspectiveFocalLength: perspectiveFocalLength,
            layers: layers,
            particleSystems: particleSystems,
            objectCount: objectCount,
            particleCount: particleCount,
            effectCount: effectCount,
            soundCount: soundCount,
            diagnostics: replacementDiagnostics ?? diagnostics,
            hasAudioScripts: hasAudioScripts,
            lights: lights,
            ambientLight: ambientLight)
    }
}

enum SceneEffectTextureContent {
    case image(NSImage)
    case video(URL)
    case renderTarget(SceneEffectRenderTargetContent)

    var cacheComponent: String {
        switch self {
        case .image:
            return "image"
        case .video(let url):
            return "video:\(url.lastPathComponent.lowercased())"
        case .renderTarget(let target):
            return "renderTarget:\(target.id)"
        }
    }
}

struct SceneEffectRenderTargetContent {
    let id: String
    let sourceImage: NSImage
    let baseMaskImage: NSImage?
    let effects: [SceneEffectInstance]
    let targetSize: CGSize
    var captureObjectID: Int? = nil
}

struct SceneTextureResolutionMetadata {
    let textureSize: CGSize
    let imageSize: CGSize

    var uvScale: CGSize {
        CGSize(
            width: imageSize.width / max(textureSize.width, 1),
            height: imageSize.height / max(textureSize.height, 1))
    }
}

struct SceneVisibilityBinding {
    let userName: String
    let condition: String?
    let fallback: Bool

    init?(value: SceneJSONValue?) {
        guard let value else {
            return nil
        }

        let userValue = value.objectValue?["user"]
        let conditionalUser = userValue?.objectValue
        let userName =
            conditionalUser?["name"]?.flexibleString
            ?? userValue?.flexibleString
            ?? value.userPropertyName
        guard let userName, !userName.isEmpty else { return nil }

        self.userName = userName
        condition = conditionalUser?["condition"]?.flexibleString
        fallback = value.boolValue ?? true
    }

    func isVisible(settings: SceneRenderDebugSettings?) -> Bool {
        guard let propertyValue = settings?.scriptRuntime?.propertyValue(named: userName) else {
            return fallback
        }
        guard let condition else {
            return propertyValue.boolValue ?? fallback
        }
        return propertyValue.textValue.trimmingCharacters(in: .whitespacesAndNewlines)
            == condition.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Whether one object in a layer's parent chain is shown: a script's choice wins over a user
/// property, which wins over the authored flag. Hiding a parent hides its children.
struct SceneObjectVisibility {
    let objectID: Int?
    let binding: SceneVisibilityBinding?
    let fallback: Bool

    func isVisible(settings: SceneRenderDebugSettings?) -> Bool {
        let userSetting = binding?.isVisible(settings: settings)
        return settings?.scriptRuntime?.scriptVisibility(objectID, userSetting: userSetting)
            ?? userSetting ?? fallback
    }
}

struct SceneRenderLayer: Identifiable {
    enum Content {
        case image(NSImage)
        case puppet(ScenePuppetLayerContent)
        case video(URL)
        case text(SceneTextContent)
    }

    let id: String
    let debugDisplayName: String
    let debugAssetPath: String?
    let debugMaskPaths: [String]
    let visibilityBinding: SceneVisibilityBinding?
    let content: Content
    let defaultTransform: SceneObjectTransform
    let transformSource: SceneTransformSource?
    let fallbackSize: CGSize
    let sizeSource: SceneJSONValue?
    let opacityMultiplier: Double
    let opacitySource: SceneJSONValue?
    let baseMaskImage: NSImage?
    let baseTint: Color?
    let baseBrightness: Double
    let blendMode: BlendMode
    let copyBackground: Bool
    let cropOffset: CGSize
    let puppetPath: String?
    let parallaxDepth: CGSize
    let perspectiveProjection: ScenePerspectiveProjection?
    let effects: [SceneEffectInstance]
    let animationLayers: [SceneObjectAnimationLayer]
    let zIndex: Double

    /// Wallpaper Engine `colorBlendMode`; 0 uses the material's own blending.
    var colorBlendMode = 0
    /// Authored image alignment: which edge or corner of the image sits on its origin.
    var imageAlignment: String? = nil
    var userTextureProperty: String? = nil
    var captureOnly = false
    func displayedParallaxDepth(settings: SceneRenderDebugSettings) -> CGSize {
        transformSource?.parallaxDepth(settings: settings) ?? parallaxDepth
    }

    /// The layer's own visibility followed by that of its ancestors.
    var visibilityChain: [SceneObjectVisibility] = []
    var tintSource: SceneJSONValue? = nil
    /// Set when the scene's lights shine on this layer.
    var lighting: SceneLayerLighting? = nil

    var isVideo: Bool {
        if case .video = content { return true }
        return false
    }

    func isVisible(settings: SceneRenderDebugSettings?) -> Bool {
        guard visibilityChain.isEmpty else {
            return visibilityChain.allSatisfy { $0.isVisible(settings: settings) }
        }
        return visibilityBinding?.isVisible(settings: settings) ?? true
    }

    /// The image tint when a script or user property controls it.
    func liveTint(at time: TimeInterval, settings: SceneRenderDebugSettings?) -> Color? {
        if case .text = content { return nil }
        guard var values = settings?.scriptRuntime?.layerValue(transformSource?.objectID, "color")?.vectorValue
            ?? tintSource?.sampledVector(at: time, settings: settings), values.count >= 3 else { return nil }
        if values.prefix(3).contains(where: { $0 > 1 }) { values = values.map { $0 / 255 } }
        return Color(red: values[0], green: values[1], blue: values[2])
    }

    func rasterizedEffects(
        showEffectOverlays: Bool,
        settings: SceneRenderDebugSettings? = nil
    ) -> [SceneEffectInstance] {
        switch content {
        case .image, .puppet:
            return effects.filter { effect in
                guard effect.isVisible(settings: settings) else { return false }
                if effect.hasAuthoritativeShaderPasses {
                    return true
                }
                switch effect.kind {
                case .shake, .pulse, .scroll, .water, .foliage, .blur, .tint, .vhs, .filmGrain,
                    .shine,
                    .iris, .refraction, .blend, .skew, .caustics, .shimmer, .audioBar,
                    .fluidSimulation, .chromatic, .contrast, .xray:
                    return true
                case .godRays, .lightShafts:
                    return showEffectOverlays
                default:
                    return false
                }
            }
        case .video:
            return effects.filter {
                $0.isVisible(settings: settings)
                    && ($0.kind == .xray || $0.hasAuthoritativeShaderPasses)
            }
        case .text:
            // Text is a texture source too. Workshop audio visualizers often
            // replace its editor placeholder entirely in their shader chain.
            return effects.filter {
                $0.isVisible(settings: settings) && $0.hasAuthoritativeShaderPasses
            }
        }
    }

    func overlayEffects(
        showEffectOverlays: Bool,
        settings: SceneRenderDebugSettings? = nil
    ) -> [SceneEffectInstance] {
        guard showEffectOverlays else { return [] }
        switch content {
        case .image, .puppet:
            return effects.filter {
                $0.isVisible(settings: settings) && !$0.isRasterizedOnImageLayer
            }
        case .video:
            return effects.filter {
                $0.isVisible(settings: settings) && $0.kind != .xray
            }
        case .text:
            return effects.filter {
                $0.isVisible(settings: settings) && !$0.hasAuthoritativeShaderPasses
            }
        }
    }

    func resolvedState(
        at time: TimeInterval,
        settings: SceneRenderDebugSettings? = nil
    ) -> SceneLayerResolvedState {
        let transform =
            transformSource?.resolvedTransform(at: time, settings: settings) ?? defaultTransform
        let sizeValues = sizeSource?.sampledVector(at: time, settings: settings)
        let width = CGFloat(sizeValues?.firstPositive ?? Double(fallbackSize.width))
        let height = CGFloat(sizeValues?.dropFirst().firstPositive ?? Double(fallbackSize.height))
        let sampledOpacity = settings?.scriptRuntime?.layerValue(transformSource?.objectID, "alpha")?.doubleValue
            ?? opacitySource?.sampledDouble(at: time, settings: settings) ?? 1

        var size = projectedSize(width: width, height: height, transform: transform)
        var padded: CGSize?
        var edges = imageAlignment
        if case .text(let text) = content {
            // The box follows the current text. Only the text itself is aligned to the origin;
            // the margin around it just leaves room for effects.
            let layout = text.layout(at: time, settings: settings), margin = text.margin(for: layout) * 2
            size = projectedSize(width: layout.size.width, height: layout.size.height, transform: transform)
            padded = projectedSize(width: layout.size.width + margin, height: layout.size.height + margin, transform: transform)
            edges = text.originEdges
        }
        var origin = projectedOrigin(for: transform)
        if let imageAlignment = edges, imageAlignment != "center" {
            // Offset in the layer's own axes (y-up), then rotate with the layer.
            let local = CGPoint(
                x: imageAlignment.contains("left") ? size.width / 2
                    : (imageAlignment.contains("right") ? -size.width / 2 : 0),
                y: imageAlignment.contains("top") ? -size.height / 2
                    : (imageAlignment.contains("bottom") ? size.height / 2 : 0))
            let offset = rotateScenePoint(local, radians: transform.rotation)
            origin.x += offset.x
            origin.y -= offset.y
        }

        return SceneLayerResolvedState(
            origin: origin,
            size: padded ?? size,
            rotation: transform.rotation,
            opacity: clamp(opacityMultiplier * sampledOpacity, 0, 1),
            flipX: transform.scale.width < 0,
            flipY: transform.scale.height < 0)
    }

    private func projectedOrigin(for transform: SceneObjectTransform) -> CGPoint {
        guard let perspectiveProjection else { return transform.displayOrigin }
        let factor = perspectiveProjection.scaleFactor(forDepth: transform.depth)
        let center = CGPoint(
            x: perspectiveProjection.canvasSize.width / 2,
            y: perspectiveProjection.canvasSize.height / 2)
        let offset = CGPoint(
            x: transform.displayOrigin.x - center.x,
            y: transform.displayOrigin.y - center.y)
        return CGPoint(
            x: center.x + offset.x * factor,
            y: center.y + offset.y * factor)
    }

    private func projectedSize(
        width: CGFloat,
        height: CGFloat,
        transform: SceneObjectTransform
    ) -> CGSize {
        let factor = perspectiveProjection?.scaleFactor(forDepth: transform.depth) ?? 1
        return CGSize(
            width: abs(width * transform.scale.width) * factor,
            height: abs(height * transform.scale.height) * factor)
    }
}

private struct SceneProjectSourceCacheKey: Hashable {
    let projectID: String
    let sourceSignature: String

    var storeKey: String {
        "\(projectID)#\(sourceSignature)"
    }
}

private struct SceneRenderDocumentCacheKey: Hashable {
    let sourceKey: SceneProjectSourceCacheKey
    let textureSelectionMode: String
}

private struct SceneCachedRenderDocument {
    let store: SceneAssetStore
    let scene: WallpaperEngineScene
    let scriptControls: [SceneScriptControlGroup]
    let scriptProgram: SceneScriptProgram?
    let document: SceneRenderDocument
}

private struct SceneAssetContentCacheKey: Hashable {
    let storeKey: String
    let normalizedPath: String
}

private final class ScenePlayerCache {
    static let shared = ScenePlayerCache()

    private let lock = NSLock()
    private let maxSourceCount = 4
    private let maxDocumentCount = 6
    private var storesBySourceKey: [SceneProjectSourceCacheKey: SceneAssetStore] = [:]
    private var sourceKeyOrder: [SceneProjectSourceCacheKey] = []
    private var documentsByKey: [SceneRenderDocumentCacheKey: SceneCachedRenderDocument] = [:]
    private var documentKeyOrder: [SceneRenderDocumentCacheKey] = []

    func sourceKey(for project: WallpaperProject) -> SceneProjectSourceCacheKey {
        SceneProjectSourceCacheKey(
            projectID: project.id,
            sourceSignature: SceneAssetStore.sourceSignature(for: project))
    }

    func assetStore(
        for sourceKey: SceneProjectSourceCacheKey,
        build: () throws -> SceneAssetStore
    ) throws -> SceneAssetStore {
        lock.lock()
        if let cached = storesBySourceKey[sourceKey] {
            touchSourceKeyLocked(sourceKey)
            lock.unlock()
            return cached
        }
        lock.unlock()

        let store = try build()

        lock.lock()
        storesBySourceKey[sourceKey] = store
        touchSourceKeyLocked(sourceKey)
        trimSourcesLocked()
        lock.unlock()
        return store
    }

    func cachedDocument(for key: SceneRenderDocumentCacheKey) -> SceneCachedRenderDocument? {
        lock.lock()
        defer { lock.unlock() }
        guard let cached = documentsByKey[key] else { return nil }
        touchDocumentKeyLocked(key)
        return cached
    }

    func storeDocument(_ cached: SceneCachedRenderDocument, for key: SceneRenderDocumentCacheKey) {
        lock.lock()
        documentsByKey[key] = cached
        touchDocumentKeyLocked(key)
        trimDocumentsLocked()
        lock.unlock()
    }

    private func touchSourceKeyLocked(_ key: SceneProjectSourceCacheKey) {
        sourceKeyOrder.removeAll { $0 == key }
        sourceKeyOrder.append(key)
    }

    private func touchDocumentKeyLocked(_ key: SceneRenderDocumentCacheKey) {
        documentKeyOrder.removeAll { $0 == key }
        documentKeyOrder.append(key)
    }

    private func trimSourcesLocked() {
        while sourceKeyOrder.count > maxSourceCount {
            let removed = sourceKeyOrder.removeFirst()
            storesBySourceKey.removeValue(forKey: removed)
            documentsByKey = documentsByKey.filter { $0.key.sourceKey != removed }
            documentKeyOrder.removeAll { $0.sourceKey == removed }
            SceneDecodedAssetCache.shared.removeAll(forStoreKey: removed.storeKey)
        }
    }

    private func trimDocumentsLocked() {
        while documentKeyOrder.count > maxDocumentCount {
            let removed = documentKeyOrder.removeFirst()
            documentsByKey.removeValue(forKey: removed)
        }
    }
}

private final class SceneDecodedAssetCache {
    static let shared = SceneDecodedAssetCache()

    private let lock = NSLock()
    private let maxContentCount = 256
    private let maxContentBytes = 256 * 1024 * 1024
    private var contentCosts: [SceneAssetContentCacheKey: Int] = [:]
    private var contentByKey: [SceneAssetContentCacheKey: SceneRenderLayer.Content] = [:]
    private var contentMisses: Set<SceneAssetContentCacheKey> = []
    private var contentKeyOrder: [SceneAssetContentCacheKey] = []
    private var textureResolutionByKey:
        [SceneAssetContentCacheKey: SceneTextureResolutionMetadata] = [:]
    private var textureResolutionMisses: Set<SceneAssetContentCacheKey> = []
    private var decodabilityByKey: [SceneAssetContentCacheKey: Bool] = [:]

    func content(for key: SceneAssetContentCacheKey) -> SceneRenderLayer.Content?? {
        lock.lock()
        defer { lock.unlock() }
        if let content = contentByKey[key] {
            touchContentKeyLocked(key)
            return .some(content)
        }
        if contentMisses.contains(key) {
            return .some(nil)
        }
        return nil
    }

    func storeContent(_ content: SceneRenderLayer.Content?, for key: SceneAssetContentCacheKey) {
        lock.lock()
        if let content {
            contentByKey[key] = content
            if case .image(let image) = content {
                let width = image.representations.map(\.pixelsWide).max() ?? Int(image.size.width)
                let height = image.representations.map(\.pixelsHigh).max() ?? Int(image.size.height)
                contentCosts[key] = max(1, width) * max(1, height) * 4
            } else { contentCosts[key] = 0 }
            contentMisses.remove(key)
            touchContentKeyLocked(key)
            trimContentsLocked()
        } else {
            contentByKey.removeValue(forKey: key)
            contentCosts.removeValue(forKey: key)
            contentMisses.insert(key)
            contentKeyOrder.removeAll { $0 == key }
        }
        lock.unlock()
    }

    func textureResolution(for key: SceneAssetContentCacheKey) -> SceneTextureResolutionMetadata?? {
        lock.lock()
        defer { lock.unlock() }
        if let metadata = textureResolutionByKey[key] {
            return .some(metadata)
        }
        if textureResolutionMisses.contains(key) {
            return .some(nil)
        }
        return nil
    }

    func storeTextureResolution(
        _ metadata: SceneTextureResolutionMetadata?,
        for key: SceneAssetContentCacheKey
    ) {
        lock.lock()
        if let metadata {
            textureResolutionByKey[key] = metadata
            textureResolutionMisses.remove(key)
        } else {
            textureResolutionByKey.removeValue(forKey: key)
            textureResolutionMisses.insert(key)
        }
        lock.unlock()
    }

    func decodability(for key: SceneAssetContentCacheKey) -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return decodabilityByKey[key]
    }

    func storeDecodability(_ isDecodable: Bool, for key: SceneAssetContentCacheKey) {
        lock.lock()
        decodabilityByKey[key] = isDecodable
        lock.unlock()
    }

    func removeAll(forStoreKey storeKey: String) {
        lock.lock()
        contentCosts = contentCosts.filter { $0.key.storeKey != storeKey }
        contentByKey = contentByKey.filter { $0.key.storeKey != storeKey }
        contentMisses = contentMisses.filter { $0.storeKey != storeKey }
        contentKeyOrder.removeAll { $0.storeKey == storeKey }
        textureResolutionByKey = textureResolutionByKey.filter { $0.key.storeKey != storeKey }
        textureResolutionMisses = textureResolutionMisses.filter { $0.storeKey != storeKey }
        decodabilityByKey = decodabilityByKey.filter { $0.key.storeKey != storeKey }
        lock.unlock()
    }

    private func touchContentKeyLocked(_ key: SceneAssetContentCacheKey) {
        contentKeyOrder.removeAll { $0 == key }
        contentKeyOrder.append(key)
    }

    private func trimContentsLocked() {
        while contentKeyOrder.count > maxContentCount || contentCosts.values.reduce(0, +) > maxContentBytes {
            let removed = contentKeyOrder.removeFirst()
            contentCosts.removeValue(forKey: removed)
            contentByKey.removeValue(forKey: removed)
            contentMisses.remove(removed)
            textureResolutionByKey.removeValue(forKey: removed)
            textureResolutionMisses.remove(removed)
            decodabilityByKey.removeValue(forKey: removed)
        }
    }
}

struct SceneParticleSnapshot {
    var position: CGPoint
    var size: CGSize
    var velocity: CGVector
    let color: Color
    var opacity: Double
    let rotation: Angle
    let spriteFrameIndex: Int
    /// Unclamped color; overbright materials exceed 1.
    var tint = SIMD3<Double>(repeating: 1)
    /// The sprite's full width and height as canvas vectors. Unlike `size` and `rotation`
    /// these keep the shear of a spinning sprite inside a non-uniformly scaled object.
    var right = SIMD2<Double>.zero
    var down = SIMD2<Double>.zero
    var age: Double = 0

    func moved(by offset: CGSize) -> SceneParticleSnapshot {
        var copy = self
        copy.position.x += offset.width
        copy.position.y += offset.height
        return copy
    }
}

struct SceneParticleEmitterHistory {
    private var samples: [(time: TimeInterval, position: CGPoint)] = []

    mutating func record(time: TimeInterval, position: CGPoint, retention: TimeInterval) {
        if let last = samples.last, time < last.time { samples.removeAll() }
        if samples.last?.time == time { samples.removeLast() }
        samples.append((time, position))
        while samples.count > 2 && samples[1].time < time - retention { samples.removeFirst() }
        if samples.count > 4096 { samples.removeFirst(samples.count - 4096) }
    }

    func position(at time: TimeInterval) -> CGPoint? {
        guard let first = samples.first, time >= first.time, let last = samples.last else { return nil }
        if time >= last.time { return last.position }
        var low = 0
        var high = samples.count - 1
        while high - low > 1 {
            let middle = (low + high) / 2
            if samples[middle].time <= time { low = middle } else { high = middle }
        }
        let a = samples[low], b = samples[high]
        let fraction = (time - a.time) / max(0.000001, b.time - a.time)
        return CGPoint(x: a.position.x + (b.position.x - a.position.x) * fraction,
            y: a.position.y + (b.position.y - a.position.y) * fraction)
    }
}

struct SceneParticleSystem: Identifiable {
    let id: String
    let origin: CGPoint
    let zIndex: Double
    var style: SceneParticleStyle
    let maxCount: Int
    let lifeRange: ClosedRange<Double>
    let sizeRange: ClosedRange<Double>
    let velocityMin: CGVector
    let velocityMax: CGVector
    let gravity: CGVector
    let emitterShape: SceneParticleEmitterShape
    let emitterSize: CGSize
    let colorMin: ParticleColor
    let colorMax: ParticleColor
    let fadeIn: Double
    let fadeOut: Double
    let opacity: Double
    let prewarmTime: Double
    let sizeChange: ClosedRange<Double>?
    let oscillationMask: CGVector
    let oscillationScaleRange: ClosedRange<Double>
    let oscillationFrequencyRange: ClosedRange<Double>
    let seed: Double
    let spriteFrames: [NSImage]
    let spriteAspectRatio: Double
    let renderMode: SceneParticleRenderMode
    let additiveBlending: Bool
    let trailLength: Double
    let rotationRange: ClosedRange<Double>
    let angularVelocityRange: ClosedRange<Double>

    var alphaRange: ClosedRange<Double> = 1...1
    var relativeFade: Bool = false
    var sizeStart: Double? = nil
    var sizeEnd: Double? = nil
    var sizeStartTime: Double = 0
    var sizeEndTime: Double = 1
    var animateSequence: Bool = false
    var emissionRate: Double? = nil
    var trailMinimum: Double = 1
    var trailMaximum: Double = 8
    var mouseEmitterOffset: CGPoint? = nil
    var refraction: SceneParticleRefraction? = nil
    var visibilityBinding: SceneVisibilityBinding? = nil
    var visibilityChain: [SceneObjectVisibility] = []
    var simulationRateSource: SceneJSONValue? = nil

    // Everything below is in the system's own space (y down); the transform maps it to the canvas.
    var parallaxSource: SceneTransformSource? = nil
    var transformScale = CGSize(width: 1, height: 1)
    /// Clockwise on screen, in radians.
    var transformRotation: Double = 0
    var depthScale: Double = 1
    var originDepth: Double = 0
    /// Distance of the perspective camera, or 0 for a flat system.
    var perspectiveDistance: Double = 0
    var moves = true
    var rotates = true
    var drag: Double = 0
    var angularDrag: Double = 0
    var angularForce: Double = 0
    var burstCount = 0
    var emissionDuration: Double? = nil
    var emitterOffset = SIMD3<Double>.zero
    var emitterDepth: Double = 0
    /// Fraction of the emitter's extent that stays empty.
    var emitterInner: Double = 0
    var emitterSign = SIMD3<Double>.zero
    var emitterSpeed: ClosedRange<Double> = 0...0
    var depthVelocity: ClosedRange<Double> = 0...0
    var depthGravity: Double = 0
    var turbulentVelocities: [SceneParticleTurbulentVelocity] = []
    var sequenceVelocity: SceneParticleSequenceVelocity? = nil
    var forces: [SceneParticleForce] = []
    var lifeExponent: Double = 1
    var sizeExponent: Double = 1
    var alphaExponent: Double = 1
    var colorExponent: Double = 1
    var velocityExponent: Double = 1
    var alphaRamps: [SceneParticleRamp] = []
    var sizeRamps: [SceneParticleRamp] = []
    var colorRamps: [SceneParticleColorRamp] = []
    var alphaOscillators: [SceneParticleOscillator] = []
    var sizeOscillators: [SceneParticleOscillator] = []
    var oscillationPhase: Double = 0
    var hsvRange: SceneParticleHSVRange? = nil
    var brightness: Double = 1
    var sequenceMultiplier: Double = 1
    var ropeSubdivision = 3
    var ropeTrail = SceneParticleRopeTrail()
    var velocityRemaps: [SceneParticleVelocityRemap] = []
    var parentLink: SceneParticleParentLink? = nil
    var unsupportedFeatures: [String] = []
    /// Scales the emission rate by the sound; such a system emits nothing in silence.
    var audioEmission: SceneAudioResponse? = nil

    var respondsToAudio: Bool {
        audioEmission != nil || turbulentVelocities.contains { $0.audio != nil }
            || forces.contains { if case .audioDriven = $0 { return true }; return false }
    }

    func isVisible(settings: SceneRenderDebugSettings) -> Bool {
        guard visibilityChain.isEmpty else { return visibilityChain.allSatisfy { $0.isVisible(settings: settings) } }
        return visibilityBinding?.isVisible(settings: settings) ?? true
    }

    func sprite(for frameIndex: Int) -> NSImage? {
        guard !spriteFrames.isEmpty else { return nil }
        return spriteFrames[abs(frameIndex) % spriteFrames.count]
    }

    /// When a particle was born and how far through its life it is.
    struct Timing {
        let seed: Double
        let sequence: Int
        let birth: Double
        let age: Double
        let lifetime: Double
        var alive: Bool
        var parentPosition: CGPoint? = nil
    }

    private func timing(index: Int, time: TimeInterval, emitterHistory: SceneParticleEmitterHistory?,
        audio: SceneParticleAudioState?) -> Timing? {
        guard let link = parentLink else {
            if audioEmission != nil, index >= burstCount {
                guard let birth = audio?.birth(system: id, slot: index), birth.time <= time else { return nil }
                let age = time - birth.time
                return Timing(seed: birth.seed, sequence: birth.sequence, birth: birth.time, age: age,
                    lifetime: birth.lifetime, alive: age < birth.lifetime)
            }
            return slotTiming(index: index, count: maxCount, time: max(0, time + prewarmTime),
                seedBase: seed + Double(index) * 17.719, emissionEnd: emissionDuration)
        }
        let parentIndex = index / link.countPerParent
        guard parentIndex < link.parent.maxCount,
            let source = link.parent.timing(index: parentIndex, time: time, emitterHistory: emitterHistory, audio: audio),
            unitRandom(source.seed + seed + 31.7) < link.probability else { return nil }
        let eventAge = link.event == .death ? source.age - source.lifetime : source.age
        guard eventAge >= 0 else { return nil }
        let local = index % link.countPerParent
        // Continuous emission stops with the parent; particles already emitted live on.
        let end = min(emissionDuration ?? .infinity, link.event == .death ? 0 : source.lifetime)
        guard var result = slotTiming(index: local, count: link.countPerParent, time: eventAge,
            seedBase: seed + source.seed * 1.37 + Double(local) * 17.719, emissionEnd: end) else { return nil }
        guard result.alive else { return result }
        let anchorAge: Double
        switch link.event {
        case .spawn: anchorAge = 0
        case .follow: anchorAge = result.birth
        case .death: anchorAge = source.lifetime
        }
        guard let anchor = link.parent.motion(index: parentIndex, timing: source, age: anchorAge, time: time,
            emitterHistory: emitterHistory, pointer: nil, cache: nil, audio: audio) else { return nil }
        result.parentPosition = link.parent.displayPosition(anchor)
        return result
    }

    func particleLifetime(seed: Double) -> Double {
        lerp(lifeRange.lowerBound, lifeRange.upperBound, pow(unitRandom(seed + 1.3), lifeExponent))
    }

    private func slotTiming(index: Int, count: Int, time: Double, seedBase: Double,
        emissionEnd: Double?) -> Timing? {
        if index < burstCount {
            let life = particleLifetime(seed: seedBase)
            return Timing(seed: seedBase, sequence: index, birth: 0, age: time, lifetime: life, alive: time < life)
        }
        guard let rate = emissionRate else {
            let provisional = particleLifetime(seed: seedBase)
            return Timing(seed: seedBase, sequence: index, birth: 0,
                age: positiveRemainder(time + unitRandom(seedBase + 2.7) * provisional, provisional),
                lifetime: provisional, alive: true)
        }
        guard rate > 0 else { return nil }
        let slot = index - burstCount
        let cycle = max(lifeRange.upperBound, Double(max(1, count - burstCount)) / rate)
        let firstBirth = Double(slot) / rate
        guard time >= firstBirth else { return nil }
        let generation = floor((time - firstBirth) / cycle)
        let birth = firstBirth + generation * cycle
        if let emissionEnd, birth > emissionEnd { return nil }
        let seed = seedBase + generation * 43.137
        let life = particleLifetime(seed: seed)
        let age = positiveRemainder(time - firstBirth, cycle)
        return Timing(seed: seed, sequence: slot + Int(generation) * max(1, count - burstCount),
            birth: birth, age: age, lifetime: life, alive: age < life)
    }

    struct Motion {
        /// Offset from the system's origin, in the system's own unscaled space.
        var offset: SIMD2<Double>
        var velocity: SIMD2<Double>
        var depth: Double
        var anchor: CGPoint
    }

    private func motion(index: Int, timing: Timing, age: Double, time: TimeInterval,
        emitterHistory: SceneParticleEmitterHistory?, pointer: CGPoint?,
        cache: SceneParticleForceCache?, audio: SceneParticleAudioState?) -> Motion? {
        let s = timing.seed
        let start = startOffset(seed: s)
        var anchor = timing.parentPosition ?? origin
        if let offset = mouseEmitterOffset {
            // Never invent past cursor positions or prewarm a fixed cluster.
            guard let birthPosition = emitterHistory?.position(at: time - timing.age) else { return nil }
            anchor = CGPoint(x: birthPosition.x + offset.x, y: birthPosition.y + offset.y)
        }
        guard moves else {
            return Motion(offset: SIMD2(start.x, start.y), velocity: .zero, depth: start.z, anchor: anchor)
        }
        var velocity = SIMD3(
            lerp(Double(velocityMin.dx), Double(velocityMax.dx), pow(unitRandom(s + 3.1), velocityExponent)),
            lerp(Double(velocityMin.dy), Double(velocityMax.dy), pow(unitRandom(s + 4.2), velocityExponent)),
            lerp(depthVelocity.lowerBound, depthVelocity.upperBound, unitRandom(s + 4.9)))
        if emitterSpeed.upperBound != 0 || emitterSpeed.lowerBound != 0 {
            let speed = lerp(emitterSpeed.lowerBound, emitterSpeed.upperBound, unitRandom(s + 15.2))
            let length = simd_length(start)
            if length > 0.0001 { velocity += start / length * speed }
        }
        for (index, source) in turbulentVelocities.enumerated() {
            let level = source.audio == nil ? 1
                : audio?.velocityLevel(system: id, initializer: index, birth: timing.birth) ?? 0
            let added = source.velocity(birth: timing.birth, seed: s, audioLevel: level)
            velocity += SIMD3(added.dx, added.dy, 0)
        }
        if let sequenceVelocity {
            let added = sequenceVelocity.velocity(index: timing.sequence, seed: s)
            velocity += SIMD3(added.dx, added.dy, 0)
        }
        let acceleration = SIMD3(Double(gravity.dx), Double(gravity.dy), depthGravity)
        // Exact solution of v' = g - drag * v.
        let decay = drag > 0.0001 ? exp(-drag * age) : 1
        let travel = drag > 0.0001 ? (1 - decay) / drag : age
        let fall = drag > 0.0001 ? (age - travel) / drag : age * age * 0.5
        let position = start + velocity * travel + acceleration * fall
        let speed = velocity * decay + acceleration * travel
        var result = Motion(offset: SIMD2(position.x, position.y), velocity: SIMD2(speed.x, speed.y),
            depth: position.z, anchor: anchor)
        if !forces.isEmpty || !velocityRemaps.isEmpty {
            let localPointer = pointer.map { localOffset($0, from: anchor) }
            let initial = SceneParticleForceState(seed: s, age: 0, position: SIMD2(start.x, start.y),
                velocity: SIMD2(velocity.x, velocity.y))
            let pull = SIMD2(acceleration.x, acceleration.y)
            let neighbors = forces.contains(where: \.needsNeighbors)
                ? cache?.neighbors(system: id, excluding: index, at: time) ?? [] : []
            let step = { (state: SceneParticleForceState, interval: Double) -> SceneParticleForceState in
                var next = state
                let progress = state.age / max(0.001, timing.lifetime)
                for remap in velocityRemaps { next.velocity = remap.apply(to: next.velocity, progress: progress, seed: s) }
                var total = pull - state.velocity * drag
                for force in forces {
                    total += force.acceleration(position: state.position, time: timing.birth + state.age,
                        seed: s, pointer: localPointer, spectrum: audio?.spectrum,
                        velocity: state.velocity, neighbors: neighbors)
                }
                next.velocity += total * interval
                next.position += next.velocity * interval
                return next
            }
            let state = cache?.advance(system: id, index: index, from: initial, to: age, time: time, step: step)
                ?? SceneParticleForceCache.integrate(initial, to: age, step: step)
            result.offset = state.position
            result.velocity = state.velocity
        }
        if oscillationScaleRange.upperBound != 0 || oscillationScaleRange.lowerBound != 0 {
            func swing(_ salt: Double, _ mask: Double) -> Double {
                guard mask != 0 else { return 0 }
                let frequency = lerp(oscillationFrequencyRange.lowerBound, oscillationFrequencyRange.upperBound,
                    unitRandom(s + 9.7 + salt))
                let amplitude = lerp(oscillationScaleRange.lowerBound, oscillationScaleRange.upperBound,
                    unitRandom(s + 10.8 + salt))
                let phase = oscillationPhase + unitRandom(s + 16.4 + salt) * 2 * .pi
                return (cos(frequency * age + phase) - cos(phase)) * amplitude * mask
            }
            result.offset += SIMD2(swing(0, Double(oscillationMask.dx)), swing(0.37, Double(oscillationMask.dy)))
        }
        return result
    }

    private func displayPosition(_ motion: Motion) -> CGPoint {
        let x = motion.offset.x * Double(transformScale.width), y = motion.offset.y * Double(transformScale.height)
        let c = cos(transformRotation), s = sin(transformRotation)
        return CGPoint(x: motion.anchor.x + x * c - y * s, y: motion.anchor.y + x * s + y * c)
    }

    private func localOffset(_ point: CGPoint, from anchor: CGPoint) -> SIMD2<Double> {
        let x = point.x - anchor.x, y = point.y - anchor.y
        let c = cos(transformRotation), s = sin(transformRotation)
        func divide(_ value: Double, _ scale: CGFloat) -> Double { abs(scale) > 0.000001 ? value / Double(scale) : 0 }
        return SIMD2(divide(x * c + y * s, transformScale.width), divide(-x * s + y * c, transformScale.height))
    }

    func snapshot(index: Int, time: TimeInterval, canvasSize: CGSize,
        emitterHistory: SceneParticleEmitterHistory? = nil, pointer: CGPoint? = nil,
        cache: SceneParticleForceCache? = nil,
        audio: SceneParticleAudioState? = nil) -> SceneParticleSnapshot {
        let hidden = SceneParticleSnapshot(position: origin, size: .zero, velocity: .zero,
            color: .clear, opacity: 0, rotation: .zero, spriteFrameIndex: 0)
        guard let timing = timing(index: index, time: time, emitterHistory: emitterHistory,
            audio: audio), timing.alive,
            let motion = motion(index: index, timing: timing, age: timing.age, time: time,
                emitterHistory: emitterHistory, pointer: pointer, cache: cache, audio: audio) else { return hidden }
        let indexSeed = timing.seed, age = timing.age, lifetime = timing.lifetime
        let progress = lifetime > 0 ? age / lifetime : 0

        var particleSize = lerp(
            sizeRange.lowerBound, sizeRange.upperBound, pow(unitRandom(indexSeed + 5.3), sizeExponent))
        if let sizeStart, let sizeEnd {
            particleSize *= SceneParticleRamp(start: sizeStart, end: sizeEnd, startTime: sizeStartTime,
                endTime: sizeEndTime).value(at: progress)
        } else if let sizeChange {
            particleSize *= lerp(sizeChange.lowerBound, sizeChange.upperBound, progress)
        }
        for ramp in sizeRamps { particleSize *= max(0, ramp.value(at: progress)) }
        for (offset, oscillator) in sizeOscillators.enumerated() {
            particleSize *= oscillator.value(age: age, seed: indexSeed + 40 + Double(offset))
        }

        let fadeInAlpha = fadeIn > 0 ? min(1, (relativeFade ? progress : age) / fadeIn) : 1
        let fadeOutAlpha = relativeFade
            ? (fadeOut < 1 ? clamp((1 - progress) / max(0.000001, 1 - fadeOut), 0, 1) : 1)
            : (fadeOut > 0 ? min(1, (lifetime - age) / fadeOut) : 1)
        let mixedColor = colorMin.mix(with: colorMax, amount: pow(unitRandom(indexSeed + 6.4), colorExponent))
        var alpha = max(0, min(1, fadeInAlpha, fadeOutAlpha)) * opacity * mixedColor.alpha
            * lerp(alphaRange.lowerBound, alphaRange.upperBound, pow(unitRandom(indexSeed + 14.1), alphaExponent))
        for ramp in alphaRamps { alpha *= ramp.value(at: progress) }
        for (offset, oscillator) in alphaOscillators.enumerated() {
            alpha *= oscillator.value(age: age, seed: indexSeed + 50 + Double(offset))
        }
        alpha = clamp(alpha, 0, 1)

        var rgb = SIMD3(mixedColor.red, mixedColor.green, mixedColor.blue)
        if let hsvRange { rgb *= hsvRange.color(seed: indexSeed) }
        for ramp in colorRamps { rgb *= ramp.value(at: progress) }

        // Leaving the viewport does not teleport a particle back into the scene.
        var position = displayPosition(motion)
        var perspective = 1.0
        if perspectiveDistance > 0 {
            let depth = motion.depth * depthScale + originDepth
            guard perspectiveDistance - depth > 1 else { return hidden }
            perspective = perspectiveDistance / (perspectiveDistance - depth)
            let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            position = CGPoint(x: center.x + (position.x - center.x) * perspective,
                y: center.y + (position.y - center.y) * perspective)
        }

        let speed = simd_length(motion.velocity)
        let stretch = renderMode == .trail
            ? max(trailMinimum, min(speed * trailLength, trailMaximum)) : 1
        let localAngle: Double
        if renderMode == .trail {
            localAngle = atan2(motion.velocity.y, motion.velocity.x) + .pi / 2
        } else {
            localAngle = lerp(rotationRange.lowerBound, rotationRange.upperBound, unitRandom(indexSeed + 12.8))
                + (rotates ? angularTravel(seed: indexSeed, age: age) : 0)
        }
        // A non-uniform object scale stretches each sprite along its own axes.
        let sx = Double(transformScale.width), sy = Double(transformScale.height)
        let c = cos(localAngle), s = sin(localAngle)
        let across = SIMD2(c * sx, s * sy), along = SIMD2(-s * sx, c * sy)
        let direction = renderMode == .trail
            ? atan2(along.y, along.x) - .pi / 2 : atan2(across.y, across.x)
        let c2 = cos(transformRotation), s2 = sin(transformRotation)
        func canvas(_ vector: SIMD2<Double>) -> SIMD2<Double> {
            SIMD2(vector.x * c2 - vector.y * s2, vector.x * s2 + vector.y * c2) * (particleSize * perspective)
        }
        let vx = motion.velocity.x * sx, vy = motion.velocity.y * sy
        return SceneParticleSnapshot(
            position: position,
            size: CGSize(width: particleSize * simd_length(across) * perspective,
                height: particleSize * simd_length(along) * spriteAspectRatio * stretch * perspective),
            velocity: CGVector(dx: vx * c2 - vy * s2, dy: vx * s2 + vy * c2),
            color: ParticleColor(red: rgb.x, green: rgb.y, blue: rgb.z, alpha: 1).color,
            opacity: alpha,
            rotation: .radians(direction + transformRotation),
            spriteFrameIndex: animateSequence
                ? Int(progress * sequenceMultiplier * Double(max(1, spriteFrames.count))) % max(1, spriteFrames.count)
                : Int(unitRandom(indexSeed + 11.9) * Double(max(spriteFrames.count, 1))),
            tint: rgb * brightness,
            right: canvas(across),
            down: canvas(along) * (spriteAspectRatio * stretch),
            age: age
        )
    }

    private func angularTravel(seed: Double, age: Double) -> Double {
        let initial = lerp(angularVelocityRange.lowerBound, angularVelocityRange.upperBound,
            unitRandom(seed + 13.9))
        guard angularDrag > 0.0001 else { return initial * age + angularForce * age * age * 0.5 }
        let travel = (1 - exp(-angularDrag * age)) / angularDrag
        return initial * travel + angularForce * (age - travel) / angularDrag
    }

    private func startOffset(seed: Double) -> SIMD3<Double> {
        func signed(_ value: Double, _ sign: Double) -> Double {
            sign == 0 ? value : abs(value) * (sign < 0 ? -1 : 1)
        }
        var offset: SIMD3<Double>
        let half = SIMD3(Double(emitterSize.width) / 2, Double(emitterSize.height) / 2, emitterDepth / 2)
        if emitterShape == .sphere {
            let angle = unitRandom(seed + 7.5) * .pi * 2
            let radius = sqrt(lerp(emitterInner * emitterInner, 1, unitRandom(seed + 8.6)))
            let z = emitterDepth > 0 ? unitRandom(seed + 8.9) * 2 - 1 : 0
            let ring = sqrt(max(0, 1 - z * z))
            offset = SIMD3(cos(angle) * ring, sin(angle) * ring, z) * radius * half
        } else {
            func side(_ salt: Double) -> Double {
                let value = unitRandom(seed + salt) * 2 - 1
                return emitterInner > 0
                    ? (value < 0 ? -1 : 1) * (emitterInner + (1 - emitterInner) * abs(value)) : value
            }
            offset = SIMD3(side(7.5), side(8.6), side(8.9)) * half
        }
        offset = SIMD3(signed(offset.x, emitterSign.x), signed(offset.y, emitterSign.y), signed(offset.z, emitterSign.z))
        return offset + emitterOffset
    }
}

enum SceneParticleStyle {
    case dust
    case lightShaft
    case rain
    case splash
    case droplet
    case snow
    case ember
    case star
    case smoke
    case fog
    case generic

    init(path: String) {
        let lower = path.lowercased()
        if lower.contains("dust") || lower.contains("mote") {
            self = .dust
        } else if lower.contains("lightshaft") || lower.contains("light_shafts") {
            self = .lightShaft
        } else if lower.contains("droplet") || lower.contains("spray") {
            self = .droplet
        } else if lower.contains("splash") || lower.contains("ripple") {
            self = .splash
        } else if lower.contains("rain") {
            self = .rain
        } else if lower.contains("snow") {
            self = .snow
        } else if lower.contains("ember") || lower.contains("ash") || lower.contains("fire") {
            self = .ember
        } else if lower.contains("star") {
            self = .star
        } else if lower.contains("smoke") {
            self = .smoke
        } else if lower.contains("fog") || lower.contains("mist") {
            self = .fog
        } else {
            self = .generic
        }
    }
}

enum SceneParticleEmitterShape {
    case box
    case sphere
}

enum SceneParticleRenderMode {
    case sprite
    case trail
    case rope
    /// Every particle draws a ribbon along its own path.
    case ropeTrail
}

struct ParticleColor {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(red: Double, green: Double, blue: Double, alpha: Double) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    init?(vector: [Double]) {
        guard vector.count >= 3 else { return nil }
        let divisor: Double = vector.prefix(3).contains { $0 > 1 } ? 255 : 1
        self.init(
            red: max(0, min(1, vector.value(at: 0, fallback: 1) / divisor)),
            green: max(0, min(1, vector.value(at: 1, fallback: 1) / divisor)),
            blue: max(0, min(1, vector.value(at: 2, fallback: 1) / divisor)),
            alpha: max(0, min(1, vector.value(at: 3, fallback: 1))))
    }

    var color: Color {
        Color(
            red: max(0, min(1, red)),
            green: max(0, min(1, green)),
            blue: max(0, min(1, blue)))
    }

    func multiplied(by other: ParticleColor) -> ParticleColor {
        ParticleColor(red: red * other.red, green: green * other.green, blue: blue * other.blue,
            alpha: alpha * other.alpha)
    }

    func mix(with other: ParticleColor, amount: Double) -> ParticleColor {
        ParticleColor(
            red: lerp(red, other.red, amount),
            green: lerp(green, other.green, amount),
            blue: lerp(blue, other.blue, amount),
            alpha: lerp(alpha, other.alpha, amount))
    }

    static let white = ParticleColor(red: 1, green: 1, blue: 1, alpha: 1)
    static let warm = ParticleColor(red: 1, green: 0.86, blue: 0.58, alpha: 1)
    static let cool = ParticleColor(red: 0.72, green: 0.85, blue: 1, alpha: 1)
}

struct SceneParticleRefraction {
    let normalFrames: [NSImage]
    let amount: Double
}

private struct ParticleMaterialInfo {
    let spriteFrames: [NSImage]
    let spriteAspectRatio: Double
    let opacityMultiplier: Double
    let brightness: Double
    let additiveBlending: Bool
    let refraction: SceneParticleRefraction?

    init(
        spriteFrames: [NSImage] = [],
        opacityMultiplier: Double = 1,
        brightness: Double = 1,
        additiveBlending: Bool = false,
        refraction: SceneParticleRefraction? = nil
    ) {
        self.spriteFrames = spriteFrames
        if let firstFrame = spriteFrames.first, firstFrame.size.width > 0 {
            spriteAspectRatio = Double(firstFrame.size.height / firstFrame.size.width)
        } else {
            spriteAspectRatio = 1
        }
        self.opacityMultiplier = opacityMultiplier
        self.brightness = brightness
        self.additiveBlending = additiveBlending
        self.refraction = refraction
    }
}

extension SceneRenderLayer {
    func runtimeState(at time: TimeInterval, settings: SceneRenderDebugSettings)
        -> SceneLayerRuntimeState
    {
        var state = SceneLayerRuntimeState()
        let colorStrength = settings.colorAdjustmentStrength

        for effect in effects where effect.isVisible(settings: settings) {
            // The translated pass already applies its authored motion and color.
            if effect.hasAuthoritativeShaderPasses { continue }
            switch effect.kind {
            case .shake:
                // Shake is handled in pixel space by the shader runtime pass.
                // Do not add transform-level motion here; it causes whole-layer drift/zoom artifacts.
                break
            case .pulse:
                let speed = effect.double(
                    ["speed", "frequency"], fallback: 1.6, at: time, settings: settings)
                let amount = effect.double(
                    ["amount", "strength", "scale"], fallback: 0.045, at: time, settings: settings)
                let phase = sin(time * speed * .pi * 2)
                let normalizedPulse = clamp((phase + 1) * 0.5, 0, 1)
                if effect.bool(["pulsealpha"], fallback: true) {
                    state.opacity *= max(
                        0,
                        min(1.35, 1 + phase * amount * colorStrength))
                }
                if effect.bool(["pulsecolor"], fallback: effect.hasValue(["tintlow", "tinthigh"])) {
                    let low = effect.particleColor(
                        ["tintlow", "colorlow"], fallback: .white, at: time, settings: settings)
                    let high = effect.particleColor(
                        ["tinthigh", "colorhigh"], fallback: low, at: time, settings: settings)
                    let alpha = clamp(
                        effect.double(
                            ["alpha", "opacity"], fallback: high.alpha, at: time, settings: settings
                        ), 0, 1)
                    state.tint =
                        ParticleColor.white
                        .mix(with: low.mix(with: high, amount: normalizedPulse), amount: alpha)
                        .color
                }
            case .scroll:
                // Scroll is a pixel-space shader effect. Applying it as a layer offset as well
                // doubles the movement and can desync masks.
                break
            case .water, .foliage:
                if effect.primaryMaskImage == nil {
                    let speed = effect.double(
                        ["speed", "frequency"], fallback: 1.2, at: time, settings: settings)
                    let amount = effect.double(
                        ["strength", "amplitude", "amount"], fallback: 5, at: time,
                        settings: settings)
                    state.offset.width += CGFloat(sin(time * speed * .pi * 2) * amount)
                    state.rotation += sin(time * speed * .pi * 2) * amount * 0.0025
                }
            case .waterFlow:
                // Waterflow is a pure pixel-space flow-map warp — no transform-level offset needed.
                break
            case .blur:
                state.blur += CGFloat(
                    effect.double(
                        ["radius", "size", "strength", "amount"], fallback: 4, at: time,
                        settings: settings)
                        * colorStrength)
            case .tint:
                let tint = effect.particleColor(
                    ["color", "tint", "colorize"], fallback: .white, at: time, settings: settings)
                let alpha = clamp(
                    effect.double(
                        ["alpha", "opacity", "strength"], fallback: tint.alpha, at: time,
                        settings: settings), 0, 1)
                state.tint = ParticleColor.white.mix(with: tint, amount: alpha).color
                state.saturation *= lerp(
                    1, effect.double(["saturation"], fallback: 1.08, at: time, settings: settings),
                    colorStrength)
            case .vhs:
                state.contrast *= lerp(
                    1, effect.double(["contrast"], fallback: 1.08, at: time, settings: settings),
                    colorStrength)
                state.saturation *= lerp(
                    1, effect.double(["saturation"], fallback: 0.9, at: time, settings: settings),
                    colorStrength)
                let amount = effect.double(
                    ["strength", "amount"], fallback: 2.5, at: time, settings: settings)
                state.offset.width += CGFloat(sin(time * 32) * amount)
            case .filmGrain:
                state.contrast *= lerp(
                    1, effect.double(["contrast"], fallback: 1.03, at: time, settings: settings),
                    colorStrength)
            case .shine, .godRays, .lightShafts:
                state.brightness +=
                    effect.double(
                        ["brightness", "strength"], fallback: 0.03, at: time, settings: settings)
                    * colorStrength
            case .iris:
                if effect.primaryMaskImage == nil {
                    let speed = effect.double(
                        ["speed", "frequency"], fallback: 0.8, at: time, settings: settings)
                    let amount = effect.double(
                        ["strength", "amount"], fallback: 0.035, at: time, settings: settings)
                    let pulse = 1 + sin(time * speed * .pi * 2) * amount
                    state.scale.width *= pulse
                    state.scale.height *= pulse
                }
            case .refraction:
                state.contrast *= lerp(1, 1.02, colorStrength)
            case .blend:
                state.opacity *= lerp(
                    1,
                    effect.double(
                        ["opacity", "strength"], fallback: 0.92, at: time, settings: settings),
                    colorStrength)
                state.contrast *= lerp(
                    1, effect.double(["contrast"], fallback: 1.05, at: time, settings: settings),
                    colorStrength)
            case .nitro:
                state.brightness +=
                    effect.double(
                        ["brightness", "strength"], fallback: 0.06, at: time, settings: settings)
                    * colorStrength
                state.saturation *= lerp(
                    1, effect.double(["saturation"], fallback: 1.08, at: time, settings: settings),
                    colorStrength)
            case .spin:
                let source = effect.source.lowercased()
                if source.contains("rotate3d") || source.contains("rotate2d") {
                    break
                }
                let speed = effect.double(
                    ["speed", "rate"], fallback: 0.35, at: time, settings: settings)
                state.rotation += time * speed
            case .chromatic:
                state.saturation *= lerp(
                    1,
                    effect.double(
                        ["saturation", "strength"], fallback: 1.12, at: time, settings: settings),
                    colorStrength)
                state.contrast *= lerp(1, 1.04, colorStrength)
            case .contrast:
                state.contrast *= lerp(
                    1,
                    effect.double(
                        ["contrast", "strength"], fallback: 1.12, at: time, settings: settings),
                    colorStrength)
                state.brightness +=
                    effect.double(["brightness"], fallback: 0, at: time, settings: settings)
                    * colorStrength
            case .skew, .caustics, .shimmer, .audioBar, .fluidSimulation:
                // These are handled in pixel space by the shader/Metal effect paths.
                break
            case .xray:
                continue
            case .generic:
                state.brightness +=
                    effect.double(["brightness"], fallback: 0, at: time, settings: settings)
                    * colorStrength
                state.contrast *= lerp(
                    1, effect.double(["contrast"], fallback: 1, at: time, settings: settings),
                    colorStrength)
                state.saturation *= lerp(
                    1, effect.double(["saturation"], fallback: 1, at: time, settings: settings),
                    colorStrength)
            }
        }

        for animationLayer in animationLayers where animationLayer.visible != false {
            apply(animationLayer: animationLayer, to: &state, time: time)
        }

        state.opacity = max(0, min(1, state.opacity))
        state.contrast = max(0, state.contrast)
        state.saturation = max(0, state.saturation)
        return state
    }

    private func apply(
        animationLayer: SceneObjectAnimationLayer,
        to state: inout SceneLayerRuntimeState,
        time: TimeInterval
    ) {
        let name = (animationLayer.name ?? "").lowercased()
        let rate = max(0.05, animationLayer.rate ?? 1)
        let blend = clamp(animationLayer.blend ?? 1, 0, 1)
        let phase = sin(time * rate * .pi * 2)

        if name.contains("breath") || name.contains("breathe") {
            let scaleAmount = 0.0085 * blend
            let verticalAmount = fallbackSize.height * 0.0028 * blend
            let rotationAmount = 0.006 * blend
            let pulse = 1 + phase * scaleAmount
            state.scale.width *= pulse
            state.scale.height *= pulse
            state.offset.height -= CGFloat(phase * verticalAmount)
            state.rotation += phase * rotationAmount
            return
        }

        if name.contains("pulse") {
            let scaleAmount = 0.012 * blend
            let pulse = 1 + phase * scaleAmount
            state.scale.width *= pulse
            state.scale.height *= pulse
        }
    }
}

private func sceneColor(from value: String) -> Color {
    let components = value
        .split { $0 == " " || $0 == "\t" || $0 == "," }
        .compactMap { Double($0) }
    guard components.count >= 3 else {
        return Color(red: 0.12, green: 0.08, blue: 1.0)
    }
    return Color(
        red: clamp(components[0], 0, 1),
        green: clamp(components[1], 0, 1),
        blue: clamp(components[2], 0, 1))
}

private func sceneColorString(from color: Color) -> String {
    let nsColor = NSColor(color).usingColorSpace(.deviceRGB) ?? NSColor(
        red: 0.12,
        green: 0.08,
        blue: 1.0,
        alpha: 1)
    return String(
        format: "%.6f %.6f %.6f",
        Double(nsColor.redComponent),
        Double(nsColor.greenComponent),
        Double(nsColor.blueComponent))
}

@MainActor
final class SceneWallpaperModel: ObservableObject {
    @Published var state: SceneLoadState = .idle
    @Published var audioTracks: [SceneAudioTrackDescriptor] = []

    private var transparentImagesBySize: [String: NSImage] = [:]
    private static weak var activeAudioOwner: SceneWallpaperModel?

    private struct AudioCandidate {
        let path: String
        let loop: Bool
        let defaultVolume: Double
        let objectDebugName: String

        var id: String {
            path.lowercased()
        }
    }

    private var audioPlayers: [AVAudioPlayer] = []
    private var audioMeterTimer: Timer?
    private weak var scriptRuntime: SceneScriptRuntime?
    private var muted = false
    private var audioSettings = SceneAudioSettings()
    private var audioCandidates: [AudioCandidate] = []
    private var audioStore: SceneAssetStore?

    private func makeScriptProgram(_ data: Data) -> SceneScriptProgram? {
        SceneScriptProgram(sceneData: data) { value in
            guard let data = try? JSONSerialization.data(withJSONObject: value),
                let decoded = try? JSONDecoder().decode(SceneJSONValue.self, from: data) else { return nil }
            return SceneScriptValue(value: decoded)?.id
        }
    }

    private func startScripts(_ program: SceneScriptProgram?, runtime: SceneScriptRuntime,
        diagnostics: ScenePlayerDiagnostics) async {
        runtime.scriptMessageHandler = { [weak diagnostics] in $0.hasPrefix("log: ") ? diagnostics?.info("SceneScript", $0) : diagnostics?.warning("SceneScript", $0) }
        if await !runtime.startScripts(program) {
            diagnostics.warning("SceneScript", "The scene's scripts could not be started.")
        }
    }

    func load(
        project: WallpaperProject,
        textureSelectionMode: SceneTextureSelectionMode,
        scriptRuntime: SceneScriptRuntime,
        audioSettings: SceneAudioSettings
    ) async {
        if Self.activeAudioOwner !== self {
            Self.activeAudioOwner?.stopAudio()
            Self.activeAudioOwner = self
        }
        state = .loading
        transparentImagesBySize.removeAll()
        stopAudio()
        audioTracks = []
        audioCandidates = []
        audioStore = nil
        self.scriptRuntime = scriptRuntime
        self.audioSettings = audioSettings
        let projectControls = projectUserPropertyControls(from: project)
        scriptRuntime.configure(controls: projectControls, project: project.settingsKey)
        scriptRuntime.enabled = true
        let diagnostics = ScenePlayerDiagnostics()
        diagnostics.info("Load", "Starting scene player for \(project.rootURL.lastPathComponent)")

        do {
            // If this project is a legacy "preset" project (no scene.json,
            // only a `preset` object in project.json) build a simple render
            // document directly from the preset values instead of requiring
            // a scene package.
            if project.kind == .preset {
                let document = try runStage("Preset Document", diagnostics: diagnostics) {
                    try buildDocumentFromPreset(project: project, diagnostics: diagnostics)
                }
                state = .loaded(document)
                if !muted { /* no audio for presets */  }
                startAudioMeteringIfNeeded()
                diagnostics.info("Load", "Preset player loaded")
                return
            }

            let sourceKey = ScenePlayerCache.shared.sourceKey(for: project)
            let documentCacheKey = SceneRenderDocumentCacheKey(
                sourceKey: sourceKey,
                textureSelectionMode: textureSelectionMode.rawValue)
            if let cached = ScenePlayerCache.shared.cachedDocument(for: documentCacheKey) {
                diagnostics.info("Cache", "Reusing decoded scene document")
                copyCachedFailures(from: cached.document.diagnostics, into: diagnostics)
                scriptRuntime.configure(controls: projectControls + cached.scriptControls, project: project.settingsKey)
                scriptRuntime.enabled = true
                await startScripts(cached.scriptProgram, runtime: scriptRuntime, diagnostics: diagnostics)
                try runStage("Audio", diagnostics: diagnostics) {
                    prepareAudio(
                        from: cached.scene.objects, store: cached.store, diagnostics: diagnostics)
                }
                state = .loaded(cached.document.restarted(diagnostics: diagnostics))
                if !muted {
                    audioPlayers.forEach { $0.play() }
                }
                startAudioMeteringIfNeeded()
                diagnostics.info("Load", "Scene player loaded from cache")
                return
            }

            let store = try runStage("Assets", diagnostics: diagnostics) {
                try ScenePlayerCache.shared.assetStore(for: sourceKey) {
                    try SceneAssetStore(project: project, cacheKey: sourceKey.storeKey)
                }
            }
            diagnostics.info(
                "Assets",
                store.assetRootDescriptions.isEmpty
                    ? "No default asset roots discovered"
                    : "Default asset roots: \(store.assetRootDescriptions.joined(separator: " | "))"
            )
            let scenePath: String
            if let projectFile = project.projectFile, !projectFile.isEmpty {
                scenePath = projectFile
            } else {
                scenePath = "scene.json"
            }
            diagnostics.info("Scene JSON", "Resolving \(scenePath)")
            let sceneData = try runStage("Scene JSON", diagnostics: diagnostics) {
                try store.data(for: scenePath)
            }
            let scriptProgram = makeScriptProgram(sceneData)
            let scene = try runStage("Decode", diagnostics: diagnostics) {
                try JSONDecoder().decode(WallpaperEngineScene.self, from: scriptProgram?.sceneData ?? sceneData)
            }
            let scriptControls = sceneScriptControls(from: scene)
            scriptRuntime.configure(controls: projectControls + scriptControls, project: project.settingsKey)
            scriptRuntime.enabled = true
            await startScripts(scriptProgram, runtime: scriptRuntime, diagnostics: diagnostics)
            diagnostics.info(
                "Scripts",
                projectControls.isEmpty && scriptControls.isEmpty
                    ? "No SceneScript or project user values found"
                    : "Registered \(projectControls.count + scriptControls.count) SceneScript/project value group(s)"
            )
            var document = try await runStage("Render Document", diagnostics: diagnostics) {
                try await buildDocument(
                    scene: scene,
                    project: project,
                    store: store,
                    textureSelectionMode: textureSelectionMode,
                    diagnostics: diagnostics)
            }
            document.hasAudioScripts = sceneData.range(of: Data("registerAudioBuffers".utf8)) != nil
            ScenePlayerCache.shared.storeDocument(
                SceneCachedRenderDocument(
                    store: store,
                    scene: scene,
                    scriptControls: scriptControls,
                    scriptProgram: scriptProgram,
                    document: document),
                for: documentCacheKey)
            try runStage("Audio", diagnostics: diagnostics) {
                prepareAudio(from: scene.objects, store: store, diagnostics: diagnostics)
            }
            state = .loaded(document)
            if !muted {
                audioPlayers.forEach { $0.play() }
            }
            startAudioMeteringIfNeeded()
            diagnostics.info("Load", "Scene player loaded")
        } catch {
            let message = error.localizedDescription
            diagnostics.error("Load", message)
            state = .failed(message)
        }
    }

    /// Loads the same scene graph used by playback, compiles every discovered shader
    /// pass out of process, then asks Metal to compile the generated MSL. It never
    /// fails fast, so the corpus test can attribute every incompatible pass to its
    /// wallpaper, layer, effect, and pass index.
    func validateShaderCorpus(project: WallpaperProject) async -> SceneShaderCorpusResult {
        let diagnostics = ScenePlayerDiagnostics()
        do {
            if project.kind == .preset {
                _ = try buildDocumentFromPreset(project: project, diagnostics: diagnostics)
                return SceneShaderCorpusResult(
                    projectPath: project.rootURL.path,
                    title: project.title,
                    passCount: 0,
                    compiledPassCount: 0,
                    failures: [],
                    loadFailure: nil)
            }
            let sourceKey = ScenePlayerCache.shared.sourceKey(for: project)
            let store = try ScenePlayerCache.shared.assetStore(for: sourceKey) {
                try SceneAssetStore(project: project, cacheKey: sourceKey.storeKey)
            }
            let scenePath = project.projectFile?.isEmpty == false
                ? project.projectFile! : "scene.json"
            let sceneData = try store.data(for: scenePath)
            let scene = try JSONDecoder().decode(WallpaperEngineScene.self, from: sceneData)
            let document = try await buildDocument(
                scene: scene,
                project: project,
                store: store,
                textureSelectionMode: .automatic,
                diagnostics: diagnostics)

            var failures: [SceneShaderCorpusFailure] = []
            var passCount = 0
            var compiledPassCount = 0
            let metalDevice = MTLCreateSystemDefaultDevice()

            for layer in document.layers {
                for effect in layer.effects {
                    for pass in effect.shaderPasses.sorted(by: { $0.index < $1.index }) {
                        passCount += 1
                        var passMessages = pass.diagnostics.filter {
                            $0.localizedCaseInsensitiveContains("shader compiler helper failed")
                                || $0.localizedCaseInsensitiveContains("missing shader stage")
                        }
                        if pass.mslTranslation.vertexSource == nil {
                            passMessages.append("No translated Metal vertex source was produced.")
                        }
                        if pass.mslTranslation.fragmentSource == nil {
                            passMessages.append("No translated Metal fragment source was produced.")
                        }
                        if let device = metalDevice {
                            var stageLibraries: [String: MTLLibrary] = [:]
                            for (stage, source) in [
                                ("vertex", pass.mslTranslation.vertexSource),
                                ("fragment", pass.mslTranslation.fragmentSource),
                            ] {
                                guard let source else { continue }
                                do {
                                    stageLibraries[stage] = try await device.makeLibrary(
                                        source: source,
                                        options: nil)
                                } catch {
                                    passMessages.append(
                                        "Metal rejected generated \(stage) source: \(error.localizedDescription)")
                                }
                            }
                            if let vertexResult = pass.compiledVertex,
                                let fragmentResult = pass.compiledFragment,
                                let vertexFunction = stageLibraries["vertex"]?.makeFunction(
                                    name: vertexResult.entryPoint),
                                let fragmentFunction = stageLibraries["fragment"]?.makeFunction(
                                    name: fragmentResult.entryPoint)
                            {
                                let descriptor = MTLRenderPipelineDescriptor()
                                descriptor.vertexFunction = vertexFunction
                                descriptor.fragmentFunction = fragmentFunction
                                descriptor.vertexDescriptor = corpusVertexDescriptor(for: pass)
                                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                                do {
                                    var pipelineReflection: MTLAutoreleasedRenderPipelineReflection?
                                    _ = try device.makeRenderPipelineState(
                                        descriptor: descriptor,
                                        options: [],
                                        reflection: &pipelineReflection)
                                } catch {
                                    passMessages.append(
                                        "Metal rejected generated render pipeline: \(error.localizedDescription)")
                                }
                            } else if pass.mslTranslation.vertexSource != nil
                                && pass.mslTranslation.fragmentSource != nil
                            {
                                passMessages.append(
                                    "Generated Metal stages did not expose their reflected entry points.")
                            }
                        } else {
                            passMessages.append("No Metal device is available for generated-MSL validation.")
                        }

                        let uniqueMessages = Array(Set(passMessages)).sorted()
                        if uniqueMessages.isEmpty {
                            compiledPassCount += 1
                        } else {
                            failures.append(contentsOf: uniqueMessages.map { message in
                                SceneShaderCorpusFailure(
                                    layer: layer.debugDisplayName,
                                    effect: effect.source,
                                    passIndex: pass.index,
                                    shaderName: pass.shaderName,
                                    message: message)
                            })
                        }
                    }
                }
            }

            return SceneShaderCorpusResult(
                projectPath: project.rootURL.path,
                title: project.title,
                passCount: passCount,
                compiledPassCount: compiledPassCount,
                failures: failures,
                loadFailure: nil)
        } catch {
            return SceneShaderCorpusResult(
                projectPath: project.rootURL.path,
                title: project.title,
                passCount: 0,
                compiledPassCount: 0,
                failures: [],
                loadFailure: error.localizedDescription)
        }
    }

    private func corpusVertexDescriptor(for pass: SceneShaderRuntimePass) -> MTLVertexDescriptor {
        let descriptor = MTLVertexDescriptor()
        for (name, location) in pass.compiledVertex?.reflection.stageInputs ?? [:] {
            let sourceEntry = pass.reflection.attributes.first {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }
            let lowerName = name.lowercased()
            let attribute = descriptor.attributes[location]!
            if lowerName.contains("position") || lowerName.contains("pos") {
                attribute.format = .float3
                attribute.offset = 0
            } else {
                attribute.format = sourceEntry?.typeName.lowercased() == "vec4" ? .float4 : .float2
                attribute.offset = 12
            }
            attribute.bufferIndex = 30
        }
        descriptor.layouts[30].stride = 28
        descriptor.layouts[30].stepFunction = .perVertex
        return descriptor
    }

    func setMuted(_ muted: Bool) {
        self.muted = muted
        if muted {
            audioPlayers.forEach { $0.pause() }
            scriptRuntime?.decayAudio()
        } else {
            audioPlayers.forEach { $0.play() }
            startAudioMeteringIfNeeded()
        }
    }

    func stopAudio() {
        audioMeterTimer?.invalidate()
        audioMeterTimer = nil
        audioPlayers.forEach { $0.stop() }
        audioPlayers.removeAll()
        if Self.activeAudioOwner === self {
            Self.activeAudioOwner = nil
        }
    }

    func applyAudioSettings(_ settings: SceneAudioSettings) {
        audioSettings = settings
        guard !audioCandidates.isEmpty else { return }
        rebuildAudioPlayers(diagnostics: nil)
    }

    private func runStage<T>(
        _ stage: String,
        diagnostics: ScenePlayerDiagnostics,
        operation: () throws -> T
    ) throws -> T {
        diagnostics.info(stage, "Started")
        do {
            let result = try operation()
            diagnostics.info(stage, "Finished")
            return result
        } catch {
            diagnostics.error(stage, error.localizedDescription)
            throw ScenePlayerStageError(stage: stage, underlying: error)
        }
    }

    private func runStage<T>(
        _ stage: String,
        diagnostics: ScenePlayerDiagnostics,
        operation: () async throws -> T
    ) async throws -> T {
        diagnostics.info(stage, "Started")
        do {
            let result = try await operation()
            diagnostics.info(stage, "Finished")
            return result
        } catch {
            diagnostics.error(stage, error.localizedDescription)
            throw ScenePlayerStageError(stage: stage, underlying: error)
        }
    }

    private func copyCachedFailures(
        from cachedDiagnostics: ScenePlayerDiagnostics,
        into diagnostics: ScenePlayerDiagnostics
    ) {
        for entry in cachedDiagnostics.entries where entry.severity != .info {
            diagnostics.add(entry.severity, stage: entry.stage, message: entry.message)
        }
    }

    private func startAudioMeteringIfNeeded() {
        guard audioMeterTimer == nil, !audioPlayers.isEmpty else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateAudioMeters()
            }
        }
        audioMeterTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateAudioMeters() {
        guard !muted else {
            scriptRuntime?.decayAudio()
            return
        }
        let levels =
            audioPlayers
            .filter(\.isPlaying)
            .map { $0.normalizedMeterLevels() }
        guard !levels.isEmpty else {
            scriptRuntime?.decayAudio()
            return
        }
        let average = levels.map(\.average).reduce(0, +) / Double(levels.count)
        let peak = levels.map(\.peak).max() ?? average
        scriptRuntime?.setAudioLevel(average, peak: peak)
    }

    private func buildDocument(
        scene: WallpaperEngineScene,
        project: WallpaperProject,
        store: SceneAssetStore,
        textureSelectionMode: SceneTextureSelectionMode,
        diagnostics: ScenePlayerDiagnostics
    ) async throws
        -> SceneRenderDocument
    {
        let canvasSize =
            scene.general?.orthogonalprojection?.size ?? CGSize(width: 1920, height: 1080)
        let perspectiveFocalLength = scene.general?.perspectiveFocalLength(for: canvasSize) ?? 4_096
        var layers: [SceneRenderLayer] = []
        var particleSystems: [SceneParticleSystem] = []
        var effectCount = 0
        var particleCount = 0
        var soundCount = 0
        var objectsByID: [Int: WallpaperEngineSceneObject] = [:]
        var transformSourcesByID: [Int: SceneTransformSource] = [:]
        for object in scene.objects {
            if let id = object.id {
                objectsByID[id] = object
            }
        }
        let offscreenRenderTargetObjectIDs = Set(referencedXRayRenderTargetObjectIDs(in: scene))
        let xrayRenderTargetContents = await makeXRayRenderTargetContents(
            scene: scene,
            store: store,
            textureSelectionMode: textureSelectionMode,
            diagnostics: diagnostics)

        for (index, object) in scene.objects.enumerated() {
            let capturesComposition = object.id.map { offscreenRenderTargetObjectIDs.contains($0) } == true
                && utilityLayerAlias(from: object.image ?? object.model ?? "") == "composelayer"
            guard object.visible != false || object.visibilityBinding != nil || capturesComposition || object.keepsHiddenLayer else { continue }
            if object.particle != nil {
                particleCount += 1
                do {
                    var systems = try await makeParticleSystems(
                        object: object,
                        index: index,
                        fallbackCanvasSize: canvasSize,
                        perspectiveFocalLength: perspectiveFocalLength,
                        objectsByID: objectsByID,
                        store: store,
                        diagnostics: diagnostics)
                    let parallaxSource = makeTransformSource(for: object, fallbackCanvasSize: canvasSize,
                        objectsByID: objectsByID, cache: &transformSourcesByID)
                    for index in systems.indices { systems[index].parallaxSource = parallaxSource }
                    if !systems.isEmpty {
                        particleSystems.append(contentsOf: systems)
                    } else {
                        diagnostics.warning(
                            "Particles",
                            "Skipped particle object \(object.debugName(index: index)): no renderable particle data"
                        )
                    }
                } catch {
                    diagnostics.warning(
                        "Particles",
                        "Skipped particle object \(object.debugName(index: index)): \(error.localizedDescription)"
                    )
                }
            }
            if let effects = object.effects { effectCount += effects.count }
            if let sound = object.sound, !sound.isEmpty { soundCount += 1 }
            if let objectID = object.id, offscreenRenderTargetObjectIDs.contains(objectID), !capturesComposition {
                continue
            }
            let transformSource = makeTransformSource(
                for: object,
                fallbackCanvasSize: canvasSize,
                objectsByID: objectsByID,
                cache: &transformSourcesByID)
            if let visualPath = object.image ?? object.model {
                do {
                    if var layer = try await makeLayer(
                        object: object,
                        transformSource: transformSource,
                        modelPath: visualPath,
                        perspectiveFocalLength: perspectiveFocalLength,
                        index: index,
                        fallbackCanvasSize: canvasSize,
                        objectsByID: objectsByID,
                        store: store,
                        textureSelectionMode: textureSelectionMode,
                        xrayRenderTargetContents: xrayRenderTargetContents,
                        diagnostics: diagnostics)
                    {
                        layer.userTextureProperty = object.instance?.objectValue?["usertextures"]?.arrayValue?.first?.flexibleString
                        layer.visibilityChain = visibilityChain(of: object, index: index, objectsByID: objectsByID)
                        layer.tintSource = object.colorValue?.objectValue == nil ? nil : object.colorValue
                        layer.captureOnly = capturesComposition
                        layers.append(layer)
                    } else {
                        diagnostics.warning(
                            "Layer",
                            "Skipped visual object \(object.debugName(index: index)) at \(visualPath): no renderable content"
                        )
                    }
                } catch {
                    diagnostics.warning(
                        "Layer",
                        "Skipped visual object \(object.debugName(index: index)) at \(visualPath): \(error.localizedDescription)"
                    )
                }
            } else if object.text != nil {
                do {
                    if var layer = try await makeTextLayer(
                        object: object,
                        transformSource: transformSource,
                        index: index,
                        fallbackCanvasSize: canvasSize,
                        objectsByID: objectsByID,
                        store: store, diagnostics: diagnostics)
                    {
                        layer.visibilityChain = visibilityChain(of: object, index: index, objectsByID: objectsByID)
                        layers.append(layer)
                    } else {
                        diagnostics.warning(
                            "Text",
                            "Skipped text object \(object.debugName(index: index)): no renderable text"
                        )
                    }
                } catch {
                    diagnostics.warning(
                        "Text",
                        "Skipped text object \(object.debugName(index: index)): \(error.localizedDescription)"
                    )
                }
            }
        }

        if layers.isEmpty,
            let fallbackLayer = makePreviewFallbackLayer(project: project, canvasSize: canvasSize)
        {
            layers.append(fallbackLayer)
            diagnostics.warning("Layer", "No scene layers were renderable; using preview fallback")
        } else if layers.isEmpty {
            diagnostics.error(
                "Layer", "No scene layers were renderable and no preview fallback exists")
        }

        var attachmentPoses: [Int: ScenePuppetAttachmentPose] = [:]
        for layer in layers {
            if let id = layer.transformSource?.objectID, case .puppet(let puppet) = layer.content {
                attachmentPoses[id] = ScenePuppetAttachmentPose(model: puppet.model, layers: layer.animationLayers)
            }
        }
        for object in scene.objects {
            guard let id = object.id, let parent = object.parent, let name = object.attachment,
                let pose = attachmentPoses[parent],
                let attachment = pose.model.attachments[name] else { continue }
            transformSourcesByID[id]?.attachmentMatrix = { time, settings in
                pose.matrix(bone: attachment.bone, at: time, settings: settings).map { $0 * attachment.matrix }
            }
        }

        var lights: [SceneLight] = []
        for (index, object) in scene.objects.enumerated() {
            guard let light = object.light, let kind = SceneLight.Kind(rawValue: light.kind) else { continue }
            lights.append(SceneLight(kind: kind,
                transform: makeTransformSource(for: object, fallbackCanvasSize: canvasSize,
                    objectsByID: objectsByID, cache: &transformSourcesByID),
                visibility: visibilityChain(of: object, index: index, objectsByID: objectsByID),
                color: object.colorValue, intensity: light.intensity, radius: light.radius, exponent: light.exponent,
                innerCone: light.innerCone, outerCone: light.outerCone))
        }
        // Without a light this app cannot draw, lit layers would be far too dark. Show them plain.
        if lights.count > SceneLighting.maximumLights
            || scene.objects.contains(where: { $0.light.map { SceneLight.Kind(rawValue: $0.kind) == nil } ?? false }) {
            lights = []
            for index in layers.indices { layers[index].lighting = nil }
            diagnostics.warning("Lighting", "This scene has lights that are not supported yet, so it is shown without lighting.")
        } else if lights.isEmpty {
            for index in layers.indices { layers[index].lighting = nil }
        }

        let document = SceneRenderDocument(
            startedAt: Date(),
            canvasSize: canvasSize,
            backgroundColor: scene.general?.clearColor ?? Color.black,
            sceneSettings: SceneSceneSettings(general: scene.general),
            cameraTransforms: scene.camera,
            perspectiveFocalLength: perspectiveFocalLength,
            layers: layers,
            particleSystems: particleSystems,
            objectCount: scene.objects.count,
            particleCount: particleCount,
            effectCount: effectCount,
            soundCount: soundCount,
            diagnostics: diagnostics,
            lights: lights,
            ambientLight: scene.general?.ambientLight ?? .zero)

        return document
    }

    private func buildDocumentFromPreset(
        project: WallpaperProject,
        diagnostics: ScenePlayerDiagnostics
    ) throws -> SceneRenderDocument {
        guard let jsonURL = project.projectJSONURL else {
            throw ScenePlayerStageError(
                stage: "Preset",
                underlying: WallpaperProjectError.unreadableProjectJSON(project.rootURL))
        }
        let data = try Data(contentsOf: jsonURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let preset = root["preset"] as? [String: Any]
        else {
            throw ScenePlayerStageError(
                stage: "Preset", underlying: WallpaperProjectError.unreadableProjectJSON(jsonURL))
        }

        func string(_ key: String) -> String? {
            guard let v = preset[key] else { return nil }
            if let s = v as? String { return s }
            return nil
        }
        func double(_ key: String) -> Double? {
            if let d = preset[key] as? Double { return d }
            if let i = preset[key] as? Int { return Double(i) }
            if let s = preset[key] as? String, let d = Double(s) { return d }
            return nil
        }
        func bool(_ key: String) -> Bool? {
            if let b = preset[key] as? Bool { return b }
            if let i = preset[key] as? Int { return i != 0 }
            if let s = preset[key] as? String { return (s as NSString).boolValue }
            return nil
        }

        // Canvas size: prefer preview image size if available
        var canvasSize = CGSize(width: 1920, height: 1080)
        if let previewURL = project.previewURL, let img = NSImage(contentsOf: previewURL) {
            canvasSize = img.size
        }

        var layers: [SceneRenderLayer] = []

        // Background gradient/image
        if let gradPath = string("customGradient") {
            let gradURL = project.rootURL.appendingPathComponent(gradPath)
            if let gradImg = NSImage(contentsOf: gradURL) {
                let origin = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                let transform = SceneObjectTransform(
                    origin: origin,
                    displayOrigin: CGPoint(x: origin.x, y: canvasSize.height - origin.y),
                    scale: CGSize(width: 1, height: 1),
                    rotation: 0,
                    depth: 0)
                let layer = SceneRenderLayer(
                    id: "preset-gradient",
                    debugDisplayName: "Preset gradient",
                    debugAssetPath: gradPath,
                    debugMaskPaths: [],
                    visibilityBinding: nil,
                    content: .image(gradImg),
                    defaultTransform: transform,
                    transformSource: nil,
                    fallbackSize: canvasSize,
                    sizeSource: nil,
                    opacityMultiplier: 1,
                    opacitySource: nil,
                    baseMaskImage: nil,
                    baseTint: nil,
                    baseBrightness: 0,
                    blendMode: .normal,
                    copyBackground: false,
                    cropOffset: .zero,
                    puppetPath: nil,
                    parallaxDepth: CGSize(width: 1, height: 1),
                    perspectiveProjection: nil,
                    effects: [],
                    animationLayers: [],
                    zIndex: -1)
                layers.append(layer)
            } else {
                diagnostics.warning("Preset", "Could not load customGradient: \(gradPath)")
            }
        }

        // Optional banner overlay
        let useBanner = bool("useBanner") ?? false
        if useBanner, let bannerPath = string("customBanner") {
            let bannerURL = project.rootURL.appendingPathComponent(bannerPath)
            if let bannerImg = NSImage(contentsOf: bannerURL) {
                let origin = CGPoint(
                    x: canvasSize.width / 2, y: canvasSize.height - (bannerImg.size.height / 2))
                let transform = SceneObjectTransform(
                    origin: origin,
                    displayOrigin: CGPoint(x: origin.x, y: canvasSize.height - origin.y),
                    scale: CGSize(width: 1, height: 1),
                    rotation: 0,
                    depth: 0)

                let brightnessBanner = double("brightnessBanner") ?? 0
                let baseBrightness = brightnessBanner > 0 ? (brightnessBanner - 1.0) : 0

                let layer = SceneRenderLayer(
                    id: "preset-banner",
                    debugDisplayName: "Preset banner",
                    debugAssetPath: bannerPath,
                    debugMaskPaths: [],
                    visibilityBinding: nil,
                    content: .image(bannerImg),
                    defaultTransform: transform,
                    transformSource: nil,
                    fallbackSize: bannerImg.size,
                    sizeSource: nil,
                    opacityMultiplier: 1,
                    opacitySource: nil,
                    baseMaskImage: nil,
                    baseTint: nil,
                    baseBrightness: baseBrightness,
                    blendMode: .normal,
                    copyBackground: false,
                    cropOffset: .zero,
                    puppetPath: nil,
                    parallaxDepth: CGSize(width: 1, height: 1),
                    perspectiveProjection: nil,
                    effects: [],
                    animationLayers: [],
                    zIndex: 0)
                layers.append(layer)
            } else {
                diagnostics.warning("Preset", "Could not load customBanner: \(bannerPath)")
            }
        }

        // Fallback to preview if we have nothing
        if layers.isEmpty,
            let fallback = makePreviewFallbackLayer(project: project, canvasSize: canvasSize)
        {
            layers.append(fallback)
            diagnostics.warning("Preset", "Using preview fallback for preset project")
        } else if layers.isEmpty {
            diagnostics.error("Preset", "Preset project contains no usable visual data")
        }

        let document = SceneRenderDocument(
            startedAt: Date(),
            canvasSize: canvasSize,
            backgroundColor: Color.black,
            sceneSettings: SceneSceneSettings(),
            cameraTransforms: nil,
            perspectiveFocalLength: 4_096,
            layers: layers,
            particleSystems: [],
            objectCount: layers.count,
            particleCount: 0,
            effectCount: 0,
            soundCount: 0,
            diagnostics: diagnostics)

        return document
    }

    private func makeLayer(
        object: WallpaperEngineSceneObject,
        transformSource: SceneTransformSource,
        modelPath: String,
        perspectiveFocalLength: Double,
        index: Int,
        fallbackCanvasSize: CGSize,
        objectsByID: [Int: WallpaperEngineSceneObject],
        store: SceneAssetStore,
        textureSelectionMode: SceneTextureSelectionMode,
        xrayRenderTargetContents: [Int: SceneEffectTextureContent],
        diagnostics: ScenePlayerDiagnostics
    ) async throws -> SceneRenderLayer? {
        let ownerName = object.debugName(index: index)
        let isBinaryModel = modelPath.lowercased().hasSuffix(".mdl")
        let isUtilityLayer = isBuiltinUtilityLayerPath(modelPath)
        let utilityAlias = utilityLayerAlias(from: modelPath)
        func utilityLayerFallback() async -> SceneRenderLayer {
            let lowerModelPath = modelPath.lowercased()
            let isSolid = utilityLayerAlias(from: lowerModelPath) == "solidlayer"
            let usesAuthoredTransform = isSolid || utilityLayerAlias(from: lowerModelPath) == "composelayer"
            let authoredSize = object.sizeValue?.vectorValue ?? parseVector(object.size, fallback: [])
            let utilitySize = usesAuthoredTransform ? CGSize(width: max(0, authoredSize.first ?? 256),
                height: max(0, authoredSize.dropFirst().first ?? 256)) : fallbackCanvasSize
            let placeholder: NSImage
            if isSolid {
                placeholder = solidColorImage(size: CGSize(width: 2, height: 2), color: .white)
            } else {
                placeholder = transparentImage(size: fallbackCanvasSize)
            }
            let passthroughTransform = SceneObjectTransform(
                origin: CGPoint(
                    x: fallbackCanvasSize.width / 2, y: fallbackCanvasSize.height / 2),
                displayOrigin: CGPoint(
                    x: fallbackCanvasSize.width / 2, y: fallbackCanvasSize.height / 2),
                scale: CGSize(width: 1, height: 1),
                rotation: 0,
                depth: 0)
            return SceneRenderLayer(
                id: "\(object.id ?? index)-\(modelPath)",
                debugDisplayName: ownerName,
                debugAssetPath: modelPath,
                debugMaskPaths: [],
                visibilityBinding: object.visibilityBinding,
                content: .image(placeholder),
                defaultTransform: usesAuthoredTransform ? transformSource.resolvedTransform(at: 0) : passthroughTransform,
                transformSource: usesAuthoredTransform ? transformSource : nil,
                fallbackSize: utilitySize,
                sizeSource: object.sizeValue,
                opacityMultiplier: clamp(object.instanceoverride?.alpha ?? 1, 0, 1),
                opacitySource: object.instanceoverride?.alpha == nil ? object.alphaValue : nil,
                baseMaskImage: nil,
                baseTint: object.imageTintColor,
                baseBrightness: object.imageBrightness,
                blendMode: object.resolvedBlendMode(fallback: .normal),
                copyBackground: false,
                cropOffset: .zero,
                puppetPath: nil,
                parallaxDepth: CGSize(
                    width: parseVector(object.parallaxDepth, fallback: [1, 1]).value(
                        at: 0, fallback: 1),
                    height: parseVector(object.parallaxDepth, fallback: [1, 1]).value(
                        at: 1, fallback: 1)),
                perspectiveProjection: object.perspective == true
                    ? ScenePerspectiveProjection(
                        canvasSize: fallbackCanvasSize,
                        focalLength: perspectiveFocalLength)
                    : nil,
                effects: await effectInstances(
                    from: object.effects,
                    store: store,
                    renderTargetContentsByID: xrayRenderTargetContents,
                    diagnostics: diagnostics,
                    ownerName: ownerName, ownerObjectID: object.id),
                animationLayers: object.animationlayers ?? [],
                zIndex: Double(index),
                colorBlendMode: object.colorBlendMode ?? 0,
                imageAlignment: object.alignment)
        }
        let materialPath: String?
        do {
            materialPath = try resolveMaterialPath(for: modelPath, store: store)
        } catch {
            if isUtilityLayer {
                materialPath = nil
            } else {
                throw error
            }
        }
        guard let materialPath else {
            if isUtilityLayer {
                return await utilityLayerFallback()
            }
            diagnostics.warning(
                "Material",
                "No material path for \(ownerName) model \(modelPath)")
            return nil
        }
        let model = try? store.decode(ModelFile.self, from: modelPath)
        let material = try store.decode(MaterialFile.self, from: materialPath)
        guard
            let selectedTexture = selectedTexture(
                in: material,
                materialPath: materialPath,
                store: store,
                mode: textureSelectionMode)
        else {
            if isUtilityLayer {
                return await utilityLayerFallback()
            }
            diagnostics.warning(
                "Texture",
                "No usable texture found for \(ownerName) material \(materialPath)"
            )
            return nil
        }
        let rawContent: SceneRenderLayer.Content
        if utilityAlias == "solidlayer" {
            rawContent = .image(solidColorImage(size: CGSize(width: 2, height: 2), color: object.textColor))
        } else {
            guard
                let decodedContent = try await makeLayerContent(
                    texturePath: selectedTexture.path, store: store)
            else {
                diagnostics.warning(
                    "Texture",
                    "Could not decode texture \(selectedTexture.path) for \(ownerName)"
                )
                return nil
            }
            rawContent = decodedContent
        }
        let content = layerContentWithDerivedAlphaIfNeeded(
            rawContent,
            selectedTexturePath: selectedTexture.path,
            pass: selectedTexture.pass,
            object: object)
        let materialMaskPaths = resolveMaterialMaskPaths(
            in: material,
            materialPath: materialPath,
            selectedTexturePath: selectedTexture.path,
            store: store)
        let baseMaskImage = try await resolveMaterialMaskImage(
            in: material,
            materialPath: materialPath,
            selectedTexturePath: selectedTexture.path,
            store: store)

        let puppetAssetPath = isBinaryModel ? modelPath : model?.puppet
        let resolvedContent: SceneRenderLayer.Content
        if case .image(let image) = content,
            let puppetAssetPath,
            let puppetData = try? store.data(for: puppetAssetPath),
            let puppetModel = ScenePuppetModel.decode(puppetData, textureSize: image.size),
            let puppetCGImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        {
            resolvedContent = .puppet(
                ScenePuppetLayerContent(
                    textureImage: image,
                    textureCGImage: puppetCGImage,
                    model: puppetModel, dragInteraction: ScenePuppetDragInteraction.decode(
                        script: object.visibleValue?.objectValue?["script"]?.flexibleString)))
        } else {
            if isBinaryModel, baseMaskImage == nil {
                diagnostics.warning(
                    "Model",
                    "Skipped binary model \(modelPath) for \(ownerName); puppet mesh decode failed"
                )
                return nil
            }
            resolvedContent = content
        }

        let imageSize = resolvedContent.imageSize
        let objectSize = object.sizeValue?.vectorValue ?? parseVector(object.size, fallback: [])
        let hasExplicitObjectSize =
            objectSize.firstPositive != nil
            && objectSize.dropFirst().firstPositive != nil
        let imageWidth = imageSize.map { Double($0.width) }
        let imageHeight = imageSize.map { Double($0.height) }
        let usesBuiltinUtilityCanvasFallback = isBuiltinUtilityLayerPath(modelPath)
        let width: Double =
            (utilityAlias == "solidlayer" ? objectSize.first.map { max(0, $0) } : nil)
            ?? objectSize.firstPositive
            ?? model?.width
            ?? (usesBuiltinUtilityCanvasFallback ? Double(fallbackCanvasSize.width) : nil)
            ?? imageWidth
            ?? Double(fallbackCanvasSize.width)
        let height: Double =
            (utilityAlias == "solidlayer" ? objectSize.dropFirst().first.map { max(0, $0) } : nil)
            ?? objectSize.dropFirst().firstPositive
            ?? model?.height
            ?? (usesBuiltinUtilityCanvasFallback ? Double(fallbackCanvasSize.height) : nil)
            ?? imageHeight
            ?? Double(fallbackCanvasSize.height)

        return SceneRenderLayer(
            id: "\(object.id ?? index)-\(modelPath)",
            debugDisplayName: ownerName,
            debugAssetPath: isUtilityLayer ? modelPath : selectedTexture.path,
            debugMaskPaths: materialMaskPaths,
            visibilityBinding: object.visibilityBinding,
            content: resolvedContent,
            defaultTransform: transformSource.resolvedTransform(at: 0),
            transformSource: transformSource,
            fallbackSize: CGSize(width: width, height: height),
            sizeSource: object.sizeValue,
            opacityMultiplier: clamp(object.instanceoverride?.alpha ?? 1, 0, 1),
            opacitySource: object.instanceoverride?.alpha == nil ? object.alphaValue : nil,
            baseMaskImage: baseMaskImage,
            baseTint: object.imageTintColor,
            baseBrightness: object.imageBrightness,
            blendMode: object.resolvedBlendMode(fallback: selectedTexture.pass.blendMode),
            copyBackground: object.copybackground ?? false,
            cropOffset: hasExplicitObjectSize ? .zero : (model?.cropOffset ?? .zero),
            puppetPath: model?.puppet,
            parallaxDepth: CGSize(
                width: parseVector(object.parallaxDepth, fallback: [1, 1]).value(
                    at: 0, fallback: 1),
                height: parseVector(object.parallaxDepth, fallback: [1, 1]).value(
                    at: 1, fallback: 1)),
            perspectiveProjection: object.perspective == true
                ? ScenePerspectiveProjection(
                    canvasSize: fallbackCanvasSize,
                    focalLength: perspectiveFocalLength)
                : nil,
            effects: await effectInstances(
                from: object.effects,
                store: store,
                renderTargetContentsByID: xrayRenderTargetContents,
                diagnostics: diagnostics,
                ownerName: ownerName, ownerObjectID: object.id),
            animationLayers: object.animationlayers ?? [],
            zIndex: Double(index),
            colorBlendMode: object.colorBlendMode ?? 0,
            imageAlignment: object.alignment,
            lighting: isUtilityLayer ? nil : selectedTexture.pass.lighting)
    }

    private func isBuiltinUtilityLayerPath(_ path: String) -> Bool {
        utilityLayerAlias(from: path) != nil
    }

    private func utilityLayerAlias(from path: String) -> String? {
        let lower = path.lowercased()
        let basename = (lower as NSString).lastPathComponent

        if basename.contains("solidlayer") || basename.contains("solid_instance") {
            return "solidlayer"
        }
        if basename.contains("composelayer") || basename.contains("composite") {
            return "composelayer"
        }
        if basename.contains("fullscreenlayer") || basename.contains("full_screen") {
            return "fullscreenlayer"
        }
        if basename.contains("projectlayer") || basename.contains("imagelayercomposite") {
            return "projectlayer"
        }
        return nil
    }

    private func makeTextLayer(
        object: WallpaperEngineSceneObject,
        transformSource: SceneTransformSource,
        index: Int,
        fallbackCanvasSize: CGSize,
        objectsByID: [Int: WallpaperEngineSceneObject],
        store: SceneAssetStore,
        diagnostics: ScenePlayerDiagnostics
    ) async throws -> SceneRenderLayer? {
        guard let textDefinition = object.text else { return nil }
        let initialTransform = transformSource.resolvedTransform(at: 0)
        let effects = await effectInstances(from: object.effects, store: store,
            diagnostics: diagnostics, ownerName: object.debugName(index: index), ownerObjectID: object.id)
        let color = parseVector(object.color, fallback: [1, 1, 1])
        let divisor: Double = color.prefix(3).contains { $0 > 1 } ? 255 : 1
        let content = SceneTextContent(
            value: textDefinition.value ?? "",
            objectID: object.id ?? index,
            textSource: textDefinition.source,
            font: textFont(path: object.font, store: store, diagnostics: diagnostics),
            pointSize: object.pointsize ?? 32,
            pointSizeSource: object.pointsizeValue,
            color: SIMD3(color.value(at: 0, fallback: 1), color.value(at: 1, fallback: 1),
                color.value(at: 2, fallback: 1)) / divisor * (object.brightness ?? 1),
            colorSource: object.colorValue?.objectValue == nil ? nil : object.colorValue,
            brightness: object.brightness ?? 1,
            horizontalAlignment: object.horizontalalign?.lowercased(),
            verticalAlignment: object.verticalalign?.lowercased(),
            padding: object.padding ?? 0,
            maximumWidth: object.limitwidth == true ? object.maxwidth : nil,
            maximumRows: object.limitrows == true ? object.maxrows : nil,
            hasEffects: !effects.isEmpty)
        let size = content.layout(at: 0, settings: nil).size

        return SceneRenderLayer(
            id: "\(object.id ?? index)-text",
            debugDisplayName: object.debugName(index: index),
            debugAssetPath: nil,
            debugMaskPaths: [],
            visibilityBinding: object.visibilityBinding,
            content: .text(content),
            defaultTransform: initialTransform,
            transformSource: transformSource,
            fallbackSize: size,
            sizeSource: nil,
            opacityMultiplier: 1,
            opacitySource: object.alphaValue,
            baseMaskImage: nil,
            baseTint: nil,
            baseBrightness: 0,
            blendMode: .normal,
            copyBackground: false,
            cropOffset: .zero,
            puppetPath: nil,
            parallaxDepth: CGSize(width: 1, height: 1),
            perspectiveProjection: nil,
            effects: effects,
            animationLayers: object.animationlayers ?? [],
            zIndex: Double(index))
    }

    private func makePreviewFallbackLayer(
        project: WallpaperProject,
        canvasSize: CGSize
    ) -> SceneRenderLayer? {
        guard let previewURL = project.previewURL, let image = NSImage(contentsOf: previewURL)
        else {
            return nil
        }
        return SceneRenderLayer(
            id: "preview-fallback",
            debugDisplayName: "Preview fallback",
            debugAssetPath: previewURL.lastPathComponent,
            debugMaskPaths: [],
            visibilityBinding: nil,
            content: .image(image),
            defaultTransform: SceneObjectTransform(
                origin: CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2),
                displayOrigin: CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2),
                scale: CGSize(width: 1, height: 1),
                rotation: 0,
                depth: 0),
            transformSource: nil,
            fallbackSize: canvasSize,
            sizeSource: nil,
            opacityMultiplier: 1,
            opacitySource: nil,
            baseMaskImage: nil,
            baseTint: nil,
            baseBrightness: 0,
            blendMode: .normal,
            copyBackground: false,
            cropOffset: .zero,
            puppetPath: nil,
            parallaxDepth: CGSize(width: 1, height: 1),
            perspectiveProjection: nil,
            effects: [],
            animationLayers: [],
            zIndex: -1)
    }

    private func makeXRayRenderTargetContents(
        scene: WallpaperEngineScene,
        store: SceneAssetStore,
        textureSelectionMode: SceneTextureSelectionMode,
        diagnostics: ScenePlayerDiagnostics
    ) async -> [Int: SceneEffectTextureContent] {
        var contentsByID: [Int: SceneEffectTextureContent] = [:]
        let objectsByID: [Int: (index: Int, object: WallpaperEngineSceneObject)] = Dictionary(
            uniqueKeysWithValues: scene.objects.enumerated().compactMap { index, object in
                guard let objectID = object.id else { return nil }
                return (objectID, (index: index, object: object))
            })

        for objectID in referencedXRayRenderTargetObjectIDs(in: scene) {
            guard let (index, object) = objectsByID[objectID],
                let visualPath = object.image ?? object.model
            else {
                diagnostics.warning(
                    "X-Ray",
                    "Could not resolve render target object #\(objectID): missing referenced layer; using transparent fallback"
                )
                contentsByID[objectID] = .image(
                    transparentImage(size: CGSize(width: 4, height: 4)))
                continue
            }

            do {
                guard
                    let content = try await xrayRenderTargetContent(
                        object: object,
                        modelPath: visualPath,
                        store: store,
                        textureSelectionMode: textureSelectionMode)
                else {
                    contentsByID[objectID] = .image(
                        transparentImage(size: CGSize(width: 4, height: 4)))
                    continue
                }
                contentsByID[objectID] = content
            } catch {
                diagnostics.warning(
                    "X-Ray",
                    "Could not prepare render target for \(object.debugName(index: index)): \(error.localizedDescription); using transparent fallback"
                )
                contentsByID[objectID] = .image(
                    transparentImage(size: CGSize(width: 4, height: 4)))
            }
        }

        return contentsByID
    }

    private func referencedXRayRenderTargetObjectIDs(in scene: WallpaperEngineScene) -> [Int] {
        var objectIDs = Set<Int>()

        for object in scene.objects {
            for effect in object.effects ?? []
            where effect.visible != false || effect.canBecomeVisible
            {
                for pass in effect.passes ?? [] {
                    for textureName in pass.textures.compactMap({ $0 }) {
                        guard let objectID = renderTargetObjectID(from: textureName) else {
                            continue
                        }
                        // A layer's own composite snapshots are effect inputs,
                        // not a request to remove that layer from the scene.
                        if objectID != object.id { objectIDs.insert(objectID) }
                    }
                }
            }
        }

        return objectIDs.sorted()
    }

    private func xrayRenderTargetContent(
        object: WallpaperEngineSceneObject,
        modelPath: String,
        store: SceneAssetStore,
        textureSelectionMode: SceneTextureSelectionMode
    ) async throws -> SceneEffectTextureContent? {
        if utilityLayerAlias(from: modelPath) == "composelayer" {
            let size = object.sizeValue?.vectorValue ?? [256, 256]
            return .renderTarget(SceneEffectRenderTargetContent(id: "\(object.id ?? -1)-scene-composite",
                sourceImage: transparentImage(size: CGSize(width: 2, height: 2)), baseMaskImage: nil,
                effects: await effectInstances(from: object.effects, store: store),
                targetSize: CGSize(width: max(1, size[0]), height: max(1, size.count > 1 ? size[1] : size[0])),
                captureObjectID: object.id))
        }
        guard let materialPath = try resolveMaterialPath(for: modelPath, store: store) else {
            return nil
        }

        let material = try store.decode(MaterialFile.self, from: materialPath)
        guard
            let selectedTexture = selectedTexture(
                in: material,
                materialPath: materialPath,
                store: store,
                mode: textureSelectionMode)
        else {
            return nil
        }
        guard
            let rawContent = try await makeLayerContent(
                texturePath: selectedTexture.path, store: store)
        else {
            return nil
        }
        let content = layerContentWithDerivedAlphaIfNeeded(
            rawContent,
            selectedTexturePath: selectedTexture.path,
            pass: selectedTexture.pass,
            object: object)
        guard case .image(let image) = content else {
            return try await sceneEffectTextureContent(texturePath: selectedTexture.path, store: store)
        }

        let renderEffects = await effectInstances(from: object.effects, store: store)
        let capturesComposition = utilityLayerAlias(from: modelPath) == "composelayer"
        guard !renderEffects.isEmpty || capturesComposition else {
            return .image(image)
        }

        let objectSize = object.sizeValue?.vectorValue ?? parseVector(object.size, fallback: [])
        let targetSize = CGSize(
            width: CGFloat(objectSize.firstPositive ?? Double(image.size.width)),
            height: CGFloat(objectSize.dropFirst().firstPositive ?? Double(image.size.height)))
        let baseMaskImage = try await resolveMaterialMaskImage(
            in: material,
            materialPath: materialPath,
            selectedTexturePath: selectedTexture.path,
            store: store)

        return .renderTarget(
            SceneEffectRenderTargetContent(
                id: "\(object.id ?? -1)-\(selectedTexture.path)",
                sourceImage: image,
                baseMaskImage: baseMaskImage,
                effects: renderEffects,
                targetSize: targetSize,
                captureObjectID: capturesComposition ? object.id : nil))
    }

    private func renderTargetObjectID(from textureName: String) -> Int? {
        let marker = "_rt_imagelayercomposite_"
        let lower = textureName.lowercased()
        guard let markerRange = lower.range(of: marker) else { return nil }
        let suffix = lower[markerRange.upperBound...]
        let digits = suffix.prefix { $0.isNumber }
        return Int(digits)
    }

    private func sceneEffectTextureContent(
        texturePath: String,
        store: SceneAssetStore
    ) async throws -> SceneEffectTextureContent? {
        if texturePath.lowercased().hasSuffix(".tex") {
            let data = try store.data(for: texturePath)
            if let image = try await Self.decodeTexShaderResourceOffMain(data) {
                return .image(image)
            }
        }

        switch try await makeLayerContent(texturePath: texturePath, store: store) {
        case .image(let image):
            return .image(image)
        case .puppet(let puppet):
            return .image(puppet.textureImage)
        case .video(let url):
            return .video(url)
        case .text, nil:
            return nil
        }
    }

    private func sceneTextureResolutionMetadata(
        texturePath: String,
        store: SceneAssetStore
    ) -> SceneTextureResolutionMetadata? {
        let cacheKey = store.contentCacheKey(for: texturePath)
        if let cached = SceneDecodedAssetCache.shared.textureResolution(for: cacheKey) {
            return cached
        }

        guard texturePath.lowercased().hasSuffix(".tex") else {
            SceneDecodedAssetCache.shared.storeTextureResolution(nil, for: cacheKey)
            return nil
        }
        guard let data = try? store.data(for: texturePath),
            let header = TexDecoder.header(from: data)
        else {
            SceneDecodedAssetCache.shared.storeTextureResolution(nil, for: cacheKey)
            return nil
        }

        let metadata = SceneTextureResolutionMetadata(
            textureSize: CGSize(width: header.imageWidth, height: header.imageHeight),
            imageSize: CGSize(width: header.imageWidth, height: header.imageHeight))
        SceneDecodedAssetCache.shared.storeTextureResolution(metadata, for: cacheKey)
        return metadata
    }

    private func resolveMaterialMaskImage(
        in material: MaterialFile,
        materialPath: String,
        selectedTexturePath: String,
        store: SceneAssetStore
    ) async throws -> NSImage? {
        let maskPaths = resolveMaterialMaskPaths(
            in: material,
            materialPath: materialPath,
            selectedTexturePath: selectedTexturePath,
            store: store)
        var masks: [NSImage] = []
        masks.reserveCapacity(maskPaths.count)
        for texturePath in maskPaths {
            if let mask = try await maskImage(from: texturePath, store: store) {
                masks.append(mask)
            }
        }
        return mergeMaskImages(masks)
    }

    private func resolveMaterialMaskPaths(
        in material: MaterialFile,
        materialPath: String,
        selectedTexturePath: String,
        store: SceneAssetStore
    ) -> [String] {
        var maskPaths: [String] = []
        var seenPaths = Set<String>()

        for pass in material.passes ?? [] {
            // genericimage2/3/4 and generic4 fix slot 1 as a normal map and slot 2 as packed
            // metallic/roughness/reflection/emissive data. Neither one is layer opacity.
            let shader = (pass.shader ?? "").lowercased()
            let usesPBRSlots = shader.hasPrefix("genericimage") || shader.hasPrefix("generic4")
            for (index, textureName) in pass.textures.enumerated() {
                guard let textureName, !textureName.isEmpty else { continue }
                if usesPBRSlots && (index == 1 || index == 2) { continue }
                guard
                    let texturePath = store.resolveTexturePath(
                        textureName: textureName,
                        materialPath: materialPath)
                else {
                    continue
                }

                let normalizedPath = texturePath.lowercased()
                guard normalizedPath != selectedTexturePath.lowercased() else { continue }
                guard
                    isMaskTextureReference(
                        textureName: textureName,
                        texturePath: texturePath,
                        index: index)
                else {
                    continue
                }
                guard seenPaths.insert(normalizedPath).inserted else { continue }
                maskPaths.append(texturePath)
            }
        }

        return maskPaths
    }

    private func isMaskTextureReference(
        textureName: String,
        texturePath: String,
        index: Int,
        effectFile: String? = nil
    ) -> Bool {
        let lowerName = textureName.lowercased()
        let lowerPath = texturePath.lowercased()
        let lowerEffect = (effectFile ?? "").lowercased()

        // For displacement effects, texture slot 1 is effect data (flow/direction/normal),
        // even when Wallpaper Engine stores it under materials/masks.
        if index == 1
            && (lowerEffect.contains("shake") || lowerEffect.contains("waterflow")
                || lowerEffect.contains("refract"))
        {
            return false
        }

        if lowerName.contains("mask") || lowerPath.contains("/masks/")
            || lowerPath.contains("_mask")
        {
            return true
        }

        guard index >= 2 else { return false }
        return !lowerName.contains("normal")
            && !lowerPath.contains("normal")
            && !lowerPath.contains("noise")
            && !lowerPath.contains("lut")
            && !lowerPath.contains("rough")
            && !lowerPath.contains("height")
            && !lowerPath.contains("flow")
    }

    private func maskImage(from texturePath: String, store: SceneAssetStore) async throws
        -> NSImage?
    {
        guard
            case .image(let image) = try await makeLayerContent(
                texturePath: texturePath, store: store)
        else {
            return nil
        }
        return image
    }

    private func mergeMaskImages(_ images: [NSImage]) -> NSImage? {
        guard let first = images.first else { return nil }
        guard images.count > 1 else { return first }

        let size = first.size
        let mergedImage = NSImage(size: size)
        mergedImage.lockFocus()
        defer { mergedImage.unlockFocus() }

        guard let context = NSGraphicsContext.current?.cgContext else {
            return first
        }

        // Draw first image
        first.draw(in: CGRect(origin: .zero, size: size))

        // Draw subsequent images with lighten blend mode (maximum compositing)
        context.setBlendMode(.lighten)
        for image in images.dropFirst() {
            image.draw(in: CGRect(origin: .zero, size: size))
        }

        return mergedImage
    }

    private func transparentImage(size: CGSize) -> NSImage {
        let resolved = CGSize(width: max(1, size.width), height: max(1, size.height))
        let key = "\(resolved.width)x\(resolved.height)"
        if let cached = transparentImagesBySize[key] { return cached }
        let image = NSImage(size: resolved, flipped: false) { rect in
            NSColor.clear.setFill()
            rect.fill()
            return true
        }
        transparentImagesBySize[key] = image
        return image
    }

    private func solidColorImage(size: CGSize, color: Color) -> NSImage {
        let resolved = CGSize(width: max(1, size.width), height: max(1, size.height))
        let nsColor = NSColor(color)
        return NSImage(size: resolved, flipped: false) { rect in
            nsColor.setFill()
            rect.fill()
            return true
        }
    }

    private func resolveMaterialPath(for modelPath: String, store: SceneAssetStore) throws
        -> String?
    {
        try store.resolveMaterialPath(for: modelPath)
    }

    private func visibilityChain(of object: WallpaperEngineSceneObject, index: Int,
        objectsByID: [Int: WallpaperEngineSceneObject]) -> [SceneObjectVisibility] {
        var chain: [SceneObjectVisibility] = [], seen = Set<Int>()
        var current: WallpaperEngineSceneObject? = object
        while let entry = current {
            chain.append(SceneObjectVisibility(objectID: entry.id ?? index, binding: entry.visibilityBinding,
                fallback: entry.visible != false))
            guard let parent = entry.parent, seen.insert(parent).inserted else { break }
            current = objectsByID[parent]
        }
        return chain
    }

    private func makeTransformSource(
        for object: WallpaperEngineSceneObject,
        fallbackCanvasSize: CGSize,
        objectsByID: [Int: WallpaperEngineSceneObject],
        cache: inout [Int: SceneTransformSource]
    ) -> SceneTransformSource {
        if let objectID = object.id, let cached = cache[objectID] {
            return cached
        }

        let parentSource: SceneTransformSource?
        if let parentID = object.parent, let parentObject = objectsByID[parentID] {
            parentSource = makeTransformSource(
                for: parentObject,
                fallbackCanvasSize: fallbackCanvasSize,
                objectsByID: objectsByID,
                cache: &cache)
        } else {
            parentSource = nil
        }

        let source = SceneTransformSource(
            objectID: object.id,
            fallbackCanvasSize: fallbackCanvasSize,
            originValue: object.originValue,
            scaleValue: object.scaleValue,
            anglesValue: object.anglesValue,
            parent: parentSource)
        let depth = parseVector(object.parallaxDepth, fallback: [1, 1])
        let across = depth.value(at: 0, fallback: 1)
        source.authoredParallaxDepth = CGSize(width: across, height: depth.value(at: 1, fallback: across))

        if let objectID = object.id {
            cache[objectID] = source
        }
        return source
    }

    private func selectedTexture(
        in material: MaterialFile,
        materialPath: String,
        store: SceneAssetStore,
        mode: SceneTextureSelectionMode
    ) -> (path: String, pass: MaterialPass)? {
        store.selectTexture(in: material, materialPath: materialPath, mode: mode)
    }

    private func effectInstances(
        from effects: [SceneEffect]?,
        store: SceneAssetStore,
        renderTargetContentsByID: [Int: SceneEffectTextureContent] = [:],
        diagnostics: ScenePlayerDiagnostics? = nil,
        ownerName: String? = nil,
        ownerObjectID: Int? = nil
    ) async -> [SceneEffectInstance] {
        var instances: [SceneEffectInstance] = []

        for effect in (effects ?? []).filter({
            $0.visible != false || $0.canBecomeVisible
        }) {
            var values = effect.values
            var masks: [NSImage] = []
            var maskPaths: [String] = []
            var seenMaskPaths = Set<String>()
            var texturesByIndex: [Int: SceneEffectTextureContent] = [:]
            var textureResolutionsByIndex: [Int: SceneTextureResolutionMetadata] = [:]
            var shaderMetadataSources: [SceneShaderMetadata] = []
            var shaderPasses: [SceneShaderRuntimePass] = []

            for resolvedPass in resolvedMaterialPasses(for: effect, store: store) {
                let materialPath = resolvedPass.materialPath
                guard let material = try? store.decode(MaterialFile.self, from: materialPath) else {
                    continue
                }

                let runtimePasses = await makeShaderRuntimePasses(
                    material: material,
                    materialPath: materialPath,
                    resolvedPass: resolvedPass,
                    effect: effect,
                    renderTargetContentsByID: renderTargetContentsByID,
                    store: store)
                shaderPasses.append(contentsOf: runtimePasses)
                shaderMetadataSources.append(
                    contentsOf: runtimePasses.map { $0.sourceBundle.metadata })
                for runtimePass in runtimePasses {
                    for (index, content) in runtimePass.textureContentsByIndex
                    where texturesByIndex[index] == nil {
                        texturesByIndex[index] = content
                        if let texturePath = runtimePass.resolvedTexturePaths[index],
                            let metadata = sceneTextureResolutionMetadata(
                                texturePath: texturePath,
                                store: store)
                        {
                            textureResolutionsByIndex[index] = metadata
                        }
                    }
                }

                if shaderPasses.isEmpty {
                    let declaredShaders = (material.passes ?? []).compactMap { $0.shader }
                    if declaredShaders.isEmpty {
                        diagnostics?.warning(
                            "Shader Runtime",
                            "No shader declarations found in \(materialPath) for \(ownerName ?? effect.file ?? "scene effect")"
                        )
                    } else {
                        let unresolved = declaredShaders.filter {
                            store.resolveShaderSourcePaths(
                                shaderName: $0, materialPath: materialPath
                            ).isEmpty
                        }
                        if unresolved.isEmpty {
                            diagnostics?.warning(
                                "Shader Runtime",
                                "Runtime pass construction returned no passes for \(materialPath) despite declared shaders: \(declaredShaders.joined(separator: ", "))"
                            )
                        } else {
                            diagnostics?.warning(
                                "Shader Runtime",
                                "Could not resolve shader sources for \(materialPath): \(unresolved.joined(separator: ", "))"
                            )
                        }
                    }
                } else {
                    let executableCount = shaderPasses.filter(\.isExecutableCandidate).count
                    if executableCount == 0 {
                        diagnostics?.warning(
                            "Shader Runtime",
                            "No executable shader passes resolved for \(ownerName ?? effect.file ?? "scene effect")"
                        )
                    }
                    for shaderPass in shaderPasses where !shaderPass.diagnostics.isEmpty {
                        diagnostics?.warning(
                            "Shader Runtime",
                            "\(shaderPass.shaderName) pass \(shaderPass.index + 1): \(shaderPass.diagnostics.joined(separator: "; "))"
                        )
                    }
                }
            }

            for pass in effect.passes ?? [] {
                for (key, value) in pass.combos ?? [:] {
                    values[key.lowercased()] = value
                }
                for (key, value) in pass.constantshadervalues ?? [:] {
                    values[key.lowercased()] = value
                }
                for (index, textureName) in pass.textures.enumerated() {
                    guard let textureName, !textureName.isEmpty else { continue }
                    if let renderTargetID = renderTargetObjectID(from: textureName) {
                        // The compositor supplies snapshots of the current
                        // layer at draw time. They are not missing X-Ray layers.
                        if renderTargetID == ownerObjectID { continue }
                        if let renderTargetContent = renderTargetContentsByID[renderTargetID] {
                            texturesByIndex[index] = renderTargetContent
                        } else {
                            diagnostics?.warning(
                                "X-Ray",
                                "Could not resolve render target \(textureName) for \(ownerName ?? "scene effect"); using transparent fallback"
                            )
                            texturesByIndex[index] = .image(
                                transparentImage(size: CGSize(width: 4, height: 4)))
                        }
                        continue
                    }

                    guard
                        let texturePath = store.resolveTexturePath(
                            textureName: textureName,
                            materialPath: effect.file ?? "")
                    else {
                        continue
                    }

                    guard
                        let textureContent = try? await sceneEffectTextureContent(
                            texturePath: texturePath,
                            store: store)
                    else {
                        continue
                    }

                    texturesByIndex[index] = textureContent
                    if let metadata = sceneTextureResolutionMetadata(
                        texturePath: texturePath, store: store)
                    {
                        textureResolutionsByIndex[index] = metadata
                    }
                    if case .image(let image) = textureContent,
                        isMaskTextureReference(
                            textureName: textureName,
                            texturePath: texturePath,
                            index: index,
                            effectFile: effect.file)
                    {
                        masks.append(image)
                        let normalizedMaskPath = texturePath.lowercased()
                        if seenMaskPaths.insert(normalizedMaskPath).inserted {
                            maskPaths.append(texturePath)
                        }
                    }
                }
            }

            let effectFile = effect.file.flatMap { try? store.decode(EffectFile.self, from: $0) }
            instances.append(
                SceneEffectInstance(
                    kind: SceneEffectKind(file: effect.file),
                    source: effect.file ?? "",
                    visible: effect.visible != false,
                    visibilityBinding: SceneVisibilityBinding(value: effect.visibleValue),
                    values: values,
                    masks: masks,
                    maskPaths: maskPaths,
                    combinedMaskImage: mergeMaskImages(masks),
                    texturesByIndex: texturesByIndex,
                    textureResolutionsByIndex: textureResolutionsByIndex,
                    shaderMetadata: shaderMetadataSources.isEmpty
                        ? nil : SceneShaderMetadata.merged(shaderMetadataSources),
                    shaderPasses: shaderPasses,
                    graphCommands: effectFile?.graphCommands ?? [],
                    persistentTargets: effectFile?.persistentTargets ?? [:],
                    buffers: effectFile?.buffers ?? [:])
            )
        }

        return instances
    }

    private func resolvedMaterialPasses(
        for effect: SceneEffect,
        store: SceneAssetStore
    ) -> [ResolvedEffectMaterialPass]
    {
        guard let effectPath = effect.file else { return [] }

        if let material = try? store.decode(MaterialFile.self, from: effectPath),
            material.passes?.contains(where: { ($0.shader ?? "").isEmpty == false }) == true
        {
            return [
                ResolvedEffectMaterialPass(
                    materialPath: effectPath,
                    graphIndex: 0,
                    targetName: nil,
                    targetBuffer: SceneEffectBuffer(),
                    inputBindings: [:])
            ]
        }

        guard let effectFile = try? store.decode(EffectFile.self, from: effectPath) else {
            return []
        }
        let buffers = effectFile.buffers

        let resolvedPasses: [ResolvedEffectMaterialPass] =
            (effectFile.passes ?? []).enumerated().compactMap { graphIndex, pass in
                guard let materialPath = pass.material, !materialPath.isEmpty else { return nil }
                let targetName = pass.target?.lowercased()
                var inputBindings: [Int: SceneShaderPassInput] = [:]
                for binding in pass.bind ?? [] {
                    guard let name = binding.name?.lowercased(),
                        let index = binding.index,
                        index >= 0
                    else { continue }
                    inputBindings[index] = name == "previous" || name == "prev" ? .previous : .target(name)
                }
                return ResolvedEffectMaterialPass(
                    materialPath: materialPath,
                    graphIndex: graphIndex,
                    targetName: targetName,
                    targetBuffer: targetName.flatMap { buffers[$0] } ?? SceneEffectBuffer(),
                    inputBindings: inputBindings)
            }
        return resolvedPasses
    }

    private func makeShaderRuntimePasses(
        material: MaterialFile,
        materialPath: String,
        resolvedPass: ResolvedEffectMaterialPass,
        effect: SceneEffect,
        renderTargetContentsByID: [Int: SceneEffectTextureContent],
        store: SceneAssetStore
    ) async -> [SceneShaderRuntimePass] {
        var passes: [SceneShaderRuntimePass] = []

        for (index, materialPass) in (material.passes ?? []).enumerated() {
            guard let shaderName = materialPass.shader,
                let sourceBundle = store.shaderSourceBundle(
                    shaderName: shaderName,
                    materialPath: materialPath)
            else {
                continue
            }

            let effectPassIndex = resolvedPass.graphIndex + index
            let effectPass = effect.passes?.indices.contains(effectPassIndex) == true
                ? effect.passes?[effectPassIndex]
                : nil

            var comboValues = materialPass.combos ?? [:]
            for (key, value) in effectPass?.combos ?? [:] {
                comboValues[key.lowercased()] = value
            }

            var constantValues = materialPass.constantshadervalues ?? [:]
            for (key, value) in effectPass?.constantshadervalues ?? [:] {
                constantValues[key.lowercased()] = value
            }

            var mergedTextures = mergedShaderTextureReferences(
                materialPass: materialPass, effectPass: effectPass)
            if shaderName.lowercased().contains("cursorripple_combine"),
                mergedTextures.allSatisfy({ ($0 ?? "").isEmpty })
            {
                while mergedTextures.count <= 2 {
                    mergedTextures.append(nil)
                }
                mergedTextures[2] = "effects/waterripplenormal"
            }
            var rawTextureReferences: [Int: String] = [:]
            var resolvedTexturePaths: [Int: String] = [:]
            var textureContentsByIndex: [Int: SceneEffectTextureContent] = [:]
            for (textureIndex, textureName) in mergedTextures.enumerated() {
                guard let textureName, !textureName.isEmpty else { continue }
                rawTextureReferences[textureIndex] = textureName
                if let renderTargetID = renderTargetObjectID(from: textureName) {
                    resolvedTexturePaths[textureIndex] = textureName
                    if let renderTargetContent = renderTargetContentsByID[renderTargetID] {
                        textureContentsByIndex[textureIndex] = renderTargetContent
                    }
                    continue
                }
                if let resolvedPath = store.resolveTexturePath(
                    textureName: textureName, materialPath: materialPath)
                {
                    resolvedTexturePaths[textureIndex] = resolvedPath
                    if let textureContent = try? await sceneEffectTextureContent(
                        texturePath: resolvedPath,
                        store: store)
                    {
                        textureContentsByIndex[textureIndex] = textureContent
                    }
                }
            }

            // Shaders that unpack a texture themselves are told its storage format.
            for (textureIndex, path) in resolvedTexturePaths {
                guard sourceBundle.metadata.uniform(named: "g_Texture\(textureIndex)")?
                    .annotations["formatcombo"]?.boolValue == true,
                    let header = (try? store.data(for: path)).flatMap(TexDecoder.header(from:)) else { continue }
                comboValues["tex\(textureIndex)format"] = .double(Double(header.format))
            }

            let systemTextures = effectPass?.systemTextures ?? [:]
            // Texture annotations declare feature switches (for example MASK).
            // The editor enables these when the corresponding texture is assigned.
            for textureIndex in Set(textureContentsByIndex.keys).union(systemTextures.keys) {
                if let combo = sourceBundle.metadata.uniform(named: "g_Texture\(textureIndex)")?.combo,
                    comboValues[combo.lowercased()] == nil
                {
                    comboValues[combo.lowercased()] = .double(1)
                }
            }
            let preprocessResult = SceneShaderPreprocessor.preprocess(
                bundle: sourceBundle,
                combos: comboValues,
                headerLookup: { includeName, shaderPath in
                    store.shaderIncludeSource(named: includeName, relativeTo: shaderPath)
                })

            var translation: SceneShaderMSLTranslation
            var compiledVertex: WallpaperShaderCompileResult?
            var compiledFragment: WallpaperShaderCompileResult?
            if let vertexGLSL = preprocessResult.sourcesByStage[.vertex],
               let fragmentGLSL = preprocessResult.sourcesByStage[.fragment] {
                let linkedSources = SceneShaderInterfaceLinker.link(
                    vertex: vertexGLSL,
                    fragment: fragmentGLSL)
                // Convert combo values to Int for the compiler helper's #define injection.
                // The app-side preprocessor consumed the #define lines but the combo
                // symbols are still referenced as values in the shader source.
                var intCombos: [String: Int] = [:]
                for (key, value) in comboValues {
                    if let d = value.doubleValue { intCombos[key] = Int(d) }
                    else if let b = value.boolValue { intCombos[key] = b ? 1 : 0 }
                }

                do {
                    let vertexRequest = WallpaperShaderCompileRequest(
                        stage: .vertex,
                        source: linkedSources.vertex,
                        sourcePath: materialPath + "/vertex.glsl",
                        entryPoint: "main",
                        comboValues: intCombos,
                        includeSources: [:]
                    )
                    let vertexResult = try await WallpaperShaderCompilerClient.shared.compile(vertexRequest)
                    compiledVertex = vertexResult

                    let fragmentRequest = WallpaperShaderCompileRequest(
                        stage: .fragment,
                        source: linkedSources.fragment,
                        sourcePath: materialPath + "/fragment.glsl",
                        entryPoint: "main",
                        comboValues: intCombos,
                        includeSources: [:]
                    )
                    let fragmentResult = try await WallpaperShaderCompilerClient.shared.compile(fragmentRequest)
                    compiledFragment = fragmentResult

                    translation = SceneShaderMSLTranslation(
                        kind: .genericImage,
                        vertexSource: vertexResult.metalSource,
                        fragmentSource: fragmentResult.metalSource,
                        diagnostics: vertexResult.diagnostics + fragmentResult.diagnostics
                    )
                } catch {
                    // Helper compilation failed — preserve the error as a diagnostic so
                    // the runtime warning surfaces the actual cause rather than the
                    // generic "no native Metal mapping for shader family" fallback.
                    let helperDiagnostic = "Shader compiler helper failed: \(error.localizedDescription)"
                    var fallback = SceneShaderMSLTranslator.translate(
                        shaderName: shaderName,
                        sourcesByStage: preprocessResult.sourcesByStage)
                    fallback = SceneShaderMSLTranslation(
                        kind: fallback.kind,
                        vertexSource: fallback.vertexSource,
                        fragmentSource: fallback.fragmentSource,
                        diagnostics: fallback.diagnostics + [helperDiagnostic])
                    translation = fallback
                }
            } else {
                let fallback = SceneShaderMSLTranslator.translate(
                    shaderName: shaderName,
                    sourcesByStage: preprocessResult.sourcesByStage)
                let availableStages = preprocessResult.sourcesByStage.keys
                    .map(\.rawValue).sorted().joined(separator: ",")
                translation = SceneShaderMSLTranslation(
                    kind: fallback.kind,
                    vertexSource: fallback.vertexSource,
                    fragmentSource: fallback.fragmentSource,
                    diagnostics: fallback.diagnostics + [
                        "missing shader stage after source resolution; available=\(availableStages); files="
                            + sourceBundle.files.map(\.path).joined(separator: ",")
                    ])
            }

            await fillDefaultSamplerTextures(
                reflection: preprocessResult.reflection,
                metadata: sourceBundle.metadata,
                materialPath: materialPath,
                store: store,
                rawTextureReferences: &rawTextureReferences,
                resolvedTexturePaths: &resolvedTexturePaths,
                textureContentsByIndex: &textureContentsByIndex)

            let uniformLayout = SceneShaderUniformLayout.build(
                reflection: preprocessResult.reflection)
            let uniformBindings = SceneShaderUniformBindings.build(
                layout: uniformLayout,
                constants: constantValues,
                combos: comboValues,
                metadata: sourceBundle.metadata)
            let samplerBindings = SceneShaderSamplerBinding.resolve(
                reflection: preprocessResult.reflection,
                rawTextureReferences: rawTextureReferences,
                resolvedTexturePaths: resolvedTexturePaths)

            let textureFlags = resolvedTexturePaths.reduce(into: [Int: UInt32]()) { flags, entry in
                let texPath = (entry.value as NSString).deletingPathExtension + ".tex"
                if let data = try? store.data(for: texPath), let header = TexDecoder.header(from: data) {
                    flags[entry.key] = header.flags
                } else if let data = try? store.data(for: entry.value), let header = TexDecoder.header(from: data) {
                    flags[entry.key] = header.flags
                } else if entry.value.lowercased().contains("normal") {
                    // Extracted images lose TEX flags. Tiled deformation normal maps
                    // still need the original repeating address mode.
                    flags[entry.key] = 0
                }
            }
            passes.append(
                SceneShaderRuntimePass(
                    index: effectPassIndex,
                    materialPath: materialPath,
                    shaderName: shaderName,
                    blendMode: materialPass.blendMode,
                    blendOperation: materialPass.runtimeBlendOperation,
                    outputTarget: resolvedPass.targetName,
                    outputBuffer: resolvedPass.targetBuffer,
                    inputBindings: resolvedPass.inputBindings,
                    sourceBundle: sourceBundle,
                    preprocessedSources: preprocessResult.sourcesByStage,
                    reflection: preprocessResult.reflection,
                    mslTranslation: translation,
                    compiledVertex: compiledVertex,
                    compiledFragment: compiledFragment,
                    uniformLayout: uniformLayout,
                    uniformBindings: uniformBindings,
                    samplerBindings: samplerBindings,
                    combos: comboValues,
                    constants: constantValues,
                    rawTextureReferences: rawTextureReferences,
                    resolvedTexturePaths: resolvedTexturePaths,
                    textureContentsByIndex: textureContentsByIndex,
                    textureFlagsByIndex: textureFlags,
                    systemTextures: systemTextures))
        }

        return passes
    }

    private func fillDefaultSamplerTextures(
        reflection: SceneShaderReflection,
        metadata: SceneShaderMetadata,
        materialPath: String,
        store: SceneAssetStore,
        rawTextureReferences: inout [Int: String],
        resolvedTexturePaths: inout [Int: String],
        textureContentsByIndex: inout [Int: SceneEffectTextureContent]
    ) async {
        for (samplerPosition, sampler) in reflection.samplers
            .sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending })
            .enumerated()
        {
            let slot = shaderTextureSlot(for: sampler.name, fallback: samplerPosition)
            guard rawTextureReferences[slot] == nil,
                let defaultReference = metadata.uniform(named: sampler.name)?.defaultValue?.flexibleString,
                !defaultReference.isEmpty
            else { continue }
            if defaultReference.lowercased().hasPrefix("_rt_") {
                rawTextureReferences[slot] = defaultReference
                continue
            }
            guard
                let texturePath = store.resolveTexturePath(
                    textureName: defaultReference,
                    materialPath: materialPath),
                let textureContent = try? await sceneEffectTextureContent(
                    texturePath: texturePath,
                    store: store)
            else {
                continue
            }

            rawTextureReferences[slot] = defaultReference
            resolvedTexturePaths[slot] = texturePath
            textureContentsByIndex[slot] = textureContent
        }
    }

    private func shaderTextureSlot(for uniformName: String, fallback: Int) -> Int {
        let lower = uniformName.lowercased()
        guard lower.hasPrefix("g_texture") else { return fallback }
        let suffix = lower.replacingOccurrences(of: "g_texture", with: "")
        return Int(suffix) ?? fallback
    }

    private func mergedShaderTextureReferences(
        materialPass: MaterialPass,
        effectPass: SceneEffectPass?
    ) -> [String?] {
        let count = max(materialPass.textures.count, effectPass?.textures.count ?? 0)
        var references = [String?](repeating: nil, count: count)

        for index in 0..<count {
            if materialPass.textures.indices.contains(index) {
                references[index] = materialPass.textures[index]
            }
            if let effectPass, effectPass.textures.indices.contains(index),
                let override = effectPass.textures[index]
            {
                references[index] = override
            }
        }

        return references
    }

    /// Where a particle system sits: the scene object's transform plus any child offsets.
    private struct ParticlePlacement {
        var origin: CGPoint
        var scale: CGSize
        /// Clockwise on screen.
        var rotation: Double
        var depth: Double
        var depthScale: Double

        func appending(child: ParticleComponent) -> ParticlePlacement {
            let offset = child.vector(named: "origin", fallback: [0, 0, 0])
            let angles = child.vector(named: "angles", fallback: [0, 0, 0])
            let scaling = child.vector(named: "scale", fallback: [1, 1, 1])
            let x = offset.value(at: 0, fallback: 0) * scale.width
            let y = -offset.value(at: 1, fallback: 0) * scale.height
            var result = self
            result.origin.x += x * cos(rotation) - y * sin(rotation)
            result.origin.y += x * sin(rotation) + y * cos(rotation)
            result.depth += offset.value(at: 2, fallback: 0) * depthScale
            result.scale.width *= scaling.value(at: 0, fallback: 1) * cos(sceneRotationRadians(angles.value(at: 1, fallback: 0)))
            result.scale.height *= scaling.value(at: 1, fallback: 1) * cos(sceneRotationRadians(angles.value(at: 0, fallback: 0)))
            result.depthScale *= scaling.value(at: 2, fallback: 1)
            result.rotation -= sceneRotationRadians(angles.value(at: 2, fallback: 0))
            return result
        }
    }

    private func makeParticleSystems(
        object: WallpaperEngineSceneObject,
        index: Int,
        fallbackCanvasSize: CGSize,
        perspectiveFocalLength: Double,
        objectsByID: [Int: WallpaperEngineSceneObject],
        store: SceneAssetStore,
        diagnostics: ScenePlayerDiagnostics
    ) async throws -> [SceneParticleSystem] {
        guard let particlePath = object.particle else { return [] }
        let resolvedParticlePath = store.resolveParticlePath(particlePath) ?? particlePath
        let transform = resolvedTransform(
            for: object, fallbackCanvasSize: fallbackCanvasSize, objectsByID: objectsByID)
        let depthScale = parseVector(object.scale, fallback: [1, 1, 1]).value(at: 2, fallback: 1)
        // Seen from the front, tilting around x or y foreshortens the other axis; half a turn mirrors it.
        let tilt = parseVector(object.angles, fallback: [0, 0, 0])
        let scale = CGSize(
            width: transform.scale.width * cos(sceneRotationRadians(tilt.value(at: 1, fallback: 0))),
            height: transform.scale.height * cos(sceneRotationRadians(tilt.value(at: 0, fallback: 0))))
        return try await makeParticleSystems(
            object: object,
            index: index,
            particlePath: resolvedParticlePath,
            zOffset: 0,
            placement: ParticlePlacement(origin: transform.displayOrigin, scale: scale,
                rotation: -transform.rotation, depth: transform.depth, depthScale: depthScale),
            link: nil,
            perspectiveFocalLength: perspectiveFocalLength,
            objectsByID: objectsByID,
            store: store,
            diagnostics: diagnostics,
            visitedParticlePaths: [])
    }

    private func makeParticleSystems(
        object: WallpaperEngineSceneObject,
        index: Int,
        particlePath: String,
        zOffset: Double,
        placement: ParticlePlacement,
        link: (parent: SceneParticleSystem, event: SceneParticleParentLink.Event, probability: Double)?,
        perspectiveFocalLength: Double,
        objectsByID: [Int: WallpaperEngineSceneObject],
        store: SceneAssetStore,
        diagnostics: ScenePlayerDiagnostics,
        visitedParticlePaths: Set<String>
    ) async throws -> [SceneParticleSystem] {
        let normalizedPath = particlePath.lowercased()
        guard !visitedParticlePaths.contains(normalizedPath) else { return [] }
        let particle = try store.decode(ParticleFile.self, from: particlePath)
        let own = try await makeParticleSystems(
            object: object,
            index: index,
            particlePath: particlePath,
            particle: particle,
            zOffset: zOffset,
            placement: placement,
            link: link,
            perspectiveFocalLength: perspectiveFocalLength,
            objectsByID: objectsByID,
            store: store,
            diagnostics: diagnostics)
        var systems = own

        var childOffset = 0
        for child in particle.children {
            guard let childPath = child.string(["name", "particle", "file"]),
                !childPath.isEmpty
            else {
                continue
            }
            let resolvedChildPath =
                store.resolveParticlePath(
                    childPath,
                    relativeTo: particlePath) ?? childPath
            let event: SceneParticleParentLink.Event?
            switch child.values["type"]?.flexibleString?.lowercased() {
            case "eventspawn": event = .spawn
            case "eventfollow": event = .follow
            case "eventdeath": event = .death
            default: event = nil
            }
            // A zero scale is how authors switch a child off.
            let childScale = child.vector(named: "scale", fallback: [1, 1, 1])
            if childScale.prefix(2).allSatisfy({ $0 == 0 }) { continue }
            // An event child has nothing to react to when its parent emits nothing.
            if event != nil, own.isEmpty { continue }
            let childSystems = try await makeParticleSystems(
                object: object,
                index: index,
                particlePath: resolvedChildPath,
                zOffset: zOffset + 0.01 + Double(childOffset) * 0.01,
                placement: placement.appending(child: child),
                link: event.flatMap { event in
                    own.first.map { ($0, event, child.number("probability", 1)) }
                },
                perspectiveFocalLength: perspectiveFocalLength,
                objectsByID: objectsByID,
                store: store,
                diagnostics: diagnostics,
                visitedParticlePaths: visitedParticlePaths.union([normalizedPath]))
            systems.append(contentsOf: childSystems)
            childOffset += 1
        }
        return systems
    }

    /// Builds one system per emitter of a particle file.
    private func makeParticleSystems(
        object: WallpaperEngineSceneObject,
        index: Int,
        particlePath: String,
        particle: ParticleFile,
        zOffset: Double,
        placement: ParticlePlacement,
        link: (parent: SceneParticleSystem, event: SceneParticleParentLink.Event, probability: Double)?,
        perspectiveFocalLength: Double,
        objectsByID: [Int: WallpaperEngineSceneObject],
        store: SceneAssetStore,
        diagnostics: ScenePlayerDiagnostics
    ) async throws -> [SceneParticleSystem] {
        let style = SceneParticleStyle(path: particlePath)
        let override = object.instanceoverride
        let speedScale = override?.speed ?? 1
        let isPerspective = particle.flags & 4 != 0
        var unsupported: [String] = []

        // Vectors are authored y-up; particle systems simulate y-down.
        func planar(_ vector: [Double], _ scale: Double = 1) -> CGVector {
            CGVector(dx: vector.value(at: 0, fallback: 0) * scale, dy: -vector.value(at: 1, fallback: 0) * scale)
        }
        func ordered(_ a: Double, _ b: Double) -> ClosedRange<Double> { min(a, b)...max(a, b) }

        let lifetime = particle.initializers.component(named: "lifetimerandom")
        // Instance lifetime scales the initializer's range; it is not a
        // replacement duration in seconds (e.g. 10...30 * 0.2 = 2...6).
        let lifeMultiplier = max(0, override?.lifetime ?? 1)
        let lifeRange = ordered(max(0.01, lifetime?.number("min", 0) ?? 1) * lifeMultiplier,
            max(0.01, lifetime?.number("max", 1) ?? 1) * lifeMultiplier)

        let size = particle.initializers.component(named: "sizerandom")
        let sizeMultiplier = max(0, override?.size ?? 1)
        let sizeRange = ordered((size?.number("min", 0) ?? 20) * sizeMultiplier,
            (size?.number("max", 20) ?? 20) * sizeMultiplier)

        let velocity = particle.initializers.component(named: "velocityrandom")
        let velocityMinimum = velocity?.vector(named: "min", fallback: [-32, -32, 0]) ?? [0, 0, 0]
        let velocityMaximum = velocity?.vector(named: "max", fallback: [32, 32, 0]) ?? [0, 0, 0]

        let turbulentVelocities = particle.initializers.components(named: "turbulentvelocityrandom")
            .map { component -> SceneParticleTurbulentVelocity in
                let forward = component.vector(named: "forward", fallback: [0, 1, 0])
                let axis = atan2(forward.value(at: 1, fallback: 1), forward.value(at: 0, fallback: 0))
                return SceneParticleTurbulentVelocity(
                    speed: ordered(component.number("speedmin", 100) * speedScale,
                        component.number("speedmax", 250) * speedScale),
                    deviation: clamp(component.number("scale", 1), 0, 2) * .pi / 2,
                    forwardAngle: -(axis + component.number("offset", 0)),
                    timeScale: component.number("timescale", 1),
                    phase: ordered(component.number("phasemin", 0), component.number("phasemax", 0.1)),
                    audio: component.audioResponse)
            }

        let sequenceVelocity = particle.initializers.component(named: "mapsequencearoundcontrolpoint")
            .map { component in
                SceneParticleSequenceVelocity(
                    minimum: planar(component.vector(named: "speedmin", fallback: [0, 0, 0]), speedScale),
                    maximum: planar(component.vector(named: "speedmax", fallback: [0, 0, 0]), speedScale),
                    count: max(1, Int(component.number("count", 1))))
            }

        // A single number sets the angle around the view axis.
        func roll(_ component: ParticleComponent, _ key: String, _ fallback: Double) -> Double {
            guard let vector = component.values[key]?.vectorValue else { return fallback }
            return vector.count > 2 ? vector[2] : (vector.count == 1 ? vector[0] : fallback)
        }
        var rotationRange = 0.0...0.0
        if let rotation = particle.initializers.component(named: "rotationrandom") {
            rotationRange = ordered(-roll(rotation, "min", 0), -roll(rotation, "max", .pi * 2))
        }
        var angularVelocityRange = 0.0...0.0
        if let spin = particle.initializers.component(named: "angularvelocityrandom") {
            angularVelocityRange = ordered(-roll(spin, "min", -5) * speedScale, -roll(spin, "max", 5) * speedScale)
        }

        var colorMinimum = ParticleColor.white
        var colorMaximum = ParticleColor.white
        let color = particle.initializers.component(named: "colorrandom")
        if let color {
            func parsed(_ key: String, _ fallback: ParticleColor) -> ParticleColor {
                guard let vector = color.values[key]?.vectorValue, vector.count >= 3 else { return fallback }
                return ParticleColor(vector: Array(vector.prefix(3))) ?? fallback
            }
            colorMinimum = parsed("min", ParticleColor(red: 0, green: 0, blue: 0, alpha: 1))
            colorMaximum = parsed("max", .white)
        }
        if let tint = override?.particleColor {
            colorMinimum = colorMinimum.multiplied(by: tint)
            colorMaximum = colorMaximum.multiplied(by: tint)
        }
        let hsvRange = particle.initializers.component(named: "hsvcolorrandom").map { component in
            SceneParticleHSVRange(
                hue: ordered(component.number("huemin", 0), component.number("huemax", 1)),
                hueSteps: Int(component.number("huesteps", 0)),
                saturation: ordered(component.number("saturationmin", 0.8), component.number("saturationmax", 1)),
                value: ordered(component.number("valuemin", 0.8), component.number("valuemax", 1)))
        }

        let alpha = particle.initializers.component(named: "alpharandom")
        let alphaRange = alpha.map { ordered(max(0, $0.number("min", 0.05)), max(0, $0.number("max", 1))) } ?? 1...1

        let movement = particle.operators.component(named: "movement")
        let gravity = movement?.vector(named: "gravity", fallback: [0, 0, 0]) ?? [0, 0, 0]
        let angularMovement = particle.operators.component(named: "angularmovement")

        let alphaFade = particle.operators.component(named: "alphafade")
        func ramp(_ component: ParticleComponent, _ start: Double, _ end: Double) -> SceneParticleRamp {
            SceneParticleRamp(start: start, end: end,
                startTime: component.number("starttime", 0), endTime: component.number("endtime", 1))
        }
        let sizeRamps = particle.operators.components(named: "sizechange").map {
            ramp($0, $0.number("startvalue", 1), $0.number("endvalue", 0))
        }
        let alphaRamps = particle.operators.components(named: "alphachange").map {
            ramp($0, $0.number("startvalue", 1), $0.number("endvalue", 0))
        }
        func rgb(_ component: ParticleComponent, _ key: String) -> SIMD3<Double> {
            let vector = component.vector(named: key, fallback: [1, 1, 1])
            return SIMD3(vector.value(at: 0, fallback: 1), vector.value(at: 1, fallback: 1),
                vector.value(at: 2, fallback: 1))
        }
        let colorRamps = particle.operators.components(named: "colorchange").map {
            SceneParticleColorRamp(start: rgb($0, "startvalue"), end: rgb($0, "endvalue"), timing: ramp($0, 0, 1))
        }
        func oscillators(_ name: String, _ scale: (Double, Double)) -> [SceneParticleOscillator] {
            particle.operators.components(named: name).map {
                SceneParticleOscillator(
                    frequency: ordered($0.number("frequencymin", 0), $0.number("frequencymax", 10)),
                    scale: ordered($0.number("scalemin", scale.0), $0.number("scalemax", scale.1)))
            }
        }
        let sway = particle.operators.component(named: "oscillateposition")
        let swayMask = planar(sway?.vector(named: "mask", fallback: [1, 1, 0]) ?? [0, 0])

        func controlPoint(_ id: Int) -> (offset: SIMD2<Double>, followsPointer: Bool) {
            guard let point = particle.controlPoints.first(where: { Int($0.number("id", -1)) == id }) else {
                return (.zero, false)
            }
            let offset = planar(point.vector(named: "offset", fallback: [0, 0, 0]))
            return (SIMD2(Double(offset.dx), Double(offset.dy)), Int(point.number("flags", 0)) & 1 != 0)
        }
        var forces: [SceneParticleForce] = []
        var velocityRemaps: [SceneParticleVelocityRemap] = []
        func addForce(_ force: SceneParticleForce, _ component: ParticleComponent) {
            forces.append(component.audioResponse.map { .audioDriven(force, $0) } ?? force)
        }
        for component in particle.operators {
            switch component.name {
            case "turbulence":
                let mask = component.vector(named: "mask", fallback: [1, 1, 0])
                addForce(.turbulence(scale: component.number("scale", 0.005),
                    speed: ordered(component.number("speedmin", 500) * speedScale,
                        component.number("speedmax", 1000) * speedScale),
                    timeScale: component.number("timescale", 0.01),
                    phase: ordered(component.number("phasemin", 0), component.number("phasemax", 0)),
                    mask: SIMD2(mask.value(at: 0, fallback: 1), mask.value(at: 1, fallback: 1))), component)
            case "controlpointattract":
                let point = controlPoint(Int(component.number("controlpoint", 0)))
                let shift = planar(component.vector(named: "origin", fallback: [0, 0, 0]))
                forces.append(.attract(center: point.offset + SIMD2(Double(shift.dx), Double(shift.dy)),
                    followsPointer: point.followsPointer,
                    strength: component.number("scale", 100) * speedScale,
                    threshold: component.number("threshold", 1000)))
            case "vortex":
                let point = controlPoint(Int(component.number("controlpoint", 0)))
                let shift = planar(component.vector(named: "offset", fallback: [0, 0, 0]))
                addForce(.vortex(center: point.offset + SIMD2(Double(shift.dx), Double(shift.dy)),
                    followsPointer: point.followsPointer,
                    inner: component.number("distanceinner", 500), outer: component.number("distanceouter", 650),
                    speedInner: component.number("speedinner", 2500) * speedScale,
                    speedOuter: component.number("speedouter", 0) * speedScale), component)
            case "boids":
                forces.append(.boids(neighborhood: component.number("neighborthreshold", 50),
                    separation: component.number("separationfactor", 1), cohesion: component.number("cohesionfactor", 1),
                    alignment: component.number("alignmentfactor", 1)))
            case "remapvalue":
                let output = component.string(["output"])?.lowercased() ?? ""
                let noisy = component.string(["transformfunction"])?.lowercased().contains("noise") == true
                let inputScale = component.number("transforminputscale", 1)
                if noisy, output == "velocity" {
                    let low = planar(component.vector(named: "outputrangemin", fallback: [0, 0, 0]), speedScale)
                    let high = planar(component.vector(named: "outputrangemax", fallback: [1, 1, 1]), speedScale)
                    velocityRemaps.append(.velocity(from: SIMD2(Double(low.dx), Double(low.dy)),
                        to: SIMD2(Double(high.dx), Double(high.dy)), inputScale: inputScale))
                } else if noisy, output == "speed" {
                    velocityRemaps.append(.speed(from: component.number("outputrangemin", 0),
                        to: component.number("outputrangemax", 1), inputScale: inputScale))
                } else {
                    unsupported.append("remapvalue (\(output.isEmpty ? "default output" : output))")
                }
            case "movement", "angularmovement", "alphafade", "alphachange", "sizechange", "colorchange",
                "oscillatealpha", "oscillatesize", "oscillateposition":
                break
            default:
                unsupported.append(component.name)
            }
        }
        let knownInitializers: Set<String> = ["lifetimerandom", "sizerandom", "velocityrandom",
            "turbulentvelocityrandom", "mapsequencearoundcontrolpoint", "rotationrandom",
            "angularvelocityrandom", "colorrandom", "hsvcolorrandom", "alpharandom"]
        unsupported += particle.initializers.map(\.name).filter { !knownInitializers.contains($0) }

        let renderer = particle.renderers.first
        let rendererName = renderer?.name ?? "sprite"
        let renderMode: SceneParticleRenderMode
        switch rendererName {
        case "spritetrail": renderMode = .trail
        case "rope": renderMode = .rope
        case "ropetrail": renderMode = .ropeTrail
        case "sprite": renderMode = .sprite
        default:
            renderMode = .sprite
            unsupported.append(rendererName)
        }

        let materialInfo = try await particleMaterialInfo(
            for: particle,
            style: style,
            particlePath: particlePath,
            store: store,
            diagnostics: diagnostics)

        var ancestors: [WallpaperEngineSceneObject] = []
        var ancestor = object.parent
        var visited = Set<Int>()
        while let id = ancestor, visited.insert(id).inserted, let parent = objectsByID[id] {
            ancestors.append(parent); ancestor = parent.parent
        }

        let scriptedRate = override?.rateSource?.objectValue?["script"] != nil ? override?.rateSource : nil
        let rateScale = max(0, scriptedRate == nil ? (override?.rate ?? 1) : 1)
        let capacity = clamp(Double(particle.maxcount ?? 100) * max(0, override?.count ?? 1), 1, 8192)
        var systems: [SceneParticleSystem] = []

        for (emitterIndex, emitter) in particle.emitters.enumerated() {
            let audioEmission = emitter.audioResponse
            if audioEmission != nil, link != nil {
                // Births would have to be tracked separately for every parent particle.
                unsupported.append("audio-driven emission of an event child")
                continue
            }
            // Omitted rate uses the emitter default, not its storage capacity.
            let rate = max(0, emitter.number("rate", 10)) * rateScale
            let burst = max(0, Int(emitter.number("instantaneous", 0)))
            guard rate > 0 || burst > 0 else { continue }

            let isSphere = emitter.name.contains("sphere")
            func extent(_ key: String, _ fallback: Double) -> SIMD3<Double> {
                let vector = emitter.vector(named: key, fallback: [fallback])
                let x = vector.value(at: 0, fallback: fallback)
                return isSphere || vector.count == 1 ? SIMD3(repeating: x)
                    : SIMD3(x, vector.value(at: 1, fallback: 0), vector.value(at: 2, fallback: 0))
            }
            let farthest = extent("distancemax", 256), nearest = extent("distancemin", 0)
            let directions = emitter.vector(named: "directions", fallback: [1, 1, 0])
            let sign = emitter.vector(named: "sign", fallback: [0, 0, 0])
            let emitterOrigin = emitter.vector(named: "origin", fallback: [0, 0, 0])
            let pointer = controlPoint(Int(emitter.number("controlpoint", 0)))
            let duration = emitter.number("duration", 0)

            // Children reserve their capacity per parent particle, within a bounded total.
            var maxCount = Int(capacity)
            var parentLink: SceneParticleParentLink?
            if let link {
                let perParent = rate > 0
                    ? min(maxCount, burst + Int((rate * (lifeRange.upperBound + link.parent.lifeRange.upperBound)).rounded(.up)) + 1)
                    : min(maxCount, burst)
                let bounded = max(1, min(perParent, 8192 / max(1, link.parent.maxCount)))
                parentLink = SceneParticleParentLink(parent: link.parent, event: link.event,
                    probability: link.probability > 0 ? link.probability : 1, countPerParent: bounded)
                maxCount = bounded * link.parent.maxCount
            }

            let suffix = emitterIndex == 0 ? "" : "#\(emitterIndex)"
            let id = "\(object.id ?? index)-\(particlePath)\(suffix)"
            var system = SceneParticleSystem(
                id: id,
                origin: placement.origin,
                zIndex: Double(index) + 0.5 + zOffset,
                style: style,
                maxCount: maxCount,
                lifeRange: lifeRange,
                sizeRange: sizeRange,
                velocityMin: planar(velocityMinimum, speedScale),
                velocityMax: planar(velocityMaximum, speedScale),
                gravity: planar(gravity, speedScale),
                emitterShape: isSphere ? .sphere : .box,
                emitterSize: CGSize(
                    width: abs(farthest.x * directions.value(at: 0, fallback: 1)) * 2,
                    height: abs(farthest.y * directions.value(at: 1, fallback: 1)) * 2),
                colorMin: colorMinimum,
                colorMax: colorMaximum,
                fadeIn: alphaFade.map { max(0, $0.number("fadeintime", 0.5)) } ?? 0,
                fadeOut: alphaFade.map { max(0, $0.number("fadeouttime", 0.5)) } ?? 0,
                opacity: max(0, override?.alpha ?? 1) * materialInfo.opacityMultiplier,
                prewarmTime: particle.starttime ?? 0,
                sizeChange: nil,
                oscillationMask: swayMask,
                oscillationScaleRange: sway.map { ordered($0.number("scalemin", 0), $0.number("scalemax", 10)) } ?? 0...0,
                oscillationFrequencyRange: sway.map { ordered($0.number("frequencymin", 0), $0.number("frequencymax", 5)) } ?? 0...0,
                seed: Double(id.stableHash % 10_000),
                spriteFrames: materialInfo.spriteFrames,
                spriteAspectRatio: materialInfo.spriteAspectRatio,
                renderMode: renderMode,
                additiveBlending: materialInfo.additiveBlending,
                trailLength: max(0, renderer?.number("length", 0.05) ?? 0.05),
                rotationRange: rotationRange,
                angularVelocityRange: angularVelocityRange,
                alphaRange: alphaRange,
                relativeFade: alphaFade != nil,
                animateSequence: particle.animationmode?.lowercased() != "randomframe",
                emissionRate: rate,
                trailMinimum: max(0, renderer?.number("minlength", 0) ?? 0),
                trailMaximum: max(0, renderer?.number("maxlength", 10) ?? 10),
                mouseEmitterOffset: pointer.followsPointer
                    ? CGPoint(x: pointer.offset.x, y: pointer.offset.y) : nil,
                refraction: materialInfo.refraction,
                visibilityBinding: object.visibilityBinding,
                visibilityChain: visibilityChain(of: object, index: index, objectsByID: objectsByID),
                simulationRateSource: scriptedRate)
            system.transformScale = placement.scale
            system.transformRotation = placement.rotation
            system.depthScale = placement.depthScale
            system.originDepth = placement.depth
            system.perspectiveDistance = isPerspective ? perspectiveFocalLength : 0
            system.moves = movement != nil
            system.rotates = angularMovement != nil
            system.drag = max(0, movement?.number("drag", 0) ?? 0)
            system.angularDrag = max(0, angularMovement?.number("drag", 0) ?? 0)
            system.angularForce = angularMovement.map { -roll($0, "force", 0) * speedScale } ?? 0
            system.burstCount = min(burst, parentLink?.countPerParent ?? maxCount)
            system.emissionDuration = duration > 0 ? duration : nil
            let fixedOffset = pointer.followsPointer ? .zero : pointer.offset
            system.emitterOffset = SIMD3(emitterOrigin.value(at: 0, fallback: 0) + fixedOffset.x,
                -emitterOrigin.value(at: 1, fallback: 0) + fixedOffset.y, emitterOrigin.value(at: 2, fallback: 0))
            system.emitterDepth = isPerspective
                ? abs(farthest.z * directions.value(at: 2, fallback: 0)) * 2 : 0
            let reach = max(farthest.x, farthest.y)
            system.emitterInner = reach > 0 ? clamp(max(nearest.x, nearest.y) / reach, 0, 1) : 0
            system.emitterSign = SIMD3(sign.value(at: 0, fallback: 0), -sign.value(at: 1, fallback: 0),
                sign.value(at: 2, fallback: 0))
            system.emitterSpeed = ordered(emitter.number("speedmin", 0) * speedScale,
                emitter.number("speedmax", 0) * speedScale)
            system.depthVelocity = ordered(velocityMinimum.value(at: 2, fallback: 0) * speedScale,
                velocityMaximum.value(at: 2, fallback: 0) * speedScale)
            system.depthGravity = gravity.value(at: 2, fallback: 0) * speedScale
            system.turbulentVelocities = turbulentVelocities
            system.sequenceVelocity = sequenceVelocity
            system.forces = movement == nil ? [] : forces
            func exponent(_ component: ParticleComponent?) -> Double { max(0.0001, component?.number("exponent", 1) ?? 1) }
            system.lifeExponent = exponent(lifetime)
            system.sizeExponent = exponent(size)
            system.alphaExponent = exponent(alpha)
            system.colorExponent = exponent(color)
            system.velocityExponent = exponent(velocity)
            system.alphaRamps = alphaRamps
            system.sizeRamps = sizeRamps
            system.colorRamps = colorRamps
            system.alphaOscillators = oscillators("oscillatealpha", (0, 1))
            system.sizeOscillators = oscillators("oscillatesize", (0.8, 1.2))
            system.oscillationPhase = sway?.number("phasemin", 0) ?? 0
            system.hsvRange = hsvRange
            system.brightness = materialInfo.brightness
            system.sequenceMultiplier = max(0, particle.sequencemultiplier ?? 1)
            system.ropeSubdivision = Int(clamp(renderer?.number("subdivision", 3) ?? 3, 1, 8))
            system.ropeTrail = SceneParticleRopeTrail(duration: max(0.01, renderer?.number("length", 1) ?? 1),
                segments: Int(clamp(renderer?.number("segments", 4) ?? 4, 1, 32)),
                fadesOpacity: renderer?.values["fadealpha"]?.boolValue ?? false,
                fadesSize: renderer?.values["fadesize"]?.boolValue ?? false)
            system.velocityRemaps = movement == nil ? [] : velocityRemaps
            system.parentLink = parentLink
            system.audioEmission = audioEmission
            systems.append(system)
        }
        if !unsupported.isEmpty {
            diagnostics.warning("Particles",
                "\(particlePath): not simulated yet: \(Set(unsupported).sorted().joined(separator: ", "))")
        }
        return systems
    }

    private func particleMaterialInfo(
        for particle: ParticleFile,
        style: SceneParticleStyle,
        particlePath: String,
        store: SceneAssetStore,
        diagnostics: ScenePlayerDiagnostics
    ) async throws -> ParticleMaterialInfo {
        var overbright = 1.0
        var additiveBlending = false
        var textureCandidates: [String] = []
        var refraction: SceneParticleRefraction?

        if let declaredMaterialPath = particle.material {
            let materialPath =
                store.resolveParticleMaterialPath(
                    declaredMaterialPath,
                    particlePath: particlePath) ?? declaredMaterialPath
            if let material = try? store.decode(MaterialFile.self, from: materialPath) {
                let pass = material.passes?.first
                overbright =
                    pass?.double(["ui_editor_properties_overbright", "overbright"], fallback: 1)
                    ?? 1
                additiveBlending = pass?.blending?.lowercased().contains("add") == true
                if (pass?.combos?["refract"]?.doubleValue ?? 0) != 0,
                    let pass, pass.textures.count > 1,
                    let normalName = pass.textures[1],
                    let normalPath = store.resolveTexturePath(textureName:normalName,materialPath:materialPath),
                    case .image(let normalImage) = try? await makeLayerContent(texturePath:normalPath,store:store) {
                    let format = textureMetadata(for:normalPath,store:store)?.format?.lowercased() ?? ""
                    let frames = rawParticleFrames(image:normalImage,path:normalPath,store:store)
                        .compactMap { Self.canonicalParticleNormal($0,format:format) }
                    if !frames.isEmpty {
                        refraction = SceneParticleRefraction(normalFrames:frames,
                            amount:pass.double(["ui_editor_properties_refract_amount", "refract_amount"],fallback:0.05))
                    }
                }
                // Particle texture slots have fixed semantics: slot 0 is albedo,
                // slot 1 is a packed normal/coverage map, never a substitute sprite.
                if let first = pass?.textures.compactMap({ $0 }).first,
                    let path = store.resolveTexturePath(textureName:first,materialPath:materialPath) {
                    textureCandidates.append(path)
                } else if let selected = selectedTexture(
                    in: material,
                    materialPath: materialPath,
                    store: store,
                    mode: .automatic)
                {
                    diagnostics.info(
                        "Particles",
                        "Resolved \(particlePath) material texture \(selected.path)")
                    textureCandidates.append(
                        contentsOf: particleTextureCandidates(
                            selectedTexturePath: selected.path,
                            materialPath: materialPath))
                } else {
                    diagnostics.warning(
                        "Particles",
                        "Could not resolve particle material texture for \(particlePath) using \(materialPath)"
                    )
                }
            } else {
                diagnostics.warning(
                    "Particles",
                    "Could not load particle material \(materialPath) for \(particlePath)")
            }
        }

        var seenTexturePaths = Set<String>()
        for texturePath in textureCandidates {
            let normalizedPath = texturePath.lowercased()
            guard seenTexturePaths.insert(normalizedPath).inserted else { continue }
            guard
                case .image(let image) = try? await makeLayerContent(
                    texturePath: texturePath,
                    store: store)
            else {
                continue
            }
            if isLikelyPlaceholderParticleSprite(image) {
                diagnostics.warning(
                    "Particles",
                    "Ignoring placeholder particle sprite \(texturePath) for \(particlePath)")
                continue
            }
            return ParticleMaterialInfo(
                spriteFrames: particleSpriteFrames(
                    from: image,
                    texturePath: texturePath,
                    store: store,
                    style: style,
                    animationMode: particle.animationmode,
                    additiveBlending: additiveBlending,
                    diagnostics: diagnostics,
                    particlePath: particlePath),
                brightness: max(0, overbright),
                additiveBlending: additiveBlending,
                refraction:refraction)
        }

        if style == .fog || style == .smoke,
            let fallbackFog = proceduralFogParticleImage()
        {
            diagnostics.warning(
                "Particles",
                "Using procedural \(style == .fog ? "fog" : "smoke") fallback for \(particlePath)")
            return ParticleMaterialInfo(
                spriteFrames: [fallbackFog],
                opacityMultiplier: style == .fog ? 1.6 : 1.2,
                additiveBlending: false)
        }

        return ParticleMaterialInfo(
            spriteFrames: [],
            brightness: max(0, overbright))
    }

    private func rawParticleFrames(image:NSImage,path:String,store:SceneAssetStore) -> [NSImage] {
        guard let cg = image.cgImage(forProposedRect:nil,context:nil,hints:nil) else { return [] }
        if let data = try? store.data(for:path), let atlas = TexDecoder.spriteFrames(from:data) {
            return atlas.compactMap { frame in
                cg.cropping(to:frame.rect).map { NSImage(cgImage:$0,size:CGSize(width:$0.width,height:$0.height)) }
            }
        }
        return [image]
    }

    /// Direction in red and green, strength in blue. Strength must not be stored as alpha: transparent
    /// pixels lose their direction when an image is uploaded.
    static func canonicalParticleNormal(_ image:NSImage,format:String) -> NSImage? {
        guard let cg = image.cgImage(forProposedRect:nil,context:nil,hints:nil),
            let context = CGContext(data:nil,width:cg.width,height:cg.height,bitsPerComponent:8,bytesPerRow:cg.width*4,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue),
            let bytes = context.data?.assumingMemoryBound(to:UInt8.self) else { return nil }
        context.draw(cg,in:CGRect(x:0,y:0,width:cg.width,height:cg.height))
        var output = [UInt8](repeating:0,count:cg.width*cg.height*4)
        for i in stride(from:0,to:output.count,by:4) {
            let alpha = Double(bytes[i+3])/255
            let r = alpha > 0 ? min(255,Double(bytes[i])/alpha) : 0
            let g = alpha > 0 ? min(255,Double(bytes[i+1])/alpha) : 0
            if format == "rg88" {
                output[i] = UInt8(g); output[i+1] = UInt8(r); output[i+2] = 255
            } else {
                output[i] = UInt8(min(255,Double(bytes[i+3]) + (format.contains("dxt1") || format.contains("bc7") ? 4.4625 : 0)))
                output[i+1] = UInt8(g); output[i+2] = UInt8(r)
            }
            output[i+3] = 255
        }
        guard let provider = CGDataProvider(data:Data(output) as CFData),
            let normal = CGImage(width:cg.width,height:cg.height,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:cg.width*4,
                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGBitmapInfo(rawValue:CGImageAlphaInfo.last.rawValue),
                provider:provider,decode:nil,shouldInterpolate:true,intent:.defaultIntent) else { return nil }
        return NSImage(cgImage:normal,size:CGSize(width:cg.width,height:cg.height))
    }

    private func particleTextureCandidates(
        selectedTexturePath: String,
        materialPath: String
    ) -> [String] {
        let normalized = selectedTexturePath
        let base = (normalized as NSString).deletingPathExtension
        let ext = (normalized as NSString).pathExtension.lowercased()
        var candidates: [String] = []

        candidates.append(normalized)
        if ext == "tex" {
            candidates.append("\(base)_preview.gif")
        }

        let materialDirectory = (materialPath as NSString).deletingLastPathComponent
        let fileName = (base as NSString).lastPathComponent
        let directory = (base as NSString).deletingLastPathComponent
        if directory.contains("particle") {
            candidates.append("materials/\(directory)/\(fileName)_preview.gif")
            candidates.append("materials/\(directory)/\(fileName).tex")
        }
        if materialDirectory.contains("materials/particle") {
            candidates.append("materials/particle/\(fileName)_preview.gif")
            candidates.append("materials/particle/\(fileName).tex")
        }

        var deduped: [String] = []
        var seen = Set<String>()
        for candidate in candidates {
            let key = candidate.lowercased()
            if seen.insert(key).inserted {
                deduped.append(candidate)
            }
        }
        return deduped
    }

    private func nativeWaterParticleTextureCandidates(
        style: SceneParticleStyle,
        particlePath: String
    ) -> [String] {
        let lowerPath = particlePath.lowercased()
        switch style {
        case .rain:
            return [
                "materials/particle/water/rain_drops_0_preview.gif",
                "materials/particle/water/rain_drops_sheet_preview.gif",
                "materials/particle/water/rain_drops_0.tex",
                "materials/particle/water/shower_stream_0.tex",
                "materials/particle/water/rain_drops_sheet.tex",
            ]
        case .splash:
            return [
                "materials/particle/water/ripple_single_preview.gif",
                "materials/particle/water/small_splash_preview.gif",
                "materials/particle/water/ripple_single.tex",
                "materials/particle/water/splash_0.tex",
                "materials/particle/water/small_splash.tex",
            ]
        case .droplet where lowerPath.contains("rain") || lowerPath.contains("water"):
            return [
                "materials/particle/water/rain_drops_0_preview.gif",
                "materials/particle/water/rain_drops_0.tex",
                "materials/particle/water/rain_drops_sheet.tex",
            ]
        default:
            return []
        }
    }

    private func particleSpriteFrames(
        from image: NSImage,
        texturePath: String,
        store: SceneAssetStore,
        style: SceneParticleStyle,
        animationMode: String?,
        additiveBlending: Bool,
        diagnostics: ScenePlayerDiagnostics,
        particlePath: String
    ) -> [NSImage] {
        if let data = try? store.data(for: texturePath),
            let atlas = TexDecoder.spriteFrames(from: data),
            let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        {
            return atlas.compactMap { frame in
                guard let crop = cgImage.cropping(to: frame.rect) else { return nil }
                return preparedParticleFrame(from: crop, style: style, additiveBlending: additiveBlending)
            }
        }
        if let metadataFrames = textureSpriteSheetFrames(
            from: image,
            texturePath: texturePath,
            store: store,
            style: style,
            additiveBlending: additiveBlending)
        {
            diagnostics.info(
                "Particles",
                "Split \(texturePath) into \(metadataFrames.count) sprite frame(s) for \(particlePath)"
            )
            return metadataFrames
        }

        let mode = animationMode?.lowercased() ?? ""
        guard mode.contains("randomframe") || mode.contains("sequence") else {
            let metadata = textureMetadata(for: texturePath, store: store)
            let formatLower = metadata?.format?.lowercased()
            let sourceIsR8 = formatLower == "r8"
            let sourceIsRG88 = formatLower == "rg88"

            var proposedRect = CGRect(origin: .zero, size: image.size)
            if let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
            {
                if sourceIsR8 || sourceIsRG88 {
                    if let alphaCG = cgImageLuminanceAlpha(from: cgImage, whiteRGB: true) {
                        let alphaImage = NSImage(
                            cgImage: alphaCG,
                            size: CGSize(
                                width: CGFloat(alphaCG.width), height: CGFloat(alphaCG.height)))
                        return [alphaImage]
                    }
                }

                if cgImageHasUsefulAlpha(cgImage) && !additiveBlending {
                    return [image]
                }

                if style == .fog || style == .smoke {
                    if let alphaCG = cgImageLuminanceAlpha(from: cgImage, whiteRGB: true) {
                        let alphaImage = NSImage(
                            cgImage: alphaCG,
                            size: CGSize(
                                width: CGFloat(alphaCG.width), height: CGFloat(alphaCG.height)))
                        return [alphaImage]
                    }
                }

                let needsDerivedAlpha = !cgImageHasUsefulAlpha(cgImage)
                if (needsDerivedAlpha || additiveBlending)
                    && (additiveBlending || cgImageLikelyLuminanceMask(cgImage)),
                    let alphaCG = cgImageLuminanceAlpha(from: cgImage, whiteRGB: additiveBlending)
                {
                    let alphaImage = NSImage(
                        cgImage: alphaCG,
                        size: CGSize(width: CGFloat(alphaCG.width), height: CGFloat(alphaCG.height))
                    )
                    return [alphaImage]
                }
            }
            return [image]
        }

        if let atlasFrames = regularParticleAtlasFrames(
            from: image,
            style: style,
            additiveBlending: additiveBlending)
        {
            diagnostics.info(
                "Particles",
                "Split \(texturePath) into \(atlasFrames.count) inferred atlas frame(s) for \(particlePath)"
            )
            return atlasFrames
        }

        let frames = alphaComponentSpriteFrames(
            from: image,
            style: style,
            additiveBlending: additiveBlending)
        return frames.isEmpty ? [image] : frames
    }

    private func proceduralFogParticleImage() -> NSImage? {
        let size = CGSize(width: 256, height: 256)
        let image = NSImage(size: size)
        image.lockFocus()
        defer { image.unlockFocus() }

        NSColor.clear.setFill()
        NSBezierPath(rect: CGRect(origin: .zero, size: size)).fill()

        let center = CGPoint(x: size.width * 0.5, y: size.height * 0.5)
        for step in stride(from: 96, through: 4, by: -4) {
            let radius = CGFloat(step)
            let normalized = Double(step) / 96.0
            let alpha = pow(normalized, 1.7) * 0.08
            NSColor(calibratedWhite: 1, alpha: alpha).setFill()
            NSBezierPath(
                ovalIn: CGRect(
                    x: center.x - radius * 1.35,
                    y: center.y - radius * 0.78,
                    width: radius * 2.7,
                    height: radius * 1.56)
            )
            .fill()
        }

        return image
    }

    private func textureSpriteSheetFrames(
        from image: NSImage,
        texturePath: String,
        store: SceneAssetStore,
        style: SceneParticleStyle,
        additiveBlending: Bool
    ) -> [NSImage]? {
        guard let metadata = textureMetadata(for: texturePath, store: store),
            let sequence = metadata.spritesheetsequences?.first,
            sequence.frames > 1,
            sequence.width > 0,
            sequence.height > 0
        else {
            return nil
        }

        var proposedRect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
        else {
            return nil
        }

        let frameWidth = min(sequence.width, cgImage.width)
        let frameHeight = min(sequence.height, cgImage.height)
        guard frameWidth > 0, frameHeight > 0 else { return nil }

        let columns = max(1, cgImage.width / frameWidth)
        let maxFrames = min(sequence.frames, columns * max(1, cgImage.height / frameHeight))
        let formatLower = metadata.format?.lowercased()
        let sourceIsR8 = formatLower == "r8"
        let sourceIsRG88 = formatLower == "rg88"
        var frames: [NSImage] = []
        frames.reserveCapacity(maxFrames)

        for frameIndex in 0..<maxFrames {
            let column = frameIndex % columns
            let row = frameIndex / columns
            let crop = CGRect(
                x: column * frameWidth,
                y: row * frameHeight,
                width: frameWidth,
                height: frameHeight)
            guard let cropped = cgImage.cropping(to: crop) else { continue }

            if sourceIsR8 || sourceIsRG88 {
                let alphaCG = cgImageLuminanceAlpha(from: cropped, whiteRGB: true) ?? cropped
                let frameCG = alphaCG
                let frame = NSImage(
                    cgImage: frameCG,
                    size: CGSize(width: CGFloat(frameCG.width), height: CGFloat(frameCG.height)))
                frames.append(frame)
            } else if let frame = preparedParticleFrame(
                from: cropped,
                style: style,
                additiveBlending: additiveBlending)
            {
                frames.append(frame)
            }
        }

        return frames.isEmpty ? nil : frames
    }

    private func regularParticleAtlasFrames(
        from image: NSImage,
        style: SceneParticleStyle,
        additiveBlending: Bool
    ) -> [NSImage]? {
        var proposedRect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
        else {
            return nil
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return nil }

        let aspect = Double(width) / Double(height)
        let columns = aspect >= 1.8 ? Int(aspect.rounded()) : 1
        let rows = aspect <= 0.56 ? Int((1.0 / max(aspect, 0.01)).rounded()) : 1
        guard columns > 1 || rows > 1, columns <= 64, rows <= 64 else { return nil }

        let frameCount = columns * rows
        var frames: [NSImage] = []
        frames.reserveCapacity(frameCount)

        for row in 0..<rows {
            for column in 0..<columns {
                let minX = Int((Double(column) * Double(width) / Double(columns)).rounded(.down))
                let maxX = Int(
                    (Double(column + 1) * Double(width) / Double(columns)).rounded(.down))
                let minY = Int((Double(row) * Double(height) / Double(rows)).rounded(.down))
                let maxY = Int((Double(row + 1) * Double(height) / Double(rows)).rounded(.down))
                let crop = CGRect(
                    x: minX,
                    y: minY,
                    width: max(1, maxX - minX),
                    height: max(1, maxY - minY))
                guard let cropped = cgImage.cropping(to: crop),
                    let frame = preparedParticleFrame(
                        from: cropped,
                        style: style,
                        additiveBlending: additiveBlending)
                else {
                    continue
                }
                frames.append(frame)
            }
        }

        return frames.count > 1 ? frames : nil
    }

    private func preparedParticleFrame(
        from cgImage: CGImage,
        style: SceneParticleStyle,
        additiveBlending: Bool
    ) -> NSImage? {
        let shouldUseWhiteMask = style == .fog || style == .smoke || additiveBlending
        var prepared = cgImage
        if (!cgImageHasUsefulAlpha(cgImage) || additiveBlending)
            && (additiveBlending || cgImageLikelyLuminanceMask(cgImage)),
            let alphaCG = cgImageLuminanceAlpha(from: cgImage, whiteRGB: shouldUseWhiteMask)
        {
            prepared = alphaCG
        }
        return NSImage(
            cgImage: prepared,
            size: CGSize(width: CGFloat(prepared.width), height: CGFloat(prepared.height)))
    }

    private func textureMetadata(for texturePath: String, store: SceneAssetStore)
        -> TextureSidecarMetadata?
    {
        let candidates = [
            "\(texturePath)-json",
            "\(texturePath).json",
            "\(texturePath).tex-json",
        ]
        for candidate in candidates {
            if let metadata = try? store.decode(TextureSidecarMetadata.self, from: candidate) {
                return metadata
            }
        }
        return nil
    }

    private func layerContentWithDerivedAlphaIfNeeded(
        _ content: SceneRenderLayer.Content,
        selectedTexturePath: String,
        pass: MaterialPass,
        object: WallpaperEngineSceneObject
    ) -> SceneRenderLayer.Content {
        guard case .image(let image) = content else { return content }
        var proposedRect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
        else {
            return content
        }

        let lowerPath = selectedTexturePath.lowercased()
        let lowerBlending = pass.blending?.lowercased() ?? ""
        let colorBlendMode = object.colorBlendMode ?? 0
        let pathSuggestsMaskLikeTexture =
            lowerPath.contains("/masks/")
            || lowerPath.contains("_mask")
            || lowerPath.contains("aura")
            || lowerPath.contains("fog")
            || lowerPath.contains("smoke")
            || lowerPath.contains("glow")
            || lowerPath.contains("light")
        let shouldDeriveAlpha =
            !cgImageHasUsefulAlpha(cgImage)
            // Authored color blending composites the texture's own color and alpha.
            && colorBlendMode == 0
            && (pathSuggestsMaskLikeTexture || lowerBlending.contains("add"))
            && cgImageLikelyLuminanceMask(cgImage)

        guard shouldDeriveAlpha,
            let alphaCG = cgImageLuminanceAlpha(from: cgImage, whiteRGB: false)
        else {
            return content
        }
        let alphaImage = NSImage(
            cgImage: alphaCG,
            size: CGSize(width: CGFloat(alphaCG.width), height: CGFloat(alphaCG.height)))
        return .image(alphaImage)
    }

    private func cgImagePixels(from cgImage: CGImage) -> (pixels: [UInt8], width: Int, height: Int)?
    {
        let w = cgImage.width
        let h = cgImage.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard
            let context = CGContext(
                data: &pixels,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                    | CGBitmapInfo.byteOrder32Big.rawValue
            )
        else {
            return nil
        }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (pixels, w, h)
    }

    private func cgEdgeLuminanceEstimate(pixels: [UInt8], width: Int, height: Int) -> Double {
        let stepX = max(1, width / 24)
        let stepY = max(1, height / 24)
        var samples: [Double] = []
        samples.reserveCapacity(128)

        var x = 0
        while x < width {
            for y in [0, height - 1] {
                let idx = (y * width + x) * 4
                let r = Double(pixels[idx]) / 255.0
                let g = Double(pixels[idx + 1]) / 255.0
                let b = Double(pixels[idx + 2]) / 255.0
                samples.append(r * 0.299 + g * 0.587 + b * 0.114)
            }
            x += stepX
        }
        var y = 0
        while y < height {
            for x in [0, width - 1] {
                let idx = (y * width + x) * 4
                let r = Double(pixels[idx]) / 255.0
                let g = Double(pixels[idx + 1]) / 255.0
                let b = Double(pixels[idx + 2]) / 255.0
                samples.append(r * 0.299 + g * 0.587 + b * 0.114)
            }
            y += stepY
        }
        guard !samples.isEmpty else { return 0 }
        samples.sort()
        return samples[samples.count / 2]
    }

    private func cgImageHasUsefulAlpha(_ cgImage: CGImage) -> Bool {
        guard let (pixels, w, h) = cgImagePixels(from: cgImage) else { return false }
        let stepX = max(1, w / 32)
        let stepY = max(1, h / 32)
        var translucentSamples = 0
        var sampleCount = 0
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let idx = (y * w + x) * 4
                let a = pixels[idx + 3]
                sampleCount += 1
                if a < 250 {
                    translucentSamples += 1
                }
                x += stepX
            }
            y += stepY
        }
        return sampleCount > 0 && Double(translucentSamples) / Double(sampleCount) > 0.02
    }

    private func cgImageLikelyLuminanceMask(_ cgImage: CGImage) -> Bool {
        guard let (pixels, w, h) = cgImagePixels(from: cgImage) else { return false }
        let background = cgEdgeLuminanceEstimate(pixels: pixels, width: w, height: h)
        var maxDelta = 0.0
        let stepX = max(1, w / 48)
        let stepY = max(1, h / 48)
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let idx = (y * w + x) * 4
                let r = Double(pixels[idx]) / 255.0
                let g = Double(pixels[idx + 1]) / 255.0
                let b = Double(pixels[idx + 2]) / 255.0
                let a = Double(pixels[idx + 3]) / 255.0

                let unPremulR = a > 0 ? min(max(r / a, 0), 1) : 0
                let unPremulG = a > 0 ? min(max(g / a, 0), 1) : 0
                let unPremulB = a > 0 ? min(max(b / a, 0), 1) : 0

                let luminance = unPremulR * 0.299 + unPremulG * 0.587 + unPremulB * 0.114
                maxDelta = max(maxDelta, luminance - background)
                x += stepX
            }
            y += stepY
        }
        return maxDelta > 0.08 || background < 0.08
    }

    private func cgImageLuminanceAlpha(from cgImage: CGImage, whiteRGB: Bool) -> CGImage? {
        guard let (pixels, w, h) = cgImagePixels(from: cgImage) else { return nil }
        var outPixels = [UInt8](repeating: 0, count: w * h * 4)

        let background =
            whiteRGB ? 0.0 : cgEdgeLuminanceEstimate(pixels: pixels, width: w, height: h)
        let divisor = max(0.08, 1.0 - background)

        for i in 0..<(w * h) {
            let r = Double(pixels[i * 4]) / 255.0
            let g = Double(pixels[i * 4 + 1]) / 255.0
            let b = Double(pixels[i * 4 + 2]) / 255.0
            let a = Double(pixels[i * 4 + 3]) / 255.0

            let unPremulR = a > 0 ? min(max(r / a, 0), 1) : 0
            let unPremulG = a > 0 ? min(max(g / a, 0), 1) : 0
            let unPremulB = a > 0 ? min(max(b / a, 0), 1) : 0

            let luminance = unPremulR * 0.299 + unPremulG * 0.587 + unPremulB * 0.114
            let alpha = min(max((luminance - background - 0.015) / divisor, 0), 1) * a

            let finalA = UInt8(alpha * 255.0)
            if whiteRGB {
                outPixels[i * 4] = finalA
                outPixels[i * 4 + 1] = finalA
                outPixels[i * 4 + 2] = finalA
                outPixels[i * 4 + 3] = finalA
            } else {
                outPixels[i * 4] = UInt8(unPremulR * alpha * 255.0)
                outPixels[i * 4 + 1] = UInt8(unPremulG * alpha * 255.0)
                outPixels[i * 4 + 2] = UInt8(unPremulB * alpha * 255.0)
                outPixels[i * 4 + 3] = finalA
            }
        }

        let provider = CGDataProvider(data: Data(outPixels) as CFData)!
        return CGImage(
            width: w, height: h,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.union(
                CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private func cgImageTrimTransparentEdges(_ cgImage: CGImage) -> CGImage? {
        guard let (pixels, w, h) = cgImagePixels(from: cgImage), w > 0, h > 0 else {
            return nil
        }

        var minX = w
        var maxX = -1
        var minY = h
        var maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let alpha = pixels[(y * w + x) * 4 + 3]
                guard alpha > 4 else { continue }
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }

        guard maxX >= minX, maxY >= minY else { return nil }
        let padding = 2
        let cropMinX = max(0, minX - padding)
        let cropMinY = max(0, minY - padding)
        let cropMaxX = min(w - 1, maxX + padding)
        let cropMaxY = min(h - 1, maxY + padding)
        guard cropMinX > 0 || cropMinY > 0 || cropMaxX < w - 1 || cropMaxY < h - 1 else {
            return cgImage
        }
        return cgImage.cropping(
            to: CGRect(
                x: cropMinX,
                y: cropMinY,
                width: cropMaxX - cropMinX + 1,
                height: cropMaxY - cropMinY + 1))
    }

    private func cgImageDarkAlphaSpriteAsWhiteMask(_ cgImage: CGImage) -> CGImage? {
        guard let (pixels, w, h) = cgImagePixels(from: cgImage) else { return nil }

        let stepX = max(1, w / 48)
        let stepY = max(1, h / 48)
        var alphaWeightedLuminance = 0.0
        var alphaWeight = 0.0
        var translucentSamples = 0
        var visibleSamples = 0
        var y = 0
        while y < h {
            var x = 0
            while x < w {
                let idx = (y * w + x) * 4
                let a = Double(pixels[idx + 3]) / 255.0
                if a > 0.03 {
                    visibleSamples += 1
                    if a < 0.98 {
                        translucentSamples += 1
                    }
                    let r = Double(pixels[idx]) / 255.0
                    let g = Double(pixels[idx + 1]) / 255.0
                    let b = Double(pixels[idx + 2]) / 255.0

                    let unPremulR = a > 0 ? min(max(r / a, 0), 1) : 0
                    let unPremulG = a > 0 ? min(max(g / a, 0), 1) : 0
                    let unPremulB = a > 0 ? min(max(b / a, 0), 1) : 0

                    let luminance = unPremulR * 0.299 + unPremulG * 0.587 + unPremulB * 0.114
                    alphaWeightedLuminance += luminance * a
                    alphaWeight += a
                }
                x += stepX
            }
            y += stepY
        }

        guard visibleSamples > 0, alphaWeight > 0 else { return nil }
        let averageLuminance = alphaWeightedLuminance / alphaWeight
        let hasUsefulTransparency = Double(translucentSamples) / Double(visibleSamples) > 0.05
        guard hasUsefulTransparency && averageLuminance < 0.35 else { return nil }

        var outPixels = [UInt8](repeating: 0, count: w * h * 4)
        for i in 0..<(w * h) {
            let a = pixels[i * 4 + 3]
            outPixels[i * 4] = a
            outPixels[i * 4 + 1] = a
            outPixels[i * 4 + 2] = a
            outPixels[i * 4 + 3] = a
        }

        let provider = CGDataProvider(data: Data(outPixels) as CFData)!
        return CGImage(
            width: w, height: h,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.union(
                CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private func imageHasUsefulAlpha(_ image: NSImage) -> Bool {
        guard
            let tiff = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff),
            bitmap.hasAlpha
        else {
            return false
        }

        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        guard width > 0, height > 0 else { return false }
        let stepX = max(1, width / 32)
        let stepY = max(1, height / 32)
        var translucentSamples = 0
        var sampleCount = 0
        var y = 0
        while y < height {
            var x = 0
            while x < width {
                if let color = bitmap.colorAt(x: x, y: y) {
                    sampleCount += 1
                    if color.alphaComponent < 0.98 {
                        translucentSamples += 1
                    }
                }
                x += stepX
            }
            y += stepY
        }
        return sampleCount > 0 && Double(translucentSamples) / Double(sampleCount) > 0.02
    }

    private func likelyLuminanceMaskImage(_ image: NSImage) -> Bool {
        guard
            let tiff = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff)
        else {
            return false
        }

        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        guard width > 0, height > 0 else { return false }
        let background = edgeLuminanceEstimate(bitmap)
        var maxDelta = 0.0
        let stepX = max(1, width / 48)
        let stepY = max(1, height / 48)
        var y = 0
        while y < height {
            var x = 0
            while x < width {
                if let color = bitmap.colorAt(x: x, y: y) {
                    let luminance =
                        Double(color.redComponent) * 0.299
                        + Double(color.greenComponent) * 0.587
                        + Double(color.blueComponent) * 0.114
                    maxDelta = max(maxDelta, luminance - background)
                }
                x += stepX
            }
            y += stepY
        }
        return maxDelta > 0.08 || background < 0.08
    }

    private func darkAlphaSpriteAsWhiteMask(_ image: NSImage) -> NSImage? {
        guard
            let tiff = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff),
            bitmap.hasAlpha
        else {
            return nil
        }

        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        guard width > 0, height > 0, width * height <= 8_000_000 else { return nil }

        let stepX = max(1, width / 48)
        let stepY = max(1, height / 48)
        var alphaWeightedLuminance = 0.0
        var alphaWeight = 0.0
        var translucentSamples = 0
        var visibleSamples = 0
        var y = 0
        while y < height {
            var x = 0
            while x < width {
                if let color = bitmap.colorAt(x: x, y: y) {
                    let alpha = Double(color.alphaComponent)
                    if alpha > 0.03 {
                        visibleSamples += 1
                        if alpha < 0.98 {
                            translucentSamples += 1
                        }
                        let luminance =
                            Double(color.redComponent) * 0.299
                            + Double(color.greenComponent) * 0.587
                            + Double(color.blueComponent) * 0.114
                        alphaWeightedLuminance += luminance * alpha
                        alphaWeight += alpha
                    }
                }
                x += stepX
            }
            y += stepY
        }

        guard visibleSamples > 0, alphaWeight > 0 else { return nil }
        let averageLuminance = alphaWeightedLuminance / alphaWeight
        let hasUsefulTransparency = Double(translucentSamples) / Double(visibleSamples) > 0.05
        guard hasUsefulTransparency && averageLuminance < 0.35 else { return nil }

        guard
            let output = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: width,
                pixelsHigh: height,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0)
        else {
            return nil
        }

        for outputY in 0..<height {
            for outputX in 0..<width {
                guard let color = bitmap.colorAt(x: outputX, y: outputY) else { continue }
                output.setColor(
                    NSColor(calibratedWhite: 1, alpha: color.alphaComponent),
                    atX: outputX,
                    y: outputY)
            }
        }

        let outputImage = NSImage(size: CGSize(width: width, height: height))
        outputImage.addRepresentation(output)
        return outputImage
    }

    private func alphaComponentSpriteFrames(
        from image: NSImage,
        style: SceneParticleStyle,
        additiveBlending: Bool
    ) -> [NSImage] {
        guard
            let tiff = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff)
        else {
            return []
        }

        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        guard width > 0, height > 0, width * height <= 8_000_000 else { return [] }

        let hasAlpha = bitmap.hasAlpha
        var opaqueAlphaSamples = 0
        var totalAlphaSamples = 0
        let alphaSampleStepX = max(1, width / 48)
        let alphaSampleStepY = max(1, height / 48)
        var sampleY = 0
        while sampleY < height {
            var sampleX = 0
            while sampleX < width {
                if let color = bitmap.colorAt(x: sampleX, y: sampleY) {
                    totalAlphaSamples += 1
                    if color.alphaComponent > 0.96 {
                        opaqueAlphaSamples += 1
                    }
                }
                sampleX += alphaSampleStepX
            }
            sampleY += alphaSampleStepY
        }
        let alphaLooksOpaque =
            !hasAlpha
            || (totalAlphaSamples > 0
                && Double(opaqueAlphaSamples) / Double(totalAlphaSamples) > 0.92)
        var active = [Bool](repeating: false, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                let alpha = Double(color.alphaComponent)
                let luminance =
                    Double(color.redComponent) * 0.299
                    + Double(color.greenComponent) * 0.587
                    + Double(color.blueComponent) * 0.114
                active[y * width + x] = alphaLooksOpaque ? luminance > 0.025 : alpha > 0.04
            }
        }

        var visited = [Bool](repeating: false, count: active.count)
        var components: [(rect: CGRect, area: Int)] = []
        var queue = [Int]()

        for index in active.indices where active[index] && !visited[index] {
            visited[index] = true
            queue.removeAll(keepingCapacity: true)
            queue.append(index)
            var cursor = 0
            var area = 0
            var minX = width
            var maxX = 0
            var minY = height
            var maxY = 0

            while cursor < queue.count {
                let current = queue[cursor]
                cursor += 1
                let x = current % width
                let y = current / width
                area += 1
                minX = min(minX, x)
                maxX = max(maxX, x)
                minY = min(minY, y)
                maxY = max(maxY, y)

                let neighbors = [
                    x > 0 ? current - 1 : nil,
                    x + 1 < width ? current + 1 : nil,
                    y > 0 ? current - width : nil,
                    y + 1 < height ? current + width : nil,
                ]
                for neighbor in neighbors {
                    guard let neighbor, active[neighbor], !visited[neighbor] else { continue }
                    visited[neighbor] = true
                    queue.append(neighbor)
                }
            }

            let rectWidth = maxX - minX + 1
            let rectHeight = maxY - minY + 1
            guard area >= 48, rectWidth >= 6, rectHeight >= 6 else { continue }
            let padding = 3
            let cropMinX = max(0, minX - padding)
            let cropMinY = max(0, minY - padding)
            let cropMaxX = min(width - 1, maxX + padding)
            let cropMaxY = min(height - 1, maxY + padding)
            components.append(
                (
                    rect: CGRect(
                        x: CGFloat(cropMinX),
                        y: CGFloat(cropMinY),
                        width: CGFloat(cropMaxX - cropMinX + 1),
                        height: CGFloat(cropMaxY - cropMinY + 1)),
                    area: area
                ))
        }

        guard components.count > 1 else { return [] }
        let largestArea = components.map(\.area).max() ?? 0
        let largestRectArea = components.map { $0.rect.width * $0.rect.height }.max() ?? 0
        let minimumFrameSide = CGFloat(max(10, min(width, height) / 90))
        let filtered =
            components
            .filter { component in
                let rectArea = component.rect.width * component.rect.height
                return component.area >= max(80, largestArea / 140)
                    && rectArea >= max(120, largestRectArea / 180)
                    && max(component.rect.width, component.rect.height) >= minimumFrameSide
            }
            .sorted { lhs, rhs in
                if abs(lhs.rect.minY - rhs.rect.minY) > 8 {
                    return lhs.rect.minY < rhs.rect.minY
                }
                return lhs.rect.minX < rhs.rect.minX
            }
            .prefix(64)

        var proposedRect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(forProposedRect: &proposedRect, context: nil, hints: nil)
        else {
            return []
        }

        return filtered.compactMap { component in
            let rect = component.rect.integral
            guard let cropped = cgImage.cropping(to: rect) else { return nil }
            if alphaLooksOpaque {
                return preparedParticleFrame(
                    from: cropped,
                    style: style,
                    additiveBlending: additiveBlending)
            }
            if let trimmed = cgImageTrimTransparentEdges(cropped) {
                return NSImage(
                    cgImage: trimmed,
                    size: CGSize(width: CGFloat(trimmed.width), height: CGFloat(trimmed.height)))
            }
            return NSImage(
                cgImage: cropped,
                size: CGSize(width: CGFloat(cropped.width), height: CGFloat(cropped.height)))
        }
    }

    private func luminanceAlphaCrop(from bitmap: NSBitmapImageRep, rect: CGRect) -> NSImage? {
        let cropX = max(0, Int(rect.minX))
        let cropY = max(0, Int(rect.minY))
        let cropWidth = min(bitmap.pixelsWide - cropX, max(1, Int(rect.width)))
        let cropHeight = min(bitmap.pixelsHigh - cropY, max(1, Int(rect.height)))
        guard cropWidth > 0, cropHeight > 0,
            let output = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: cropWidth,
                pixelsHigh: cropHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0)
        else {
            return nil
        }

        for y in 0..<cropHeight {
            for x in 0..<cropWidth {
                guard let color = bitmap.colorAt(x: cropX + x, y: cropY + y) else { continue }
                let luminance =
                    Double(color.redComponent) * 0.299
                    + Double(color.greenComponent) * 0.587
                    + Double(color.blueComponent) * 0.114
                let alpha = clamp((luminance - 0.015) / 0.12, 0, 1)
                output.setColor(
                    NSColor(
                        calibratedRed: color.redComponent,
                        green: color.greenComponent,
                        blue: color.blueComponent,
                        alpha: CGFloat(alpha)),
                    atX: x,
                    y: y)
            }
        }

        let image = NSImage(size: CGSize(width: cropWidth, height: cropHeight))
        image.addRepresentation(output)
        return image
    }

    private func backgroundAwareLuminanceAlphaImage(
        from image: NSImage,
        whiteRGB: Bool
    ) -> NSImage? {
        guard
            let tiff = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff)
        else {
            return nil
        }

        return backgroundAwareLuminanceAlphaImage(
            from: bitmap,
            rect: CGRect(x: 0, y: 0, width: bitmap.pixelsWide, height: bitmap.pixelsHigh),
            whiteRGB: whiteRGB)
    }

    private func backgroundAwareLuminanceAlphaImage(
        from bitmap: NSBitmapImageRep,
        rect: CGRect,
        whiteRGB: Bool
    ) -> NSImage? {
        let cropX = max(0, Int(rect.minX))
        let cropY = max(0, Int(rect.minY))
        let cropWidth = min(bitmap.pixelsWide - cropX, max(1, Int(rect.width)))
        let cropHeight = min(bitmap.pixelsHigh - cropY, max(1, Int(rect.height)))
        guard cropWidth > 0, cropHeight > 0,
            let output = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: cropWidth,
                pixelsHigh: cropHeight,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0)
        else {
            return nil
        }

        let background = edgeLuminanceEstimate(bitmap)
        let divisor = max(0.08, 1.0 - background)
        for y in 0..<cropHeight {
            for x in 0..<cropWidth {
                guard let color = bitmap.colorAt(x: cropX + x, y: cropY + y) else { continue }
                let luminance =
                    Double(color.redComponent) * 0.299
                    + Double(color.greenComponent) * 0.587
                    + Double(color.blueComponent) * 0.114
                let alpha = clamp((luminance - background - 0.015) / divisor, 0, 1)
                let outputColor: NSColor
                if whiteRGB {
                    outputColor = NSColor(calibratedWhite: 1, alpha: CGFloat(alpha))
                } else {
                    outputColor = NSColor(
                        calibratedRed: color.redComponent,
                        green: color.greenComponent,
                        blue: color.blueComponent,
                        alpha: CGFloat(alpha))
                }
                output.setColor(outputColor, atX: x, y: y)
            }
        }

        let outputImage = NSImage(size: CGSize(width: cropWidth, height: cropHeight))
        outputImage.addRepresentation(output)
        return outputImage
    }

    private func edgeLuminanceEstimate(_ bitmap: NSBitmapImageRep) -> Double {
        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        guard width > 0, height > 0 else { return 0 }
        let stepX = max(1, width / 24)
        let stepY = max(1, height / 24)
        var samples: [Double] = []
        var x = 0
        while x < width {
            for y in [0, height - 1] {
                if let color = bitmap.colorAt(x: x, y: y) {
                    samples.append(
                        Double(color.redComponent) * 0.299
                            + Double(color.greenComponent) * 0.587
                            + Double(color.blueComponent) * 0.114)
                }
            }
            x += stepX
        }
        var y = 0
        while y < height {
            for x in [0, width - 1] {
                if let color = bitmap.colorAt(x: x, y: y) {
                    samples.append(
                        Double(color.redComponent) * 0.299
                            + Double(color.greenComponent) * 0.587
                            + Double(color.blueComponent) * 0.114)
                }
            }
            y += stepY
        }
        guard !samples.isEmpty else { return 0 }
        samples.sort()
        return samples[samples.count / 2]
    }

    private func isLikelyPlaceholderParticleSprite(_ image: NSImage) -> Bool {
        let size = image.size
        guard size.width > 0, size.height > 0 else { return true }
        // Actual placeholder sprites are typically 2x2 solid colors. We only perform
        // expensive bitmap checks for small textures (<= 16x16).
        guard size.width <= 16, size.height <= 16 else { return false }

        guard
            let tiff = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff)
        else {
            return false
        }

        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        guard width > 0, height > 0 else { return false }

        let sampleX = max(1, min(24, width))
        let sampleY = max(1, min(24, height))
        let stepX = max(1, width / sampleX)
        let stepY = max(1, height / sampleY)

        var alphaOpaqueCount = 0
        var sampleCount = 0
        var luminanceSum = 0.0
        var luminanceSquaredSum = 0.0

        var y = 0
        while y < height {
            var x = 0
            while x < width {
                guard let color = bitmap.colorAt(x: x, y: y) else {
                    x += stepX
                    continue
                }
                let alpha = Double(color.alphaComponent)
                if alpha > 0.96 {
                    alphaOpaqueCount += 1
                }
                let lum =
                    (Double(color.redComponent) * 0.299 + Double(color.greenComponent) * 0.587
                        + Double(color.blueComponent) * 0.114)
                luminanceSum += lum
                luminanceSquaredSum += lum * lum
                sampleCount += 1
                x += stepX
            }
            y += stepY
        }

        guard sampleCount > 0 else { return false }
        let opaqueRatio = Double(alphaOpaqueCount) / Double(sampleCount)
        let mean = luminanceSum / Double(sampleCount)
        let variance = max(0, luminanceSquaredSum / Double(sampleCount) - mean * mean)
        let stddev = sqrt(variance)

        return opaqueRatio > 0.97 && stddev < 0.02
    }

    private func resolvedTransform(
        for object: WallpaperEngineSceneObject,
        fallbackCanvasSize: CGSize,
        objectsByID: [Int: WallpaperEngineSceneObject],
        visited: Set<Int> = []
    ) -> SceneObjectTransform {
        let isChild = object.parent.flatMap { objectsByID[$0] } != nil
        let fallbackOrigin: [Double] = isChild
            ? [0, 0, 0]
            : [Double(fallbackCanvasSize.width / 2), Double(fallbackCanvasSize.height / 2), 0]
        let originVector = parseVector(object.origin, fallback: fallbackOrigin)
        let scaleVector = parseVector(object.scale, fallback: [1, 1, 1])
        let angleVector = parseVector(object.angles, fallback: [0, 0, 0])

        var origin = CGPoint(
            x: originVector.value(at: 0, fallback: fallbackOrigin[0]),
            y: originVector.value(at: 1, fallback: fallbackOrigin[1]))
        var depth = originVector.value(at: 2, fallback: 0)
        var scale = CGSize(
            width: scaleVector.value(at: 0, fallback: 1),
            height: scaleVector.value(at: 1, fallback: 1))
        var rotation = sceneRotationRadians(angleVector.value(at: 2, fallback: 0))

        if let parentID = object.parent,
            !visited.contains(parentID),
            let parent = objectsByID[parentID]
        {
            let parentTransform = resolvedTransform(
                for: parent,
                fallbackCanvasSize: fallbackCanvasSize,
                objectsByID: objectsByID,
                visited: visited.union([parentID]))
            let rotatedOrigin = rotateScenePoint(
                CGPoint(x: origin.x * parentTransform.scale.width,
                    y: origin.y * parentTransform.scale.height),
                radians: parentTransform.rotation)
            origin = CGPoint(
                x: parentTransform.origin.x + rotatedOrigin.x,
                y: parentTransform.origin.y + rotatedOrigin.y)
            depth += parentTransform.depth
            scale = CGSize(
                width: scale.width * parentTransform.scale.width,
                height: scale.height * parentTransform.scale.height)
            rotation += parentTransform.rotation
        }

        return SceneObjectTransform(
            origin: origin,
            displayOrigin: CGPoint(x: origin.x, y: fallbackCanvasSize.height - origin.y),
            scale: scale,
            rotation: rotation,
            depth: depth)
    }

    private func textFont(path: String?, store: SceneAssetStore, diagnostics: ScenePlayerDiagnostics) -> SceneTextFont {
        guard let path, !path.isEmpty else { return .fallback }
        if let system = SceneTextFont.system(path: path) { return system }
        guard let data = try? store.data(for: path), let provider = CGDataProvider(data: data as CFData),
            let font = CGFont(provider) else {
            diagnostics.warning("Text", "Could not load font \(path); using a system font.")
            return .fallback
        }
        return SceneTextFont(identifier: "\(path)#\(data.count)", graphicsFont: font, systemName: nil)
    }

    private func makeLayerContent(texturePath: String, store: SceneAssetStore) async throws
        -> SceneRenderLayer.Content?
    {
        let cacheKey = store.contentCacheKey(for: texturePath)
        if let cached = SceneDecodedAssetCache.shared.content(for: cacheKey) {
            return cached
        }
        let content = try await decodeLayerContent(texturePath: texturePath, store: store)
        SceneDecodedAssetCache.shared.storeContent(content, for: cacheKey)
        return content
    }

    private func decodeLayerContent(texturePath: String, store: SceneAssetStore) async throws
        -> SceneRenderLayer.Content?
    {
        let data = try store.data(for: texturePath)
        let lower = texturePath.lowercased()

        if lower.hasSuffix(".tex") {
            if let videoData = Self.extractEmbeddedMP4(from: data) {
                let url = try store.temporaryFileURL(
                    for: texturePath, fileExtension: "mp4", data: videoData)
                return .video(url)
            }
            if let image = try await Self.decodeTexOffMain(data) {
                return .image(image)
            }
            return nil
        }

        if WallpaperProjectLoader.videoExtensions.contains(
            (texturePath as NSString).pathExtension.lowercased())
        {
            let url = try store.temporaryFileURL(
                for: texturePath,
                fileExtension: (texturePath as NSString).pathExtension,
                data: data)
            return .video(url)
        }

        if let image = NSImage(data: data) {
            return .image(image)
        }

        if let videoData = Self.extractEmbeddedMP4(from: data) {
            let url = try store.temporaryFileURL(
                for: texturePath,
                fileExtension: "mp4",
                data: videoData)
            return .video(url)
        }

        if let image = try await Self.decodeTexOffMain(data) {
            return .image(image)
        }

        // Utility-layer synthetic textures must always stay renderable even when the
        // discovered project source file is an unsupported codec/container.
        if lower == "__builtin_projectlayer__" || lower == "__builtin_projectlayer_mask__" {
            return .image(transparentImage(size: CGSize(width: 2, height: 2)))
        }

        return nil
    }

    private static func decodeTexOffMain(_ data: Data) async throws -> NSImage? {
        try await Task.detached(priority: .userInitiated) {
            try TexDecoder.decode(data)
        }.value
    }

    private static func decodeTexShaderResourceOffMain(_ data: Data) async throws -> NSImage? {
        try await Task.detached(priority: .userInitiated) {
            try TexDecoder.decode(
                data,
                options: TexDecoder.Options(
                    premultiplyAlpha: false,
                    channelMode: .shaderResource))
        }.value
    }

    private func prepareAudio(
        from objects: [WallpaperEngineSceneObject],
        store: SceneAssetStore,
        diagnostics: ScenePlayerDiagnostics
    ) {
        stopAudio()

        audioStore = store
        var preparedPaths: Set<String> = []
        var candidates: [AudioCandidate] = []
        for (index, object) in objects.enumerated() {
            guard let sounds = object.sound else { continue }
            for soundPath in sounds.prefix(1) {
                guard let resolvedPath = store.resolveSoundPath(soundPath) else {
                    diagnostics.warning(
                        "Audio",
                        "Could not resolve sound \(soundPath) for \(object.debugName(index: index))"
                    )
                    continue
                }
                let normalizedResolvedPath = resolvedPath.lowercased()
                guard preparedPaths.insert(normalizedResolvedPath).inserted else {
                    diagnostics.info("Audio", "Skipping duplicate \(resolvedPath)")
                    continue
                }
                candidates.append(
                    AudioCandidate(
                        path: resolvedPath,
                        loop: object.playbackmode == "loop",
                        defaultVolume: max(0, object.volume ?? 1),
                        objectDebugName: object.debugName(index: index)))
            }
        }

        audioCandidates = candidates
        audioTracks = candidates.map {
            SceneAudioTrackDescriptor(
                id: $0.id,
                path: $0.path,
                loop: $0.loop,
                defaultVolume: $0.defaultVolume)
        }

        rebuildAudioPlayers(diagnostics: diagnostics)
    }

    private func rebuildAudioPlayers(diagnostics: ScenePlayerDiagnostics?) {
        guard let store = audioStore else { return }
        stopAudio()
        guard audioSettings.playbackMode != .off else {
            diagnostics?.info("Audio", "Playback mode is Off")
            return
        }

        let enabledCandidates = audioCandidates.filter { candidate in
            let track = audioSettings.trackSettings[candidate.id] ?? SceneAudioTrackSettings()
            return track.enabled
        }

        let prioritized = enabledCandidates.sorted {
            let left = $0.defaultVolume
            let right = $1.defaultVolume
            if abs(left - right) > 0.0001 {
                return left > right
            }
            if $0.loop != $1.loop {
                return $0.loop && !$1.loop
            }
            return $0.path < $1.path
        }

        let maxTracks: Int
        switch audioSettings.playbackMode {
        case .off:
            maxTracks = 0
        case .single:
            maxTracks = 1
        case .multi:
            maxTracks = audioSettings.resolvedMaxTracks
        }

        for candidate in prioritized.prefix(maxTracks) {
            let trackSettings =
                audioSettings.trackSettings[candidate.id] ?? SceneAudioTrackSettings()
            let combinedVolume = max(0, min(1, candidate.defaultVolume * trackSettings.volume))
            do {
                let data = try store.data(for: candidate.path)
                let url = try store.temporaryFileURL(
                    for: candidate.path,
                    fileExtension: (candidate.path as NSString).pathExtension,
                    data: data)
                let player = try AVAudioPlayer(contentsOf: url)
                player.isMeteringEnabled = true
                player.numberOfLoops = candidate.loop ? -1 : 0
                player.volume = Float(combinedVolume)
                player.prepareToPlay()
                audioPlayers.append(player)
                diagnostics?.info("Audio", "Prepared \(candidate.path)")
            } catch {
                diagnostics?.warning(
                    "Audio",
                    "Could not prepare \(candidate.path) for \(candidate.objectDebugName): \(error.localizedDescription)"
                )
            }
        }

        if muted {
            audioPlayers.forEach { $0.pause() }
        } else {
            audioPlayers.forEach { $0.play() }
        }
        startAudioMeteringIfNeeded()

        if prioritized.count > maxTracks && maxTracks > 0 {
            diagnostics?.info(
                "Audio",
                "Prepared \(audioPlayers.count) track(s) (cap: \(maxTracks)); skipping additional scene sounds"
            )
        }
    }

    private static func extractEmbeddedMP4(from bytes: Data) -> Data? {
        guard bytes.count >= 8 else { return nil }
        let searchLimit = min(200, max(0, bytes.count - 4))
        for offset in 0..<searchLimit where bytes[offset] == 0x66 {
            if bytes[offset + 1] == 0x74 && bytes[offset + 2] == 0x79
                && bytes[offset + 3] == 0x70
            {
                let start = max(0, offset - 4)
                return bytes.subdata(in: start..<bytes.count)
            }
        }
        return nil
    }
}

private struct ScenePlayerStageError: LocalizedError {
    let stage: String
    let underlying: Error

    var errorDescription: String? {
        "Scene player failed during \(stage): \(underlying.localizedDescription)"
    }
}

private final class SceneAssetStore {
    private static let builtinTransparentPNGBase64 =
        "iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAYAAABytg0kAAABDWlDQ1BJQ0MgUHJvZmlsZQAAKJFjYGCSSCwoyGESYGDIzSspCnJ3UoiIjFJgf8XAyiDKwM0gxKCYmFxc4BgQ4MMABDAaFXy7xsAIoi/rgszClMcLuFJSi5OB9B8gTkkuKCphYGBMALKVy0sKQOwWIFskKRvMngFiFwEdCGSvAbHTIewDYDUQ9hWwmpAgZyD7BZDNlwRh/wCx08FsJg4QG2ov2A2OQHenKgB9T6LjCYGS1IoSEO2cX1BZlJmeUaIAsckzL1lPR8HIwMiMgQEU3hDVnwPB4cgodgYhhgAIscq9wJgIYmBg2YkQCwP6b40+A4MsM0JMTYmBQaiegWFjQXJpURnUGEbGswwMhPgAXi5LkaEeu2EAAABsZVhJZk1NACoAAAAIAAQBGgAFAAAAAQAAAD4BGwAFAAAAAQAAAEYBKAADAAAAAQACAACHaQAEAAAAAQAAAE4AAAAAAAAAkAAAAAEAAACQAAAAAQACoAIABAAAAAEAAAACoAMABAAAAAEAAAACAAAAAIcyVawAAAAJcEhZcwAAFiUAABYlAUlSJPAAAAALSURBVAgdY2BABwAAEgABgBTKzAAAAABJRU5ErkJggg=="
    private static let builtinTransparentPNGData = Data(base64Encoded: builtinTransparentPNGBase64)
    private static let builtinProjectLayerModel = """
        {
            \"autosize\": true,
            \"material\": \"materials/util/projectlayer.json\"
        }
        """
    private static let builtinFullscreenLayerModel = """
        {
            \"autosize\": true,
            \"material\": \"materials/util/fullscreenlayer.json\"
        }
        """
    private static let builtinSolidLayerModel = """
        {
            \"autosize\": true,
            \"material\": \"materials/util/solidlayer.json\"
        }
        """
    private static let builtinComposeLayerModel = """
        {
            \"autosize\": true,
            \"material\": \"materials/util/composelayer.json\"
        }
        """
    private static let builtinProjectLayerMaterial = """
        {
            \"passes\": [
                {
                    \"blending\": \"translucent\",
                    \"combos\": {},
                    \"cullmode\": \"nocull\",
                    \"depthtest\": \"disabled\",
                    \"depthwrite\": \"disabled\",
                    \"shader\": \"genericimage4\",
                    \"textures\": [\"__builtin_projectlayer__\", \"__builtin_projectlayer_mask__\"]
                }
            ]
        }
        """
    private static let builtinGenericImageVertexShader = """
        attribute vec3 a_Position;
        attribute vec2 a_TexCoord;
        varying vec2 v_TexCoord;
        uniform mat4 g_ModelViewProjectionMatrix;

        void main() {
            v_TexCoord = a_TexCoord;
            gl_Position = g_ModelViewProjectionMatrix * vec4(a_Position, 1.0);
        }
        """
    private static let builtinGenericImageFragmentShader = """
        varying vec2 v_TexCoord;
        uniform sampler2D g_Texture0;

        void main() {
            gl_FragColor = texture2D(g_Texture0, v_TexCoord);
        }
        """
    private static let builtinFullscreenLayerMaterial = """
        {
            \"passes\": [
                {
                    \"blending\": \"translucent\",
                    \"combos\": {},
                    \"cullmode\": \"nocull\",
                    \"depthtest\": \"disabled\",
                    \"depthwrite\": \"disabled\",
                    \"shader\": \"genericimage4\",
                    \"textures\": [\"__builtin_transparent__\"]
                }
            ]
        }
        """
    private static let builtinSolidLayerMaterial = """
        {
            \"passes\": [
                {
                    \"blending\": \"normal\",
                    \"combos\": {},
                    \"cullmode\": \"nocull\",
                    \"depthtest\": \"disabled\",
                    \"depthwrite\": \"disabled\",
                    \"shader\": \"genericimage4\",
                    \"textures\": [\"__builtin_transparent__\"]
                }
            ]
        }
        """
    private static let builtinComposeLayerMaterial = """
        {
            \"passes\": [
                {
                    \"blending\": \"translucent\",
                    \"combos\": {},
                    \"cullmode\": \"nocull\",
                    \"depthtest\": \"disabled\",
                    \"depthwrite\": \"disabled\",
                    \"shader\": \"genericimage4\",
                    \"textures\": [\"__builtin_transparent__\"]
                }
            ]
        }
        """

    private let rootURL: URL
    private let assetRootURLs: [URL]
    private let packageData: Data?
    private let packageReader: PackageReader?
    private let entriesByPath: [String: PackageEntry]
    private let lowercasedEntryPaths: [String: String]
    private let cacheKey: String

    init(project: WallpaperProject, cacheKey: String? = nil) throws {
        self.cacheKey = cacheKey ?? Self.sourceSignature(for: project)
        rootURL = project.rootURL
        assetRootURLs = Self.discoverAssetRootURLs(startingAt: rootURL)
        if let packageURL = project.packageURL {
            let data = try Data(contentsOf: packageURL, options: .mappedIfSafe)
            let reader = PackageReader(data: data)
            let entries = try reader.readEntries()
            packageData = data
            packageReader = reader
            var entriesByPath: [String: PackageEntry] = [:]
            var lowercasedEntryPaths: [String: String] = [:]
            for entry in entries {
                entriesByPath[entry.name] = entry
                lowercasedEntryPaths[entry.name.lowercased()] = entry.name
            }
            self.entriesByPath = entriesByPath
            self.lowercasedEntryPaths = lowercasedEntryPaths
        } else {
            packageData = nil
            packageReader = nil
            entriesByPath = [:]
            lowercasedEntryPaths = [:]
        }
    }

    fileprivate static func sourceSignature(for project: WallpaperProject) -> String {
        var parts = [
            project.rootURL.path,
            project.packageURL?.path ?? "",
            project.projectFile ?? "",
            project.kind.rawValue,
        ]
        if let preset = project.presetJSONURL { parts.append(resourceSignature(for: preset)) }

        if let packageURL = project.packageURL {
            parts.append(resourceSignature(for: packageURL))
            parts.append(resourceSignature(for: project.projectJSONURL))
        } else {
            parts.append(directorySignature(for: project.rootURL))
        }

        if let defaultAssetRoot = DefaultWallpaperAssetSettings.selectedRoot {
            parts.append("defaultAssets=\(directorySignature(for: defaultAssetRoot))")
        } else {
            let discoveredRoots = discoverAssetRootURLs(startingAt: project.rootURL)
            if discoveredRoots.isEmpty {
                parts.append("defaultAssets=auto:none")
            } else {
                parts.append(
                    "defaultAssets=auto:\(discoveredRoots.map { directorySignature(for: $0) }.joined(separator: ","))"
                )
            }
        }

        return parts.joined(separator: "|")
    }

    fileprivate func contentCacheKey(for path: String) -> SceneAssetContentCacheKey {
        SceneAssetContentCacheKey(
            storeKey: cacheKey,
            normalizedPath: normalize(path).lowercased())
    }

    var assetRootDescriptions: [String] {
        assetRootURLs.map(\.path)
    }

    private static func resourceSignature(for url: URL?) -> String {
        guard let url else { return "missing" }
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.uint64Value ?? 0
        let modified =
            (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(url.path):\(size):\(Int(modified * 1000))"
    }

    private static func directorySignature(for rootURL: URL) -> String {
        let fileManager = FileManager.default
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .contentModificationDateKey,
            .fileSizeKey,
        ]
        guard
            let enumerator = fileManager.enumerator(
                at: rootURL,
                includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles])
        else {
            return resourceSignature(for: rootURL)
        }

        var fileCount = 0
        var totalSize: UInt64 = 0
        var latestModification = 0.0

        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: keys),
                values.isRegularFile == true
            else {
                continue
            }
            fileCount += 1
            totalSize += UInt64(max(0, values.fileSize ?? 0))
            latestModification = max(
                latestModification,
                values.contentModificationDate?.timeIntervalSince1970 ?? 0)
        }

        return "\(rootURL.path):\(fileCount):\(totalSize):\(Int(latestModification * 1000))"
    }

    func decode<T: Decodable>(_ type: T.Type, from path: String) throws -> T {
        let data = try data(for: path)
        return try JSONDecoder.decodeLenient(T.self, from: data)
    }

    func shaderMetadata(shaderName: String, materialPath: String) -> SceneShaderMetadata? {
        shaderSourceBundle(shaderName: shaderName, materialPath: materialPath)?.metadata
    }

    func shaderSourceBundle(shaderName: String, materialPath: String) -> SceneShaderSourceBundle? {
        let shaderPaths = resolveShaderSourcePaths(
            shaderName: shaderName,
            materialPath: materialPath)
        let files: [SceneShaderSourceFile] = shaderPaths.compactMap { shaderPath in
            let extensionName = (shaderPath as NSString).pathExtension.lowercased()
            guard ["frag", "vert", "vsh", "vs", "glsl", "hlsl", "fx"].contains(extensionName) else {
                // A malformed package or an over-broad path resolver must never feed JSON,
                // material files, or effect descriptors into glslang as shader source.
                return nil
            }
            guard let data = storedData(forNormalizedPath: shaderPath),
                let source = String(data: data, encoding: .utf8)
            else {
                return nil
            }
            let firstToken = source.trimmingCharacters(in: .whitespacesAndNewlines).first
            guard firstToken != "{" && firstToken != "[" else {
                return nil
            }
            return SceneShaderSourceFile(
                stage: shaderStage(for: shaderPath),
                path: shaderPath,
                source: source)
        }
        guard !files.isEmpty else {
            return nil
        }
        var visitedIncludes: Set<String> = []
        func metadataSources(source: String, path: String, depth: Int = 0) -> [SceneShaderMetadata] {
            var results: [SceneShaderMetadata] = []
            if depth < 32 {
                for line in source.components(separatedBy: .newlines) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    guard trimmed.hasPrefix("#include"),
                        let start = trimmed.firstIndex(of: "\""),
                        let end = trimmed[trimmed.index(after: start)...].firstIndex(of: "\"") else { continue }
                    let name = String(trimmed[trimmed.index(after: start)..<end])
                    guard visitedIncludes.insert(name.lowercased()).inserted,
                        let included = shaderIncludeSource(named: name, relativeTo: path) else { continue }
                    results.append(contentsOf: metadataSources(source: included,
                        path: "shaders/\(name)", depth: depth + 1))
                }
            }
            results.append(SceneShaderMetadata.parse(source: source))
            return results
        }
        let metadata = SceneShaderMetadata.merged(files.flatMap {
            metadataSources(source: $0.source, path: $0.path)
        })
        return SceneShaderSourceBundle(
            shaderName: shaderName,
            materialPath: materialPath,
            files: files,
            metadata: metadata)
    }

    func shaderIncludeSource(named includeName: String, relativeTo shaderPath: String) -> String? {
        let normalizedInclude = normalize(includeName)
        let shaderDirectory = normalize((shaderPath as NSString).deletingLastPathComponent)
        let includeBase = (normalizedInclude as NSString).deletingPathExtension
        let includeExtension = (normalizedInclude as NSString).pathExtension.lowercased()

        var candidates: [String] = [normalizedInclude, "shaders/\(normalizedInclude)"]
        if includeExtension.isEmpty {
            candidates.append(contentsOf: [
                "\(normalizedInclude).h",
                "\(normalizedInclude).glsl",
                "\(normalizedInclude).inc",
                "\(normalizedInclude).frag",
                "\(normalizedInclude).vert",
            ])
        }

        if !shaderDirectory.isEmpty {
            candidates.append(contentsOf: [
                "\(shaderDirectory)/\(normalizedInclude)",
                "\(shaderDirectory)/\(includeBase).h",
                "\(shaderDirectory)/\(includeBase).glsl",
                "\(shaderDirectory)/\(includeBase).inc",
                "\(shaderDirectory)/\(includeBase).frag",
                "\(shaderDirectory)/\(includeBase).vert",
            ])
            if shaderDirectory.hasPrefix("shaders/") {
                let relativeDirectory = String(shaderDirectory.dropFirst("shaders/".count))
                candidates.append(contentsOf: [
                    "shaders/\(relativeDirectory)/\(normalizedInclude)",
                    "shaders/\(relativeDirectory)/\(includeBase).h",
                    "shaders/\(relativeDirectory)/\(includeBase).glsl",
                    "shaders/\(relativeDirectory)/\(includeBase).inc",
                    "shaders/\(relativeDirectory)/\(includeBase).frag",
                    "shaders/\(relativeDirectory)/\(includeBase).vert",
                ])
            }
        }

        for candidate in candidates {
            let cleanPath = normalize(candidate)
            guard let actualPath = storedExistingPath(forNormalizedPath: cleanPath),
                let data = storedData(forNormalizedPath: actualPath),
                let source = String(data: data, encoding: .utf8)
            else {
                continue
            }
            return source
        }

        return SceneBuiltinShaderHeaders.source(named: includeName)
    }

    private func shaderStage(for path: String) -> SceneShaderStage {
        let lowerPath = path.lowercased()
        switch (path as NSString).pathExtension.lowercased() {
        case "vert", "vs", "vsh":
            return .vertex
        case "hlsl", "fx":
            if lowerPath.contains("vertex") || lowerPath.contains("_vs")
                || lowerPath.contains(".vs.") || lowerPath.hasSuffix(".vs.hlsl")
            {
                return .vertex
            }
            return .fragment
        default:
            return .fragment
        }
    }

    func data(for path: String) throws -> Data {
        let cleanPath = normalize(path)
        if let storedData = storedData(forNormalizedPath: cleanPath) {
            return storedData
        }
        if let builtinData = builtinAssetData(forNormalizedPath: cleanPath) {
            return builtinData
        }
        throw WallpaperProjectError.missingPlayableFile(URL(fileURLWithPath: cleanPath))
    }

    func resolveTexturePath(textureName: String, materialPath: String) -> String? {
        let texture = normalize(textureName)
        if Self.isBuiltinTexturePath(texture) {
            return texture
        }
        let materialDirectory = normalize((materialPath as NSString).deletingLastPathComponent)
        let rasterExtensions = [
            "tex", "png", "jpg", "jpeg", "webp", "bmp", "gif", "tif", "tiff", "heic",
        ]
        let explicitExtension = (texture as NSString).pathExtension.lowercased()
        let hasSupportedRasterExtension = rasterExtensions.contains(explicitExtension)
        var candidates: [String] = []

        if !hasSupportedRasterExtension {
            if !materialDirectory.isEmpty {
                for fileExtension in rasterExtensions {
                    candidates.append("\(materialDirectory)/\(texture).\(fileExtension)")
                }
            }
            for fileExtension in rasterExtensions {
                candidates.append("materials/\(texture).\(fileExtension)")
            }
            for fileExtension in rasterExtensions {
                candidates.append("\(texture).\(fileExtension)")
            }
        } else {
            candidates.append(texture)
            if !texture.hasPrefix("materials/") {
                candidates.append("materials/\(texture)")
            }
        }

        return firstExistingPath(in: candidates)
    }

    func resolveParticlePath(_ particleName: String, relativeTo parentParticlePath: String? = nil)
        -> String?
    {
        let particle = normalize(particleName)
        var candidates: [String] = []

        if let parentParticlePath {
            let parentDirectory = normalize(
                (parentParticlePath as NSString).deletingLastPathComponent)
            if !parentDirectory.isEmpty {
                candidates.append("\(parentDirectory)/\((particle as NSString).lastPathComponent)")
            }
            if let range = parentParticlePath.range(of: "particles/", options: [.caseInsensitive]) {
                let presetRoot = String(parentParticlePath[..<range.lowerBound])
                candidates.append("\(presetRoot)\(particle)")
            }
        }

        candidates.append(particle)

        if particle.hasPrefix("particles/presets/") {
            let presetName = ((particle as NSString).deletingPathExtension as NSString)
                .lastPathComponent
            candidates.append("presets/\(presetName)/\(particle)")
        }

        if (particle as NSString).pathExtension.isEmpty {
            candidates.append("\(particle).json")
        }

        return firstExistingPath(in: candidates)
    }

    func resolveParticleMaterialPath(_ materialName: String, particlePath: String) -> String? {
        let material = normalize(materialName)
        var candidates: [String] = []

        if let range = particlePath.range(of: "particles/", options: [.caseInsensitive]) {
            let presetRoot = String(particlePath[..<range.lowerBound])
            candidates.append("\(presetRoot)\(material)")
        }
        candidates.append(material)

        if material.hasPrefix("materials/presets/") {
            let presetName = ((material as NSString).deletingPathExtension as NSString)
                .lastPathComponent
            candidates.append("presets/\(presetName)/\(material)")
        }

        return firstExistingPath(in: candidates)
    }

    func resolveSoundPath(_ soundPath: String) -> String? {
        let sound = normalize(soundPath)
        var candidates = [sound]
        if (sound as NSString).pathExtension.isEmpty {
            candidates.append("\(sound).mp3")
            candidates.append("sounds/\(sound).mp3")
            candidates.append("\(sound).ogg")
            candidates.append("sounds/\(sound).ogg")
        } else if !sound.hasPrefix("sounds/") {
            candidates.append("sounds/\(sound)")
        }
        return firstExistingPath(in: candidates)
    }

    func selectTexture(
        in material: MaterialFile,
        materialPath: String,
        mode: SceneTextureSelectionMode
    ) -> (path: String, pass: MaterialPass)? {
        var candidates: [(path: String, pass: MaterialPass, score: Int)] = []

        for pass in material.passes ?? [] {
            for textureName in pass.textures.compactMap({ $0 }) {
                if let texturePath = resolveTexturePath(
                    textureName: textureName,
                    materialPath: materialPath)
                {
                    let score = scoreTextureCandidate(texturePath: texturePath, pass: pass)
                    if mode == .firstResolved {
                        return (texturePath, pass)
                    }
                    candidates.append((texturePath, pass, score))
                }
            }
        }

        guard !candidates.isEmpty else { return nil }
        switch mode {
        case .automatic:
            let preferred = candidates.max { $0.score < $1.score } ?? candidates[0]
            return (preferred.path, preferred.pass)
        case .preferBaseColor:
            let preferred =
                candidates.max {
                    ($0.score + baseColorBonus(for: $0.path))
                        < ($1.score + baseColorBonus(for: $1.path))
                } ?? candidates[0]
            return (preferred.path, preferred.pass)
        case .firstResolved:
            return (candidates[0].path, candidates[0].pass)
        }
    }

    func resolveMaterialPath(for modelPath: String) throws -> String? {
        if modelPath.lowercased().hasSuffix(".mdl") {
            let data = try data(for: modelPath)
            return binaryModelMaterialPath(from: data)
        }
        let model = try decode(ModelFile.self, from: modelPath)
        return model.material
    }

    func temporaryFileURL(for path: String, fileExtension: String, data: Data) throws -> URL {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("WallpaperSiliconPlayer", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        let safeName = normalize(path)
            .replacingOccurrences(of: "/", with: "__")
            .replacingOccurrences(of: ":", with: "_")
        let baseName = (safeName as NSString).deletingPathExtension
        let ext = fileExtension.isEmpty ? "bin" : fileExtension
        let url = tempRoot.appendingPathComponent(baseName).appendingPathExtension(ext)
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: .atomic)
        }
        return url
    }

    private func firstExistingPath(in candidates: [String]) -> String? {
        for candidate in candidates {
            let cleanPath = normalize(candidate)
            if let actualPath = storedExistingPath(forNormalizedPath: cleanPath) {
                return actualPath
            }
            if Self.isBuiltinTexturePath(cleanPath),
                builtinAssetData(forNormalizedPath: cleanPath) != nil
            {
                return cleanPath
            }
        }
        return nil
    }

    func resolveShaderSourcePaths(shaderName: String, materialPath: String) -> [String] {
        let shader = normalize(shaderName)
        let shaderBase = (shader as NSString).deletingPathExtension
        let explicitExtension = (shader as NSString).pathExtension.lowercased()
        let shaderExtensions: [String]
        if explicitExtension == "frag" || explicitExtension == "vert" {
            shaderExtensions = [explicitExtension, explicitExtension == "frag" ? "vert" : "frag"]
        } else {
            shaderExtensions = ["frag", "vert"]
        }
        let materialDirectory = normalize((materialPath as NSString).deletingLastPathComponent)
        let materialRoot = shaderSearchRoot(forMaterialDirectory: materialDirectory)

        var candidates: [String] = []
        for ext in shaderExtensions {
            candidates.append("\(shaderBase).\(ext)")

            if !shaderBase.hasPrefix("shaders/") {
                candidates.append("shaders/\(shaderBase).\(ext)")
            }

            if materialDirectory.hasPrefix("materials/") {
                let relativeDirectory = String(materialDirectory.dropFirst("materials/".count))
                candidates.append("shaders/\(relativeDirectory)/\(shaderBase).\(ext)")
            }

            if let materialRoot {
                candidates.append("\(materialRoot)/shaders/\(shaderBase).\(ext)")
                candidates.append("\(materialRoot)/preview/shaders/\(shaderBase).\(ext)")
                candidates.append("\(materialRoot)/shaders/\((shaderBase as NSString).lastPathComponent).\(ext)")
                candidates.append("\(materialRoot)/preview/shaders/\((shaderBase as NSString).lastPathComponent).\(ext)")
            }

            if materialDirectory.contains("/materials") {
                let root = String(materialDirectory.prefix(upTo: materialDirectory.range(of: "/materials")!.lowerBound))
                candidates.append("\(root)/shaders/\(shaderBase).\(ext)")
                candidates.append("\(root)/shaders/\((shaderBase as NSString).lastPathComponent).\(ext)")
            }
        }

        var uniquePaths: [String] = []
        var seen = Set<String>()
        for candidate in candidates {
            if let actualPath = storedExistingPath(forNormalizedPath: candidate),
                seen.insert(actualPath).inserted
            {
                uniquePaths.append(actualPath)
            }
        }

        return uniquePaths
    }

    private func shaderSearchRoot(forMaterialDirectory materialDirectory: String) -> String? {
        let markers = ["/materials", "/preview/materials"]
        for marker in markers {
            if let range = materialDirectory.range(of: marker) {
                return String(materialDirectory[..<range.lowerBound])
            }
        }
        return nil
    }

    private func storedData(forNormalizedPath cleanPath: String) -> Data? {
        if let packageReader,
            let actualPath = storedExistingPathInPackage(forNormalizedPath: cleanPath),
            let entry = entriesByPath[actualPath]
        {
            return try? packageReader.extractEntry(entry)
        }

        if let fileURL = fileURL(forNormalizedPath: cleanPath) {
            return try? Data(contentsOf: fileURL)
        }

        if let builtinData = builtinAssetData(forNormalizedPath: cleanPath) {
            return builtinData
        }

        return nil
    }

    private func storedExistingPath(forNormalizedPath cleanPath: String) -> String? {
        if let actualPath = storedExistingPathInPackage(forNormalizedPath: cleanPath) {
            return actualPath
        }

        if fileURL(forNormalizedPath: cleanPath) != nil {
            return cleanPath
        }

        if builtinAssetData(forNormalizedPath: cleanPath) != nil {
            return cleanPath
        }

        return nil
    }

    private func fileURL(forNormalizedPath cleanPath: String) -> URL? {
        let fileManager = FileManager.default

        let url = rootURL.appendingPathComponentsSafe(cleanPath)
        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }

        for assetRootURL in assetRootURLs {
            let assetsURL = assetRootURL.appendingPathComponentsSafe(cleanPath)
            if fileManager.fileExists(atPath: assetsURL.path) {
                return assetsURL
            }
        }

        return nil
    }

    private func storedExistingPathInPackage(forNormalizedPath cleanPath: String) -> String? {
        if entriesByPath[cleanPath] != nil {
            return cleanPath
        }
        return lowercasedEntryPaths[cleanPath.lowercased()]
    }

    private func builtinAssetData(forNormalizedPath cleanPath: String) -> Data? {
        // Prefer real extracted assets whenever they exist.
        if fileURL(forNormalizedPath: cleanPath) != nil {
            return nil
        }

        let lowerPath = cleanPath.lowercased()
        let isUtilityDescriptor = (lowerPath.hasPrefix("models/")
            || lowerPath.hasPrefix("materials/"))
            && (lowerPath as NSString).pathExtension == "json"
        if isUtilityDescriptor, let alias = Self.utilityLayerAlias(from: cleanPath) {
            switch alias {
            case "projectlayer":
                if cleanPath.lowercased().contains("model") {
                    return Data(Self.builtinProjectLayerModel.utf8)
                }
                return Data(Self.builtinProjectLayerMaterial.utf8)
            case "fullscreenlayer":
                if cleanPath.lowercased().contains("model") {
                    return Data(Self.builtinFullscreenLayerModel.utf8)
                }
                return Data(Self.builtinFullscreenLayerMaterial.utf8)
            case "solidlayer":
                if cleanPath.lowercased().contains("model") {
                    return Data(Self.builtinSolidLayerModel.utf8)
                }
                return Data(Self.builtinSolidLayerMaterial.utf8)
            case "composelayer":
                if cleanPath.lowercased().contains("model") {
                    return Data(Self.builtinComposeLayerModel.utf8)
                }
                return Data(Self.builtinComposeLayerMaterial.utf8)
            default:
                break
            }
        }

        switch cleanPath.lowercased() {
        case "models/util/projectlayer.json":
            return Data(Self.builtinProjectLayerModel.utf8)
        case "models/util/fullscreenlayer.json":
            return Data(Self.builtinFullscreenLayerModel.utf8)
        case "models/util/solidlayer.json":
            return Data(Self.builtinSolidLayerModel.utf8)
        case "models/util/composelayer.json":
            return Data(Self.builtinComposeLayerModel.utf8)
        case "materials/util/projectlayer.json":
            return Data(Self.builtinProjectLayerMaterial.utf8)
        case "materials/util/fullscreenlayer.json":
            return Data(Self.builtinFullscreenLayerMaterial.utf8)
        case "materials/util/solidlayer.json":
            return Data(Self.builtinSolidLayerMaterial.utf8)
        case "materials/util/composelayer.json":
            return Data(Self.builtinComposeLayerMaterial.utf8)
        case "shaders/generic4.frag", "shaders/genericimage2.frag", "shaders/genericimage4.frag",
            "shaders/genericparticle.frag":
            return Data(Self.builtinGenericImageFragmentShader.utf8)
        case "shaders/generic4.vert", "shaders/genericimage2.vert", "shaders/genericimage4.vert",
            "shaders/genericparticle.vert":
            return Data(Self.builtinGenericImageVertexShader.utf8)
        case "__builtin_transparent__":
            return Self.builtinTransparentPNGData
        case "__builtin_projectlayer__":
            if let actualPath = builtinProjectLayerSourcePath() {
                return storedData(forNormalizedPath: actualPath)
            }
            return Self.builtinTransparentPNGData
        case "__builtin_projectlayer_mask__":
            if let actualPath = builtinProjectLayerMaskPath() {
                return storedData(forNormalizedPath: actualPath)
            }
            return Self.builtinTransparentPNGData
        default:
            return nil
        }
    }

    private static func discoverAssetRootURLs(startingAt rootURL: URL) -> [URL] {
        let fileManager = FileManager.default
        var discovered: [URL] = []
        var seenPaths = Set<String>()
        var currentURL = rootURL.standardizedFileURL

        func appendIfValidAssetRoot(_ candidate: URL) {
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else {
                return
            }

            let shaderHeaderURL =
                candidate
                .appendingPathComponent("shaders", isDirectory: true)
                .appendingPathComponent("common.h")
            let materialsURL = candidate.appendingPathComponent("materials", isDirectory: true)
            guard
                fileManager.fileExists(atPath: shaderHeaderURL.path)
                    || fileManager.fileExists(atPath: materialsURL.path)
            else {
                return
            }

            let canonicalPath = candidate.resolvingSymlinksInPath().standardizedFileURL.path
            guard seenPaths.insert(canonicalPath).inserted else {
                return
            }
            discovered.append(candidate)
        }

        // Project-local extracted assets take precedence over shared runtime
        // assets. Some libraries retain scene.json beside an extracted_pkg tree.
        appendIfValidAssetRoot(rootURL.appendingPathComponent("extracted_pkg", isDirectory: true))

        if let configuredRoot = DefaultWallpaperAssetSettings.selectedRoot {
            appendIfValidAssetRoot(configuredRoot)
        }

        if let bundledRoot = Bundle.main.resourceURL?
            .appendingPathComponent("assets", isDirectory: true)
        {
            appendIfValidAssetRoot(bundledRoot)
        }

        if let bundledRoot = Bundle.main.url(forResource: "assets", withExtension: nil) {
            appendIfValidAssetRoot(bundledRoot)
        }

        func appendNestedAssetRoots(under parent: URL) {
            guard
                let children = try? fileManager.contentsOfDirectory(
                    at: parent,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles])
            else {
                return
            }

            for child in children {
                appendIfValidAssetRoot(child.appendingPathComponent("assets", isDirectory: true))

                // Handle layouts like "<repo>/<folder>/wallpaper_engine/assets".
                if let grandchildren = try? fileManager.contentsOfDirectory(
                    at: child,
                    includingPropertiesForKeys: [.isDirectoryKey],
                    options: [.skipsHiddenFiles])
                {
                    for grandchild in grandchildren {
                        appendIfValidAssetRoot(
                            grandchild.appendingPathComponent("assets", isDirectory: true))
                    }
                }
            }
        }

        while true {
            appendIfValidAssetRoot(currentURL.appendingPathComponent("assets", isDirectory: true))

            appendNestedAssetRoots(under: currentURL)

            let parentURL = currentURL.deletingLastPathComponent().standardizedFileURL
            if parentURL.path == currentURL.path {
                break
            }
            currentURL = parentURL
        }

        return discovered
    }

    private func scoreTextureCandidate(texturePath: String, pass: MaterialPass) -> Int {
        let path = texturePath.lowercased()
        let shader = (pass.shader ?? "").lowercased()
        var score = 0

        if shader.contains("genericimage") || shader.contains("image") {
            score += 12
        }
        if pass.blending?.lowercased() == "translucent" {
            score += 4
        }
        if !path.contains("mask") && !path.contains("normal") && !path.contains("noise")
            && !path.contains("lut") && !path.contains("rough")
        {
            score += 20
        }
        if path.contains("diffuse") || path.contains("albedo") || path.contains("base")
            || path.contains("color")
        {
            score += 10
        }
        if path.contains("mask") {
            score -= 50
        }
        if path.contains("normal") {
            score -= 30
        }
        if path.contains("noise") || path.contains("lut") {
            score -= 20
        }
        if shader.contains("downsample") || shader.contains("gaussian")
            || shader.contains("combine")
            || shader.contains("cast") || shader.contains("blur")
        {
            score -= 24
        }

        return score
    }

    private func baseColorBonus(for texturePath: String) -> Int {
        let path = texturePath.lowercased()
        if path.contains("diffuse") || path.contains("albedo") || path.contains("base")
            || path.contains("color")
        {
            return 20
        }
        return path.contains("mask") || path.contains("normal") ? -20 : 8
    }

    private func binaryModelMaterialPath(from data: Data) -> String? {
        let bytes = Array(data)
        let marker = Array("materials/".utf8)
        guard
            let start = bytes.indices.first(where: { index in
                index + marker.count <= bytes.count
                    && Array(bytes[index..<index + marker.count]) == marker
            })
        else {
            return nil
        }
        let end = bytes[start...].firstIndex(of: 0) ?? bytes.endIndex
        return String(bytes: bytes[start..<end], encoding: .utf8)
    }

    private func builtinProjectLayerSourcePath() -> String? {
        let exactCandidates = [
            "materials/back.png",
            "materials/back.jpg",
            "materials/back.jpeg",
            "materials/back.webp",
            "materials/back.gif",
            "materials/back.tex",
            "back.png",
            "back.jpg",
            "back.jpeg",
            "back.webp",
            "back.gif",
            "back.tex",
            "preview.gif",
            "preview.png",
            "preview.jpg",
            "preview.jpeg",
        ]
        if let exactPath = exactCandidates.first(where: {
            storedExistingPath(forNormalizedPath: $0) != nil
                && isDecodableProjectLayerSource($0)
        }) {
            return exactPath
        }
        return firstStoredPath(
            where: { lower in
                lower.hasPrefix("materials/")
                    && (lower.contains("/back.") || lower.contains("background"))
                    && (lower.hasSuffix(".tex") || lower.hasSuffix(".png")
                        || lower.hasSuffix(".jpg")
                        || lower.hasSuffix(".jpeg") || lower.hasSuffix(".webp"))
            }, requireDecodableImageOrVideo: true)
    }

    private func builtinProjectLayerMaskPath() -> String? {
        firstStoredPath(
            where: { lower in
                lower.hasPrefix("materials/masks/")
                    && lower.contains("blur")
                    && (lower.hasSuffix(".tex") || lower.hasSuffix(".png")
                        || lower.hasSuffix(".jpg")
                        || lower.hasSuffix(".jpeg") || lower.hasSuffix(".webp"))
            }, requireDecodableImageOrVideo: true)
    }

    private func firstStoredPath(
        where predicate: (String) -> Bool,
        requireDecodableImageOrVideo: Bool = false
    ) -> String? {
        if packageData != nil {
            let packageMatches = entriesByPath.keys.sorted()
            for match in packageMatches {
                let lower = match.lowercased()
                guard predicate(lower) else { continue }
                if requireDecodableImageOrVideo && !isDecodableProjectLayerSource(match) {
                    continue
                }
                return match
            }
            return nil
        }

        if let items = try? FileManager.default.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles])
        {
            let enumerator = FileManager.default.enumerator(
                at: rootURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles])
            _ = items
            while let nextURL = enumerator?.nextObject() as? URL {
                let relative = nextURL.path.replacingOccurrences(of: rootURL.path + "/", with: "")
                let clean = normalize(relative)
                if predicate(clean.lowercased()) {
                    if requireDecodableImageOrVideo && !isDecodableProjectLayerSource(clean) {
                        continue
                    }
                    return clean
                }
            }
        }

        return nil
    }

    private func isDecodableProjectLayerSource(_ path: String) -> Bool {
        let cacheKey = contentCacheKey(for: path)
        if let cached = SceneDecodedAssetCache.shared.decodability(for: cacheKey) {
            return cached
        }

        guard let data = storedData(forNormalizedPath: normalize(path)) else {
            SceneDecodedAssetCache.shared.storeDecodability(false, for: cacheKey)
            return false
        }
        let lower = path.lowercased()
        let ext = (lower as NSString).pathExtension

        let isDecodable: Bool
        if WallpaperProjectLoader.videoExtensions.contains(ext) {
            isDecodable = true
        } else if lower.hasSuffix(".tex") {
            isDecodable =
                (try? TexDecoder.decode(data)) != nil
                || Self.extractEmbeddedMP4(from: data) != nil
        } else if NSImage(data: data) != nil {
            isDecodable = true
        } else if Self.extractEmbeddedMP4(from: data) != nil {
            isDecodable = true
        } else {
            isDecodable = (try? TexDecoder.decode(data)) != nil
        }
        SceneDecodedAssetCache.shared.storeDecodability(isDecodable, for: cacheKey)
        return isDecodable
    }

    private static func extractEmbeddedMP4(from bytes: Data) -> Data? {
        guard bytes.count >= 8 else { return nil }
        let searchLimit = min(200, max(0, bytes.count - 4))
        for offset in 0..<searchLimit where bytes[offset] == 0x66 {
            if bytes[offset + 1] == 0x74 && bytes[offset + 2] == 0x79
                && bytes[offset + 3] == 0x70
            {
                let start = max(0, offset - 4)
                return bytes.subdata(in: start..<bytes.count)
            }
        }
        return nil
    }

    private static func isBuiltinTexturePath(_ path: String) -> Bool {
        switch path.lowercased() {
        case "__builtin_transparent__", "__builtin_projectlayer__", "__builtin_projectlayer_mask__":
            return true
        default:
            return false
        }
    }

    static func utilityLayerAlias(from path: String) -> String? {
        let lower = path.lowercased()
        let basename = (lower as NSString).lastPathComponent

        if basename.contains("solidlayer") || basename.contains("solid_instance") {
            return "solidlayer"
        }
        if basename.contains("composelayer") || basename.contains("composite") {
            return "composelayer"
        }
        if basename.contains("fullscreenlayer") || basename.contains("full_screen") {
            return "fullscreenlayer"
        }
        if basename.contains("projectlayer") || basename.contains("imagelayercomposite") {
            return "projectlayer"
        }
        return nil
    }

    private func normalize(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            .map(String.init)
            .joined(separator: "/")
    }
}

private struct WallpaperEngineScene: Decodable {
    let camera: SceneCameraTransforms?
    let general: SceneGeneral?
    let objects: [WallpaperEngineSceneObject]
}

struct SceneCameraTransforms: Decodable {
    let eye: String?
    let center: String?
    let up: String?
    let zoom: Double?

    var eyeVector: [Double] {
        parseVector(eye, fallback: [0, 0, 0])
    }

    var centerVector: [Double] {
        parseVector(center, fallback: [0, 0, 0])
    }

    var upVector: [Double] {
        parseVector(up, fallback: [0, 1, 0])
    }

    var zoomScale: Double {
        zoom ?? 1
    }

    var screenOffset: CGSize {
        CGSize(
            width: eyeVector.value(at: 0, fallback: 0) - centerVector.value(at: 0, fallback: 0),
            height: eyeVector.value(at: 1, fallback: 0) - centerVector.value(at: 1, fallback: 0))
    }

    var rollRadians: Double {
        let x = upVector.value(at: 0, fallback: 0)
        let y = upVector.value(at: 1, fallback: 1)
        return atan2(x, y)
    }
}

struct SceneGeneral: Decodable {
    let clearenabled: Bool?
    let clearcolor: String?
    let orthogonalprojection: SceneProjection?
    let fov: SceneJSONValue?
    let perspectiveoverridefov: SceneJSONValue?
    let camerafade: Bool?
    let camerapreview: Bool?
    let bloom: Bool?
    let bloomstrength: SceneJSONValue?
    let bloomthreshold: SceneJSONValue?
    let bloomhdrfeather: SceneJSONValue?
    let bloomhdriterations: SceneJSONValue?
    let bloomhdrscatter: SceneJSONValue?
    let bloomhdrstrength: SceneJSONValue?
    let bloomhdrthreshold: SceneJSONValue?
    let cameraparallax: SceneJSONValue?
    let cameraparallaxamount: SceneJSONValue?
    let cameraparallaxdelay: SceneJSONValue?
    let cameraparallaxmouseinfluence: SceneJSONValue?
    let camerashake: Bool?
    let camerashakeamplitude: SceneJSONValue?
    let camerashakeroughness: SceneJSONValue?
    let camerashakespeed: SceneJSONValue?
    let zoom: SceneJSONValue?
    let ambientcolor: String?
    let skylightcolor: String?

    enum CodingKeys: String, CodingKey {
        case clearenabled
        case clearcolor
        case orthogonalprojection
        case fov
        case perspectiveoverridefov
        case camerafade
        case camerapreview
        case bloom
        case bloomstrength
        case bloomthreshold
        case bloomhdrfeather
        case bloomhdriterations
        case bloomhdrscatter
        case bloomhdrstrength
        case bloomhdrthreshold
        case cameraparallax
        case cameraparallaxamount
        case cameraparallaxdelay
        case cameraparallaxmouseinfluence
        case camerashake
        case camerashakeamplitude
        case camerashakeroughness
        case camerashakespeed
        case zoom
        case ambientcolor
        case skylightcolor
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        clearenabled = try container.decodeFlexibleBool(forKey: .clearenabled)
        clearcolor = try container.decodeFlexibleString(forKey: .clearcolor)
        orthogonalprojection = try container.decodeIfPresent(
            SceneProjection.self, forKey: .orthogonalprojection)
        fov = try container.decodeIfPresent(SceneJSONValue.self, forKey: .fov)
        perspectiveoverridefov = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .perspectiveoverridefov)
        camerafade = try container.decodeFlexibleBool(forKey: .camerafade)
        camerapreview = try container.decodeFlexibleBool(forKey: .camerapreview)
        bloom = try container.decodeFlexibleBool(forKey: .bloom)
        bloomstrength = try container.decodeIfPresent(SceneJSONValue.self, forKey: .bloomstrength)
        bloomthreshold = try container.decodeIfPresent(SceneJSONValue.self, forKey: .bloomthreshold)
        bloomhdrfeather = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .bloomhdrfeather)
        bloomhdriterations = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .bloomhdriterations)
        bloomhdrscatter = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .bloomhdrscatter)
        bloomhdrstrength = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .bloomhdrstrength)
        bloomhdrthreshold = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .bloomhdrthreshold)
        cameraparallax = try container.decodeIfPresent(SceneJSONValue.self, forKey: .cameraparallax)
        cameraparallaxamount = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .cameraparallaxamount)
        cameraparallaxdelay = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .cameraparallaxdelay)
        cameraparallaxmouseinfluence = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .cameraparallaxmouseinfluence)
        camerashake = try container.decodeFlexibleBool(forKey: .camerashake)
        camerashakeamplitude = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .camerashakeamplitude)
        camerashakeroughness = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .camerashakeroughness)
        camerashakespeed = try container.decodeIfPresent(
            SceneJSONValue.self, forKey: .camerashakespeed)
        zoom = try container.decodeIfPresent(SceneJSONValue.self, forKey: .zoom)
        ambientcolor = try container.decodeFlexibleString(forKey: .ambientcolor)
        skylightcolor = try container.decodeFlexibleString(forKey: .skylightcolor)
    }

    var clearColor: Color {
        guard clearenabled != false else { return Color.clear }
        let values = parseVector(clearcolor, fallback: [0, 0, 0])
        return Color(
            red: values.value(at: 0, fallback: 0),
            green: values.value(at: 1, fallback: 0),
            blue: values.value(at: 2, fallback: 0))
    }

    var ambientLight: SIMD3<Float> {
        let values = parseVector(ambientcolor, fallback: [0.3, 0.3, 0.3])
        return SIMD3(Float(values.value(at: 0, fallback: 0.3)), Float(values.value(at: 1, fallback: 0.3)),
            Float(values.value(at: 2, fallback: 0.3)))
    }

    var ambientColor: Color? {
        guard let ambientcolor else { return nil }
        let values = parseVector(ambientcolor, fallback: [1, 1, 1])
        return Color(
            red: values.value(at: 0, fallback: 1),
            green: values.value(at: 1, fallback: 1),
            blue: values.value(at: 2, fallback: 1))
    }

    var skylightColor: Color? {
        guard let skylightcolor else { return nil }
        let values = parseVector(skylightcolor, fallback: [1, 1, 1])
        return Color(
            red: values.value(at: 0, fallback: 1),
            green: values.value(at: 1, fallback: 1),
            blue: values.value(at: 2, fallback: 1))
    }

    func perspectiveFocalLength(for canvasSize: CGSize) -> Double {
        let fieldOfView = perspectiveoverridefov?.doubleValue ?? fov?.doubleValue ?? 50
        let radians = max(1, min(179, fieldOfView)) * .pi / 180
        return Double(max(canvasSize.width, canvasSize.height)) / max(0.1, 2 * tan(radians / 2))
    }
}

struct SceneProjection: Decodable {
    let width: Double?
    let height: Double?

    var size: CGSize {
        CGSize(width: width ?? 1920, height: height ?? 1080)
    }
}

private struct WallpaperEngineSceneObject: Decodable {
    let id: Int?
    let name: String?
    let image: String?
    let model: String?
    let visibleValue: SceneJSONValue?
    let visible: Bool?
    let originValue: SceneJSONValue?
    let origin: String?
    let sizeValue: SceneJSONValue?
    let size: String?
    let scaleValue: SceneJSONValue?
    let scale: String?
    let anglesValue: SceneJSONValue?
    let angles: String?
    let alphaValue: SceneJSONValue?
    let alpha: Double?
    let particle: String?
    let effects: [SceneEffect]?
    let text: SceneTextDefinition?
    let font: String?
    let pointsize: Double?
    let pointsizeValue: SceneJSONValue?
    let padding: Double?
    let maxwidth: Double?
    let colorValue: SceneJSONValue?
    let keepsHiddenLayer: Bool
    let alignment: String?
    let horizontalalign: String?
    let verticalalign: String?
    let limitwidth: Bool?
    let limitrows: Bool?
    let maxrows: Int?
    let color: String?
    let colorBlendMode: Int?
    let brightness: Double?
    let parent: Int?
    let attachment: String?
    let copybackground: Bool?
    let parallaxDepth: String?
    let animationlayers: [SceneObjectAnimationLayer]?
    let instance: SceneJSONValue?
    let instanceoverride: SceneInstanceOverride?
    let playbackmode: String?
    let volume: Double?
    let sound: [String]?
    let perspective: Bool?
    let light: Light?

    struct Light {
        let kind: String
        let intensity, radius, exponent, innerCone, outerCone: SceneJSONValue?
    }

    var textColor: Color {
        let values = parseVector(color, fallback: [1, 1, 1])
        let divisor: Double = values.prefix(3).contains { $0 > 1 } ? 255 : 1
        let multiplier = brightness ?? 1
        return Color(
            red: max(0, min(1, values.value(at: 0, fallback: 1) / divisor * multiplier)),
            green: max(0, min(1, values.value(at: 1, fallback: 1) / divisor * multiplier)),
            blue: max(0, min(1, values.value(at: 2, fallback: 1) / divisor * multiplier)))
    }

    var imageTintColor: Color? {
        guard let color else { return nil }
        let values = parseVector(color, fallback: [1, 1, 1])
        let divisor: Double = values.prefix(3).contains { $0 > 1 } ? 255 : 1
        let multiplier = brightness ?? 1
        let red = max(0, min(1, values.value(at: 0, fallback: 1) / divisor * multiplier))
        let green = max(0, min(1, values.value(at: 1, fallback: 1) / divisor * multiplier))
        let blue = max(0, min(1, values.value(at: 2, fallback: 1) / divisor * multiplier))
        guard abs(red - 1) > 0.001 || abs(green - 1) > 0.001 || abs(blue - 1) > 0.001 else {
            return nil
        }
        return Color(red: red, green: green, blue: blue)
    }

    var imageBrightness: Double {
        guard let brightness else { return 0 }
        return brightness - 1
    }

    var visibilityBinding: SceneVisibilityBinding? {
        SceneVisibilityBinding(value: visibleValue)
    }

    func isVisible(settings: SceneRenderDebugSettings?) -> Bool {
        visibilityBinding?.isVisible(settings: settings) ?? (visible != false)
    }

    func resolvedBlendMode(fallback: BlendMode) -> BlendMode {
        // Closest SwiftUI equivalents of the engine's common_blending.h modes.
        // The Metal path evaluates the authored formulas exactly.
        switch colorBlendMode {
        case 1, 5: return .darken
        case 2: return .multiply
        case 3: return .colorBurn
        case 6, 10: return .lighten
        case 7: return .screen
        case 8: return .colorDodge
        case 9, 31: return .plusLighter
        case 11: return .overlay
        case 12: return .softLight
        case 13: return .hardLight
        case 18: return .difference
        case 19: return .exclusion
        case 26: return .hue
        case 27: return .saturation
        case 28: return .color
        case 29: return .luminosity
        default: return fallback
        }
    }

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case image
        case model
        case visible
        case origin
        case size
        case scale
        case angles
        case alpha
        case particle
        case effects
        case text
        case font
        case pointsize
        case padding
        case maxwidth
        case keepsHiddenLayer = "__keep"
        case alignment
        case horizontalalign
        case verticalalign
        case limitwidth
        case limitrows
        case maxrows
        case color
        case colorBlendMode
        case brightness
        case attachment
        case parent
        case copybackground
        case parallaxDepth
        case animationlayers
        case instance
        case instanceoverride
        case playbackmode
        case volume
        case sound
        case perspective
        case light, intensity, radius, exponent, innercone, outercone
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(Int.self, forKey: .id)
        name = try container.decodeFlexibleString(forKey: .name)
        image = try container.decodeFlexibleString(forKey: .image)
        model = try container.decodeFlexibleString(forKey: .model)
        visibleValue = try container.decodeIfPresent(SceneJSONValue.self, forKey: .visible)
        visible = visibleValue?.boolValue
        originValue = try container.decodeIfPresent(SceneJSONValue.self, forKey: .origin)
        origin = originValue?.flexibleString
        sizeValue = try container.decodeIfPresent(SceneJSONValue.self, forKey: .size)
        size = sizeValue?.flexibleString
        scaleValue = try container.decodeIfPresent(SceneJSONValue.self, forKey: .scale)
        scale = scaleValue?.flexibleString
        anglesValue = try container.decodeIfPresent(SceneJSONValue.self, forKey: .angles)
        angles = anglesValue?.flexibleString
        alphaValue = try container.decodeIfPresent(SceneJSONValue.self, forKey: .alpha)
        alpha = alphaValue?.doubleValue
        particle = try container.decodeFlexibleString(forKey: .particle)
        effects = try container.decodeIfPresent([SceneEffect].self, forKey: .effects)
        text = try container.decodeIfPresent(SceneTextDefinition.self, forKey: .text)
        font = try container.decodeFlexibleString(forKey: .font)
        pointsizeValue = try container.decodeIfPresent(SceneJSONValue.self, forKey: .pointsize)
        pointsize = pointsizeValue?.doubleValue
        padding = try container.decodeIfPresent(SceneJSONValue.self, forKey: .padding)?.vectorValue?.first
        maxwidth = try container.decodeFlexibleDouble(forKey: .maxwidth)
        keepsHiddenLayer = try container.decodeFlexibleBool(forKey: .keepsHiddenLayer) ?? false
        alignment = try container.decodeFlexibleString(forKey: .alignment)?.lowercased()
        horizontalalign = try container.decodeFlexibleString(forKey: .horizontalalign)
        verticalalign = try container.decodeFlexibleString(forKey: .verticalalign)
        limitwidth = try container.decodeFlexibleBool(forKey: .limitwidth)
        limitrows = try container.decodeFlexibleBool(forKey: .limitrows)
        maxrows = try container.decodeFlexibleDouble(forKey: .maxrows).map { Int($0) }
        colorValue = try container.decodeIfPresent(SceneJSONValue.self, forKey: .color)
        color = colorValue?.flexibleString
        colorBlendMode = try container.decodeFlexibleDouble(forKey: .colorBlendMode).map { Int($0) }
        brightness = try container.decodeFlexibleDouble(forKey: .brightness)
        attachment = try container.decodeFlexibleString(forKey: .attachment)
        parent = try container.decodeFlexibleDouble(forKey: .parent).map { Int($0) }
        copybackground = try container.decodeFlexibleBool(forKey: .copybackground)
        parallaxDepth = try container.decodeFlexibleString(forKey: .parallaxDepth)
        animationlayers = try container.decodeIfPresent(
            [SceneObjectAnimationLayer].self, forKey: .animationlayers)
        instance = try container.decodeIfPresent(SceneJSONValue.self, forKey: .instance)
        instanceoverride = try container.decodeIfPresent(
            SceneInstanceOverride.self, forKey: .instanceoverride)
        playbackmode = try container.decodeFlexibleString(forKey: .playbackmode)
        volume = try container.decodeFlexibleDouble(forKey: .volume)

        if let values = try? container.decodeIfPresent([String?].self, forKey: .sound) {
            sound = values.compactMap { $0 }
        } else if let value = try container.decodeFlexibleString(forKey: .sound) {
            sound = [value]
        } else {
            sound = nil
        }
        perspective = try container.decodeFlexibleBool(forKey: .perspective)
        func value(_ key: CodingKeys) -> SceneJSONValue? { try? container.decodeIfPresent(SceneJSONValue.self, forKey: key) }
        light = (try? container.decodeFlexibleString(forKey: .light)).flatMap { $0 }.map {
            Light(kind: $0.lowercased(), intensity: value(.intensity), radius: value(.radius), exponent: value(.exponent),
                innerCone: value(.innercone), outerCone: value(.outercone))
        }
    }
}

struct SceneObjectAnimationLayer: Decodable {
    let additive: Bool?
    let animation: Int?
    let blend: Double?
    let blendin: Bool?
    let blendout: Bool?
    let blendtime: Double?
    let id: Int?
    let name: String?
    let rate: Double?
    let visible: Bool?
    var initialProgress: Double = 0
    var rateSource: SceneJSONValue? = nil

    enum CodingKeys: String, CodingKey {
        case additive
        case animation
        case blend
        case blendin
        case blendout
        case blendtime
        case id
        case name
        case rate
        case visible
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        additive = try container.decodeFlexibleBool(forKey: .additive)
        animation = try container.decodeFlexibleDouble(forKey: .animation).map { Int($0) }
        blend = try container.decodeFlexibleDouble(forKey: .blend)
        blendin = try container.decodeFlexibleBool(forKey: .blendin)
        blendout = try container.decodeFlexibleBool(forKey: .blendout)
        blendtime = try container.decodeFlexibleDouble(forKey: .blendtime)
        id = try container.decodeFlexibleDouble(forKey: .id).map { Int($0) }
        name = try container.decodeFlexibleString(forKey: .name)
        rate = try container.decodeFlexibleDouble(forKey: .rate)
        rateSource = try container.decodeIfPresent(SceneJSONValue.self, forKey: .rate)
        let visibility = try container.decodeIfPresent(SceneJSONValue.self, forKey: .visible)
        if let script = visibility?.objectValue?["script"]?.flexibleString,
            script.contains("ani.setFrame(ani.frameCount * scriptProperties.percentage)") {
            initialProgress = visibility?.objectValue?["scriptproperties"]?.objectValue?["percentage"]?.doubleValue ?? 0
        }
        visible = try container.decodeFlexibleBool(forKey: .visible)
    }
}

private struct SceneTextDefinition: Decodable {
    let source: SceneJSONValue
    let value: String?

    var script: String? {
        source.objectValue?["script"]?.flexibleString
    }

    enum CodingKeys: String, CodingKey {
        case value
    }

    init(from decoder: Decoder) throws {
        source = try SceneJSONValue(from: decoder)
        if let container = try? decoder.container(keyedBy: CodingKeys.self) {
            value = try container.decodeFlexibleString(forKey: .value)
        } else {
            value = source.flexibleString
        }
    }
}

extension SceneJSONValue {
    fileprivate var resolvedScriptPropertyValue: SceneJSONValue {
        if let value = objectValue?["value"] {
            return value
        }
        return self
    }
}

private struct SceneInstanceOverride: Decodable {
    let alpha: Double?
    let colorn: String?
    let count: Double?
    let lifetime: Double?
    let rate: Double?
    let rateSource: SceneJSONValue?
    let size: Double?
    let speed: Double?

    enum CodingKeys: String, CodingKey {
        case alpha
        case colorn
        case count
        case lifetime
        case rate
        case size
        case speed
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        alpha = try container.decodeFlexibleDouble(forKey: .alpha)
        colorn = try container.decodeFlexibleString(forKey: .colorn)
        count = try container.decodeFlexibleDouble(forKey: .count)
        lifetime = try container.decodeFlexibleDouble(forKey: .lifetime)
        rate = try container.decodeFlexibleDouble(forKey: .rate)
        rateSource = try container.decodeIfPresent(SceneJSONValue.self, forKey: .rate)
        size = try container.decodeFlexibleDouble(forKey: .size)
        speed = try container.decodeFlexibleDouble(forKey: .speed)
    }

    var particleColor: ParticleColor? {
        let vector = parseVector(colorn, fallback: [])
        guard vector.count >= 3 else { return nil }
        let divisor: Double = vector.prefix(3).contains { $0 > 1 } ? 255 : 1
        return ParticleColor(
            red: vector.value(at: 0, fallback: 1) / divisor,
            green: vector.value(at: 1, fallback: 1) / divisor,
            blue: vector.value(at: 2, fallback: 1) / divisor,
            alpha: 1)
    }
}

private struct SceneEffect: Decodable {
    let file: String?
    let visibleValue: SceneJSONValue?
    let visible: Bool?
    let passes: [SceneEffectPass]?
    let values: [String: SceneJSONValue]

    var canBecomeVisible: Bool {
        SceneVisibilityBinding(value: visibleValue) != nil || visibleValue?.objectValue?["script"] != nil
            || values[SceneScriptProgram.keepKey]?.boolValue == true
    }

    enum CodingKeys: String, CodingKey {
        case file
        case visible
        case passes
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        file = try container.decodeFlexibleString(forKey: .file)
        visibleValue = try container.decodeIfPresent(SceneJSONValue.self, forKey: .visible)
        visible = visibleValue?.boolValue
        passes = try container.decodeIfPresent([SceneEffectPass].self, forKey: .passes)

        let dynamic = try decoder.container(keyedBy: DynamicCodingKey.self)
        var values: [String: SceneJSONValue] = [:]
        for key in dynamic.allKeys where !["file", "visible", "passes"].contains(key.stringValue) {
            values[key.stringValue.lowercased()] = try dynamic.decode(
                SceneJSONValue.self, forKey: key)
        }
        self.values = values
    }
}

private struct SceneEffectPass: Decodable {
    let combos: [String: SceneJSONValue]?
    let constantshadervalues: [String: SceneJSONValue]?
    let textures: [String?]
    let systemTextures: [Int: String]

    enum CodingKeys: String, CodingKey {
        case combos
        case constantshadervalues
        case textures
        case usertextures
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        combos = try container.decodeLowercasedJSONDictionary(forKey: .combos)
        constantshadervalues = try container.decodeLowercasedJSONDictionary(
            forKey: .constantshadervalues)
        textures = try container.decodeOptionalStringArray(forKey: .textures)
        let slots = (try? container.decodeIfPresent(SceneJSONValue.self, forKey: .usertextures))?.arrayValue ?? []
        systemTextures = Dictionary(uniqueKeysWithValues: slots.enumerated().compactMap { index, slot in
            guard let entry = slot.objectValue, entry["type"]?.flexibleString == "system",
                let name = entry["name"]?.flexibleString else { return nil }
            return (index, name)
        })
    }
}

private func sceneScriptControls(from scene: WallpaperEngineScene) -> [SceneScriptControlGroup] {
    var groupsByID: [String: SceneScriptControlGroup] = [:]

    func add(_ value: SceneJSONValue?, title: String, target: String) {
        guard let value,
            let scriptValue = SceneScriptValue(value: value)
        else {
            return
        }
        groupsByID[scriptValue.id] = scriptValue.controlGroup(title: title, target: target)
    }

    func addVisible(_ value: SceneJSONValue?, title: String, target: String) {
        guard let value,
            let userName = value.userPropertyName,
            !userName.isEmpty
        else {
            return
        }
        let groupID = "visible-\(userName.lowercased())"
        guard groupsByID[groupID] == nil else { return }
        groupsByID[groupID] = SceneScriptControlGroup(
            id: groupID,
            title: title,
            target: target,
            kind: "Visibility",
            properties: [
                SceneScriptProperty(
                    name: userName,
                    label: userName.readableScenePropertyName,
                    kind: .checkbox,
                    defaultValue: .bool(value.boolValue ?? true))
            ])
    }

    if let general = scene.general {
        add(general.bloomstrength, title: "Bloom strength", target: "Scene")
        add(general.bloomthreshold, title: "Bloom threshold", target: "Scene")
        add(general.cameraparallaxamount, title: "Camera parallax", target: "Scene")
        add(general.cameraparallaxmouseinfluence, title: "Mouse influence", target: "Scene")
        add(general.camerashakeamplitude, title: "Camera shake amplitude", target: "Scene")
        add(general.camerashakeroughness, title: "Camera shake roughness", target: "Scene")
        add(general.camerashakespeed, title: "Camera shake speed", target: "Scene")
        add(general.zoom, title: "Zoom", target: "Scene")
    }

    for (objectIndex, object) in scene.objects.enumerated() {
        let target = object.debugName(index: objectIndex)
        add(object.originValue, title: "Origin", target: target)
        add(object.sizeValue, title: "Size", target: target)
        add(object.scaleValue, title: "Scale", target: target)
        add(object.anglesValue, title: "Angles", target: target)
        add(object.alphaValue, title: "Opacity", target: target)
        addVisible(object.visibleValue, title: "Visible", target: target)
        add(object.visibleValue, title: "Layer script", target: target)
        add(object.text?.source, title: "Text", target: target)

        for (effectIndex, effect) in (object.effects ?? []).enumerated() {
            let effectTarget = "\(target) effect \(effectIndex + 1)"
            addVisible(effect.visibleValue, title: "Visible", target: effectTarget)
            for (key, value) in effect.values {
                add(value, title: key.readableScenePropertyName, target: effectTarget)
            }
            for (passIndex, pass) in (effect.passes ?? []).enumerated() {
                let passTarget = "\(effectTarget) pass \(passIndex + 1)"
                for (key, value) in pass.combos ?? [:] {
                    add(value, title: key.readableScenePropertyName, target: passTarget)
                }
                for (key, value) in pass.constantshadervalues ?? [:] {
                    add(value, title: key.readableScenePropertyName, target: passTarget)
                }
            }
        }
    }

    return groupsByID.values.sorted {
        $0.displayTitle.localizedCaseInsensitiveCompare($1.displayTitle) == .orderedAscending
    }
}

private func projectUserPropertyControls(from project: WallpaperProject)
    -> [SceneScriptControlGroup]
{
    let controls = project.userPropertyDefinitions.compactMap {
        key, definition -> (order: Int, property: SceneScriptProperty)? in
        guard var property = projectUserProperty(name: key, definition: definition)
        else {
            return nil
        }
        property.condition = definition["condition"] as? String
        let order = intValue(definition["order"]) ?? intValue(definition["index"]) ?? Int.max
        return (order, property)
    }
    .sorted {
        if $0.order == $1.order {
            return $0.property.label.localizedCaseInsensitiveCompare($1.property.label)
                == .orderedAscending
        }
        return $0.order < $1.order
    }
    .map(\.property)

    guard !controls.isEmpty else { return [] }
    return [
        SceneScriptControlGroup(
            id: "project-user-properties",
            title: "Wallpaper Properties",
            target: project.title,
            kind: "Project",
            properties: controls)
    ]
}

private func projectUserProperty(
    name: String,
    definition: [String: Any]
) -> SceneScriptProperty? {
    let textField = definition["text"] as? String
    func looksLikeHTML(_ text: String?) -> Bool {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        guard trimmed.count > 4 else { return false }
        return trimmed.contains("<") && trimmed.contains(">")
    }

    let textIsHTML = looksLikeHTML(textField)
    if textIsHTML && (definition["type"] as? String)?.lowercased() == "text" { return nil }
    let label = (textField.flatMap { text in
        // if the provided 'text' is HTML it's usually the rich content, not a label
        guard !text.isEmpty, !textIsHTML else { return nil }
        return SceneScriptPropertyParser.displayLabel(for: text)
    }) ?? SceneScriptPropertyParser.displayLabel(for: name)

    let type = (definition["type"] as? String)?.lowercased() ?? ""
    // Prefer explicit "value" but if missing and the text field contains HTML,
    // treat the HTML as the property's default value so it can be previewed.
    var rawValue = definition["value"]
    if rawValue == nil, textIsHTML {
        rawValue = textField
    }

    switch type {
    case "bool", "checkbox":
        return SceneScriptProperty(
            name: name,
            label: name == "kaiguan" && label == "Default" ? "Enabled" : label,
            kind: .checkbox,
            defaultValue: .bool(sceneProjectBoolValue(rawValue) ?? false))
    case "slider":
        let value = sceneProjectDoubleValue(rawValue) ?? 0
        let minValue = sceneProjectDoubleValue(definition["min"]) ?? min(0, value)
        let maxValue = sceneProjectDoubleValue(definition["max"]) ?? max(1, value * 2)
        return SceneScriptProperty(
            name: name,
            label: label,
            kind: .slider(
                min: min(minValue, maxValue),
                max: max(minValue, maxValue),
                integer: false),
            defaultValue: .number(value))
    case "color":
        return SceneScriptProperty(
            name: name,
            label: label,
            kind: .color,
            defaultValue: .text(sceneProjectStringValue(rawValue) ?? "1 1 1"))
    case "scenetexture":
        return SceneScriptProperty(name: name, label: label, kind: .file,
            defaultValue: .text(sceneProjectStringValue(rawValue) ?? ""))
    case "combo":
        let options = (definition["options"] as? [[String: Any]] ?? []).reduce(into: [String: String]()) { result, option in
            if let value = sceneProjectStringValue(option["value"]) {
                result[value] = SceneScriptPropertyParser.displayLabel(for: option["label"] as? String ?? value)
            }
        }
        return SceneScriptProperty(
            name: name,
            label: label,
            kind: .choice(options: options),
            defaultValue: .text(sceneProjectStringValue(rawValue) ?? ""))
    default:
        guard let value = SceneScriptPropertyValue(projectValue: rawValue) else { return nil }
        return SceneScriptProperty(
            name: name,
            label: label,
            kind: value.numberValue == nil
                ? .text
                : .slider(
                    min: 0,
                    max: max(1, (value.numberValue ?? 1) * 2),
                    integer: false),
            defaultValue: value)
    }
}

private func sceneProjectStringValue(_ value: Any?) -> String? {
    if let string = value as? String { return string }
    if let number = value as? NSNumber { return number.stringValue }
    return nil
}

private func sceneProjectDoubleValue(_ value: Any?) -> Double? {
    if let double = value as? Double { return double }
    if let int = value as? Int { return Double(int) }
    if let number = value as? NSNumber { return number.doubleValue }
    if let string = value as? String { return Double(string) }
    return nil
}

private func intValue(_ value: Any?) -> Int? {
    if let int = value as? Int { return int }
    if let number = value as? NSNumber { return number.intValue }
    if let string = value as? String { return Int(string) }
    return nil
}

private func sceneProjectBoolValue(_ value: Any?) -> Bool? {
    if let bool = value as? Bool { return bool }
    if let number = value as? NSNumber { return number.boolValue }
    if let string = value as? String {
        switch string.lowercased() {
        case "true", "yes", "1":
            return true
        case "false", "no", "0":
            return false
        default:
            return nil
        }
    }
    return nil
}

extension SceneScriptPropertyValue {
    fileprivate init?(projectValue value: Any?) {
        if let bool = sceneProjectBoolValue(value) {
            self = .bool(bool)
        } else if let number = sceneProjectDoubleValue(value) {
            self = .number(number)
        } else if let string = sceneProjectStringValue(value) {
            self = .text(string)
        } else {
            return nil
        }
    }
}

extension WallpaperEngineSceneObject {
    fileprivate func debugName(index: Int) -> String {
        if let name, !name.isEmpty {
            return "#\(id ?? index) \(name)"
        }
        return "#\(id ?? index)"
    }
}

extension String {
    fileprivate var readableScenePropertyName: String {
        replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .split(separator: " ")
            .map { word in
                word.prefix(1).uppercased() + String(word.dropFirst())
            }
            .joined(separator: " ")
    }
}

struct SceneRenderGraphCopy {
    let index: Int
    let source: String
    let target: String
    /// Exchange the two buffers instead of copying.
    var swaps = false
}

struct SceneEffectInstance {
    let kind: SceneEffectKind
    let source: String
    let visible: Bool
    let visibilityBinding: SceneVisibilityBinding?
    let values: [String: SceneJSONValue]
    let masks: [NSImage]
    let maskPaths: [String]
    let combinedMaskImage: NSImage?
    let texturesByIndex: [Int: SceneEffectTextureContent]
    let textureResolutionsByIndex: [Int: SceneTextureResolutionMetadata]
    let shaderMetadata: SceneShaderMetadata?
    let shaderPasses: [SceneShaderRuntimePass]
    var graphCommands: [SceneRenderGraphCopy] = []
    var persistentTargets: [String: Double] = [:]
    var buffers: [String: SceneEffectBuffer] = [:]

    var isRasterizedOnImageLayer: Bool {
        if hasAuthoritativeShaderPasses {
            return true
        }
        switch kind {
        case .shake, .pulse, .scroll, .water, .foliage, .blur, .tint, .vhs, .filmGrain, .shine,
            .godRays, .lightShafts, .iris, .refraction, .blend, .skew, .caustics, .shimmer,
            .audioBar, .fluidSimulation, .chromatic, .contrast, .xray:
            return true
        default:
            return false
        }
    }

    var cacheKey: String {
        let textureKeys = texturesByIndex.keys.sorted().compactMap { index in
            guard let content = texturesByIndex[index] else { return nil }
            return "\(index):\(content.cacheComponent)"
        }.joined(separator: ",")
        let shaderKey = shaderMetadata?.fingerprint ?? ""
        let shaderPassKey = shaderPasses.map { $0.cacheKey }.joined(separator: "|")
        return "\(source.lowercased())#\(textureKeys)#\(shaderKey)#\(shaderPassKey)"
    }

    /// Whether a pass samples what is already on screen behind the layer.
    var readsFramebuffer: Bool {
        shaderPasses.contains { $0.rawTextureReferences.values.contains { $0.lowercased().hasPrefix("_rt_fullframebuffer") } }
    }

    var hasAuthoritativeShaderPasses: Bool {
        !shaderPasses.isEmpty
    }

    var primaryShaderFamily: SceneShaderFamily? {
        let families = shaderPasses.map(\.shaderFamily).filter { $0 != .unsupported }
        guard !families.isEmpty else { return nil }
        let counts = Dictionary(grouping: families, by: { $0 }).mapValues(\.count)
        return counts.max { $0.value < $1.value }?.key
    }

    func isVisible(settings: SceneRenderDebugSettings?) -> Bool {
        if let key = values[SceneScriptProgram.bindingKey]?.flexibleString,
            let scripted = settings?.scriptRuntime?.scriptOutput(key + "/visible") { return scripted.boolValue }
        return visibilityBinding?.isVisible(settings: settings) ?? visible
    }

    func textureImage(at index: Int) -> NSImage? {
        switch texturesByIndex[index] {
        case .image(let image):
            return image
        case .renderTarget(let target):
            return target.sourceImage
        case .video, nil:
            return nil
        }
    }

    func textureContent(at index: Int) -> SceneEffectTextureContent? {
        texturesByIndex[index]
    }

    func textureResolution(at index: Int) -> SceneTextureResolutionMetadata? {
        textureResolutionsByIndex[index]
    }

    func textureVideoURL(at index: Int) -> URL? {
        guard case .video(let url) = texturesByIndex[index] else { return nil }
        return url
    }

    var primaryMaskImage: NSImage? {
        combinedMaskImage ?? masks.first
    }

    func double(
        _ keys: [String],
        fallback: Double,
        at time: TimeInterval? = nil,
        settings: SceneRenderDebugSettings? = nil
    ) -> Double {
        guard let value = lookup(keys) else { return fallback }
        if let time {
            return value.sampledDouble(at: time, settings: settings) ?? value.doubleValue
                ?? fallback
        }
        return value.doubleValue ?? fallback
    }

    func vector(
        _ keys: [String],
        fallback: [Double],
        at time: TimeInterval? = nil,
        settings: SceneRenderDebugSettings? = nil
    ) -> [Double] {
        guard let value = lookup(keys) else { return fallback }
        if let time {
            return value.sampledVector(at: time, settings: settings) ?? value.vectorValue
                ?? fallback
        }
        return value.vectorValue ?? fallback
    }

    func hasValue(_ keys: [String]) -> Bool {
        lookup(keys) != nil
    }

    func bool(_ keys: [String], fallback: Bool) -> Bool {
        lookup(keys)?.boolValue ?? fallback
    }

    func color(
        _ keys: [String],
        at time: TimeInterval? = nil,
        settings: SceneRenderDebugSettings? = nil
    ) -> Color? {
        let vector: [Double]?
        if let time, let value = lookup(keys) {
            vector = value.sampledVector(at: time, settings: settings) ?? value.vectorValue
        } else {
            vector = lookup(keys)?.vectorValue
        }
        guard let vector, vector.count >= 3 else { return nil }
        let divisor: Double = vector.prefix(3).contains { $0 > 1 } ? 255 : 1
        return Color(
            red: max(0, min(1, vector.value(at: 0, fallback: 1) / divisor)),
            green: max(0, min(1, vector.value(at: 1, fallback: 1) / divisor)),
            blue: max(0, min(1, vector.value(at: 2, fallback: 1) / divisor)))
    }

    func particleColor(
        _ keys: [String],
        fallback: ParticleColor,
        at time: TimeInterval? = nil,
        settings: SceneRenderDebugSettings? = nil
    ) -> ParticleColor {
        let vector: [Double]?
        if let time, let value = lookup(keys) {
            vector = value.sampledVector(at: time, settings: settings) ?? value.vectorValue
        } else {
            vector = lookup(keys)?.vectorValue
        }
        guard let vector, vector.count >= 3 else { return fallback }
        let divisor: Double = vector.prefix(3).contains { $0 > 1 } ? 255 : 1
        return ParticleColor(
            red: max(0, min(1, vector.value(at: 0, fallback: fallback.red) / divisor)),
            green: max(0, min(1, vector.value(at: 1, fallback: fallback.green) / divisor)),
            blue: max(0, min(1, vector.value(at: 2, fallback: fallback.blue) / divisor)),
            alpha: max(0, min(1, vector.value(at: 3, fallback: fallback.alpha))))
    }

    private func lookup(_ keys: [String]) -> SceneJSONValue? {
        let expandedKeys = SceneShaderEffectAliasTable.expand(keys: keys, family: primaryShaderFamily)
        for key in expandedKeys {
            let normalized = key.lowercased()
            if let value = values[normalized] {
                return value
            }
            if let match = values.first(where: { $0.key.contains(normalized) })?.value {
                return match
            }
        }
        return shaderMetadata?.value(for: keys)
    }
}

private enum SceneShaderEffectAliasTable {
    private static let sharedAliases: [String: [String]] = [
        "strength": ["g_strength", "amount", "intensity", "power", "amp", "amplitude"],
        "amount": ["g_amount", "strength", "intensity", "power", "amp", "amplitude"],
        "intensity": ["g_intensity", "strength", "amount", "power"],
        "speed": ["g_speed", "animationspeed", "animation_speed", "g_animationspeed", "rate", "frequency"],
        "direction": ["g_direction", "angle", "rotation"],
        "scale": ["g_scale", "size", "zoom"],
        "opacity": ["g_opacity", "alpha", "alphamultiply", "g_alphamultiply"],
        "alpha": ["g_alpha", "opacity", "alphamultiply", "g_alphamultiply"],
        "color": ["g_color", "tint", "tintcolor", "g_tint"],
        "tint": ["g_tint", "color", "g_color", "tintcolor"],
        "threshold": ["g_threshold", "cutoff", "limit"],
        "radius": ["g_radius", "size", "range"],
        "center": ["g_center", "origin", "position"],
        "phase": ["g_phase", "offset", "timeoffset", "g_timeoffset"],
        "flowspeed": ["g_flowspeed", "speed", "g_speed"],
        "flowamp": ["g_flowamp", "strength", "g_strength", "amp"],
        "phasescale": ["g_flowphasescale", "g_phasescale", "scale"],
    ]

    private static let familyAliases: [SceneShaderFamily: [String: [String]]] = [
        .waterFlow: [
            "strength": ["flowamp", "g_flowamp", "g_strength"],
            "speed": ["flowspeed", "g_flowspeed", "g_speed"],
            "scale": ["flowphasescale", "g_flowphasescale", "phasescale"],
        ],
        .water: [
            "strength": ["ripplestrength", "g_ripplestrength", "wave_strength"],
            "speed": ["ripplespeed", "wavespeed", "animationspeed"],
        ],
        .waterWaves: [
            "strength": ["g_strength", "wave_strength", "amplitude"],
            "direction": ["g_direction", "wave_direction"],
            "direction2": ["g_direction2", "wave_direction2"],
        ],
        .shine: [
            "intensity": ["g_intensity", "brightness", "shineamount"],
            "threshold": ["g_threshold", "highlightthreshold"],
            "color": ["shinecolor", "g_shinecolor", "tint"],
        ],
        .blur: [
            "radius": ["g_radius", "blursize", "blur_size", "samples"],
            "strength": ["g_strength", "blurstrength", "amount"],
        ],
        .blurPrecise: [
            "radius": ["g_radius", "blursize", "blur_size", "samples"],
            "strength": ["g_strength", "blurstrength", "amount"],
        ],
        .blurRadial: [
            "radius": ["g_radius", "blursize", "blur_size", "samples"],
            "strength": ["g_strength", "blurstrength", "amount"],
        ],
        .motionBlur: [
            "radius": ["g_radius", "blursize", "blur_size", "samples"],
            "strength": ["g_strength", "blurstrength", "amount"],
        ],
        .fire: [
            "speed": ["flamespeed", "g_flamespeed", "animationspeed"],
            "scale": ["flamescale", "noisescale", "g_noisescale"],
            "intensity": ["brightness", "emission", "g_intensity"],
        ],
        .glitter: [
            "density": ["g_density", "sparklecount", "count"],
            "size": ["g_size", "sparklesize"],
            "speed": ["twinklespeed", "g_twinklespeed", "animationspeed"],
        ],
        .cursorRipple: [
            "strength": ["ripple_strength", "g_strength"],
            "radius": ["ripple_radius", "g_radius"],
            "speed": ["ripple_speed", "g_speed"],
        ],
        .depthParallax: [
            "strength": ["parallaxstrength", "g_parallaxstrength", "depth"],
            "scale": ["depthscale", "g_depthscale"],
        ],
    ]

    static func expand(keys: [String], family: SceneShaderFamily?) -> [String] {
        var expanded: [String] = []
        var seen = Set<String>()

        func append(_ key: String) {
            let normalized = key.lowercased()
            guard seen.insert(normalized).inserted else { return }
            expanded.append(normalized)
        }

        for key in keys {
            let normalized = key.lowercased()
            append(normalized)
            let stripped = strippedUniformPrefix(normalized)
            append(stripped)
            append("g_\(stripped)")

            if let aliases = sharedAliases[stripped] {
                aliases.forEach(append)
            }
            if let family, let aliases = familyAliases[family]?[stripped] {
                aliases.forEach(append)
            }
        }

        return expanded
    }

    private static func strippedUniformPrefix(_ value: String) -> String {
        if value.hasPrefix("g_") || value.hasPrefix("u_") {
            return String(value.dropFirst(2))
        }
        return value
    }
}

enum SceneEffectKind {
    case shake
    case pulse
    case scroll
    case water
    case waterFlow
    case foliage
    case blur
    case tint
    case vhs
    case filmGrain
    case shine
    case godRays
    case lightShafts
    case iris
    case refraction
    case blend
    case nitro
    case spin
    case skew
    case caustics
    case shimmer
    case audioBar
    case fluidSimulation
    case chromatic
    case contrast
    case xray
    case generic

    init(file: String?) {
        let lower = (file ?? "").lowercased()
        if lower.contains("shake") {
            self = .shake
        } else if lower.contains("pulse") || lower.contains("breath") {
            self = .pulse
        } else if lower.contains("opacity") || lower.contains("shadow") {
            self = .blend
        } else if lower.contains("scroll") {
            self = .scroll
        } else if lower.contains("caustics") {
            self = .caustics
        } else if lower.contains("waterflow") {
            self = .waterFlow
        } else if lower.contains("water") || lower.contains("ripple") || lower.contains("waves") {
            self = .water
        } else if lower.contains("foliage") || lower.contains("sway") {
            self = .foliage
        } else if lower.contains("localcontrast") || lower.contains("contrast_based") {
            self = .contrast
        } else if lower.contains("blur") {
            self = .blur
        } else if lower.contains("tint") {
            self = .tint
        } else if lower.contains("tone_mapping") || lower.contains("hue_shift")
            || lower.contains("psyhue") || lower.contains("color_grading")
            || lower.contains("colorkey")
        {
            self = .chromatic
        } else if lower.contains("vhs") {
            self = .vhs
        } else if lower.contains("crt_scan_line") {
            self = .vhs
        } else if lower.contains("grain") {
            self = .filmGrain
        } else if lower.contains("shine") {
            self = .shine
        } else if lower.contains("godray") || lower.contains("godrays") {
            self = .godRays
        } else if lower.contains("lightshaft") || lower.contains("light_shafts") {
            self = .lightShafts
        } else if lower.contains("iris") {
            self = .iris
        } else if lower.contains("refract") || lower.contains("refraction")
            || lower.contains("lens_distorsion") || lower.contains("lens_distortion")
            || lower.contains("topographic") || lower.contains("depthparallax")
        {
            self = .refraction
        } else if lower.contains("blend") {
            self = .blend
        } else if lower.contains("nitro") {
            self = .nitro
        } else if lower.contains("spin") || lower.contains("rotate") {
            self = .spin
        } else if lower.contains("skew") {
            self = .skew
        } else if lower.contains("shimmer") {
            self = .shimmer
        } else if lower.contains("audio_bar") || lower.contains("audiobar") {
            self = .audioBar
        } else if lower.contains("fluidsimulation") || lower.contains("fluid_simulation") {
            self = .fluidSimulation
        } else if lower.contains("chromatic") {
            self = .chromatic
        } else if lower.contains("contrast") || lower.contains("localcontrast") {
            self = .contrast
        } else if lower.contains("xray") {
            self = .xray
        } else {
            self = .generic
        }
    }
}

private struct ModelFile: Decodable {
    let material: String?
    let cropoffset: String?
    let width: Double?
    let height: Double?
    let puppet: String?

    var cropOffset: CGSize {
        let values = parseVector(cropoffset, fallback: [0, 0])
        return CGSize(
            width: values.value(at: 0, fallback: 0),
            height: values.value(at: 1, fallback: 0))
    }

    enum CodingKeys: String, CodingKey {
        case material
        case cropoffset
        case width
        case height
        case puppet
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        material = try container.decodeFlexibleString(forKey: .material)
        cropoffset = try container.decodeFlexibleString(forKey: .cropoffset)
        width = try container.decodeFlexibleDouble(forKey: .width)
        height = try container.decodeFlexibleDouble(forKey: .height)
        puppet = try container.decodeFlexibleString(forKey: .puppet)
    }
}

private struct MaterialFile: Decodable {
    let passes: [MaterialPass]?
}

private struct TextureSidecarMetadata: Decodable {
    let format: String?
    let spritesheetsequences: [TextureSpriteSheetSequence]?
}

private struct TextureSpriteSheetSequence: Decodable {
    let frames: Int
    let width: Int
    let height: Int
    let duration: Double?
}

private struct EffectFile: Decodable {
    let passes: [EffectFilePass]?
    let fbos: [EffectFramebuffer]?

    var buffers: [String: SceneEffectBuffer] {
        var result: [String: SceneEffectBuffer] = [:]
        for buffer in fbos ?? [] {
            guard let name = buffer.name?.lowercased(), !name.isEmpty else { continue }
            result[name] = SceneEffectBuffer(scale: max(1, buffer.scale ?? 1),
                fit: buffer.fit.flatMap { $0 > 0 ? $0 : nil }, format: buffer.format?.lowercased())
        }
        return result
    }

    var graphCommands: [SceneRenderGraphCopy] {
        (passes ?? []).enumerated().compactMap { index, pass in
            guard let command = pass.command?.lowercased(), command == "copy" || command == "swap",
                let source = pass.source, let target = pass.target else { return nil }
            return SceneRenderGraphCopy(index: index, source: source.lowercased(), target: target.lowercased(),
                swaps: command == "swap")
        }
    }

    /// Buffers whose content carries over to the next frame: those marked `unique`, those a
    /// pass reads before anything in the same frame has written them, and their swap partners.
    var persistentTargets: [String: Double] {
        let buffers = buffers
        var names = Set((fbos ?? []).filter { $0.unique == true }.compactMap { $0.name?.lowercased() })
        var written: Set<String> = []
        for pass in passes ?? [] {
            for input in (pass.bind ?? []).compactMap({ $0.name?.lowercased() }) + [pass.source?.lowercased()].compactMap({ $0 })
            where buffers[input] != nil && !written.contains(input) { names.insert(input) }
            if let target = pass.target?.lowercased() { written.insert(target) }
        }
        for swap in graphCommands where swap.swaps && (names.contains(swap.source) || names.contains(swap.target)) {
            names.formUnion([swap.source, swap.target])
        }
        return Dictionary(uniqueKeysWithValues: names.map { ($0, buffers[$0]?.scale ?? 1) })
    }
}

private struct EffectFilePass: Decodable {
    let material: String?
    let target: String?
    let bind: [EffectFileBinding]?
    let command: String?
    let source: String?
}

private struct EffectFileBinding: Decodable {
    let name: String?
    let index: Int?
}

private struct EffectFramebuffer: Decodable {
    let name: String?
    let scale: Double?
    let unique: Bool?
    let fit: Double?
    let format: String?
}

/// An intermediate texture declared by an effect.
struct SceneEffectBuffer: Equatable {
    var scale: Double = 1
    /// Fixed length of the longest side, independent of the layer's size.
    var fit: Double?
    var format: String?

    func size(forInput width: Int, _ height: Int) -> (width: Int, height: Int) {
        let factor = fit.map { $0 / Double(max(1, width, height)) } ?? 1 / max(1, scale)
        return (max(1, Int((Double(width) * factor).rounded())), max(1, Int((Double(height) * factor).rounded())))
    }
}

private struct ResolvedEffectMaterialPass {
    let materialPath: String
    let graphIndex: Int
    let targetName: String?
    let targetBuffer: SceneEffectBuffer
    let inputBindings: [Int: SceneShaderPassInput]
}

private struct MaterialPass: Decodable {
    let shader: String?
    let blending: String?
    /// One entry per slot; `null` keeps a slot empty.
    let textures: [String?]
    let constantshadervalues: [String: SceneJSONValue]?
    let combos: [String: SceneJSONValue]?

    var blendMode: BlendMode {
        switch blending?.lowercased() {
        case "additive", "add", "plus":
            return .plusLighter
        case "multiply":
            return .multiply
        case "screen":
            return .screen
        default:
            return .normal
        }
    }

    var lighting: SceneLayerLighting? {
        guard shader?.lowercased() == "genericimage4", (combos?["lighting"]?.doubleValue ?? 0) != 0 else { return nil }
        return SceneLayerLighting(
            roughness: Float(constantshadervalues?["roughness"]?.doubleValue ?? 0.7),
            metallic: Float(constantshadervalues?["metallic"]?.doubleValue ?? 0))
    }

    var runtimeBlendOperation: SceneShaderPassBlend {
        switch blending?.lowercased() {
        case "translucent":
            return .translucent
        case "additive", "add", "plus":
            return .additive
        case "multiply":
            return .multiply
        case "screen":
            return .screen
        default:
            return .opaque
        }
    }

    enum CodingKeys: String, CodingKey {
        case shader
        case blending
        case textures
        case constantshadervalues
        case combos
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shader = try container.decodeFlexibleString(forKey: .shader)
        blending = try container.decodeFlexibleString(forKey: .blending)
        textures = try container.decodeOptionalStringArray(forKey: .textures)
        constantshadervalues = try container.decodeLowercasedJSONDictionary(
            forKey: .constantshadervalues)
        combos = try container.decodeLowercasedJSONDictionary(forKey: .combos)
    }

    func double(_ keys: [String], fallback: Double) -> Double {
        lookup(keys)?.doubleValue ?? fallback
    }

    private func lookup(_ keys: [String]) -> SceneJSONValue? {
        let dictionaries = [constantshadervalues, combos]
        for dictionary in dictionaries {
            guard let dictionary else { continue }
            for key in keys {
                let normalized = key.lowercased()
                if let value = dictionary[normalized] {
                    return value
                }
                if let match = dictionary.first(where: { $0.key.contains(normalized) })?.value {
                    return match
                }
            }
        }
        return nil
    }
}

private struct ParticleFile: Decodable {
    let material: String?
    let animationmode: String?
    let maxcount: Int?
    let starttime: Double?
    let sequencemultiplier: Double?
    let flags: Int
    let controlPoints: [ParticleComponent]
    let emitters: [ParticleComponent]
    let initializers: [ParticleComponent]
    let operators: [ParticleComponent]
    let renderers: [ParticleComponent]
    let children: [ParticleComponent]

    enum CodingKeys: String, CodingKey {
        case material
        case animationmode
        case maxcount
        case starttime
        case sequencemultiplier
        case flags
        case controlpoint
        case emitter
        case initializer
        case operatorValue = "operator"
        case renderer
        case children
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        material = try container.decodeFlexibleString(forKey: .material)
        animationmode = try container.decodeFlexibleString(forKey: .animationmode)
        maxcount = try container.decodeFlexibleDouble(forKey: .maxcount).map { Int($0) }
        starttime = try container.decodeFlexibleDouble(forKey: .starttime)
        sequencemultiplier = try container.decodeFlexibleDouble(forKey: .sequencemultiplier)
        flags = try container.decodeFlexibleDouble(forKey: .flags).map { Int($0) } ?? 0
        controlPoints = try container.decodeComponentArray(forKey: .controlpoint)
        emitters = try container.decodeComponentArray(forKey: .emitter)
        initializers = try container.decodeComponentArray(forKey: .initializer)
        operators = try container.decodeComponentArray(forKey: .operatorValue)
        renderers = try container.decodeComponentArray(forKey: .renderer)
        children = try container.decodeComponentArray(forKey: .children)
    }
}

private struct ParticleComponent: Decodable {
    let values: [String: SceneJSONValue]

    var name: String {
        values["name"]?.flexibleString?.lowercased()
            ?? values["type"]?.flexibleString?.lowercased()
            ?? values["file"]?.flexibleString?.lowercased()
            ?? ""
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)
        var values: [String: SceneJSONValue] = [:]
        for key in container.allKeys {
            values[key.stringValue.lowercased()] = try container.decode(
                SceneJSONValue.self, forKey: key)
        }
        self.values = values
    }

    /// Exact-key accessors: "min" must not match "huemin" or "speedmin".
    func number(_ key: String, _ fallback: Double) -> Double {
        guard let value = values[key] else { return fallback }
        return value.doubleValue ?? value.vectorValue?.first ?? fallback
    }

    func vector(named key: String, fallback: [Double]) -> [Double] {
        values[key]?.vectorValue ?? fallback
    }

    /// Nil unless the component follows the sound.
    var audioResponse: SceneAudioResponse? {
        let mode = Int(number("audioprocessingmode", 0))
        guard mode != 0 else { return nil }
        return SceneAudioResponse(mode: mode,
            bounds: vector(named: "audioprocessingbounds", fallback: [0.8, 1]),
            exponent: number("audioprocessingexponent", 2),
            firstBand: Int(number("audioprocessingfrequencystart", 0)),
            lastBand: Int(number("audioprocessingfrequencyend", 1)))
    }

    func double(_ keys: [String], fallback: Double) -> Double {
        lookup(keys)?.doubleValue ?? fallback
    }

    func vector(_ keys: [String], fallback: [Double]) -> [Double] {
        lookup(keys)?.vectorValue ?? fallback
    }

    func optionalDouble(_ keys: [String]) -> Double? {
        lookup(keys)?.doubleValue
    }

    func optionalVector(_ keys: [String]) -> [Double]? {
        lookup(keys)?.vectorValue
    }

    func string(_ keys: [String]) -> String? {
        lookup(keys)?.flexibleString
    }

    func particleColor(_ keys: [String], fallback: ParticleColor) -> ParticleColor {
        guard let vector = lookup(keys)?.vectorValue, vector.count >= 3 else { return fallback }
        let divisor: Double = vector.prefix(3).contains { $0 > 1 } ? 255 : 1
        return ParticleColor(
            red: vector.value(at: 0, fallback: fallback.red) / divisor,
            green: vector.value(at: 1, fallback: fallback.green) / divisor,
            blue: vector.value(at: 2, fallback: fallback.blue) / divisor,
            alpha: vector.value(at: 3, fallback: fallback.alpha))
    }

    private func lookup(_ keys: [String]) -> SceneJSONValue? {
        for key in keys {
            let normalized = key.lowercased()
            if let value = values[normalized] {
                return value
            }
            if let match = values.first(where: { $0.key.contains(normalized) })?.value {
                return match
            }
        }
        return nil
    }
}

enum SceneJSONValue: Decodable {
    case string(String)
    case double(Double)
    case bool(Bool)
    case array([SceneJSONValue])
    case object([String: SceneJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([SceneJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: SceneJSONValue].self) {
            self = .object(value)
        } else {
            self = .null
        }
    }

    var flexibleString: String? {
        switch self {
        case .string(let value):
            return value
        case .double(let value):
            return value.cleanString
        case .bool(let value):
            return value ? "true" : "false"
        case .array(let values):
            let parts = values.compactMap(\.flexibleString)
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        case .object(let values):
            return values["value"]?.flexibleString
        case .null:
            return nil
        }
    }

    var doubleValue: Double? {
        switch self {
        case .double(let value):
            return value
        case .string(let value):
            return Double(value)
        case .bool(let value):
            return value ? 1 : 0
        case .array(let values):
            return values.compactMap(\.doubleValue).first
        case .object(let values):
            return values["value"]?.doubleValue
        case .null:
            return nil
        }
    }

    var boolValue: Bool? {
        switch self {
        case .bool(let value):
            return value
        case .double(let value):
            return value != 0
        case .string(let value):
            switch value.lowercased() {
            case "true", "yes", "1":
                return true
            case "false", "no", "0":
                return false
            default:
                return nil
            }
        case .object(let values):
            return values["value"]?.boolValue
        default:
            return nil
        }
    }

    var vectorValue: [Double]? {
        switch self {
        case .array(let values):
            let parsed = values.compactMap(\.doubleValue)
            return parsed.isEmpty ? nil : parsed
        case .string(let value):
            let parsed = parseVector(value, fallback: [])
            return parsed.isEmpty ? nil : parsed
        case .double(let value):
            return [value]
        case .object(let values):
            return values["value"]?.vectorValue
        default:
            return nil
        }
    }

    var objectValue: [String: SceneJSONValue]? {
        if case .object(let values) = self {
            return values
        }
        return nil
    }

    /// The key under which a script publishes this value; see `SceneScriptProgram`.
    var scriptBinding: String? {
        guard case .object(let values) = self else { return nil }
        return values[SceneScriptProgram.bindingKey]?.flexibleString
    }

    fileprivate var userPropertyName: String? {
        guard case .object(let values) = self else { return nil }
        return values["user"]?.flexibleString
    }

    var arrayValue: [SceneJSONValue]? {
        if case .array(let values) = self {
            return values
        }
        return nil
    }

    func sampledDouble(
        at time: TimeInterval,
        settings: SceneRenderDebugSettings? = nil
    ) -> Double? {
        if let key = scriptBinding, let output = settings?.scriptRuntime?.scriptOutput(key) { return output.doubleValue }
        if let userName = userPropertyName,
            let value = settings?.scriptRuntime?.propertyValue(named: userName)?.numberValue
        {
            return value
        }
        if let scripted = settings?.scriptRuntime?.scriptedDouble(from: self, at: time) {
            return scripted
        }
        return sampledVector(at: time, settings: settings)?.first ?? doubleValue
    }

    func sampledVector(
        at time: TimeInterval,
        settings: SceneRenderDebugSettings? = nil,
        fallback: [Double] = []
    ) -> [Double]? {
        let binding = scriptBinding
        if let binding, let output = settings?.scriptRuntime?.scriptOutput(binding) { return output.vectorValue }
        if let userName = userPropertyName,
            let propertyValue = settings?.scriptRuntime?.propertyValue(named: userName)
        {
            if let number = propertyValue.numberValue {
                return Array(repeating: number, count: max(1, vectorValue?.count ?? 1))
            }
            let vector = parseVector(propertyValue.textValue, fallback: [])
            if !vector.isEmpty {
                return vector
            }
        }
        if let scripted = settings?.scriptRuntime?.scriptedVector(from: self, at: time) {
            return scripted
        }
        switch self {
        case .object(let values):
            let base = values["value"]?.vectorValue ?? fallback
            guard let animation = values["animation"] else {
                let staticValue = values["value"]?.vectorValue ?? fallback
                return staticValue.isEmpty ? nil : staticValue
            }
            // A script that controls the animation supplies its own playhead.
            let playhead = binding.flatMap { settings?.scriptRuntime?.scriptOutput("@animation/" + $0)?.doubleValue }
            let waits = animation.objectValue?["options"]?.objectValue?["startpaused"]?.boolValue == true
            return sampleAnimationVector(animation, base: base, time: playhead ?? (waits ? 0 : time))
        default:
            return vectorValue ?? (fallback.isEmpty ? nil : fallback)
        }
    }
}

private struct SceneAnimationKeyframe {
    let frame: Double
    let value: Double
    let incomingSlope: Double?
    let outgoingSlope: Double?

    init(
        frame: Double,
        value: Double,
        incomingSlope: Double?,
        outgoingSlope: Double?
    ) {
        self.frame = frame
        self.value = value
        self.incomingSlope = incomingSlope
        self.outgoingSlope = outgoingSlope
    }

    init?(_ value: SceneJSONValue) {
        guard let object = value.objectValue,
            let frame = object["frame"]?.doubleValue,
            let sample = object["value"]?.doubleValue
        else {
            return nil
        }
        self.frame = frame
        self.value = sample
        incomingSlope = SceneAnimationKeyframe.tangentSlope(object["back"])
        outgoingSlope = SceneAnimationKeyframe.tangentSlope(object["front"])
    }

    private static func tangentSlope(_ value: SceneJSONValue?) -> Double? {
        guard let object = value?.objectValue else { return nil }
        if object["enabled"]?.boolValue == false {
            return nil
        }
        guard let x = object["x"]?.doubleValue,
            let y = object["y"]?.doubleValue,
            abs(x) > 0.0001
        else {
            return nil
        }
        return clamp(y / x, -10_000, 10_000)
    }
}

private struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        intValue = nil
    }

    init?(intValue: Int) {
        stringValue = "\(intValue)"
        self.intValue = intValue
    }
}

extension KeyedDecodingContainer {
    fileprivate func decodeFlexibleString(forKey key: Key) throws -> String? {
        try decodeIfPresent(SceneJSONValue.self, forKey: key)?.flexibleString
    }

    fileprivate func decodeFlexibleDouble(forKey key: Key) throws -> Double? {
        try decodeIfPresent(SceneJSONValue.self, forKey: key)?.doubleValue
    }

    fileprivate func decodeFlexibleBool(forKey key: Key) throws -> Bool? {
        try decodeIfPresent(SceneJSONValue.self, forKey: key)?.boolValue
    }

    fileprivate func decodeStringArray(forKey key: Key) throws -> [String] {
        guard let value = try decodeIfPresent(SceneJSONValue.self, forKey: key) else {
            return []
        }
        switch value {
        case .array(let values):
            return values.compactMap(\.flexibleString).filter { !$0.isEmpty }
        case .string(let string):
            return string.isEmpty ? [] : [string]
        case .object(let object):
            if let textures = object["textures"]?.vectorValue {
                return textures.map(\.cleanString)
            }
            return object.values.compactMap(\.flexibleString).filter { !$0.isEmpty }
        default:
            return []
        }
    }

    fileprivate func decodeOptionalStringArray(forKey key: Key) throws -> [String?] {
        guard let value = try decodeIfPresent(SceneJSONValue.self, forKey: key) else {
            return []
        }
        switch value {
        case .array(let values):
            return values.map { value in
                guard let string = value.flexibleString, !string.isEmpty else { return nil }
                return string
            }
        case .string(let string):
            return string.isEmpty ? [] : [string]
        default:
            return try decodeStringArray(forKey: key).map(Optional.some)
        }
    }

    fileprivate func decodeLowercasedJSONDictionary(forKey key: Key) throws
        -> [String: SceneJSONValue]?
    {
        guard let dictionary = try decodeIfPresent([String: SceneJSONValue].self, forKey: key)
        else {
            return nil
        }
        var normalized: [String: SceneJSONValue] = [:]
        for (originalKey, value) in dictionary {
            let lowercasedKey = originalKey.lowercased()
            if normalized[lowercasedKey] == nil || originalKey == lowercasedKey {
                normalized[lowercasedKey] = value
            }
        }
        return normalized
    }

    fileprivate func decodeComponentArray(forKey key: Key) throws -> [ParticleComponent] {
        if let values = try? decodeIfPresent([ParticleComponent].self, forKey: key) {
            return values
        }
        if let value = try? decodeIfPresent(ParticleComponent.self, forKey: key) {
            return [value]
        }
        return []
    }
}

extension Array where Element == ParticleComponent {
    /// Names are matched whole: "velocity" also occurs in "angularvelocityrandom".
    fileprivate func component(named name: String) -> ParticleComponent? {
        first { $0.name == name }
    }

    fileprivate func components(named name: String) -> [ParticleComponent] {
        filter { $0.name == name }
    }
}

extension SceneRenderLayer.Content {
    fileprivate var imageSize: CGSize? {
        switch self {
        case .image(let image):
            return image.size
        case .puppet(let puppet):
            return puppet.textureImage.size
        case .video, .text:
            return nil
        }
    }
}

private func parseVector(_ value: String?, fallback: [Double]) -> [Double] {
    guard let value else { return fallback }
    let parsed =
        value
        .split { $0 == " " || $0 == "\t" || $0 == "," }
        .compactMap { Double($0) }
    return parsed.isEmpty ? fallback : parsed
}

private func rotateScenePoint(_ point: CGPoint, radians: Double) -> CGPoint {
    guard radians != 0 else { return point }
    let cosValue = cos(radians)
    let sinValue = sin(radians)
    return CGPoint(
        x: CGFloat(Double(point.x) * cosValue - Double(point.y) * sinValue),
        y: CGFloat(Double(point.x) * sinValue + Double(point.y) * cosValue))
}

@MainActor
private func sampleAnimationVector(_ animation: SceneJSONValue, base: [Double], time: TimeInterval)
    -> [Double]?
{
    guard let animationObject = animation.objectValue else {
        return base.isEmpty ? nil : base
    }

    let options = animationObject["options"]?.objectValue
    let declaredLength = options?["length"]?.doubleValue ?? 0
    let framesPerSecond = max(0.001, options?["fps"]?.doubleValue ?? 30)
    let mode = options?["mode"]?.flexibleString?.lowercased()
        ?? (options?["wraploop"]?.boolValue == true ? "loop" : "single")
    let wrapsLoop = mode == "loop" && options?["wraploop"]?.boolValue == true
    let channelKeys = animationObject.keys
        .filter { $0.hasPrefix("c") && Int($0.dropFirst()) != nil }
        .sorted {
            Int($0.dropFirst()) ?? 0 < Int($1.dropFirst()) ?? 0
        }
    guard !channelKeys.isEmpty else {
        return base.isEmpty ? nil : base
    }

    let keyframesByChannel = channelKeys.map { key in
        (animationObject[key]?.arrayValue ?? []).compactMap { SceneAnimationKeyframe($0) }
            .sorted { $0.frame < $1.frame }
    }
    let inferredLength = keyframesByChannel.compactMap { $0.last?.frame }.max() ?? 0
    let totalLength = max(declaredLength, inferredLength)
    let playhead = sceneAnimationPlayhead(
        elapsed: time,
        framesPerSecond: framesPerSecond,
        length: totalLength,
        mode: mode)

    var result = base
    let relative = animationObject["relative"]?.boolValue ?? false
    for (index, keyframes) in keyframesByChannel.enumerated() {
        guard let sample = sampleAnimationChannel(
            keyframes,
            at: playhead,
            totalLength: totalLength,
            wrapsLoop: wrapsLoop)
        else { continue }
        let baseValue = base.value(at: index, fallback: 0)
        if result.count <= index {
            result.append(contentsOf: repeatElement(0, count: index - result.count + 1))
        }
        result[index] = relative ? baseValue + sample : sample
    }

    return result.isEmpty ? nil : result
}

func sceneAnimationPlayhead(
    elapsed: TimeInterval,
    framesPerSecond: Double,
    length: Double,
    mode: String
) -> Double {
    let frame = max(0, elapsed) * max(0.001, framesPerSecond)
    guard length > 0 else { return frame }
    switch mode.lowercased() {
    case "loop":
        return positiveRemainder(frame, length)
    case "mirror", "mirrored":
        let mirroredFrame = positiveRemainder(frame, length * 2)
        return mirroredFrame <= length ? mirroredFrame : length * 2 - mirroredFrame
    default:
        return clamp(frame, 0, length)
    }
}

@MainActor
private func sampleAnimationChannel(
    _ keyframes: [SceneAnimationKeyframe],
    at time: Double,
    totalLength: Double,
    wrapsLoop: Bool
) -> Double?
{
    guard let first = keyframes.first else { return nil }
    guard keyframes.count > 1 else { return first.value }
    if time <= first.frame {
        guard wrapsLoop, totalLength > 0, let last = keyframes.last else {
            return first.value
        }
        return sampleAnimationSegment(
            previous: SceneAnimationKeyframe(
                frame: last.frame - totalLength,
                value: last.value,
                incomingSlope: last.incomingSlope,
                outgoingSlope: last.outgoingSlope),
            next: first,
            at: time)
    }

    for index in 1..<keyframes.count {
        let previous = keyframes[index - 1]
        let next = keyframes[index]
        if time <= next.frame {
            return sampleAnimationSegment(previous: previous, next: next, at: time)
        }
    }

    if wrapsLoop, totalLength > 0, let last = keyframes.last {
        let wrappedFirst = SceneAnimationKeyframe(
            frame: first.frame + totalLength,
            value: first.value,
            incomingSlope: first.incomingSlope,
            outgoingSlope: first.outgoingSlope)
        return sampleAnimationSegment(previous: last, next: wrappedFirst, at: time)
    }
    return keyframes.last?.value
}

private func sampleAnimationSegment(
    previous: SceneAnimationKeyframe,
    next: SceneAnimationKeyframe,
    at time: Double
) -> Double {
    let duration = max(0.0001, next.frame - previous.frame)
    let progress = (time - previous.frame) / duration
    let linearSlope = (next.value - previous.value) / duration
    let outgoingSlope = previous.outgoingSlope ?? linearSlope
    let incomingSlope = next.incomingSlope ?? linearSlope
    return cubicHermite(
        start: previous.value,
        end: next.value,
        startSlope: outgoingSlope,
        endSlope: incomingSlope,
        duration: duration,
        progress: progress)
}

private func cubicHermite(
    start: Double,
    end: Double,
    startSlope: Double,
    endSlope: Double,
    duration: Double,
    progress: Double
) -> Double {
    let t = clamp(progress, 0, 1)
    let t2 = t * t
    let t3 = t2 * t
    let h00 = 2 * t3 - 3 * t2 + 1
    let h10 = t3 - 2 * t2 + t
    let h01 = -2 * t3 + 3 * t2
    let h11 = t3 - t2
    return h00 * start + h10 * startSlope * duration + h01 * end + h11 * endSlope * duration
}

private func lerp(_ start: Double, _ end: Double, _ amount: Double) -> Double {
    start + (end - start) * max(0, min(1, amount))
}

func clamp(_ value: Double, _ lower: Double, _ upper: Double) -> Double {
    min(max(value, lower), upper)
}

func unitRandom(_ seed: Double) -> Double {
    let value = sin(seed * 12.9898) * 43_758.5453
    return value - floor(value)
}

private func positiveRemainder(_ value: Double, _ divisor: Double) -> Double {
    guard divisor > 0 else { return 0 }
    let remainder = value.truncatingRemainder(dividingBy: divisor)
    return remainder < 0 ? remainder + divisor : remainder
}

private func wrappedOffset(speed: Double, time: TimeInterval, length: Double) -> Double {
    guard length > 1 else { return 0 }
    return positiveRemainder(speed * time + length / 2, length) - length / 2
}

private func sceneRotationRadians(_ value: Double) -> Double {
    abs(value) > .pi * 2 ? value * .pi / 180 : value
}

extension String {
    fileprivate var stableHash: Int {
        unicodeScalars.reduce(2_166_136_261) { hash, scalar in
            (hash ^ Int(scalar.value)) &* 16_777_619
        }
    }
}

extension Double {
    fileprivate var cleanString: String {
        rounded() == self ? String(Int(self)) : String(self)
    }
}

extension ClosedRange where Bound == Double {
    fileprivate var normalized: ClosedRange<Double> {
        lowerBound <= upperBound ? self : upperBound...lowerBound
    }
}

extension Array where Element == Double {
    func value(at index: Int, fallback: Double) -> Double {
        indices.contains(index) ? self[index] : fallback
    }

    fileprivate var firstPositive: Double? {
        first { $0 > 0 }
    }
}

extension ArraySlice where Element == Double {
    fileprivate var firstPositive: Double? {
        first { $0 > 0 }
    }
}
