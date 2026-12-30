import Foundation

/// Built-in Metal Shading Language (MSL) templates optimized for Apple Silicon TBDR GPUs.
///
/// Precision & bandwidth guidelines followed:
/// - `float` / `float2` for UVs, resolution, and `fmod`-wrapped `time` (prevents precision drift over days of uptime).
/// - `half` / `half3` / `half4` for color math, gradients, and 5-tap blur/glow passes to maximize ALU throughput and cut register pressure.
/// - Full-screen triangle vertex shader (3 vertices, zero vertex buffers) paired with `.dontCare` loadAction.
public enum ShaderTemplates {
    /// Sentinel URL indicating the built-in starter Aurora shader (no external `.metal` file required).
    public static let builtInStarterURL = URL(string: "wallpaperlike://metal/starter-aurora")!

    /// Starter MSL shader supporting both procedural Aurora waves and optional zero-copy video post-processing.
    public static let starterAuroraMSL: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float time;          // fmod-wrapped elapsed time in seconds
        float hasVideo;      // 1.0 when zero-copy video texture is bound, 0.0 otherwise
        float2 resolution;   // drawable pixel dimensions
        float2 cursor;       // normalized [0, 1] cursor position (top-left origin)
        float2 padding;
    };

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    // Full-screen triangle (no vertex buffer required).
    vertex VertexOut wallpaperVertex(uint vid [[vertex_id]]) {
        float2 pos[3] = {
            float2(-1.0f, -1.0f),
            float2( 3.0f, -1.0f),
            float2(-1.0f,  3.0f)
        };
        float2 uv[3] = {
            float2(0.0f, 1.0f),
            float2(2.0f, 1.0f),
            float2(0.0f, -1.0f)
        };
        VertexOut out;
        out.position = float4(pos[vid], 0.0f, 1.0f);
        out.uv = uv[vid];
        return out;
    }

    // Half-precision 5-tap soft glow/blur kernel for optional zero-copy video post-processing.
    inline half3 sampleSoftVideo(texture2d<half> tex, sampler s, float2 uv, float2 texel) {
        half3 c0 = tex.sample(s, uv).rgb;
        half3 c1 = tex.sample(s, uv + float2(texel.x, 0.0f)).rgb;
        half3 c2 = tex.sample(s, uv - float2(texel.x, 0.0f)).rgb;
        half3 c3 = tex.sample(s, uv + float2(0.0f, texel.y)).rgb;
        half3 c4 = tex.sample(s, uv - float2(0.0f, texel.y)).rgb;
        half3 blurred = (c0 * 0.4h) + (c1 + c2 + c3 + c4) * 0.15h;
        return mix(c0, blurred, 0.18h);
    }

    fragment half4 wallpaperFragment(
        VertexOut in [[stage_in]],
        constant Uniforms& u [[buffer(0)]],
        texture2d<half> videoTex [[texture(0)]]
    ) {
        constexpr sampler linearSampler(coord::normalized, address::clamp_to_edge, filter::linear);

        float2 uv = in.uv;
        float t = fmod(u.time, 3600.0f);

        // Aspect-corrected distance to passive cursor for subtle glow response.
        float aspect = max(u.resolution.x / max(u.resolution.y, 1.0f), 0.1f);
        float2 delta = (uv - u.cursor) * float2(aspect, 1.0f);
        half cursorGlow = half(exp(-dot(delta, delta) * 7.5f)) * 0.22h;

        if (u.hasVideo > 0.5f) {
            float2 texel = 1.5f / max(u.resolution, float2(1.0f));
            half3 videoCol = sampleSoftVideo(videoTex, linearSampler, uv, texel);
            // Gentle vignette + cursor ambient lift in half precision.
            float2 centered = uv - 0.5f;
            half vignette = half(1.0f - dot(centered, centered) * 0.45f);
            half3 graded = clamp(videoCol * vignette + half3(0.08h, 0.14h, 0.20h) * cursorGlow, 0.0h, 1.0h);
            return half4(graded, 1.0h);
        }

        // Procedural half-precision Aurora ribbon waves.
        float wave1 = sin(uv.x * 4.2f + t * 0.45f + sin(uv.y * 2.5f - t * 0.22f));
        float wave2 = cos(uv.x * 6.5f - t * 0.33f + uv.y * 3.1f);
        float band = exp(-pow((uv.y - 0.48f - 0.14f * wave1) * 3.6f, 2.0f));
        float shimmer = 0.5f + 0.5f * sin(uv.x * 11.0f + wave2 * 2.0f + t * 0.6f);

        half3 skyTop = half3(0.02h, 0.04h, 0.09h);
        half3 skyBottom = half3(0.05h, 0.09h, 0.16h);
        half3 baseSky = mix(skyTop, skyBottom, half(clamp(uv.y, 0.0f, 1.0f)));

        half3 auroraA = half3(0.10h, 0.78h, 0.62h);
        half3 auroraB = half3(0.32h, 0.42h, 0.92h);
        half3 auroraCol = mix(auroraA, auroraB, half(shimmer)) * half(band * 0.75f);

        half3 finalColor = clamp(baseSky + auroraCol + half3(0.25h, 0.65h, 0.85h) * cursorGlow, 0.0h, 1.0h);
        return half4(finalColor, 1.0h);
    }
    """
}
