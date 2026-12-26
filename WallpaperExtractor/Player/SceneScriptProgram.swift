import Foundation
import JavaScriptCore

/// A value a scene script assigned to a property.
nonisolated enum SceneScriptOutput: Equatable, Sendable {
    case number(Double)
    case vector([Double])
    case bool(Bool)
    case text(String)

    var doubleValue: Double? {
        switch self {
        case .number(let value): return value
        case .vector(let values): return values.first
        case .bool(let value): return value ? 1 : 0
        case .text(let value): return Double(value)
        }
    }

    var vectorValue: [Double]? {
        switch self {
        case .vector(let values): return values
        case .number(let value): return [value]
        case .bool(let value): return [value ? 1 : 0]
        case .text: return nil
        }
    }

    var boolValue: Bool {
        switch self {
        case .bool(let value): return value
        case .number(let value): return value != 0
        case .vector(let values): return values.contains { $0 != 0 }
        case .text(let value): return value == "true" || value == "1"
        }
    }

    init?(json value: Any) {
        if let number = value as? NSNumber {
            self = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
        } else if let text = value as? String {
            self = .text(text)
        } else if let list = value as? [NSNumber] {
            self = .vector(list.map(\.doubleValue))
        } else {
            return nil
        }
    }
}

/// Everything the script engine needs to know about a scene, plus the scene JSON with each
/// scripted or animated value tagged by the key its result is published under.
nonisolated struct SceneScriptProgram: @unchecked Sendable {
    static let bindingKey = "__binding"
    static let keepKey = "__keep"

    /// Scene JSON with binding tags, ready for the regular decoder.
    let sceneData: Data
    fileprivate let layers: [[String: Any]]
    fileprivate let bindings: [[String: Any]]
    fileprivate let animations: [[String: Any]]
    /// Bindings that have both a script and keyframes; the script's input is the animated value.
    let animatedBindings: [String: Data]
    let canvasSize: CGSize

    var hasScripts: Bool { !bindings.isEmpty }
    /// Whether a script waits for the cover of the current song.
    var usesCovers: Bool { bindings.contains { ($0["script"] as? String)?.contains("mediaThumbnailChanged") == true } }

    /// `groupID` names the Scene Tools control group of a scripted value.
    init?(sceneData data: Data, groupID: ([String: Any]) -> String?) {
        var text = data
        if text.starts(with: [0xEF, 0xBB, 0xBF]) { text = Data(text.dropFirst(3)) }
        guard var root = try? JSONSerialization.jsonObject(with: text) as? [String: Any],
            var objects = root["objects"] as? [[String: Any]] else { return nil }
        var bindings: [[String: Any]] = [], animations: [[String: Any]] = [], layers: [[String: Any]] = []
        var animatedBindings: [String: Data] = [:]

        func literalOrUser(_ value: Any?) -> Any {
            guard let object = value as? [String: Any] else { return value ?? NSNull() }
            return object.filter { $0.key == "user" || $0.key == "value" }
        }

        /// Tags every scripted or keyframed value below `value` and records it.
        func tag(_ value: Any, key: String, context: [String: Any]) -> Any {
            if let list = value as? [Any] {
                return list.enumerated().map { tag($0.element, key: "\(key)/\($0.offset)", context: context) }
            }
            guard var object = value as? [String: Any] else { return value }
            let script = object["script"] as? String
            let animation = object["animation"] as? [String: Any]
            if script?.isEmpty == false || animation != nil {
                object[Self.bindingKey] = key
                if let animation {
                    var entry = (animation["options"] as? [String: Any] ?? [:])
                        .filter { ["fps", "length", "mode", "name", "startpaused"].contains($0.key) && !($0.value is NSNull) }
                    entry["key"] = key
                    entry["layer"] = context["layer"]; entry["property"] = context["property"]
                    animations.append(entry)
                    if script?.isEmpty == false {
                        animatedBindings[key] = try? JSONSerialization.data(withJSONObject: ["animation": animation, "value": object["value"] ?? NSNull()])
                    }
                }
                if let script, !script.isEmpty {
                    var entry = context
                    entry["key"] = key; entry["script"] = script; entry["value"] = literalOrUser(object)
                    entry["properties"] = (object["scriptproperties"] as? [String: Any] ?? [:]).mapValues(literalOrUser)
                    entry["group"] = groupID(object)
                    bindings.append(entry)
                }
                return object
            }
            return object.reduce(into: [String: Any]()) { $0[$1.key] = tag($1.value, key: "\(key)/\($1.key)", context: context) }
        }

        let layerProperties: Set = ["origin", "angles", "scale", "color", "alpha", "visible", "text", "size",
            "parallaxDepth", "pointsize", "font", "padding", "horizontalalign", "verticalalign", "anchor",
            "limitrows", "maxrows", "limitwidth", "maxwidth", "alignment", "solid", "perspective"]
        for index in objects.indices {
            var object = objects[index]
            let id = (object["id"] as? NSNumber)?.intValue ?? index
            var layer: [String: Any] = ["id": id, "name": object["name"] as? String ?? ""]
            layer["parent"] = object["parent"]
            layer["sound"] = object["sound"] != nil
            layer["values"] = object.filter { layerProperties.contains($0.key) }.mapValues(literalOrUser)
            // Object order is not kept by dictionaries; sort so scripts always run in the same order.
            for name in object.keys.sorted() {
                guard let value = object[name] else { continue }
                if name == "effects", var effects = value as? [[String: Any]] {
                    var described: [[String: Any]] = []
                    for position in effects.indices {
                        let key = "\(id)/effects/\(position)"
                        described.append(["key": key, "name": effects[position]["name"] as? String ?? "",
                            "visible": literalOrUser(effects[position]["visible"] ?? true)])
                        for field in effects[position].keys.sorted() {
                            effects[position][field] = tag(effects[position][field]!, key: "\(key)/\(field)",
                                context: field == "visible"
                                    ? ["layer": id, "target": "effect", "effect": position]
                                    : ["layer": id, "effect": position])
                        }
                        effects[position][Self.bindingKey] = key
                    }
                    layer["effects"] = described
                    object[name] = effects
                } else if name == "animationlayers", let entries = value as? [[String: Any]] {
                    layer["animationLayers"] = entries.map { ["name": $0["name"] as? String ?? ""] }
                    object[name] = entries.enumerated().map {
                        tag($0.element, key: "\(id)/animationlayers/\($0.offset)", context: ["layer": id, "animationLayer": $0.offset])
                    }
                } else {
                    let context: [String: Any] = layerProperties.contains(name) ? ["layer": id, "property": name] : ["layer": id]
                    object[name] = tag(value, key: "\(id)/\(name)", context: context)
                }
            }
            objects[index] = object
            layers.append(layer)
        }
        if let general = root["general"] { root["general"] = tag(general, key: "general", context: [:]) }

        // Layers that start hidden are normally skipped. Keep those a script may show later.
        let sources = bindings.compactMap { $0["script"] as? String }
        // Obfuscators replace member names with lookups such as `thisScene[_0x5a83a6(…)]`, so the
        // method names cannot be found; the scene's own layer names stay readable.
        func isObfuscated(_ source: String) -> Bool { source.contains("_0x") }
        let reaching = sources.filter { isObfuscated($0) || $0.contains("getLayer") || $0.contains("enumerateLayers") || $0.contains("getChildren") }
        let showsByLoop = reaching.contains { $0.contains("visible") && ($0.contains("enumerateLayers") || $0.contains("getChildren")) }
        let showsEffects = sources.contains { isObfuscated($0) || $0.contains("getEffect(") }
        for index in objects.indices {
            let id = layers[index]["id"] as? Int
            let name = layers[index]["name"] as? String ?? ""
            let ownsVisibility = bindings.contains {
                $0["layer"] as? Int == id && (($0["property"] as? String == "visible")
                    || ($0["script"] as? String ?? "").contains(".visible"))
            }
            if ownsVisibility || showsByLoop || (!name.isEmpty && reaching.contains { $0.contains(name) }) {
                objects[index][Self.keepKey] = true
            }
            if showsEffects, var effects = objects[index]["effects"] as? [[String: Any]] {
                for position in effects.indices { effects[position][Self.keepKey] = true }
                objects[index]["effects"] = effects
            }
        }
        root["objects"] = objects
        guard let tagged = try? JSONSerialization.data(withJSONObject: root) else { return nil }
        let projection = (root["general"] as? [String: Any])?["orthogonalprojection"] as? [String: Any]
        canvasSize = CGSize(width: (projection?["width"] as? NSNumber)?.doubleValue ?? 1920,
            height: (projection?["height"] as? NSNumber)?.doubleValue ?? 1080)
        sceneData = tagged
        self.layers = layers; self.bindings = bindings; self.animations = animations
        self.animatedBindings = animatedBindings
    }
}

/// Runs a scene's scripts on their own queue. The renderer hands over one frame of input and picks
/// up whatever the scripts last produced, so slow or stuck script code never blocks drawing.
nonisolated final class SceneScriptEngine: @unchecked Sendable {
    struct Frame: @unchecked Sendable {
        var time: Double
        var date: Date
        /// JSON-compatible extras: `audio`, `cursor`, `screen`, `properties`, `animated`, `events`.
        var fields: [String: Any] = [:]
    }

    private(set) var handlers: [String: Set<Int>] = [:]
    private(set) var audioResolutions: [Int] = []
    private let program: SceneScriptProgram
    private let queue = DispatchQueue(label: "SceneScript", qos: .userInitiated)
    private let lock = NSLock()
    private var context: JSContext?
    private var running = false
    private var outputs: [String: SceneScriptOutput?] = [:]
    private var messages: [String] = []

    init(program: SceneScriptProgram) {
        self.program = program
    }

    /// Compiles every script, runs `init` and the first `update`.
    func start(properties: [String: Any], date: Date) async -> Bool {
        let configuration: [String: Any] = [
            "layers": program.layers, "bindings": program.bindings, "animations": program.animations,
            "canvas": [program.canvasSize.width, program.canvasSize.height], "properties": properties,
            "now": date.timeIntervalSince1970 * 1000, "timeOfDay": Self.timeOfDay(date),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: configuration),
            let text = String(data: data, encoding: .utf8) else { return false }
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let context = JSContext() else { return continuation.resume(returning: false) }
                self.context = context
                Self.limitExecution(of: context, seconds: 2)
                context.exceptionHandler = { [weak self] _, error in
                    self?.record(message: error?.toString() ?? "unknown script error")
                }
                context.evaluateScript(SceneScriptPrelude.source)
                guard let result = context.objectForKeyedSubscript("__sceneStart")?.call(withArguments: [text]),
                    let reply = result.toString()?.data(using: .utf8),
                    let summary = try? JSONSerialization.jsonObject(with: reply) as? [String: Any]
                else { return continuation.resume(returning: false) }
                lock.lock()
                handlers = (summary["handlers"] as? [String: [Int]] ?? [:]).mapValues(Set.init)
                audioResolutions = summary["audio"] as? [Int] ?? []
                lock.unlock()
                run(Frame(time: 0, date: date))
                continuation.resume(returning: true)
            }
        }
    }

    /// Returns false when the previous frame is still running; its input must then be kept.
    @discardableResult
    func submit(_ frame: Frame, waiting: Bool = false) -> Bool {
        if waiting { queue.sync { run(frame) }; return true }
        lock.lock()
        guard !running else { lock.unlock(); return false }
        running = true
        lock.unlock()
        queue.async { [self] in
            run(frame)
            lock.lock(); running = false; lock.unlock()
        }
        return true
    }

    /// Results since the last call. A nil value hands the property back to the scene file.
    func takeOutputs() -> (values: [String: SceneScriptOutput?], messages: [String]) {
        lock.lock()
        defer { lock.unlock() }
        let result = (outputs, messages)
        outputs.removeAll(); messages.removeAll()
        return result
    }

    private func run(_ frame: Frame) {
        var input = frame.fields
        input["time"] = frame.time
        input["now"] = frame.date.timeIntervalSince1970 * 1000
        input["timeOfDay"] = Self.timeOfDay(frame.date)
        guard let context, let data = try? JSONSerialization.data(withJSONObject: input),
            let text = String(data: data, encoding: .utf8),
            let reply = context.objectForKeyedSubscript("__sceneFrame")?.call(withArguments: [text])?.toString()?.data(using: .utf8),
            let result = try? JSONSerialization.jsonObject(with: reply) as? [String: Any]
        else { return }
        lock.lock()
        for (key, value) in result["values"] as? [String: Any] ?? [:] {
            if value is NSNull { outputs[key] = .some(nil) }
            else if let output = SceneScriptOutput(json: value) { outputs[key] = output }
        }
        messages.append(contentsOf: result["messages"] as? [String] ?? [])
        lock.unlock()
    }

    private func record(message: String) {
        lock.lock()
        if messages.count < 40 { messages.append(message) }
        lock.unlock()
    }

    static func timeOfDay(_ date: Date) -> Double {
        let parts = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        return (Double(parts.hour ?? 0) * 3600 + Double(parts.minute ?? 0) * 60 + Double(parts.second ?? 0)
            + Double(parts.nanosecond ?? 0) / 1_000_000_000) / 86400
    }

    /// JavaScriptCore exports this without a public header. Where it is missing, a script that never
    /// returns only stops the scripts, because they run apart from the renderer.
    private static func limitExecution(of context: JSContext, seconds: Double) {
        typealias Limit = @convention(c) (JSContextGroupRef?, Double, UnsafeRawPointer?, UnsafeMutableRawPointer?) -> Void
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return }
        unsafeBitCast(symbol, to: Limit.self)(JSContextGetGroup(context.jsGlobalContextRef), seconds, nil, nil)
    }
}
