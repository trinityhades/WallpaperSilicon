import AppKit
import Foundation
import SwiftUI

struct ScenePuppetLayerContent {
    let textureImage: NSImage
    let textureCGImage: CGImage
    let model: ScenePuppetModel
}

enum ScenePuppetEffectKind {
    case water
    case foliage
    case iris
    case other
}

struct ScenePuppetEffectInput {
    let kind: ScenePuppetEffectKind
    let resolveDouble: ([String], Double, TimeInterval, SceneRenderDebugSettings) -> Double

    func double(
        _ keys: [String],
        fallback: Double,
        at time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> Double {
        resolveDouble(keys, fallback, time, settings)
    }
}

struct ScenePuppetAnimationLayerInput {
    let name: String?
    let blend: Double?
    let rate: Double?
    let visible: Bool?
}

struct ScenePuppetModel {
    struct Vertex {
        let index: Int
        let position: CGPoint
        let uv: CGPoint
        let boneIndices: [Int]
        let boneWeights: [CGFloat]
    }

    struct Triangle {
        let a: Int
        let b: Int
        let c: Int
    }

    struct Bone {
        let index: Int
        let parentIndex: Int?
        let translation: CGPoint
        let metadata: String
    }

    struct Clip {
        let name: String
        let loopMode: String
        let frameCount: Int
        let frameRate: Double?
        let channelCount: Int?
        let sampleCount: Int?

        var isLooping: Bool {
            loopMode.lowercased().contains("loop")
        }

        var duration: TimeInterval? {
            guard let frameRate, frameRate > 0 else { return nil }
            return Double(frameCount) / frameRate
        }
    }

    let version: String
    let materialPath: String
    let vertices: [Vertex]
    let triangles: [Triangle]
    let bones: [Bone]
    let clips: [Clip]
    let bounds: CGRect

    fileprivate enum Version: String {
        case mdlv0021 = "MDLV0021"
        case mdlv0023 = "MDLV0023"
    }

    private struct PuppetLayout {
        let version: Version
        let materialPath: String
        let recordStart: Int
        let recordBlockSize: Int
        let mdlsOffset: Int
        let mdlaOffset: Int
    }

    fileprivate struct PartialVertex {
        let index: Int
        let position: CGPoint
        let uvX: CGFloat?
        let uvY: CGFloat?
        let boneIndices: [Int]
        let boneWeights: [CGFloat]

        fileprivate static func decode(
            index: Int,
            from data: Data,
            offset: Int,
            version: Version,
            textureSize: CGSize
        ) -> PartialVertex? {
            switch version {
            case .mdlv0021:
                guard let x = data.float32LE(at: offset + 1),
                    let y = data.float32LE(at: offset + 5),
                    let uvX = data.float32LE(at: offset + 73)
                else {
                    return nil
                }

                let rawBoneIndices = [41, 45, 49, 53].compactMap { fieldOffset in
                    data.uint32LE(at: offset + fieldOffset).map(Int.init)
                }
                let rawWeights = [57, 61, 65, 69].compactMap { fieldOffset in
                    data.float32LE(at: offset + fieldOffset).map { CGFloat(Swift.max(0, $0)) }
                }
                let normalizedWeights = normalize(weights: rawWeights)
                let pairedInfluences = zip(rawBoneIndices, normalizedWeights).filter { $0.1 > 0.0001 }

                return PartialVertex(
                    index: index,
                    position: CGPoint(x: CGFloat(x), y: CGFloat(y)),
                    uvX: CGFloat(clampDouble(Double(uvX), min: 0, max: 1)),
                    uvY: nil,
                    boneIndices: pairedInfluences.map { $0.0 },
                    boneWeights: pairedInfluences.map { $0.1 })

            case .mdlv0023:
                guard let posX = data.int16LE(at: offset),
                    let posY = data.int16LE(at: offset + 2),
                    let texU = data.int16LE(at: offset + 4),
                    let texV = data.int16LE(at: offset + 6)
                else {
                    return nil
                }

                let width = Swift.max(textureSize.width, 1)
                let height = Swift.max(textureSize.height, 1)
                return PartialVertex(
                    index: index,
                    position: CGPoint(x: CGFloat(posX), y: CGFloat(posY)),
                    uvX: CGFloat(clampDouble(Double(CGFloat(texU) / width), min: 0, max: 1)),
                    uvY: CGFloat(clampDouble(Double(CGFloat(texV) / height), min: 0, max: 1)),
                    boneIndices: [],
                    boneWeights: [])
            }
        }

        func resolvedUV(in bounds: CGRect, version: Version) -> CGPoint {
            let width = Swift.max(bounds.width, 1)
            let height = Swift.max(bounds.height, 1)
            let normalizedX = uvX
                ?? CGFloat(clampDouble(Double((position.x - bounds.minX) / width), min: 0, max: 1))
            let normalizedY = uvY
                ?? CGFloat(clampDouble(Double((position.y - bounds.minY) / height), min: 0, max: 1))
            let resolvedY: CGFloat
            switch version {
            case .mdlv0021:
                resolvedY = 1 - normalizedY
            case .mdlv0023:
                resolvedY = normalizedY
            }
            return CGPoint(x: normalizedX, y: resolvedY)
        }
    }

    static func decode(_ data: Data, textureSize: CGSize) -> ScenePuppetModel? {
        if let packedModel = decodePackedMDLV0023(data, textureSize: textureSize) {
            return packedModel
        }

        guard let layout = decodeLayout(from: data) else {
            return nil
        }

        let recordSize = 80
        let recordCount = layout.recordBlockSize / recordSize
        guard recordCount > 0 else { return nil }

        let partialVertices: [PartialVertex] = (0..<recordCount).compactMap { index in
            let offset = layout.recordStart + index * recordSize
            guard offset + recordSize <= data.count else { return nil }
            return PartialVertex.decode(
                index: index,
                from: data,
                offset: offset,
                version: layout.version,
                textureSize: textureSize)
        }
        guard partialVertices.count == recordCount else { return nil }

        let bounds = partialVertices.bounds
        let vertices = partialVertices.map { partial in
            Vertex(
                index: partial.index,
                position: partial.position,
                uv: partial.resolvedUV(in: bounds, version: layout.version),
                boneIndices: partial.boneIndices,
                boneWeights: partial.boneWeights)
        }

        let triangles = parseTriangles(
            data: data,
            vertexCount: vertices.count,
            start: layout.recordStart + layout.recordBlockSize + 5,
            end: layout.mdlsOffset)
        let bones = parseBones(data: data, mdlsOffset: layout.mdlsOffset)
        let clips = parseClips(data: data, mdlaOffset: layout.mdlaOffset)

        return ScenePuppetModel(
            version: layout.version.rawValue,
            materialPath: layout.materialPath,
            vertices: vertices,
            triangles: triangles,
            bones: bones,
            clips: clips,
            bounds: bounds)
    }

    private static func decodePackedMDLV0023(_ data: Data, textureSize: CGSize)
        -> ScenePuppetModel?
    {
        guard Version(rawValue: data.string(at: 0, length: 8) ?? "") == .mdlv0023,
            let materialPath = data.cString(startingAt: 21),
            !materialPath.isEmpty
        else {
            return nil
        }

        if let markerModel = decodeMarkerBackedMDLV0023(
            data,
            materialPath: materialPath,
            textureSize: textureSize)
        {
            return markerModel
        }

        let materialEnd = 21 + materialPath.utf8.count + 1
        let boundsOffset = materialEnd + 4
        let blockHeaderOffset = boundsOffset + 24
        guard blockHeaderOffset + 8 <= data.count,
            let vertexBlockSize = data.uint32LE(at: blockHeaderOffset + 4).map(Int.init),
            vertexBlockSize > 0
        else {
            return nil
        }

        let vertexDataStart = blockHeaderOffset + 8
        let triangleDataStart = vertexDataStart + vertexBlockSize
        guard vertexDataStart < data.count,
            triangleDataStart <= data.count
        else {
            return nil
        }

        // This MDLV0023 flavor stores two vec4 streams in one block. The first stream
        // contains model-space xyz positions; the second stream is auxiliary data.
        let vertexCount = vertexBlockSize / 32
        guard vertexCount > 2, vertexDataStart + vertexCount * 16 <= triangleDataStart else {
            return nil
        }

        var partialVertices: [PartialVertex] = []
        partialVertices.reserveCapacity(vertexCount)
        for index in 0..<vertexCount {
            let offset = vertexDataStart + index * 16
            guard let x = data.float32LE(at: offset),
                let y = data.float32LE(at: offset + 4)
            else {
                return nil
            }
            partialVertices.append(
                PartialVertex(
                    index: index,
                    position: CGPoint(x: CGFloat(x), y: CGFloat(y)),
                    uvX: nil,
                    uvY: nil,
                    boneIndices: [],
                    boneWeights: []))
        }

        let bounds = partialVertices.bounds
        let vertices = partialVertices.map { partial in
            Vertex(
                index: partial.index,
                position: partial.position,
                uv: partial.resolvedUV(in: bounds, version: .mdlv0023),
                boneIndices: partial.boneIndices,
                boneWeights: partial.boneWeights)
        }

        var triangles: [Triangle] = []
        triangles.reserveCapacity(max(0, (data.count - triangleDataStart) / 6))
        var offset = triangleDataStart
        while offset + 6 <= data.count {
            guard let a = data.uint16LE(at: offset),
                let b = data.uint16LE(at: offset + 2),
                let c = data.uint16LE(at: offset + 4)
            else {
                break
            }
            offset += 6
            let triangle = Triangle(a: Int(a), b: Int(b), c: Int(c))
            guard triangle.a < vertexCount,
                triangle.b < vertexCount,
                triangle.c < vertexCount,
                triangle.a != triangle.b,
                triangle.b != triangle.c,
                triangle.a != triangle.c
            else {
                continue
            }
            triangles.append(triangle)
        }

        guard !triangles.isEmpty else { return nil }
        return ScenePuppetModel(
            version: Version.mdlv0023.rawValue,
            materialPath: materialPath,
            vertices: vertices,
            triangles: triangles,
            bones: [],
            clips: [],
            bounds: bounds)
    }

    private static func decodeMarkerBackedMDLV0023(
        _ data: Data,
        materialPath: String,
        textureSize: CGSize
    ) -> ScenePuppetModel? {
        guard let markerOffset = data.range(of: Data([0x00, 0x0f, 0x00, 0x80]))?.lowerBound,
            data.uint32LE(at: markerOffset) == 0x80000F00,
            let recordBlockSize = data.uint24LE(at: markerOffset + 5).map(Int.init),
            recordBlockSize > 0,
            recordBlockSize % 80 == 0,
            let mdlsOffset = data.range(of: Data("MDLS".utf8))?.lowerBound
        else {
            return nil
        }

        let recordSize = 80
        let recordCount = recordBlockSize / recordSize
        let recordStart = markerOffset + 9
        guard recordCount > 2,
            recordStart + recordBlockSize <= data.count,
            recordStart + recordBlockSize < mdlsOffset
        else {
            return nil
        }

        var partialVertices: [PartialVertex] = []
        partialVertices.reserveCapacity(recordCount)
        for index in 0..<recordCount {
            let offset = recordStart + index * recordSize
            guard let x = data.float32LE(at: offset),
                let y = data.float32LE(at: offset + 4)
            else {
                return nil
            }

            let uvX = data.float32LE(at: offset + 72).map {
                CGFloat(clampDouble(Double($0), min: 0, max: 1))
            }
            let uvY = data.float32LE(at: offset + 76).map {
                CGFloat(clampDouble(Double($0), min: 0, max: 1))
            }

            partialVertices.append(
                PartialVertex(
                    index: index,
                    position: CGPoint(x: CGFloat(x), y: CGFloat(y)),
                    uvX: uvX,
                    uvY: uvY,
                    boneIndices: [],
                    boneWeights: []))
        }

        let bounds = partialVertices.bounds
        let maxReasonableDimension = max(textureSize.width, textureSize.height) * 4
        guard bounds.width > 1,
            bounds.height > 1,
            bounds.width <= maxReasonableDimension,
            bounds.height <= maxReasonableDimension
        else {
            return nil
        }

        let vertices = partialVertices.map { partial in
            Vertex(
                index: partial.index,
                position: partial.position,
                uv: partial.resolvedUV(in: bounds, version: .mdlv0023),
                boneIndices: partial.boneIndices,
                boneWeights: partial.boneWeights)
        }

        let triangleStart = recordStart + recordBlockSize + 4
        let triangles = parseTriangles(
            data: data,
            vertexCount: vertices.count,
            start: triangleStart,
            end: mdlsOffset)
        guard !triangles.isEmpty else { return nil }

        return ScenePuppetModel(
            version: Version.mdlv0023.rawValue,
            materialPath: materialPath,
            vertices: vertices,
            triangles: triangles,
            bones: parseBones(data: data, mdlsOffset: mdlsOffset),
            clips: [],
            bounds: bounds)
    }

    private static func decodeLayout(from data: Data) -> PuppetLayout? {
        guard let version = Version(rawValue: data.string(at: 0, length: 8) ?? "") else {
            return nil
        }
        guard let materialPath = data.cString(startingAt: 21),
            let markerOffset = data.range(of: Data([0x00, 0x0f, 0x00, 0x80]))?.lowerBound,
            data.uint32LE(at: markerOffset) == 0x80000F00,
            let recordBlockSize = data.uint24LE(at: markerOffset + 5).map(Int.init),
            let mdlsOffset = data.range(of: Data("MDLS".utf8))?.lowerBound,
            let mdlaOffset = data.range(of: Data("MDLA".utf8))?.lowerBound
        else {
            return nil
        }

        return PuppetLayout(
            version: version,
            materialPath: materialPath,
            recordStart: markerOffset + 8,
            recordBlockSize: recordBlockSize,
            mdlsOffset: mdlsOffset,
            mdlaOffset: mdlaOffset)
    }

    private static func parseTriangles(
        data: Data,
        vertexCount: Int,
        start: Int,
        end: Int
    ) -> [Triangle] {
        guard start < end else { return [] }

        let triangleCount = Swift.max(0, (end - start) / 6)
        var triangles: [Triangle] = []
        triangles.reserveCapacity(triangleCount)

        for index in 0..<triangleCount {
            let offset = start + index * 6
            guard let a = data.uint16LE(at: offset),
                let b = data.uint16LE(at: offset + 2),
                let c = data.uint16LE(at: offset + 4)
            else {
                continue
            }

            let triangle = Triangle(a: Int(a), b: Int(b), c: Int(c))
            guard triangle.a < vertexCount,
                triangle.b < vertexCount,
                triangle.c < vertexCount,
                triangle.a != triangle.b,
                triangle.b != triangle.c,
                triangle.a != triangle.c
            else {
                continue
            }
            triangles.append(triangle)
        }

        return triangles
    }

    private static func parseBones(data: Data, mdlsOffset: Int) -> [Bone] {
        guard let header = data.cString(startingAt: mdlsOffset) else { return [] }

        let cursor = mdlsOffset + header.utf8.count + 1
        guard let nextOffset = data.uint32LE(at: cursor).map(Int.init),
            let boneCount = data.uint32LE(at: cursor + 4).map(Int.init)
        else {
            return []
        }

        var bones: [Bone] = []
        bones.reserveCapacity(boneCount)

        var readOffset = cursor + 8
        let safeEnd = Swift.min(nextOffset, data.count)

        for boneIndex in 0..<boneCount {
            guard readOffset + 13 <= safeEnd,
                let parentRaw = data.uint32LE(at: readOffset + 5),
                let entryByteLength = data.uint32LE(at: readOffset + 9).map(Int.init)
            else {
                break
            }

            readOffset += 13
            guard readOffset + entryByteLength <= safeEnd else { break }

            let floatCount = entryByteLength / 4
            let matrix = (0..<Swift.min(floatCount, 16)).compactMap { fieldIndex in
                data.float32LE(at: readOffset + fieldIndex * 4)
            }
            readOffset += entryByteLength

            guard let metadata = data.cString(startingAt: readOffset) else { break }
            readOffset += metadata.utf8.count + 1

            let translation = CGPoint(
                x: CGFloat(matrix.count > 12 ? matrix[12] : 0),
                y: CGFloat(matrix.count > 13 ? matrix[13] : 0))

            bones.append(
                Bone(
                    index: boneIndex,
                    parentIndex: parentRaw == UInt32.max ? nil : Int(parentRaw),
                    translation: translation,
                    metadata: metadata))
        }

        return bones
    }

    private static func parseClips(data: Data, mdlaOffset: Int) -> [Clip] {
        guard let header = data.cString(startingAt: mdlaOffset) else { return [] }

        let cursor = mdlaOffset + header.utf8.count + 1
        guard let animationCount = data.uint32LE(at: cursor + 4).map(Int.init),
            animationCount > 0,
            let frameCount = data.uint32LE(at: cursor + 8).map(Int.init)
        else {
            return []
        }

        let nameOffset = cursor + 16
        guard let name = data.cString(startingAt: nameOffset) else { return [] }
        let loopOffset = nameOffset + name.utf8.count + 1
        guard let loopMode = data.cString(startingAt: loopOffset) else { return [] }

        let metadataOffset = loopOffset + loopMode.utf8.count + 1
        let frameRate = data.float32LE(at: metadataOffset).flatMap { value -> Double? in
            let rate = Double(value)
            return rate.isFinite && rate > 0 && rate <= 240 ? rate : nil
        }

        return [
            Clip(
                name: name.isEmpty ? "Animation" : name,
                loopMode: loopMode.isEmpty ? "loop" : loopMode,
                frameCount: frameCount,
                frameRate: frameRate,
                channelCount: data.uint32LE(at: metadataOffset + 12).map(Int.init),
                sampleCount: data.uint32LE(at: metadataOffset + 4).map(Int.init))
        ]
    }
}

struct ScenePuppetMeshView: View {
    let content: ScenePuppetLayerContent
    let effects: [ScenePuppetEffectInput]
    let animationLayers: [ScenePuppetAnimationLayerInput]
    let layerSize: CGSize
    let time: TimeInterval
    let debugSettings: SceneRenderDebugSettings

    var body: some View {
        Canvas(rendersAsynchronously: true) { context, size in
            guard !content.model.vertices.isEmpty,
                !content.model.triangles.isEmpty,
                size.width > 1,
                size.height > 1
            else {
                return
            }

            let deformedVertices = deformedVertices(in: size)
            let textureSize = CGSize(
                width: CGFloat(Swift.max(content.textureCGImage.width, 1)),
                height: CGFloat(Swift.max(content.textureCGImage.height, 1)))

            context.withCGContext { cgContext in
                cgContext.interpolationQuality = .high
                cgContext.setAllowsAntialiasing(false)
                cgContext.setShouldAntialias(false)

                for triangle in content.model.triangles {
                    guard triangle.a < deformedVertices.count,
                        triangle.b < deformedVertices.count,
                        triangle.c < deformedVertices.count
                    else {
                        continue
                    }

                    let a = deformedVertices[triangle.a]
                    let b = deformedVertices[triangle.b]
                    let c = deformedVertices[triangle.c]
                    let destination = [a.position, b.position, c.position]
                    guard triangleArea(destination) > 0.0001 else { continue }

                    let source = [
                        CGPoint(x: a.uv.x * textureSize.width, y: a.uv.y * textureSize.height),
                        CGPoint(x: b.uv.x * textureSize.width, y: b.uv.y * textureSize.height),
                        CGPoint(x: c.uv.x * textureSize.width, y: c.uv.y * textureSize.height),
                    ]
                    guard let transform = affineTransform(from: source, to: destination) else {
                        continue
                    }

                    cgContext.saveGState()
                    let path = CGMutablePath()
                    path.move(to: destination[0])
                    path.addLine(to: destination[1])
                    path.addLine(to: destination[2])
                    path.closeSubpath()
                    cgContext.addPath(path)
                    cgContext.clip()
                    cgContext.concatenate(transform)
                    cgContext.draw(content.textureCGImage, in: CGRect(origin: .zero, size: textureSize))
                    cgContext.restoreGState()
                }
            }
        }
        .frame(width: layerSize.width, height: layerSize.height)
    }

    private struct DeformedVertex {
        let position: CGPoint
        let uv: CGPoint
    }
    
    private struct ClipPlaybackParameters {
        let phase: Double
        let blend: Double
        let rate: Double
        let progress: Double
        let blinkAmount: Double
    }

    private func deformedVertices(in size: CGSize) -> [DeformedVertex] {
        let bounds = content.model.bounds
        let modelWidth = Swift.max(bounds.width, 1)
        let modelHeight = Swift.max(bounds.height, 1)
        let clipParameters = resolvedClipParameters()
        let boneOffsets = animatedBoneOffsets(clipParameters: clipParameters)
        let boneScales = animatedBoneScales(clipParameters: clipParameters)

        return content.model.vertices.map { vertex in
            var modelPosition = vertex.position

            if !vertex.boneIndices.isEmpty && vertex.boneIndices.count == vertex.boneWeights.count {
                var deformation = CGPoint.zero

                for (boneIndex, weight) in zip(vertex.boneIndices, vertex.boneWeights) {
                    guard boneIndex >= 0, boneIndex < content.model.bones.count else { continue }

                    let bone = content.model.bones[boneIndex]
                    let offset = boneOffsets[boneIndex]
                    let scale = boneScales[boneIndex]
                    let local = CGPoint(
                        x: vertex.position.x - bone.translation.x,
                        y: vertex.position.y - bone.translation.y)

                    deformation.x += (local.x * (scale - 1) + offset.dx) * weight
                    deformation.y += (local.y * (scale - 1) + offset.dy) * weight
                }

                modelPosition.x += deformation.x
                modelPosition.y += deformation.y
            } else {
                // Full-body puppets should not receive synthetic fallback breathing deformation.
                if allowsProceduralBoneAnimation {
                    let phase = clipParameters.phase
                    let localX = modelPosition.x - bounds.midX
                    let localY = modelPosition.y - bounds.midY
                    let radial = CGFloat(clipParameters.blend * 0.016)
                    modelPosition.x += localX * radial * CGFloat(phase)
                    modelPosition.y += localY * radial * CGFloat(phase * 0.85)
                }
            }

            let normalized = CGPoint(
                x: (modelPosition.x - bounds.minX) / modelWidth,
                y: (modelPosition.y - bounds.minY) / modelHeight)
            let blinkOffset = allowsProceduralBoneAnimation
                ? eyelidBlinkOffset(
                    normalizedPosition: normalized,
                    size: size,
                    clipParameters: clipParameters)
                : .zero
            let effectOffset = allowsProceduralBoneAnimation
                ? meshEffectOffset(
                    normalizedPosition: normalized,
                    clipParameters: clipParameters)
                : .zero

            let resolvedX = (normalized.x + (effectOffset.dx + blinkOffset.dx) / Swift.max(size.width, 1)) * size.width
            let resolvedY = (normalized.y + (effectOffset.dy + blinkOffset.dy) / Swift.max(size.height, 1)) * size.height

            return DeformedVertex(
                position: CGPoint(
                    x: resolvedX,
                    y: resolvedY),
                uv: vertex.uv)
        }
    }

    private func resolvedClipParameters() -> ClipPlaybackParameters {
        let selectedClip = resolvedClip()
        let clipName = selectedClip?.name.lowercased() ?? ""
        let matchedLayer = animationLayers.first { layer in
            let layerName = (layer.name ?? "").lowercased().trimmingCharacters(
                in: CharacterSet.whitespacesAndNewlines)
            guard !layerName.isEmpty else { return false }

            if !clipName.isEmpty, layerName.contains(clipName) || clipName.contains(layerName) {
                return true
            }

            return clipName.contains("breath") && (layerName.contains("breath") || layerName.contains("breathe"))
        }

        let fallbackRate = selectedClip?.isLooping == false
            ? 0.08
            : (clipName.contains("breath") ? 0.12 : 0.18)
        let rate = Swift.max(0.05, matchedLayer?.rate ?? fallbackRate)
        let clipBlend = selectedClip?.isLooping == false ? 0.85 : 1.0
        let blend = clampDouble((matchedLayer?.blend ?? 1) * clipBlend, min: 0, max: 1.6)

        let duration = max(0.001, selectedClip?.duration ?? 5.5)
        let progress = ((time * rate).truncatingRemainder(dividingBy: duration) + duration)
            .truncatingRemainder(dividingBy: duration) / duration
        let phase = sin(progress * .pi * 2)
        let blinkAmount = resolvedBlinkAmount(
            progress: progress,
            duration: duration,
            blend: blend)

        return ClipPlaybackParameters(
            phase: phase,
            blend: blend,
            rate: rate,
            progress: progress,
            blinkAmount: blinkAmount)
    }

    private func resolvedClip() -> ScenePuppetModel.Clip? {
        guard !content.model.clips.isEmpty else { return nil }

        let layerNames = animationLayers
            .compactMap {
                $0.name?.lowercased().trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }

        if let matchedClip = content.model.clips.first(where: { clip in
            let clipName = clip.name.lowercased().trimmingCharacters(
                in: CharacterSet.whitespacesAndNewlines)
            guard !clipName.isEmpty else { return false }

            return layerNames.contains { layerName in
                layerName.contains(clipName) || clipName.contains(layerName)
            }
        }) {
            return matchedClip
        }

        return content.model.clips.first
    }

    private var allowsProceduralBoneAnimation: Bool {
        let lowerMaterialPath = content.model.materialPath.lowercased()
        return lowerMaterialPath.contains("lid") || lowerMaterialPath.contains("eyelid")
    }

    private func animatedBoneOffsets(clipParameters: ClipPlaybackParameters) -> [CGVector] {
        guard !content.model.bones.isEmpty else { return [] }
        guard allowsProceduralBoneAnimation else {
            return Array(repeating: .zero, count: content.model.bones.count)
        }

        let bounds = content.model.bounds
        let width = Swift.max(bounds.width, 1)
        let height = Swift.max(bounds.height, 1)
        let secondaryPhase = sin(time * clipParameters.rate * .pi * 4 + .pi / 6)

        return content.model.bones.map { bone in
            let normalizedX = Double((bone.translation.x - bounds.midX) / width)
            let normalizedY = Double((bone.translation.y - bounds.minY) / height)
            let centerFalloff = Swift.max(0, 1 - abs(normalizedX) * 2.2)
            let torsoFalloff = Swift.max(0, 1 - abs(normalizedY - 0.45) * 2.8)
            let swayFalloff = Swift.max(0, 1 - abs(normalizedY - 0.55) * 1.8)
            let lift = clipParameters.phase * clipParameters.blend * centerFalloff * torsoFalloff
            let sway = secondaryPhase * clipParameters.blend * swayFalloff

            return CGVector(
                dx: CGFloat((normalizedX * 34 * sway) + (normalizedX * 8 * lift)),
                dy: CGFloat((-26 * lift) + (6 * sway * (0.5 - normalizedY))))
        }
    }

    private func resolvedBlinkAmount(progress: Double, duration: Double, blend: Double) -> Double {
        let lowerMaterialPath = content.model.materialPath.lowercased()
        guard lowerMaterialPath.contains("lid") else { return 0 }

        let blinkCount = max(1, Int((duration / 4).rounded()))
        let blinkProgress = (progress * Double(blinkCount)).truncatingRemainder(dividingBy: 1)
        let open = smoothstep(0.02, 0.16, blinkProgress)
        let close = 1 - smoothstep(0.16, 0.34, blinkProgress)
        return clampDouble(open * close * blend, min: 0, max: 1)
    }

    private func eyelidBlinkOffset(
        normalizedPosition: CGPoint,
        size: CGSize,
        clipParameters: ClipPlaybackParameters
    ) -> CGVector {
        guard clipParameters.blinkAmount > 0.0001 else { return .zero }

        let x = Double(normalizedPosition.x)
        let y = Double(normalizedPosition.y)
        let horizontalMask = Swift.max(0, 1 - abs(x - 0.5) * 2.6)
        let centerMask = Swift.max(0, 1 - abs(y - 0.5) * 4.4)
        let upperWeight = Swift.max(0, y - 0.5)
        let lowerWeight = Swift.max(0, 0.5 - y)
        let influence = clipParameters.blinkAmount * horizontalMask * centerMask
        let upperShift = -upperWeight * influence * size.height * 0.24
        let lowerShift = lowerWeight * influence * size.height * 0.16

        return CGVector(dx: 0, dy: CGFloat(upperShift + lowerShift))
    }

private func smoothstep(_ edge0: Double, _ edge1: Double, _ value: Double) -> Double {
    let t = clampDouble((value - edge0) / max(edge1 - edge0, 0.0001), min: 0, max: 1)
    return t * t * (3 - 2 * t)
}

    private func animatedBoneScales(clipParameters: ClipPlaybackParameters) -> [CGFloat] {
        guard !content.model.bones.isEmpty else { return [] }
        guard allowsProceduralBoneAnimation else {
            return Array(repeating: 1, count: content.model.bones.count)
        }

        let bounds = content.model.bounds
        let width = Swift.max(bounds.width, 1)
        let height = Swift.max(bounds.height, 1)

        return content.model.bones.map { bone in
            let normalizedX = Double((bone.translation.x - bounds.midX) / width)
            let normalizedY = Double((bone.translation.y - bounds.minY) / height)
            let centerFalloff = Swift.max(0, 1 - abs(normalizedX) * 2.4)
            let torsoFalloff = Swift.max(0, 1 - abs(normalizedY - 0.48) * 2.5)
            let scale = 1 + clipParameters.phase * clipParameters.blend * centerFalloff * torsoFalloff * 0.028
            return CGFloat(scale)
        }
    }

    private func meshEffectOffset(
        normalizedPosition: CGPoint,
        clipParameters: ClipPlaybackParameters
    ) -> CGVector {
        var offset = CGVector.zero

        for effect in effects {
            switch effect.kind {
            case .water, .foliage:
                let speed = effect.double(["speed", "frequency"], fallback: 1.0, at: time, settings: debugSettings)
                let amplitude = effect.double(["strength", "amplitude", "amount"], fallback: 8, at: time, settings: debugSettings)
                    * 0.12
                let verticalMask = Swift.max(0, 1 - abs(Double(normalizedPosition.y) - 0.58) * 2.3)
                let horizontalMask = Swift.max(0, 1 - abs(Double(normalizedPosition.x) - 0.5) * 1.6)
                let mask = verticalMask * horizontalMask
                let primaryWave = sin(time * speed * .pi * 2 + Double(normalizedPosition.y) * 13 + Double(normalizedPosition.x) * 5)
                let secondaryWave = cos(time * speed * .pi * 1.4 + Double(normalizedPosition.x) * 9)
                offset.dx += CGFloat(primaryWave * amplitude * mask)
                offset.dy += CGFloat(secondaryWave * amplitude * 0.18 * mask)

            case .iris:
                let amount = effect.double(["strength", "amount"], fallback: 0.018, at: time, settings: debugSettings)
                    * clipParameters.blend
                offset.dx += CGFloat((Double(normalizedPosition.x) - 0.5) * amount * clipParameters.phase * 42)
                offset.dy += CGFloat((Double(normalizedPosition.y) - 0.5) * amount * clipParameters.phase * 28)

            default:
                continue
            }
        }

        return offset
    }
}

private extension Array where Element == ScenePuppetModel.PartialVertex {
    var bounds: CGRect {
        guard let first else { return .zero }

        var minX = first.position.x
        var maxX = first.position.x
        var minY = first.position.y
        var maxY = first.position.y

        for vertex in dropFirst() {
            minX = Swift.min(minX, vertex.position.x)
            maxX = Swift.max(maxX, vertex.position.x)
            minY = Swift.min(minY, vertex.position.y)
            maxY = Swift.max(maxY, vertex.position.y)
        }

        return CGRect(
            x: minX,
            y: minY,
            width: Swift.max(maxX - minX, 1),
            height: Swift.max(maxY - minY, 1))
    }
}

private extension Data {
    func uint16LE(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 1 < count else { return nil }
        return UInt16(self[offset]) | (UInt16(self[offset + 1]) << 8)
    }

    func int16LE(at offset: Int) -> Int16? {
        uint16LE(at: offset).map { Int16(bitPattern: $0) }
    }

    func uint24LE(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 2 < count else { return nil }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
    }

    func uint32LE(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 3 < count else { return nil }
        return UInt32(self[offset])
            | (UInt32(self[offset + 1]) << 8)
            | (UInt32(self[offset + 2]) << 16)
            | (UInt32(self[offset + 3]) << 24)
    }

    func float32LE(at offset: Int) -> Float? {
        uint32LE(at: offset).map { Float(bitPattern: $0) }
    }

    func string(at offset: Int, length: Int) -> String? {
        guard offset >= 0, length >= 0, offset + length <= count else { return nil }
        return String(data: self[offset..<(offset + length)], encoding: .utf8)
    }

    func cString(startingAt offset: Int) -> String? {
        guard offset >= 0, offset < count else { return nil }
        guard let end = self[offset...].firstIndex(of: 0) else { return nil }
        return String(data: self[offset..<end], encoding: .utf8)
    }
}

private func normalize(weights: [CGFloat]) -> [CGFloat] {
    let total = weights.reduce(CGFloat.zero, +)
    guard total > 0 else { return weights }
    return weights.map { $0 / total }
}

private func triangleArea(_ points: [CGPoint]) -> CGFloat {
    guard points.count == 3 else { return 0 }

    return abs(
        (points[0].x * (points[1].y - points[2].y))
            + (points[1].x * (points[2].y - points[0].y))
            + (points[2].x * (points[0].y - points[1].y))) * 0.5
}

private func affineTransform(from source: [CGPoint], to destination: [CGPoint]) -> CGAffineTransform? {
    guard source.count == 3, destination.count == 3 else { return nil }

    let x0 = source[0].x
    let y0 = source[0].y
    let x1 = source[1].x
    let y1 = source[1].y
    let x2 = source[2].x
    let y2 = source[2].y

    let denominator = x0 * (y1 - y2) + x1 * (y2 - y0) + x2 * (y0 - y1)
    guard abs(denominator) > 0.0001 else { return nil }

    let u0 = destination[0].x
    let v0 = destination[0].y
    let u1 = destination[1].x
    let v1 = destination[1].y
    let u2 = destination[2].x
    let v2 = destination[2].y

    let a = (u0 * (y1 - y2) + u1 * (y2 - y0) + u2 * (y0 - y1)) / denominator
    let b = (v0 * (y1 - y2) + v1 * (y2 - y0) + v2 * (y0 - y1)) / denominator
    let c = (u0 * (x2 - x1) + u1 * (x0 - x2) + u2 * (x1 - x0)) / denominator
    let d = (v0 * (x2 - x1) + v1 * (x0 - x2) + v2 * (x1 - x0)) / denominator
    let tx = (u0 * (x1 * y2 - x2 * y1) + u1 * (x2 * y0 - x0 * y2) + u2 * (x0 * y1 - x1 * y0)) / denominator
    let ty = (v0 * (x1 * y2 - x2 * y1) + v1 * (x2 * y0 - x0 * y2) + v2 * (x0 * y1 - x1 * y0)) / denominator

    return CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty)
}

private func clampDouble(_ value: Double, min minimum: Double, max maximum: Double) -> Double {
    Swift.max(minimum, Swift.min(maximum, value))
}

private func clampCGFloat(_ value: CGFloat, min minimum: CGFloat, max maximum: CGFloat) -> CGFloat {
    Swift.max(minimum, Swift.min(maximum, value))
}
