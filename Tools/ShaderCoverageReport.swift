import Foundation

struct CoverageRecord: Encodable {
    let project: String
    let material: String
    let passIndex: Int
    let shader: String
    let fragmentPath: String?
    let vertexPath: String?
    let status: String
    let diagnostics: [String]
}

private enum CoverageStatus: String {
    case missingSources = "missing_sources"
    case missingHeader = "missing_header"
    case varyingMismatch = "varying_mismatch"
    case preprocessOK = "preprocess_ok"
}

private struct ShaderPair {
    let fragment: URL?
    let vertex: URL?
}

private struct ShaderIndex {
    let exact: [String: ShaderPair]
    let basename: [String: ShaderPair]
}

private let fileManager = FileManager.default
private let includeRegex = try! NSRegularExpression(pattern: #"(?m)^\s*#include\s+["<]([^">]+)[">]"#)
private let varyingRegex = try! NSRegularExpression(pattern: #"(?m)^\s*varying\s+(?:(?:lowp|mediump|highp)\s+)?([A-Za-z_][A-Za-z0-9_]*)\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*\[(\d+)\])?\s*;"#)
private let builtinHeaderNames: Set<String> = [
    "common",
    "common.h",
    "common_blending",
    "common_blending.h",
    "common_blur",
    "common_blur.h",
    "common_composite",
    "common_composite.h",
    "common_fog",
    "common_fog.h",
    "common_foliage",
    "common_foliage.h",
    "common_fragment",
    "common_fragment.h",
    "common_particles",
    "common_particles.h",
    "common_pbr",
    "common_pbr.h",
    "common_pbr_2",
    "common_pbr_2.h",
    "common_perspective",
    "common_perspective.h",
    "common_vertex",
    "common_vertex.h",
]
private let builtinGenericImageVertexShader = """
attribute vec3 a_Position;
attribute vec2 a_TexCoord;
varying vec2 v_TexCoord;
uniform mat4 g_ModelViewProjectionMatrix;

void main() {
    v_TexCoord = a_TexCoord;
    gl_Position = g_ModelViewProjectionMatrix * vec4(a_Position, 1.0);
}
"""
private let builtinGenericImageFragmentShader = """
varying vec2 v_TexCoord;
uniform sampler2D g_Texture0;

void main() {
    gl_FragColor = texture2D(g_Texture0, v_TexCoord);
}
"""

let arguments = CommandLine.arguments.dropFirst()
let examplesRoot = URL(fileURLWithPath: arguments.first ?? "examples", isDirectory: true)
let additionalAssetRoots = discoverAssetRoots(startingAt: examplesRoot.deletingLastPathComponent())

guard fileManager.fileExists(atPath: examplesRoot.path) else {
    fputs("Examples directory not found: \(examplesRoot.path)\n", stderr)
    exit(1)
}

let projectDirectories = (try? fileManager.contentsOfDirectory(
    at: examplesRoot,
    includingPropertiesForKeys: [.isDirectoryKey],
    options: [.skipsHiddenFiles]))?
    .filter { url in
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
            && url.lastPathComponent != "linux-wallpaperengine"
    }
    .sorted { $0.lastPathComponent < $1.lastPathComponent } ?? []

var records: [CoverageRecord] = []

for projectURL in projectDirectories {
    let projectName = projectURL.lastPathComponent
    let materialRoot = projectURL.appendingPathComponent("materials", isDirectory: true)
    guard fileManager.fileExists(atPath: materialRoot.path) else { continue }

    let shaderIndex = buildShaderIndex(projectRoot: projectURL, additionalAssetRoots: additionalAssetRoots)
    let materialFiles = recursiveFiles(root: materialRoot, suffix: ".json")

    for materialURL in materialFiles {
        let materialRelativePath = relativePath(materialURL, from: projectURL)
        guard let data = try? Data(contentsOf: materialURL),
            let jsonObject = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let passes = jsonObject["passes"] as? [[String: Any]]
        else {
            continue
        }

        for (passIndex, pass) in passes.enumerated() {
            guard let shader = pass["shader"] as? String, !shader.isEmpty else { continue }
            let pair = resolveShaderPair(shader: shader, index: shaderIndex)
            let builtinSources = builtinShaderSources(shader: shader)
            let fragmentSource = builtinSources?.fragment
                ?? pair.fragment.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            let vertexSource = builtinSources?.vertex
                ?? pair.vertex.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
            var diagnostics: [String] = []

            let status: CoverageStatus
            if fragmentSource == nil || vertexSource == nil {
                status = .missingSources
                if fragmentSource == nil { diagnostics.append("missing fragment source") }
                if vertexSource == nil { diagnostics.append("missing vertex source") }
            } else {
                if let fragmentURL = pair.fragment {
                    diagnostics.append(contentsOf: missingIncludes(for: fragmentSource ?? "", shaderURL: fragmentURL, projectRoot: projectURL))
                }
                if let vertexURL = pair.vertex {
                    diagnostics.append(contentsOf: missingIncludes(for: vertexSource ?? "", shaderURL: vertexURL, projectRoot: projectURL))
                }
                if !diagnostics.isEmpty {
                    status = .missingHeader
                } else {
                    let varyingIssues = varyingDiagnostics(vertexSource: vertexSource ?? "", fragmentSource: fragmentSource ?? "")
                    diagnostics.append(contentsOf: varyingIssues)
                    status = varyingIssues.isEmpty ? .preprocessOK : .varyingMismatch
                }
            }

            records.append(
                CoverageRecord(
                    project: projectName,
                    material: materialRelativePath,
                    passIndex: passIndex,
                    shader: shader,
                    fragmentPath: pair.fragment.map { relativePath($0, from: projectURL) }
                        ?? builtinSources?.fragmentPath,
                    vertexPath: pair.vertex.map { relativePath($0, from: projectURL) }
                        ?? builtinSources?.vertexPath,
                    status: status.rawValue,
                    diagnostics: diagnostics.sorted()))
        }
    }
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
let data = try encoder.encode(records)
print(String(decoding: data, as: UTF8.self))

let summary = Dictionary(grouping: records, by: \.status)
    .mapValues(\.count)
    .sorted { $0.key < $1.key }
print("SUMMARY")
for (status, count) in summary {
    print("\(status): \(count)")
}

private func buildShaderIndex(projectRoot: URL, additionalAssetRoots: [URL]) -> ShaderIndex {
    let shaderRoot = projectRoot.appendingPathComponent("shaders", isDirectory: true)
    var shaderFiles = recursiveFiles(root: shaderRoot, suffixes: [".frag", ".vert"])
    for assetRoot in additionalAssetRoots {
        shaderFiles.append(contentsOf: recursiveFiles(root: assetRoot.appendingPathComponent("shaders", isDirectory: true), suffixes: [".frag", ".vert"]))
    }
    var exactFragment: [String: URL] = [:]
    var exactVertex: [String: URL] = [:]
    var basenameFragment: [String: URL] = [:]
    var basenameVertex: [String: URL] = [:]

    for fileURL in shaderFiles {
        let relative = normalize(relativePath(fileURL, from: projectRoot))
        let baseWithoutExtension = normalize((relative as NSString).deletingPathExtension)
        let basename = normalize(fileURL.deletingPathExtension().lastPathComponent)
        if fileURL.pathExtension.lowercased() == "frag" {
            exactFragment[baseWithoutExtension] = fileURL
            basenameFragment[basename] = basenameFragment[basename] ?? fileURL
        } else if fileURL.pathExtension.lowercased() == "vert" {
            exactVertex[baseWithoutExtension] = fileURL
            basenameVertex[basename] = basenameVertex[basename] ?? fileURL
        }
    }

    var exact: [String: ShaderPair] = [:]
    for key in Set(exactFragment.keys).union(exactVertex.keys) {
        exact[key] = ShaderPair(fragment: exactFragment[key], vertex: exactVertex[key])
    }

    var basename: [String: ShaderPair] = [:]
    for key in Set(basenameFragment.keys).union(basenameVertex.keys) {
        basename[key] = ShaderPair(fragment: basenameFragment[key], vertex: basenameVertex[key])
    }

    return ShaderIndex(exact: exact, basename: basename)
}

private func discoverAssetRoots(startingAt startURL: URL) -> [URL] {
    var roots: [URL] = []
    var seen = Set<String>()
    var current = startURL.standardizedFileURL

    func appendIfAssetRoot(_ candidate: URL) {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return
        }
        let headerURL = candidate.appendingPathComponent("shaders", isDirectory: true).appendingPathComponent("common.h")
        guard fileManager.fileExists(atPath: headerURL.path) else {
            return
        }
        let canonicalPath = candidate.resolvingSymlinksInPath().standardizedFileURL.path
        guard seen.insert(canonicalPath).inserted else { return }
        roots.append(candidate)
    }

    func appendNestedAssetRoots(under parent: URL) {
        guard let children = try? fileManager.contentsOfDirectory(
            at: parent,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])
        else {
            return
        }

        for child in children {
            appendIfAssetRoot(child.appendingPathComponent("assets", isDirectory: true))
            if let grandchildren = try? fileManager.contentsOfDirectory(
                at: child,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles])
            {
                for grandchild in grandchildren {
                    appendIfAssetRoot(grandchild.appendingPathComponent("assets", isDirectory: true))
                }
            }
        }
    }

    while true {
        appendIfAssetRoot(current.appendingPathComponent("assets", isDirectory: true))
        appendNestedAssetRoots(under: current)

        let parent = current.deletingLastPathComponent().standardizedFileURL
        if parent.path == current.path {
            break
        }
        current = parent
    }

    return roots
}

private func resolveShaderPair(shader: String, index: ShaderIndex) -> ShaderPair {
    let normalized = normalize(shader)
    let normalizedWithShadersPrefix = normalize(normalized.hasPrefix("shaders/") ? normalized : "shaders/\(normalized)")
    let stripped = normalize((normalizedWithShadersPrefix as NSString).deletingPathExtension)
    let basename = normalize((shader as NSString).lastPathComponent)

    if let pair = index.exact[stripped] {
        return pair
    }
    let strippedWithoutShadersPrefix = normalize(stripped.replacingOccurrences(of: "shaders/", with: ""))
    if let pair = index.exact[strippedWithoutShadersPrefix] {
        return pair
    }
    return index.basename[basename] ?? ShaderPair(fragment: nil, vertex: nil)
}

private func builtinShaderSources(shader: String) -> (fragment: String, vertex: String, fragmentPath: String, vertexPath: String)? {
    let normalized = normalize((shader as NSString).deletingPathExtension)
    switch normalized {
    case "generic4", "genericimage2", "genericimage4", "genericparticle", "shaders/generic4", "shaders/genericimage2", "shaders/genericimage4", "shaders/genericparticle":
        let shaderName = normalized.hasPrefix("shaders/") ? String(normalized.dropFirst("shaders/".count)) : normalized
        return (
            fragment: builtinGenericImageFragmentShader,
            vertex: builtinGenericImageVertexShader,
            fragmentPath: "__builtin__/shaders/\(shaderName).frag",
            vertexPath: "__builtin__/shaders/\(shaderName).vert")
    default:
        return nil
    }
}

private func missingIncludes(for source: String, shaderURL: URL, projectRoot: URL) -> [String] {
    let nsSource = source as NSString
    let matches = includeRegex.matches(in: source, range: NSRange(location: 0, length: nsSource.length))
    return matches.compactMap { match in
        guard match.numberOfRanges > 1 else { return nil }
        let includeName = nsSource.substring(with: match.range(at: 1))
        if isBuiltinInclude(includeName) {
            return nil
        }
        return resolveInclude(includeName, shaderURL: shaderURL, projectRoot: projectRoot) == nil
            ? "missing include: \(includeName)"
            : nil
    }
}

private func isBuiltinInclude(_ includeName: String) -> Bool {
    let normalized = normalize(includeName)
    let base = normalize((normalized as NSString).deletingPathExtension)
    return builtinHeaderNames.contains(normalized) || builtinHeaderNames.contains(base)
}

private func resolveInclude(_ includeName: String, shaderURL: URL, projectRoot: URL) -> URL? {
    let normalizedInclude = normalize(includeName)
    let shaderDirectory = shaderURL.deletingLastPathComponent()
    let candidates = [
        shaderDirectory.appendingPathComponent(normalizedInclude),
        projectRoot.appendingPathComponent(normalizedInclude),
        projectRoot.appendingPathComponent("shaders").appendingPathComponent(normalizedInclude),
        shaderDirectory.appendingPathComponent("\((normalizedInclude as NSString).deletingPathExtension).glsl"),
        projectRoot.appendingPathComponent("shaders").appendingPathComponent("\((normalizedInclude as NSString).deletingPathExtension).glsl"),
    ]
    return candidates.first { fileManager.fileExists(atPath: $0.path) }
}

private func varyingDiagnostics(vertexSource: String, fragmentSource: String) -> [String] {
    let vertexVaryings = parseVaryings(vertexSource)
    let fragmentVaryings = parseVaryings(fragmentSource)
    var diagnostics: [String] = []

    for (name, fragmentType) in fragmentVaryings {
        guard isReferenced(name: name, in: fragmentSource) else { continue }
        guard let vertexType = vertexVaryings[name] else {
            diagnostics.append("varying mismatch: fragment expects \(name) but vertex stage does not emit it")
            continue
        }
        if vertexType != fragmentType {
            diagnostics.append("varying mismatch: \(name) differs between vertex and fragment stages")
        }
    }

    return diagnostics
}

private func isReferenced(name: String, in source: String) -> Bool {
    guard let regex = try? NSRegularExpression(pattern: #"\b"# + NSRegularExpression.escapedPattern(for: name) + #"\b"#) else {
        return true
    }
    let matches = regex.matches(in: source, range: NSRange(location: 0, length: (source as NSString).length))
    return matches.count > 1
}

private func parseVaryings(_ source: String) -> [String: String] {
    let nsSource = source as NSString
    let matches = varyingRegex.matches(in: source, range: NSRange(location: 0, length: nsSource.length))
    var varyings: [String: String] = [:]
    for match in matches where match.numberOfRanges > 2 {
        let typeName = nsSource.substring(with: match.range(at: 1))
        let name = nsSource.substring(with: match.range(at: 2))
        let arraySuffix: String
        if match.numberOfRanges > 3, match.range(at: 3).location != NSNotFound {
            arraySuffix = "[\(nsSource.substring(with: match.range(at: 3)))]"
        } else {
            arraySuffix = ""
        }
        varyings[name] = typeName + arraySuffix
    }
    return varyings
}

private func recursiveFiles(root: URL, suffix: String) -> [URL] {
    recursiveFiles(root: root, suffixes: [suffix])
}

private func recursiveFiles(root: URL, suffixes: [String]) -> [URL] {
    guard let enumerator = fileManager.enumerator(
        at: root,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles])
    else {
        return []
    }
    return enumerator.compactMap { $0 as? URL }
        .filter { url in
            let lower = url.lastPathComponent.lowercased()
            return suffixes.contains { lower.hasSuffix($0) }
        }
        .sorted { $0.path < $1.path }
}

private func relativePath(_ url: URL, from root: URL) -> String {
    let path = url.path
    let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
    if path.hasPrefix(rootPath) {
        return String(path.dropFirst(rootPath.count))
    }
    return path
}

private func normalize(_ path: String) -> String {
    path.replacingOccurrences(of: "\\", with: "/")
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        .lowercased()
}