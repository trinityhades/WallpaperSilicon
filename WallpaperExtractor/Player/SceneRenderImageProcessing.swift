import AppKit
import CoreImage
import Metal
import MetalKit
import SwiftUI

private final class SceneMetalShakeRenderer {
    struct Parameters {
        var outputSize: SIMD2<Float>
        var time: Float
        var speed: Float
        var amp: Float
        var friction: SIMD2<Float>
        var bounds: SIMD2<Float>
        var directionMode: Float
        var useTimeOffset: Float
        var useMask: Float
    }

    private let device: MTLDevice
    private let pipelineState: MTLComputePipelineState
    private let samplerState: MTLSamplerState

    init?(device: MTLDevice) {
        self.device = device
        guard
            let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
            let function = library.makeFunction(name: "shakeWarpKernel"),
            let pipelineState = try? device.makeComputePipelineState(function: function)
        else {
            return nil
        }
        self.pipelineState = pipelineState

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .notMipmapped
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let samplerState = device.makeSamplerState(descriptor: samplerDescriptor) else {
            return nil
        }
        self.samplerState = samplerState
    }

    func encode(
        commandBuffer: MTLCommandBuffer,
        sourceTexture: MTLTexture,
        flowTexture: MTLTexture,
        timeOffsetTexture: MTLTexture,
        maskTexture: MTLTexture,
        destinationTexture: MTLTexture,
        parameters: Parameters
    ) -> Bool {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return false
        }
        encoder.setComputePipelineState(pipelineState)
        encoder.setTexture(sourceTexture, index: 0)
        encoder.setTexture(flowTexture, index: 1)
        encoder.setTexture(timeOffsetTexture, index: 2)
        encoder.setTexture(maskTexture, index: 3)
        encoder.setTexture(destinationTexture, index: 4)
        var params = parameters
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setSamplerState(samplerState, index: 0)

        let w = pipelineState.threadExecutionWidth
        let h = max(1, pipelineState.maxTotalThreadsPerThreadgroup / max(1, w))
        let threadsPerThreadgroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(
            width: destinationTexture.width,
            height: destinationTexture.height,
            depth: 1)
        encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
        encoder.endEncoding()
        return true
    }

    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Parameters {
            float2 outputSize;
            float time;
            float speed;
            float amp;
            float2 friction;
            float2 bounds;
            float directionMode;
            float useTimeOffset;
            float useMask;
        };

        kernel void shakeWarpKernel(
            texture2d<float, access::sample> sourceTexture [[texture(0)]],
            texture2d<float, access::sample> flowTexture [[texture(1)]],
            texture2d<float, access::sample> timeOffsetTexture [[texture(2)]],
            texture2d<float, access::sample> maskTexture [[texture(3)]],
            texture2d<float, access::write> destinationTexture [[texture(4)]],
            constant Parameters& params [[buffer(0)]],
            sampler sourceSampler [[sampler(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= destinationTexture.get_width() || gid.y >= destinationTexture.get_height()) {
                return;
            }

            float2 d = float2(gid) + 0.5;
            float2 uv = d / params.outputSize;

            float phase = 0.0;
            if (params.useTimeOffset > 0.5) {
                phase = timeOffsetTexture.sample(sourceSampler, uv).r * 6.28318530718;
            }

            float2 flowColors = flowTexture.sample(sourceSampler, uv).rg;
            float2 flowMask = (flowColors - float2(0.498)) * 2.0;

            float t = params.speed * params.time + phase;
            float shaped = sin(fract(t / 6.28318530718) * 6.28318530718);
            shaped = shaped * 0.498 + 0.5;
            float base = step(0.0, cos(t));
            shaped = mix(
                1.0 - pow(max(0.0, 1.0 - shaped), max(params.friction.x, 0.01)),
                pow(clamp(shaped, 0.0, 1.0), max(params.friction.y, 0.01)),
                base);

            float boundsInv = 1.0 / max(0.0001, params.bounds.y - params.bounds.x);
            float offset = clamp((shaped - params.bounds.x) * boundsInv, 0.0, 1.0);

            if (params.directionMode < 0.5) {
                offset = offset * 2.0 - 1.0;
            } else if (params.directionMode > 1.5) {
                offset = offset - 1.0;
            }

            float2 pixelOffset = offset * params.amp * params.amp * flowMask * params.outputSize;
            float2 sampleUV = clamp((d + pixelOffset) / max(float2(1.0), params.outputSize), 0.0, 1.0);
            float4 warped = sourceTexture.sample(sourceSampler, sampleUV);

            if (params.useMask > 0.5) {
                float mask = clamp(maskTexture.sample(sourceSampler, sampleUV).r, 0.0, 1.0);
                float4 original = sourceTexture.sample(sourceSampler, uv);
                warped = mix(original, warped, mask);
            }

            warped = clamp(warped, 0.0, 1.0);
            warped.rgb *= warped.a;
            destinationTexture.write(warped, gid);
        }
        """
}

private final class SceneMetalWaterRenderer {
    struct Parameters {
        var outputSize: SIMD2<Float>
        var time: Float
        var speed: Float
        var strength: Float
        var phaseScale: Float
        var usePhase: Float
    }

    private let pipelineState: MTLComputePipelineState
    private let samplerState: MTLSamplerState

    init?(device: MTLDevice) {
        guard
            let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
            let function = library.makeFunction(name: "waterWarpKernel"),
            let pipelineState = try? device.makeComputePipelineState(function: function)
        else {
            return nil
        }
        self.pipelineState = pipelineState

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .notMipmapped
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let samplerState = device.makeSamplerState(descriptor: samplerDescriptor) else {
            return nil
        }
        self.samplerState = samplerState
    }

    func encode(
        commandBuffer: MTLCommandBuffer,
        sourceTexture: MTLTexture,
        flowTexture: MTLTexture,
        phaseTexture: MTLTexture,
        destinationTexture: MTLTexture,
        parameters: Parameters
    ) -> Bool {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return false
        }
        encoder.setComputePipelineState(pipelineState)
        encoder.setTexture(sourceTexture, index: 0)
        encoder.setTexture(flowTexture, index: 1)
        encoder.setTexture(phaseTexture, index: 2)
        encoder.setTexture(destinationTexture, index: 3)
        var params = parameters
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setSamplerState(samplerState, index: 0)

        let w = pipelineState.threadExecutionWidth
        let h = max(1, pipelineState.maxTotalThreadsPerThreadgroup / max(1, w))
        let threadsPerThreadgroup = MTLSize(width: w, height: h, depth: 1)
        let threadsPerGrid = MTLSize(
            width: destinationTexture.width,
            height: destinationTexture.height,
            depth: 1)
        encoder.dispatchThreads(threadsPerGrid, threadsPerThreadgroup: threadsPerThreadgroup)
        encoder.endEncoding()
        return true
    }

    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Parameters {
            float2 outputSize;
            float time;
            float speed;
            float strength;
            float phaseScale;
            float usePhase;
        };

        kernel void waterWarpKernel(
            texture2d<float, access::sample> sourceTexture [[texture(0)]],
            texture2d<float, access::sample> flowTexture [[texture(1)]],
            texture2d<float, access::sample> phaseTexture [[texture(2)]],
            texture2d<float, access::write> destinationTexture [[texture(3)]],
            constant Parameters& params [[buffer(0)]],
            sampler sourceSampler [[sampler(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= destinationTexture.get_width() || gid.y >= destinationTexture.get_height()) {
                return;
            }

            float2 d = float2(gid) + 0.5;
            float2 uv = d / max(float2(1.0), params.outputSize);
            float2 flow = flowTexture.sample(sourceSampler, uv).rg;
            flow = (flow - float2(0.498, 0.498)) * 2.0;

            float phase = 0.0;
            if (params.usePhase > 0.5) {
                phase = phaseTexture.sample(sourceSampler, uv * params.phaseScale).r;
            }

            float wave = sin((params.time * params.speed + phase) * 6.28318530718);
            float2 pixelOffset = flow * wave * params.strength * params.outputSize * 0.08;
            float2 sampleUV = clamp((d + pixelOffset) / max(float2(1.0), params.outputSize), 0.0, 1.0);

            float4 color = clamp(sourceTexture.sample(sourceSampler, sampleUV), 0.0, 1.0);
            color.rgb *= color.a;
            destinationTexture.write(color, gid);
        }
        """
}

private final class SceneMetalVHSRenderer {
    struct Parameters {
        var outputSize: SIMD2<Float>
        var time: Float
        var noiseAlpha: Float
        var saturation: Float
        var contrast: Float
    }

    private let pipelineState: MTLComputePipelineState
    private let samplerState: MTLSamplerState

    init?(device: MTLDevice) {
        guard
            let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
            let function = library.makeFunction(name: "vhsKernel"),
            let pipelineState = try? device.makeComputePipelineState(function: function)
        else {
            return nil
        }
        self.pipelineState = pipelineState

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let samplerState = device.makeSamplerState(descriptor: samplerDescriptor) else {
            return nil
        }
        self.samplerState = samplerState
    }

    func encode(
        commandBuffer: MTLCommandBuffer,
        sourceTexture: MTLTexture,
        destinationTexture: MTLTexture,
        parameters: Parameters
    ) -> Bool {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return false
        }
        encoder.setComputePipelineState(pipelineState)
        encoder.setTexture(sourceTexture, index: 0)
        encoder.setTexture(destinationTexture, index: 1)
        var params = parameters
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setSamplerState(samplerState, index: 0)

        let w = pipelineState.threadExecutionWidth
        let h = max(1, pipelineState.maxTotalThreadsPerThreadgroup / max(1, w))
        encoder.dispatchThreads(
            MTLSize(width: destinationTexture.width, height: destinationTexture.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        encoder.endEncoding()
        return true
    }

    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Parameters {
            float2 outputSize;
            float time;
            float noiseAlpha;
            float saturation;
            float contrast;
        };

        inline float hash21(float2 p) {
            p = fract(p * float2(123.34, 456.21));
            p += dot(p, p + 45.32);
            return fract(p.x * p.y);
        }

        kernel void vhsKernel(
            texture2d<float, access::sample> sourceTexture [[texture(0)]],
            texture2d<float, access::write> destinationTexture [[texture(1)]],
            constant Parameters& params [[buffer(0)]],
            sampler linearSampler [[sampler(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= destinationTexture.get_width() || gid.y >= destinationTexture.get_height()) {
                return;
            }

            float2 uv = (float2(gid) + 0.5) / max(float2(1.0), params.outputSize);
            float4 src = sourceTexture.sample(linearSampler, uv);
            float3 color = src.rgb;

            float luma = dot(color, float3(0.299, 0.587, 0.114));
            color = mix(float3(luma), color, params.saturation);
            color = (color - 0.5) * params.contrast + 0.5;
            color += float3(-0.01);

            float n = hash21(float2(gid) + params.time * float2(29.0, 17.0));
            float grain = (n - 0.5) * min(0.25, params.noiseAlpha) * 0.8;
            color += (2.0 * color - 1.0) * grain;

            float4 outColor = float4(clamp(color, 0.0, 1.0), clamp(src.a, 0.0, 1.0));
            outColor.rgb *= outColor.a;
            destinationTexture.write(outColor, gid);
        }
        """
}

private final class SceneMetalIrisRenderer {
    struct Parameters {
        var outputSize: SIMD2<Float>
        var offsetPixels: SIMD2<Float>
        var useMask: Float
    }

    private let pipelineState: MTLComputePipelineState
    private let samplerState: MTLSamplerState

    init?(device: MTLDevice) {
        guard
            let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
            let function = library.makeFunction(name: "irisKernel"),
            let pipelineState = try? device.makeComputePipelineState(function: function)
        else {
            return nil
        }
        self.pipelineState = pipelineState

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let samplerState = device.makeSamplerState(descriptor: samplerDescriptor) else {
            return nil
        }
        self.samplerState = samplerState
    }

    func encode(
        commandBuffer: MTLCommandBuffer,
        sourceTexture: MTLTexture,
        maskTexture: MTLTexture,
        destinationTexture: MTLTexture,
        parameters: Parameters
    ) -> Bool {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return false
        }
        encoder.setComputePipelineState(pipelineState)
        encoder.setTexture(sourceTexture, index: 0)
        encoder.setTexture(maskTexture, index: 1)
        encoder.setTexture(destinationTexture, index: 2)
        var params = parameters
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setSamplerState(samplerState, index: 0)

        let w = pipelineState.threadExecutionWidth
        let h = max(1, pipelineState.maxTotalThreadsPerThreadgroup / max(1, w))
        encoder.dispatchThreads(
            MTLSize(width: destinationTexture.width, height: destinationTexture.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        encoder.endEncoding()
        return true
    }

    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Parameters {
            float2 outputSize;
            float2 offsetPixels;
            float useMask;
        };

        kernel void irisKernel(
            texture2d<float, access::sample> sourceTexture [[texture(0)]],
            texture2d<float, access::sample> maskTexture [[texture(1)]],
            texture2d<float, access::write> destinationTexture [[texture(2)]],
            constant Parameters& params [[buffer(0)]],
            sampler linearSampler [[sampler(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= destinationTexture.get_width() || gid.y >= destinationTexture.get_height()) {
                return;
            }

            float2 d = float2(gid) + 0.5;
            float2 uv = d / max(float2(1.0), params.outputSize);
            float mask = params.useMask > 0.5 ? clamp(maskTexture.sample(linearSampler, uv).r, 0.0, 1.0) : 1.0;
            float2 shiftedUV = clamp((d + params.offsetPixels * mask) / max(float2(1.0), params.outputSize), 0.0, 1.0);
            float4 color = clamp(sourceTexture.sample(linearSampler, shiftedUV), 0.0, 1.0);
            color.rgb *= color.a;
            destinationTexture.write(color, gid);
        }
        """
}

private final class SceneMetalEffectStackRenderer {
    enum EffectType: Float {
        case shake = 1
        case water = 2
        case pulse = 3
        case foliage = 4
        case blur = 5
        case tint = 6
        case vhs = 7
        case filmGrain = 8
        case shine = 9
        case iris = 10
        case refraction = 11
        case blend = 12
        case chromatic = 13
        case contrast = 14
        case godRays = 15
        case baseMask = 16
        case rotate2D = 17
        case clouds = 18
        case lightShafts = 19
        case skew = 20
        case genericImage = 21
        case caustics = 22
        case shimmer = 23
        case audioBar = 24
        case fluidSimulation = 25
        case scroll = 26
        case waterWaves = 27
        case opacity = 28
        case waterRipple = 29
        case blendGradient = 30
        case colorKey = 31
        case fishEye = 32
        case edgeDetection = 33
        case cursorRipple = 34
        case depthParallax = 35
        case fire = 36
        case glitter = 37
        case motionBlur = 38
        case blurPrecise = 39
        case blurRadial = 40
        case nitro = 41
        case perspective = 42
        case reflection = 43
        case swing = 44
        case transform = 45
        case twirl = 46
        case xray = 47
    }

    struct Parameters {
        var outputSize: SIMD2<Float>
        var time: Float
        var effectType: Float
        var reserved: Float = 0
        var p0: SIMD4<Float> = .zero
        var p1: SIMD4<Float> = .zero
        var p2: SIMD4<Float> = .zero
        var p3: SIMD4<Float> = .zero
        var flags: SIMD4<Float> = .zero
    }

    private let pipelineState: MTLComputePipelineState
    private let samplerState: MTLSamplerState

    init?(device: MTLDevice) {
        guard
            let library = try? device.makeLibrary(source: Self.shaderSource, options: nil),
            let function = library.makeFunction(name: "sceneEffectStackKernel"),
            let pipelineState = try? device.makeComputePipelineState(function: function)
        else {
            return nil
        }
        self.pipelineState = pipelineState

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.mipFilter = .notMipmapped
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let samplerState = device.makeSamplerState(descriptor: samplerDescriptor) else {
            return nil
        }
        self.samplerState = samplerState
    }

    func encode(
        commandBuffer: MTLCommandBuffer,
        sourceTexture: MTLTexture,
        auxTexture: MTLTexture,
        auxTexture2: MTLTexture,
        maskTexture: MTLTexture,
        destinationTexture: MTLTexture,
        parameters: Parameters
    ) -> Bool {
        guard let encoder = commandBuffer.makeComputeCommandEncoder() else {
            return false
        }
        encoder.setComputePipelineState(pipelineState)
        encoder.setTexture(sourceTexture, index: 0)
        encoder.setTexture(auxTexture, index: 1)
        encoder.setTexture(auxTexture2, index: 2)
        encoder.setTexture(maskTexture, index: 3)
        encoder.setTexture(destinationTexture, index: 4)
        var params = parameters
        encoder.setBytes(&params, length: MemoryLayout<Parameters>.stride, index: 0)
        encoder.setSamplerState(samplerState, index: 0)

        let w = pipelineState.threadExecutionWidth
        let h = max(1, pipelineState.maxTotalThreadsPerThreadgroup / max(1, w))
        encoder.dispatchThreads(
            MTLSize(width: destinationTexture.width, height: destinationTexture.height, depth: 1),
            threadsPerThreadgroup: MTLSize(width: w, height: h, depth: 1))
        encoder.endEncoding()
        return true
    }

    private static let shaderSource = """
        #include <metal_stdlib>
        using namespace metal;

        struct Parameters {
            float2 outputSize;
            float time;
            float effectType;
            float reserved;
            float4 p0;
            float4 p1;
            float4 p2;
            float4 p3;
            float4 flags;
        };

        inline float hash21(float2 p) {
            p = fract(p * float2(123.34, 456.21));
            p += dot(p, p + 45.32);
            return fract(p.x * p.y);
        }

        inline float4 sampleClamped(texture2d<float, access::sample> texture, sampler s, float2 uv) {
            return texture.sample(s, clamp(uv, 0.0, 1.0));
        }

        inline float luma(float3 color) {
            return dot(color, float3(0.299, 0.587, 0.114));
        }

        inline float3 screenBlend(float3 base, float3 top) {
            return 1.0 - (1.0 - base) * (1.0 - top);
        }

        inline float3 softLight(float3 base, float3 top) {
            return mix(
                2.0 * base * top + base * base * (1.0 - 2.0 * top),
                sqrt(max(base, 0.0)) * (2.0 * top - 1.0) + 2.0 * base * (1.0 - top),
                step(0.5, top));
        }

        inline float opacityMaskSample(texture2d<float, access::sample> maskTexture, sampler s, float2 uv) {
            float4 mask = maskTexture.sample(s, uv);
            float rgbMask = max(mask.r, max(mask.g, mask.b));
            float alphaMask = mask.a < 0.999 ? mask.a : 0.0;
            return clamp(max(rgbMask, alphaMask), 0.0, 1.0);
        }

        inline float3 colorBlend(float3 base, float3 top) {
            float baseLuma = luma(base);
            float topLuma = max(luma(top), 0.001);
            return clamp(top * (baseLuma / topLuma), 0.0, 1.0);
        }

        inline float3 applyImageBlend(int mode, float3 base, float3 top) {
            if (mode == 6 || mode == 9 || mode == 11) {
                return screenBlend(base, top);
            }
            if (mode == 21 || mode == 31) {
                return clamp(base + top, 0.0, 1.0);
            }
            if (mode == 28) {
                return base * top;
            }
            if (mode == 30) {
                return colorBlend(base, top);
            }
            if (mode == 32) {
                return softLight(base, top);
            }
            return top;
        }

        inline float4 maskedMix(float4 original, float4 changed, texture2d<float, access::sample> maskTexture, sampler s, float2 uv, float useMask, float opacity) {
            float mask = useMask > 0.5 ? opacityMaskSample(maskTexture, s, uv) : 1.0;
            return mix(original, changed, clamp(mask * opacity, 0.0, 1.0));
        }

        inline float4 gaussian(texture2d<float, access::sample> source, sampler s, float2 uv, float2 texel, float radius) {
            float r = max(radius, 0.0);
            if (r < 0.5) {
                return source.sample(s, uv);
            }
            float4 sum = float4(0.0);
            float weightSum = 0.0;
            for (int y = -4; y <= 4; y++) {
                for (int x = -4; x <= 4; x++) {
                    float2 offset = float2(x, y);
                    float w = exp(-dot(offset, offset) / 10.0);
                    sum += source.sample(s, clamp(uv + offset * texel * r * 0.35, 0.0, 1.0)) * w;
                    weightSum += w;
                }
            }
            return sum / max(weightSum, 0.0001);
        }

        kernel void sceneEffectStackKernel(
            texture2d<float, access::sample> sourceTexture [[texture(0)]],
            texture2d<float, access::sample> auxTexture [[texture(1)]],
            texture2d<float, access::sample> auxTexture2 [[texture(2)]],
            texture2d<float, access::sample> maskTexture [[texture(3)]],
            texture2d<float, access::write> destinationTexture [[texture(4)]],
            constant Parameters& params [[buffer(0)]],
            sampler linearSampler [[sampler(0)]],
            uint2 gid [[thread_position_in_grid]]
        ) {
            if (gid.x >= destinationTexture.get_width() || gid.y >= destinationTexture.get_height()) {
                return;
            }

            float2 pixel = float2(gid) + 0.5;
            float2 outputSize = max(params.outputSize, float2(1.0));
            float2 uv = pixel / outputSize;
            float2 texel = 1.0 / outputSize;
            float4 original = sourceTexture.sample(linearSampler, uv);
            float4 result = original;
            int effectType = int(round(params.effectType));

            if (effectType == 1) {
                float speed = params.p0.x;
                float amp = params.p0.y;
                float2 friction = max(params.p0.zw, float2(0.01));
                float2 bounds = params.p1.xy;
                float directionMode = params.p1.z;
                float phase = params.flags.x > 0.5 ? auxTexture2.sample(linearSampler, uv).r * 6.28318530718 : 0.0;
                float2 flowColors = auxTexture.sample(linearSampler, uv).rg;
                float2 flowMask = (flowColors - float2(0.498)) * 2.0;
                float localTime = params.p3.x > 0.5 ? params.p3.y : params.time;
                float t = speed * localTime + phase;
                float shaped = sin(fract(t / 6.28318530718) * 6.28318530718);
                shaped = shaped * 0.498 + 0.5;
                float base = step(0.0, cos(t));
                shaped = mix(
                    1.0 - pow(max(0.0, 1.0 - shaped), friction.x),
                    pow(clamp(shaped, 0.0, 1.0), friction.y),
                    base);
                float offset = clamp((shaped - bounds.x) / max(0.0001, bounds.y - bounds.x), 0.0, 1.0);
                if (directionMode < 0.5) {
                    offset = offset * 2.0 - 1.0;
                } else if (directionMode > 1.5) {
                    offset = offset - 1.0;
                }
                float2 sampleUV = clamp((pixel + offset * amp * amp * flowMask * outputSize) / outputSize, 0.0, 1.0);
                result = sourceTexture.sample(linearSampler, sampleUV);
                result = maskedMix(original, result, maskTexture, linearSampler, sampleUV, params.flags.y, 1.0);
            } else if (effectType == 2) {
                float speed = params.p0.x;
                float strength = params.p0.y;
                float phaseScale = params.p0.z;
                float4 flowSample = auxTexture.sample(linearSampler, uv);
                float2 flow = (flowSample.rg - float2(0.498, 0.498)) * 2.0;
                float flowAmount = clamp(length(flow), 0.0, 1.0);
                if (flowSample.a < 0.999) {
                    flowAmount *= flowSample.a;
                }
                if (params.flags.z > 0.5) {
                    float flowPhase = params.flags.x > 0.5 ? auxTexture2.sample(linearSampler, uv * phaseScale).r : 0.0;
                    float4 cycles = fract(float4(
                        params.time * speed,
                        params.time * speed + 0.5,
                        params.time * speed + 0.25,
                        params.time * speed + 0.75));
                    float blend0 = 2.0 * abs(cycles.x - 0.5);
                    float blend1 = 2.0 * abs(cycles.z - 0.5);
                    cycles -= 0.5;
                    float2 offset0 = flow * strength * 0.1 * cycles.x;
                    float2 offset1 = flow * strength * 0.1 * cycles.y;
                    float2 offset2 = flow * strength * 0.1 * cycles.z;
                    float2 offset3 = flow * strength * 0.1 * cycles.w;
                    float4 flowA = mix(
                        sourceTexture.sample(linearSampler, clamp(uv + offset0, 0.0, 1.0)),
                        sourceTexture.sample(linearSampler, clamp(uv + offset1, 0.0, 1.0)),
                        blend0);
                    float4 flowB = mix(
                        sourceTexture.sample(linearSampler, clamp(uv + offset2, 0.0, 1.0)),
                        sourceTexture.sample(linearSampler, clamp(uv + offset3, 0.0, 1.0)),
                        blend1);
                    result = mix(original, mix(flowA, flowB, smoothstep(0.2, 0.8, flowPhase)), flowAmount);
                } else {
                    float phase = params.flags.x > 0.5 ? auxTexture2.sample(linearSampler, uv * phaseScale).r : 0.0;
                    float wave = sin((params.time * speed + phase) * 6.28318530718);
                    float2 sampleUV = clamp((pixel + flow * wave * strength * outputSize * 0.08) / outputSize, 0.0, 1.0);
                    result = sourceTexture.sample(linearSampler, sampleUV);
                    result = mix(original, result, flowAmount);
                }
                result = maskedMix(original, result, maskTexture, linearSampler, uv, params.flags.y, 1.0);
            } else if (effectType == 27) {
                float speed = params.p0.x;
                float scale = params.p0.y;
                float exponent = max(params.p0.z, 0.01);
                float strength = params.p0.w * params.p0.w;
                float2 direction = normalize(params.p1.xy);
                float2 direction2 = normalize(params.p1.zw);
                float2 maskUV = uv * max(params.p2.xy, float2(0.0001));
                float2 timeUV = uv * max(params.p2.zw, float2(0.0001));
                float mask = params.flags.y > 0.5 ? opacityMaskSample(auxTexture, linearSampler, maskUV) : 1.0;
                float timeOffset = params.flags.x > 0.5 ? auxTexture2.sample(linearSampler, timeUV).r * 6.28318530718 : 0.0;
                float distance = params.time * speed + dot(uv, direction) * scale + timeOffset;
                float value = sin(distance);
                float wave = sign(value) * pow(abs(value), exponent);
                float2 offset = float2(direction.y, -direction.x);
                float2 sampleUV = uv + wave * offset * strength * mask;
                if (params.flags.z > 0.5) {
                    float distance2 = (params.time + params.p3.w) * params.p3.x + dot(uv, direction2) * params.p3.y + timeOffset;
                    float value2 = sin(distance2);
                    float wave2 = sign(value2) * pow(abs(value2), max(params.p3.z, 0.01));
                    sampleUV = uv + wave * wave2 * offset * strength * mask;
                }
                result = sourceTexture.sample(linearSampler, clamp(sampleUV, 0.0, 1.0));
                result = mix(original, result, clamp(mask, 0.0, 1.0));
            } else if (effectType == 3) {
                float speed = params.p0.x;
                float amount = params.p0.y;
                float phase = params.p0.z;
                float power = max(params.p0.w, 0.01);
                float noiseAmount = params.p1.x;
                float noiseSpeed = params.p1.y;
                float2 bounds = params.p1.zw;
                float pulseInput = sin(params.time * speed + phase) * 0.5 + 0.5;
                float pulse = smoothstep(bounds.x, bounds.y, pulseInput);
                pulse = clamp(pow(max(0.0, pulse * amount + (sin(params.time * noiseSpeed * 6.0) * 0.5 + 0.5) * noiseAmount), power), 0.0, 1.0);
                float3 tint = mix(params.p2.rgb, params.flags.xyz, pulse);
                result.rgb = mix(result.rgb, result.rgb * tint, pulse);
                result.a *= mix(1.0, pulse, params.flags.w);
                result = maskedMix(original, result, maskTexture, linearSampler, uv, params.p2.w, 1.0);
            } else if (effectType == 4) {
                float strength = params.p0.x;
                float ratio = params.p0.y;
                float speed = params.p0.z * 3.0;
                float phase = params.p0.w;
                float direction = params.p1.x;
                float noiseScale = max(params.p1.y, 0.005);
                float2 noiseUV = uv * noiseScale;
                float3 noise = params.flags.y > 0.5
                    ? auxTexture.sample(linearSampler, fract(noiseUV)).rgb
                    : float3(
                        hash21(noiseUV * outputSize + 11.0),
                        hash21(noiseUV * outputSize + 29.0),
                        hash21(noiseUV * outputSize + 47.0));
                float mask = params.flags.x > 0.5 ? opacityMaskSample(maskTexture, linearSampler, uv) : 1.0;
                float amp = strength * strength * 0.005 * mask * original.a;
                float aspect = max(0.0001, (outputSize.x / max(outputSize.y, 1.0)) * max(ratio, 0.01));
                float s = sin(direction);
                float c = cos(direction);
                float2 directionWeight = float2((1.0 / aspect) * c - aspect * s, (1.0 / aspect) * s + aspect * c);
                float2 rotatedUV = float2(uv.x * c - uv.y * s, uv.x * s + uv.y * c);
                float phaseValue = (noise.g * 6.28318530718 + rotatedUV.x * 10.0 + rotatedUV.y * 5.0) * phase;
                float4 sines = sin(phaseValue + speed * params.time * float4(1.0, -0.16161616, 0.0083333, -0.00019841));
                float4 csines = sin(0.4 + phaseValue + speed * params.time * float4(-0.5, 0.041666666, -0.0013888889, 0.000024801587));
                float safePower = max(params.p1.z, 0.01);
                sines = pow(abs(sines), float4(safePower)) * sign(sines);
                csines = pow(abs(csines), float4(safePower)) * sign(csines);
                float2 sampleUV = clamp(
                    uv + float2(dot(sines, float4(amp)) * directionWeight.x, dot(csines, float4(amp)) * directionWeight.y),
                    0.0,
                    1.0);
                result = sourceTexture.sample(linearSampler, sampleUV);
            } else if (effectType == 5) {
                float4 blurred = gaussian(sourceTexture, linearSampler, uv, texel, params.p0.x);
                if (params.flags.y > 0.5) {
                    float2 offsetUV = params.p1.xy / outputSize;
                    float4 offsetBlur = gaussian(sourceTexture, linearSampler, clamp(uv - offsetUV, 0.0, 1.0), texel, params.p0.x);
                    float mask = params.flags.x > 0.5 ? opacityMaskSample(maskTexture, linearSampler, uv) : 1.0;
                    float shadowVisibility = 1.0 - smoothstep(0.02, 0.85, original.a);
                    float alpha = clamp(params.p0.y * mask * offsetBlur.a * shadowVisibility, 0.0, 1.0);
                    float3 compositeColor = params.p2.rgb;
                    result.rgb = mix(original.rgb, compositeColor, alpha);
                    result.a = max(original.a, alpha);
                } else {
                    result = blurred;
                    result = maskedMix(original, result, maskTexture, linearSampler, uv, params.flags.x, params.p0.y);
                }
            } else if (effectType == 6) {
                float mask = params.flags.x > 0.5 ? opacityMaskSample(maskTexture, linearSampler, uv) : 1.0;
                if (params.flags.y > 0.5) {
                    mask = 1.0 - mask;
                }
                float opacity = clamp(params.p0.w * mask, 0.0, 1.0);
                float3 tintColor = clamp(params.p0.rgb, 0.0, 1.0);
                int mode = int(round(params.p1.x));
                result.rgb = mix(original.rgb, applyImageBlend(mode, original.rgb, tintColor), opacity);
            } else if (effectType == 7) {
                float l = luma(result.rgb);
                result.rgb = mix(float3(l), result.rgb, params.p0.y);
                result.rgb = (result.rgb - 0.5) * params.p0.z + 0.5 - 0.01;
                float n = hash21(float2(gid) + params.time * float2(29.0, 17.0));
                result.rgb += (2.0 * result.rgb - 1.0) * ((n - 0.5) * min(0.25, params.p0.x) * 0.8);
                result.rgb = clamp(result.rgb, 0.0, 1.0);
            } else if (effectType == 8) {
                float n = hash21(float2(gid) * max(params.p0.y, 0.25) + params.time * float2(41.0, 29.0));
                float grain = (n - 0.5) * params.p0.x;
                result.rgb = softLight(result.rgb, clamp(result.rgb + grain, 0.0, 1.0));
            } else if (effectType == 9) {
                float4 glow = gaussian(sourceTexture, linearSampler, uv, texel, params.p0.x);
                float mask = params.flags.x > 0.5
                    ? opacityMaskSample(maskTexture, linearSampler, uv)
                    : smoothstep(params.p1.x, 1.0, luma(original.rgb));
                float noise = hash21(uv * max(params.p1.y, 1.0) + params.time * params.p1.z);
                mask *= mix(1.0, noise, clamp(params.p1.w, 0.0, 1.0));
                float sourceHighlight = smoothstep(params.p1.x, 1.0, luma(glow.rgb));
                float intensity = clamp((mask + sourceHighlight * 0.35) * params.p0.y, 0.0, 4.0);
                float3 shineColor = max(params.p2.rgb, float3(0.001));
                result.rgb = screenBlend(result.rgb, glow.rgb * shineColor * intensity);
                result.rgb = screenBlend(result.rgb, shineColor * mask * params.p0.y * 0.35);
            } else if (effectType == 10) {
                float mask = params.flags.x > 0.5 ? maskTexture.sample(linearSampler, uv).r : 1.0;
                result = sourceTexture.sample(linearSampler, clamp(uv + params.p0.xy * mask / outputSize, 0.0, 1.0));
            } else if (effectType == 11) {
                float2 normal = auxTexture.sample(linearSampler, uv * max(params.p0.zw, float2(0.01))).rg * 2.0 - 1.0;
                result = sourceTexture.sample(linearSampler, clamp(uv + normal * params.p0.xy, 0.0, 1.0));
                result = maskedMix(original, result, maskTexture, linearSampler, uv, params.flags.x, 1.0);
            } else if (effectType == 12) {
                float2 blendUV = uv;
                float transformClip = 1.0;
                if (params.flags.y > 0.5) {
                    float2 sourceSize = outputSize;
                    float2 blendSize = float2(
                        float(max(auxTexture.get_width(), 1u)),
                        float(max(auxTexture.get_height(), 1u)));
                    float2 transformOffset = (params.p1.xy - (sourceSize - blendSize) * 0.5) / sourceSize;
                    blendUV -= transformOffset;
                    blendUV -= 0.5;

                    float s = sin(params.p1.z);
                    float c = cos(params.p1.z);
                    blendUV = float2(blendUV.x * c - blendUV.y * s, blendUV.x * s + blendUV.y * c);
                    blendUV *= (sourceSize / blendSize) / max(params.p1.w, 0.001);
                    blendUV += 0.5;

                    if (params.flags.z > 0.5 && params.flags.z < 1.5) {
                        blendUV = fract(blendUV);
                    } else if (params.flags.z > 1.5) {
                        blendUV = clamp(blendUV, 0.0, 1.0);
                    } else {
                        float2 inRange = step(float2(0.0), blendUV) * step(blendUV, float2(1.0));
                        transformClip = inRange.x * inRange.y;
                    }
                }

                float4 top = auxTexture.sample(linearSampler, clamp(blendUV, 0.0, 1.0));
                float opacity =
                    params.p0.x
                    * transformClip
                    * (params.flags.x > 0.5 ? opacityMaskSample(maskTexture, linearSampler, uv) : 1.0);
                int mode = int(round(params.p0.y));
                float3 blended = applyImageBlend(mode, original.rgb, top.rgb);
                result = float4(mix(original.rgb, blended, clamp(opacity * top.a, 0.0, 1.0)), original.a);
            } else if (effectType == 13) {
                float2 offset = params.p0.xy / outputSize;
                float3 r = sourceTexture.sample(linearSampler, clamp(uv + offset, 0.0, 1.0)).rgb * float3(1.0, 0.0, 0.0);
                float3 g = result.rgb * float3(0.0, 1.0, 0.0);
                float3 b = sourceTexture.sample(linearSampler, clamp(uv - offset, 0.0, 1.0)).rgb * float3(0.0, 0.0, 1.0);
                result.rgb = r + g + b;
            } else if (effectType == 14) {
                float4 blur = gaussian(sourceTexture, linearSampler, uv, texel, params.p0.y);
                result.rgb = clamp(result.rgb + (result.rgb - blur.rgb) * params.p0.x, 0.0, 1.0);
            } else if (effectType == 15) {
                float2 center = params.p0.xy;
                float2 direction = center - uv;
                float decay = params.p0.z;
                float exposure = params.p0.w;
                float3 rays = float3(0.0);
                float weight = 1.0;
                float2 stepUV = direction * params.p1.x / 24.0;
                float2 sampleUV = uv;
                for (int i = 0; i < 24; i++) {
                    sampleUV += stepUV;
                    float4 sampleColor = sourceTexture.sample(linearSampler, clamp(sampleUV, 0.0, 1.0));
                    float lum = smoothstep(params.p1.y, 1.0, luma(sampleColor.rgb));
                    rays += sampleColor.rgb * lum * weight;
                    weight *= decay;
                }
                rays *= exposure / 24.0;
                result.rgb = screenBlend(result.rgb, rays);
                result = maskedMix(original, result, maskTexture, linearSampler, uv, params.flags.x, 1.0);
            } else if (effectType == 16) {
                float mask = opacityMaskSample(maskTexture, linearSampler, uv);
                result = float4(original.rgb, original.a * mask);
            } else if (effectType == 28) {
                float2 maskUV = uv * max(params.p1.xy, float2(0.0001));
                float mask = params.flags.x > 0.5 ? opacityMaskSample(maskTexture, linearSampler, maskUV) : 1.0;
                result = float4(original.rgb, original.a * clamp(mask * params.p0.x, 0.0, 1.0));
            } else if (effectType == 29) {
                float anim = params.time * params.p0.x * params.p0.x;
                float scrollAmount = params.p0.y * params.p0.y * params.time;
                float2 scroll = float2(-sin(params.p0.z), cos(params.p0.z)) * scrollAmount;
                float scale = max(params.p0.w, 0.001);
                float ratio = max(params.p1.x, 0.001);
                float strength = clamp(params.p1.y, 0.0, 1.0);
                float2 maskUV = uv * max(params.p2.xy, float2(0.0001));
                float mask = params.flags.x > 0.5 ? opacityMaskSample(maskTexture, linearSampler, maskUV) : 1.0;

                float2 coords1 = (uv + anim + scroll) * scale;
                float2 coords2 = (uv * 1.333 - anim + scroll) * scale;
                float aspect = outputSize.x / max(outputSize.y, 1.0);
                coords1.x *= aspect;
                coords2.x *= aspect;
                coords1.y *= ratio;
                coords2.y *= ratio;

                float3 n1 = auxTexture.sample(linearSampler, fract(coords1)).xyz * 2.0 - 1.0;
                float3 n2 = auxTexture.sample(linearSampler, fract(coords2)).xyz * 2.0 - 1.0;
                float3 normal = normalize(float3(n1.xy + n2.xy, max(n1.z, 0.001)));
                float2 sampleUV = uv + normal.xy * strength * strength * mask;
                result = sourceTexture.sample(linearSampler, clamp(sampleUV, 0.0, 1.0));
            } else if (effectType == 30) {
                float multiply = clamp(params.p0.x, 0.0, 1.0);
                float gradientScale = max(params.p0.y, 0.0001);
                float alphaMultiply = clamp(params.p0.z, 0.0, 1.0);
                int mode = int(round(params.p0.w));
                float4 blendColor = auxTexture.sample(linearSampler, uv);
                float gradient = auxTexture2.sample(linearSampler, uv).r;
                float blend = smoothstep(clamp(gradient - gradientScale, 0.0, 1.0), clamp(gradient + gradientScale, 0.0, 1.0), multiply);
                if (params.flags.x > 0.5) {
                    blend *= opacityMaskSample(maskTexture, linearSampler, uv);
                }
                float blendAlpha = blend * alphaMultiply;
                if (params.flags.y > 0.5) {
                    float newAlpha = original.a * (1.0 - blendAlpha) + blendColor.a * blendAlpha;
                    float3 rgb = original.rgb * original.a * (1.0 - blendAlpha) + blendColor.rgb * blendColor.a * blendAlpha;
                    result = float4(rgb / max(newAlpha, 0.0001), newAlpha);
                } else {
                    float3 blended = applyImageBlend(mode, original.rgb, blendColor.rgb);
                    result = float4(mix(original.rgb, blended, clamp(blendAlpha * blendColor.a, 0.0, 1.0)), original.a);
                }
            } else if (effectType == 31) {
                float3 keyColor = clamp(params.p0.rgb, 0.0, 1.0);
                float keyAlpha = clamp(params.p0.w, 0.0, 1.0);
                float fuzz = max(params.p1.x, 0.0);
                float tolerance = max(params.p1.y, 0.0);
                float delta = dot(abs(keyColor - original.rgb), float3(1.0));
                float blend = smoothstep(0.001, 0.002 + fuzz, delta - tolerance);
                if (params.flags.x > 0.5) {
                    blend = 1.0 - blend;
                }
                result = original;
                result.a *= mix(keyAlpha, 1.0, blend);
                if (params.flags.y > 0.5) {
                    result.rgb *= result.a;
                }
            } else if (effectType == 32) {
                float2 center = params.p0.xy;
                float size = max(params.p0.z, 0.0001);
                float distortion = clamp(params.p0.w, 0.0, 2.5);
                float aperture = 178.0;
                float apertureHalf = 0.5 * aperture * 0.017453292519943295;
                float maxFactor = sin(apertureHalf);
                float2 xy = (uv - center) * 2.0 / size;
                float d = length(xy);
                float2 warpedUV = uv;
                float alpha = 1.0;
                if (d < (2.0 - maxFactor)) {
                    d = length(xy * maxFactor);
                    float z = sqrt(max(1.0 - d * d, 0.0));
                    float r = atan2(d, z) / 3.141592653589793;
                    float phi = atan2(xy.y, xy.x);
                    warpedUV = float2(r * cos(phi), r * sin(phi)) * size + center;
                } else if (params.flags.x < 0.5) {
                    alpha = 0.0;
                }
                result = sourceTexture.sample(linearSampler, clamp(mix(uv, warpedUV, distortion), 0.0, 1.0));
                result.a *= alpha;
            } else if (effectType == 33) {
                float2 stepUV = max(params.p1.xy, texel);
                float3 sample00 = sourceTexture.sample(linearSampler, clamp(uv + stepUV * float2(-1.0, -1.0), 0.0, 1.0)).rgb;
                float3 sample10 = sourceTexture.sample(linearSampler, clamp(uv + stepUV * float2( 0.0, -1.0), 0.0, 1.0)).rgb;
                float3 sample20 = sourceTexture.sample(linearSampler, clamp(uv + stepUV * float2( 1.0, -1.0), 0.0, 1.0)).rgb;
                float3 sample01 = sourceTexture.sample(linearSampler, clamp(uv + stepUV * float2(-1.0,  0.0), 0.0, 1.0)).rgb;
                float3 sample21 = sourceTexture.sample(linearSampler, clamp(uv + stepUV * float2( 1.0,  0.0), 0.0, 1.0)).rgb;
                float3 sample02 = sourceTexture.sample(linearSampler, clamp(uv + stepUV * float2(-1.0,  1.0), 0.0, 1.0)).rgb;
                float3 sample12 = sourceTexture.sample(linearSampler, clamp(uv + stepUV * float2( 0.0,  1.0), 0.0, 1.0)).rgb;
                float3 sample22 = sourceTexture.sample(linearSampler, clamp(uv + stepUV * float2( 1.0,  1.0), 0.0, 1.0)).rgb;
                float3 gx = sample20 - sample00 + (sample21 - sample01) * 2.0 + sample22 - sample02;
                float3 gy = sample00 - sample02 + (sample10 - sample12) * 2.0 + sample20 - sample22;
                float edge = abs(luma(gx)) + abs(luma(gy));
                float edgeMix = clamp((edge - params.p0.x) * params.p0.y, 0.0, 1.0);
                float3 edgeColor = mix(params.p2.rgb, params.p3.rgb, edgeMix) * params.p0.z;
                int mode = int(round(params.p0.w));
                result.rgb = applyImageBlend(mode, original.rgb, edgeColor);
                result.rgb = mix(original.rgb, result.rgb, clamp(params.p1.z, 0.0, 1.0));
                result.a = original.a;
            } else if (effectType == 34) {
                float2 center = params.p0.xy;
                float radius = max(params.p0.z, 0.001);
                float strength = params.p0.w;
                float speed = params.p1.x;
                float rings = max(params.p1.y, 0.001);
                float softness = clamp(params.p1.z, 0.001, 1.0);
                float opacity = clamp(params.p1.w, 0.0, 1.0);
                float2 delta = uv - center;
                delta.x *= outputSize.x / max(outputSize.y, 1.0);
                float dist = length(delta);
                float edge = 1.0 - smoothstep(radius * (1.0 - softness), radius, dist);
                float wave = sin((dist * rings - params.time * speed) * 6.28318530718);
                float falloff = edge * (1.0 - smoothstep(0.0, radius, dist));
                float2 dir = dist > 0.0001 ? delta / dist : float2(0.0, 0.0);
                dir.x /= outputSize.x / max(outputSize.y, 1.0);
                float2 sampleUV = uv - dir * wave * strength * falloff;
                result = sourceTexture.sample(linearSampler, clamp(sampleUV, 0.0, 1.0));
                result = mix(original, result, falloff * opacity);
            } else if (effectType == 35) {
                float2 pointer = params.p0.xy;
                float strength = clamp(params.p0.z, 0.0, 0.3);
                float depth = params.flags.x > 0.5 ? auxTexture.sample(linearSampler, uv * max(params.p1.xy, float2(0.0001))).r : 0.5;
                float centeredDepth = depth * 2.0 - 1.0;
                float2 sampleUV = uv + pointer * centeredDepth * strength;
                result = sourceTexture.sample(linearSampler, clamp(sampleUV, 0.0, 1.0));
            } else if (effectType == 36) {
                float speed = params.p0.x;
                float scale = max(params.p0.y, 0.001);
                float intensity = max(params.p0.z, 0.0);
                float opacity = clamp(params.p0.w, 0.0, 1.0);
                float2 flameUV = uv * float2(scale, scale * 1.65);
                flameUV.y -= params.time * speed;
                float n0 = auxTexture.sample(linearSampler, fract(flameUV)).r;
                float n1 = auxTexture.sample(linearSampler, fract(flameUV * 1.83 + float2(0.17, params.time * speed * 0.37))).g;
                float vertical = smoothstep(1.0, 0.05, uv.y);
                float flame = smoothstep(params.p1.x, params.p1.x + max(params.p1.y, 0.001), n0 * n1 + vertical * 0.45);
                flame *= vertical * opacity;
                if (params.flags.x > 0.5) {
                    flame *= opacityMaskSample(maskTexture, linearSampler, uv);
                }
                float3 fireColor = mix(params.p2.rgb, params.p3.rgb, clamp(flame * 1.4, 0.0, 1.0)) * intensity;
                result.rgb = screenBlend(original.rgb, fireColor * flame);
                result.a = max(original.a, flame);
            } else if (effectType == 37) {
                float density = max(params.p0.x, 0.001);
                float twinkleSpeed = params.p0.y;
                float size = max(params.p0.z, 0.001);
                float opacity = clamp(params.p0.w, 0.0, 1.0);
                float2 grid = floor(uv * density);
                float2 cell = fract(uv * density) - 0.5;
                float rnd = hash21(grid);
                float twinkle = smoothstep(0.45, 1.0, sin(params.time * twinkleSpeed + rnd * 31.416) * 0.5 + 0.5);
                float star = 1.0 - smoothstep(0.0, size, length(cell));
                float cross = (1.0 - smoothstep(0.0, size * 2.5, abs(cell.x))) * (1.0 - smoothstep(0.0, size * 0.55, abs(cell.y)));
                cross += (1.0 - smoothstep(0.0, size * 0.55, abs(cell.x))) * (1.0 - smoothstep(0.0, size * 2.5, abs(cell.y)));
                float coverage = clamp((star + cross * 0.45) * twinkle * opacity * step(0.74, rnd), 0.0, 1.0);
                if (params.flags.x > 0.5) {
                    coverage *= opacityMaskSample(maskTexture, linearSampler, uv);
                }
                result.rgb = screenBlend(original.rgb, params.p1.rgb * coverage * params.p1.w);
                result.a = max(original.a, coverage);
            } else if (effectType == 38) {
                float2 directionVector = params.p0.xy;
                float2 direction = length(directionVector) > 0.0001 ? normalize(directionVector) : float2(1.0, 0.0);
                float radius = max(params.p0.z, 0.0);
                float opacity = clamp(params.p0.w, 0.0, 1.0);
                float4 accum = float4(0.0);
                float weightSum = 0.0;
                for (int i = -6; i <= 6; i++) {
                    float t = float(i) / 6.0;
                    float w = 1.0 - abs(t) * 0.75;
                    accum += sourceTexture.sample(linearSampler, clamp(uv + direction * t * radius / outputSize, 0.0, 1.0)) * w;
                    weightSum += w;
                }
                result = mix(original, accum / max(weightSum, 0.0001), opacity);
            } else if (effectType == 39) {
                float4 blurred = gaussian(sourceTexture, linearSampler, uv, texel, params.p0.x);
                result = maskedMix(original, blurred, maskTexture, linearSampler, uv, params.flags.x, params.p0.y);
            } else if (effectType == 40) {
                float2 center = params.p0.xy;
                float radius = max(params.p0.z, 0.0);
                float opacity = clamp(params.p0.w, 0.0, 1.0);
                float2 delta = center - uv;
                float4 accum = float4(0.0);
                float weightSum = 0.0;
                for (int i = 0; i < 14; i++) {
                    float t = float(i) / 13.0;
                    float w = 1.0 - t * 0.65;
                    accum += sourceTexture.sample(linearSampler, clamp(uv + delta * t * radius, 0.0, 1.0)) * w;
                    weightSum += w;
                }
                result = mix(original, accum / max(weightSum, 0.0001), opacity);
            } else if (effectType == 41) {
                float speed = params.p0.x;
                float strength = params.p0.y;
                float chroma = params.p0.z;
                float opacity = clamp(params.p0.w, 0.0, 1.0);
                float bands = sin((uv.y * params.p1.x + params.time * speed) * 6.28318530718);
                float noise = hash21(float2(gid) * 0.25 + params.time * speed);
                float2 offset = float2((bands + noise - 0.5) * strength, 0.0) / outputSize;
                float3 r = sourceTexture.sample(linearSampler, clamp(uv + offset * (1.0 + chroma), 0.0, 1.0)).rgb * float3(1.0, 0.0, 0.0);
                float3 g = sourceTexture.sample(linearSampler, clamp(uv + offset, 0.0, 1.0)).rgb * float3(0.0, 1.0, 0.0);
                float3 b = sourceTexture.sample(linearSampler, clamp(uv + offset * (1.0 - chroma), 0.0, 1.0)).rgb * float3(0.0, 0.0, 1.0);
                float3 boosted = clamp((r + g + b) * params.p1.y + params.p1.z, 0.0, 1.0);
                result.rgb = mix(original.rgb, boosted, opacity);
            } else if (effectType == 42) {
                float2 center = params.p0.xy;
                float2 tilt = params.p0.zw;
                float zoom = max(params.p1.x, 0.001);
                float repeatMode = params.flags.x;
                float2 p = uv - center;
                float denom = max(0.05, 1.0 + dot(p, tilt));
                float2 sampleUV = center + p / denom / zoom;
                if (repeatMode > 0.5) {
                    sampleUV = fract(sampleUV);
                }
                result = sourceTexture.sample(linearSampler, clamp(sampleUV, 0.0, 1.0));
            } else if (effectType == 43) {
                float axis = clamp(params.p0.x, 0.0, 1.0);
                float opacity = clamp(params.p0.y, 0.0, 1.0);
                float fade = max(params.p0.z, 0.001);
                float vertical = params.flags.x;
                float2 reflectedUV = uv;
                float side;
                if (vertical > 0.5) {
                    reflectedUV.x = axis - (uv.x - axis);
                    side = step(axis, uv.x);
                    fade = 1.0 - smoothstep(axis, min(1.0, axis + fade), uv.x);
                } else {
                    reflectedUV.y = axis - (uv.y - axis);
                    side = step(axis, uv.y);
                    fade = 1.0 - smoothstep(axis, min(1.0, axis + fade), uv.y);
                }
                float4 reflected = sourceTexture.sample(linearSampler, clamp(reflectedUV, 0.0, 1.0));
                result = mix(original, reflected, side * fade * opacity);
            } else if (effectType == 44) {
                float2 center = params.p0.xy;
                float angle = sin(params.time * params.p0.z + params.p0.w) * params.p1.x;
                float s = sin(angle);
                float c = cos(angle);
                float2 p = uv - center;
                float2 sampleUV = center + float2(p.x * c - p.y * s, p.x * s + p.y * c);
                result = sourceTexture.sample(linearSampler, clamp(sampleUV, 0.0, 1.0));
            } else if (effectType == 45) {
                float2 center = params.p0.xy;
                float2 offset = params.p0.zw;
                float angle = params.p1.x + params.time * params.p1.y;
                float2 scale = max(abs(params.p1.zw), float2(0.001));
                float2 p = (uv - center - offset) / scale;
                float s = sin(angle);
                float c = cos(angle);
                float2 sampleUV = center + float2(p.x * c - p.y * s, p.x * s + p.y * c);
                if (params.flags.x > 0.5) {
                    sampleUV = fract(sampleUV);
                }
                result = sourceTexture.sample(linearSampler, clamp(sampleUV, 0.0, 1.0));
            } else if (effectType == 46) {
                float2 center = params.p0.xy;
                float radius = max(params.p0.z, 0.001);
                float amount = params.p0.w;
                float2 p = uv - center;
                p.x *= outputSize.x / max(outputSize.y, 1.0);
                float dist = length(p);
                float twist = (1.0 - smoothstep(0.0, radius, dist)) * amount;
                float s = sin(twist);
                float c = cos(twist);
                float2 rotated = float2(p.x * c - p.y * s, p.x * s + p.y * c);
                rotated.x /= outputSize.x / max(outputSize.y, 1.0);
                result = sourceTexture.sample(linearSampler, clamp(center + rotated, 0.0, 1.0));
            } else if (effectType == 47) {
                float2 center = params.p0.xy;
                float radius = max(params.p0.z, 0.001);
                float softness = clamp(params.p0.w, 0.001, 1.0);
                float multiply = max(params.p1.x, 0.0);
                float2 delta = uv - center;
                delta.x *= outputSize.x / max(outputSize.y, 1.0);
                float dist = length(delta);
                float shape = 1.0 - smoothstep(radius * (1.0 - softness), radius, dist);
                if (params.flags.y > 0.5) {
                    float4 blendShape = auxTexture2.sample(linearSampler, clamp((delta / max(radius, 0.001)) * 0.5 + 0.5, 0.0, 1.0));
                    shape *= max(blendShape.r, blendShape.a);
                }
                if (params.flags.x > 0.5) {
                    shape *= opacityMaskSample(maskTexture, linearSampler, uv);
                }
                float4 reveal = auxTexture.sample(linearSampler, uv);
                result = mix(original, reveal, clamp(shape * reveal.a * multiply, 0.0, 1.0));
            } else if (effectType == 17) {
                float2 center = params.p0.xy;
                float2 texCoord = uv - center;
                float aspect = max(params.p1.y, 0.0001);
                float ratio = max(params.p1.z, 0.0001);
                texCoord.x *= aspect;

                if (params.flags.x > 0.5) {
                    float axisSin = sin(params.p1.w);
                    float axisCos = cos(params.p1.w);
                    texCoord = float2(
                        texCoord.x * axisCos - texCoord.y * axisSin,
                        texCoord.x * axisSin + texCoord.y * axisCos);
                    texCoord.x *= ratio;
                }

                float anim = sin(params.time * params.p1.x) * params.p0.w;
                if (params.flags.y > 0.5) {
                    anim += sin(params.p2.x * params.p2.y) * params.p2.z;
                }

                float animSin = sin(anim);
                float animCos = cos(anim);
                texCoord = float2(
                    texCoord.x * animCos - texCoord.y * animSin,
                    texCoord.x * animSin + texCoord.y * animCos);

                if (params.flags.x > 0.5) {
                    float axisSin2 = sin(params.p1.w);
                    float axisCos2 = cos(params.p1.w);
                    texCoord = float2(
                        texCoord.x * axisCos2 - texCoord.y * axisSin2,
                        texCoord.x * axisSin2 + texCoord.y * axisCos2);
                    texCoord.x *= ratio;
                }

                texCoord.x /= aspect;
                texCoord += center;
                if (params.flags.z > 0.5) {
                    texCoord = fract(texCoord);
                }

                float2 sampleUV = clamp(texCoord, 0.0, 1.0);
                result = sourceTexture.sample(linearSampler, sampleUV);
                if (params.flags.w > 0.5) {
                    float mask = opacityMaskSample(maskTexture, linearSampler, uv);
                    result = mix(original, result, clamp(mask, 0.0, 1.0));
                }
            } else if (effectType == 18) {
                float aspect = outputSize.x / max(outputSize.y, 1.0);
                float2 cloudUV0 = (uv + float2(params.time * params.p1.x)) * params.p1.zw;
                float2 cloudUV1 = (uv + float2(params.time * params.p1.y)) * params.p2.xy;
                cloudUV0.x *= aspect;
                cloudUV1.x *= aspect;
                cloudUV1 = float2(-cloudUV1.y, cloudUV1.x);

                float cloud0 = auxTexture.sample(linearSampler, fract(cloudUV0)).r;
                float cloud1 = auxTexture.sample(linearSampler, fract(cloudUV1)).r;
                float cloudBlend = cloud0 * cloud1;
                cloudBlend = smoothstep(params.p0.y, params.p0.y + max(params.p0.z, 0.001), cloudBlend);

                float blend = cloudBlend * params.p0.x;
                if (params.p2.w > 0.5) {
                    blend *= opacityMaskSample(maskTexture, linearSampler, uv);
                }

                float3 colorStart = clamp(params.p3.rgb, 0.0, 1.0);
                float3 colorEnd = clamp(params.flags.rgb, 0.0, 1.0);
                float3 cloudColor = mix(colorEnd, colorStart, blend);
                if (params.p3.w > 0.5) {
                    cloudColor *= cloud0 * cloud1;
                }

                int mode = int(round(params.p2.z));
                float3 blended = applyImageBlend(mode, original.rgb, cloudColor);
                result.rgb = mix(original.rgb, blended, clamp(blend, 0.0, 1.0));
                if (params.flags.w > 0.5) {
                    result.a = clamp(blend, 0.0, 1.0);
                }
            } else if (effectType == 19) {
                int rayMode = int(round(params.p0.x));
                float speed = params.p0.y;
                float smoothness = clamp(params.p0.z, 0.1, 1.0);
                float intensity = max(params.p0.w, 0.0);
                float2 shapeScale = max(params.p1.xy, float2(0.001));
                float2 feather = clamp(params.p1.zw, float2(0.0), float2(0.5));
                float radius = clamp(params.p2.x, 0.0, 1.0);
                float noiseScale = max(params.p2.y, 0.0);
                float noiseAmount = clamp(params.p2.z, 0.0, 1.0);
                float exponent = max(params.p2.w, 0.2);
                float2 fxCoord = uv;
                float2 fxCoordRef = fxCoord;
                float shaftMask = 1.0;

                if (rayMode == 1) {
                    float2 rayDelta = fxCoord - float2(0.5);
                    fxCoord.x = atan2(rayDelta.y, rayDelta.x) / 6.28318530718 + 0.5;
                    fxCoord.y = smoothstep(radius, 1.0, length(rayDelta) * 2.0);
                    fxCoordRef = fxCoord;
                    shapeScale.x *= 4.0;
                    shaftMask *= smoothstep(0.50001, 0.5 - feather.y, abs(fxCoord.y - 0.5));
                } else if (rayMode == 2) {
                    float2 rayDelta = fxCoord;
                    fxCoord.x = atan2(rayDelta.y, rayDelta.x) / 6.28318530718 * 4.0;
                    fxCoord.y = max(rayDelta.x, rayDelta.y);
                    fxCoord.y += auxTexture.sample(linearSampler, float2(fxCoord.x * 0.054111 * noiseScale, 0.0)).r * noiseAmount - noiseAmount * 0.5;
                    fxCoord.y = smoothstep(radius, 1.0, fxCoord.y);
                    fxCoordRef = fxCoord;
                    shapeScale.x *= 4.0;
                    shaftMask *= smoothstep(0.50001, 0.5 - feather.x, abs(fxCoord.x - 0.5));
                    shaftMask *= smoothstep(0.50001, 0.5 - feather.y, abs(fxCoord.y - 0.5));
                } else {
                    fxCoordRef = fxCoord;
                    shaftMask *= smoothstep(0.50001, 0.5 - feather.x, abs(fxCoord.x - 0.5));
                    shaftMask *= smoothstep(0.50001, 0.5 - feather.y, abs(fxCoord.y - 0.5));
                }

                float grad = clamp(1.0 - fxCoord.y, 0.0, 1.0);
                shaftMask *= grad;

                float2 noiseUV0 = fxCoord * float2(0.054111 * shapeScale.x, 0.003111 * shapeScale.y);
                float2 noiseUV1 = fxCoord * float2(0.07333 * shapeScale.x, 0.005967111 * shapeScale.y);
                noiseUV0 += params.time * speed * float2(0.003, 0.000375111);
                noiseUV1 -= params.time * speed * float2(0.0047111, 0.0007399);
                float fx0 = auxTexture.sample(linearSampler, fract(noiseUV0)).r;
                float fx1 = auxTexture.sample(linearSampler, fract(noiseUV1)).r;
                float rays = pow(max(0.0, fx0 * fx1), exponent);
                rays = smoothstep((1.0 - smoothness) * 0.29999, 0.3 + smoothness * 0.7, rays);

                if (params.flags.w > 0.5) {
                    shaftMask *= opacityMaskSample(maskTexture, linearSampler, uv);
                }

                float coverage = clamp(rays * shaftMask, 0.0, 1.0);
                float3 rayColor = mix(params.p3.rgb, params.flags.rgb, clamp(fxCoordRef.y, 0.0, 1.0));
                int mode = int(round(params.p3.w));
                float3 blended = applyImageBlend(mode, original.rgb, rayColor * intensity);
                result.rgb = mix(original.rgb, blended, coverage);
                result.a = max(original.a, coverage);
            } else if (effectType == 20) {
                float2 skewUV = uv;
                if (params.flags.y < 0.5) {
                    skewUV.x -= (uv.y <= 0.5 ? params.p0.x : params.p0.y);
                    skewUV.y += (uv.x <= 0.5 ? params.p0.z : params.p0.w);
                } else {
                    float2 vertexOffset = float2(
                        uv.y <= 0.5 ? params.p0.x : params.p0.y,
                        uv.x <= 0.5 ? params.p0.z : params.p0.w);
                    skewUV = uv - vertexOffset;
                }

                float inRange = 1.0;
                if (params.flags.x > 0.5) {
                    skewUV = fract(skewUV);
                } else {
                    float2 range = step(float2(0.0), skewUV) * step(skewUV, float2(1.0));
                    inRange = range.x * range.y;
                    skewUV = clamp(skewUV, 0.0, 1.0);
                }
                result = sourceTexture.sample(linearSampler, skewUV) * inRange;
            } else if (effectType == 21) {
                result = original;
            } else if (effectType == 22) {
                float brightness = params.p0.x;
                float glow = params.p0.y;
                float scale = params.p0.z;
                float speed = params.p0.w;
                float timeValue = params.time * speed + params.p1.x;
                float distortion = params.p1.y;
                float chromatic = params.p1.z;
                int mode = int(round(params.p1.w));
                float aspect = outputSize.x / max(outputSize.y, 1.0);
                float2 coord = uv * float2(aspect, 1.0) * scale;
                float2 shift = float2(
                    hash21(coord * 13.7 + timeValue * 0.17),
                    hash21(coord * 9.3 - timeValue * 0.13)) - 0.5;
                float2 sampleCoord = coord + shift * distortion * 0.18;
                float c0 = auxTexture.sample(linearSampler, fract(sampleCoord + float2(-0.01 * chromatic, 0.0))).r;
                float c1 = auxTexture.sample(linearSampler, fract(sampleCoord)).r;
                float c2 = auxTexture.sample(linearSampler, fract(sampleCoord + float2(0.01 * chromatic, 0.0))).r;
                float noise = auxTexture2.sample(linearSampler, fract(coord * 0.08 + timeValue * float2(0.004, 0.006))).r;
                float lines = smoothstep(noise * 0.7, 1.0 - noise * 0.15, (c0 + c1 + c2) * 0.3333);
                lines = clamp(lines + c1 * glow * 0.35, 0.0, 1.0);
                float mask = params.p2.w > 0.5 ? opacityMaskSample(maskTexture, linearSampler, uv) : 1.0;
                float3 causticColor = mix(params.p2.rgb, params.flags.rgb, noise) * brightness;
                causticColor *= mix(float3(c1), float3(c0, c1, c2), clamp(chromatic, 0.0, 1.0));
                float3 blended = applyImageBlend(mode, original.rgb, causticColor);
                result.rgb = mix(original.rgb, blended, clamp(mask * lines, 0.0, 1.0));
            } else if (effectType == 23) {
                float direction = params.p0.x;
                float scale = params.p0.y;
                float speed = params.p0.z;
                float delay = max(params.p0.w, 0.01);
                float width = max(params.p1.x, 0.001);
                float amount = params.p1.y;
                float offset = params.p1.z;
                float timeScale = params.p1.w;
                float sdir = sin(-direction + 1.57079632679);
                float cdir = cos(-direction + 1.57079632679);
                float2 rotated = float2(uv.x * cdir - uv.y * sdir, uv.x * sdir + uv.y * cdir) * scale;
                float timeOffset = params.flags.y > 0.5 ? auxTexture2.sample(linearSampler, uv).r * timeScale : 0.0;
                float mode = params.flags.z;
                if (mode > 0.5) {
                    rotated.x += offset + width * sin(speed * params.time + timeOffset);
                } else {
                    rotated.x += offset + speed * (params.time + timeOffset);
                }
                float stripe = fract(rotated.x / max(scale * delay, 0.001)) * scale * delay;
                float band = smoothstep(0.0, 0.18 * max(width, 0.2), stripe)
                    * (1.0 - smoothstep(0.55 * max(width, 0.2), max(width, 0.2), stripe));
                float gradient = auxTexture.sample(linearSampler, fract(float2(stripe, rotated.y))).r;
                float coverage = clamp(band * gradient * amount, 0.0, 1.0);
                if (params.flags.x > 0.5) {
                    coverage *= opacityMaskSample(maskTexture, linearSampler, uv);
                }
                int blendMode = int(round(params.p2.w));
                float3 shimmerColor = params.p2.rgb * max(gradient, 0.25);
                float3 blended = applyImageBlend(blendMode, original.rgb, shimmerColor);
                result.rgb = mix(original.rgb, blended, coverage);
            } else if (effectType == 24) {
                float samples = clamp(params.p1.z, 8.0, 128.0);
                float gap = params.p0.x / (100.0 * samples);
                float width = max(0.001, (1.0 - samples * gap) / samples);
                float origin = params.p0.w;
                float lengthValue = params.p0.z;
                float alpha = params.p1.y;
                int barStyle = int(round(params.p1.w));
                float i = floor(uv.x * samples);
                float x = i * (width + gap) + gap * 0.5;
                float band = hash21(float2(i, floor(params.time * 20.0)));
                band = clamp(0.18 + band * 0.82 + 0.18 * sin(params.time * (2.0 + i * 0.09)), 0.0, 1.0);
                float height = band * lengthValue;
                float y = origin;
                if (barStyle == 1) {
                    height = min(params.p1.x, band);
                    y = max(0.0, band - params.p1.x);
                } else if (barStyle == 2) {
                    y = 0.5 - height * 0.5;
                }
                float insideX = step(x, uv.x) * step(uv.x, x + width);
                float insideY = step(y, 1.0 - uv.y) * step(1.0 - uv.y, y + height);
                float solid = insideX * insideY;
                float3 barColor = mix(params.p2.rgb, params.flags.rgb, uv.y);
                float coverage = solid * alpha;
                int blendMode = int(round(params.p3.y));
                if (params.p3.x > 0.5) {
                    result = float4(barColor, coverage);
                } else {
                    result.rgb = mix(original.rgb, applyImageBlend(blendMode, original.rgb, barColor), coverage);
                    result.a = max(original.a, coverage);
                }
            } else if (effectType == 25) {
                float opacity = params.p0.x;
                float brightness = params.p0.y;
                float hue = params.p0.z;
                float feather = params.p0.w;
                float2 p0 = params.p1.xy;
                float2 p1 = params.p1.zw;
                float2 d0 = uv - p0;
                float2 d1 = uv - p1;
                float plume0 = exp(-dot(d0, d0) / max(params.p2.x * feather, 0.001));
                float plume1 = exp(-dot(d1, d1) / max(params.p2.y * feather, 0.001));
                float curl = sin((uv.x + uv.y + params.time * 0.15) * params.p3.z * 18.0);
                float2 flow = float2(cos(params.p2.z), sin(params.p2.z)) * plume0
                    + float2(cos(params.p2.w), sin(params.p2.w)) * plume1;
                flow += float2(curl, -curl) * 0.015;
                float2 sampleUV = clamp(uv - flow * opacity * 0.03, 0.0, 1.0);
                result = sourceTexture.sample(linearSampler, sampleUV);
                float plume = clamp((plume0 + plume1) * (0.65 + 0.35 * hash21(uv * outputSize * 0.05 + params.time)), 0.0, 1.0);
                float3 fluidColor = float3(
                    0.45 + 0.45 * sin(6.2831853 * (params.p0.z + 0.00)),
                    0.45 + 0.45 * sin(6.2831853 * (params.p0.z + 0.33)),
                    0.45 + 0.45 * sin(6.2831853 * (params.p0.z + 0.66)));
                result.rgb = screenBlend(result.rgb, fluidColor * brightness * plume);
                result = mix(sourceTexture.sample(linearSampler, uv), result, clamp(opacity, 0.0, 1.0));
            } else if (effectType == 26) {
                float2 scale = max(abs(params.p0.xy), float2(0.001));
                float2 speed = params.p0.zw;
                float2 scroll = sign(speed) * speed * speed * params.time;
                float2 sampleUV = fract((uv + scroll) * scale);
                result = sourceTexture.sample(linearSampler, sampleUV);
            }

            result = clamp(result, 0.0, 1.0);
            if (params.reserved > 0.5) {
                result.rgb *= result.a;
            }
            destinationTexture.write(result, gid);
        }
        """
}

struct SceneProcessedImageView: View {
    let image: NSImage
    let baseMaskImage: NSImage?
    let effects: [SceneEffectInstance]
    let targetSize: CGSize
    let time: TimeInterval
    let settings: SceneRenderDebugSettings
    let copyBackground: Bool
    let sceneBackgroundColor: Color

    var body: some View {
        if SceneMetalProcessedImageView.isSupported {
            SceneMetalProcessedImageView(
                image: image,
                baseMaskImage: baseMaskImage,
                effects: effects,
                copyBackground: copyBackground,
                sceneBackgroundColor: sceneBackgroundColor,
                targetSize: targetSize,
                time: time,
                settings: settings)
        } else {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
        }
    }
}

struct SceneMetalProcessedImageView: NSViewRepresentable {
    static let isSupported = MTLCreateSystemDefaultDevice() != nil

    let image: NSImage
    let baseMaskImage: NSImage?
    let effects: [SceneEffectInstance]
    let copyBackground: Bool
    let sceneBackgroundColor: Color
    let targetSize: CGSize
    let time: TimeInterval
    let settings: SceneRenderDebugSettings

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator.device)
        view.framebufferOnly = false
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.autoResizeDrawable = true
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.delegate = context.coordinator
        context.coordinator.view = view
        context.coordinator.update(
            image: image,
            baseMaskImage: baseMaskImage,
            effects: effects,
            copyBackground: copyBackground,
            sceneBackgroundColor: sceneBackgroundColor,
            targetSize: targetSize,
            time: time,
            settings: settings)
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.update(
            image: image,
            baseMaskImage: baseMaskImage,
            effects: effects,
            copyBackground: copyBackground,
            sceneBackgroundColor: sceneBackgroundColor,
            targetSize: targetSize,
            time: time,
            settings: settings)
        view.drawableSize = context.coordinator.drawableSize(for: view)
        view.setNeedsDisplay(view.bounds)
    }

    final class Coordinator: NSObject, MTKViewDelegate {
        private static let maximumMetalTextureDimension = 16_384
        private let renderContext = MetalRenderContext.shared
        lazy var device = renderContext.device
        private lazy var commandQueue = renderContext.commandQueue
        private lazy var textureLoader = renderContext.textureLoader

        weak var view: MTKView?
        private var image: NSImage?
        private var sourceTexture: MTLTexture?
        private var sourceTextureIdentity: ObjectIdentifier?
        private var flowTexture: MTLTexture?
        private var flowTextureIdentity: ObjectIdentifier?
        private var timeOffsetTexture: MTLTexture?
        private var timeOffsetTextureIdentity: ObjectIdentifier?
        private var maskTexture: MTLTexture?
        private var maskTextureIdentity: ObjectIdentifier?
        private var neutralFlowTexture: MTLTexture?
        private var neutralPhaseTexture: MTLTexture?
        private var fallbackNoiseTexture: MTLTexture?
        private var shakeRenderer: SceneMetalShakeRenderer?
        private var waterRenderer: SceneMetalWaterRenderer?
        private var vhsRenderer: SceneMetalVHSRenderer?
        private var irisRenderer: SceneMetalIrisRenderer?
        private var effectStackRenderer: SceneMetalEffectStackRenderer?
        private var pingPongTextureA: MTLTexture?
        private var pingPongTextureB: MTLTexture?
        private var whiteTexture: MTLTexture?
        private var transparentTexture: MTLTexture?
        private var imageTextureCache: [ObjectIdentifier: MTLTexture] = [:]
        private var renderTargetTextureCache: [String: (time: TimeInterval, texture: MTLTexture)] =
            [:]
        private var activeRenderTargetIDs = Set<String>()
        private var baseMaskImage: NSImage?
        private var effects: [SceneEffectInstance] = []
        private var copyBackground = false
        private var sceneBackgroundColor = Color.clear
        private var targetSize: CGSize = .zero
        private var time: TimeInterval = 0
        private var settings = SceneRenderDebugSettings(
            showBaseContent: true,
            showEffectOverlays: true,
            showParticles: true,
            showHoverInspector: false,
            showLayerLab: false,
            layerLabTargetID: "",
            layerLabEffectIndex: 0,
            forceNormalBlend: false,
            overlayStrength: 0.4,
            rayBlur: 0.5,
            cursorParallaxStrength: 1,
            colorAdjustmentStrength: 0.35,
            textScale: 1,
            playbackSpeed: 1.0,
            wallpaperProperties: .default,
            enableDirectMetalShake: true,
            directMetalAnimationRate: 1.0,
            scriptRuntime: nil,
            effectTimingProfiler: nil,
            frameTimingProfiler: nil)

        func update(
            image: NSImage,
            baseMaskImage: NSImage?,
            effects: [SceneEffectInstance],
            copyBackground: Bool,
            sceneBackgroundColor: Color,
            targetSize: CGSize,
            time: TimeInterval,
            settings: SceneRenderDebugSettings
        ) {
            if let current = self.image,
                ObjectIdentifier(current) != ObjectIdentifier(image)
            {
                sourceTexture = nil
                sourceTextureIdentity = nil
            }
            self.image = image
            self.baseMaskImage = baseMaskImage
            self.effects = effects
            self.copyBackground = copyBackground
            self.sceneBackgroundColor = sceneBackgroundColor
            self.targetSize = targetSize
            self.time = floor(time * 30) / 30
            self.settings = settings
        }

        func drawableSize(for view: MTKView) -> CGSize {
            let scale = view.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            return clampedTextureSize(
                CGSize(
                    width: max(1, view.bounds.width * scale),
                    height: max(1, view.bounds.height * scale)))
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard let image,
                let drawable = view.currentDrawable,
                let commandQueue,
                let commandBuffer = commandQueue.makeCommandBuffer()
            else {
                return
            }

            let drawableSize = CGSize(
                width: max(1, drawable.texture.width),
                height: max(1, drawable.texture.height))

            if canUseNativeMetalEffectStack(),
                ensureSourceTexture(for: image),
                let sourceTexture,
                let renderer = ensureEffectStackRenderer(),
                encodeNativeMetalEffectStack(
                    commandBuffer: commandBuffer,
                    sourceTexture: sourceTexture,
                    destinationTexture: drawable.texture,
                    outputSize: drawableSize,
                    renderer: renderer,
                    effects: effects,
                    baseMaskImage: baseMaskImage,
                    usePersistentScratch: true)
            {
                let encodeStart = DispatchTime.now().uptimeNanoseconds
                commandBuffer.present(drawable)
                commandBuffer.commit()
                let encodeElapsed = DispatchTime.now().uptimeNanoseconds &- encodeStart
                settings.frameTimingProfiler?.record(
                    stage: "image.metal.effects",
                    elapsedNanoseconds: encodeElapsed)
                return
            }

            if canUseDirectMetalShakePath(),
                ensureSourceTexture(for: image),
                let sourceTexture,
                let parameters = makeShakeParameters(
                    effects: effects,
                    time: time,
                    outputSize: drawableSize),
                let flow = flowTexture ?? fallbackFlowTexture(),
                let renderer = ensureShakeRenderer(),
                renderer.encode(
                    commandBuffer: commandBuffer,
                    sourceTexture: sourceTexture,
                    flowTexture: flow,
                    timeOffsetTexture: timeOffsetTexture ?? sourceTexture,
                    maskTexture: maskTexture ?? sourceTexture,
                    destinationTexture: drawable.texture,
                    parameters: parameters)
            {
                let encodeStart = DispatchTime.now().uptimeNanoseconds
                commandBuffer.present(drawable)
                commandBuffer.commit()
                let encodeElapsed = DispatchTime.now().uptimeNanoseconds &- encodeStart
                settings.frameTimingProfiler?.record(
                    stage: "image.metal.shake",
                    elapsedNanoseconds: encodeElapsed)
                settings.effectTimingProfiler?.record(
                    kind: .shake,
                    elapsedNanoseconds: encodeElapsed)
                return
            }

            if canUseDirectMetalWaterPath(),
                ensureSourceTexture(for: image),
                let sourceTexture,
                let parameters = makeWaterParameters(
                    effects: effects,
                    time: time,
                    outputSize: drawableSize),
                let flow = flowTexture ?? fallbackFlowTexture(),
                let phase = timeOffsetTexture ?? fallbackPhaseTexture(),
                let renderer = ensureWaterRenderer(),
                renderer.encode(
                    commandBuffer: commandBuffer,
                    sourceTexture: sourceTexture,
                    flowTexture: flow,
                    phaseTexture: phase,
                    destinationTexture: drawable.texture,
                    parameters: parameters)
            {
                let encodeStart = DispatchTime.now().uptimeNanoseconds
                commandBuffer.present(drawable)
                commandBuffer.commit()
                let encodeElapsed = DispatchTime.now().uptimeNanoseconds &- encodeStart
                settings.frameTimingProfiler?.record(
                    stage: "image.metal.water",
                    elapsedNanoseconds: encodeElapsed)
                settings.effectTimingProfiler?.record(
                    kind: .water,
                    elapsedNanoseconds: encodeElapsed)
                return
            }

            if canUseDirectMetalVHSPath(),
                ensureSourceTexture(for: image),
                let sourceTexture,
                let parameters = makeVHSParameters(
                    effects: effects, time: time, outputSize: drawableSize),
                let renderer = ensureVHSRenderer(),
                renderer.encode(
                    commandBuffer: commandBuffer,
                    sourceTexture: sourceTexture,
                    destinationTexture: drawable.texture,
                    parameters: parameters)
            {
                let encodeStart = DispatchTime.now().uptimeNanoseconds
                commandBuffer.present(drawable)
                commandBuffer.commit()
                let encodeElapsed = DispatchTime.now().uptimeNanoseconds &- encodeStart
                settings.frameTimingProfiler?.record(
                    stage: "image.metal.vhs",
                    elapsedNanoseconds: encodeElapsed)
                settings.effectTimingProfiler?.record(
                    kind: .vhs,
                    elapsedNanoseconds: encodeElapsed)
                return
            }

            if canUseDirectMetalIrisPath(),
                ensureSourceTexture(for: image),
                let sourceTexture,
                let parameters = makeIrisParameters(
                    effects: effects, time: time, outputSize: drawableSize),
                let renderer = ensureIrisRenderer(),
                renderer.encode(
                    commandBuffer: commandBuffer,
                    sourceTexture: sourceTexture,
                    maskTexture: maskTexture ?? sourceTexture,
                    destinationTexture: drawable.texture,
                    parameters: parameters)
            {
                let encodeStart = DispatchTime.now().uptimeNanoseconds
                commandBuffer.present(drawable)
                commandBuffer.commit()
                let encodeElapsed = DispatchTime.now().uptimeNanoseconds &- encodeStart
                settings.frameTimingProfiler?.record(
                    stage: "image.metal.iris",
                    elapsedNanoseconds: encodeElapsed)
                settings.effectTimingProfiler?.record(
                    kind: .iris,
                    elapsedNanoseconds: encodeElapsed)
                return
            }

            let encodeStart = DispatchTime.now().uptimeNanoseconds
            if ensureSourceTexture(for: image),
                let sourceTexture,
                let renderer = ensureEffectStackRenderer(),
                encodeMetalPassthrough(
                    commandBuffer: commandBuffer,
                    sourceTexture: sourceTexture,
                    destinationTexture: drawable.texture,
                    outputSize: drawableSize,
                    renderer: renderer)
            {
                let encodeElapsed = DispatchTime.now().uptimeNanoseconds &- encodeStart
                settings.frameTimingProfiler?.record(
                    stage: "image.metal.passthrough",
                    elapsedNanoseconds: encodeElapsed)
                recordPassthroughEffectTiming(elapsedNanoseconds: encodeElapsed)
            } else if let encoder = commandBuffer.makeRenderCommandEncoder(
                descriptor: clearRenderPassDescriptor(texture: drawable.texture))
            {
                encoder.endEncoding()
                let encodeElapsed = DispatchTime.now().uptimeNanoseconds &- encodeStart
                settings.frameTimingProfiler?.record(
                    stage: "image.metal.clear",
                    elapsedNanoseconds: encodeElapsed)
            }
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }

        private func recordPassthroughEffectTiming(elapsedNanoseconds: UInt64) {
            let activeEffects = effects.filter { $0.isVisible(settings: settings) }
            guard !activeEffects.isEmpty else { return }
            let perEffectElapsed = max(1, elapsedNanoseconds / UInt64(activeEffects.count))
            for effect in activeEffects {
                settings.effectTimingProfiler?.record(
                    kind: effect.kind,
                    elapsedNanoseconds: perEffectElapsed)
            }
        }

        private func canUseDirectMetalShakePath() -> Bool {
            guard baseMaskImage == nil, copyBackground == false else { return false }
            let activeEffects = effects.filter { $0.isVisible(settings: settings) }
            guard !activeEffects.isEmpty else { return false }
            return activeEffects.allSatisfy { effect in
                effect.kind == .shake || effect.source.lowercased().contains("shake")
            }
        }

        private func canUseDirectMetalWaterPath() -> Bool {
            guard baseMaskImage == nil, copyBackground == false else { return false }
            let activeEffects = effects.filter { $0.isVisible(settings: settings) }
            guard !activeEffects.isEmpty else { return false }
            return activeEffects.allSatisfy { effect in
                effect.kind == .water || effect.kind == .waterFlow
                    || effect.source.lowercased().contains("water")
            }
        }

        private func canUseDirectMetalVHSPath() -> Bool {
            guard baseMaskImage == nil, copyBackground == false else { return false }
            let activeEffects = effects.filter { $0.isVisible(settings: settings) }
            guard !activeEffects.isEmpty else { return false }
            return activeEffects.allSatisfy { effect in
                effect.kind == .vhs || effect.source.lowercased().contains("vhs")
            }
        }

        private func canUseDirectMetalIrisPath() -> Bool {
            guard baseMaskImage == nil, copyBackground == false else { return false }
            let activeEffects = effects.filter { $0.isVisible(settings: settings) }
            guard !activeEffects.isEmpty else { return false }
            return activeEffects.allSatisfy { effect in
                effect.kind == .iris || effect.source.lowercased().contains("iris")
            }
        }

        private func canUseNativeMetalEffectStack() -> Bool {
            let activeEffects = effects.filter { $0.isVisible(settings: settings) }
            guard !activeEffects.isEmpty || baseMaskImage != nil else { return false }
            return activeEffects.allSatisfy { effect in
                nativeMetalEffectType(for: effect) != nil
            }
        }

        private func nativeMetalEffectType(for effect: SceneEffectInstance)
            -> SceneMetalEffectStackRenderer.EffectType?
        {
            if let specificType = nativeMetalSpecificEffectTypeFromShaderNames(for: effect) {
                return specificType
            }
            switch effect.kind {
            case .shake:
                return .shake
            case .spin:
                let source = effect.source.lowercased()
                if source.contains("rotate3d") {
                    return .shake
                }
                if source.contains("twirl") {
                    return .twirl
                }
                if source.contains("rotate2d") {
                    return .rotate2D
                }
                if source.contains("effects/t2") || source.contains("/t2/effect.json") {
                    return .rotate2D
                }
                return .rotate2D
            case .generic:
                let source = effect.source.lowercased()
                if let named = nativeMetalNamedEffectType(from: source) {
                    return named
                }
                if source.contains("effects/t2") || source.contains("/t2/effect.json") {
                    return .rotate2D
                }
                if source.contains("fisheye") {
                    return .fishEye
                }
                if source.contains("edgedetection") || source.contains("edge_detection") {
                    return .edgeDetection
                }
                if source.contains("skew") {
                    return .skew
                }
                if let family = effect.primaryShaderFamily,
                    let mapped = nativeMetalEffectType(for: family)
                {
                    return mapped
                }
                if let inferred = nativeMetalEffectTypeFromShaderPasses(for: effect) {
                    return inferred
                }
                return nil
            case .pulse:
                return .pulse
            case .water, .waterFlow:
                if effect.source.lowercased().contains("waterripple") {
                    return .waterRipple
                }
                if effect.source.lowercased().contains("waterwaves") {
                    return .waterWaves
                }
                return .water
            case .foliage:
                return .foliage
            case .blur:
                let source = effect.source.lowercased()
                if source.contains("motionblur") || source.contains("motion_blur") {
                    return .motionBlur
                }
                if source.contains("blurprecise") || source.contains("blur_precise") {
                    return .blurPrecise
                }
                if source.contains("blurradial") || source.contains("radialblur") {
                    return .blurRadial
                }
                return .blur
            case .tint:
                return .tint
            case .vhs:
                return .vhs
            case .filmGrain:
                return .filmGrain
            case .shine:
                return .shine
            case .godRays:
                return .godRays
            case .lightShafts:
                return .lightShafts
            case .iris:
                return .iris
            case .refraction:
                if effect.source.lowercased().contains("depthparallax") {
                    return .depthParallax
                }
                return .refraction
            case .scroll:
                return .scroll
            case .blend:
                if effect.source.lowercased().contains("opacity") {
                    return .opacity
                }
                if effect.source.lowercased().contains("blendgradient") {
                    return .blendGradient
                }
                return .blend
            case .chromatic:
                if effect.source.lowercased().contains("colorkey") {
                    return .colorKey
                }
                return .chromatic
            case .contrast:
                return .contrast
            case .skew:
                return .skew
            case .caustics:
                return .caustics
            case .shimmer:
                return .shimmer
            case .audioBar:
                return .audioBar
            case .fluidSimulation:
                return .fluidSimulation
            case .nitro:
                return .nitro
            case .xray:
                return .xray
            }
        }

        private func nativeMetalNamedEffectType(from lowerSource: String)
            -> SceneMetalEffectStackRenderer.EffectType?
        {
            if lowerSource.contains("cursorripple") || lowerSource.contains("cursor_ripple") {
                return .cursorRipple
            }
            if lowerSource.contains("depthparallax") || lowerSource.contains("topographic") {
                return .depthParallax
            }
            if lowerSource.contains("fire") || lowerSource.contains("ember")
                || lowerSource.contains("flame")
            {
                return .fire
            }
            if lowerSource.contains("glitter") || lowerSource.contains("sparkle") {
                return .glitter
            }
            if lowerSource.contains("motionblur") || lowerSource.contains("motion_blur") {
                return .motionBlur
            }
            if lowerSource.contains("blurprecise") || lowerSource.contains("blur_precise") {
                return .blurPrecise
            }
            if lowerSource.contains("blurradial") || lowerSource.contains("radialblur") {
                return .blurRadial
            }
            if lowerSource.contains("cloudmotion") || lowerSource.contains("clouds") {
                return .clouds
            }
            if lowerSource.contains("nitro") {
                return .nitro
            }
            if lowerSource.contains("spin") {
                return .rotate2D
            }
            if lowerSource.contains("perspective") {
                return .perspective
            }
            if lowerSource.contains("reflection") || lowerSource.contains("mirror") {
                return .reflection
            }
            if lowerSource.contains("swing") {
                return .swing
            }
            if lowerSource.contains("transform") {
                return .transform
            }
            if lowerSource.contains("twirl") {
                return .twirl
            }
            if lowerSource.contains("xray") {
                return .xray
            }
            return nil
        }

        private func nativeMetalEffectTypeFromShaderPasses(for effect: SceneEffectInstance)
            -> SceneMetalEffectStackRenderer.EffectType?
        {
            guard effect.hasAuthoritativeShaderPasses else { return nil }
            var resolvedTypes: [SceneMetalEffectStackRenderer.EffectType] = []
            for runtimePass in effect.shaderPasses {
                let type: SceneMetalEffectStackRenderer.EffectType?
                let shaderName = runtimePass.shaderName.lowercased()
                if shaderName.contains("blendgradient") {
                    type = .blendGradient
                } else if let named = nativeMetalNamedEffectType(from: shaderName) {
                    type = named
                } else if shaderName.contains("colorkey") {
                    type = .colorKey
                } else if shaderName.contains("fisheye") {
                    type = .fishEye
                } else if shaderName.contains("edgedetection")
                    || shaderName.contains("edge_detection")
                {
                    type = .edgeDetection
                } else if let mapped = nativeMetalEffectType(for: runtimePass.shaderFamily) {
                    type = mapped
                } else {
                    switch runtimePass.mslTranslation.kind {
                    case .genericImage:
                        type = .genericImage
                    case .blend:
                        type = .blend
                    case .waterFlow, .water:
                        type = .water
                    case .blur:
                        type = .blur
                    case .shake:
                        type = .shake
                    case .vhs:
                        type = .vhs
                    case .foliage:
                        type = .foliage
                    case .iris:
                        type = .iris
                    case .refraction:
                        type = .refraction
                    case .depthParallax:
                        type = .depthParallax
                    case .godRays:
                        type = .godRays
                    case .localContrast:
                        type = .contrast
                    case .tint:
                        type = .tint
                    case .shine:
                        type = .shine
                    case .chromaticAberration:
                        type = .chromatic
                    case .caustics:
                        type = .caustics
                    case .shimmer:
                        type = .shimmer
                    case .audioBar:
                        type = .audioBar
                    case .fluidSimulation:
                        type = .fluidSimulation
                    case .scroll:
                        type = .scroll
                    case .xray:
                        type = .xray
                    case .unsupported, .missingStage:
                        type = nil
                    }
                }
                guard let type else { return nil }
                resolvedTypes.append(type)
            }
            guard !resolvedTypes.isEmpty else { return nil }
            let first = resolvedTypes[0]
            return resolvedTypes.allSatisfy { $0 == first } ? first : nil
        }

        private func nativeMetalEffectType(for family: SceneShaderFamily)
            -> SceneMetalEffectStackRenderer.EffectType?
        {
            switch family {
            case .genericImage:
                return .genericImage
            case .blend:
                return .blend
            case .waterFlow, .water:
                return .water
            case .waterWaves:
                return .waterWaves
            case .waterRipple:
                return .waterRipple
            case .blur:
                return .blur
            case .blurPrecise:
                return .blurPrecise
            case .blurRadial:
                return .blurRadial
            case .motionBlur:
                return .motionBlur
            case .opacity:
                return .opacity
            case .shake:
                return .shake
            case .vhs:
                return .vhs
            case .filmGrain:
                return .filmGrain
            case .foliage:
                return .foliage
            case .iris:
                return .iris
            case .refraction:
                return .refraction
            case .xray:
                return .xray
            case .godRays:
                return .godRays
            case .lightShafts:
                return .lightShafts
            case .caustics:
                return .caustics
            case .shimmer:
                return .shimmer
            case .audioBar:
                return .audioBar
            case .depthParallax:
                return .depthParallax
            case .localContrast:
                return .contrast
            case .tint:
                return .tint
            case .fluidSimulation:
                return .fluidSimulation
            case .shine:
                return .shine
            case .chromaticAberration:
                return .chromatic
            case .scroll:
                return .scroll
            case .blendGradient:
                return .blendGradient
            case .colorKey:
                return .colorKey
            case .fishEye:
                return .fishEye
            case .edgeDetection:
                return .edgeDetection
            case .cursorRipple:
                return .cursorRipple
            case .skew:
                return .skew
            case .rotate2D:
                return .rotate2D
            case .clouds:
                return .clouds
            case .fire:
                return .fire
            case .glitter:
                return .glitter
            case .nitro:
                return .nitro
            case .perspective:
                return .perspective
            case .reflection:
                return .reflection
            case .swing:
                return .swing
            case .transform:
                return .transform
            case .twirl:
                return .twirl
            case .unsupported:
                return nil
            }
        }

        private func nativeMetalSpecificEffectTypeFromShaderNames(for effect: SceneEffectInstance)
            -> SceneMetalEffectStackRenderer.EffectType?
        {
            for runtimePass in effect.shaderPasses {
                let shaderName = runtimePass.shaderName.lowercased()
                if shaderName.contains("blendgradient") {
                    return .blendGradient
                }
                if let named = nativeMetalNamedEffectType(from: shaderName) {
                    return named
                }
                if shaderName.contains("colorkey") {
                    return .colorKey
                }
                if shaderName.contains("fisheye") {
                    return .fishEye
                }
                if shaderName.contains("edgedetection") || shaderName.contains("edge_detection") {
                    return .edgeDetection
                }
            }
            return nil
        }

        private func ensureShakeRenderer() -> SceneMetalShakeRenderer? {
            if let shakeRenderer {
                return shakeRenderer
            }
            guard let device else { return nil }
            let renderer = SceneMetalShakeRenderer(device: device)
            shakeRenderer = renderer
            return renderer
        }

        private func ensureWaterRenderer() -> SceneMetalWaterRenderer? {
            if let waterRenderer {
                return waterRenderer
            }
            guard let device else { return nil }
            let renderer = SceneMetalWaterRenderer(device: device)
            waterRenderer = renderer
            return renderer
        }

        private func ensureVHSRenderer() -> SceneMetalVHSRenderer? {
            if let vhsRenderer {
                return vhsRenderer
            }
            guard let device else { return nil }
            let renderer = SceneMetalVHSRenderer(device: device)
            vhsRenderer = renderer
            return renderer
        }

        private func ensureIrisRenderer() -> SceneMetalIrisRenderer? {
            if let irisRenderer {
                return irisRenderer
            }
            guard let device else { return nil }
            let renderer = SceneMetalIrisRenderer(device: device)
            irisRenderer = renderer
            return renderer
        }

        private func ensureEffectStackRenderer() -> SceneMetalEffectStackRenderer? {
            if let effectStackRenderer {
                return effectStackRenderer
            }
            guard let device else { return nil }
            let renderer = SceneMetalEffectStackRenderer(device: device)
            effectStackRenderer = renderer
            return renderer
        }

        private func encodeNativeMetalEffectStack(
            commandBuffer: MTLCommandBuffer,
            sourceTexture: MTLTexture,
            destinationTexture: MTLTexture,
            outputSize: CGSize,
            renderer: SceneMetalEffectStackRenderer,
            effects: [SceneEffectInstance],
            baseMaskImage: NSImage?,
            usePersistentScratch: Bool
        ) -> Bool {
            let activeEffects = effects.filter { $0.isVisible(settings: settings) }
            let hasBaseMask = baseMaskImage != nil
            let totalPassCount = activeEffects.count + (hasBaseMask ? 1 : 0)
            guard totalPassCount > 0,
                let pingPongA = scratchTexture(
                    matching: destinationTexture,
                    outputSize: outputSize,
                    slot: 0,
                    persistent: usePersistentScratch),
                let pingPongB = scratchTexture(
                    matching: destinationTexture,
                    outputSize: outputSize,
                    slot: 1,
                    persistent: usePersistentScratch),
                let white = fallbackWhiteTexture(),
                let transparent = fallbackTransparentTexture()
            else {
                return false
            }

            var currentTexture = sourceTexture
            var useFirstPingPong = true
            for (index, effect) in activeEffects.enumerated() {
                let effectEncodeStart = DispatchTime.now().uptimeNanoseconds
                guard
                    let parameters = nativeMetalParameters(
                        for: effect, outputSize: outputSize, time: time),
                    let resources = nativeMetalResources(
                        for: effect,
                        commandBuffer: commandBuffer,
                        renderer: renderer,
                        whiteTexture: white,
                        transparentTexture: transparent)
                else {
                    return false
                }

                let destination =
                    index == activeEffects.count - 1 && !hasBaseMask
                    ? destinationTexture
                    : (useFirstPingPong ? pingPongA : pingPongB)
                var encodeParameters = parameters
                if index == activeEffects.count - 1 && !hasBaseMask {
                    encodeParameters.reserved = 1
                }
                guard
                    renderer.encode(
                        commandBuffer: commandBuffer,
                        sourceTexture: currentTexture,
                        auxTexture: resources.aux,
                        auxTexture2: resources.aux2,
                        maskTexture: resources.mask,
                        destinationTexture: destination,
                        parameters: encodeParameters)
                else {
                    return false
                }
                let effectEncodeElapsed = DispatchTime.now().uptimeNanoseconds &- effectEncodeStart
                settings.effectTimingProfiler?.record(
                    kind: effect.kind,
                    elapsedNanoseconds: effectEncodeElapsed)

                currentTexture = destination
                useFirstPingPong.toggle()
            }

            if let baseMaskImage {
                let destination = destinationTexture
                var parameters = SceneMetalEffectStackRenderer.Parameters(
                    outputSize: SIMD2<Float>(
                        Float(max(1, outputSize.width)), Float(max(1, outputSize.height))),
                    time: Float(time),
                    effectType: SceneMetalEffectStackRenderer.EffectType.baseMask.rawValue)
                parameters.reserved = 1
                parameters.flags.x = 1
                guard let mask = texture(from: baseMaskImage),
                    renderer.encode(
                        commandBuffer: commandBuffer,
                        sourceTexture: currentTexture,
                        auxTexture: transparent,
                        auxTexture2: transparent,
                        maskTexture: mask,
                        destinationTexture: destination,
                        parameters: parameters)
                else {
                    return false
                }
            }
            return true
        }

        private func encodeMetalPassthrough(
            commandBuffer: MTLCommandBuffer,
            sourceTexture: MTLTexture,
            destinationTexture: MTLTexture,
            outputSize: CGSize,
            renderer: SceneMetalEffectStackRenderer
        ) -> Bool {
            guard let transparent = fallbackTransparentTexture(),
                let white = fallbackWhiteTexture()
            else {
                return false
            }
            var parameters = SceneMetalEffectStackRenderer.Parameters(
                outputSize: SIMD2<Float>(
                    Float(max(1, outputSize.width)), Float(max(1, outputSize.height))),
                time: Float(time),
                effectType: SceneMetalEffectStackRenderer.EffectType.genericImage.rawValue)
            parameters.reserved = 1
            return renderer.encode(
                commandBuffer: commandBuffer,
                sourceTexture: sourceTexture,
                auxTexture: transparent,
                auxTexture2: transparent,
                maskTexture: white,
                destinationTexture: destinationTexture,
                parameters: parameters)
        }

        private func clearRenderPassDescriptor(texture: MTLTexture) -> MTLRenderPassDescriptor {
            let descriptor = MTLRenderPassDescriptor()
            descriptor.colorAttachments[0].texture = texture
            descriptor.colorAttachments[0].loadAction = .clear
            descriptor.colorAttachments[0].storeAction = .store
            descriptor.colorAttachments[0].clearColor = MTLClearColor(
                red: 0, green: 0, blue: 0, alpha: 0)
            return descriptor
        }

        private func temporaryTexture(
            matching destinationTexture: MTLTexture,
            outputSize: CGSize,
            slot: Int
        ) -> MTLTexture? {
            let size = clampedTextureSize(outputSize)
            let width = max(1, Int(size.width.rounded()))
            let height = max(1, Int(size.height.rounded()))
            let existing = slot == 0 ? pingPongTextureA : pingPongTextureB
            if let existing,
                existing.width == width,
                existing.height == height,
                existing.pixelFormat == destinationTexture.pixelFormat
            {
                return existing
            }
            guard let device else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: destinationTexture.pixelFormat,
                width: width,
                height: height,
                mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                return nil
            }
            if slot == 0 {
                pingPongTextureA = texture
            } else {
                pingPongTextureB = texture
            }
            return texture
        }

        private func scratchTexture(
            matching destinationTexture: MTLTexture,
            outputSize: CGSize,
            slot: Int,
            persistent: Bool
        ) -> MTLTexture? {
            if persistent {
                return temporaryTexture(
                    matching: destinationTexture,
                    outputSize: outputSize,
                    slot: slot)
            }
            return makeTransientTexture(
                pixelFormat: destinationTexture.pixelFormat,
                outputSize: outputSize)
        }

        private func makeTransientTexture(
            pixelFormat: MTLPixelFormat,
            outputSize: CGSize
        ) -> MTLTexture? {
            let size = clampedTextureSize(outputSize)
            let width = max(1, Int(size.width.rounded()))
            let height = max(1, Int(size.height.rounded()))
            guard let device else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: pixelFormat,
                width: width,
                height: height,
                mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            return device.makeTexture(descriptor: descriptor)
        }

        private func clampedTextureSize(_ size: CGSize) -> CGSize {
            let maxDimension = CGFloat(Self.maximumMetalTextureDimension)
            let width = max(1, size.width)
            let height = max(1, size.height)
            let scale = min(1, maxDimension / max(width, height))
            return CGSize(
                width: floor(width * scale),
                height: floor(height * scale))
        }

        private struct NativeMetalResources {
            let aux: MTLTexture
            let aux2: MTLTexture
            let mask: MTLTexture
        }

        private func nativeMetalResources(
            for effect: SceneEffectInstance,
            commandBuffer: MTLCommandBuffer,
            renderer: SceneMetalEffectStackRenderer,
            whiteTexture: MTLTexture,
            transparentTexture: MTLTexture
        ) -> NativeMetalResources? {
            let aux: MTLTexture?
            let aux2: MTLTexture?
            let mask: MTLTexture?

            switch nativeMetalEffectType(for: effect) {
            case .shake?:
                aux = texture(from: effectTextureImage(effect, at: 1)) ?? fallbackFlowTexture()
                aux2 = texture(from: effectTextureImage(effect, at: 2)) ?? fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 3) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .rotate2D?:
                aux = transparentTexture
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 1) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .clouds?:
                aux =
                    texture(from: effectTextureImage(effect, at: 1))
                    ?? fallbackFoliageNoiseTexture()
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 2) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .skew?, .genericImage?, .audioBar?, .fluidSimulation?, .scroll?:
                aux = transparentTexture
                aux2 = fallbackPhaseTexture()
                mask = whiteTexture
            case .fire?, .glitter?:
                aux =
                    texture(from: effectTextureImage(effect, at: 1))
                    ?? fallbackFoliageNoiseTexture()
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 2) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .caustics?:
                aux =
                    texture(from: effectTextureImage(effect, at: 2))
                    ?? fallbackFoliageNoiseTexture()
                aux2 =
                    texture(
                        from: effectTextureImage(effect, at: 3) ?? effectTextureImage(effect, at: 4)
                    )
                    ?? fallbackFoliageNoiseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 1) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .shimmer?:
                aux =
                    texture(from: effectTextureImage(effect, at: 3))
                    ?? fallbackFoliageNoiseTexture()
                aux2 = texture(from: effectTextureImage(effect, at: 2)) ?? fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 1) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .water?:
                aux = texture(from: effectTextureImage(effect, at: 1)) ?? fallbackFlowTexture()
                aux2 = texture(from: effectTextureImage(effect, at: 2)) ?? fallbackPhaseTexture()
                mask = texture(from: effect.primaryMaskImage) ?? whiteTexture
            case .waterWaves?:
                aux =
                    texture(from: effectTextureImage(effect, at: 1) ?? effect.primaryMaskImage)
                    ?? whiteTexture
                aux2 = texture(from: effectTextureImage(effect, at: 2)) ?? fallbackPhaseTexture()
                mask = whiteTexture
            case .opacity?:
                aux = transparentTexture
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 1) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .waterRipple?:
                aux =
                    texture(from: effectTextureImage(effect, at: 2))
                    ?? fallbackFoliageNoiseTexture()
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 1) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .foliage?:
                aux =
                    texture(from: effectTextureImage(effect, at: 2))
                    ?? fallbackFoliageNoiseTexture()
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 1) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .blur?, .blurPrecise?, .blurRadial?, .motionBlur?,
                .tint?, .pulse?, .godRays?, .cursorRipple?, .twirl?,
                .nitro?, .perspective?, .reflection?, .swing?, .transform?:
                aux = transparentTexture
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(
                        from: effectTextureImage(effect, at: 1) ?? effectTextureImage(effect, at: 2)
                            ?? effect.primaryMaskImage) ?? whiteTexture
            case .lightShafts?:
                aux =
                    texture(from: effectTextureImage(effect, at: 1))
                    ?? fallbackFoliageNoiseTexture()
                aux2 = texture(from: effectTextureImage(effect, at: 2)) ?? transparentTexture
                mask =
                    texture(from: effectTextureImage(effect, at: 3) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .blendGradient?:
                aux = texture(from: effectTextureImage(effect, at: 1)) ?? whiteTexture
                aux2 =
                    texture(from: effectTextureImage(effect, at: 2))
                    ?? fallbackFoliageNoiseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 3) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .blend?:
                aux = texture(from: effectTextureImage(effect, at: 1)) ?? transparentTexture
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 7) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .refraction?:
                aux = texture(from: effectTextureImage(effect, at: 1)) ?? fallbackFlowTexture()
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 2) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .depthParallax?:
                aux = texture(from: effectTextureImage(effect, at: 1)) ?? fallbackPhaseTexture()
                aux2 = fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 2) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .xray?:
                aux =
                    texture(
                        from: effectTextureContent(effect, at: 1),
                        commandBuffer: commandBuffer,
                        renderer: renderer,
                        whiteTexture: whiteTexture,
                        transparentTexture: transparentTexture)
                    ?? transparentTexture
                aux2 = texture(from: effectTextureImage(effect, at: 2)) ?? fallbackPhaseTexture()
                mask =
                    texture(from: effectTextureImage(effect, at: 3) ?? effect.primaryMaskImage)
                    ?? whiteTexture
            case .colorKey?, .fishEye?, .edgeDetection?,
                .chromatic?, .contrast?, .filmGrain?, .shine?, .iris?:
                aux = transparentTexture
                aux2 = fallbackPhaseTexture()
                mask = texture(from: effect.primaryMaskImage) ?? whiteTexture
            default:
                aux = transparentTexture
                aux2 = fallbackPhaseTexture()
                mask = whiteTexture
            }

            guard let aux, let aux2, let mask else { return nil }
            return NativeMetalResources(aux: aux, aux2: aux2, mask: mask)
        }

        private func normalizedPointerPosition() -> SIMD2<Float> {
            let pointer = SceneMouseTracker.shared.normalizedPointerPosition(
                referenceFrame: pointerReferenceFrame())
            return SIMD2<Float>(Float(pointer.x), Float(pointer.y))
        }

        private func pointerReferenceFrame() -> CGRect? {
            guard let view, view.bounds.width > 1, view.bounds.height > 1 else {
                return nil
            }
            if let window = view.window {
                let windowRect = view.convert(view.bounds, to: nil)
                return window.convertToScreen(windowRect)
            }
            guard
                let screen = NSScreen.screens.first(where: { $0.frame.intersects(view.bounds) })
                    ?? NSScreen.main
            else {
                return nil
            }
            return screen.frame
        }

        private func nativeMetalParameters(
            for effect: SceneEffectInstance,
            outputSize: CGSize,
            time: TimeInterval
        ) -> SceneMetalEffectStackRenderer.Parameters? {
            guard let effectType = nativeMetalEffectType(for: effect) else { return nil }
            let metalTime = time * settings.directMetalAnimationRate
            var parameters = SceneMetalEffectStackRenderer.Parameters(
                outputSize: SIMD2<Float>(
                    Float(max(1, outputSize.width)), Float(max(1, outputSize.height))),
                time: Float(metalTime),
                effectType: effectType.rawValue)

            switch effectType {
            case .shake:
                let source = effect.source.lowercased()
                let friction = effect.vector(
                    ["friction"], fallback: [1, 1], at: metalTime, settings: settings)
                let bounds = effect.vector(
                    ["bounds"], fallback: [0, 1], at: metalTime, settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["speed", "frequency", "rate"], fallback: 1, at: metalTime,
                            settings: settings)),
                    Float(
                        effect.double(
                            ["amp", "amplitude", "strength", "shake"], fallback: 0.1, at: metalTime,
                            settings: settings)),
                    Float(max(0.01, friction.value(at: 0, fallback: 1))),
                    Float(max(0.01, friction.value(at: 1, fallback: 1))))
                parameters.p1 = SIMD4<Float>(
                    Float(bounds.value(at: 0, fallback: 0)),
                    Float(bounds.value(at: 1, fallback: 1)),
                    Float(
                        effect.double(
                            ["directionmode", "direction_mode", "direction"], fallback: 0,
                            at: metalTime, settings: settings
                        ).rounded()),
                    0)
                parameters.flags = SIMD4<Float>(
                    hasEffectTexture(effect, at: 2) ? 1 : 0,
                    hasEffectTexture(effect, at: 3) || effect.primaryMaskImage != nil ? 1 : 0,
                    0,
                    0)
                if source.contains("rotate3d") {
                    parameters.p3 = SIMD4<Float>(
                        1,
                        Float(
                            effect.double(
                                ["noise", "noisetime", "noisevalue"], fallback: 0, at: metalTime,
                                settings: settings)),
                        0,
                        0)
                }
            case .water:
                parameters.p0 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["speed", "flowspeed"], fallback: 1, at: metalTime, settings: settings)),
                    Float(
                        clamp(
                            effect.double(
                                ["strength", "amount", "amp", "flowamp"], fallback: 0.18,
                                at: metalTime, settings: settings), 0.01, 2)),
                    Float(
                        clamp(
                            effect.double(
                                ["phasescale", "scale"], fallback: 1, at: metalTime,
                                settings: settings), 0.05, 8)),
                    0)
                parameters.flags = SIMD4<Float>(
                    hasEffectTexture(effect, at: 2) ? 1 : 0,
                    0,
                    (effect.kind == .waterFlow || effect.source.lowercased().contains("waterflow"))
                        ? 1 : 0,
                    0)
            case .waterWaves:
                let direction = effect.double(
                    ["direction"], fallback: 0, at: metalTime, settings: settings)
                let direction2 = effect.double(
                    ["direction2"], fallback: 0, at: metalTime, settings: settings)
                let maskScale =
                    effect.textureResolution(at: 1)?.uvScale ?? CGSize(width: 1, height: 1)
                let timeOffsetScale =
                    effect.textureResolution(at: 2)?.uvScale ?? CGSize(width: 1, height: 1)
                let hasDualWaves = effect.hasValue([
                    "direction2", "speed2", "scale2", "exponent2", "offset2",
                ])
                parameters.p0 = SIMD4<Float>(
                    Float(effect.double(["speed"], fallback: 5, at: metalTime, settings: settings)),
                    Float(
                        max(
                            0.01,
                            effect.double(
                                ["scale"], fallback: 200, at: metalTime, settings: settings) / 10)),
                    Float(
                        max(
                            0.01,
                            effect.double(
                                ["exponent"], fallback: 1, at: metalTime, settings: settings))),
                    Float(
                        clamp(
                            effect.double(
                                ["strength"], fallback: 0.1, at: metalTime, settings: settings), 0,
                            1)))
                parameters.p1 = SIMD4<Float>(
                    Float(-sin(direction)),
                    Float(cos(direction)),
                    Float(-sin(direction2)),
                    Float(cos(direction2)))
                parameters.p2 = SIMD4<Float>(
                    Float(maskScale.width),
                    Float(maskScale.height),
                    Float(timeOffsetScale.width),
                    Float(timeOffsetScale.height))
                parameters.p3 = SIMD4<Float>(
                    Float(
                        effect.double(["speed2"], fallback: 3, at: metalTime, settings: settings)),
                    Float(
                        max(
                            0.01,
                            effect.double(
                                ["scale2"], fallback: 66, at: metalTime, settings: settings) / 10)),
                    Float(
                        max(
                            0.01,
                            effect.double(
                                ["exponent2"], fallback: 1, at: metalTime, settings: settings))),
                    Float(
                        effect.double(["offset2"], fallback: 0, at: metalTime, settings: settings)))
                parameters.flags = SIMD4<Float>(
                    hasEffectTexture(effect, at: 2) ? 1 : 0,
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0,
                    hasDualWaves ? 1 : 0,
                    0)
            case .opacity:
                let maskScale =
                    effect.textureResolution(at: 1)?.uvScale ?? CGSize(width: 1, height: 1)
                parameters.p0.x = Float(
                    clamp(
                        effect.double(
                            ["alpha", "opacity", "alphamultiply"], fallback: 1, at: metalTime,
                            settings: settings),
                        0,
                        1))
                parameters.p1 = SIMD4<Float>(
                    Float(maskScale.width),
                    Float(maskScale.height),
                    0,
                    0)
                parameters.flags.x =
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0
            case .waterRipple:
                let maskScale =
                    effect.textureResolution(at: 1)?.uvScale ?? CGSize(width: 1, height: 1)
                parameters.p0 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["animationspeed", "speed"], fallback: 0.15, at: metalTime,
                            settings: settings)),
                    Float(
                        effect.double(
                            ["scrollspeed"], fallback: 0, at: metalTime, settings: settings)),
                    Float(
                        effect.double(
                            ["scrolldirection", "direction"], fallback: 0, at: metalTime,
                            settings: settings)),
                    Float(
                        clamp(
                            effect.double(
                                ["scale"], fallback: 1, at: metalTime, settings: settings), 0.001,
                            10)))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["ratio"], fallback: 1, at: metalTime, settings: settings), 0.001,
                            10)),
                    Float(
                        clamp(
                            effect.double(
                                ["ripplestrength", "strength"], fallback: 0.02, at: metalTime,
                                settings: settings), 0, 1)),
                    0,
                    0)
                parameters.p2 = SIMD4<Float>(
                    Float(maskScale.width),
                    Float(maskScale.height),
                    0,
                    0)
                parameters.flags.x =
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0
            case .pulse:
                let bounds = effect.vector(
                    ["bounds"], fallback: [0, 1], at: metalTime, settings: settings)
                let low = normalizedRGB(
                    effect.vector(
                        ["tintlow", "colorlow"], fallback: [1, 1, 1], at: metalTime,
                        settings: settings))
                let high = normalizedRGB(
                    effect.vector(
                        ["tinthigh", "colorhigh"], fallback: [1, 1, 1], at: metalTime,
                        settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["speed", "frequency"], fallback: 3, at: metalTime, settings: settings)),
                    Float(
                        effect.double(
                            ["amount", "strength"], fallback: 1, at: metalTime, settings: settings)),
                    Float(effect.double(["phase"], fallback: 0, at: metalTime, settings: settings)),
                    Float(
                        max(
                            0.01,
                            effect.double(["power"], fallback: 1, at: metalTime, settings: settings)
                        )))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["noiseamount"], fallback: 0, at: metalTime, settings: settings)),
                    Float(
                        effect.double(
                            ["noisespeed"], fallback: 0.5, at: metalTime, settings: settings)),
                    Float(bounds.value(at: 0, fallback: 0)),
                    Float(bounds.value(at: 1, fallback: 1)))
                parameters.p2 = SIMD4<Float>(
                    Float(low.x),
                    Float(low.y),
                    Float(low.z),
                    hasEffectTexture(effect, at: 2) || effect.primaryMaskImage != nil ? 1 : 0)
                parameters.flags = SIMD4<Float>(
                    Float(high.x),
                    Float(high.y),
                    Float(high.z),
                    effect.bool(["pulsealpha"], fallback: false) ? 1 : 0)
            case .foliage:
                parameters.p0 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["strength", "amount"], fallback: 0.4, at: metalTime, settings: settings
                        )),
                    Float(
                        effect.double(["ratio"], fallback: 0.3, at: metalTime, settings: settings)),
                    Float(
                        effect.double(
                            ["speeduv", "speed"], fallback: 5, at: metalTime, settings: settings)),
                    Float(
                        effect.double(["phase"], fallback: 0.5, at: metalTime, settings: settings)))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["scrolldirection", "direction"], fallback: 0, at: metalTime,
                            settings: settings)),
                    Float(
                        max(
                            0.005,
                            abs(
                                effect.double(
                                    ["scale", "noisescale"], fallback: 0.05, at: metalTime,
                                    settings: settings)))),
                    Float(
                        max(
                            0.01,
                            effect.double(["power"], fallback: 1, at: metalTime, settings: settings)
                        )),
                    0)
                parameters.flags = SIMD4<Float>(
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0,
                    1,
                    0,
                    0)
            case .blur:
                let isCompositeBlur =
                    effect.hasValue(["compositealpha"])
                    || effect.hasValue(["compositecolor"])
                    || effect.hasValue(["compositeoffset"])
                let blurScale = effect.vector(
                    ["scale"], fallback: [1, 1], at: metalTime, settings: settings)
                let radiusFallback =
                    isCompositeBlur
                    ? max(
                        1,
                        max(
                            abs(blurScale.value(at: 0, fallback: 1)),
                            abs(blurScale.value(at: 1, fallback: 1))) * 2)
                    : 6
                let compositeOffset = effect.vector(
                    ["compositeoffset"], fallback: [0, 0], at: metalTime, settings: settings)
                let compositeColor = normalizedRGB(
                    effect.vector(
                        ["compositecolor"], fallback: [1, 1, 1], at: metalTime, settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        max(
                            0.25,
                            effect.double(
                                ["radius", "sigma", "blur", "strength", "amount"],
                                fallback: radiusFallback, at: metalTime, settings: settings))),
                    Float(
                        clamp(
                            effect.double(
                                ["compositealpha", "opacity", "alpha", "multiply"],
                                fallback: isCompositeBlur ? 0.5 : 1, at: metalTime,
                                settings: settings), 0, 1)),
                    0,
                    0)
                parameters.p1 = SIMD4<Float>(
                    Float(compositeOffset.value(at: 0, fallback: 0)),
                    Float(-compositeOffset.value(at: 1, fallback: 0)),
                    0,
                    0)
                parameters.p2 = SIMD4<Float>(
                    Float(compositeColor.x),
                    Float(compositeColor.y),
                    Float(compositeColor.z),
                    0)
                parameters.flags.x =
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0
                parameters.flags.y = isCompositeBlur ? 1 : 0
            case .tint:
                let color = normalizedRGB(
                    effect.vector(
                        ["color", "tint", "tinthigh", "tintcolor", "g_tintcolor"],
                        fallback: [1, 0, 0],
                        at: metalTime,
                        settings: settings))
                let blendMode =
                    effect.hasValue(["blendmode"])
                    ? effect.double(["blendmode"], fallback: 30, at: metalTime, settings: settings)
                    : shaderBlendMode(for: effect, fallback: 30)
                parameters.p0 = SIMD4<Float>(
                    Float(color.x),
                    Float(color.y),
                    Float(color.z),
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "amount", "strength", "alpha", "blendalpha"],
                                fallback: 1,
                                at: metalTime,
                                settings: settings),
                            0,
                            1)))
                parameters.p1.x = Float(blendMode.rounded())
                parameters.flags = SIMD4<Float>(
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0,
                    effect.bool(["invertmask", "maskinvert", "inversemask"], fallback: false)
                        ? 1 : 0,
                    0,
                    0)
            case .vhs:
                parameters.p0 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["noisealpha", "noise", "grain"], fallback: 0.08, at: metalTime,
                                settings: settings), 0, 0.3)),
                    Float(
                        clamp(
                            effect.double(
                                ["saturation"], fallback: 0.85, at: metalTime, settings: settings),
                            0, 2.5)),
                    Float(
                        clamp(
                            effect.double(
                                ["contrast"], fallback: 1.08, at: metalTime, settings: settings),
                            0.2, 3)),
                    0)
            case .filmGrain:
                parameters.p0 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["amount", "strength", "intensity", "noisealpha", "grain"],
                                fallback: 0.12, at: metalTime, settings: settings)
                                * settings.overlayStrength, 0, 0.6)),
                    Float(
                        max(
                            0.25,
                            effect.double(
                                ["scale", "size"], fallback: 1, at: metalTime, settings: settings))),
                    0,
                    0)
            case .shine:
                let color = normalizedRGB(
                    effect.vector(
                        ["color", "tint", "raycolor"],
                        fallback: [1, 1, 1],
                        at: metalTime,
                        settings: settings))
                let rayLength = effect.double(
                    ["raylength", "length"],
                    fallback: 0.012,
                    at: metalTime,
                    settings: settings)
                let radiusFallback = max(
                    4,
                    rayLength * max(Double(outputSize.width), Double(outputSize.height)))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        max(
                            1,
                            effect.double(
                                ["radius", "size", "blurradius"], fallback: radiusFallback,
                                at: metalTime, settings: settings))),
                    Float(
                        clamp(
                            effect.double(
                                ["rayintensity", "strength", "intensity", "amount"], fallback: 0.8,
                                at: metalTime, settings: settings) * settings.overlayStrength, 0, 3)
                    ),
                    0,
                    0)
                parameters.p1 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["raythreshold", "threshold"], fallback: 0.18, at: metalTime,
                                settings: settings), 0, 0.95)),
                    Float(
                        max(
                            0.5,
                            effect.double(
                                ["noisescale"], fallback: 1, at: metalTime, settings: settings) * 64
                        )),
                    Float(
                        effect.double(
                            ["noisespeed", "speed"], fallback: 0, at: metalTime, settings: settings)
                    ),
                    Float(
                        clamp(
                            effect.double(
                                ["noiseamount"], fallback: 0, at: metalTime, settings: settings), 0,
                            1)))
                parameters.p2 = SIMD4<Float>(
                    Float(color.x),
                    Float(color.y),
                    Float(color.z),
                    0)
                parameters.flags.x =
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0
            case .iris:
                let offset = irisOffset(effect: effect, time: metalTime, outputSize: outputSize)
                parameters.p0 = SIMD4<Float>(offset.x, offset.y, 0, 0)
                parameters.flags.x =
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0
            case .refraction:
                let scale = effect.vector(
                    ["scale"], fallback: [1, 1], at: metalTime, settings: settings)
                let strength = effect.double(
                    ["strength"], fallback: 0.08, at: metalTime, settings: settings)
                let signed = strength >= 0 ? 1.0 : -1.0
                let magnitude = pow(abs(strength), 2) * 0.9 * signed
                parameters.p0 = SIMD4<Float>(
                    Float(magnitude),
                    Float(magnitude),
                    Float(max(0.01, scale.value(at: 0, fallback: 1))),
                    Float(max(0.01, scale.value(at: 1, fallback: scale.value(at: 0, fallback: 1)))))
                parameters.flags.x =
                    hasEffectTexture(effect, at: 2) || effect.primaryMaskImage != nil ? 1 : 0
            case .scroll:
                let scale = effect.vector(
                    ["repeat", "scale"], fallback: [1, 1], at: metalTime, settings: settings)
                let speedVector = effect.vector(
                    ["speed", "speeduv", "velocity"], fallback: [0, 0], at: metalTime,
                    settings: settings)
                let speedX =
                    effect.hasValue(["speedx", "scrollx"])
                    ? effect.double(
                        ["speedx", "scrollx"], fallback: 0, at: metalTime, settings: settings)
                    : speedVector.value(at: 0, fallback: 0)
                let speedY =
                    effect.hasValue(["speedy", "scrolly"])
                    ? effect.double(
                        ["speedy", "scrolly"], fallback: 0, at: metalTime, settings: settings)
                    : speedVector.value(at: 1, fallback: 0)
                parameters.p0 = SIMD4<Float>(
                    Float(max(0.001, abs(scale.value(at: 0, fallback: 1)))),
                    Float(max(0.001, abs(scale.value(at: 1, fallback: 1)))),
                    Float(speedX),
                    Float(speedY))
            case .blend:
                let alpha = clamp(
                    effect.double(
                        ["alphamultiply", "alpha", "opacity"], fallback: 1, at: metalTime,
                        settings: settings)
                        * effect.double(
                            ["multiply"], fallback: 1, at: metalTime, settings: settings),
                    0,
                    1)
                let transformUV = effect.bool(["transformuv"], fallback: false)
                let transformRepeat = effect.double(
                    ["transformrepeat"], fallback: 0, at: metalTime, settings: settings)
                let blendOffset = effect.vector(
                    ["blendoffset"], fallback: [0, 0], at: metalTime, settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(alpha),
                    Float(
                        effect.double(["blendmode"], fallback: 0, at: metalTime, settings: settings)
                            .rounded()),
                    0,
                    0)
                parameters.p1 = SIMD4<Float>(
                    Float(blendOffset.value(at: 0, fallback: 0)),
                    Float(blendOffset.value(at: 1, fallback: 0)),
                    Float(
                        effect.double(
                            ["blendangle"], fallback: 0, at: metalTime, settings: settings)),
                    Float(
                        max(
                            0.001,
                            effect.double(
                                ["blendscale"], fallback: 1, at: metalTime, settings: settings))))
                parameters.flags = SIMD4<Float>(
                    hasEffectTexture(effect, at: 7) || effect.primaryMaskImage != nil ? 1 : 0,
                    transformUV ? 1 : 0,
                    Float(transformRepeat.rounded()),
                    0)
            case .blendGradient:
                parameters.p0 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["multiply"], fallback: 1, at: metalTime, settings: settings), 0, 1)
                    ),
                    Float(
                        max(
                            0.0001,
                            effect.double(
                                ["gradientscale"], fallback: 0.05, at: metalTime, settings: settings
                            ))),
                    Float(
                        clamp(
                            effect.double(
                                ["alpha", "alphamultiply"], fallback: 1, at: metalTime,
                                settings: settings), 0, 1)),
                    Float(
                        effect.double(["blendmode"], fallback: 0, at: metalTime, settings: settings)
                            .rounded()))
                parameters.flags = SIMD4<Float>(
                    hasEffectTexture(effect, at: 3) || effect.primaryMaskImage != nil ? 1 : 0,
                    effect.bool(["writealpha"], fallback: false) ? 1 : 0,
                    0,
                    0)
            case .colorKey:
                let color = normalizedRGB(
                    effect.vector(
                        ["color", "keycolor"], fallback: [1, 1, 1], at: metalTime,
                        settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(color.x),
                    Float(color.y),
                    Float(color.z),
                    Float(
                        clamp(
                            effect.double(
                                ["alpha", "keyalpha"], fallback: 0, at: metalTime,
                                settings: settings), 0, 1)))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        max(
                            0,
                            effect.double(
                                ["fuzziness", "fuzz", "keyfuzz"], fallback: 0, at: metalTime,
                                settings: settings))),
                    Float(
                        max(
                            0,
                            effect.double(
                                ["tolerance", "keytolerance"], fallback: 0.1, at: metalTime,
                                settings: settings))),
                    0,
                    0)
                parameters.flags = SIMD4<Float>(
                    effect.bool(["invert"], fallback: false) ? 1 : 0,
                    effect.bool(["flatten"], fallback: false) ? 1 : 0,
                    0,
                    0)
            case .fishEye:
                let center = effect.vector(
                    ["center"], fallback: [0.5, 0.5], at: metalTime, settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(clamp(center.value(at: 0, fallback: 0.5), 0, 1)),
                    Float(clamp(center.value(at: 1, fallback: 0.5), 0, 1)),
                    Float(
                        max(
                            0.0001,
                            effect.double(["size"], fallback: 1, at: metalTime, settings: settings))
                    ),
                    Float(
                        clamp(
                            effect.double(
                                ["distortion", "scale"], fallback: 1, at: metalTime,
                                settings: settings), 0, 2.5)))
                parameters.flags.x = effect.bool(["background"], fallback: true) ? 1 : 0
            case .edgeDetection:
                let outlineColor = normalizedRGB(
                    effect.vector(
                        ["outlinecolor"], fallback: [0, 0, 0], at: metalTime, settings: settings))
                let backgroundColor = normalizedRGB(
                    effect.vector(
                        ["outlinecolorbg"], fallback: [1, 1, 1], at: metalTime, settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        max(
                            0,
                            effect.double(
                                ["detectthreshold"], fallback: 0.5, at: metalTime,
                                settings: settings))),
                    Float(
                        max(
                            0,
                            effect.double(
                                ["detectmultiply"], fallback: 1, at: metalTime, settings: settings))
                    ),
                    Float(
                        clamp(
                            effect.double(
                                ["brightness", "blendbrightness"], fallback: 1, at: metalTime,
                                settings: settings), 0, 2)),
                    Float(
                        effect.double(["blendmode"], fallback: 0, at: metalTime, settings: settings)
                            .rounded()))
                parameters.p1 = SIMD4<Float>(
                    Float(1 / max(1, outputSize.width)),
                    Float(1 / max(1, outputSize.height)),
                    Float(
                        clamp(
                            effect.double(
                                ["alpha", "blendalpha"], fallback: 1, at: metalTime,
                                settings: settings), 0, 1)),
                    0)
                parameters.p2 = SIMD4<Float>(
                    Float(backgroundColor.x),
                    Float(backgroundColor.y),
                    Float(backgroundColor.z),
                    0)
                parameters.p3 = SIMD4<Float>(
                    Float(outlineColor.x),
                    Float(outlineColor.y),
                    Float(outlineColor.z),
                    0)
            case .chromatic:
                let direction = effect.vector(
                    ["direction", "offset"], fallback: [1, 0], at: metalTime, settings: settings)
                let amount = max(
                    0,
                    effect.double(
                        ["amount", "strength", "scale"], fallback: 2, at: metalTime,
                        settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(direction.value(at: 0, fallback: 1) * amount),
                    Float(direction.value(at: 1, fallback: 0) * amount),
                    0,
                    0)
            case .contrast:
                parameters.p0 = SIMD4<Float>(
                    Float(
                        max(
                            0,
                            effect.double(
                                ["amount", "strength", "contrast"], fallback: 1, at: metalTime,
                                settings: settings))),
                    Float(
                        max(
                            1,
                            effect.double(
                                ["radius", "blur", "scale"],
                                fallback: min(outputSize.width, outputSize.height) * 0.08,
                                at: metalTime, settings: settings))),
                    0,
                    0)
            case .godRays:
                let center = effect.vector(
                    ["center", "position", "sourceposition"], fallback: [0.5, 0.5], at: metalTime,
                    settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(clamp(center.value(at: 0, fallback: 0.5), 0, 1)),
                    Float(clamp(center.value(at: 1, fallback: 0.5), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["decay"], fallback: 0.92, at: metalTime, settings: settings), 0.5,
                            0.99)),
                    Float(
                        clamp(
                            effect.double(
                                ["strength", "intensity", "exposure"], fallback: 0.45,
                                at: metalTime, settings: settings) * settings.overlayStrength, 0, 2)
                    ))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["raylength", "length"], fallback: settings.rayBlur, at: metalTime,
                                settings: settings), 0.05, 2)),
                    Float(
                        clamp(
                            effect.double(
                                ["raythreshold", "threshold"], fallback: 0.45, at: metalTime,
                                settings: settings), 0, 1)),
                    0,
                    0)
                parameters.flags.x = effect.primaryMaskImage == nil ? 0 : 1
            case .lightShafts:
                let scale = effect.vector(
                    ["rayscale", "scale"], fallback: [0.5, 0.1], at: metalTime, settings: settings)
                let feather = effect.vector(
                    ["rayfeather", "feather"], fallback: [0.05, 0.2], at: metalTime,
                    settings: settings)
                let colorStart = normalizedRGB(
                    effect.vector(
                        ["colorastart", "colorstart", "color"], fallback: [1, 1, 1], at: metalTime,
                        settings: settings))
                let colorEnd = normalizedRGB(
                    effect.vector(
                        ["colorend", "colorbend"], fallback: [0.5, 0.8, 1], at: metalTime,
                        settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        effect.double(["raymode"], fallback: 0, at: metalTime, settings: settings)
                            .rounded()),
                    Float(
                        effect.double(
                            ["rayspeed", "speed"], fallback: 0.2, at: metalTime, settings: settings)
                    ),
                    Float(
                        clamp(
                            effect.double(
                                ["raysmoothness", "smoothness"], fallback: 0.75, at: metalTime,
                                settings: settings), 0.1, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["colorwintensity", "intensity"], fallback: 1, at: metalTime,
                                settings: settings) * settings.overlayStrength, 0, 10)))
                parameters.p1 = SIMD4<Float>(
                    Float(max(0.001, scale.value(at: 0, fallback: 0.5))),
                    Float(max(0.001, scale.value(at: 1, fallback: 0.1))),
                    Float(clamp(feather.value(at: 0, fallback: 0.05), 0, 0.5)),
                    Float(clamp(feather.value(at: 1, fallback: 0.2), 0, 0.5)))
                parameters.p2 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["rayradius", "radius"], fallback: 0.2, at: metalTime,
                                settings: settings), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["noisescale"], fallback: 1, at: metalTime, settings: settings), 0,
                            5)),
                    Float(
                        clamp(
                            effect.double(
                                ["noiseamount"], fallback: 0.33, at: metalTime, settings: settings),
                            0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["colorwexponent", "exponent"], fallback: 1, at: metalTime,
                                settings: settings), 0.2, 2)))
                parameters.p3 = SIMD4<Float>(
                    Float(colorStart.x),
                    Float(colorStart.y),
                    Float(colorStart.z),
                    Float(
                        effect.double(
                            ["blendmode"], fallback: 31, at: metalTime, settings: settings
                        ).rounded()))
                parameters.flags = SIMD4<Float>(
                    Float(colorEnd.x),
                    Float(colorEnd.y),
                    Float(colorEnd.z),
                    hasEffectTexture(effect, at: 3) || effect.primaryMaskImage != nil ? 1 : 0)
            case .rotate2D:
                let center = effect.vector(
                    ["center", "spincenter"], fallback: [0.5, 0.5], at: metalTime,
                    settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(center.value(at: 0, fallback: 0.5)),
                    Float(center.value(at: 1, fallback: 0.5)),
                    Float(
                        effect.double(["size"], fallback: 0.5, at: metalTime, settings: settings)),
                    Float(effect.double(["amount"], fallback: 1, at: metalTime, settings: settings))
                )
                parameters.p1 = SIMD4<Float>(
                    Float(effect.double(["speed"], fallback: 1, at: metalTime, settings: settings)),
                    Float(
                        max(
                            0.0001,
                            effect.double(
                                ["aspect"], fallback: 1, at: metalTime, settings: settings))),
                    Float(
                        max(
                            0.0001,
                            effect.double(["ratio"], fallback: 1, at: metalTime, settings: settings)
                        )),
                    Float(
                        effect.double(
                            ["angle", "axis"], fallback: 0, at: metalTime, settings: settings)))
                parameters.p2 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["noisevalue", "noise"], fallback: 0, at: metalTime, settings: settings)
                    ),
                    Float(
                        effect.double(
                            ["noisespeed"], fallback: 0.15, at: metalTime, settings: settings)),
                    Float(
                        effect.double(
                            ["noiseamount"], fallback: 0.5, at: metalTime, settings: settings)),
                    0)
                parameters.flags = SIMD4<Float>(
                    effect.bool(["elliptical"], fallback: false) ? 1 : 0,
                    effect.bool(["noise"], fallback: false) ? 1 : 0,
                    effect.bool(["repeat"], fallback: true) ? 1 : 0,
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0)
            case .clouds:
                let speeds = effect.vector(
                    ["speed", "cloudspeeds"], fallback: [0.01, -0.02], at: metalTime,
                    settings: settings)
                let scales = effect.vector(
                    ["scale", "cloudscales"], fallback: [1.3, 1.3, 0.5, 0.5], at: metalTime,
                    settings: settings)
                let colorStart = normalizedRGB(
                    effect.vector(
                        ["colorstart", "color1"], fallback: [1, 1, 1], at: metalTime,
                        settings: settings))
                let colorEnd = normalizedRGB(
                    effect.vector(
                        ["colorend", "color2"], fallback: [1, 1, 1], at: metalTime,
                        settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["alpha", "cloudsalpha"], fallback: 1, at: metalTime,
                                settings: settings), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["threshold", "cloudthreshold"], fallback: 0, at: metalTime,
                                settings: settings), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["feather", "cloudfeather"], fallback: 0.5, at: metalTime,
                                settings: settings), 0.001, 1)),
                    Float(
                        max(
                            0,
                            effect.double(
                                ["smoothness", "cloudlod"], fallback: 0, at: metalTime,
                                settings: settings))))
                parameters.p1 = SIMD4<Float>(
                    Float(speeds.value(at: 0, fallback: 0.01)),
                    Float(speeds.value(at: 1, fallback: -0.02)),
                    Float(scales.value(at: 0, fallback: 1.3)),
                    Float(scales.value(at: 1, fallback: 1.3)))
                parameters.p2 = SIMD4<Float>(
                    Float(scales.value(at: 2, fallback: 0.5)),
                    Float(scales.value(at: 3, fallback: 0.5)),
                    Float(
                        effect.double(["blendmode"], fallback: 0, at: metalTime, settings: settings)
                            .rounded()),
                    hasEffectTexture(effect, at: 2) || effect.primaryMaskImage != nil ? 1 : 0)
                parameters.p3 = SIMD4<Float>(
                    Float(colorStart.x),
                    Float(colorStart.y),
                    Float(colorStart.z),
                    Float(
                        effect.double(["shading"], fallback: 0, at: metalTime, settings: settings)
                            .rounded()))
                parameters.flags = SIMD4<Float>(
                    Float(colorEnd.x),
                    Float(colorEnd.y),
                    Float(colorEnd.z),
                    effect.bool(["writealpha"], fallback: false) ? 1 : 0)
            case .skew:
                parameters.p0 = SIMD4<Float>(
                    Float(effect.double(["top"], fallback: 0, at: metalTime, settings: settings)),
                    Float(
                        effect.double(["bottom"], fallback: 0, at: metalTime, settings: settings)),
                    Float(effect.double(["left"], fallback: 0, at: metalTime, settings: settings)),
                    Float(effect.double(["right"], fallback: 0, at: metalTime, settings: settings)))
                parameters.flags = SIMD4<Float>(
                    effect.bool(["repeat"], fallback: false) ? 1 : 0,
                    effect.bool(["vertexoffset"], fallback: false) ? 1 : 0,
                    0,
                    0)
            case .genericImage:
                break
            case .caustics:
                let colorA = normalizedRGB(
                    effect.vector(
                        ["colora", "color"], fallback: [1, 1, 1], at: metalTime, settings: settings)
                )
                let colorB = normalizedRGB(
                    effect.vector(
                        ["colorb"], fallback: [0.25, 0.7, 1], at: metalTime, settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["brightness", "intensity"], fallback: 1, at: metalTime,
                                settings: settings), 0, 5)),
                    Float(
                        clamp(
                            effect.double(
                                ["glow"], fallback: 0.5, at: metalTime, settings: settings), 0, 5)),
                    Float(
                        max(
                            0.01,
                            effect.double(["scale"], fallback: 1, at: metalTime, settings: settings)
                        )),
                    Float(
                        effect.double(["speed"], fallback: 0.2, at: metalTime, settings: settings)))
                parameters.p1 = SIMD4<Float>(
                    Float(effect.double(["phase"], fallback: 0, at: metalTime, settings: settings)),
                    Float(
                        clamp(
                            effect.double(
                                ["distortion"], fallback: 0.2, at: metalTime, settings: settings),
                            0, 2)),
                    Float(
                        clamp(
                            effect.double(
                                ["chromatic"], fallback: 0.2, at: metalTime, settings: settings), 0,
                            2)),
                    Float(
                        effect.double(
                            ["blendmode"], fallback: 31, at: metalTime, settings: settings
                        ).rounded()))
                parameters.p2 = SIMD4<Float>(
                    Float(colorA.x), Float(colorA.y), Float(colorA.z),
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0)
                parameters.flags = SIMD4<Float>(
                    Float(colorB.x), Float(colorB.y), Float(colorB.z), 0)
            case .shimmer:
                let color = normalizedRGB(
                    effect.vector(
                        ["color", "tint"], fallback: [1, 1, 1], at: metalTime, settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        effect.double(["direction"], fallback: 0, at: metalTime, settings: settings)
                    ),
                    Float(
                        max(
                            0.01,
                            effect.double(["scale"], fallback: 1, at: metalTime, settings: settings)
                        )),
                    Float(
                        effect.double(["speed"], fallback: 0.2, at: metalTime, settings: settings)),
                    Float(
                        max(
                            0.01,
                            effect.double(["delay"], fallback: 1, at: metalTime, settings: settings)
                        )))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        max(
                            0.001,
                            effect.double(
                                ["width"], fallback: 0.4, at: metalTime, settings: settings))),
                    Float(
                        clamp(
                            effect.double(
                                ["amount", "alpha"], fallback: 1, at: metalTime, settings: settings),
                            0, 2)),
                    Float(
                        effect.double(["offset"], fallback: 0, at: metalTime, settings: settings)),
                    Float(
                        effect.double(["timescale"], fallback: 1, at: metalTime, settings: settings)
                    ))
                parameters.p2 = SIMD4<Float>(
                    Float(color.x), Float(color.y), Float(color.z),
                    Float(
                        effect.double(
                            ["blendmode"], fallback: 31, at: metalTime, settings: settings
                        ).rounded()))
                parameters.flags = SIMD4<Float>(
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0,
                    hasEffectTexture(effect, at: 2) ? 1 : 0,
                    Float(
                        effect.double(["mode"], fallback: 0, at: metalTime, settings: settings)
                            .rounded()),
                    0)
            case .audioBar:
                let colorA = normalizedRGB(
                    effect.vector(
                        ["color", "color1"], fallback: [1, 1, 1], at: metalTime, settings: settings)
                )
                let colorB = normalizedRGB(
                    effect.vector(
                        ["color2"], fallback: [0.6, 0.8, 1], at: metalTime, settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        max(
                            0,
                            effect.double(
                                ["gap", "spacing"], fallback: 8, at: metalTime, settings: settings))
                    ),
                    Float(
                        max(
                            0,
                            effect.double(["bars"], fallback: 64, at: metalTime, settings: settings)
                        )),
                    Float(
                        clamp(
                            effect.double(
                                ["length", "height"], fallback: 0.5, at: metalTime,
                                settings: settings), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["origin"], fallback: 0, at: metalTime, settings: settings), 0, 1)))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(["cap"], fallback: 1, at: metalTime, settings: settings),
                            0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["alpha", "opacity"], fallback: 1, at: metalTime, settings: settings
                            ), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["samples"], fallback: 64, at: metalTime, settings: settings), 8,
                            128)),
                    Float(
                        effect.double(["barstyle"], fallback: 0, at: metalTime, settings: settings)
                            .rounded()))
                parameters.p2 = SIMD4<Float>(Float(colorA.x), Float(colorA.y), Float(colorA.z), 0)
                parameters.p3 = SIMD4<Float>(
                    effect.bool(["writealpha"], fallback: false) ? 1 : 0,
                    Float(
                        effect.double(
                            ["blendmode"], fallback: 31, at: metalTime, settings: settings
                        ).rounded()),
                    0,
                    0)
                parameters.flags = SIMD4<Float>(
                    Float(colorB.x), Float(colorB.y), Float(colorB.z), 0)
            case .fluidSimulation:
                let p0 = effect.vector(
                    ["point0", "source0"], fallback: [0.35, 0.5], at: metalTime, settings: settings)
                let p1 = effect.vector(
                    ["point1", "source1"], fallback: [0.65, 0.5], at: metalTime, settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "amount"], fallback: 0.5, at: metalTime,
                                settings: settings), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["brightness", "intensity"], fallback: 0.5, at: metalTime,
                                settings: settings), 0, 3)),
                    Float(
                        effect.double(["hue"], fallback: 0.55, at: metalTime, settings: settings)),
                    Float(
                        max(
                            0.001,
                            effect.double(
                                ["feather"], fallback: 1, at: metalTime, settings: settings))))
                parameters.p1 = SIMD4<Float>(
                    Float(clamp(p0.value(at: 0, fallback: 0.35), 0, 1)),
                    Float(clamp(p0.value(at: 1, fallback: 0.5), 0, 1)),
                    Float(clamp(p1.value(at: 0, fallback: 0.65), 0, 1)),
                    Float(clamp(p1.value(at: 1, fallback: 0.5), 0, 1)))
                parameters.p2 = SIMD4<Float>(
                    Float(
                        max(
                            0.001,
                            effect.double(
                                ["radius0"], fallback: 0.12, at: metalTime, settings: settings))),
                    Float(
                        max(
                            0.001,
                            effect.double(
                                ["radius1"], fallback: 0.12, at: metalTime, settings: settings))),
                    Float(
                        effect.double(
                            ["direction0"], fallback: 0, at: metalTime, settings: settings)),
                    Float(
                        effect.double(
                            ["direction1"], fallback: .pi, at: metalTime, settings: settings)))
                parameters.p3.z = Float(
                    max(
                        0.01,
                        effect.double(
                            ["curl", "scale"], fallback: 1, at: metalTime, settings: settings)))
            case .cursorRipple:
                let pointer = normalizedPointerPosition()
                let center = effect.vector(
                    ["center", "origin", "position"],
                    fallback: [
                        Double(pointer.x) * 0.5 + 0.5,
                        Double(pointer.y) * 0.5 + 0.5,
                    ],
                    at: metalTime,
                    settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(clamp(center.value(at: 0, fallback: 0.5), 0, 1)),
                    Float(clamp(center.value(at: 1, fallback: 0.5), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["size", "radius", "pointerscale"], fallback: 0.2, at: metalTime,
                                settings: settings), 0.001, 1.5)),
                    Float(
                        clamp(
                            effect.double(
                                ["strength", "amount", "ripplestrength"], fallback: 0.018,
                                at: metalTime, settings: settings), -0.5, 0.5)))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["speed", "animationspeed"], fallback: 1.2, at: metalTime,
                            settings: settings)),
                    Float(
                        effect.double(
                            ["rings", "frequency", "scale"], fallback: 10, at: metalTime,
                            settings: settings)),
                    Float(
                        clamp(
                            effect.double(
                                ["softness", "smoothness"], fallback: 0.4, at: metalTime,
                                settings: settings), 0.001, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "alpha"], fallback: 1, at: metalTime, settings: settings
                            ), 0, 1)))
            case .depthParallax:
                let pointer = normalizedPointerPosition()
                let depthScale =
                    effect.textureResolution(at: 1)?.uvScale ?? CGSize(width: 1, height: 1)
                parameters.p0 = SIMD4<Float>(
                    pointer.x,
                    pointer.y,
                    Float(
                        clamp(
                            effect.double(
                                ["strength", "amount", "parallaxstrength"], fallback: 0.05,
                                at: metalTime, settings: settings)
                                * settings.cursorParallaxStrength,
                            0,
                            0.3)),
                    0)
                parameters.p1 = SIMD4<Float>(
                    Float(depthScale.width), Float(depthScale.height), 0, 0)
                parameters.flags.x = hasEffectTexture(effect, at: 1) ? 1 : 0
            case .fire:
                let colorA = normalizedRGB(
                    effect.vector(
                        ["color", "colora", "colorstart"], fallback: [1, 0.22, 0.02], at: metalTime,
                        settings: settings))
                let colorB = normalizedRGB(
                    effect.vector(
                        ["colorb", "colorend"], fallback: [1, 0.86, 0.18], at: metalTime,
                        settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["speed", "animationspeed"], fallback: 0.35, at: metalTime,
                            settings: settings)),
                    Float(
                        max(
                            0.01,
                            effect.double(
                                ["scale"], fallback: 2.5, at: metalTime, settings: settings))),
                    Float(
                        clamp(
                            effect.double(
                                ["intensity", "brightness", "strength"], fallback: 1, at: metalTime,
                                settings: settings) * settings.overlayStrength, 0, 5)),
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "alpha"], fallback: 0.75, at: metalTime,
                                settings: settings), 0, 1)))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["threshold"], fallback: 0.38, at: metalTime, settings: settings),
                            0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["feather", "softness"], fallback: 0.24, at: metalTime,
                                settings: settings), 0.001, 1)),
                    0,
                    0)
                parameters.p2 = SIMD4<Float>(Float(colorA.x), Float(colorA.y), Float(colorA.z), 0)
                parameters.p3 = SIMD4<Float>(Float(colorB.x), Float(colorB.y), Float(colorB.z), 0)
                parameters.flags.x =
                    hasEffectTexture(effect, at: 2) || effect.primaryMaskImage != nil ? 1 : 0
            case .glitter:
                let color = normalizedRGB(
                    effect.vector(
                        ["color", "tint"], fallback: [1, 1, 1], at: metalTime, settings: settings))
                parameters.p0 = SIMD4<Float>(
                    Float(
                        max(
                            4,
                            effect.double(
                                ["density", "scale"], fallback: 90, at: metalTime,
                                settings: settings))),
                    Float(
                        effect.double(
                            ["speed", "twinklespeed"], fallback: 6, at: metalTime,
                            settings: settings)),
                    Float(
                        clamp(
                            effect.double(
                                ["size"], fallback: 0.18, at: metalTime, settings: settings), 0.001,
                            0.5)),
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "alpha", "amount"], fallback: 0.8, at: metalTime,
                                settings: settings), 0, 1)))
                parameters.p1 = SIMD4<Float>(
                    Float(color.x),
                    Float(color.y),
                    Float(color.z),
                    Float(
                        clamp(
                            effect.double(
                                ["intensity", "brightness"], fallback: 1.5, at: metalTime,
                                settings: settings) * settings.overlayStrength, 0, 5)))
                parameters.flags.x =
                    hasEffectTexture(effect, at: 2) || effect.primaryMaskImage != nil ? 1 : 0
            case .motionBlur:
                let direction = effect.vector(
                    ["direction", "offset"], fallback: [1, 0], at: metalTime, settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(direction.value(at: 0, fallback: 1)),
                    Float(direction.value(at: 1, fallback: 0)),
                    Float(
                        max(
                            0,
                            effect.double(
                                ["radius", "amount", "strength", "samples"], fallback: 16,
                                at: metalTime, settings: settings))),
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "alpha"], fallback: 1, at: metalTime, settings: settings
                            ), 0, 1)))
            case .blurPrecise:
                parameters.p0 = SIMD4<Float>(
                    Float(
                        max(
                            0.25,
                            effect.double(
                                ["radius", "sigma", "blur", "strength", "amount"], fallback: 8,
                                at: metalTime, settings: settings))),
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "alpha", "multiply"], fallback: 1, at: metalTime,
                                settings: settings), 0, 1)),
                    0,
                    0)
                parameters.flags.x =
                    hasEffectTexture(effect, at: 1) || effect.primaryMaskImage != nil ? 1 : 0
            case .blurRadial:
                let center = effect.vector(
                    ["center", "origin"], fallback: [0.5, 0.5], at: metalTime, settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(clamp(center.value(at: 0, fallback: 0.5), 0, 1)),
                    Float(clamp(center.value(at: 1, fallback: 0.5), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["radius", "amount", "strength"], fallback: 0.18, at: metalTime,
                                settings: settings), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "alpha"], fallback: 1, at: metalTime, settings: settings
                            ), 0, 1)))
            case .nitro:
                parameters.p0 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["speed", "animationspeed"], fallback: 1, at: metalTime,
                            settings: settings)),
                    Float(
                        effect.double(
                            ["strength", "amount"], fallback: 4, at: metalTime, settings: settings)),
                    Float(
                        clamp(
                            effect.double(
                                ["chromatic", "aberration"], fallback: 0.7, at: metalTime,
                                settings: settings), 0, 2)),
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "alpha"], fallback: 1, at: metalTime, settings: settings
                            ), 0, 1)))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        max(
                            1,
                            effect.double(
                                ["bands", "scale"], fallback: 24, at: metalTime, settings: settings)
                        )),
                    Float(
                        clamp(
                            effect.double(
                                ["contrast"], fallback: 1.15, at: metalTime, settings: settings),
                            0.1, 4)),
                    Float(
                        effect.double(
                            ["brightness"], fallback: 0, at: metalTime, settings: settings)),
                    0)
            case .perspective:
                let center = effect.vector(
                    ["center", "origin"], fallback: [0.5, 0.5], at: metalTime, settings: settings)
                let pointer = normalizedPointerPosition()
                let tilt = effect.vector(
                    ["tilt", "amount", "strength"],
                    fallback: [Double(pointer.x) * 0.25, Double(pointer.y) * 0.25],
                    at: metalTime,
                    settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(clamp(center.value(at: 0, fallback: 0.5), 0, 1)),
                    Float(clamp(center.value(at: 1, fallback: 0.5), 0, 1)),
                    Float(tilt.value(at: 0, fallback: Double(pointer.x) * 0.25)),
                    Float(tilt.value(at: 1, fallback: Double(pointer.y) * 0.25)))
                parameters.p1.x = Float(
                    max(
                        0.001,
                        effect.double(
                            ["zoom", "scale"], fallback: 1, at: metalTime, settings: settings)))
                parameters.flags.x = effect.bool(["repeat"], fallback: false) ? 1 : 0
            case .reflection:
                parameters.p0 = SIMD4<Float>(
                    Float(
                        clamp(
                            effect.double(
                                ["axis", "position", "center"], fallback: 0.5, at: metalTime,
                                settings: settings), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["opacity", "alpha", "strength"], fallback: 0.5, at: metalTime,
                                settings: settings), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["fade", "falloff"], fallback: 0.5, at: metalTime,
                                settings: settings), 0.001, 1)),
                    0)
                parameters.flags.x = effect.bool(["vertical"], fallback: false) ? 1 : 0
            case .swing:
                let center = effect.vector(
                    ["center", "origin", "pivot"], fallback: [0.5, 0], at: metalTime,
                    settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(clamp(center.value(at: 0, fallback: 0.5), 0, 1)),
                    Float(clamp(center.value(at: 1, fallback: 0), 0, 1)),
                    Float(
                        effect.double(
                            ["speed", "frequency"], fallback: 1, at: metalTime, settings: settings)),
                    Float(effect.double(["phase"], fallback: 0, at: metalTime, settings: settings)))
                parameters.p1.x = Float(
                    effect.double(
                        ["angle", "amount", "strength"], fallback: 0.2, at: metalTime,
                        settings: settings))
            case .transform:
                let center = effect.vector(
                    ["center", "origin"], fallback: [0.5, 0.5], at: metalTime, settings: settings)
                let offset = effect.vector(
                    ["offset", "translation", "translate"], fallback: [0, 0], at: metalTime,
                    settings: settings)
                let scale = effect.vector(
                    ["scale"], fallback: [1, 1], at: metalTime, settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(center.value(at: 0, fallback: 0.5)),
                    Float(center.value(at: 1, fallback: 0.5)),
                    Float(offset.value(at: 0, fallback: 0)),
                    Float(offset.value(at: 1, fallback: 0)))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        effect.double(
                            ["angle", "rotation"], fallback: 0, at: metalTime, settings: settings)),
                    Float(
                        effect.double(
                            ["speed", "rotationspeed"], fallback: 0, at: metalTime,
                            settings: settings)),
                    Float(max(0.001, scale.value(at: 0, fallback: 1))),
                    Float(max(0.001, scale.value(at: 1, fallback: scale.value(at: 0, fallback: 1))))
                )
                parameters.flags.x = effect.bool(["repeat"], fallback: false) ? 1 : 0
            case .twirl:
                let center = effect.vector(
                    ["center", "origin"], fallback: [0.5, 0.5], at: metalTime, settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(clamp(center.value(at: 0, fallback: 0.5), 0, 1)),
                    Float(clamp(center.value(at: 1, fallback: 0.5), 0, 1)),
                    Float(
                        clamp(
                            effect.double(
                                ["radius", "size"], fallback: 0.5, at: metalTime, settings: settings
                            ), 0.001, 2)),
                    Float(
                        effect.double(
                            ["angle", "amount", "strength"], fallback: 2.5, at: metalTime,
                            settings: settings)))
            case .xray:
                let pointer = normalizedPointerPosition()
                let pointerScale = max(
                    0.01,
                    effect.double(
                        ["pointerscale", "ui_editor_particle_element_exponent"],
                        fallback: 5,
                        at: metalTime,
                        settings: settings))
                let radius = clamp(
                    effect.double(
                        ["size", "radius"], fallback: 0.5 / pointerScale, at: metalTime,
                        settings: settings),
                    0.001,
                    0.2)
                let center = effect.vector(
                    ["center", "position"],
                    fallback: [
                        Double(pointer.x) * 0.5 + 0.5,
                        1 - (Double(pointer.y) * 0.5 + 0.5),
                    ],
                    at: metalTime,
                    settings: settings)
                parameters.p0 = SIMD4<Float>(
                    Float(clamp(center.value(at: 0, fallback: 0.5), 0, 1)),
                    Float(clamp(center.value(at: 1, fallback: 0.5), 0, 1)),
                    Float(radius),
                    Float(
                        clamp(
                            effect.double(
                                ["softness", "edge", "smooth"], fallback: 0.18, at: metalTime,
                                settings: settings), 0.04, 0.45)))
                parameters.p1 = SIMD4<Float>(
                    Float(
                        max(
                            0,
                            effect.double(
                                [
                                    "multiply", "ui_editor_properties_multiply", "strength",
                                    "opacity",
                                ], fallback: 1, at: metalTime, settings: settings))),
                    Float(pointerScale),
                    0,
                    0)
                parameters.flags = SIMD4<Float>(
                    hasEffectTexture(effect, at: 3) || effect.primaryMaskImage != nil ? 1 : 0,
                    hasEffectTexture(effect, at: 2) ? 1 : 0,
                    0,
                    0)
            case .baseMask:
                break
            }
            return parameters
        }

        private func irisOffset(
            effect: SceneEffectInstance,
            time: TimeInterval,
            outputSize: CGSize
        ) -> SIMD2<Float> {
            let speed = effect.double(["speed"], fallback: 1, at: time, settings: settings)
            let rough = max(
                0.01, effect.double(["rough"], fallback: 0.2, at: time, settings: settings))
            let noiseAmount = effect.double(
                ["noiseamount"], fallback: 0.5, at: time, settings: settings)
            let phase = effect.double(["phase"], fallback: 0, at: time, settings: settings)
            let scalePt = effect.vector(["scale"], fallback: [1, 1], at: time, settings: settings)
            let t = time * speed + phase
            let lowDt = floor(t)
            let fracT = t - lowDt
            let m2x = sin(1.9 * lowDt)
            let m2y = sin(1.9 * (lowDt + 1))
            let moveStartX = m2x + sin(2.5 * lowDt + 1)
            let moveStartY = m2x + sin(2.5 * lowDt + 2)
            let moveEndX = m2y + sin(2.5 * (lowDt + 1) + 1)
            let moveEndY = m2y + sin(2.5 * (lowDt + 1) + 2)
            let cosVal = cos(fracT * .pi) * -0.5 + 0.5
            let lo = max(0, 1 - rough)
            let blend = max(0, min(1, (cosVal - lo) / max(1e-6, 1 - lo)))
            let smooth = blend * blend * (3 - 2 * blend)
            var x = moveStartX + (moveEndX - moveStartX) * smooth
            var y = moveStartY + (moveEndY - moveStartY) * smooth
            x += sin(t) * noiseAmount
            y += cos(t) * noiseAmount
            let scaleX = scalePt.value(at: 0, fallback: 1)
            let scaleY = scalePt.value(at: 1, fallback: scaleX)
            return SIMD2<Float>(
                Float(x * scaleX * 0.001 * outputSize.width),
                Float(y * scaleY * 0.001 * outputSize.height))
        }

        private func normalizedRGB(_ values: [Double]) -> SIMD3<Double> {
            let divisor: Double = values.prefix(3).contains { $0 > 1 } ? 255 : 1
            return SIMD3<Double>(
                clamp(values.value(at: 0, fallback: 1) / divisor, 0, 1),
                clamp(values.value(at: 1, fallback: 1) / divisor, 0, 1),
                clamp(values.value(at: 2, fallback: 1) / divisor, 0, 1))
        }

        private func effectTextureImage(_ effect: SceneEffectInstance, at index: Int) -> NSImage? {
            for runtimePass in effect.shaderPasses.sorted(by: { $0.index < $1.index }) {
                if case .image(let image) = runtimePass.textureContentsByIndex[index] {
                    return image
                }
                if case .renderTarget(let target) = runtimePass.textureContentsByIndex[index] {
                    return target.sourceImage
                }
            }
            return effect.textureImage(at: index)
        }

        private func effectTextureContent(
            _ effect: SceneEffectInstance,
            at index: Int
        ) -> SceneEffectTextureContent? {
            for runtimePass in effect.shaderPasses.sorted(by: { $0.index < $1.index }) {
                if let content = runtimePass.textureContentsByIndex[index] {
                    return content
                }
            }
            return effect.textureContent(at: index)
        }

        private func shaderBlendMode(for effect: SceneEffectInstance, fallback: Double) -> Double {
            for runtimePass in effect.shaderPasses.sorted(by: { $0.index < $1.index }) {
                if let combo = runtimePass.combos["blendmode"],
                    let value = combo.doubleValue
                {
                    return value
                }
                if let constant = runtimePass.constants["blendmode"],
                    let value = constant.doubleValue
                {
                    return value
                }
            }
            return fallback
        }

        private func hasEffectTexture(_ effect: SceneEffectInstance, at index: Int) -> Bool {
            effectTextureImage(effect, at: index) != nil
        }

        @discardableResult
        private func ensureSourceTexture(for image: NSImage) -> Bool {
            let identity = ObjectIdentifier(image)
            if sourceTexture != nil, sourceTextureIdentity == identity {
                return true
            }
            sourceTextureIdentity = identity
            sourceTexture = makeTexture(from: image)
            flowTexture = nil
            flowTextureIdentity = nil
            timeOffsetTexture = nil
            timeOffsetTextureIdentity = nil
            maskTexture = nil
            maskTextureIdentity = nil
            return sourceTexture != nil
        }

        private func makeShakeParameters(
            effects: [SceneEffectInstance],
            time: TimeInterval,
            outputSize: CGSize
        ) -> SceneMetalShakeRenderer.Parameters? {
            let metalTime = time * settings.directMetalAnimationRate
            let shakeEffects = effects.filter { effect in
                effect.isVisible(settings: settings)
                    && (effect.kind == .shake || effect.source.lowercased().contains("shake"))
            }
            guard !shakeEffects.isEmpty else { return nil }

            let primaryEffect = shakeEffects[0]
            let speed = primaryEffect.double(
                ["speed", "frequency", "rate"],
                fallback: 1,
                at: metalTime,
                settings: settings)
            let amp = primaryEffect.double(
                ["amp", "amplitude", "strength", "shake"],
                fallback: 0.1,
                at: metalTime,
                settings: settings)
            let friction = primaryEffect.vector(
                ["friction"],
                fallback: [1, 1],
                at: metalTime,
                settings: settings)
            let bounds = primaryEffect.vector(
                ["bounds"],
                fallback: [0, 1],
                at: metalTime,
                settings: settings)
            let directionMode = primaryEffect.double(
                ["directionmode", "direction_mode", "direction"],
                fallback: 0,
                at: metalTime,
                settings: settings)

            updateFlowTexture(primaryEffect.textureImage(at: 1))
            updateTimeOffsetTexture(primaryEffect.textureImage(at: 2))
            updateMaskTexture(primaryEffect.textureImage(at: 3) ?? primaryEffect.primaryMaskImage)

            return SceneMetalShakeRenderer.Parameters(
                outputSize: SIMD2<Float>(
                    Float(max(1, outputSize.width)), Float(max(1, outputSize.height))),
                time: Float(metalTime),
                speed: Float(speed),
                amp: Float(amp),
                friction: SIMD2<Float>(
                    Float(max(0.01, friction.value(at: 0, fallback: 1))),
                    Float(max(0.01, friction.value(at: 1, fallback: 1)))),
                bounds: SIMD2<Float>(
                    Float(bounds.value(at: 0, fallback: 0)),
                    Float(bounds.value(at: 1, fallback: 1))),
                directionMode: Float(directionMode.rounded()),
                useTimeOffset: timeOffsetTexture == nil ? 0 : 1,
                useMask: maskTexture == nil ? 0 : 1)
        }

        private func makeWaterParameters(
            effects: [SceneEffectInstance],
            time: TimeInterval,
            outputSize: CGSize
        ) -> SceneMetalWaterRenderer.Parameters? {
            let metalTime = time * settings.directMetalAnimationRate
            let waterEffects = effects.filter { effect in
                effect.isVisible(settings: settings)
                    && (effect.kind == .water || effect.kind == .waterFlow
                        || effect.source.lowercased().contains("water"))
            }
            guard let primaryEffect = waterEffects.first else { return nil }

            let speed = primaryEffect.double(
                ["speed", "flowspeed"],
                fallback: 1,
                at: metalTime,
                settings: settings)
            let strength = primaryEffect.double(
                ["strength", "amount", "amp", "flowamp"],
                fallback: 0.18,
                at: metalTime,
                settings: settings)
            let phaseScale = primaryEffect.double(
                ["phasescale", "scale"],
                fallback: 1,
                at: metalTime,
                settings: settings)

            updateFlowTexture(primaryEffect.textureImage(at: 1))
            updateTimeOffsetTexture(primaryEffect.textureImage(at: 2))

            return SceneMetalWaterRenderer.Parameters(
                outputSize: SIMD2<Float>(
                    Float(max(1, outputSize.width)), Float(max(1, outputSize.height))),
                time: Float(metalTime),
                speed: Float(speed),
                strength: Float(clamp(strength, 0.01, 2.0)),
                phaseScale: Float(clamp(phaseScale, 0.05, 8.0)),
                usePhase: timeOffsetTexture == nil ? 0 : 1)
        }

        private func makeVHSParameters(
            effects: [SceneEffectInstance],
            time: TimeInterval,
            outputSize: CGSize
        ) -> SceneMetalVHSRenderer.Parameters? {
            let metalTime = time * settings.directMetalAnimationRate
            let vhsEffects = effects.filter { effect in
                effect.isVisible(settings: settings)
                    && (effect.kind == .vhs || effect.source.lowercased().contains("vhs"))
            }
            guard let primary = vhsEffects.first else { return nil }

            let noiseAlpha = primary.double(
                ["noisealpha", "noise", "grain"], fallback: 0.08, at: metalTime, settings: settings)
            let saturation = primary.double(
                ["saturation"], fallback: 0.85, at: metalTime, settings: settings)
            let contrast = primary.double(
                ["contrast"], fallback: 1.08, at: metalTime, settings: settings)

            return SceneMetalVHSRenderer.Parameters(
                outputSize: SIMD2<Float>(
                    Float(max(1, outputSize.width)), Float(max(1, outputSize.height))),
                time: Float(metalTime),
                noiseAlpha: Float(clamp(noiseAlpha, 0, 0.3)),
                saturation: Float(clamp(saturation, 0, 2.5)),
                contrast: Float(clamp(contrast, 0.2, 3.0)))
        }

        private func makeIrisParameters(
            effects: [SceneEffectInstance],
            time: TimeInterval,
            outputSize: CGSize
        ) -> SceneMetalIrisRenderer.Parameters? {
            let metalTime = time * settings.directMetalAnimationRate
            let irisEffects = effects.filter { effect in
                effect.isVisible(settings: settings)
                    && (effect.kind == .iris || effect.source.lowercased().contains("iris"))
            }
            guard let primary = irisEffects.first else { return nil }

            let speed = primary.double(["speed"], fallback: 1.0, at: metalTime, settings: settings)
            let rough = max(
                0.01, primary.double(["rough"], fallback: 0.2, at: metalTime, settings: settings))
            let noiseAmount = primary.double(
                ["noiseamount"], fallback: 0.5, at: metalTime, settings: settings)
            let phase = primary.double(["phase"], fallback: 0.0, at: metalTime, settings: settings)
            let scalePt = primary.vector(
                ["scale"], fallback: [1, 1], at: metalTime, settings: settings)
            let scaleX = scalePt.value(at: 0, fallback: 1.0)
            let scaleY = scalePt.value(at: 1, fallback: scaleX)

            let t = metalTime * speed + phase
            let lowDt = floor(t)
            let fracT = t - lowDt

            let m2x = sin(1.9 * lowDt)
            let m2y = sin(1.9 * (lowDt + 1))
            let m4_0 = sin(2.5 * lowDt + 1)
            let m4_1 = sin(2.5 * lowDt + 2)
            let m4_2 = sin(2.5 * (lowDt + 1) + 1)
            let m4_3 = sin(2.5 * (lowDt + 1) + 2)

            let moveStartX = m2x + m4_0
            let moveStartY = m2x + m4_1
            let moveEndX = m2y + m4_2
            let moveEndY = m2y + m4_3

            let cosVal = cos(fracT * .pi) * -0.5 + 0.5
            let lo = max(0, 1.0 - rough)
            let blend = max(0, min(1, (cosVal - lo) / max(1e-6, 1.0 - lo)))
            let blend3 = blend * blend * (3 - 2 * blend)

            var daX = moveStartX + (moveEndX - moveStartX) * blend3
            var daY = moveStartY + (moveEndY - moveStartY) * blend3
            daX += sin(t) * noiseAmount
            daY += cos(t) * noiseAmount

            let offsetX = Float(daX * scaleX * 0.001 * outputSize.width)
            let offsetY = Float(daY * scaleY * 0.001 * outputSize.height)

            updateMaskTexture(primary.textureImage(at: 1) ?? primary.primaryMaskImage)

            return SceneMetalIrisRenderer.Parameters(
                outputSize: SIMD2<Float>(
                    Float(max(1, outputSize.width)), Float(max(1, outputSize.height))),
                offsetPixels: SIMD2<Float>(offsetX, offsetY),
                useMask: maskTexture == nil ? 0 : 1)
        }

        private func updateFlowTexture(_ image: NSImage?) {
            guard let image else {
                flowTexture = nil
                flowTextureIdentity = nil
                return
            }
            let identity = ObjectIdentifier(image)
            if flowTexture != nil, flowTextureIdentity == identity {
                return
            }
            flowTextureIdentity = identity
            flowTexture = makeTexture(from: image)
        }

        private func updateTimeOffsetTexture(_ image: NSImage?) {
            guard let image else {
                timeOffsetTexture = nil
                timeOffsetTextureIdentity = nil
                return
            }
            let identity = ObjectIdentifier(image)
            if timeOffsetTexture != nil, timeOffsetTextureIdentity == identity {
                return
            }
            timeOffsetTextureIdentity = identity
            timeOffsetTexture = makeTexture(from: image)
        }

        private func updateMaskTexture(_ image: NSImage?) {
            guard let image else {
                maskTexture = nil
                maskTextureIdentity = nil
                return
            }
            let identity = ObjectIdentifier(image)
            if maskTexture != nil, maskTextureIdentity == identity {
                return
            }
            maskTextureIdentity = identity
            maskTexture = makeTexture(from: image)
        }

        private func fallbackFlowTexture() -> MTLTexture? {
            if let neutralFlowTexture {
                return neutralFlowTexture
            }
            let texture = makeSolidTexture(red: 127, green: 127, blue: 0, alpha: 255)
            neutralFlowTexture = texture
            return texture
        }

        private func fallbackPhaseTexture() -> MTLTexture? {
            if let neutralPhaseTexture {
                return neutralPhaseTexture
            }
            let texture = makeSolidTexture(red: 0, green: 0, blue: 0, alpha: 255)
            neutralPhaseTexture = texture
            return texture
        }

        private func fallbackWhiteTexture() -> MTLTexture? {
            if let whiteTexture {
                return whiteTexture
            }
            let texture = makeSolidTexture(red: 255, green: 255, blue: 255, alpha: 255)
            whiteTexture = texture
            return texture
        }

        private func fallbackTransparentTexture() -> MTLTexture? {
            if let transparentTexture {
                return transparentTexture
            }
            let texture = makeSolidTexture(red: 0, green: 0, blue: 0, alpha: 0)
            transparentTexture = texture
            return texture
        }

        private func fallbackFoliageNoiseTexture() -> MTLTexture? {
            if let fallbackNoiseTexture {
                return fallbackNoiseTexture
            }
            guard let device else { return nil }
            let size = 64
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: size,
                height: size,
                mipmapped: false)
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .managed
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                return nil
            }

            var pixels = [UInt8](repeating: 255, count: size * size * 4)
            for y in 0..<size {
                for x in 0..<size {
                    let fx = Float(x) / Float(size)
                    let fy = Float(y) / Float(size)
                    let r = sin((fx * 17.0 + fy * 7.0) * .pi * 2.0) * 0.5 + 0.5
                    let g = sin((fx * 5.0 - fy * 19.0) * .pi * 2.0 + 1.7) * 0.5 + 0.5
                    let b = sin((fx * 13.0 + fy * 11.0) * .pi * 2.0 + 3.1) * 0.5 + 0.5
                    let index = (y * size + x) * 4
                    pixels[index] = UInt8(clamp(Double(r) * 255, 0, 255))
                    pixels[index + 1] = UInt8(clamp(Double(g) * 255, 0, 255))
                    pixels[index + 2] = UInt8(clamp(Double(b) * 255, 0, 255))
                }
            }
            texture.replace(
                region: MTLRegionMake2D(0, 0, size, size),
                mipmapLevel: 0,
                withBytes: pixels,
                bytesPerRow: size * 4)
            fallbackNoiseTexture = texture
            return texture
        }

        private func texture(from image: NSImage?) -> MTLTexture? {
            guard let image else { return nil }
            let identity = ObjectIdentifier(image)
            if let cached = imageTextureCache[identity] {
                return cached
            }
            guard let texture = makeTexture(from: image) else {
                return nil
            }
            imageTextureCache[identity] = texture
            return texture
        }

        private func texture(
            from content: SceneEffectTextureContent?,
            commandBuffer: MTLCommandBuffer,
            renderer: SceneMetalEffectStackRenderer,
            whiteTexture: MTLTexture,
            transparentTexture: MTLTexture
        ) -> MTLTexture? {
            switch content {
            case .image(let image):
                return texture(from: image)
            case .renderTarget(let target):
                return renderTargetTexture(
                    from: target,
                    commandBuffer: commandBuffer,
                    renderer: renderer,
                    whiteTexture: whiteTexture,
                    transparentTexture: transparentTexture)
            case .video, nil:
                return nil
            }
        }

        private func renderTargetTexture(
            from target: SceneEffectRenderTargetContent,
            commandBuffer: MTLCommandBuffer,
            renderer: SceneMetalEffectStackRenderer,
            whiteTexture: MTLTexture,
            transparentTexture: MTLTexture
        ) -> MTLTexture? {
            let roundedTime = floor(time * 30) / 30
            let size = clampedTextureSize(target.targetSize)
            let width = max(1, Int(size.width.rounded()))
            let height = max(1, Int(size.height.rounded()))
            let runtimeKey = settings.scriptRuntime?.stateFingerprint ?? ""
            let cacheKey = "\(target.id)#\(width)x\(height)#\(runtimeKey)"
            if let cached = renderTargetTextureCache[cacheKey],
                cached.time == roundedTime
            {
                return cached.texture
            }
            guard !activeRenderTargetIDs.contains(cacheKey) else {
                return texture(from: target.sourceImage)
            }

            guard let sourceTexture = texture(from: target.sourceImage),
                let destinationTexture = makeTransientTexture(
                    pixelFormat: .rgba8Unorm,
                    outputSize: target.targetSize)
            else {
                return nil
            }

            activeRenderTargetIDs.insert(cacheKey)
            defer { activeRenderTargetIDs.remove(cacheKey) }

            let rendered: Bool
            if target.effects.isEmpty && target.baseMaskImage == nil {
                var parameters = SceneMetalEffectStackRenderer.Parameters(
                    outputSize: SIMD2<Float>(Float(width), Float(height)),
                    time: Float(time),
                    effectType: SceneMetalEffectStackRenderer.EffectType.genericImage.rawValue)
                parameters.reserved = 1
                rendered = renderer.encode(
                    commandBuffer: commandBuffer,
                    sourceTexture: sourceTexture,
                    auxTexture: transparentTexture,
                    auxTexture2: transparentTexture,
                    maskTexture: whiteTexture,
                    destinationTexture: destinationTexture,
                    parameters: parameters)
            } else {
                rendered = encodeNativeMetalEffectStack(
                    commandBuffer: commandBuffer,
                    sourceTexture: sourceTexture,
                    destinationTexture: destinationTexture,
                    outputSize: CGSize(width: width, height: height),
                    renderer: renderer,
                    effects: target.effects,
                    baseMaskImage: target.baseMaskImage,
                    usePersistentScratch: false)
            }

            guard rendered else { return nil }
            renderTargetTextureCache[cacheKey] = (roundedTime, destinationTexture)
            return destinationTexture
        }

        private func makeSolidTexture(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8)
            -> MTLTexture?
        {
            guard let device else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: 1,
                height: 1,
                mipmapped: false)
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .managed
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                return nil
            }
            var pixel = [red, green, blue, alpha]
            texture.replace(
                region: MTLRegionMake2D(0, 0, 1, 1),
                mipmapLevel: 0,
                withBytes: &pixel,
                bytesPerRow: 4)
            return texture
        }

        private func makeTexture(from image: NSImage) -> MTLTexture? {
            guard let textureLoader,
                var cgImage = image.cgImage(
                    forProposedRect: nil,
                    context: nil,
                    hints: nil)
            else {
                return nil
            }
            let maxDimension = Self.maximumMetalTextureDimension
            if cgImage.width > maxDimension || cgImage.height > maxDimension,
                let resized = resizedCGImage(cgImage, maxDimension: maxDimension)
            {
                cgImage = resized
            }
            if let rawTexture = makeRawRGBA8Texture(from: cgImage) {
                return rawTexture
            }
            let options: [MTKTextureLoader.Option: Any] = [
                .SRGB: false,
                .generateMipmaps: false,
                .textureStorageMode: NSNumber(value: MTLStorageMode.private.rawValue),
            ]
            return try? textureLoader.newTexture(cgImage: cgImage, options: options)
        }

        private func makeRawRGBA8Texture(from cgImage: CGImage) -> MTLTexture? {
            guard let device,
                cgImage.bitsPerComponent == 8,
                cgImage.bitsPerPixel == 32,
                cgImage.bytesPerRow >= cgImage.width * 4,
                let providerData = cgImage.dataProvider?.data,
                let bytes = CFDataGetBytePtr(providerData)
            else {
                return nil
            }
            guard CFDataGetLength(providerData) >= cgImage.bytesPerRow * cgImage.height else {
                return nil
            }

            let alphaInfo = cgImage.alphaInfo
            guard alphaInfo == .last || alphaInfo == .premultipliedLast else {
                return nil
            }
            let byteOrder = CGBitmapInfo(
                rawValue: cgImage.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue)
            guard byteOrder == .byteOrder32Big else {
                return nil
            }

            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm,
                width: cgImage.width,
                height: cgImage.height,
                mipmapped: false)
            descriptor.usage = [.shaderRead]
            descriptor.storageMode = .managed
            guard let texture = device.makeTexture(descriptor: descriptor) else {
                return nil
            }

            texture.replace(
                region: MTLRegionMake2D(0, 0, cgImage.width, cgImage.height),
                mipmapLevel: 0,
                withBytes: bytes,
                bytesPerRow: cgImage.bytesPerRow)
            return texture
        }

        private func resizedCGImage(_ image: CGImage, maxDimension: Int) -> CGImage? {
            let width = CGFloat(image.width)
            let height = CGFloat(image.height)
            let scale = min(
                1,
                CGFloat(maxDimension) / max(1, max(width, height)))
            let targetWidth = max(1, Int(floor(width * scale)))
            let targetHeight = max(1, Int(floor(height * scale)))
            guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: nil,
                    width: targetWidth,
                    height: targetHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else {
                return nil
            }
            context.interpolationQuality = .high
            context.draw(
                image,
                in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            return context.makeImage()
        }
    }
}

/* enum SceneMaskedImageRenderer {
    private static let context = CIContext(options: nil)
    private static let shaderExecutorCacheLock = NSLock()
    private static var shaderExecutorCache: [String: SceneShaderPassExecutor] = [:]
    private static let runtimeLogLock = NSLock()
    private static var runtimeLoggedPassKeys: Set<String> = []

    private enum SceneShaderPassExecutor {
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
        case legacyHeuristic
    }

    static func renderCIImage(
        image: NSImage,
        baseMaskImage: NSImage?,
        effects: [SceneEffectInstance],
        copyBackground: Bool,
        sceneBackgroundColor: Color,
        targetSize: CGSize,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        guard let sourceImage = ciImage(from: image) else {
            return clearImage(extent: CGRect(origin: .zero, size: targetSize))
        }
        let renderSize = CGSize(
            width: max(1, targetSize.width.rounded()),
            height: max(1, targetSize.height.rounded()))
        let extent = CGRect(origin: .zero, size: renderSize)
        let processingScale = recommendedProcessingScale(
            effects: effects,
            renderSize: renderSize)
        let adaptiveScale = settings.adaptiveImageProcessingScale
        let effectiveProcessingScale = min(processingScale, adaptiveScale)
        let processingSize = CGSize(
            width: max(1, (renderSize.width * effectiveProcessingScale).rounded()),
            height: max(1, (renderSize.height * effectiveProcessingScale).rounded()))
        let processingExtent = CGRect(origin: .zero, size: processingSize)
        var current = resized(sourceImage, to: processingExtent)

        for effect in effects where effect.isVisible(settings: settings) {
            if effect.hasAuthoritativeShaderPasses {
                current = timedEffect(effect: effect, settings: settings) {
                    applyAuthoritativeShaderPasses(
                        to: current,
                        effect: effect,
                        time: time,
                        settings: settings)
                }
                continue
            }
            switch effect.kind {
            case .shake:
                current = timedEffect(effect: effect, settings: settings) {
                    applyShake(to: current, effect: effect, time: time, settings: settings)
                }
            case .pulse:
                current = timedEffect(effect: effect, settings: settings) {
                    applyPulse(to: current, effect: effect, time: time, settings: settings)
                }
            case .blend:
                current = timedEffect(effect: effect, settings: settings) {
                    applyBlend(to: current, effect: effect, time: time, settings: settings)
                }
            case .water:
                current = timedEffect(effect: effect, settings: settings) {
                    applyWater(to: current, effect: effect, time: time, settings: settings)
                }
            case .waterFlow:
                current = timedEffect(effect: effect, settings: settings) {
                    applyWaterFlow(
                        to: current, effect: effect, time: time, settings: settings)
                }
            case .foliage:
                current = timedEffect(effect: effect, settings: settings) {
                    applyFoliage(to: current, effect: effect, time: time, settings: settings)
                }
            case .blur:
                current = timedEffect(effect: effect, settings: settings) {
                    applyBlur(to: current, effect: effect, time: time, settings: settings)
                }
            case .tint:
                current = timedEffect(effect: effect, settings: settings) {
                    applyTint(to: current, effect: effect, time: time, settings: settings)
                }
            case .vhs:
                current = timedEffect(effect: effect, settings: settings) {
                    applyVHS(to: current, effect: effect, time: time, settings: settings)
                }
            case .filmGrain:
                current = timedEffect(effect: effect, settings: settings) {
                    applyFilmGrain(to: current, effect: effect, time: time, settings: settings)
                }
            case .shine:
                current = timedEffect(effect: effect, settings: settings) {
                    applyShine(to: current, effect: effect, time: time, settings: settings)
                }
            case .iris:
                current = timedEffect(effect: effect, settings: settings) {
                    applyIris(to: current, effect: effect, time: time, settings: settings)
                }
            case .refraction:
                current = timedEffect(effect: effect, settings: settings) {
                    applyRefraction(
                        to: current, effect: effect, time: time, settings: settings)
                }
            case .xray:
                current = timedEffect(effect: effect, settings: settings) {
                    applyXRay(to: current, effect: effect, time: time, settings: settings)
                }
            case .godRays, .lightShafts:
                current = timedEffect(effect: effect, settings: settings) {
                    applyGodRays(to: current, effect: effect, time: time, settings: settings)
                }
            case .chromatic:
                current = timedEffect(effect: effect, settings: settings) {
                    applyChromaticAberration(
                        to: current, effect: effect, time: time, settings: settings)
                }
            case .contrast:
                current = timedEffect(effect: effect, settings: settings) {
                    applyLocalContrast(to: current, effect: effect, time: time, settings: settings)
                }
            default:
                continue
            }
        }

        if let baseMaskImage,
            let mask = preparedMask(baseMaskImage, extent: processingExtent),
            let masked = blendWithMask(
                input: current, background: clearImage(extent: processingExtent), mask: mask)
        {
            current = masked
        }

        if effectiveProcessingScale < 0.999 {
            current = resized(current, to: extent)
        }

        return current.cropped(to: extent)
    }

    private static func timedEffect(
        effect: SceneEffectInstance,
        settings: SceneRenderDebugSettings,
        operation: () -> CIImage
    ) -> CIImage {
        guard let profiler = settings.effectTimingProfiler else {
            return operation()
        }
        let start = DispatchTime.now().uptimeNanoseconds
        let result = operation()
        let elapsed = DispatchTime.now().uptimeNanoseconds &- start
        profiler.record(kind: effect.kind, elapsedNanoseconds: elapsed)
        return result
    }

    private static func recommendedProcessingScale(
        effects: [SceneEffectInstance],
        renderSize: CGSize
    ) -> CGFloat {
        let maxDimension = max(renderSize.width, renderSize.height)
        let hasHeavyEffect = effects.contains { effect in
            if effect.kind == .godRays || effect.kind == .lightShafts {
                return true
            }
            return effect.shaderPasses.count >= 3
        }

        if hasHeavyEffect && maxDimension >= 3000 {
            return 0.4
        }
        if hasHeavyEffect && maxDimension >= 2200 {
            return 0.5
        }
        if maxDimension >= 4096 {
            return 0.67
        }
        return 1.0
    }

    private static func applyAuthoritativeShaderPasses(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let executablePasses = effect.shaderPasses
            .sorted { $0.index < $1.index }
            .filter(\.isExecutableCandidate)

        guard !executablePasses.isEmpty else {
            logShaderRuntimeDiagnostics(for: effect)
            return image
        }

        let effectInputImage = image
        var current = image
        for runtimePass in executablePasses {
            current = applyShaderRuntimePass(
                to: current,
                originalImage: effectInputImage,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        return current
    }

    private static func applyShaderRuntimePass(
        to image: CIImage,
        originalImage: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let shaderName = runtimePass.shaderName.lowercased()
        let effectSource = effect.source.lowercased()

        if shaderName.contains("pulse") || effectSource.contains("/pulse_") {
            return applyPulseRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }

        // Linux wallpaperengine uses explicit pass semantics for known effect shaders.
        // Prefer shader-name authority over generic translation classification.
        if shaderName.contains("shake") || effectSource.contains("effects/shake") {
            return applyShakeRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("waterwaves") || shaderName.contains("waterripple")
            || (shaderName.contains("water") && !shaderName.contains("waterflow"))
            || effectSource.contains("effects/water")
        {
            return applyWaterRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }

        let executor = resolveShaderExecutor(for: runtimePass)
        switch executor {
        case .genericImage:
            return applyGenericImageRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .blend:
            return applyBlendRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .waterFlow:
            return applyWaterFlowRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .water:
            return applyWaterRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .blur:
            return applyBlurRuntimePass(
                to: image,
                originalImage: originalImage,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .shake:
            return applyShakeRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .vhs:
            return applyVHSRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .foliage:
            return applyFoliageRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        case .iris:
            return applyIris(to: image, effect: effect, time: time, settings: settings)
        case .refraction:
            return applyRefraction(to: image, effect: effect, time: time, settings: settings)
        case .xray:
            return applyXRay(to: image, effect: effect, time: time, settings: settings)
        case .godRays:
            return applyGodRays(to: image, effect: effect, time: time, settings: settings)
        case .caustics:
            return applyCausticsRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .shimmer:
            return applyShimmerRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .audioBar:
            return applyAudioBarRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .depthParallax:
            return applyDepthParallaxRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .localContrast:
            return applyLocalContrastRuntimePass(
                to: image, originalImage: originalImage, effect: effect, runtimePass: runtimePass,
                time: time, settings: settings)
        case .tint:
            return applyTintRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .fluidSimulation:
            return applyFluidSimulationRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .shine:
            return applyShineRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .chromaticAberration:
            return applyChromaticAberrationRuntimePass(
                to: image, effect: effect, runtimePass: runtimePass, time: time, settings: settings)
        case .scroll:
            return applyWaterFlow(to: image, effect: effect, time: time, settings: settings)
        case .legacyHeuristic:
            return applyLegacyHeuristicShaderPass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
    }

    private static func resolveShaderExecutor(for runtimePass: SceneShaderRuntimePass)
        -> SceneShaderPassExecutor
    {
        let cacheKey = runtimePass.cacheKey

        shaderExecutorCacheLock.lock()
        if let cached = shaderExecutorCache[cacheKey] {
            shaderExecutorCacheLock.unlock()
            return cached
        }
        shaderExecutorCacheLock.unlock()

        let resolved: SceneShaderPassExecutor
        if runtimePass.mslTranslation.isTranslatable {
            switch runtimePass.mslTranslation.kind {
            case .genericImage:
                resolved = .genericImage
            case .blend:
                resolved = .blend
            case .waterFlow:
                resolved = .waterFlow
            case .water:
                resolved = .water
            case .blur:
                resolved = .blur
            case .shake:
                resolved = .shake
            case .vhs:
                resolved = .vhs
            case .foliage:
                resolved = .foliage
            case .iris:
                resolved = .iris
            case .refraction:
                resolved = .refraction
            case .xray:
                resolved = .xray
            case .godRays:
                resolved = .godRays
            case .caustics:
                resolved = .caustics
            case .shimmer:
                resolved = .shimmer
            case .audioBar:
                resolved = .audioBar
            case .depthParallax:
                resolved = .depthParallax
            case .localContrast:
                resolved = .localContrast
            case .tint:
                resolved = .tint
            case .fluidSimulation:
                resolved = .fluidSimulation
            case .shine:
                resolved = .shine
            case .chromaticAberration:
                resolved = .chromaticAberration
            case .scroll:
                resolved = .legacyHeuristic
            case .unsupported, .missingStage:
                resolved = .legacyHeuristic
            }
        } else {
            resolved = .legacyHeuristic
        }

        shaderExecutorCacheLock.lock()
        shaderExecutorCache[cacheKey] = resolved
        shaderExecutorCacheLock.unlock()
        return resolved
    }

    private static func applyLegacyHeuristicShaderPass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let shaderName = runtimePass.shaderName.lowercased()
        if shaderName.contains("shadow") || shaderName.contains("opacity") {
            return applyBlend(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("spin") {
            return applyShakeRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("tone_mapping") || shaderName.contains("grading")
            || shaderName.contains("color_grading") || shaderName.contains("hue_shift")
            || shaderName.contains("psyhue")
        {
            return applyToneMappingRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("colorkey") || shaderName.contains("crt_scan")
            || shaderName.contains("lens_dist") || shaderName.contains("chromatic")
        {
            return applyChromaticAberrationRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("sharpness") || shaderName.contains("localcontrast") {
            return applyLocalContrastRuntimePass(
                to: image,
                originalImage: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("audio_bar") || shaderName.contains("audiobar") {
            return applyAudioBarRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("topographic") || shaderName.contains("depthparallax") {
            return applyDepthParallaxRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("blend") {
            return applyBlend(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("scroll") {
            return applyWaterFlow(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("waterflow") || shaderName.contains("flow") {
            return applyWaterFlow(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("water") {
            return applyWater(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("foliage") || shaderName.contains("leaf") {
            return applyFoliageRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if shaderName.contains("iris") {
            return applyIris(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("refract") {
            return applyRefraction(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("xray") {
            return applyXRay(to: image, effect: effect, time: time, settings: settings)
        }
        if shaderName.contains("god") || shaderName.contains("shaft") {
            return applyGodRays(to: image, effect: effect, time: time, settings: settings)
        }
        logShaderRuntimeDiagnostics(for: effect, pass: runtimePass)
        return image
    }

    private static func applyBlendRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let framebufferSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture0", "framebuffer"], fallback: 0)
        let blendSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture1", "blend"], fallback: 1)
        let baseImage =
            runtimeTextureImage(
                at: framebufferSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image) ?? image
        guard
            let blendCIImage = runtimeTextureImage(
                at: blendSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
        else {
            return image
        }

        let alphaMultiply = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["alphamultiply", "alpha", "opacity"],
                uniformKeys: ["g_alphamultiply"],
                fallback: 1,
                time: time,
                settings: settings),
            0,
            1)
        let multiply = max(
            0,
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["multiply"],
                uniformKeys: ["g_multiply"],
                fallback: 1,
                time: time,
                settings: settings))
        let opacityMaskSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture2", "opacitymask", "mask"], fallback: 2)
        let useOpacityMask = runtimeComboEnabled(
            runtimePass: runtimePass, name: "opacitymask", fallback: false)
        let opacityMaskImage =
            (useOpacityMask
                ? runtimeTextureImage(
                    at: opacityMaskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image) : nil)
            ?? CIImage(color: .white).cropped(to: extent)
        let writeAlpha = runtimeComboEnabled(
            runtimePass: runtimePass, name: "writealpha", fallback: false)
        let blendMode = Float(
            runtimeBlendMode(
                effect: effect, runtimePass: runtimePass, time: time, settings: settings))

        logRuntimePassOnce(
            runtimePass,
            message:
                "blend slots fb=\(framebufferSlot) blend=\(blendSlot) opacity=\(opacityMaskSlot) opacityMask=\(useOpacityMask) writeAlpha=\(writeAlpha) blendMode=\(Int(blendMode))"
        )

        guard
            let blended = blendApplyKernel.apply(
                extent: extent,
                arguments: [
                    baseImage,
                    blendCIImage,
                    opacityMaskImage,
                    blendMode,
                    Float(multiply),
                    Float(alphaMultiply),
                    writeAlpha ? Float(1) : Float(0),
                ])?.cropped(to: extent)
        else {
            return image
        }
        return blended
    }

    private static func applyWaterFlowRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let speed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed"],
            uniformKeys: ["g_flowspeed", "g_speed"],
            fallback: 1.0,
            time: time,
            settings: settings)
        let strength = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["strength"],
                uniformKeys: ["g_flowamp", "g_strength"],
                fallback: 1.0,
                time: time,
                settings: settings), 0.01, 2)
        let phaseScale = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["phasescale"],
                uniformKeys: ["g_flowphasescale"],
                fallback: 2.0,
                time: time,
                settings: settings), 0.01, 10)

        let flowSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture1", "flow", "flowmap"], fallback: 1)
        let phaseSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture2", "phase", "offset"], fallback: 2)
        let speedText = String(format: "%.3f", speed)
        let strengthText = String(format: "%.3f", strength)
        let phaseScaleText = String(format: "%.3f", phaseScale)

        logRuntimePassOnce(
            runtimePass,
            message:
                "waterflow slots flow=\(flowSlot) phase=\(phaseSlot) speed=\(speedText) strength=\(strengthText) phaseScale=\(phaseScaleText)"
        )

        let flowMapCIImage =
            runtimeTextureImage(
                at: flowSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            ?? CIImage(color: CIColor(red: 0.498, green: 0.498, blue: 0, alpha: 1)).cropped(
                to: extent)

        let phaseMapCIImage =
            runtimeTextureImage(
                at: phaseSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(
                to: extent)

        let maxDisplace = Float(max(extent.width, extent.height) * strength * 0.1)
        guard
            let warped = waterFlowKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -CGFloat(maxDisplace) * 2, dy: -CGFloat(maxDisplace) * 2)
                },
                arguments: [
                    image,
                    flowMapCIImage,
                    phaseMapCIImage,
                    Float(time),
                    Float(speed),
                    Float(strength),
                    Float(phaseScale),
                    Float(extent.width),
                    Float(extent.height),
                ])?.cropped(to: extent)
        else {
            return image
        }

        return warped
    }

    private static func applyWaterRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        if isWaterWavesPass(runtimePass, effect: effect) {
            return applyWaterWavesRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        if isWaterRipplePass(runtimePass, effect: effect) {
            return applyWaterRippleRuntimePass(
                to: image,
                effect: effect,
                runtimePass: runtimePass,
                time: time,
                settings: settings)
        }
        return applyWater(to: image, effect: effect, time: time, settings: settings)
    }

    private static func applyFoliageRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent

        // MODE=1 is vertex sway in WE. In image-space rendering we cannot move mesh vertices,
        // so approximate it with UV sway instead of freezing the pass.
        let mode = runtimeComboInt(runtimePass: runtimePass, name: "mode", fallback: 0)
        if mode == 1 {
            logRuntimePassOnce(
                runtimePass, message: "foliage mode=vertex, approximating with UV sway")
        }

        let strength = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["strength", "amount"],
                uniformKeys: ["g_strength"],
                fallback: 0.4,
                time: time,
                settings: settings), 0.01, 1)
        let noiseScale = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["scale", "noisescale"],
                uniformKeys: ["g_noisescale", "g_scale"],
                fallback: 0.05,
                time: time,
                settings: settings), 0, 1)
        let ratio = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["ratio"],
                uniformKeys: ["g_ratio"],
                fallback: 0.3,
                time: time,
                settings: settings), 0.01, 10)
        let speed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speeduv", "speed"],
            uniformKeys: ["g_speed"],
            fallback: 5,
            time: time,
            settings: settings)
        let effectiveSpeed = speed * 3
        let phase = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["phase"],
            uniformKeys: ["g_phase"],
            fallback: 0.5,
            time: time,
            settings: settings)
        let power = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["power"],
                uniformKeys: ["g_power"],
                fallback: 1,
                time: time,
                settings: settings), 0.01, 2)
        let direction = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["scrolldirection", "direction"],
            uniformKeys: ["g_direction"],
            fallback: 0,
            time: time,
            settings: settings)

        let maskSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture1", "mask", "opacity"],
            fallback: 1)
        let noiseSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture2", "noise"],
            fallback: 2)
        let maskReference = runtimePass.rawTextureReferences[maskSlot]?.lowercased() ?? ""
        let useMaskCombo = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil || effect.primaryMaskImage != nil)
        let useMask = useMaskCombo && !maskReference.contains("util/white")

        let maskImage =
            (useMask
                ? runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
                : nil)
            ?? CIImage(color: .white).cropped(to: extent)

        let baseScale = max(0.005, abs(noiseScale))
        let noiseAspect = max(0.01, ratio)
        let noiseTranslation = CGPoint(x: time * effectiveSpeed * 16, y: time * effectiveSpeed * 9)
        let noiseImage: CIImage
        if let authoredNoise = runtimeTextureImage(
            at: noiseSlot,
            effect: effect,
            runtimePass: runtimePass,
            extent: extent,
            sourceImage: image)
        {
            noiseImage =
                tiledTexture(
                    authoredNoise,
                    extent: extent,
                    scale: CGSize(width: baseScale, height: baseScale * noiseAspect),
                    translation: noiseTranslation
                ) ?? authoredNoise
        } else {
            // Fallback to smoothed noise so foliage sway remains broad and organic,
            // instead of high-frequency pixel shimmer.
            let procedural = smoothedProceduralNoise(extent: extent)
            noiseImage =
                tiledTexture(
                    procedural,
                    extent: extent,
                    scale: CGSize(width: baseScale, height: baseScale * noiseAspect),
                    translation: noiseTranslation
                ) ?? procedural
        }

        // Mirror WE UV-mode scaling:
        // amp = strength^2 * 0.005, then multiplied by summed 4-wave terms and
        // rotated direction weights derived from aspect+ratio.
        let aspect = max(0.0001, (extent.width / max(extent.height, 1)) * ratio)
        let baseDirectionX = 1 / aspect
        let baseDirectionY = aspect
        let cosDirection = cos(direction)
        let sinDirection = sin(direction)
        let directionWeightX = baseDirectionX * cosDirection - baseDirectionY * sinDirection
        let directionWeightY = baseDirectionX * sinDirection + baseDirectionY * cosDirection
        let amplitudeScale = strength * strength * 0.005 * 4
        let amountX = Float(extent.width * amplitudeScale * directionWeightX)
        let amountY = Float(extent.height * amplitudeScale * directionWeightY)

        guard
            let warped = foliageWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -abs(CGFloat(amountX)) * 2, dy: -abs(CGFloat(amountY)) * 2)
                },
                arguments: [
                    image,
                    noiseImage,
                    Float(time),
                    amountX,
                    amountY,
                    Float(effectiveSpeed),
                    Float(phase),
                    Float(power),
                ])?.cropped(to: extent)
        else {
            return image
        }

        if useMask {
            return blendWithMask(input: warped, background: image, mask: maskImage) ?? warped
        }
        return warped
    }

    private static func applyWaterWavesRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let primaryDirectionAngle = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["direction"],
            uniformKeys: ["g_direction"],
            fallback: effect.double(["direction"], fallback: 0, at: time, settings: settings),
            time: time,
            settings: settings)
        let primaryDirection = shaderDirectionVector(angle: primaryDirectionAngle)
        let primaryScale = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["scale"],
                    uniformKeys: ["g_scale"],
                    fallback: effect.double(["scale"], fallback: 200, at: time, settings: settings),
                    time: time,
                    settings: settings) / 10,
                0.1),
            1000)
        let primarySpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed"],
            uniformKeys: ["g_speed"],
            fallback: effect.double(["speed"], fallback: 5, at: time, settings: settings),
            time: time,
            settings: settings)
        let primaryExponent = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["exponent"],
            uniformKeys: ["g_exponent"],
            fallback: effect.double(["exponent"], fallback: 1, at: time, settings: settings),
            time: time,
            settings: settings)
        let primaryStrengthRaw = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["strength"],
            uniformKeys: ["g_strength"],
            fallback: effect.double(["strength"], fallback: 0.1, at: time, settings: settings),
            time: time,
            settings: settings)
        let primaryStrength = min(max(primaryStrengthRaw, 0), 1)

        let hasDualWaves = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "dualwaves",
            fallback: effect.hasValue(["direction2", "speed2", "scale2", "exponent2", "offset2"]))
        let secondaryDirectionAngle = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["direction2"],
            uniformKeys: ["g_direction2"],
            fallback: effect.double(["direction2"], fallback: 0, at: time, settings: settings),
            time: time,
            settings: settings)
        let secondaryDirection = shaderDirectionVector(angle: secondaryDirectionAngle)
        let secondaryScale = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["scale2"],
                    uniformKeys: ["g_scale2"],
                    fallback: effect.double(["scale2"], fallback: 66, at: time, settings: settings),
                    time: time,
                    settings: settings) / 10,
                0.1),
            1000)
        let secondarySpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed2"],
            uniformKeys: ["g_speed2"],
            fallback: effect.double(["speed2"], fallback: 3, at: time, settings: settings),
            time: time,
            settings: settings)
        let secondaryExponent = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["exponent2"],
            uniformKeys: ["g_exponent2"],
            fallback: effect.double(
                ["exponent2"], fallback: primaryExponent, at: time, settings: settings),
            time: time,
            settings: settings)
        let secondaryOffset = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["offset2"],
            uniformKeys: ["g_offset2"],
            fallback: effect.double(["offset2"], fallback: 0, at: time, settings: settings),
            time: time,
            settings: settings)

        let maskSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture1", "mask", "opacity"],
            fallback: 1)
        let useMask = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil || effect.primaryMaskImage != nil)
        let maskImage =
            (useMask
                ? runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
                : nil)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? CIImage(color: .white).cropped(to: extent)
        let maskMetadata = effect.textureResolution(at: maskSlot)

        let timeOffsetSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture2", "timeoffset", "phase"],
            fallback: 2)
        let useTimeOffset = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "timeoffset",
            fallback: effect.textureImage(at: timeOffsetSlot) != nil)
        let timeOffsetImage =
            (useTimeOffset
                ? runtimeTextureImage(
                    at: timeOffsetSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
                : nil)
            ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        let timeOffsetMetadata = effect.textureResolution(at: timeOffsetSlot)

        let displacement = CGFloat(max(extent.width, extent.height) * pow(primaryStrength, 2) * 2)
        guard
            let distortedImage = waterWavesKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -displacement, dy: -displacement)
                },
                arguments: [
                    image,
                    maskImage,
                    timeOffsetImage,
                    Float(time),
                    Float(extent.width),
                    Float(extent.height),
                    Float(maskImage.extent.width),
                    Float(maskImage.extent.height),
                    Float(maskMetadata?.uvScale.width ?? 1),
                    Float(maskMetadata?.uvScale.height ?? 1),
                    Float(timeOffsetImage.extent.width),
                    Float(timeOffsetImage.extent.height),
                    Float(timeOffsetMetadata?.uvScale.width ?? 1),
                    Float(timeOffsetMetadata?.uvScale.height ?? 1),
                    Float(primaryDirection.x),
                    Float(primaryDirection.y),
                    Float(primaryScale),
                    Float(primarySpeed),
                    Float(primaryExponent),
                    Float(primaryStrength),
                    Float(secondaryDirection.x),
                    Float(secondaryDirection.y),
                    Float(secondaryScale),
                    Float(secondarySpeed),
                    Float(secondaryExponent),
                    Float(secondaryOffset),
                    hasDualWaves ? Float(1) : Float(0),
                    useTimeOffset ? Float(1) : Float(0),
                ])
        else {
            return image
        }

        return distortedImage.cropped(to: extent)
    }

    private static func applyBlurRuntimePass(
        to image: CIImage,
        originalImage: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let lowerName = runtimePass.shaderName.lowercased()
        let extent = image.extent

        if lowerName.contains("sharpen") {
            let radius = max(
                0.25,
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["radius"],
                    uniformKeys: ["u_radius", "g_radius"],
                    fallback: 1,
                    time: time,
                    settings: settings))
            let strength = clamp(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["strength"],
                    uniformKeys: ["u_strength", "g_strength"],
                    fallback: 1,
                    time: time,
                    settings: settings), 0, 5)
            let maskSlot = samplerSlot(
                in: runtimePass, preferredNames: ["g_texture1", "opacitymask", "mask"], fallback: 1)
            let useMask =
                runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image) != nil
            let invertMask = runtimeComboEnabled(
                runtimePass: runtimePass, name: "invert", fallback: false)
            guard
                let sharpened = filterOutput(
                    named: "CIUnsharpMask",
                    parameters: [
                        kCIInputImageKey: image,
                        kCIInputRadiusKey: max(0.5, radius * 2),
                        kCIInputIntensityKey: strength,
                    ])?.cropped(to: extent)
            else {
                return image
            }

            guard useMask,
                var maskImage = runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
            else {
                return sharpened
            }

            if invertMask {
                maskImage =
                    filterOutput(named: "CIColorInvert", parameters: [kCIInputImageKey: maskImage])?
                    .cropped(to: extent) ?? maskImage
            }
            return blendWithMask(input: sharpened, background: image, mask: maskImage)?.cropped(
                to: extent) ?? sharpened
        }

        if lowerName.contains("downsample") {
            let downsample = runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["downsample", "scale", "factor"],
                uniformKeys: ["g_downsample", "g_scale"],
                fallback: 4,
                time: time,
                settings: settings)
            let factor = max(1, downsample)
            let downScale = 1.0 / factor
            guard
                let reduced = filterOutput(
                    named: "CILanczosScaleTransform",
                    parameters: [
                        kCIInputImageKey: image,
                        kCIInputScaleKey: downScale,
                        kCIInputAspectRatioKey: 1.0,
                    ])
            else {
                return image
            }
            return resized(reduced, to: extent)
        }

        if lowerName.contains("gaussian") {
            let radius = max(
                0.5,
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["radius", "sigma", "blur", "strength"],
                    uniformKeys: ["g_blur", "g_sigma", "g_radius"],
                    fallback: 6,
                    time: time,
                    settings: settings))
            return filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputRadiusKey: radius,
                ])?.cropped(to: extent) ?? image
        }

        if lowerName.contains("combine") {
            let maskSlot = samplerSlot(
                in: runtimePass, preferredNames: ["g_texture1", "opacitymask", "mask"], fallback: 1)
            let originalSlot = samplerSlot(
                in: runtimePass, preferredNames: ["g_texture2", "albedo", "base", "original"],
                fallback: 2)
            let blendStrength = clamp(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["strength", "multiply", "alpha"],
                    uniformKeys: ["g_strength", "g_multiply", "g_alpha"],
                    fallback: 1,
                    time: time,
                    settings: settings),
                0,
                1)
            var blurSource = image
            if blendStrength < 0.999 {
                blurSource = multiplyAlpha(blurSource, alpha: blendStrength)
            }

            let originalBase =
                runtimeTextureImage(
                    at: originalSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: originalImage)
                ?? originalImage

            if let maskImage = runtimeTextureImage(
                at: maskSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image),
                let composited = blendWithMask(
                    input: blurSource, background: originalBase, mask: maskImage)
            {
                return composited.cropped(to: extent)
            }

            return blurSource.cropped(to: extent)
        }

        return image
    }

    private static func applyShakeRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        // Follow the canonical shake shader contract:
        // g_Texture0=source, g_Texture1=flow map, g_Texture2=time offset, g_Texture3=opacity mask.
        let flowSlot = 1
        let timeOffsetSlot = 2
        let maskSlot = 3

        // g_Texture1 is the authored shake direction map (flowmask), even when file names contain "mask".

        let flowMap =
            runtimeTextureImage(
                at: flowSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            ?? CIImage(color: CIColor(red: 0.498, green: 0.498, blue: 0.0, alpha: 1.0)).cropped(
                to: extent)

        let timeOffsetImage =
            runtimeTextureImage(
                at: timeOffsetSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)

        // Follow per-pass texture bindings from scene/material exactly.
        // In many projects, slot 2/3 defaults are util/white and should not be treated
        // as authored masks unless explicitly overridden by the pass.
        let timeOffsetReference =
            runtimePass.rawTextureReferences[timeOffsetSlot]?.lowercased() ?? ""
        let maskReference = runtimePass.rawTextureReferences[maskSlot]?.lowercased() ?? ""
        let useTimeOffset =
            !timeOffsetReference.isEmpty
            && !timeOffsetReference.contains("util/white")
        let useMask =
            !maskReference.isEmpty
            && !maskReference.contains("util/white")

        let explicitMaskImage = runtimeTextureImage(
            at: maskSlot,
            effect: effect,
            runtimePass: runtimePass,
            extent: extent,
            sourceImage: image)
        let maskImage =
            (useMask ? explicitMaskImage : nil)
            ?? clearImage(extent: extent)

        let ampRaw = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["amp", "amplitude", "strength"],
            uniformKeys: ["g_amp", "g_strength"],
            fallback: 0.1,
            time: time,
            settings: settings)
        // Keep shake subtle on thin silhouettes (hair/clothes): the shader applies amp^2,
        // so large authored values can quickly become destructive in our CI path.
        let amp = ampRaw  //min(max(ampRaw, 0), 0.5) * 0.35
        let speed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed", "frequency"],
            uniformKeys: ["g_speed", "g_frequency"],
            fallback: 1,
            time: time,
            settings: settings)
        let friction = runtimeVector(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["friction"],
            uniformKeys: ["g_friction"],
            fallback: [1, 1],
            time: time,
            settings: settings)
        let bounds = runtimeVector(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["bounds"],
            uniformKeys: ["g_bounds"],
            fallback: [0, 1],
            time: time,
            settings: settings)
        let directionMode = runtimeComboInt(
            runtimePass: runtimePass, name: "direction", fallback: 0)

        let boundsMin = Float(bounds.value(at: 0, fallback: 0))
        let boundsMax = Float(bounds.value(at: 1, fallback: 1))
        let frictionX = Float(max(0.01, friction.value(at: 0, fallback: 1)))
        let frictionY = Float(max(0.01, friction.value(at: 1, fallback: 1)))

        let shakeArguments: [Any] = [
            image,
            flowMap,
            timeOffsetImage,
            maskImage,
            Float(time),
            Float(speed),
            Float(amp),
            frictionX,
            frictionY,
            boundsMin,
            boundsMax,
            Float(directionMode),
            useTimeOffset ? Float(1) : Float(0),
            useMask ? Float(1) : Float(0),
            Float(extent.width),
            Float(extent.height),
        ]

        logRuntimePassOnce(
            runtimePass,
            message: String(
                format:
                    "shake params ampRaw=%.4f amp=%.4f speed=%.3f bounds=[%.3f, %.3f] friction=[%.3f, %.3f] mask=%@",
                ampRaw,
                amp,
                speed,
                Double(boundsMin),
                Double(boundsMax),
                Double(frictionX),
                Double(frictionY),
                useMask ? "on" : "off"))

        guard
            let shaken = shakeRuntimeKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    let expansion = CGFloat(
                        max(
                            1, extent.width * CGFloat(amp * amp), extent.height * CGFloat(amp * amp)
                        ) * 2)
                    return rect.insetBy(dx: -expansion, dy: -expansion)
                },
                arguments: shakeArguments)
        else {
            return image
        }

        return shaken.cropped(to: extent)
    }

    private static func applyPulseRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent

        let speed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed"],
            uniformKeys: ["g_pulsespeed", "g_speed"],
            fallback: 3,
            time: time,
            settings: settings)
        let phase = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["phase"],
            uniformKeys: ["g_pulsephase"],
            fallback: 0,
            time: time,
            settings: settings)
        let amount = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["amount"],
            uniformKeys: ["g_pulseamount"],
            fallback: 1,
            time: time,
            settings: settings)
        let power = max(
            0.01,
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["power"],
                uniformKeys: ["g_power"],
                fallback: 1,
                time: time,
                settings: settings))
        let noiseAmount = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["noiseamount"],
            uniformKeys: ["g_noiseamount"],
            fallback: 0,
            time: time,
            settings: settings)
        let noiseSpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["noisespeed"],
            uniformKeys: ["g_noisespeed"],
            fallback: 0.5,
            time: time,
            settings: settings)

        let boundsVector = effect.vector(
            ["bounds"], fallback: [0, 1], at: time, settings: settings)
        let boundsMin = boundsVector.value(at: 0, fallback: 0)
        let boundsMax = boundsVector.value(at: 1, fallback: 1)
        let pulseInput = sin(time * speed + phase) * 0.5 + 0.5
        let thresholded = smoothstep(boundsMin, boundsMax, pulseInput)
        let noise = noiseAmount > 0 ? ((sin(time * noiseSpeed * 6) * 0.5 + 0.5) * noiseAmount) : 0
        let pulse = clamp(pow(max(0, thresholded * amount + noise), power), 0, 1)

        let pulseColorEnabled = runtimeComboEnabled(
            runtimePass: runtimePass, name: "pulsecolor", fallback: true)
        let pulseAlphaEnabled = runtimeComboEnabled(
            runtimePass: runtimePass, name: "pulsealpha", fallback: false)
        let maskSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture2", "opacitymask", "mask"], fallback: 2)
        let useMask = runtimeComboEnabled(
            runtimePass: runtimePass, name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil)
        let maskImage =
            useMask
            ? (runtimeTextureImage(
                at: maskSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image) ?? CIImage(color: .white).cropped(to: extent))
            : CIImage(color: .white).cropped(to: extent)

        var current = image
        let pulseBlendMode = Float(
            runtimeBlendMode(
                effect: effect, runtimePass: runtimePass, time: time, settings: settings))
        if pulseColorEnabled {
            let tintLow = effect.vector(
                ["tintlow"], fallback: [1, 1, 1], at: time, settings: settings)
            let tintHigh = effect.vector(
                ["tinthigh"], fallback: [1, 1, 1], at: time, settings: settings)
            let tint = SIMD3<Double>(
                mix(tintLow.value(at: 0, fallback: 1), tintHigh.value(at: 0, fallback: 1), pulse),
                mix(tintLow.value(at: 1, fallback: 1), tintHigh.value(at: 1, fallback: 1), pulse),
                mix(tintLow.value(at: 2, fallback: 1), tintHigh.value(at: 2, fallback: 1), pulse))
            let tintImage = CIImage(
                color: CIColor(
                    red: CGFloat(clamp(tint.x, 0, 1)),
                    green: CGFloat(clamp(tint.y, 0, 1)),
                    blue: CGFloat(clamp(tint.z, 0, 1)),
                    alpha: CGFloat(pulse))
            )
            .cropped(to: extent)
            if let blended = blendApplyKernel.apply(
                extent: extent,
                arguments: [
                    current,
                    tintImage,
                    maskImage,
                    pulseBlendMode,
                    Float(1),
                    Float(1),
                    Float(0),
                ])?.cropped(to: extent)
            {
                current = blended
            }
        }

        if pulseAlphaEnabled {
            let alphaPulsed = multiplyAlpha(current, alpha: pulse).cropped(to: extent)
            if useMask,
                let masked = blendWithMask(input: alphaPulsed, background: current, mask: maskImage)
            {
                current = masked.cropped(to: extent)
            } else {
                current = alphaPulsed
            }
        }

        logRuntimePassOnce(
            runtimePass,
            message: String(
                format:
                    "pulse params speed=%.3f phase=%.3f amount=%.3f power=%.3f bounds=[%.3f, %.3f] pulse=%.3f blendMode=%d pulseColor=%@ pulseAlpha=%@ mask=%@",
                speed,
                phase,
                amount,
                power,
                boundsMin,
                boundsMax,
                pulse,
                Int(pulseBlendMode),
                pulseColorEnabled ? "on" : "off",
                pulseAlphaEnabled ? "on" : "off",
                useMask ? "on" : "off"))

        return current
    }

    private static func applyVHSRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let noiseAlpha = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["noisealpha", "noise", "grain"],
            uniformKeys: ["g_noisealpha", "g_noise"],
            fallback: 0.08,
            time: time,
            settings: settings)
        let saturation = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["saturation"],
            uniformKeys: ["g_saturation"],
            fallback: 0.85,
            time: time,
            settings: settings)
        let contrast = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["contrast"],
            uniformKeys: ["g_contrast"],
            fallback: 1.08,
            time: time,
            settings: settings)

        let graded =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputSaturationKey: saturation,
                    kCIInputContrastKey: contrast,
                    kCIInputBrightnessKey: -0.01,
                ])?.cropped(to: extent) ?? image

        guard noiseAlpha > 0.001 else { return graded }
        let noise = proceduralNoise(
            extent: extent, translation: CGPoint(x: time * 34, y: time * 21))
        let noiseOverlay = multiplyAlpha(noise, alpha: min(0.25, noiseAlpha))
        return filterOutput(
            named: "CISoftLightBlendMode",
            parameters: [
                kCIInputImageKey: noiseOverlay,
                kCIInputBackgroundImageKey: graded,
            ])?.cropped(to: extent) ?? graded
    }

    // MARK: - Caustics

    private static func applyCausticsRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let scale = min(
            max(
                runtimeDouble(
                    effect: effect, runtimePass: runtimePass,
                    materialKeys: ["scale"], uniformKeys: ["u_scale"],
                    fallback: 1.0, time: time, settings: settings),
                0.1),
            5)
        let speedScale = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["speed"],
            uniformKeys: ["u_speed"],
            fallback: 1,
            time: time,
            settings: settings)
        let timeOffset = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["timeoffset"],
            uniformKeys: ["u_timeoffset"],
            fallback: 0,
            time: time,
            settings: settings)
        let glow = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["glow"], uniformKeys: ["u_glow"],
                fallback: 0.4, time: time, settings: settings), 0, 2)
        let color1 = runtimeVector(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["color1"], uniformKeys: ["u_color1"],
            fallback: [1.0, 0.85, 0.4], time: time, settings: settings)
        let color2 = runtimeVector(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["color2"], uniformKeys: ["u_color2"],
            fallback: [0.3, 0.6, 1.0], time: time, settings: settings)
        let maskSlot = samplerSlot(
            in: runtimePass,
            preferredNames: ["g_texture1", "mask", "opacity"],
            fallback: 1)
        let useMask = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil || effect.primaryMaskImage != nil)
        let maskImage =
            (useMask
                ? runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image)
                : nil)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)

        guard glow > 0.005 else { return image }

        let speed = (time * speedScale + timeOffset) * scale
        let noise1 = proceduralNoise(
            extent: extent, translation: CGPoint(x: speed * 17, y: speed * 13))
        let noise2 = proceduralNoise(
            extent: extent, translation: CGPoint(x: -speed * 11, y: speed * 19))

        let pattern1 =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: noise1,
                    kCIInputSaturationKey: 0,
                    kCIInputContrastKey: 4.0,
                    kCIInputBrightnessKey: -0.3,
                ])?.cropped(to: extent) ?? noise1
        let pattern2 =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: noise2,
                    kCIInputSaturationKey: 0,
                    kCIInputContrastKey: 4.0,
                    kCIInputBrightnessKey: -0.3,
                ])?.cropped(to: extent) ?? noise2

        let intensity = glow * settings.overlayStrength * 0.25
        let c1 = colorized(
            pattern1,
            red: color1.value(at: 0, fallback: 1.0) * intensity,
            green: color1.value(at: 1, fallback: 0.85) * intensity,
            blue: color1.value(at: 2, fallback: 0.4) * intensity)
        let c2 = colorized(
            pattern2,
            red: color2.value(at: 0, fallback: 0.3) * intensity * 0.6,
            green: color2.value(at: 1, fallback: 0.6) * intensity * 0.6,
            blue: color2.value(at: 2, fallback: 1.0) * intensity * 0.6)

        let combined =
            filterOutput(
                named: "CIAdditionCompositing",
                parameters: [
                    kCIInputImageKey: c1,
                    kCIInputBackgroundImageKey: c2,
                ])?.cropped(to: extent) ?? c1

        let screened =
            filterOutput(
                named: "CIScreenBlendMode",
                parameters: [
                    kCIInputImageKey: combined,
                    kCIInputBackgroundImageKey: image,
                ])?.cropped(to: extent) ?? image

        if let maskImage,
            let masked = blendWithMask(input: screened, background: image, mask: maskImage)
        {
            return masked.cropped(to: extent)
        }

        return screened
    }

    // MARK: - Shimmer

    private static func applyShimmerRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let amount = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["amount"], uniformKeys: ["u_amount"],
                fallback: 0.5, time: time, settings: settings), 0, 2)
        let scale = max(
            0.01,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["scale"], uniformKeys: ["u_scale"],
                fallback: 1.0, time: time, settings: settings))
        let timeoffsetScale = max(
            0.01,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["timeoffsetscale"], uniformKeys: ["u_timeoffsetScale"],
                fallback: 1.0, time: time, settings: settings))

        guard amount > 0.005 else { return image }

        let tx = time * scale * timeoffsetScale * 60
        let ty = time * scale * timeoffsetScale * 37
        let noise = proceduralNoise(
            extent: extent, translation: CGPoint(x: tx, y: ty))

        let sharpNoise =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: noise,
                    kCIInputSaturationKey: 0,
                    kCIInputContrastKey: 6.0,
                    kCIInputBrightnessKey: -0.45,
                ])?.cropped(to: extent) ?? noise

        let luminanceMask =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputSaturationKey: 0,
                    kCIInputContrastKey: 1.5,
                    kCIInputBrightnessKey: -0.15,
                ])?.cropped(to: extent) ?? image

        let maskedShimmer =
            filterOutput(
                named: "CIMultiplyCompositing",
                parameters: [
                    kCIInputImageKey: sharpNoise,
                    kCIInputBackgroundImageKey: luminanceMask,
                ])?.cropped(to: extent) ?? sharpNoise

        let intensity = amount * settings.overlayStrength * 0.3
        let scaled = colorized(maskedShimmer, red: intensity, green: intensity, blue: intensity)

        return
            filterOutput(
                named: "CIAdditionCompositing",
                parameters: [
                    kCIInputImageKey: scaled,
                    kCIInputBackgroundImageKey: image,
                ])?.cropped(to: extent) ?? image
    }

    // MARK: - Depth Parallax

    private static func applyDepthParallaxRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let strength = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["strength", "amount", "parallaxstrength"],
                uniformKeys: ["u_strength", "u_amount"],
                fallback: 0.05, time: time, settings: settings), 0, 0.3)

        guard strength > 0.001 else { return image }

        let pointer = normalizedPointerPosition()
        let maxDisplace = max(extent.width, extent.height) * strength

        if let depthNSImage = effect.textureImage(at: 1),
            let depthCI = ciImage(from: depthNSImage),
            let displaced = filterOutput(
                named: "CIDisplacementDistortion",
                parameters: [
                    kCIInputImageKey: image,
                    "inputDisplacementImage": resized(depthCI, to: extent),
                    kCIInputScaleKey: maxDisplace * 0.5,
                ])?.cropped(to: extent)
        {
            return displaced
        }

        let dx = pointer.x * maxDisplace
        let dy = pointer.y * maxDisplace
        return image.transformed(by: CGAffineTransform(translationX: dx, y: dy)).cropped(to: extent)
    }

    // MARK: - Local Contrast

    private static func applyLocalContrastRuntimePass(
        to image: CIImage,
        originalImage: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let shaderName = runtimePass.shaderName.lowercased()

        if shaderName.contains("downsample") {
            let small = CGRect(
                origin: .zero,
                size: CGSize(
                    width: max(1, (extent.width / 4).rounded()),
                    height: max(1, (extent.height / 4).rounded())))
            return resized(image, to: small)
        }

        if shaderName.contains("gaussian") {
            return
                filterOutput(
                    named: "CIGaussianBlur",
                    parameters: [
                        kCIInputImageKey: image,
                        kCIInputRadiusKey: 4.0,
                    ])?.cropped(to: extent) ?? image
        }

        // combine pass
        let amount = max(
            0,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["amount", "strength", "contrast"],
                uniformKeys: ["g_Amount", "g_amount"],
                fallback: 1.0, time: time, settings: settings))
        guard amount > 0.001 else { return originalImage }

        let blurRadius = max(
            1, min(originalImage.extent.width, originalImage.extent.height) * 0.08)
        return
            filterOutput(
                named: "CIUnsharpMask",
                parameters: [
                    kCIInputImageKey: originalImage,
                    kCIInputRadiusKey: blurRadius,
                    kCIInputIntensityKey: amount,
                ])?.cropped(to: originalImage.extent) ?? originalImage
    }

    // MARK: - Tint

    private static func applyTintRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let colorVec = runtimeVector(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["color", "tint", "tinthigh", "tintcolor"],
            uniformKeys: ["u_color", "g_color", "g_Tint", "g_TintColor"],
            fallback: [1, 0, 0], time: time, settings: settings)
        let opacity = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["opacity", "amount", "strength", "alpha", "blendalpha"],
                uniformKeys: ["u_opacity", "g_opacity", "g_BlendAlpha"],
                fallback: 1.0, time: time, settings: settings), 0, 1)

        let divisor: Double = colorVec.prefix(3).contains { $0 > 1 } ? 255 : 1
        let r = clamp(colorVec.value(at: 0, fallback: 1) / divisor, 0, 1)
        let g = clamp(colorVec.value(at: 1, fallback: 0) / divisor, 0, 1)
        let b = clamp(colorVec.value(at: 2, fallback: 0) / divisor, 0, 1)
        let maskSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture1", "opacitymask", "mask"], fallback: 1)
        let useMask = runtimeComboEnabled(
            runtimePass: runtimePass,
            name: "mask",
            fallback: runtimePass.textureContentsByIndex[maskSlot] != nil || effect.textureImage(at: maskSlot) != nil)
        let mask =
            (useMask
                ? runtimeTextureImage(
                    at: maskSlot,
                    effect: effect,
                    runtimePass: runtimePass,
                    extent: extent,
                    sourceImage: image) : nil)
            ?? CIImage(color: .white).cropped(to: extent)
        let blendMode = runtimeBlendMode(
            effect: effect,
            runtimePass: runtimePass,
            time: time,
            settings: settings)

        return tintApplyKernel.apply(
            extent: extent,
            arguments: [
                image,
                mask,
                CIVector(x: r, y: g, z: b),
                Float(opacity),
                Float(blendMode),
            ])?.cropped(to: extent) ?? image
    }

    // MARK: - Fluid Simulation

    private static func applyFluidSimulationRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let shaderName = runtimePass.shaderName.lowercased()
        let extent = image.extent

        // Preparatory field passes (curl, vorticity, divergence, clear, pressure,
        // gradientsubtract, advection, normal) are pass-throughs; only combine applies output.
        guard shaderName.contains("combine") else { return image }

        let alpha = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["alpha", "opacity", "strength"],
                uniformKeys: ["u_Alpha", "u_alpha"],
                fallback: 0.3, time: time, settings: settings), 0, 1)
        guard alpha > 0.005 else { return image }

        let velAngle = runtimeDouble(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["velocityangle", "angle"],
            uniformKeys: ["u_ConstantVelocityAngle"],
            fallback: 0.0, time: time, settings: settings)
        let velStrength = max(
            0,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["velocitystrength", "strength"],
                uniformKeys: ["u_ConstantVelocityStrength"],
                fallback: 1.0, time: time, settings: settings))

        let noiseScale = extent.width * 0.015
        let dx = CGFloat(cos(velAngle) * velStrength * time * 8)
        let dy = CGFloat(sin(velAngle) * velStrength * time * 8)

        let noise = proceduralNoise(
            extent: extent,
            translation: CGPoint(x: dx * noiseScale, y: dy * noiseScale))

        let distorted =
            filterOutput(
                named: "CIDisplacementDistortion",
                parameters: [
                    kCIInputImageKey: image,
                    "inputDisplacementImage": noise,
                    kCIInputScaleKey: noiseScale * alpha * 0.5,
                ])?.cropped(to: extent) ?? image

        let mask = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: alpha)).cropped(
            to: extent)
        return blendWithMask(input: distorted, background: image, mask: mask)?.cropped(to: extent)
            ?? distorted
    }

    // MARK: - Shine (Bloom)

    private static func applyShineRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let radius = max(
            1,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["radius", "size", "blurradius"],
                uniformKeys: ["u_radius", "g_radius"],
                fallback: 8.0, time: time, settings: settings))
        let strength = clamp(
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["strength", "intensity", "amount"],
                uniformKeys: ["u_strength", "u_intensity"],
                fallback: 0.4, time: time, settings: settings) * settings.overlayStrength, 0, 2)

        guard strength > 0.005 else { return image }

        guard
            let blurred = filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputRadiusKey: radius,
                ])?.cropped(to: extent)
        else { return image }

        let scaled = colorized(
            blurred, red: strength * 0.5, green: strength * 0.5, blue: strength * 0.5)
        return
            filterOutput(
                named: "CIScreenBlendMode",
                parameters: [
                    kCIInputImageKey: scaled,
                    kCIInputBackgroundImageKey: image,
                ])?.cropped(to: extent) ?? image
    }

    // MARK: - Chromatic Aberration

    private static func applyToneMappingRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let alpha = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["opacity", "alpha"],
                uniformKeys: ["u_alpha"],
                fallback: 1,
                time: time,
                settings: settings),
            0,
            1)
        guard alpha > 0.001 else { return image }

        let exposure = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["exposureadjustment", "exposure", "brightness"],
                uniformKeys: ["u_exposureadjustment", "u_exposure"],
                fallback: 1,
                time: time,
                settings: settings),
            0.05,
            4)
        let white = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["whiteadjustment", "whitelevel", "white"],
                uniformKeys: ["u_whiteadjustment"],
                fallback: 2,
                time: time,
                settings: settings),
            0.1,
            16)
        let lumaSaturation = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["lumasaturation", "saturation"],
                uniformKeys: ["u_lumasaturation", "u_saturation"],
                fallback: 1,
                time: time,
                settings: settings),
            0,
            3)
        let gammaIn = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["displayinitgamma", "initgamma"],
                uniformKeys: ["u_displayinitgamma", "u_displaygamma"],
                fallback: 2.2,
                time: time,
                settings: settings),
            1,
            4)
        let gammaOut = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["displaygamma", "gamma"],
                uniformKeys: ["u_displaygamma"],
                fallback: 2.2,
                time: time,
                settings: settings),
            1,
            4)
        let mode = runtimeComboInt(runtimePass: runtimePass, name: "tonemap", fallback: 0)

        let linear =
            filterOutput(
                named: "CIGammaAdjust",
                parameters: [
                    kCIInputImageKey: image,
                    "inputPower": gammaIn,
                ])?.cropped(to: extent) ?? image

        guard
            let mapped = toneMapApplyKernel.apply(
                extent: extent,
                arguments: [
                    linear,
                    Float(exposure),
                    Float(white),
                    Float(lumaSaturation),
                    Float(mode),
                ])
        else {
            return image
        }

        let gammaCorrected =
            filterOutput(
                named: "CIGammaAdjust",
                parameters: [
                    kCIInputImageKey: mapped,
                    "inputPower": 2.2 / gammaOut,
                ])?.cropped(to: extent) ?? mapped

        guard alpha < 0.999 else { return gammaCorrected }
        let mask = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: alpha)).cropped(
            to: extent)
        return blendWithMask(input: gammaCorrected, background: image, mask: mask)?.cropped(
            to: extent)
            ?? gammaCorrected
    }

    private static func applyChromaticAberrationRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let direction = runtimeVector(
            effect: effect, runtimePass: runtimePass,
            materialKeys: ["direction", "offset"],
            uniformKeys: ["u_Direction", "u_direction"],
            fallback: [1, 0], time: time, settings: settings)
        let amount = max(
            0,
            runtimeDouble(
                effect: effect, runtimePass: runtimePass,
                materialKeys: ["amount", "strength", "scale"],
                uniformKeys: ["u_amount", "u_scale"],
                fallback: 2.0, time: time, settings: settings))

        guard amount > 0.1 else { return image }

        let dx = CGFloat(direction.value(at: 0, fallback: 1)) * amount
        let dy = CGFloat(direction.value(at: 1, fallback: 0)) * amount

        let rChannel =
            filterOutput(
                named: "CIColorMatrix",
                parameters: [
                    kCIInputImageKey: image.transformed(
                        by: CGAffineTransform(translationX: dx, y: dy)
                    ).cropped(to: extent),
                    "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ]) ?? image

        let gChannel =
            filterOutput(
                named: "CIColorMatrix",
                parameters: [
                    kCIInputImageKey: image,
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                ]) ?? image

        let bChannel =
            filterOutput(
                named: "CIColorMatrix",
                parameters: [
                    kCIInputImageKey: image.transformed(
                        by: CGAffineTransform(translationX: -dx, y: -dy)
                    ).cropped(to: extent),
                    "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                    "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                ]) ?? image

        let rg =
            filterOutput(
                named: "CIAdditionCompositing",
                parameters: [
                    kCIInputImageKey: rChannel,
                    kCIInputBackgroundImageKey: gChannel,
                ])?.cropped(to: extent) ?? gChannel
        return
            filterOutput(
                named: "CIAdditionCompositing",
                parameters: [
                    kCIInputImageKey: bChannel,
                    kCIInputBackgroundImageKey: rg,
                ])?.cropped(to: extent) ?? image
    }

    // MARK: - Audio Bar

    private static func applyAudioBarRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let bands = settings.scriptRuntime?.currentAudioBands ?? Array(repeating: 0.02, count: 16)
        guard !bands.isEmpty else { return image }

        let amount = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["amount", "strength", "opacity"],
                uniformKeys: ["u_amount", "u_BarOpacity", "g_strength"],
                fallback: 0.6,
                time: time,
                settings: settings),
            0,
            1)
        guard amount > 0.001 else { return image }

        let aa = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["aasmoothness", "smooth", "smoothness"],
                uniformKeys: ["u_AASmoothness", "u_smooth"],
                fallback: 1,
                time: time,
                settings: settings),
            0.25,
            4)
        let barWidth = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["width", "barwidth", "scale"],
                uniformKeys: ["u_width", "u_scale"],
                fallback: 0.86,
                time: time,
                settings: settings),
            0.2,
            2.2)
        let glow = clamp(
            runtimeDouble(
                effect: effect,
                runtimePass: runtimePass,
                materialKeys: ["glow", "intensity"],
                uniformKeys: ["u_glow", "g_intensity"],
                fallback: 0.3,
                time: time,
                settings: settings),
            0,
            2)
        let tint = runtimeVector(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["color", "tint", "color1"],
            uniformKeys: ["u_color1", "g_color1"],
            fallback: [1, 1, 1],
            time: time,
            settings: settings)

        let rotated = floor(time * 30).truncatingRemainder(dividingBy: Double(bands.count))
        let orderedBands = (0..<bands.count).map { index in
            bands[(index + Int(rotated)) % bands.count]
        }
        let barImage = audioBarImage(
            size: extent.size,
            bands: orderedBands,
            color: SIMD3<Float>(
                Float(tint.value(at: 0, fallback: 1)),
                Float(tint.value(at: 1, fallback: 1)),
                Float(tint.value(at: 2, fallback: 1))),
            opacity: Float(amount),
            barWidth: Float(barWidth),
            smoothness: Float(aa),
            glow: Float(glow))

        return filterOutput(
            named: "CIScreenBlendMode",
            parameters: [
                kCIInputImageKey: barImage,
                kCIInputBackgroundImageKey: image,
            ])?.cropped(to: extent) ?? image
    }

    private static func applyWaterRippleRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let textureScale = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["scale"],
                    uniformKeys: ["g_scale"],
                    fallback: 1,
                    time: time,
                    settings: settings),
                0),
            10)
        let ratio = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["ratio"],
                    uniformKeys: ["g_ratio"],
                    fallback: 1,
                    time: time,
                    settings: settings),
                0),
            10)
        let animationSpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["animationspeed", "speed"],
            uniformKeys: ["g_animationspeed", "g_speed"],
            fallback: 0.15,
            time: time,
            settings: settings)
        let scrollSpeed = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["scrollspeed"],
            uniformKeys: ["g_scrollspeed"],
            fallback: 0,
            time: time,
            settings: settings)
        let direction = runtimeDouble(
            effect: effect,
            runtimePass: runtimePass,
            materialKeys: ["scrolldirection", "direction"],
            uniformKeys: ["g_direction"],
            fallback: 0,
            time: time,
            settings: settings)
        let strength = min(
            max(
                runtimeDouble(
                    effect: effect,
                    runtimePass: runtimePass,
                    materialKeys: ["ripplestrength", "strength"],
                    uniformKeys: ["g_strength"],
                    fallback: 0.02,
                    time: time,
                    settings: settings),
                0),
            1)

        guard
            let resolvedNormal = resolveWaterRippleNormalTexture(
                effect: effect,
                runtimePass: runtimePass)
        else {
            logRuntimePassOnce(
                runtimePass, message: "waterripple missing normal map; skipping pass")
            // If we cannot resolve a normal map from pass bindings, skip this pass
            // instead of rendering procedural noise that diverges from WE's intent.
            return image
        }

        guard let normalBase = ciImage(from: resolvedNormal.image).map({ resized($0, to: extent) }),
            let normalTiled = filterOutput(
                named: "CIAffineTile", parameters: [kCIInputImageKey: normalBase])
        else {
            logRuntimePassOnce(
                runtimePass, message: "waterripple normal map decode failed; skipping pass")
            return image
        }

        let maskSlot = samplerSlot(
            in: runtimePass, preferredNames: ["g_texture1", "mask", "opacity"], fallback: 1)
        let useMask = runtimeComboEnabled(
            runtimePass: runtimePass, name: "mask",
            fallback: effect.textureImage(at: maskSlot) != nil)
        let runtimeMask =
            useMask
            ? runtimeTextureImage(
                at: maskSlot,
                effect: effect,
                runtimePass: runtimePass,
                extent: extent,
                sourceImage: image)
            : nil
        let maskImage =
            runtimeMask
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? CIImage(color: .white).cropped(to: extent)

        let scaleText = String(format: "%.3f", textureScale)
        let ratioText = String(format: "%.3f", ratio)
        let rippleStrengthText = String(format: "%.3f", strength)
        logRuntimePassOnce(
            runtimePass,
            message:
                "waterripple normalSlot=\(resolvedNormal.slot) maskSlot=\(maskSlot) useMask=\(useMask) scale=\(scaleText) ratio=\(ratioText) strength=\(rippleStrengthText)"
        )

        let displacementX = Float(extent.width * pow(strength, 2))
        let displacementY = Float(extent.height * pow(strength, 2))
        let maxDisplacement = CGFloat(max(abs(displacementX), abs(displacementY)))
        let useMaskValue: Float = useMask ? 1 : 0
        guard
            let distorted = waterRippleRuntimeKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -maxDisplacement * 2, dy: -maxDisplacement * 2)
                },
                arguments: [
                    image,
                    maskImage,
                    normalTiled,
                    Float(time),
                    Float(animationSpeed),
                    Float(scrollSpeed),
                    Float(direction),
                    Float(textureScale),
                    Float(ratio),
                    Float(strength),
                    Float(extent.width),
                    Float(extent.height),
                    useMaskValue,
                ])?.cropped(to: extent)
        else {
            return image
        }

        return distorted
    }

    private static func resolveWaterRippleNormalTexture(
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass
    ) -> (slot: Int, image: NSImage)? {
        // Prefer sampler bindings that explicitly look like normal-map inputs.
        let preferredByName = runtimePass.samplerBindings
            .filter { binding in
                let name = binding.name.lowercased()
                return name.contains("normal") || name.contains("ripple")
                    || name.contains("texture2")
            }
            .map(\.textureIndex)

        // Then prefer raw texture references that include normal/ripple hints.
        let preferredByReference = runtimePass.rawTextureReferences
            .filter { _, reference in
                let lower = reference.lowercased()
                return lower.contains("normal") || lower.contains("ripple")
            }
            .map(\.key)

        let fallbackCandidates = [2, 1, 0]
        var candidates: [Int] = []
        for slot in preferredByName + preferredByReference + fallbackCandidates {
            if !candidates.contains(slot) {
                candidates.append(slot)
            }
        }

        for slot in candidates {
            if case .image(let image) = runtimePass.textureContentsByIndex[slot] {
                return (slot: slot, image: image)
            }
            if let image = effect.textureImage(at: slot) {
                return (slot: slot, image: image)
            }
        }
        return nil
    }

    private static func logRuntimePassOnce(_ runtimePass: SceneShaderRuntimePass, message: String) {
        runtimeLogLock.lock()
        if runtimeLoggedPassKeys.contains(runtimePass.cacheKey) {
            runtimeLogLock.unlock()
            return
        }
        runtimeLoggedPassKeys.insert(runtimePass.cacheKey)
        runtimeLogLock.unlock()
        print("[ScenePlayer][INFO][ShaderRuntime] pass \(runtimePass.shaderName): \(message)")
    }

    private static func samplerSlot(
        in runtimePass: SceneShaderRuntimePass,
        preferredNames: [String],
        fallback: Int
    ) -> Int {
        let normalized = preferredNames.map { $0.lowercased() }
        for binding in runtimePass.samplerBindings {
            let name = binding.name.lowercased()
            if normalized.contains(where: { name.contains($0) }) {
                return binding.textureIndex
            }
        }
        return fallback
    }

    private static func runtimeTextureImage(
        at slot: Int,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        extent: CGRect,
        sourceImage: CIImage
    ) -> CIImage? {
        if let binding = runtimePass.samplerBindings.first(where: { $0.textureIndex == slot }) {
            let bindingName = binding.name.lowercased()
            if slot == 0 || bindingName.contains("g_texture0")
                || bindingName.contains("framebuffer")
            {
                return sourceImage
            }
            if let rawReference = binding.rawReference,
                isRenderTargetReference(rawReference)
            {
                return sourceImage
            }
        } else if slot == 0 {
            // Default slot 0 to current framebuffer/layer content when metadata is incomplete.
            return sourceImage
        }

        if let textureContent = runtimePass.textureContentsByIndex[slot],
            case .image(let image) = textureContent,
            let ciImage = ciImage(from: image)
        {
            return resized(ciImage, to: extent)
        }

        guard let image = effect.textureImage(at: slot),
            let ciImage = ciImage(from: image)
        else {
            return nil
        }
        return resized(ciImage, to: extent)
    }

    private static func runtimeDouble(
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        materialKeys: [String],
        uniformKeys: [String],
        fallback: Double,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> Double {
        let normalizedKeys = uniformKeys.map { normalizedUniformLookupName($0) }
        if normalizedKeys.contains(where: { $0.contains("pointerscale") }) {
            return max(0, settings.cursorParallaxStrength)
        }
        if let value = runtimeConstantValue(runtimePass: runtimePass, keys: materialKeys) {
            return value.sampledDouble(at: time, settings: settings) ?? value.doubleValue
                ?? fallback
        }
        if effect.hasValue(materialKeys) {
            return effect.double(materialKeys, fallback: fallback, at: time, settings: settings)
        }
        if let value = runtimeUniformValue(runtimePass: runtimePass, keys: uniformKeys) {
            return value.sampledDouble(at: time, settings: settings) ?? value.doubleValue
                ?? fallback
        }
        return fallback
    }

    private static func runtimeVector(
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        materialKeys: [String],
        uniformKeys: [String],
        fallback: [Double],
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> [Double] {
        let normalizedKeys = uniformKeys.map { normalizedUniformLookupName($0) }
        if normalizedKeys.contains(where: { $0.contains("pointerstate") }) {
            return SceneMouseTracker.shared.pointerState(
                referenceFrame: activePointerReferenceFrame())
        }
        if normalizedKeys.contains(where: { $0.contains("pointerpositionlast") }) {
            let pointer = SceneMouseTracker.shared.normalizedPointerPositionLast(
                referenceFrame: activePointerReferenceFrame())
            let scale = max(0, settings.cursorParallaxStrength)
            return [Double(pointer.x * scale), Double(pointer.y * scale)]
        }
        if normalizedKeys.contains(where: { normalized in
            normalized.contains("pointerposition")
                || normalized.contains("parallaxposition")
                || normalized.contains("usernewposition")
        }) {
            let pointer = SceneMouseTracker.shared.normalizedPointerPosition(
                referenceFrame: activePointerReferenceFrame())
            let scale = max(0, settings.cursorParallaxStrength)
            return [Double(pointer.x * scale), Double(pointer.y * scale)]
        }
        if let value = runtimeConstantValue(runtimePass: runtimePass, keys: materialKeys) {
            return value.sampledVector(at: time, settings: settings) ?? value.vectorValue
                ?? fallback
        }
        if effect.hasValue(materialKeys) {
            return effect.vector(materialKeys, fallback: fallback, at: time, settings: settings)
        }
        if let value = runtimeUniformValue(runtimePass: runtimePass, keys: uniformKeys) {
            return value.sampledVector(at: time, settings: settings) ?? value.vectorValue
                ?? fallback
        }
        return fallback
    }

    private static func runtimeConstantValue(
        runtimePass: SceneShaderRuntimePass,
        keys: [String]
    ) -> SceneJSONValue? {
        for key in keys {
            let normalized = key.lowercased()
            if let direct = runtimePass.constants[normalized] {
                return direct
            }
            if let partial = runtimePass.constants.first(where: { $0.key.contains(normalized) })?
                .value
            {
                return partial
            }
        }
        return nil
    }

    private static func runtimeBlendMode(
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> Int {
        if effect.hasValue(["blendmode"]) {
            return Int(
                effect.double(["blendmode"], fallback: 0, at: time, settings: settings).rounded())
        }
        if let combo = runtimePass.combos["blendmode"] {
            return Int((combo.doubleValue ?? 0).rounded())
        }
        if let uniform = runtimeUniformValue(runtimePass: runtimePass, keys: ["g_blendmode"]) {
            return Int((uniform.doubleValue ?? 0).rounded())
        }
        if runtimePass.shaderName.lowercased().contains("pulse") {
            // Pulse shaders default BLENDMODE to 9 in authoring metadata.
            return 9
        }
        if runtimePass.shaderName.lowercased().contains("tint") {
            return 30
        }
        return 2
    }

    private static func runtimeComboEnabled(
        runtimePass: SceneShaderRuntimePass,
        name: String,
        fallback: Bool
    ) -> Bool {
        guard let comboValue = runtimePass.combos[name.lowercased()] else {
            return fallback
        }
        if let boolValue = comboValue.boolValue {
            return boolValue
        }
        if let doubleValue = comboValue.doubleValue {
            return doubleValue > 0.5
        }
        return fallback
    }

    private static func runtimeComboInt(
        runtimePass: SceneShaderRuntimePass,
        name: String,
        fallback: Int
    ) -> Int {
        guard let comboValue = runtimePass.combos[name.lowercased()] else {
            return fallback
        }
        if let doubleValue = comboValue.doubleValue {
            return Int(doubleValue.rounded())
        }
        if let boolValue = comboValue.boolValue {
            return boolValue ? 1 : 0
        }
        return fallback
    }

    private static func runtimeUniformValue(
        runtimePass: SceneShaderRuntimePass,
        keys: [String]
    ) -> SceneJSONValue? {
        let normalizedKeys = Set(keys.map { normalizedUniformLookupName($0) })
        return runtimePass.uniformBindings.entries.first(where: { entry in
            normalizedKeys.contains(normalizedUniformLookupName(entry.layout.name))
        })?.value
    }

    private static func normalizedUniformLookupName(_ value: String) -> String {
        value
            .lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) || $0 == "_" }
            .map(String.init)
            .joined()
    }

    private static func smoothstep(_ edge0: Double, _ edge1: Double, _ value: Double) -> Double {
        if abs(edge1 - edge0) < 0.0001 {
            return value >= edge1 ? 1 : 0
        }
        let t = clamp((value - edge0) / (edge1 - edge0), 0, 1)
        return t * t * (3 - 2 * t)
    }

    private static func mix(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }

    private static func isWaterRipplePass(
        _ runtimePass: SceneShaderRuntimePass,
        effect: SceneEffectInstance
    ) -> Bool {
        let shaderName = runtimePass.shaderName.lowercased()
        let effectSource = effect.source.lowercased()
        if shaderName.contains("waterwaves") || effectSource.contains("waterwaves") {
            return false
        }
        if shaderName.contains("waves") && !shaderName.contains("ripple") {
            return false
        }
        if shaderName.contains("ripple") {
            return true
        }
        if runtimePass.samplerBindings.contains(where: { $0.name.lowercased().contains("texture2") }
        ) {
            return true
        }
        return effect.textureImage(at: 2) != nil
    }

    private static func isWaterWavesPass(
        _ runtimePass: SceneShaderRuntimePass,
        effect: SceneEffectInstance
    ) -> Bool {
        let shaderName = runtimePass.shaderName.lowercased()
        let effectSource = effect.source.lowercased()
        return shaderName.contains("waterwaves") || effectSource.contains("waterwaves")
    }

    private static func applyGenericImageRuntimePass(
        to image: CIImage,
        effect: SceneEffectInstance,
        runtimePass: SceneShaderRuntimePass,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let binding =
            runtimePass.samplerBindings.first { $0.textureIndex == 0 }
            ?? runtimePass.samplerBindings.first
        let slot = binding?.textureIndex ?? 0

        let sampled: CIImage
        let bindingName = binding?.name.lowercased() ?? ""
        if slot == 0 || bindingName.contains("g_texture0") || bindingName.contains("framebuffer") {
            sampled = image
        } else if let rawReference = binding?.rawReference, isRenderTargetReference(rawReference) {
            sampled = image
        } else if let sampledImage = effect.textureImage(at: slot),
            let sampledCIImage = ciImage(from: sampledImage)
        {
            sampled = resized(sampledCIImage, to: extent)
        } else {
            sampled = image
        }

        let alpha = clamp(
            effect.double(
                ["alphamultiply", "alpha", "opacity"], fallback: 1, at: time, settings: settings),
            0,
            1)
        if alpha < 0.999 {
            return multiplyAlpha(sampled, alpha: alpha).cropped(to: extent)
        }
        return sampled.cropped(to: extent)
    }

    private static func isRenderTargetReference(_ reference: String) -> Bool {
        let lower = reference.lowercased()
        return lower.contains("_rt_") || lower.contains("framebuffer")
    }

    private static func logShaderRuntimeDiagnostics(
        for effect: SceneEffectInstance,
        pass: SceneShaderRuntimePass? = nil
    ) {
        let passes = pass.map { [$0] } ?? effect.shaderPasses
        let diagnostics =
            passes
            .flatMap(\.diagnostics)
            .sorted()
        guard !diagnostics.isEmpty else { return }
        print(
            "[ScenePlayer][INFO][ShaderRuntime] skipped \(effect.source): \(diagnostics.joined(separator: "; "))"
        )
    }

    private static let waterWarpKernel: CIKernel = {
        let source = """
            kernel vec4 waterWarp(sampler image, sampler normalMap, float strength) {
                vec2 d = destCoord();
                vec4 normal = sample(normalMap, samplerTransform(normalMap, d));
                vec2 offset = (normal.rg * 2.0 - 1.0) * strength;
                return sample(image, samplerTransform(image, d + offset));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile water warp kernel")
        }
        return kernel
    }()

    private static let blendApplyKernel: CIColorKernel = {
        let source = """
            kernel vec4 blendApply(
                __sample baseImage,
                __sample blendImage,
                __sample opacityMask,
                float blendMode,
                float multiply,
                float alphaMultiply,
                float writeAlpha
            ) {
                vec4 base = baseImage;
                vec4 blend = blendImage;
                float maskValue = clamp(opacityMask.r, 0.0, 1.0);
                float factor = clamp(blend.a * max(multiply, 0.0) * maskValue, 0.0, 1.0);

                vec3 blendedRGB;
                if (abs(blendMode - 6.0) < 0.5 || abs(blendMode - 9.0) < 0.5 || abs(blendMode - 11.0) < 0.5) {
                    vec3 screen = 1.0 - (1.0 - base.rgb) * (1.0 - blend.rgb);
                    blendedRGB = mix(base.rgb, screen, factor);
                } else if (abs(blendMode - 21.0) < 0.5 || abs(blendMode - 31.0) < 0.5) {
                    blendedRGB = clamp(base.rgb + blend.rgb * factor, 0.0, 1.0);
                } else if (abs(blendMode - 28.0) < 0.5) {
                    vec3 mult = base.rgb * blend.rgb;
                    blendedRGB = mix(base.rgb, mult, factor);
                } else {
                    blendedRGB = mix(base.rgb, blend.rgb, factor);
                }

                float outAlpha = base.a;
                if (writeAlpha > 0.5) {
                    outAlpha = clamp(blend.a * alphaMultiply, 0.0, 1.0);
                }
                return vec4(blendedRGB, outAlpha);
            }
            """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("Failed to compile blend apply kernel")
        }
        return kernel
    }()

    private static let tintApplyKernel: CIColorKernel = {
        let source = """
            kernel vec4 tintApply(
                __sample baseImage,
                __sample opacityMask,
                vec3 tintColor,
                float opacity,
                float blendMode
            ) {
                vec4 base = baseImage;
                float rgbMask = max(opacityMask.r, max(opacityMask.g, opacityMask.b));
                float alphaMask = opacityMask.a < 0.999 ? opacityMask.a : 0.0;
                float factor = clamp(opacity * max(rgbMask, alphaMask) * base.a, 0.0, 1.0);
                vec3 tint = clamp(tintColor, vec3(0.0), vec3(1.0));
                vec3 blended;

                if (abs(blendMode - 6.0) < 0.5 || abs(blendMode - 9.0) < 0.5 || abs(blendMode - 11.0) < 0.5) {
                    blended = 1.0 - (1.0 - base.rgb) * (1.0 - tint);
                } else if (abs(blendMode - 21.0) < 0.5 || abs(blendMode - 31.0) < 0.5) {
                    blended = clamp(base.rgb + tint, vec3(0.0), vec3(1.0));
                } else if (abs(blendMode - 28.0) < 0.5) {
                    blended = base.rgb * tint;
                } else if (abs(blendMode - 30.0) < 0.5) {
                    float baseLuma = dot(base.rgb, vec3(0.299, 0.587, 0.114));
                    float tintLuma = max(dot(tint, vec3(0.299, 0.587, 0.114)), 0.001);
                    blended = clamp(tint * (baseLuma / tintLuma), vec3(0.0), vec3(1.0));
                } else {
                    blended = tint;
                }

                return vec4(mix(base.rgb, blended, factor), base.a);
            }
            """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("Failed to compile tint apply kernel")
        }
        return kernel
    }()

    private static let toneMapApplyKernel: CIColorKernel = {
        let source = """
            kernel vec4 toneMapApply(
                __sample inputPixel,
                float exposure,
                float whitePoint,
                float saturation,
                float mode
            ) {
                vec3 color = max(inputPixel.rgb * max(exposure, 0.001), vec3(0.0));
                float safeWhite = max(whitePoint, 0.001);
                vec3 mapped = color;

                if (abs(mode - 1.0) < 0.5) {
                    mapped = 1.0 - exp(-color / safeWhite);
                } else if (abs(mode - 2.0) < 0.5) {
                    mapped = log(1.0 + color) / log(1.0 + safeWhite);
                } else if (abs(mode - 5.0) < 0.5) {
                    mapped = exp(-1.0 / (2.72 * color + 0.15));
                } else if (abs(mode - 6.0) < 0.5) {
                    vec3 x = max(color - 0.004, vec3(0.0));
                    mapped = (x * (6.2 * x + 0.5)) / max(safeWhite * x * (6.2 * x + 1.7) + 0.06, vec3(0.06));
                } else {
                    mapped = (color * (1.0 + color / (safeWhite * safeWhite))) / (1.0 + color);
                }

                float luma = dot(mapped, vec3(0.2126, 0.7152, 0.0722));
                mapped = mix(vec3(luma), mapped, clamp(saturation, 0.0, 3.0));
                return vec4(clamp(mapped, 0.0, 1.0), inputPixel.a);
            }
            """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("Failed to compile tone map kernel")
        }
        return kernel
    }()

    private static let dualWaterRippleKernel: CIKernel = {
        let source = """
            kernel vec4 dualWaterRippleWarp(sampler image, sampler normalMapPrimary, sampler normalMapSecondary, float strength) {
                vec2 d = destCoord();
                vec4 base = sample(image, samplerTransform(image, d));
                vec3 n1 = sample(normalMapPrimary, samplerTransform(normalMapPrimary, d)).xyz * 2.0 - 1.0;
                vec3 n2 = sample(normalMapSecondary, samplerTransform(normalMapSecondary, d)).xyz * 2.0 - 1.0;
                vec3 normal = normalize(vec3(n1.xy + n2.xy, max(n1.z, 0.001)));
                vec2 offset = normal.xy * strength;
                vec4 warped = sample(image, samplerTransform(image, d + offset));
                float keepBase = 1.0 - step(0.001, warped.a);
                return mix(warped, base, keepBase * base.a);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile dual water ripple kernel")
        }
        return kernel
    }()

    private static let maskedDualWaterRippleKernel: CIKernel = {
        let source = """
            kernel vec4 maskedDualWaterRippleWarp(
                sampler image,
                sampler maskImage,
                sampler normalMapPrimary,
                sampler normalMapSecondary,
                float strengthX,
                float strengthY
            ) {
                vec2 d = destCoord();
                vec4 base = sample(image, samplerTransform(image, d));
                vec4 maskSample = sample(maskImage, samplerTransform(maskImage, d));
                float mask = maskSample.r;
                vec3 n1 = sample(normalMapPrimary, samplerTransform(normalMapPrimary, d)).xyz * 2.0 - 1.0;
                vec3 n2 = sample(normalMapSecondary, samplerTransform(normalMapSecondary, d)).xyz * 2.0 - 1.0;
                vec3 normal = normalize(vec3(n1.xy + n2.xy, max(n1.z, 0.001)));
                vec2 offset = vec2(normal.x * strengthX, normal.y * strengthY) * mask;
                vec4 warped = sample(image, samplerTransform(image, d + offset));
                float keepBase = 1.0 - step(0.001, warped.a);
                return mix(warped, base, keepBase * base.a);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile masked dual water ripple kernel")
        }
        return kernel
    }()

    private static let waterRippleRuntimeKernel: CIKernel = {
        let source = """
            kernel vec4 waterRippleRuntime(
                sampler image,
                sampler maskImage,
                sampler normalMap,
                float time,
                float animationSpeed,
                float scrollSpeed,
                float direction,
                float scale,
                float ratio,
                float strength,
                float width,
                float height,
                float useMask
            ) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));
                vec2 uv = d / size;

                float mask = 1.0;
                if (useMask > 0.5) {
                    mask = sample(maskImage, samplerTransform(maskImage, d)).r;
                }

                float anim = time * animationSpeed * animationSpeed;
                float scrollAmount = scrollSpeed * scrollSpeed * time;
                vec2 scroll = vec2(-sin(direction), cos(direction)) * scrollAmount;

                vec2 coords1 = (uv + anim + scroll) * scale;
                vec2 coords2 = (uv * 1.333 - anim + scroll) * scale;

                float rippleTextureAdjustment = width / max(height, 1.0);
                coords1.x *= rippleTextureAdjustment;
                coords2.x *= rippleTextureAdjustment;
                coords1.y *= ratio;
                coords2.y *= ratio;

                vec2 p1 = vec2(coords1.x * width, coords1.y * height);
                vec2 p2 = vec2(coords2.x * width, coords2.y * height);

                vec3 n1 = sample(normalMap, samplerTransform(normalMap, p1)).xyz * 2.0 - 1.0;
                vec3 n2 = sample(normalMap, samplerTransform(normalMap, p2)).xyz * 2.0 - 1.0;
                vec3 normal = normalize(vec3(n1.xy + n2.xy, max(n1.z, 0.001)));

                vec2 texCoord = d + normal.xy * strength * strength * vec2(width, height) * mask;
                return sample(image, samplerTransform(image, texCoord));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile water ripple runtime kernel")
        }
        return kernel
    }()

    private static let foliageWarpKernel: CIKernel = {
        let source = """
            kernel vec4 foliageWarp(sampler image, sampler noiseImage, float time, float amountX, float amountY, float speed, float phase, float power) {
                vec2 d = destCoord();
                vec3 noise = sample(noiseImage, samplerTransform(noiseImage, d)).rgb;
                float phaseValue = (noise.g * 6.2831853 + noise.r * 10.0 + noise.b * 5.0) * phase;

                vec4 sines = phaseValue + speed * time * vec4(1.0, -0.16161616, 0.0083333, -0.00019841);
                vec4 csines = 0.4 + phaseValue + speed * time * vec4(-0.5, 0.041666666, -0.0013888889, 0.000024801587);
                sines = sin(sines);
                csines = sin(csines);

                float safePower = max(power, 0.01);
                sines = pow(abs(sines), vec4(safePower)) * sign(sines);
                csines = pow(abs(csines), vec4(safePower)) * sign(csines);

                float waveX = dot(sines, vec4(0.25));
                float waveY = dot(csines, vec4(0.25));
                vec2 offset = vec2(waveX * amountX, waveY * amountY);
                return sample(image, samplerTransform(image, d + offset));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile foliage warp kernel")
        }
        return kernel
    }()

    // MARK: - Flow-map (waterflow) kernel
    // Implements the cycle-blend flow map technique from waterflow.frag:
    //   Two interleaved UV cycles (offset 0.5 apart) are blended using
    //   a triangle wave so that the displacement loops seamlessly.
    private static let waterFlowKernel: CIKernel = {
        let source = """
            kernel vec4 waterFlowWarp(
                sampler image,
                sampler flowMap,
                sampler phaseMap,
                float time,
                float speed,
                float strength,
                float phaseScale,
                float imageWidth,
                float imageHeight
            ) {
                vec2 d = destCoord();
                vec2 uv = vec2(d.x / max(imageWidth, 1.0), d.y / max(imageHeight, 1.0));

                // Sample flow map (rg encode direction, centered at 0.498)
                vec4 flowSample = sample(flowMap, samplerTransform(flowMap, d));
                vec2 flowMask = (flowSample.rg - vec2(0.498, 0.498)) * 2.0;
                float flowAmount = length(flowMask);

                // Phase offset texture (sampled at scaled UVs)
                vec2 phaseCoord = vec2(uv.x * phaseScale * imageWidth, uv.y * phaseScale * imageHeight);
                float flowPhase = sample(phaseMap, samplerTransform(phaseMap, phaseCoord)).r;

                // Four cycle fractions: two pairs offset by 0.25 and 0.5
                float t = time * speed;
                float c0 = fract(t);
                float c1 = fract(t + 0.5);
                float c2 = fract(t + 0.25);
                float c3 = fract(t + 0.75);

                // Triangle-wave blend weights
                float blend  = 2.0 * abs(c0 - 0.5);
                float blend2 = 2.0 * abs(c2 - 0.5);

                // UV offsets (centered cycles)
                vec2 off0 = flowMask * (c0 - 0.5) * strength * 0.1;
                vec2 off1 = flowMask * (c1 - 0.5) * strength * 0.1;
                vec2 off2 = flowMask * (c2 - 0.5) * strength * 0.1;
                vec2 off3 = flowMask * (c3 - 0.5) * strength * 0.1;

                // Pixel-space offsets
                vec2 s0 = vec2(off0.x * imageWidth, off0.y * imageHeight);
                vec2 s1 = vec2(off1.x * imageWidth, off1.y * imageHeight);
                vec2 s2 = vec2(off2.x * imageWidth, off2.y * imageHeight);
                vec2 s3 = vec2(off3.x * imageWidth, off3.y * imageHeight);

                // Sample image at four offset positions
                vec4 col0 = sample(image, samplerTransform(image, d + s0));
                vec4 col1 = sample(image, samplerTransform(image, d + s1));
                vec4 col2 = sample(image, samplerTransform(image, d + s2));
                vec4 col3 = sample(image, samplerTransform(image, d + s3));

                // Blend pair A and pair B
                vec4 flowAlbedo  = mix(col0, col1, blend);
                vec4 flowAlbedo2 = mix(col2, col3, blend2);

                // Cross-fade the two pairs using phase texture
                float t2 = smoothstep(0.2, 0.8, flowPhase);
                vec4 flowResult = mix(flowAlbedo, flowAlbedo2, t2);

                // Base sample for zero-flow areas
                vec4 albedo = sample(image, samplerTransform(image, d));

                return mix(albedo, flowResult, clamp(flowAmount, 0.0, 1.0));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile waterflow warp kernel")
        }
        return kernel
    }()

    private static let irisWarpKernel: CIKernel = {
        let source = """
            kernel vec4 irisWarp(sampler image, float offsetX, float offsetY) {
                vec2 d = destCoord();
                return sample(image, samplerTransform(image, d + vec2(offsetX, offsetY)));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile iris warp kernel")
        }
        return kernel
    }()

    private static let irisMaskedWarpKernel: CIKernel = {
        let source = """
            kernel vec4 irisMaskedWarp(sampler image, sampler maskImage, float offsetX, float offsetY) {
                vec2 d = destCoord();
                float mask = sample(maskImage, samplerTransform(maskImage, d)).r;
                vec2 shifted = d + vec2(offsetX, offsetY) * mask;
                return sample(image, samplerTransform(image, shifted));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile iris masked warp kernel")
        }
        return kernel
    }()

    private static let waveWarpKernel: CIKernel = {
        let source = """
            kernel vec4 waveWarp(
                sampler image,
                float time,
                float direction,
                float wavelength,
                float speed,
                float strength,
                float exponent,
                float directionSecondary,
                float wavelengthSecondary,
                float speedSecondary,
                float strengthSecondary,
                float exponentSecondary,
                float phaseSecondary
            ) {
                vec2 d = destCoord();

                vec2 dirPrimary = vec2(cos(direction), -sin(direction));
                vec2 perpPrimary = vec2(-dirPrimary.y, dirPrimary.x);
                float phasePrimary = dot(d, dirPrimary) / max(wavelength, 1.0) + time * speed;
                float wavePrimary = sin(phasePrimary);
                wavePrimary = sign(wavePrimary) * pow(abs(wavePrimary), max(exponent, 0.01));
                vec2 offset = perpPrimary * wavePrimary * strength;

                if (abs(strengthSecondary) > 0.0001) {
                    vec2 dirSecondary = vec2(cos(directionSecondary), -sin(directionSecondary));
                    vec2 perpSecondary = vec2(-dirSecondary.y, dirSecondary.x);
                    float phaseValueSecondary = dot(d, dirSecondary) / max(wavelengthSecondary, 1.0)
                        + time * speedSecondary + phaseSecondary;
                    float waveSecondary = sin(phaseValueSecondary);
                    waveSecondary = sign(waveSecondary) * pow(abs(waveSecondary), max(exponentSecondary, 0.01));
                    offset += perpSecondary * waveSecondary * strengthSecondary;
                }

                return sample(image, samplerTransform(image, d + offset));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile wave warp kernel")
        }
        return kernel
    }()

    private static let waterWavesKernel: CIKernel = {
        let source = """
            kernel vec4 waterWavesWarp(
                sampler image,
                sampler maskImage,
                sampler timeOffsetImage,
                float time,
                float width,
                float height,
                float maskWidth,
                float maskHeight,
                float maskScaleX,
                float maskScaleY,
                float timeOffsetWidth,
                float timeOffsetHeight,
                float timeOffsetScaleX,
                float timeOffsetScaleY,
                float directionX,
                float directionY,
                float scale,
                float speed,
                float exponent,
                float strength,
                float direction2X,
                float direction2Y,
                float scale2,
                float speed2,
                float exponent2,
                float offset2,
                float dualWaves,
                float useTimeOffset
            ) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));
                vec2 uv = d / size;
                vec2 maskSize = vec2(max(maskWidth, 1.0), max(maskHeight, 1.0));
                vec2 timeOffsetSize = vec2(max(timeOffsetWidth, 1.0), max(timeOffsetHeight, 1.0));
                vec2 maskCoord = uv * maskSize * vec2(maskScaleX, maskScaleY);
                vec2 timeOffsetCoord = uv * timeOffsetSize * vec2(timeOffsetScaleX, timeOffsetScaleY);
                vec4 maskSample = sample(maskImage, samplerTransform(maskImage, maskCoord));
                float mask = maskSample.r;

                float distance1 = time * speed + dot(uv, vec2(directionX, directionY)) * scale;

                float phaseOffset = 0.0;
                if (useTimeOffset > 0.5) {
                    phaseOffset = sample(timeOffsetImage, samplerTransform(timeOffsetImage, timeOffsetCoord)).r * 6.28318530718;
                    distance1 += phaseOffset;
                }

                float value1 = sin(distance1);
                float sign1 = sign(value1);
                value1 = pow(abs(value1), max(exponent, 0.01));

                float wave = value1 * sign1;
                if (dualWaves > 0.5) {
                    float distance2 = (time + offset2) * speed2 + dot(uv, vec2(direction2X, direction2Y)) * scale2;
                    if (useTimeOffset > 0.5) {
                        distance2 += phaseOffset;
                    }
                    float value2 = sin(distance2);
                    float sign2 = sign(value2);
                    value2 = pow(abs(value2), max(exponent2, 0.01));
                    wave *= value2 * sign2;
                }

                vec2 offsetDirection = vec2(directionY, -directionX);
                vec2 displaced = uv + offsetDirection * wave * (strength * strength) * mask;
                vec2 clampedUV = clamp(displaced, vec2(0.001, 0.001), vec2(0.999, 0.999));
                return sample(image, samplerTransform(image, clampedUV * size));
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile water waves kernel")
        }
        return kernel
    }()

    private static let shakeRuntimeKernel: CIKernel = {
        let source = """
            kernel vec4 shakeRuntimeWarp(
                sampler image,
                sampler flowMap,
                sampler timeOffsetImage,
                sampler maskImage,
                float time,
                float speed,
                float amp,
                float frictionX,
                float frictionY,
                float boundsMin,
                float boundsMax,
                float directionMode,
                float useTimeOffset,
                float useMask,
                float width,
                float height
            ) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));

                float phase = 0.0;
                if (useTimeOffset > 0.5) {
                    phase = sample(timeOffsetImage, samplerTransform(timeOffsetImage, d)).r * 6.28318530718;
                }

                vec2 flowColors = sample(flowMap, samplerTransform(flowMap, d)).rg;
                vec2 flowMask = (flowColors - vec2(0.498)) * 2.0;

                float t = speed * time + phase;
                float shaped = sin(fract(t / 6.28318530718) * 6.28318530718);
                shaped = shaped * 0.498 + 0.5;
                float base = step(0.0, cos(t));
                shaped = mix(1.0 - pow(max(0.0, 1.0 - shaped), max(frictionX, 0.01)), pow(clamp(shaped, 0.0, 1.0), max(frictionY, 0.01)), base);

                float boundsInv = 1.0 / max(0.0001, boundsMax - boundsMin);
                float offset = clamp((shaped - boundsMin) * boundsInv, 0.0, 1.0);

                if (directionMode < 0.5) {
                    offset = offset * 2.0 - 1.0;
                } else if (directionMode > 1.5) {
                    offset = offset - 1.0;
                }

                vec2 pixelOffset = offset * amp * amp * flowMask * size;
                vec2 warpedCoord = d + pixelOffset;
                vec4 warped = sample(image, samplerTransform(image, warpedCoord));

                if (useMask > 0.5) {
                    float mask = sample(maskImage, samplerTransform(maskImage, warpedCoord)).r;
                    vec4 original = sample(image, samplerTransform(image, d));
                    return mix(original, warped, clamp(mask, 0.0, 1.0));
                }

                return warped;
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile shake runtime kernel")
        }
        return kernel
    }()

    private static let thresholdKernel: CIColorKernel = {
        let source = """
            kernel vec4 thresholdKernel(__sample image, __sample noiseImage, float threshold, float noiseAmount, float noiseSmoothness) {
                float luminance = dot(image.rgb, vec3(0.11, 0.59, 0.3));
                float visible = step(threshold, luminance) * image.a;
                float noiseAlpha = mix(1.0, smoothstep(0.5 - noiseSmoothness, 0.5 + noiseSmoothness, noiseImage.r), clamp(noiseAmount, 0.0, 1.0));
                float alpha = visible * noiseAlpha;
                return vec4(alpha, alpha, alpha, alpha);
            }
            """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("Failed to compile threshold kernel")
        }
        return kernel
    }()

    private static let godRaysCast30Kernel: CIKernel = {
        let source = """
            kernel vec4 godRaysCast30(sampler image, float rayLength, float intensity, vec3 rayColor, float centerX, float centerY, float directionAngle, float radial, float width, float height) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));
                vec2 uv = d / size;

                vec2 direction;
                if (radial > 0.5) {
                    direction = vec2(centerX, centerY) - uv;
                } else {
                    float a = directionAngle;
                    direction = vec2(sin(a), cos(a)) * 0.5;
                }

                float dist = max(length(direction), 0.0001);
                direction /= dist;
                dist *= rayLength;

                vec2 sampleUV = uv + direction * dist;
                vec2 stepUV = direction * dist / 29.0;
                vec4 acc = vec4(0.0);

                for (int i = 0; i < 30; ++i) {
                    vec2 sampleCoord = sampleUV * size;
                    vec4 s = sample(image, samplerTransform(image, sampleCoord));
                    float w = float(i) / 29.0;
                    acc += s * w;
                    sampleUV -= stepUV;
                }

                vec3 rgb = acc.rgb * rayColor * (intensity * 0.1);
                float a = clamp(acc.a * (intensity * 0.1), 0.0, 1.0);
                return vec4(rgb, a);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile god rays cast30 kernel")
        }
        return kernel
    }()

    private static let godRaysCast50Kernel: CIKernel = {
        let source = """
            kernel vec4 godRaysCast50(sampler image, float rayLength, float intensity, vec3 rayColor, float centerX, float centerY, float directionAngle, float radial, float width, float height) {
                vec2 d = destCoord();
                vec2 size = vec2(max(width, 1.0), max(height, 1.0));
                vec2 uv = d / size;

                vec2 direction;
                if (radial > 0.5) {
                    direction = vec2(centerX, centerY) - uv;
                } else {
                    float a = directionAngle;
                    direction = vec2(sin(a), cos(a)) * 0.5;
                }

                float dist = max(length(direction), 0.0001);
                direction /= dist;
                dist *= rayLength;

                vec2 sampleUV = uv + direction * dist;
                vec2 stepUV = direction * dist / 49.0;
                vec4 acc = vec4(0.0);

                for (int i = 0; i < 50; ++i) {
                    vec2 sampleCoord = sampleUV * size;
                    vec4 s = sample(image, samplerTransform(image, sampleCoord));
                    float w = float(i) / 49.0;
                    acc += s * w;
                    sampleUV -= stepUV;
                }

                float sampleIntensity = 0.1 * (30.0 / 50.0);
                vec3 rgb = acc.rgb * rayColor * (intensity * sampleIntensity);
                float a = clamp(acc.a * (intensity * sampleIntensity), 0.0, 1.0);
                return vec4(rgb, a);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile god rays cast50 kernel")
        }
        return kernel
    }()

    private static let godRaysCombineAddKernel: CIColorKernel = {
        let source = """
            kernel vec4 godRaysCombineAdd(__sample rays, __sample baseImage) {
                float opacity = clamp(rays.a, 0.0, 1.0);
                vec3 added = min(baseImage.rgb + rays.rgb, vec3(1.0));
                vec3 mixed = mix(baseImage.rgb, added, opacity);
                float outAlpha = clamp(baseImage.a + rays.a, 0.0, 1.0);
                return vec4(mixed, outAlpha);
            }
            """
        guard let kernel = CIColorKernel(source: source) else {
            fatalError("Failed to compile god rays combine kernel")
        }
        return kernel
    }()

    private static let xrayMaskKernel: CIKernel = {
        let source = """
            kernel vec4 xrayMask(sampler revealAlpha, sampler blendShape, float multiply) {
                vec2 d = destCoord();
                float reveal = sample(revealAlpha, samplerTransform(revealAlpha, d)).a;
                vec4 shape = sample(blendShape, samplerTransform(blendShape, d));
                float blend = max(shape.r, shape.a);
                float alpha = clamp(reveal * blend * multiply, 0.0, 1.0);
                return vec4(alpha, alpha, alpha, alpha);
            }
            """
        guard let kernel = CIKernel(source: source) else {
            fatalError("Failed to compile xray mask kernel")
        }
        return kernel
    }()

    static func render(
        image: NSImage,
        baseMaskImage: NSImage?,
        effects: [SceneEffectInstance],
        copyBackground: Bool,
        sceneBackgroundColor: Color,
        targetSize: CGSize,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> NSImage {
        let rendered = renderCIImage(
            image: image,
            baseMaskImage: baseMaskImage,
            effects: effects,
            copyBackground: copyBackground,
            sceneBackgroundColor: sceneBackgroundColor,
            targetSize: targetSize,
            time: time,
            settings: settings)
        return nsImage(from: rendered, size: targetSize) ?? image
    }

    private static func applyShake(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let flowMap =
            effect.textureImage(at: 1).flatMap { ciImage(from: $0) }
            .map { resized($0, to: extent) }
            ?? CIImage(color: CIColor(red: 0.498, green: 0.498, blue: 0.0, alpha: 1.0))
                .cropped(to: extent)
        let timeOffsetImage =
            effect.textureImage(at: 2).flatMap { ciImage(from: $0) }
            .map { resized($0, to: extent) }
            ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        let maskImage =
            preparedMask(effect.textureImage(at: 3), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? clearImage(extent: extent)

        let amp = effect.double(
            ["amp", "amplitude", "strength", "shake"], fallback: 0.1, at: time,
            settings: settings)
        let speed = effect.double(
            ["speed", "frequency", "rate"], fallback: 1, at: time, settings: settings)
        let friction = effect.vector(["friction"], fallback: [1, 1], at: time, settings: settings)
        let bounds = effect.vector(["bounds"], fallback: [0, 1], at: time, settings: settings)
        let directionMode = effect.double(
            ["directionmode", "direction_mode", "direction"], fallback: 0, at: time,
            settings: settings)
        let useTimeOffset = effect.textureImage(at: 2) == nil ? Float(0) : Float(1)
        let useMask =
            effect.textureImage(at: 3) != nil || effect.primaryMaskImage != nil ? Float(1) : Float(0)

        guard
            let shaken = shakeRuntimeKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    let expansion = CGFloat(
                        max(1, extent.width * CGFloat(amp * amp), extent.height * CGFloat(amp * amp))
                            * 2)
                    return rect.insetBy(dx: -expansion, dy: -expansion)
                },
                arguments: [
                    image,
                    flowMap,
                    timeOffsetImage,
                    maskImage,
                    Float(time),
                    Float(speed),
                    Float(amp),
                    Float(max(0.01, friction.value(at: 0, fallback: 1))),
                    Float(max(0.01, friction.value(at: 1, fallback: 1))),
                    Float(bounds.value(at: 0, fallback: 0)),
                    Float(bounds.value(at: 1, fallback: 1)),
                    Float(directionMode.rounded()),
                    useTimeOffset,
                    useMask,
                    Float(extent.width),
                    Float(extent.height),
                ])?.cropped(to: extent)
        else {
            return image
        }

        return shaken
    }

    private static func applyPulse(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let speed = effect.double(["speed", "frequency"], fallback: 3, at: time, settings: settings)
        let phase = effect.double(["phase"], fallback: 0, at: time, settings: settings)
        let amount = effect.double(["amount", "strength"], fallback: 1, at: time, settings: settings)
        let power = max(0.01, effect.double(["power"], fallback: 1, at: time, settings: settings))
        let noiseAmount = effect.double(["noiseamount"], fallback: 0, at: time, settings: settings)
        let noiseSpeed = effect.double(["noisespeed"], fallback: 0.5, at: time, settings: settings)
        let bounds = effect.vector(["bounds"], fallback: [0, 1], at: time, settings: settings)
        let pulseInput = sin(time * speed + phase) * 0.5 + 0.5
        let thresholded = smoothstep(
            bounds.value(at: 0, fallback: 0), bounds.value(at: 1, fallback: 1), pulseInput)
        let noise = noiseAmount > 0 ? ((sin(time * noiseSpeed * 6) * 0.5 + 0.5) * noiseAmount) : 0
        let pulse = clamp(pow(max(0, thresholded * amount + noise), power), 0, 1)
        let maskImage =
            preparedMask(effect.textureImage(at: 2), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? CIImage(color: .white).cropped(to: extent)

        var current = image
        if effect.bool(["pulsecolor"], fallback: effect.hasValue(["tintlow", "tinthigh"])) {
            let tintLow = effect.vector(["tintlow", "colorlow"], fallback: [1, 1, 1], at: time, settings: settings)
            let tintHigh = effect.vector(["tinthigh", "colorhigh"], fallback: [1, 1, 1], at: time, settings: settings)
            let tintImage = CIImage(
                color: CIColor(
                    red: CGFloat(clamp(mix(tintLow.value(at: 0, fallback: 1), tintHigh.value(at: 0, fallback: 1), pulse), 0, 1)),
                    green: CGFloat(clamp(mix(tintLow.value(at: 1, fallback: 1), tintHigh.value(at: 1, fallback: 1), pulse), 0, 1)),
                    blue: CGFloat(clamp(mix(tintLow.value(at: 2, fallback: 1), tintHigh.value(at: 2, fallback: 1), pulse), 0, 1)),
                    alpha: CGFloat(pulse))
            )
            .cropped(to: extent)
            current =
                blendApplyKernel.apply(
                    extent: extent,
                    arguments: [current, tintImage, maskImage, Float(6), Float(1), Float(1), Float(0)]
                )?.cropped(to: extent) ?? current
        }

        if effect.bool(["pulsealpha"], fallback: false) {
            let alphaPulsed = multiplyAlpha(current, alpha: pulse).cropped(to: extent)
            current = blendWithMask(input: alphaPulsed, background: current, mask: maskImage)?
                .cropped(to: extent) ?? alphaPulsed
        }

        return current
    }

    private static func applyBlend(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        guard let blendImage = effect.textureImage(at: 1),
            let blendCIImage = ciImage(from: blendImage)
        else {
            return image
        }

        var source = resized(blendCIImage, to: extent)
        let alpha = clamp(
            effect.double(
                ["alphamultiply", "alpha", "opacity"], fallback: 1, at: time, settings: settings)
                * effect.double(["multiply"], fallback: 1, at: time, settings: settings),
            0,
            1)
        if alpha < 0.999 {
            source = multiplyAlpha(source, alpha: alpha)
        }

        if let mask = preparedMask(effect.primaryMaskImage, extent: extent),
            let masked = blendWithMask(input: source, background: image, mask: mask)
        {
            return masked.cropped(to: extent)
        }

        let blendMode = Int(
            effect.double(["blendmode"], fallback: 0, at: time, settings: settings).rounded())
        let filterName: String
        switch blendMode {
        case 6, 11:
            filterName = "CIScreenBlendMode"
        case 21, 31:
            filterName = "CIAdditionCompositing"
        case 28:
            filterName = "CIMultiplyBlendMode"
        default:
            filterName = "CISourceOverCompositing"
        }

        return filterOutput(
            named: filterName,
            parameters: [
                kCIInputImageKey: source,
                kCIInputBackgroundImageKey: image,
            ])?.cropped(to: extent) ?? image
    }

    // MARK: - Flow map (waterflow) effect
    // Implements the WallpaperEngine waterflow.frag/vert technique:
    //   g_Texture0 = source image, g_Texture1 = flow map, g_Texture2 = phase offset
    private static func applyWaterFlow(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let speed = effect.double(["speed"], fallback: 1.0, at: time, settings: settings)
        let strength = effect.double(["strength"], fallback: 1.0, at: time, settings: settings)
        let phaseScale = effect.double(["phasescale"], fallback: 2.0, at: time, settings: settings)

        // g_Texture1 = flow map (rg encodes direction)
        guard let flowMapImage = effect.textureImage(at: 1) else {
            return image
        }
        let flowMapCIImage =
            ciImage(from: flowMapImage).flatMap { resized($0, to: extent) }
            ?? CIImage(color: CIColor(red: 0.498, green: 0.498, blue: 0, alpha: 1)).cropped(
                to: extent)

        // g_Texture2 = phase offset map (optional — falls back to a uniform 0.5)
        let phaseMapCIImage: CIImage
        if let phaseImage = effect.textureImage(at: 2), let ci = ciImage(from: phaseImage) {
            phaseMapCIImage = resized(ci, to: extent)
        } else {
            phaseMapCIImage = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
                .cropped(to: extent)
        }

        let maxDisplace = Float(max(extent.width, extent.height) * strength * 0.1)
        guard
            let warped = waterFlowKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -CGFloat(maxDisplace) * 2, dy: -CGFloat(maxDisplace) * 2)
                },
                arguments: [
                    image,
                    flowMapCIImage,
                    phaseMapCIImage,
                    Float(time),
                    Float(speed),
                    Float(strength),
                    Float(phaseScale),
                    Float(extent.width),
                    Float(extent.height),
                ])?.cropped(to: extent)
        else {
            return image
        }

        // The flow mask image is NOT a layer mask; no blendWithMask here.
        return warped
    }

    private static func applyWater(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let lowerSource = effect.source.lowercased()
        if lowerSource.contains("waterwaves") {
            return applyWaterWaves(to: image, effect: effect, time: time, settings: settings)
        }
        if lowerSource.contains("waterripple") || effect.textureImage(at: 2) != nil {
            return applyWaterRipple(to: image, effect: effect, time: time, settings: settings)
        }
        return applyProceduralWater(
            to: image,
            effect: effect,
            time: time,
            settings: settings)
    }

    private static func applyWaterRipple(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let textureScale = max(
            0.01, effect.double(["scale"], fallback: 1, at: time, settings: settings))
        let ratio = max(0.01, effect.double(["ratio"], fallback: 1, at: time, settings: settings))
        let animationSpeed = effect.double(
            ["animationspeed", "speed"], fallback: 0.15, at: time, settings: settings)
        let scrollSpeed = effect.double(["scrollspeed"], fallback: 0, at: time, settings: settings)
        let direction = effect.double(
            ["scrolldirection", "direction"], fallback: 0, at: time, settings: settings)
        let strength = effect.double(
            ["ripplestrength", "strength"], fallback: 0.02, at: time, settings: settings)
        let aspect = max(0.01, extent.width / max(extent.height, 1))
        let animationOffset = time * pow(animationSpeed, 2)
        let scrollOffset = CGPoint(
            x: -sin(direction) * pow(scrollSpeed, 2) * time,
            y: cos(direction) * pow(scrollSpeed, 2) * time)
        let primaryTranslation = CGPoint(
            x: (animationOffset + scrollOffset.x) * extent.width,
            y: (animationOffset + scrollOffset.y) * extent.height)
        let secondaryTranslation = CGPoint(
            x: (-animationOffset + scrollOffset.x) * extent.width,
            y: (-animationOffset + scrollOffset.y) * extent.height)
        let primaryScale = CGSize(width: textureScale * aspect, height: textureScale * ratio)
        let secondaryScale = CGSize(
            width: primaryScale.width * 1.333, height: primaryScale.height * 1.333)

        guard
            let normalMapPrimary = tiledTexture(
                effect.textureImage(at: 2),
                extent: extent,
                scale: primaryScale,
                translation: primaryTranslation),
            let normalMapSecondary = tiledTexture(
                effect.textureImage(at: 2),
                extent: extent,
                scale: secondaryScale,
                translation: secondaryTranslation)
        else {
            return applyProceduralWater(
                to: image,
                effect: effect,
                time: time,
                settings: settings)
        }

        let maskImage =
            preparedMask(effect.textureImage(at: 1), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? CIImage(color: .white).cropped(to: extent)
        let displacementX = Float(extent.width * pow(strength, 2))
        let displacementY = Float(extent.height * pow(strength, 2))
        guard
            let distorted = maskedDualWaterRippleKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(
                        dx: -CGFloat(abs(displacementX) * 2), dy: -CGFloat(abs(displacementY) * 2))
                },
                arguments: [
                    image, maskImage, normalMapPrimary, normalMapSecondary, displacementX,
                    displacementY,
                ])?.cropped(to: extent)
        else {
            return image
        }

        return distorted
    }

    private static func applyWaterWaves(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let primaryDirection = shaderDirectionVector(
            angle: effect.double(["direction"], fallback: 0, at: time, settings: settings))
        let primaryScale = min(
            max(effect.double(["scale"], fallback: 200, at: time, settings: settings) / 10, 0.1),
            1000)
        let primarySpeed = effect.double(["speed"], fallback: 5, at: time, settings: settings)
        let primaryExponent = effect.double(["exponent"], fallback: 1, at: time, settings: settings)
        let primaryStrengthRaw = effect.double(
            ["strength"], fallback: 0.1, at: time, settings: settings)
        // Wallpaper Engine exposes strength in [0.01, 1]; clamp out-of-range workshop values.
        let primaryStrength = min(max(primaryStrengthRaw, 0), 1)

        let hasDualWaves = effect.hasValue([
            "direction2", "speed2", "scale2", "exponent2", "offset2",
        ])
        let secondaryDirection = shaderDirectionVector(
            angle: effect.double(["direction2"], fallback: 0, at: time, settings: settings))
        let secondaryScale = min(
            max(effect.double(["scale2"], fallback: 66, at: time, settings: settings) / 10, 0.1),
            1000)
        let secondarySpeed = effect.double(["speed2"], fallback: 3, at: time, settings: settings)
        let secondaryExponent = effect.double(
            ["exponent2"], fallback: primaryExponent, at: time, settings: settings)
        let secondaryOffset = effect.double(["offset2"], fallback: 0, at: time, settings: settings)
        let maskImage =
            effect.textureImage(at: 1).flatMap { ciImage(from: $0) }
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? clearImage(extent: extent)
        let hasWaterwavesMask = effect.textureImage(at: 1) != nil || effect.primaryMaskImage != nil
        let maskMetadata = effect.textureResolution(at: 1)
        let timeOffsetImage =
            effect.textureImage(at: 2).flatMap { ciImage(from: $0) }
            ?? CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: extent)
        let timeOffsetMetadata = effect.textureResolution(at: 2)
        let timeValue = Float(time)
        let extentWidthValue = Float(extent.width)
        let extentHeightValue = Float(extent.height)
        let maskWidthValue = Float(maskImage.extent.width)
        let maskHeightValue = Float(maskImage.extent.height)
        let maskScaleXValue = Float(maskMetadata?.uvScale.width ?? 1)
        let maskScaleYValue = Float(maskMetadata?.uvScale.height ?? 1)
        let timeOffsetWidthValue = Float(timeOffsetImage.extent.width)
        let timeOffsetHeightValue = Float(timeOffsetImage.extent.height)
        let timeOffsetScaleXValue = Float(timeOffsetMetadata?.uvScale.width ?? 1)
        let timeOffsetScaleYValue = Float(timeOffsetMetadata?.uvScale.height ?? 1)
        let primaryDirectionXValue = Float(primaryDirection.x)
        let primaryDirectionYValue = Float(primaryDirection.y)
        let primaryScaleValue = Float(primaryScale)
        let primarySpeedValue = Float(primarySpeed)
        let primaryExponentValue = Float(primaryExponent)
        let primaryStrengthValue = Float(primaryStrength)
        let secondaryDirectionXValue = Float(secondaryDirection.x)
        let secondaryDirectionYValue = Float(secondaryDirection.y)
        let secondaryScaleValue = Float(secondaryScale)
        let secondarySpeedValue = Float(secondarySpeed)
        let secondaryExponentValue = Float(secondaryExponent)
        let secondaryOffsetValue = Float(secondaryOffset)
        let dualWavesValue = hasDualWaves ? Float(1) : Float(0)
        let useTimeOffsetValue = effect.textureImage(at: 2) != nil ? Float(1) : Float(0)
        let displacement = CGFloat(max(extent.width, extent.height) * pow(primaryStrength, 2) * 2)
        let waterWavesArguments: [Any] = [
            image,
            maskImage,
            timeOffsetImage,
            timeValue,
            extentWidthValue,
            extentHeightValue,
            maskWidthValue,
            maskHeightValue,
            maskScaleXValue,
            maskScaleYValue,
            timeOffsetWidthValue,
            timeOffsetHeightValue,
            timeOffsetScaleXValue,
            timeOffsetScaleYValue,
            primaryDirectionXValue,
            primaryDirectionYValue,
            primaryScaleValue,
            primarySpeedValue,
            primaryExponentValue,
            primaryStrengthValue,
            secondaryDirectionXValue,
            secondaryDirectionYValue,
            secondaryScaleValue,
            secondarySpeedValue,
            secondaryExponentValue,
            secondaryOffsetValue,
            dualWavesValue,
            useTimeOffsetValue,
        ]

        guard
            let distortedImage = waterWavesKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    return rect.insetBy(dx: -displacement, dy: -displacement)
                },
                arguments: waterWavesArguments)
        else {
            return image
        }

        if !hasWaterwavesMask {
            return image
        }

        return distortedImage.cropped(to: extent)
    }

    private static func applyProceduralWater(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let extentLength = max(extent.width, extent.height)
        let primaryScale = max(
            1, effect.double(["scale"], fallback: 12, at: time, settings: settings))
        let primaryDirection = effect.double(
            ["direction", "scrolldirection"], fallback: 0, at: time, settings: settings)
        let primarySpeed = effect.double(
            ["speed", "animationspeed"], fallback: 1.2, at: time, settings: settings)
        let primaryStrength = effect.double(
            ["strength", "ripplestrength"], fallback: 0.12, at: time, settings: settings)
        let primaryExponent = effect.double(["exponent"], fallback: 1, at: time, settings: settings)
        let wavelength = Float(max(8, extentLength / primaryScale))
        let amplitude = Float(extentLength * primaryStrength * 0.028)

        let dualWave =
            effect.double(
                ["dualwaves", "dualwave", "secondwave"], fallback: 0, at: time, settings: settings)
            > 0.5
        let secondaryDirection = effect.double(
            ["direction2", "directionsecondary"], fallback: primaryDirection + (.pi / 2), at: time,
            settings: settings)
        let secondaryScale = max(
            1,
            effect.double(
                ["scale2", "scalesecondary"], fallback: primaryScale * 0.7, at: time,
                settings: settings))
        let secondarySpeed = effect.double(
            ["speed2", "speedsecondary"], fallback: primarySpeed * 0.85, at: time,
            settings: settings)
        let secondaryStrengthValue =
            dualWave
            ? effect.double(
                ["strength2", "strengthsecondary"], fallback: primaryStrength * 0.55, at: time,
                settings: settings)
            : 0
        let secondaryAmplitude = Float(extentLength * secondaryStrengthValue * 0.022)
        let secondaryExponent = effect.double(
            ["exponent2", "exponentsecondary"], fallback: primaryExponent, at: time,
            settings: settings)
        let secondaryPhase = effect.double(
            ["offset2", "offset", "timingoffset"], fallback: .pi / 2, at: time, settings: settings)

        guard
            let distorted = waveWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    let expansion = CGFloat(max(abs(amplitude), abs(secondaryAmplitude)) * 2.5)
                    return rect.insetBy(dx: -expansion, dy: -expansion)
                },
                arguments: [
                    image,
                    Float(time),
                    Float(primaryDirection),
                    wavelength,
                    Float(primarySpeed),
                    amplitude,
                    Float(primaryExponent),
                    Float(secondaryDirection),
                    Float(max(8, extentLength / secondaryScale)),
                    Float(secondarySpeed),
                    secondaryAmplitude,
                    Float(secondaryExponent),
                    Float(secondaryPhase),
                ])?.cropped(to: extent)
        else {
            return image
        }

        if let mask = preparedMask(effect.primaryMaskImage, extent: extent) {
            return blendWithMask(input: distorted, background: image, mask: mask) ?? distorted
        }
        return distorted
    }

    private static func applyFoliage(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let strength = effect.double(
            ["strength", "amount"], fallback: 0.4, at: time, settings: settings)
        let noiseScale = effect.double(
            ["scale", "noisescale"], fallback: 0.05, at: time, settings: settings)
        let ratio = effect.double(["ratio"], fallback: 0.3, at: time, settings: settings)
        let speed = effect.double(
            ["speeduv", "speed"], fallback: 5, at: time, settings: settings)
        let effectiveSpeed = speed * 3
        let phase = effect.double(["phase"], fallback: 0.5, at: time, settings: settings)
        let power = effect.double(["power"], fallback: 1, at: time, settings: settings)
        let direction = effect.double(
            ["scrolldirection", "direction"], fallback: 0, at: time, settings: settings)

        // Match WE shader intent (strength^2 driven).
        let baseAmount = max(extent.width, extent.height) * strength * strength * 0.005
        let amount = baseAmount
        let amountX = Float(cos(direction) * amount)
        let amountY = Float(sin(direction) * amount * ratio)
        let noiseImage: CIImage
        if let authoredNoise = effect.textureImage(at: 2) {
            let baseScale = max(0.005, abs(noiseScale))
            let noiseAspect = max(0.01, ratio)
            let noiseTranslation = CGPoint(
                x: time * effectiveSpeed * 16, y: time * effectiveSpeed * 9)
            // Convert texture-pixel scale to screen-UV scale so small authored noise textures
            // do not become overly high-frequency on large output frames.
            let noiseSize = authoredNoise.size
            let normalizedScale = CGSize(
                width: baseScale * max(0.0001, noiseSize.width / max(extent.width, 1)),
                height: baseScale * noiseAspect
                    * max(0.0001, noiseSize.height / max(extent.height, 1))
            )
            noiseImage =
                tiledTexture(
                    authoredNoise,
                    extent: extent,
                    scale: normalizedScale,
                    translation: noiseTranslation
                ) ?? proceduralNoise(extent: extent, translation: noiseTranslation)
        } else {
            let baseScale = max(0.005, abs(noiseScale))
            let noiseAspect = max(0.01, ratio)
            let noiseTranslation = CGPoint(
                x: time * effectiveSpeed * 16, y: time * effectiveSpeed * 9)
            let procedural = smoothedProceduralNoise(extent: extent)
            noiseImage =
                tiledTexture(
                    procedural,
                    extent: extent,
                    scale: CGSize(width: baseScale, height: baseScale * noiseAspect),
                    translation: noiseTranslation
                ) ?? procedural
        }

        guard
            let warped = foliageWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -abs(CGFloat(amountX)) * 2, dy: -abs(CGFloat(amountY)) * 2)
                },
                arguments: [
                    image,
                    noiseImage,
                    Float(time),
                    amountX,
                    amountY,
                    Float(effectiveSpeed),
                    Float(phase),
                    Float(power),
                ])?.cropped(to: extent)
        else {
            return image
        }

        let foliageMask =
            preparedMask(effect.textureImage(at: 1), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)

        if let mask = foliageMask {
            logEffectOnce(
                effect,
                message: String(
                    format:
                        "foliage params strength=%.3f speed=%.3f scale=%.4f ratio=%.3f dir=%.3f amount=(%.4f, %.4f) maxPx=%.3f mask=on",
                    strength,
                    speed,
                    noiseScale,
                    ratio,
                    direction,
                    Double(amountX),
                    Double(amountY),
                    Double(max(abs(amountX), abs(amountY)))))
            return blendWithMask(input: warped, background: image, mask: mask) ?? warped
        }

        logEffectOnce(
            effect,
            message: String(
                format:
                    "foliage params strength=%.3f speed=%.3f scale=%.4f ratio=%.3f dir=%.3f amount=(%.4f, %.4f) maxPx=%.3f mask=off",
                strength,
                speed,
                noiseScale,
                ratio,
                direction,
                Double(amountX),
                Double(amountY),
                Double(max(abs(amountX), abs(amountY)))))
        return warped
    }

    private static func applyBlur(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let radius = max(
            0.25,
            effect.double(
                ["radius", "sigma", "blur", "strength", "amount"], fallback: 6, at: time,
                settings: settings))
        let opacity = clamp(
            effect.double(["opacity", "alpha", "multiply"], fallback: 1, at: time, settings: settings),
            0,
            1)

        guard
            let blurred = filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputRadiusKey: radius,
                ])?.cropped(to: extent)
        else {
            return image
        }

        let mask =
            preparedMask(effect.textureImage(at: 1), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
        if let mask {
            let masked = blendWithMask(input: blurred, background: image, mask: mask) ?? blurred
            guard opacity < 0.999 else { return masked.cropped(to: extent) }
            let opacityMask = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: opacity))
                .cropped(to: extent)
            return blendWithMask(input: masked, background: image, mask: opacityMask)?
                .cropped(to: extent) ?? masked
        }

        guard opacity < 0.999 else { return blurred }
        let opacityMask = CIImage(color: CIColor(red: 1, green: 1, blue: 1, alpha: opacity))
            .cropped(to: extent)
        return blendWithMask(input: blurred, background: image, mask: opacityMask)?.cropped(to: extent)
            ?? blurred
    }

    private static func applyTint(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let colorVec = effect.vector(
            ["color", "tint", "tinthigh", "tintcolor"], fallback: [1, 0, 0], at: time,
            settings: settings)
        let divisor: Double = colorVec.prefix(3).contains { $0 > 1 } ? 255 : 1
        let r = clamp(colorVec.value(at: 0, fallback: 1) / divisor, 0, 1)
        let g = clamp(colorVec.value(at: 1, fallback: 0) / divisor, 0, 1)
        let b = clamp(colorVec.value(at: 2, fallback: 0) / divisor, 0, 1)
        let opacity = clamp(
            effect.double(["opacity", "amount", "strength", "alpha"], fallback: 1, at: time, settings: settings),
            0,
            1)

        let mask =
            preparedMask(effect.textureImage(at: 1), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)
            ?? CIImage(color: .white).cropped(to: extent)
        let blendMode = Int(
            effect.double(["blendmode"], fallback: 30, at: time, settings: settings).rounded())

        return tintApplyKernel.apply(
            extent: extent,
            arguments: [
                image,
                mask,
                CIVector(x: r, y: g, z: b),
                Float(opacity),
                Float(blendMode),
            ])?.cropped(to: extent) ?? image
    }

    private static func applyVHS(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let noiseAlpha = effect.double(
            ["noisealpha", "noise", "grain"], fallback: 0.08, at: time, settings: settings)
        let saturation = effect.double(["saturation"], fallback: 0.85, at: time, settings: settings)
        let contrast = effect.double(["contrast"], fallback: 1.08, at: time, settings: settings)

        let graded =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputSaturationKey: saturation,
                    kCIInputContrastKey: contrast,
                    kCIInputBrightnessKey: -0.01,
                ])?.cropped(to: extent) ?? image

        guard noiseAlpha > 0.001 else { return graded }
        let noise = proceduralNoise(
            extent: extent, translation: CGPoint(x: time * 34, y: time * 21))
        let noiseOverlay = multiplyAlpha(noise, alpha: min(0.25, noiseAlpha))
        return filterOutput(
            named: "CISoftLightBlendMode",
            parameters: [
                kCIInputImageKey: noiseOverlay,
                kCIInputBackgroundImageKey: graded,
            ])?.cropped(to: extent) ?? graded
    }

    private static func applyFilmGrain(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let amount = clamp(
            effect.double(
                ["amount", "strength", "intensity", "noisealpha", "grain"], fallback: 0.12,
                at: time, settings: settings) * settings.overlayStrength,
            0,
            0.6)
        guard amount > 0.001 else { return image }

        let scale = max(0.25, effect.double(["scale", "size"], fallback: 1, at: time, settings: settings))
        let noise = proceduralNoise(
            extent: extent,
            translation: CGPoint(x: time * 41 * scale, y: time * 29 * scale))
        let monochrome =
            filterOutput(
                named: "CIColorControls",
                parameters: [
                    kCIInputImageKey: noise,
                    kCIInputSaturationKey: 0,
                    kCIInputContrastKey: 1.8,
                    kCIInputBrightnessKey: -0.08,
                ])?.cropped(to: extent) ?? noise
        let overlay = multiplyAlpha(monochrome, alpha: amount)
        return filterOutput(
            named: "CISoftLightBlendMode",
            parameters: [
                kCIInputImageKey: overlay,
                kCIInputBackgroundImageKey: image,
            ])?.cropped(to: extent) ?? image
    }

    private static func applyShine(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let radius = max(
            1,
            effect.double(
                ["radius", "size", "blurradius"], fallback: 8, at: time, settings: settings))
        let strength = clamp(
            effect.double(
                ["strength", "intensity", "amount"], fallback: 0.4, at: time, settings: settings)
                * settings.overlayStrength,
            0,
            2)
        guard strength > 0.005 else { return image }

        guard
            let blurred = filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: image,
                    kCIInputRadiusKey: radius,
                ])?.cropped(to: extent)
        else {
            return image
        }

        let scaled = colorized(
            blurred, red: strength * 0.5, green: strength * 0.5, blue: strength * 0.5)
        return filterOutput(
            named: "CIScreenBlendMode",
            parameters: [
                kCIInputImageKey: scaled,
                kCIInputBackgroundImageKey: image,
            ])?.cropped(to: extent) ?? image
    }

    private static func applyChromaticAberration(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        if effect.source.lowercased().contains("tone_mapping")
            || effect.source.lowercased().contains("hue_shift")
            || effect.source.lowercased().contains("psyhue")
            || effect.source.lowercased().contains("color_grading")
        {
            let saturation = effect.double(["saturation", "lumasaturation"], fallback: 1, at: time, settings: settings)
            let brightness = effect.double(["brightness", "exposure"], fallback: 1, at: time, settings: settings) - 1
            let contrast = effect.double(["contrast", "whiteadjustment"], fallback: 1, at: time, settings: settings)
            let hue = effect.double(["hue", "hueshift"], fallback: 0, at: time, settings: settings)
            let adjusted =
                filterOutput(
                    named: "CIColorControls",
                    parameters: [
                        kCIInputImageKey: image,
                        kCIInputSaturationKey: saturation,
                        kCIInputBrightnessKey: brightness,
                        kCIInputContrastKey: max(0.05, contrast),
                    ])?.cropped(to: extent) ?? image
            guard abs(hue) > 0.001 else { return adjusted }
            return filterOutput(
                named: "CIHueAdjust",
                parameters: [
                    kCIInputImageKey: adjusted,
                    kCIInputAngleKey: hue,
                ])?.cropped(to: extent) ?? adjusted
        }

        let direction = effect.vector(["direction", "offset"], fallback: [1, 0], at: time, settings: settings)
        let amount = max(
            0,
            effect.double(["amount", "strength", "scale"], fallback: 2, at: time, settings: settings))
        guard amount > 0.1 else { return image }

        let dx = CGFloat(direction.value(at: 0, fallback: 1)) * amount
        let dy = CGFloat(direction.value(at: 1, fallback: 0)) * amount
        let red = channel(image, red: 1, green: 0, blue: 0)
            .transformed(by: CGAffineTransform(translationX: dx, y: dy))
        let green = channel(image, red: 0, green: 1, blue: 0)
        let blue = channel(image, red: 0, green: 0, blue: 1)
            .transformed(by: CGAffineTransform(translationX: -dx, y: -dy))
        let rg = filterOutput(
            named: "CIAdditionCompositing",
            parameters: [
                kCIInputImageKey: red,
                kCIInputBackgroundImageKey: green,
            ])?.cropped(to: extent) ?? green
        return filterOutput(
            named: "CIAdditionCompositing",
            parameters: [
                kCIInputImageKey: blue,
                kCIInputBackgroundImageKey: rg,
            ])?.cropped(to: extent) ?? image
    }

    private static func applyLocalContrast(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let amount = max(
            0,
            effect.double(
                ["amount", "strength", "contrast"], fallback: 1, at: time, settings: settings))
        guard amount > 0.001 else { return image }

        let radius = max(
            1,
            effect.double(
                ["radius", "blur", "scale"], fallback: min(extent.width, extent.height) * 0.08,
                at: time,
                settings: settings))
        return filterOutput(
            named: "CIUnsharpMask",
            parameters: [
                kCIInputImageKey: image,
                kCIInputRadiusKey: radius,
                kCIInputIntensityKey: amount,
            ])?.cropped(to: extent) ?? image
    }

    private static func logEffectOnce(_ effect: SceneEffectInstance, message: String) {
        runtimeLogLock.lock()
        if runtimeLoggedPassKeys.contains(effect.cacheKey) {
            runtimeLogLock.unlock()
            return
        }
        runtimeLoggedPassKeys.insert(effect.cacheKey)
        runtimeLogLock.unlock()
        print("[ScenePlayer][INFO][ShaderRuntime] effect \(effect.source): \(message)")
    }

    // MARK: - Iris (automatic eye movement) effect
    // Matches the math in iris.vert exactly:
    //   Uses floor(time*speed) to pick two random look-targets per saccade
    //   and smoothly blends between them based on frac(time*speed) ^ roughness.
    //   An additional sin/cos wobble scaled by noiseAmount is added on top.
    private static func applyIris(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent

        let speed = effect.double(["speed"], fallback: 1.0, at: time, settings: settings)
        let rough = max(0.01, effect.double(["rough"], fallback: 0.2, at: time, settings: settings))
        let noiseAmount = effect.double(
            ["noiseamount"], fallback: 0.5, at: time, settings: settings)
        let phase = effect.double(["phase"], fallback: 0.0, at: time, settings: settings)
        let scalePt = effect.vector(["scale"], fallback: [1, 1], at: time, settings: settings)
        let scaleX = scalePt.value(at: 0, fallback: 1.0)
        let scaleY = scalePt.value(at: 1, fallback: scaleX)

        // --- Replicate iris.vert saccade math ---
        let t = time * speed + phase
        let lowDt = floor(t)
        let fracT = t - lowDt

        // Saccade end-points  (matching the vec4/vec2 sin calls in iris.vert)
        let m2x = sin(1.9 * lowDt)
        let m2y = sin(1.9 * (lowDt + 1))
        let m4_0 = sin(2.5 * lowDt + 1)
        let m4_1 = sin(2.5 * lowDt + 2)
        let m4_2 = sin(2.5 * (lowDt + 1) + 1)
        let m4_3 = sin(2.5 * (lowDt + 1) + 2)

        let moveStartX = m2x + m4_0
        let moveStartY = m2x + m4_1
        let moveEndX = m2y + m4_2
        let moveEndY = m2y + m4_3

        // Smooth interpolation: smoothstep(1 - rough, 1, cos(frac*pi) * -0.5 + 0.5)
        let cosVal = cos(fracT * .pi) * -0.5 + 0.5
        let lo = max(0, 1.0 - rough)
        let blend = max(0, min(1, (cosVal - lo) / max(1e-6, 1.0 - lo)))
        let blend3 = blend * blend * (3 - 2 * blend)  // smoothstep

        var daX = moveStartX + (moveEndX - moveStartX) * blend3
        var daY = moveStartY + (moveEndY - moveStartY) * blend3

        // Additional sin/cos wobble
        daX += sin(t) * noiseAmount
        daY += cos(t) * noiseAmount

        // Scale and convert to pixel-space offset  (g_Scale * 0.001 in iris.vert)
        let offsetX = Float(daX * scaleX * 0.001 * Double(extent.width))
        let offsetY = Float(daY * scaleY * 0.001 * Double(extent.height))

        let maxOff = CGFloat(max(abs(offsetX), abs(offsetY))) * 2
        let maskImage =
            preparedMask(effect.textureImage(at: 1), extent: extent)
            ?? preparedMask(effect.primaryMaskImage, extent: extent)

        if let maskImage,
            let maskedWarp = irisMaskedWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in rect.insetBy(dx: -maxOff, dy: -maxOff) },
                arguments: [image, maskImage, offsetX, offsetY])?.cropped(to: extent)
        {
            return maskedWarp
        }

        guard
            let warped = irisWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in rect.insetBy(dx: -maxOff, dy: -maxOff) },
                arguments: [image, offsetX, offsetY])?.cropped(to: extent)
        else {
            return image
        }

        return warped
    }

    private static func applyRefraction(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let scale = effect.vector(["scale"], fallback: [1, 1], at: time, settings: settings)
        let strength = effect.double(["strength"], fallback: 0.08, at: time, settings: settings)
        let textureScale = CGSize(
            width: max(0.01, scale.value(at: 0, fallback: 1)),
            height: max(0.01, scale.value(at: 1, fallback: scale.value(at: 0, fallback: 1))))

        guard
            let normalMap = tiledTexture(
                effect.textureImage(at: 1),
                extent: extent,
                scale: textureScale,
                translation: .zero)
        else {
            return image
        }

        let signedStrength = Float(strength >= 0 ? 1 : -1)
        let extentLength = Double(max(extent.width, extent.height))
        let strengthMagnitude = pow(abs(strength), 2) * 0.9
        let displacement = Float(extentLength * strengthMagnitude) * signedStrength
        guard
            let distorted = waterWarpKernel.apply(
                extent: extent,
                roiCallback: { _, rect in
                    rect.insetBy(
                        dx: -CGFloat(abs(displacement) * 2), dy: -CGFloat(abs(displacement) * 2))
                },
                arguments: [image, normalMap, displacement])?.cropped(to: extent)
        else {
            return image
        }

        if let mask = preparedMask(effect.primaryMaskImage, extent: extent) {
            return blendWithMask(input: distorted, background: image, mask: mask) ?? distorted
        }
        return distorted
    }

    private static func applyXRay(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        guard let sourceImage = effect.textureImage(at: 1),
            let sourceCIImage = ciImage(from: sourceImage)
        else {
            return image
        }

        let pointerScale = max(
            0.01,
            effect.double(
                ["pointerscale", "ui_editor_particle_element_exponent"],
                fallback: 5,
                at: time,
                settings: settings))
        let size = clamp(
            effect.double(["size", "radius"], fallback: 0.5 / pointerScale, at: time, settings: settings), 0,
            1)
        guard size > 0.001 else { return image }

        let pointer = normalizedPointerPosition(referenceFrame: activePointerReferenceFrame())
        let center = CGPoint(
            x: extent.minX + ((pointer.x + 1) * 0.5 * extent.width),
            y: extent.minY + ((pointer.y + 1) * 0.5 * extent.height))
        let radius = max(10, max(extent.width, extent.height) * size * 0.5)
        let edgeSoftness = clamp(
            effect.double(
                ["softness", "edge", "smooth"], fallback: 0.18, at: time, settings: settings),
            0.04,
            0.45)
        let multiply = max(
            0,
            effect.double(
                ["multiply", "ui_editor_properties_multiply", "strength", "opacity"],
                fallback: 1,
                at: time,
                settings: settings))
        let source = resized(sourceCIImage, to: extent)
        let revealAlpha = alphaMaskImage(from: source)
        let blendShape = xrayBlendShape(
            extent: extent,
            center: center,
            radius: radius,
            edgeSoftness: edgeSoftness,
            blendImage: effect.textureImage(at: 2))
        guard
            var mask = xrayMaskKernel.apply(
                extent: extent,
                roiCallback: { _, rect in rect },
                arguments: [revealAlpha, blendShape, Float(multiply)])?.cropped(to: extent)
        else {
            return image
        }

        if let opacityMask = preparedMask(effect.primaryMaskImage, extent: extent),
            let combinedMask = filterOutput(
                named: "CIMultiplyCompositing",
                parameters: [
                    kCIInputImageKey: mask,
                    kCIInputBackgroundImageKey: opacityMask,
                ])
        {
            mask = combinedMask.cropped(to: extent)
        }

        return blendWithMask(input: source, background: image, mask: mask)?.cropped(to: extent)
            ?? image
    }

    private static func applyGodRays(
        to image: CIImage,
        effect: SceneEffectInstance,
        time: TimeInterval,
        settings: SceneRenderDebugSettings
    ) -> CIImage {
        let extent = image.extent
        let halfExtent = CGRect(
            x: 0,
            y: 0,
            width: max(1, floor(extent.width * 0.5)),
            height: max(1, floor(extent.height * 0.5)))
        let halfSource = resized(image, to: halfExtent)

        let maskImage = preparedMask(effect.primaryMaskImage, extent: halfExtent)
        let noiseScale = max(
            0.01,
            effect.double(["noisescale"], fallback: 3, at: time, settings: settings))
        let noiseSpeed = effect.double(
            ["noisespeed"], fallback: 0.15, at: time, settings: settings)

        let authoredNoise = preparedMask(effect.textureImage(at: 2), extent: halfExtent)
        let noise =
            (authoredNoise != nil
                ? tiledTexture(
                    authoredNoise!,
                    extent: halfExtent,
                    scale: CGSize(width: noiseScale, height: noiseScale),
                    translation: CGPoint(x: time * noiseSpeed * 180, y: time * noiseSpeed * 120))
                : nil)
            ?? smoothedProceduralNoise(extent: halfExtent)

        let threshold = Float(
            effect.double(
                ["raythreshold", "threshold"], fallback: 0.5, at: time, settings: settings))
        let noiseAmount = Float(
            effect.double(["noiseamount"], fallback: 0, at: time, settings: settings))
        let noiseSmoothness = Float(
            effect.double(["noisesmoothness"], fallback: 0.2, at: time, settings: settings))

        guard
            var rays = thresholdKernel.apply(
                extent: halfExtent,
                arguments: [halfSource, noise, threshold, noiseAmount, noiseSmoothness])
        else {
            return image
        }

        if let mask = maskImage,
            let maskedRays = blendWithMask(
                input: rays, background: clearImage(extent: halfExtent), mask: mask)
        {
            rays = maskedRays
        }

        let rayLength = effect.double(
            ["raylength", "length"], fallback: 0.5, at: time, settings: settings)
        let intensity = Float(
            effect.double(
                ["rayintensity", "intensity", "strength"], fallback: 1, at: time, settings: settings
            ))
        let color = effect.vector(["color"], fallback: [1, 1, 1], at: time, settings: settings)
        let centerVector = effect.vector(
            ["center", "origin"], fallback: [0.5, 0.5], at: time, settings: settings)
        let centerX = Float(centerVector.value(at: 0, fallback: 0.5))
        let centerY = Float(1 - centerVector.value(at: 1, fallback: 0.5))
        let directionAngle = Float(
            effect.double(["direction", "angle"], fallback: .pi, at: time, settings: settings))
        let isRadial = effect.hasValue(["center", "origin"]) ? 1.0 as Float : 0.0 as Float
        let highQuality =
            effect.double(["quality", "samples"], fallback: 0, at: time, settings: settings) >= 1

        let castKernel = highQuality ? godRaysCast50Kernel : godRaysCast30Kernel
        guard
            let casted = castKernel.apply(
                extent: halfExtent,
                roiCallback: { _, rect in
                    rect.insetBy(dx: -halfExtent.width, dy: -halfExtent.height)
                },
                arguments: [
                    rays,
                    Float(clamp(rayLength, 0.01, 1.0)),
                    intensity,
                    CIVector(
                        x: color.value(at: 0, fallback: 1),
                        y: color.value(at: 1, fallback: 1),
                        z: color.value(at: 2, fallback: 1)),
                    centerX,
                    centerY,
                    directionAngle,
                    isRadial,
                    Float(halfExtent.width),
                    Float(halfExtent.height),
                ])?.cropped(to: halfExtent)
        else {
            return image
        }
        rays = casted

        let blurScale = effect.vector(
            ["blurscale"], fallback: [1, 1], at: time, settings: settings)
        let blurRadius = max(
            0.5, 2.5 * max(blurScale.value(at: 0, fallback: 1), blurScale.value(at: 1, fallback: 1))
        )
        rays =
            filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: rays,
                    kCIInputRadiusKey: blurRadius,
                ])?.cropped(to: halfExtent) ?? rays

        let upscaledRays = resized(rays, to: extent)
        return godRaysCombineAddKernel.apply(extent: extent, arguments: [upscaledRays, image])
            ?? image
    }

    private static func radialXRayMask(
        extent: CGRect,
        center: CGPoint,
        radius: CGFloat,
        edgeSoftness: Double
    ) -> CIImage {
        let clampedSoftness = clamp(edgeSoftness, 0.04, 0.45)
        let innerRatio = CGFloat(1 - clampedSoftness)
        guard
            let gradient = filterOutput(
                named: "CIRadialGradient",
                parameters: [
                    "inputCenter": CIVector(cgPoint: center),
                    "inputRadius0": max(0, radius * innerRatio),
                    "inputRadius1": radius,
                    "inputColor0": CIColor(red: 1, green: 1, blue: 1, alpha: 1),
                    "inputColor1": CIColor(red: 0, green: 0, blue: 0, alpha: 0),
                ])?.cropped(to: extent)
        else {
            return clearImage(extent: extent)
        }
        return gradient
    }

    private static func xrayBlendShape(
        extent: CGRect,
        center: CGPoint,
        radius: CGFloat,
        edgeSoftness: Double,
        blendImage: NSImage?
    ) -> CIImage {
        guard let blendImage, let blendCIImage = ciImage(from: blendImage) else {
            return radialXRayMask(
                extent: extent,
                center: center,
                radius: radius,
                edgeSoftness: edgeSoftness)
        }

        let targetRect = CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2)
        let sx = targetRect.width / max(blendCIImage.extent.width, 1)
        let sy = targetRect.height / max(blendCIImage.extent.height, 1)
        return
            blendCIImage
            .transformed(
                by: CGAffineTransform(
                    translationX: -blendCIImage.extent.minX, y: -blendCIImage.extent.minY)
            )
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .transformed(by: CGAffineTransform(translationX: targetRect.minX, y: targetRect.minY))
            .cropped(to: extent)
    }

    private static func colorized(_ image: CIImage, red: Double, green: Double, blue: Double)
        -> CIImage
    {
        filterOutput(
            named: "CIColorMatrix",
            parameters: [
                kCIInputImageKey: image,
                "inputRVector": CIVector(x: red, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: green, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: blue, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ]) ?? image
    }

    private static func channel(_ image: CIImage, red: CGFloat, green: CGFloat, blue: CGFloat)
        -> CIImage
    {
        filterOutput(
            named: "CIColorMatrix",
            parameters: [
                kCIInputImageKey: image,
                "inputRVector": CIVector(x: red, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: green, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: blue, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ]) ?? image
    }

    private static func multiplyAlpha(_ image: CIImage, alpha: Double) -> CIImage {
        filterOutput(
            named: "CIColorMatrix",
            parameters: [
                kCIInputImageKey: image,
                "inputRVector": CIVector(x: 1, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 1, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1, w: 0),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha),
            ]) ?? image
    }

    private static func alphaMaskImage(from image: CIImage) -> CIImage {
        filterOutput(
            named: "CIColorMatrix",
            parameters: [
                kCIInputImageKey: image,
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 1),
                "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 1),
            ])?.cropped(to: image.extent) ?? image
    }

    private static func preparedMask(_ image: NSImage?, extent: CGRect) -> CIImage? {
        guard let image, let ciImage = ciImage(from: image) else { return nil }
        return resized(ciImage, to: extent)
    }

    private static func shaderDirectionVector(angle: Double) -> CGPoint {
        CGPoint(x: -sin(angle), y: cos(angle))
    }

    private static func tiledTexture(
        _ image: NSImage?,
        extent: CGRect,
        scale: CGSize,
        translation: CGPoint
    ) -> CIImage? {
        guard let image, let ciImage = ciImage(from: image) else { return nil }
        let scaled = ciImage.transformed(
            by: CGAffineTransform(
                scaleX: 1 / max(scale.width, 0.01), y: 1 / max(scale.height, 0.01))
        )
        .transformed(by: CGAffineTransform(translationX: translation.x, y: translation.y))
        return filterOutput(named: "CIAffineTile", parameters: [kCIInputImageKey: scaled])?.cropped(
            to: extent)
    }

    private static func tiledTexture(
        _ image: CIImage,
        extent: CGRect,
        scale: CGSize,
        translation: CGPoint
    ) -> CIImage? {
        let scaled = image.transformed(
            by: CGAffineTransform(
                scaleX: 1 / max(scale.width, 0.01), y: 1 / max(scale.height, 0.01))
        )
        .transformed(by: CGAffineTransform(translationX: translation.x, y: translation.y))
        return filterOutput(named: "CIAffineTile", parameters: [kCIInputImageKey: scaled])?.cropped(
            to: extent)
    }

    private static func smoothedProceduralNoise(extent: CGRect) -> CIImage {
        let noise =
            filterOutput(named: "CIRandomGenerator", parameters: [:]) ?? clearImage(extent: extent)
        let blurRadius = max(4.0, min(extent.width, extent.height) * 0.015)
        return
            (filterOutput(
                named: "CIGaussianBlur",
                parameters: [
                    kCIInputImageKey: noise,
                    kCIInputRadiusKey: blurRadius,
                ])?.cropped(to: extent)) ?? noise.cropped(to: extent)
    }

    private static func proceduralNoise(extent: CGRect, translation: CGPoint) -> CIImage {
        let noise =
            filterOutput(named: "CIRandomGenerator", parameters: [:]) ?? clearImage(extent: extent)
        return noise.transformed(
            by: CGAffineTransform(translationX: translation.x, y: translation.y)
        )
        .cropped(to: extent)
    }

    private static func blendWithMask(input: CIImage, background: CIImage, mask: CIImage)
        -> CIImage?
    {
        filterOutput(
            named: "CIBlendWithMask",
            parameters: [
                kCIInputImageKey: input,
                kCIInputBackgroundImageKey: background,
                kCIInputMaskImageKey: mask,
            ])
    }

    private static func resized(_ image: CIImage, to extent: CGRect) -> CIImage {
        let sx = extent.width / max(image.extent.width, 1)
        let sy = extent.height / max(image.extent.height, 1)
        return image.transformed(by: CGAffineTransform(scaleX: sx, y: sy)).cropped(to: extent)
    }

    private static func ciImage(from image: NSImage) -> CIImage? {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return CIImage(cgImage: cgImage)
        }
        guard let tiff = image.tiffRepresentation,
            let bitmap = NSBitmapImageRep(data: tiff),
            let cgImage = bitmap.cgImage
        else {
            return nil
        }
        return CIImage(cgImage: cgImage)
    }

    private static func nsImage(from image: CIImage, size: CGSize) -> NSImage? {
        guard let cgImage = context.createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: size)
    }

    private static func clearImage(extent: CGRect) -> CIImage {
        CIImage(color: .clear).cropped(to: extent)
    }

    private static func audioBarImage(
        size: CGSize,
        bands: [Double],
        color: SIMD3<Float>,
        opacity: Float,
        barWidth: Float,
        smoothness: Float,
        glow: Float
    ) -> CIImage {
        let pixelWidth = max(1, Int(size.width.rounded()))
        let pixelHeight = max(1, Int(size.height.rounded()))
        let bytesPerPixel = 4
        let bytesPerRow = pixelWidth * bytesPerPixel
        var buffer = [UInt8](repeating: 0, count: bytesPerRow * pixelHeight)

        let bandCount = max(1, bands.count)
        let barSpan = Float(pixelWidth) / Float(bandCount)
        let halfSpan = max(0.5, barSpan * max(0.1, min(1.0, barWidth)) * 0.5)
        let softness = max(1, smoothness * 2)

        for x in 0..<pixelWidth {
            let fx = Float(x) + 0.5
            let bandIndex = min(bandCount - 1, max(0, Int(fx / max(1, barSpan))))
            let centerX = (Float(bandIndex) + 0.5) * barSpan
            let band = max(0, min(1, Float(bands[bandIndex])))
            let barHeight = max(1, band * Float(pixelHeight) * 0.92)
            let edgeDistance = abs(fx - centerX)
            let horizontalMask = max(0, 1 - (edgeDistance - halfSpan) / softness)
            if horizontalMask <= 0 { continue }

            for y in 0..<pixelHeight {
                let fy = Float(y)
                let vertical = max(0, min(1, (barHeight - fy) / max(1, softness * 2)))
                if vertical <= 0 { continue }

                let glowFactor = 1 + glow * 0.4
                let alpha = max(0, min(1, vertical * horizontalMask * opacity * glowFactor))
                let index = y * bytesPerRow + x * bytesPerPixel
                buffer[index] = UInt8(max(0, min(255, color.x * 255)))
                buffer[index + 1] = UInt8(max(0, min(255, color.y * 255)))
                buffer[index + 2] = UInt8(max(0, min(255, color.z * 255)))
                buffer[index + 3] = UInt8(max(0, min(255, alpha * 255)))
            }
        }

        guard
            let provider = CGDataProvider(data: Data(buffer) as CFData),
            let cgImage = CGImage(
                width: pixelWidth,
                height: pixelHeight,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent)
        else {
            return clearImage(extent: CGRect(origin: .zero, size: size))
        }

        return CIImage(cgImage: cgImage)
            .transformed(
                by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -size.height)
            )
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    private static func solidColorImage(_ color: Color, extent: CGRect) -> CIImage? {
        let nsColor = NSColor(color)
        let cgColor = nsColor.cgColor
        return CIImage(color: CIColor(cgColor: cgColor)).cropped(to: extent)
    }

    private static func filterOutput(named name: String, parameters: [String: Any]) -> CIImage? {
        CIFilter(name: name, parameters: parameters)?.outputImage
    }

    private static func activePointerReferenceFrame() -> CGRect? {
        guard
            let window = NSApp.keyWindow ?? NSApp.mainWindow,
            let contentView = window.contentView
        else {
            return nil
        }
        let frame = window.convertToScreen(contentView.bounds)
        return frame.contains(NSEvent.mouseLocation) ? frame : nil
    }

    private static func normalizedPointerPosition(referenceFrame: CGRect? = nil) -> CGPoint {
        SceneMouseTracker.shared.normalizedPointerPosition(referenceFrame: referenceFrame)
    }
}
*/
