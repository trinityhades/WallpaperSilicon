@preconcurrency import Metal
@preconcurrency import MetalKit
import Foundation

/// Shared Apple Silicon Metal resources. Renderers use one device and command
/// queue so pipeline and texture caches survive view and display recreation.
nonisolated final class MetalRenderContext: @unchecked Sendable {
    static let shared = MetalRenderContext()

    let device: MTLDevice?
    let commandQueue: MTLCommandQueue?
    let textureLoader: MTKTextureLoader?
    let pipelineCache: MetalRenderPipelineCache

    private init() {
        let device = MTLCreateSystemDefaultDevice()
        self.device = device
        commandQueue = device?.makeCommandQueue(maxCommandBufferCount: 3)
        textureLoader = device.map(MTKTextureLoader.init(device:))
        pipelineCache = MetalRenderPipelineCache(device: device)
    }
}

nonisolated final class MetalRenderPipelineCache: @unchecked Sendable {
    private let device: MTLDevice?
    private let lock = NSLock()
    private var libraries: [String: MTLLibrary] = [:]
    private var computePipelines: [String: MTLComputePipelineState] = [:]

    init(device: MTLDevice?) {
        self.device = device
    }

    func library(source: String, key: String) throws -> MTLLibrary {
        lock.lock()
        if let cached = libraries[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let device else { throw MetalRenderError.deviceUnavailable }
        let options = MTLCompileOptions()
        options.mathMode = .fast
        options.languageVersion = .version3_1
        let library = try device.makeLibrary(source: source, options: options)
        lock.lock()
        libraries[key] = library
        lock.unlock()
        return library
    }

    func computePipeline(source: String, functionName: String, key: String) throws
        -> MTLComputePipelineState
    {
        lock.lock()
        if let cached = computePipelines[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        guard let device else { throw MetalRenderError.deviceUnavailable }
        let library = try library(source: source, key: "library:\(key)")
        guard let function = library.makeFunction(name: functionName) else {
            throw MetalRenderError.missingFunction(functionName)
        }
        let pipeline = try device.makeComputePipelineState(function: function)
        lock.lock()
        computePipelines[key] = pipeline
        lock.unlock()
        return pipeline
    }

    func removeAll() {
        lock.lock()
        libraries.removeAll(keepingCapacity: false)
        computePipelines.removeAll(keepingCapacity: false)
        lock.unlock()
    }
}

nonisolated enum MetalRenderError: LocalizedError {
    case deviceUnavailable
    case missingFunction(String)

    var errorDescription: String? {
        switch self {
        case .deviceUnavailable: return "This Mac does not provide a compatible Metal device."
        case .missingFunction(let name): return "Metal function \(name) was not generated."
        }
    }
}
