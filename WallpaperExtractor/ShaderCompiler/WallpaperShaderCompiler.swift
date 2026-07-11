import CryptoKit
import Foundation

nonisolated enum WallpaperShaderStage: String, Codable, Sendable {
    case vertex
    case fragment
    case compute
    case geometry
}

nonisolated struct WallpaperShaderCompileRequest: Codable, Sendable {
    var stage: WallpaperShaderStage
    var source: String
    var sourcePath: String
    var entryPoint: String
    var comboValues: [String: Int]
    var includeSources: [String: String]
}

nonisolated struct WallpaperShaderReflection: Codable, Hashable, Sendable {
    var buffers: [String: Int]
    var textures: [String: Int]
    var samplers: [String: Int]
    var stageInputs: [String: Int]
    var stageOutputs: [String: Int]
}

nonisolated struct WallpaperShaderCompileResult: Codable, Sendable {
    var metalSource: String
    var entryPoint: String
    var reflection: WallpaperShaderReflection
    var diagnostics: [String]
    var cacheKey: String
}

nonisolated enum WallpaperShaderCompilerError: LocalizedError {
    case includeCycle(String)
    case missingInclude(String)
    case compilerUnavailable
    case rejected(String)
    case malformedResponse

    var errorDescription: String? {
        switch self {
        case .includeCycle(let path): return "Shader include cycle at \(path)."
        case .missingInclude(let path): return "Shader include \(path) was not found."
        case .compilerUnavailable: return "The isolated shader compiler service is unavailable."
        case .rejected(let message): return "Shader conversion failed: \(message)"
        case .malformedResponse: return "The shader compiler returned an invalid response."
        }
    }
}

nonisolated struct WallpaperShaderPreprocessor: Sendable {
    func preprocess(_ request: WallpaperShaderCompileRequest) throws -> String {
        var visited = Set<String>()
        var output = try expandIncludes(
            source: request.source,
            sourcePath: request.sourcePath,
            includes: request.includeSources,
            visited: &visited)

        let defines = request.comboValues
            .sorted { $0.key < $1.key }
            .map { "#define \($0.key) \($0.value)" }
            .joined(separator: "\n")
        output = defines + "\n" + output
        output = modernizeLegacySyntax(output, stage: request.stage)
        return output
    }

    private func expandIncludes(
        source: String,
        sourcePath: String,
        includes: [String: String],
        visited: inout Set<String>
    ) throws -> String {
        let key = normalize(sourcePath)
        guard visited.insert(key).inserted else {
            throw WallpaperShaderCompilerError.includeCycle(sourcePath)
        }
        defer { visited.remove(key) }

        var lines: [String] = []
        for line in source.components(separatedBy: .newlines) {
            guard let include = includeName(from: line) else {
                lines.append(line)
                continue
            }
            let normalized = normalize(include)
            guard let includeSource = includes[normalized]
                ?? includes.first(where: { normalize($0.key) == normalized })?.value
            else {
                throw WallpaperShaderCompilerError.missingInclude(include)
            }
            lines.append("// begin include: \(include)")
            lines.append(try expandIncludes(
                source: includeSource,
                sourcePath: include,
                includes: includes,
                visited: &visited))
            lines.append("// end include: \(include)")
        }
        return lines.joined(separator: "\n")
    }

    private func modernizeLegacySyntax(_ source: String, stage: WallpaperShaderStage) -> String {
        var result = source
            .replacingOccurrences(of: "texSample2D", with: "texture")
            .replacingOccurrences(of: "texture2D", with: "texture")
            .replacingOccurrences(of: "CAST2", with: "vec2")
            .replacingOccurrences(of: "CAST3", with: "vec3")
            .replacingOccurrences(of: "CAST4", with: "vec4")

        switch stage {
        case .vertex:
            result = result.replacingOccurrences(
                of: #"(?m)^\s*attribute\s+"#,
                with: "in ",
                options: .regularExpression)
            result = result.replacingOccurrences(
                of: #"(?m)^\s*varying\s+"#,
                with: "out ",
                options: .regularExpression)
        case .fragment:
            result = result.replacingOccurrences(
                of: #"(?m)^\s*varying\s+"#,
                with: "in ",
                options: .regularExpression)
            if result.contains("gl_FragColor") {
                result = "layout(location = 0) out vec4 wallpaperSiliconFragmentColor;\n"
                    + result.replacingOccurrences(
                        of: "gl_FragColor", with: "wallpaperSiliconFragmentColor")
            }
        case .compute, .geometry:
            break
        }
        if !result.contains("#version") {
            result = "#version 450\n" + result
        }
        return result
    }

    private func includeName(from line: String) -> String? {
        guard let range = line.range(
            of: #"^\s*#include\s+[\"<]([^\">]+)[\">]"#,
            options: .regularExpression)
        else { return nil }
        let directive = String(line[range])
        guard let start = directive.firstIndex(where: { $0 == "\"" || $0 == "<" }),
            let end = directive[directive.index(after: start)...]
                .firstIndex(where: { $0 == "\"" || $0 == ">" })
        else { return nil }
        return String(directive[directive.index(after: start)..<end])
    }

    private func normalize(_ path: String) -> String {
        path.replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            .lowercased()
    }
}

@objc private protocol WallpaperShaderCompilerXPCProtocol {
    nonisolated func compile(requestData: Data, reply: @escaping (Data?, String?) -> Void)
    nonisolated func cancel(requestID: String)
}

private nonisolated final class XPCCompileCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false

    func runOnce(_ operation: () -> Void) {
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        lock.unlock()
        operation()
    }
}

actor WallpaperShaderCompilerClient {
    static let shared = WallpaperShaderCompilerClient()

    private let preprocessor = WallpaperShaderPreprocessor()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    func compile(_ request: WallpaperShaderCompileRequest) async throws
        -> WallpaperShaderCompileResult
    {
        var normalizedRequest = request
        normalizedRequest.source = try preprocessor.preprocess(request)
        let cacheKey = makeCacheKey(normalizedRequest)
        if let cached = try? loadCached(cacheKey: cacheKey) { return cached }

        let result = try await compileThroughService(normalizedRequest)
        var cachedResult = result
        cachedResult.cacheKey = cacheKey
        try? saveCached(cachedResult)
        return cachedResult
    }

    private func compileThroughService(_ request: WallpaperShaderCompileRequest) async throws
        -> WallpaperShaderCompileResult
    {
        let requestData = try encoder.encode(request)
        let decoder = JSONDecoder()
        return try await withCheckedThrowingContinuation { continuation in
            let completion = XPCCompileCompletion()
            let connection = NSXPCConnection(
                serviceName: "com.trinitycodes.WallpaperSilicon.ShaderCompiler")
            connection.remoteObjectInterface = NSXPCInterface(
                with: WallpaperShaderCompilerXPCProtocol.self)
            connection.interruptionHandler = {
                completion.runOnce {
                    continuation.resume(throwing: WallpaperShaderCompilerError.compilerUnavailable)
                }
            }
            connection.invalidationHandler = {}
            connection.resume()
            guard let proxy = connection.remoteObjectProxyWithErrorHandler({ error in
                completion.runOnce {
                    continuation.resume(throwing: WallpaperShaderCompilerError.rejected(error.localizedDescription))
                }
                connection.invalidate()
            }) as? WallpaperShaderCompilerXPCProtocol else {
                connection.invalidate()
                completion.runOnce {
                    continuation.resume(throwing: WallpaperShaderCompilerError.compilerUnavailable)
                }
                return
            }
            proxy.compile(requestData: requestData) { data, errorMessage in
                defer { connection.invalidate() }
                completion.runOnce {
                    if let errorMessage {
                        continuation.resume(throwing: WallpaperShaderCompilerError.rejected(errorMessage))
                    } else if let data,
                        let result = try? decoder.decode(WallpaperShaderCompileResult.self, from: data)
                    {
                        continuation.resume(returning: result)
                    } else {
                        continuation.resume(throwing: WallpaperShaderCompilerError.malformedResponse)
                    }
                }
            }
        }
    }

    private func makeCacheKey(_ request: WallpaperShaderCompileRequest) -> String {
        let data = (try? encoder.encode(request)) ?? Data(request.source.utf8)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func cacheURL(for key: String) throws -> URL {
        let root = try WallpaperLibraryStore.applicationSupportRoot()
            .appendingPathComponent("Compiled/Shaders", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root.appendingPathComponent(key).appendingPathExtension("json")
    }

    private func loadCached(cacheKey: String) throws -> WallpaperShaderCompileResult {
        let data = try Data(contentsOf: cacheURL(for: cacheKey), options: .mappedIfSafe)
        return try decoder.decode(WallpaperShaderCompileResult.self, from: data)
    }

    private func saveCached(_ result: WallpaperShaderCompileResult) throws {
        let data = try encoder.encode(result)
        try data.write(to: cacheURL(for: result.cacheKey), options: .atomic)
    }
}
