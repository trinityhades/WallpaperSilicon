import Foundation

nonisolated struct SceneIR: Codable, Hashable, Sendable {
    var version: Int
    var canvasWidth: Double
    var canvasHeight: Double
    var layers: [SceneIRLayer]
    var renderTargets: [SceneIRRenderTarget]
    var particleSystems: [SceneIRParticleSystem]
    var scripts: [SceneIRScript]
    var audioTracks: [SceneIRAudioTrack]
    var resources: [SceneIRResource]
}

nonisolated struct SceneIRLayer: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var name: String
    var sourceResourceID: String?
    var transform: SceneIRTransform
    var opacity: Double
    var blendMode: String
    var passIDs: [String]
    var zIndex: Double
}

nonisolated struct SceneIRTransform: Codable, Hashable, Sendable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var rotation: Double
    var scaleX: Double
    var scaleY: Double
}

nonisolated struct SceneIRRenderTarget: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var width: Int
    var height: Int
    var format: String
    var feedback: Bool
}

nonisolated struct SceneIRParticleSystem: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var maximumCount: Int
    var simulationShaderID: String?
    var renderShaderID: String?
    var resourceIDs: [String]
}

nonisolated struct SceneIRScript: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var source: String
    var targetLayerID: String?
}

nonisolated struct SceneIRAudioTrack: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var resourceID: String
    var loop: Bool
    var volume: Double
}

nonisolated struct SceneIRResource: Codable, Hashable, Sendable, Identifiable {
    enum Kind: String, Codable, Sendable {
        case texture
        case video
        case mesh
        case font
        case shader
        case data
    }

    var id: String
    var kind: Kind
    var sourcePath: String
    var contentHash: String
}
