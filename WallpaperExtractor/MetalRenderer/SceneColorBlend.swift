import Foundation

/// Layer color blending. Mode numbers match the `colorBlendMode` values stored in scenes;
/// `base` is the scene rendered so far and `blend` is the layer being drawn.
enum SceneColorBlend {
    static let metalSource = """
    inline float3 sceneRGBToHSL(float3 c) {
        float lo = min(min(c.r, c.g), c.b), hi = max(max(c.r, c.g), c.b), d = hi - lo;
        float l = (hi + lo) * 0.5;
        if (d <= 0.0) return float3(0.0, 0.0, l);
        float s = l < 0.5 ? d / (hi + lo) : d / (2.0 - hi - lo);
        float h = hi == c.r ? (c.g - c.b) / d : (hi == c.g ? 2.0 + (c.b - c.r) / d : 4.0 + (c.r - c.g) / d);
        return float3(fract(h / 6.0 + 1.0), s, l);
    }
    inline float3 sceneHSLToRGB(float3 c) {
        float3 k = clamp(abs(fract(c.x + float3(0.0, 2.0, 1.0) / 3.0) * 6.0 - 3.0) - 1.0, 0.0, 1.0);
        return c.z + c.y * (k - 0.5) * (1.0 - abs(2.0 * c.z - 1.0));
    }
    inline float3 sceneOverlay(float3 a, float3 b) {
        return select(1.0 - 2.0 * (1.0 - a) * (1.0 - b), 2.0 * a * b, a < 0.5);
    }
    inline float3 sceneDodge(float3 a, float3 b) {
        return select(min(a / max(1.0 - b, 1e-6), 1.0), float3(1.0), b >= 1.0);
    }
    inline float3 sceneBurn(float3 a, float3 b) {
        return select(max(1.0 - (1.0 - a) / max(b, 1e-6), 0.0), float3(0.0), b <= 0.0);
    }
    inline float3 sceneReflect(float3 a, float3 b) {
        return select(min(a * a / max(1.0 - b, 1e-6), 1.0), float3(1.0), b >= 1.0);
    }
    inline float3 sceneVivid(float3 a, float3 b) {
        return select(sceneDodge(a, 2.0 * (b - 0.5)), sceneBurn(a, 2.0 * b), b < 0.5);
    }
    inline float3 sceneColorBlend(int mode, float3 a, float3 b, float opacity) {
        float3 r = b;
        switch (mode) {
        case 1: r = min(a, b); break;
        case 2: r = a * b; break;
        case 3: r = sceneBurn(a, b); break;
        case 4: case 20: r = max(a + b - 1.0, 0.0); break;
        case 5: return min(a, b);
        case 6: r = max(a, b); break;
        case 7: r = 1.0 - (1.0 - a) * (1.0 - b); break;
        case 8: r = sceneDodge(a, b); break;
        case 9: r = min(a + b, 1.0); break;
        case 10: return max(a, b);
        case 11: r = sceneOverlay(a, b); break;
        case 12: r = select(sqrt(a) * (2.0 * b - 1.0) + 2.0 * a * (1.0 - b),
                2.0 * a * b + a * a * (1.0 - 2.0 * b), b < 0.5); break;
        case 13: r = sceneOverlay(b, a); break;
        case 14: r = sceneVivid(a, b); break;
        case 15: r = select(a + 2.0 * (b - 0.5), max(a + 2.0 * b - 1.0, 0.0), b < 0.5); break;
        case 16: r = select(max(a, 2.0 * (b - 0.5)), min(a, 2.0 * b), b < 0.5); break;
        case 17: r = select(float3(1.0), float3(0.0), sceneVivid(a, b) < 0.5); break;
        case 18: r = abs(a - b); break;
        case 19: r = a + b - 2.0 * a * b; break;
        case 21: r = sceneReflect(a, b); break;
        case 22: r = sceneReflect(b, a); break;
        case 23: r = min(a, b) - max(a, b) + 1.0; break;
        case 24: r = (a + b) * 0.5; break;
        case 25: r = 1.0 - abs(1.0 - a - b); break;
        case 26: { float3 h = sceneRGBToHSL(a); r = sceneHSLToRGB(float3(sceneRGBToHSL(b).x, h.yz)); break; }
        case 27: { float3 h = sceneRGBToHSL(a); r = sceneHSLToRGB(float3(h.x, sceneRGBToHSL(b).y, h.z)); break; }
        case 28: r = sceneHSLToRGB(float3(sceneRGBToHSL(b).xy, sceneRGBToHSL(a).z)); break;
        case 29: r = sceneHSLToRGB(float3(sceneRGBToHSL(a).xy, sceneRGBToHSL(b).z)); break;
        case 30: r = max(a.r, max(a.g, a.b)) * b; break;
        case 31: return a + b * opacity;
        case 32: r = a + a * b; break;
        default: break;
        }
        return mix(a, r, opacity);
    }
    """
}
