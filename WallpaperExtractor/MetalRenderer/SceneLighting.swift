import Metal
import simd

/// The surface settings of a layer whose material reacts to the scene's lights.
struct SceneLayerLighting {
    var roughness: Float = 0.7
    var metallic: Float = 0
}

/// A light object. Any of its values can follow a user setting, an animation or a script.
struct SceneLight {
    enum Kind: String {
        case point = "lpoint", spot = "lspot", directional = "ldirectional"
    }

    let kind: Kind
    let transform: SceneTransformSource
    let visibility: [SceneObjectVisibility]
    let color, intensity, radius, exponent, innerCone, outerCone: SceneJSONValue?

    func sampled(at time: Double, settings: SceneRenderDebugSettings) -> SceneLighting.Light? {
        guard visibility.allSatisfy({ $0.isVisible(settings: settings) }) else { return nil }
        func number(_ value: SceneJSONValue?, _ fallback: Double) -> Float {
            Float(value?.sampledDouble(at: time, settings: settings) ?? fallback)
        }
        let rgb = (color?.sampledVector(at: time, settings: settings) ?? []) + [1, 1, 1]
        let place = transform.resolvedTransform(at: time, settings: settings)
        // Lights point along their own x axis.
        let tilt = transform.anglesValue?.sampledVector(at: time, settings: settings) ?? []
        let y = tilt.count > 1 ? Float(tilt[1]) : 0, z = Float(place.rotation)
        var light = SceneLighting.Light()
        light.color = SIMD4(SIMD3(Float(rgb[0]), Float(rgb[1]), Float(rgb[2])) * number(intensity, 1), number(exponent, 2))
        light.origin = SIMD4(Float(place.origin.x), Float(place.origin.y), Float(place.depth), max(1, number(radius, 1000)))
        light.direction = SIMD4(cos(y) * cos(z), cos(y) * sin(z), -sin(y), Float(kind == .directional ? 2 : kind == .spot ? 1 : 0))
        light.cone = SIMD4(cos(number(outerCone, 30) * .pi / 180), cos(number(innerCone, 20) * .pi / 180), 0, 0)
        return light
    }
}

/// Lights flat layers the way Wallpaper Engine's image material does. Normal maps, shadows and
/// light textures are not part of it.
enum SceneLighting {
    static let maximumLights = 16

    struct Light {
        /// Color times intensity, and the falloff exponent.
        var color = SIMD4<Float>()
        /// Position in scene space (y up), and the radius.
        var origin = SIMD4<Float>()
        /// Direction, and 0 for a point light, 1 for a spot, 2 for a directional light.
        var direction = SIMD4<Float>()
        /// Cosines of the outer and inner cone.
        var cone = SIMD4<Float>()
    }

    struct Surface {
        /// Ambient light, and the number of lights.
        var ambient: SIMD4<Float>
        /// Scene position of the picture's top left corner, and its roughness and metallic values.
        var corner: SIMD4<Float>
        /// Steps along the picture's width and height.
        var axes: SIMD4<Float>

        init(material: SceneLayerLighting, ambient: SIMD3<Float>, geometry: SceneLayerResolvedState,
            canvasHeight: Double, lightCount: Int) {
            self.ambient = SIMD4(ambient, Float(lightCount))
            let c = Float(cos(geometry.rotation)), s = Float(sin(geometry.rotation))
            let width = Float(geometry.size.width) * (geometry.flipX ? -1 : 1)
            let height = Float(geometry.size.height) * (geometry.flipY ? -1 : 1)
            let across = SIMD2(c, s) * width, down = SIMD2(s, -c) * height
            let center = SIMD2(Float(geometry.origin.x), Float(canvasHeight - geometry.origin.y))
            corner = SIMD4(lowHalf: center - across / 2 - down / 2, highHalf: SIMD2(material.roughness, material.metallic))
            axes = SIMD4(lowHalf: across, highHalf: down)
        }
    }

    static func makePipeline(_ context: MetalRenderContext) -> MTLRenderPipelineState? {
        guard let library = try? context.pipelineCache.library(source: source, key: "wallpaper-scene-lighting-v1"),
            let vertex = library.makeFunction(name: "litVertex"),
            let fragment = library.makeFunction(name: "litFragment") else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? context.device?.makeRenderPipelineState(descriptor: descriptor)
    }

    private static let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexIn { packed_float3 position; packed_float2 uv; packed_float2 auxiliary; };
        struct VertexOut { float4 position [[position]]; float2 uv; };
        struct Light { float4 color, origin, direction, cone; };
        struct Surface { float4 ambient, corner, axes; };

        vertex VertexOut litVertex(uint id [[vertex_id]], const device VertexIn *vertices [[buffer(0)]]) {
            return { float4(float3(vertices[id].position), 1), float2(vertices[id].uv) };
        }

        fragment float4 litFragment(VertexOut in [[stage_in]], texture2d<float> picture [[texture(0)]],
            sampler pictureSampler [[sampler(0)]], constant Surface &surface [[buffer(0)]],
            constant Light *lights [[buffer(1)]]) {
            float4 color = picture.sample(pictureSampler, in.uv);
            float3 position = float3(surface.corner.xy + surface.axes.xy * in.uv.x + surface.axes.zw * in.uv.y, 0);
            float roughness = surface.corner.z, metallic = surface.corner.w;
            float3 base = mix(float3(0.04), color.rgb, metallic);
            float3 sum = surface.ambient.rgb * color.rgb;
            for (int i = 0; i < int(surface.ambient.w); ++i) {
                constant Light &light = lights[i];
                float3 toLight = light.direction.w > 1.5 ? -light.direction.xyz : light.origin.xyz - position;
                float distance = max(length(toLight), 0.0001);
                float3 L = toLight / distance;
                float3 radiance = light.color.rgb;
                if (light.direction.w < 1.5) radiance *= pow(saturate(1 - distance / light.origin.w), light.color.w);
                if (light.direction.w > 0.5 && light.direction.w < 1.5)
                    radiance *= smoothstep(light.cone.x, max(light.cone.y, light.cone.x + 0.0001), -dot(L, light.direction.xyz));
                // The surface and the view both face straight out of the screen.
                float NL = max(L.z, 0.0);
                float3 H = normalize(float3(0, 0, 1) + L);
                float r4 = pow(roughness, 4.0), d = H.z * H.z * (r4 - 1) + 1;
                float distribution = r4 / max(M_PI_F * d * d, 0.000001);
                float k = (roughness + 1) * (roughness + 1) / 8;
                float geometry = max(NL, 0.001) / (max(NL, 0.001) * (1 - k) + k);
                float3 fresnel = base + (1 - base) * pow(max(1 - H.z, 0.001), 5.0);
                float3 specular = distribution * geometry * fresnel / max(4 * NL, 0.001);
                float3 diffuse = (1 - metallic) * (1 - fresnel) * color.rgb / M_PI_F;
                sum += (diffuse + specular) * radiance * NL;
            }
            return float4(saturate(sum), color.a);
        }
        """
}
