import Foundation

#if os(macOS)
import Darwin
#endif

// Structs matching WallpaperShaderCompiler.swift
enum WallpaperShaderStage: String, Codable {
    case vertex
    case fragment
    case compute
    case geometry
}

struct WallpaperShaderCompileRequest: Codable {
    var stage: WallpaperShaderStage
    var source: String
    var sourcePath: String
    var entryPoint: String
    var comboValues: [String: Int]
    var includeSources: [String: String]
}

struct WallpaperShaderReflection: Codable {
    var buffers: [String: Int]
    var textures: [String: Int]
    var samplers: [String: Int]
    var stageInputs: [String: Int]
    var stageOutputs: [String: Int]
}

struct WallpaperShaderCompileResult: Codable {
    var metalSource: String
    var entryPoint: String
    var reflection: WallpaperShaderReflection
    var diagnostics: [String]
    var cacheKey: String
}

struct SpirvCrossReflection: Codable {
    struct BindingItem: Codable {
        let name: String
        let binding: Int
    }
    struct LocationItem: Codable {
        let name: String
        let location: Int
    }
    let ubos: [BindingItem]?
    let ssbos: [BindingItem]?
    let textures: [BindingItem]?
    let separate_images: [BindingItem]?
    let separate_samplers: [BindingItem]?
    let inputs: [LocationItem]?
    let outputs: [LocationItem]?
}

// 1. Constrain process resource limits for isolation
func applyResourceLimits() {
    #if os(macOS)
    // 5 seconds CPU time limit
    var cpuLimit = rlimit()
    cpuLimit.rlim_cur = 5
    cpuLimit.rlim_max = 5
    setrlimit(RLIMIT_CPU, &cpuLimit)

    var addressSpaceLimit = rlimit()
    addressSpaceLimit.rlim_cur = 512 * 1_024 * 1_024
    addressSpaceLimit.rlim_max = 512 * 1_024 * 1_024
    setrlimit(RLIMIT_AS, &addressSpaceLimit)

    var fileSizeLimit = rlimit()
    fileSizeLimit.rlim_cur = 64 * 1_024 * 1_024
    fileSizeLimit.rlim_max = 64 * 1_024 * 1_024
    setrlimit(RLIMIT_FSIZE, &fileSizeLimit)
    #endif
}

func performCompilation(_ request: WallpaperShaderCompileRequest) throws -> WallpaperShaderCompileResult {
    let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    let glslangURL = exeDir.appendingPathComponent("bin/glslang")
    let spirvCrossURL = exeDir.appendingPathComponent("bin/spirv-cross")
    
    guard FileManager.default.fileExists(atPath: glslangURL.path),
          FileManager.default.fileExists(atPath: spirvCrossURL.path) else {
        throw NSError(domain: "ShaderCompiler", code: 1, userInfo: [NSLocalizedDescriptionKey: "Compiler tools not found next to executable."])
    }

    let fileManager = FileManager.default
    let tempDir = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer {
        try? fileManager.removeItem(at: tempDir)
    }

    let ext: String
    switch request.stage {
    case .vertex: ext = "vert"
    case .fragment: ext = "frag"
    case .compute: ext = "comp"
    case .geometry: ext = "geom"
    }

    let inputGLSLURL = tempDir.appendingPathComponent("shader.\(ext)")
    let outputSPVURL = tempDir.appendingPathComponent("shader.spv")
    let outputMSLURL = tempDir.appendingPathComponent("shader.msl")
    let outputJSONURL = tempDir.appendingPathComponent("shader.json")

    try request.source.write(to: inputGLSLURL, atomically: true, encoding: .utf8)

    // 1. Run glslang — use OpenGL SPIR-V mode (-G) because Wallpaper Engine shaders
    //    use bare uniforms (not in blocks) which Vulkan mode (-V) rejects.
    //    Auto-map locations and bindings since OpenGL GLSL doesn't require explicit qualifiers.
    let glslangArgs = [
        "-G", "-S", ext, "-e", request.entryPoint,
        "--auto-map-locations", "--auto-map-bindings",
        inputGLSLURL.path, "-o", outputSPVURL.path,
    ]
    let glslangDiagnostics: String
    do {
        glslangDiagnostics = try runSubprocess(
            url: glslangURL, arguments: glslangArgs, timeout: 5.0)
    } catch {
        let diagnostic = error.localizedDescription
        let context = sourceContext(for: diagnostic, source: request.source)
        throw NSError(
            domain: "ShaderCompiler",
            code: (error as NSError).code,
            userInfo: [NSLocalizedDescriptionKey: diagnostic + context])
    }

    // 2. Run spirv-cross for MSL
    let spirvCrossMSLArgs = [outputSPVURL.path, "--msl", "--output", outputMSLURL.path]
    _ = try runSubprocess(url: spirvCrossURL, arguments: spirvCrossMSLArgs, timeout: 5.0)

    // 3. Run spirv-cross for reflection
    let spirvCrossReflectArgs = [outputSPVURL.path, "--reflect", "--output", outputJSONURL.path]
    _ = try runSubprocess(url: spirvCrossURL, arguments: spirvCrossReflectArgs, timeout: 5.0)

    // Read results
    let mslSource = try String(contentsOf: outputMSLURL, encoding: .utf8)
    let reflectData = try Data(contentsOf: outputJSONURL)
    let crossReflect = try JSONDecoder().decode(SpirvCrossReflection.self, from: reflectData)

    var reflection = WallpaperShaderReflection(buffers: [:], textures: [:], samplers: [:], stageInputs: [:], stageOutputs: [:])
    crossReflect.ubos?.forEach { reflection.buffers[$0.name] = $0.binding }
    crossReflect.ssbos?.forEach { reflection.buffers[$0.name] = $0.binding }
    crossReflect.textures?.forEach { reflection.textures[$0.name] = $0.binding }
    crossReflect.separate_images?.forEach { reflection.textures[$0.name] = $0.binding }
    crossReflect.separate_samplers?.forEach { reflection.samplers[$0.name] = $0.binding }
    crossReflect.inputs?.forEach { reflection.stageInputs[$0.name] = $0.location }
    crossReflect.outputs?.forEach { reflection.stageOutputs[$0.name] = $0.location }

    var diagLines = glslangDiagnostics.components(separatedBy: .newlines)
    if diagLines.first?.hasSuffix("shader.\(ext)") == true {
        diagLines.removeFirst()
    }

    return WallpaperShaderCompileResult(
        metalSource: mslSource,
        entryPoint: request.entryPoint,
        reflection: reflection,
        diagnostics: diagLines.filter { !$0.isEmpty },
        cacheKey: ""
    )
}

func sourceContext(for diagnostic: String, source: String) -> String {
    guard let regex = try? NSRegularExpression(pattern: #"shader\.[a-z]+:(\d+):"#),
          let match = regex.firstMatch(
            in: diagnostic,
            range: NSRange(diagnostic.startIndex..<diagnostic.endIndex, in: diagnostic)),
          let range = Range(match.range(at: 1), in: diagnostic),
          let lineNumber = Int(diagnostic[range]) else { return "" }
    let lines = source.components(separatedBy: .newlines)
    let lowerBound = max(1, lineNumber - 2)
    let upperBound = min(lines.count, lineNumber + 2)
    guard lowerBound <= upperBound else { return "" }
    let excerpt = (lowerBound...upperBound).map { number in
        "\(number): \(lines[number - 1])"
    }.joined(separator: "\n")
    return "\nSource near line \(lineNumber):\n" + excerpt
}

func runSubprocess(url: URL, arguments: [String], timeout: TimeInterval) throws -> String {
    let process = Process()
    process.executableURL = url
    process.arguments = arguments

    let stdoutPipe = Pipe()
    let stderrPipe = Pipe()
    process.standardOutput = stdoutPipe
    process.standardError = stderrPipe

    let output = SubprocessOutput()
    let readers = DispatchGroup()
    readers.enter()
    DispatchQueue.global(qos: .utility).async {
        output.setStandardOutput(stdoutPipe.fileHandleForReading.readDataToEndOfFile())
        readers.leave()
    }
    readers.enter()
    DispatchQueue.global(qos: .utility).async {
        output.setStandardError(stderrPipe.fileHandleForReading.readDataToEndOfFile())
        readers.leave()
    }

    try process.run()

    let isDone = DispatchSemaphore(value: 0)
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
    timer.schedule(deadline: .now() + timeout)
    timer.setEventHandler {
        isDone.signal()
    }
    timer.resume()

    process.terminationHandler = { _ in
        isDone.signal()
    }

    isDone.wait()
    timer.cancel()

    if process.isRunning {
        process.terminate()
        process.waitUntilExit()
    }

    readers.wait()

    let stdoutStr = String(data: output.standardOutput, encoding: .utf8) ?? ""
    let stderrStr = String(data: output.standardError, encoding: .utf8) ?? ""

    if process.terminationStatus != 0 {
        let errMsg = stderrStr.isEmpty ? stdoutStr : stderrStr
        throw NSError(domain: "ShaderCompiler", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: errMsg])
    }

    return stdoutStr
}

private final class SubprocessOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var storedStandardOutput = Data()
    private var storedStandardError = Data()

    var standardOutput: Data { lock.withLock { storedStandardOutput } }
    var standardError: Data { lock.withLock { storedStandardError } }

    func setStandardOutput(_ data: Data) {
        lock.withLock { storedStandardOutput = data }
    }

    func setStandardError(_ data: Data) {
        lock.withLock { storedStandardError = data }
    }
}

func main() {
    applyResourceLimits()
    
    // Read request from stdin
    let stdinData = FileHandle.standardInput.readDataToEndOfFile()
    guard !stdinData.isEmpty else {
        FileHandle.standardError.write("Error: empty request on stdin.\n".data(using: .utf8)!)
        exit(1)
    }

    do {
        let request = try JSONDecoder().decode(WallpaperShaderCompileRequest.self, from: stdinData)
        let result = try performCompilation(request)
        let responseData = try JSONEncoder().encode(result)
        FileHandle.standardOutput.write(responseData)
        exit(0)
    } catch {
        FileHandle.standardError.write("\(error.localizedDescription)\n".data(using: .utf8)!)
        exit(2)
    }
}

main()
