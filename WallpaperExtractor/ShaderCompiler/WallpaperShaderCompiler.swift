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

        let existingDefines = definedMacroNames(in: output)
        let defines = request.comboValues
            .filter { !existingDefines.contains($0.key.lowercased()) }
            .sorted { $0.key < $1.key }
            .map { "#define \($0.key) \($0.value)" }
            .joined(separator: "\n")
        if !defines.isEmpty {
            output = defines + "\n" + output
        }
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
            .replacingOccurrences(of: "texture2D", with: "texture")

        // Rewrite Wallpaper Engine GLSL compat aliases that glslang doesn't support.

        // frac(x) → fract(x)  [HLSL name for GLSL fract()]
        result = replaceCallAlias("frac", with: "fract", in: result)
        result = result.replacingOccurrences(
            of: #"(?m)^\s*#define\s+fract\s+frac\s*$\n?"#,
            with: "",
            options: .regularExpression)

        // atan2(y, x) → atan(y, x)  [GLSL uses atan() with 2 args]
        result = replaceCallAlias("atan2", with: "atan", in: result)

        // lerp(a, b, t) → mix(a, b, t)
        result = replaceCallAlias("lerp", with: "mix", in: result)

        // LG2(x) → log2(x)  [WE macro alias]
        result = replaceCallAlias("LG2", with: "log2", in: result)

        // Only rewrite compatibility constructors when their macro/function was not
        // supplied by an expanded header. Replacing the name in `#define CAST2(x)`
        // created an illegal macro named `vec2` in real Workshop shaders.
        result = replaceCallAlias("CAST2", with: "vec2", in: result)
        result = replaceCallAlias("CAST3", with: "vec3", in: result)
        result = replaceCallAlias("CAST4", with: "vec4", in: result)
        result = replaceCallAlias("CAST2X2", with: "mat2", in: result)
        result = replaceCallAlias("CAST3X3", with: "mat3", in: result)
        result = replaceCallAlias("CAST4X4", with: "mat4", in: result)
        result = replaceCallAlias("texSample2D", with: "texture", in: result)
        result = replaceCallAlias("texSample2DLod", with: "textureLod", in: result)
        result = replaceCallAlias("ddx", with: "dFdx", in: result)
        result = replaceCallAlias("ddy", with: "dFdy", in: result)
        result = replaceCallAlias("atan2", with: "atan", in: result)

        result = rewriteImplicitVectorConversions(result)
        result = rewriteFloatArrayIndices(result)
        result = rewriteBooleanArithmetic(result)
        result = rewriteVectorToScalarAssignments(result)

        // Wallpaper Engine declares scalar/vector uniforms individually. Metal has a
        // maximum of 31 discrete buffer indices, and SPIRV-Cross otherwise assigns one
        // index per declaration (large audio-array shaders then fail at buffer(32+)).
        // Consolidate ordinary uniforms into one std140 block. Samplers remain discrete
        // texture resources and retain their reflection bindings.
        result = consolidateUniformBlock(in: result)

        // `sample` is a reserved keyword in GLSL 4.50 — rename to avoid parser errors.
        // Only rename standalone identifiers, not substrings of other names.
        result = result.replacingOccurrences(
            of: #"\bsample\b"#,
            with: "_wp_sample",
            options: .regularExpression)

        // mul(value, matrix) → (matrix * value), unless common_vertex.h already
        // supplied a real mul overload. Rewriting a function declaration corrupts it.
        if !definesFunctionOrMacro("mul", in: result) {
            result = rewriteMulCalls(result)
        }

        var needsFragmentOutput = false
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
                needsFragmentOutput = true
                result = result.replacingOccurrences(
                    of: "gl_FragColor", with: "wallpaperSiliconFragmentColor")
            }
        case .compute, .geometry:
            break
        }

        // Wallpaper Engine treats a few HLSL-style helpers as language built-ins.
        // Add only helpers that are referenced and not already supplied by an expanded
        // header. Unconditional bodies caused duplicate-definition failures on real scenes.
        let existingMacros = definedMacroNames(in: result)
        var preambleList: [String] = []
        if !existingMacros.contains("m_pi") {
            preambleList.append("#ifndef M_PI\n#define M_PI 3.14159265359\n#endif")
        }
        if !existingMacros.contains("m_pi_2") {
            preambleList.append("#ifndef M_PI_2\n#define M_PI_2 1.57079632679\n#endif")
        }
        if !existingMacros.contains("m_pi_f") {
            preambleList.append("#ifndef M_PI_F\n#define M_PI_F 3.14159265358979323846\n#endif")
        }
        if !existingMacros.contains("sqrt_2") {
            preambleList.append("#ifndef SQRT_2\n#define SQRT_2 1.41421356237\n#endif")
        }
        if !existingMacros.contains("sqrt_3") {
            preambleList.append("#ifndef SQRT_3\n#define SQRT_3 1.73205080757\n#endif")
        }
        var preambleParts = [preambleList.joined(separator: "\n")]

        if needsFragmentOutput {
            preambleParts.append("layout(location = 0) out vec4 wallpaperSiliconFragmentColor;")
        }
        if referencesIdentifier("saturate", in: result)
            && !definesFunctionOrMacro("saturate", in: result)
        {
            preambleParts.append("""
            float saturate(float value) { return clamp(value, 0.0, 1.0); }
            vec2 saturate(vec2 value) { return clamp(value, 0.0, 1.0); }
            vec3 saturate(vec3 value) { return clamp(value, 0.0, 1.0); }
            vec4 saturate(vec4 value) { return clamp(value, 0.0, 1.0); }
            """)
        }
        if referencesIdentifier("rotateVec2", in: result)
            && !definesFunctionOrMacro("rotateVec2", in: result)
        {
            preambleParts.append("""
            vec2 rotateVec2(vec2 value, float angle) {
            float s = sin(angle);
            float c = cos(angle);
            return vec2(value.x * c - value.y * s, value.x * s + value.y * c);
            }
            """)
        }
        if referencesIdentifier("greyscale", in: result)
            && !definesFunctionOrMacro("greyscale", in: result)
        {
            preambleParts.append(
                "float greyscale(vec3 color) { return dot(color, vec3(0.2126, 0.7152, 0.0722)); }")
        }
        if referencesIdentifier("rgb2hsv", in: result)
            && !definesFunctionOrMacro("rgb2hsv", in: result)
        {
            preambleParts.append("""
            vec3 rgb2hsv(vec3 color) {
                vec4 K = vec4(0.0, -0.3333333333, 0.6666666667, -1.0);
                vec4 p = mix(vec4(color.bg, K.wz), vec4(color.gb, K.xy), step(color.b, color.g));
                vec4 q = mix(vec4(p.xyw, color.r), vec4(color.r, p.yzx), step(p.x, color.r));
                float d = q.x - min(q.w, q.y);
                float e = 1.0e-10;
                return vec3(abs(q.z + (q.w - q.y) / (6.0 * d + e)), d / (q.x + e), q.x);
            }
            """)
        }
        if referencesIdentifier("hsv2rgb", in: result)
            && !definesFunctionOrMacro("hsv2rgb", in: result)
        {
            preambleParts.append("""
            vec3 hsv2rgb(vec3 color) {
                vec3 p = abs(fract(color.xxx + vec3(0.0, 0.6666666667, 0.3333333333)) * 6.0 - 3.0);
                return color.z * mix(vec3(1.0), clamp(p - 1.0, 0.0, 1.0), color.y);
            }
            """)
        }
        if referencesIdentifier("BlendOpacity", in: result)
            && !definesFunctionOrMacro("BlendOpacity", in: result)
        {
            preambleParts.append("""
            vec3 BlendOpacity(vec3 base, vec3 overlay, float alpha) {
                return mix(base, overlay, clamp(alpha, 0.0, 1.0));
            }
            vec4 BlendOpacity(vec4 base, vec4 overlay, float alpha) {
                return mix(base, overlay, clamp(alpha, 0.0, 1.0));
            }
            """)
        }
        if referencesIdentifier("ApplyBlending", in: result)
            && !definesFunctionOrMacro("ApplyBlending", in: result)
        {
            preambleParts.append("""
            vec3 ApplyBlending(int mode, vec3 base, vec3 overlay, float alpha) {
                return mix(base, overlay, clamp(alpha, 0.0, 1.0));
            }
            vec4 ApplyBlending(int mode, vec4 base, vec4 overlay, float alpha) {
                return mix(base, overlay, clamp(alpha, 0.0, 1.0));
            }
            """)
        }

        let preamble = preambleParts.joined(separator: "\n") + "\n"
        // SPIR-V generation requires modern GLSL. Replace legacy version directives
        // instead of leaving declarations before #version or asking glslang to emit
        // SPIR-V from GLSL 1.20-era source.
        result = result.replacingOccurrences(
            of: #"(?m)^\s*#version[^\n]*\n?"#,
            with: "",
            options: .regularExpression)
        result = result.replacingOccurrences(
            of: #"(?m)^\s*#require[^\n]*\n?"#,
            with: "",
            options: .regularExpression)
        result = "#version 450\n" + preamble + result
        return result
    }

    private func definedMacroNames(in source: String) -> Set<String> {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?m)^\s*#define\s+([A-Za-z_]\w*)"#) else { return [] }
        return Set(regex.matches(
            in: source,
            range: NSRange(source.startIndex..<source.endIndex, in: source)
        ).compactMap { match in
            guard let range = Range(match.range(at: 1), in: source) else { return nil }
            return String(source[range]).lowercased()
        })
    }

    private func consolidateUniformBlock(in source: String) -> String {
        let pattern = #"(?m)^\s*uniform\s+(float|vec[234]|mat[234]|int|uint|bool|ivec[234]|uvec[234]|bvec[234])\s+([A-Za-z_]\w*)(\s*\[\s*\d+\s*\])?\s*;\s*(?://[^\n]*)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return source }
        let range = NSRange(source.startIndex..<source.endIndex, in: source)
        let matches = regex.matches(in: source, range: range)
        guard !matches.isEmpty else { return source }

        var declarations: [(name: String, source: String)] = []
        var output = source
        for match in matches.reversed() {
            guard let typeRange = Range(match.range(at: 1), in: source),
                  let nameRange = Range(match.range(at: 2), in: source) else { continue }
            let type = String(source[typeRange])
            let name = String(source[nameRange])
            let arraySuffix: String
            if let arrayRange = Range(match.range(at: 3), in: source) {
                arraySuffix = String(source[arrayRange]).replacingOccurrences(of: " ", with: "")
            } else {
                arraySuffix = ""
            }
            declarations.append((name, "    \(type) \(name)\(arraySuffix);"))
            output.replaceSubrange(Range(match.range, in: output)!, with: "")
        }
        guard !declarations.isEmpty else { return source }

        declarations.sort {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        let block = "layout(std140, binding = 0) uniform WallpaperSiliconUniforms {\n"
            + declarations.map(\.source).joined(separator: "\n")
            + "\n};\n"
        if let insertion = output.range(of: "\n", options: [], range: output.startIndex..<output.endIndex) {
            return String(output[..<insertion.upperBound]) + block + output[insertion.upperBound...]
        }
        return block + output
    }

    /// Wallpaper Engine accepts several HLSL-style conversions that desktop GLSL
    /// deliberately rejects. Resolve them from the declarations in the expanded
    /// source instead of applying filename-specific patches.
    private func rewriteImplicitVectorConversions(_ source: String) -> String {
        let declarationPattern = #"(?m)(?:^|[;{}]\s*|\n\s*)(?:layout\s*\([^\n;]+\)\s*)?(?:(?:in|out|uniform|attribute|varying|const)\s+)?(float|vec[234])\s+([A-Za-z_]\w*)"#
        guard let declarationRegex = try? NSRegularExpression(pattern: declarationPattern) else {
            return source
        }
        let sourceRange = NSRange(source.startIndex..<source.endIndex, in: source)
        var dimensions: [String: Int] = [:]
        for match in declarationRegex.matches(in: source, range: sourceRange) {
            guard let typeRange = Range(match.range(at: 1), in: source),
                let nameRange = Range(match.range(at: 2), in: source)
            else { continue }
            dimensions[String(source[nameRange])] = vectorDimension(String(source[typeRange]))
        }

        var lines = source.components(separatedBy: .newlines)
        let initializerRegex = try? NSRegularExpression(
            pattern: #"^(\s*)(float|vec[234])\s+([A-Za-z_]\w*)\s*=\s*(.+);\s*$"#)
        for index in lines.indices {
            let line = lines[index]
            guard let initializerRegex,
                let match = initializerRegex.firstMatch(
                    in: line,
                    range: NSRange(line.startIndex..<line.endIndex, in: line)),
                let typeRange = Range(match.range(at: 2), in: line),
                let expressionRange = Range(match.range(at: 4), in: line)
            else { continue }

            let targetDimension = vectorDimension(String(line[typeRange]))
            var expression = String(line[expressionRange])
            if expression.range(of: #"^\s*texture(?:Lod)?\s*\("#, options: .regularExpression) != nil,
                let close = matchingCallClose(in: expression)
            {
                let suffixStart = expression.index(after: close)
                if suffixStart == expression.endIndex || expression[suffixStart] != "." {
                    expression.insert(
                        contentsOf: swizzle(for: targetDimension),
                        at: suffixStart)
                }
            } else if let identifierRange = expression.range(
                of: #"[A-Za-z_]\w*"#,
                options: .regularExpression),
                let sourceDimension = dimensions[String(expression[identifierRange])],
                sourceDimension > targetDimension,
                identifierRange.upperBound == expression.endIndex
                    || (expression[identifierRange.upperBound] != "."
                        && expression[identifierRange.upperBound] != "[")
            {
                expression.insert(
                    contentsOf: swizzle(for: targetDimension),
                    at: identifierRange.upperBound)
            }
            if expression != String(line[expressionRange]) {
                var rewritten = line
                rewritten.replaceSubrange(expressionRange, with: expression)
                lines[index] = rewritten
            }
        }

        var result = lines.joined(separator: "\n")
        for (name, dimension) in dimensions where dimension > 2 {
            let escaped = NSRegularExpression.escapedPattern(for: name)
            let pattern = #"\b(texture(?:Lod)?)\s*\(\s*([A-Za-z_]\w*)\s*,\s*"#
                + escaped + #"\s*([,)])"#
            result = result.replacingOccurrences(
                of: pattern,
                with: "$1($2, \(name).xy$3",
                options: .regularExpression)
        }
        result = result.replacingOccurrences(
            of: #"\b([A-Z][A-Z0-9_]*)\s*\?"#,
            with: "($1 != 0) ?",
            options: .regularExpression)
        return result
    }

    private func vectorDimension(_ typeName: String) -> Int {
        guard typeName.hasPrefix("vec"), let last = typeName.last,
            let dimension = Int(String(last)) else { return 1 }
        return dimension
    }

    private func rewriteFloatArrayIndices(_ source: String) -> String {
        let pattern = #"(?m)(?:^|[;{}]\s*|\n\s*)float\s+([A-Za-z_]\w*)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return source }
        let names = regex.matches(
            in: source,
            range: NSRange(source.startIndex..<source.endIndex, in: source)
        ).compactMap { match -> String? in
            guard let range = Range(match.range(at: 1), in: source) else { return nil }
            return String(source[range])
        }
        return names.reduce(source) { output, name in
            output.replacingOccurrences(
                of: #"\[\s*"# + NSRegularExpression.escapedPattern(for: name) + #"\s*\]"#,
                with: "[int(\(name))]",
                options: .regularExpression)
        }
    }

    private func rewriteBooleanArithmetic(_ source: String) -> String {
        var result = source
        // Match left-hand boolean expression: (a < b) * c or (a < b) / c
        let leftPattern = #"(\(\s*[^)]+?(?:[<>]=?|==|!=)[^)]+?\))\s*([\*\/])"#
        result = result.replacingOccurrences(
            of: leftPattern,
            with: "float$1 $2",
            options: .regularExpression)

        // Match right-hand boolean expression: c * (a < b) or c / (a < b)
        let rightPattern = #"([\*\/])\s*(\(\s*[^)]+?(?:[<>]=?|==|!=)[^)]+?\))"#
        result = result.replacingOccurrences(
            of: rightPattern,
            with: "$1 float$2",
            options: .regularExpression)

        return result
    }

    private func rewriteVectorToScalarAssignments(_ source: String) -> String {
        var lines = source.components(separatedBy: .newlines)
        let pattern = #"^(\s*)float\s+([A-Za-z_]\w*)\s*=\s*([^;]+);\s*$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return source }

        for index in lines.indices {
            let line = lines[index]
            guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..<line.endIndex, in: line)),
                  let indentRange = Range(match.range(at: 1), in: line),
                  let nameRange = Range(match.range(at: 2), in: line),
                  let exprRange = Range(match.range(at: 3), in: line)
            else { continue }

            let indent = String(line[indentRange])
            let name = String(line[nameRange])
            let expr = String(line[exprRange]).trimmingCharacters(in: .whitespaces)

            let hasVectorIndicator = expr.range(of: #"\bvec[234]\b|\.[xyzwrgb]{2,4}\b"#, options: .regularExpression) != nil
            let endsWithScalar = expr.range(of: #"\.[xyzwrgba]$|\[\d+\]$|\]$"#, options: .regularExpression) != nil

            if hasVectorIndicator && !endsWithScalar {
                lines[index] = "\(indent)float \(name) = (\(expr)).x;"
            }
        }
        return lines.joined(separator: "\n")
    }

    private func swizzle(for dimension: Int) -> String {
        switch dimension {
        case 1: return ".r"
        case 2: return ".xy"
        case 3: return ".rgb"
        default: return ""
        }
    }

    private func matchingCallClose(in expression: String) -> String.Index? {
        guard let open = expression.firstIndex(of: "(") else { return nil }
        var depth = 0
        var cursor = open
        while cursor < expression.endIndex {
            if expression[cursor] == "(" { depth += 1 }
            if expression[cursor] == ")" {
                depth -= 1
                if depth == 0 { return cursor }
            }
            cursor = expression.index(after: cursor)
        }
        return nil
    }

    private func replaceCallAlias(_ oldName: String, with newName: String, in source: String)
        -> String
    {
        guard !definesFunctionOrMacro(oldName, in: source) else { return source }
        let pattern = #"\b"# + NSRegularExpression.escapedPattern(for: oldName) + #"\s*\("#
        return source.replacingOccurrences(
            of: pattern,
            with: newName + "(",
            options: .regularExpression)
    }

    private func referencesIdentifier(_ name: String, in source: String) -> Bool {
        source.range(
            of: #"\b"# + NSRegularExpression.escapedPattern(for: name) + #"\s*\("#,
            options: .regularExpression) != nil
    }

    private func definesFunctionOrMacro(_ name: String, in source: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: name)
        let macroPattern = #"(?m)^\s*#define\s+"# + escaped + #"(?:\s|\()"#
        if source.range(of: macroPattern, options: .regularExpression) != nil { return true }
        let functionPattern = #"\b[A-Za-z_]\w*(?:\s+[A-Za-z_]\w*)*\s+"# + escaped
            + #"\s*\([^;{}]*\)\s*\{"#
        return source.range(of: functionPattern, options: .regularExpression) != nil
    }

    /// Rewrites `mul(A, B)` → `(B * A)` throughout source.
    /// Wallpaper Engine shaders follow HLSL convention: mul(value, matrix).
    /// GLSL requires the opposite order: matrix * value.
    private func rewriteMulCalls(_ source: String) -> String {
        var result = source
        var searchRange = result.startIndex..<result.endIndex

        while let mulRange = result.range(of: "mul(", range: searchRange) {
            // Find the matching close paren
            let afterOpenParen = mulRange.upperBound
            guard afterOpenParen < result.endIndex else { break }

            var depth = 1
            var idx = afterOpenParen
            var splitIdx: String.Index? = nil
            while idx < result.endIndex && depth > 0 {
                let ch = result[idx]
                if ch == "(" { depth += 1 }
                else if ch == ")" {
                    depth -= 1
                    if depth == 0 { break }
                } else if ch == "," && depth == 1 {
                    if splitIdx == nil { splitIdx = idx }
                }
                idx = result.index(after: idx)
            }

            guard depth == 0, let commaIdx = splitIdx else {
                // Malformed or no comma — skip past this occurrence
                searchRange = mulRange.upperBound..<result.endIndex
                continue
            }

            let argA = String(result[afterOpenParen..<commaIdx])
                .trimmingCharacters(in: .whitespaces)
            let afterComma = result.index(after: commaIdx)
            let argB = String(result[afterComma..<idx])
                .trimmingCharacters(in: .whitespaces)

            let replacement = "(\(argB) * \(argA))"
            result.replaceSubrange(mulRange.lowerBound...idx, with: replacement)

            // Continue searching after the replacement
            let newStart = result.index(mulRange.lowerBound, offsetBy: replacement.count,
                                        limitedBy: result.endIndex) ?? result.endIndex
            searchRange = newStart..<result.endIndex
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

@objc(WallpaperShaderCompilerServiceProtocol)
protocol WallpaperShaderCompilerServiceProtocol {
    nonisolated func compile(
        requestID: String,
        requestData: Data,
        reply: @escaping (Data?, String?) -> Void)
    nonisolated func cancel(requestID: String)
}

private nonisolated final class ShaderCompileCompletion: @unchecked Sendable {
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
    private static let compilerABI = "glslang-16.3.0_spirv-cross-1.4.350.0_xpc_pipeline-5"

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
        guard requestData.count <= 10 * 1_024 * 1_024 else {
            throw WallpaperShaderCompilerError.rejected(
                "Compiler request exceeds the 10 MiB XPC limit.")
        }
        let decoder = JSONDecoder()
        let requestID = UUID().uuidString

        return try await withCheckedThrowingContinuation { continuation in
            let completion = ShaderCompileCompletion()
            let connection = NSXPCConnection(
                serviceName: "com.trinitycodes.WallpaperSilicon.ShaderCompiler")
            connection.remoteObjectInterface = NSXPCInterface(
                with: WallpaperShaderCompilerServiceProtocol.self)
            connection.interruptionHandler = {
                completion.runOnce {
                    connection.invalidate()
                    continuation.resume(throwing: WallpaperShaderCompilerError.compilerUnavailable)
                }
            }
            connection.invalidationHandler = nil
            connection.resume()

            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                completion.runOnce {
                    connection.invalidate()
                    continuation.resume(throwing: WallpaperShaderCompilerError.rejected(error.localizedDescription))
                }
            } as? WallpaperShaderCompilerServiceProtocol

            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global())
            timer.schedule(deadline: .now() + 5.0)
            timer.setEventHandler {
                completion.runOnce {
                    proxy?.cancel(requestID: requestID)
                    connection.invalidate()
                    continuation.resume(throwing: WallpaperShaderCompilerError.rejected("Compilation timed out after 5.0 seconds."))
                }
                timer.cancel()
            }
            timer.resume()

            guard let proxy else {
                timer.cancel()
                completion.runOnce {
                    connection.invalidate()
                    continuation.resume(throwing: WallpaperShaderCompilerError.compilerUnavailable)
                }
                return
            }

            proxy.compile(requestID: requestID, requestData: requestData) { data, errorMessage in
                completion.runOnce {
                    timer.cancel()
                    connection.invalidate()
                    if let errorMessage {
                        continuation.resume(
                            throwing: WallpaperShaderCompilerError.rejected(errorMessage))
                    } else if let data,
                        let result = try? decoder.decode(
                            WallpaperShaderCompileResult.self,
                            from: data)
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
        var data = Data(Self.compilerABI.utf8)
        let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "dev"
        data.append(Data(appVersion.utf8))
        data.append((try? encoder.encode(request)) ?? Data(request.source.utf8))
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
