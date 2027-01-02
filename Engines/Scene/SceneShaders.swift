import CoreGraphics
import Foundation

/// Apple-Silicon-optimized Metal Shading Language (MSL) shaders for `MetalSceneEngine`.
///
/// Key architectural choices:
/// - Composable per-layer effects (water waves, foliage sway, scroll, pulse, tint, vignette)
///   execute in a single fragment pass per layer (no multi-pass render-target ping-pong overhead).
/// - Ambient particles are evaluated deterministically in the vertex shader from `fmod`-wrapped `time`
///   and `instance_id` (zero per-frame CPU buffer uploads).
/// - Color & alpha math uses `half` precision; UVs and `fmod`-wrapped time use `float`.
public enum SceneShaders {
    public static let mslSource: String = """
    #include <metal_stdlib>
    using namespace metal;

    struct WaterWaveSlot {
        float4 params;          // speed, amp, freq, dir
        float2 maskUVScale;
        float2 padding;
    };

    struct FlowShakeSlot {
        float4 params;          // speed, strength, boundsMin, boundsMax
        float2 flowUVScale;
        float directionMode;    // 0 = center, 1 = one-way (0..1 blink), 2 = negative
        float active;
    };

    struct LayerUniforms {
        float2 centerNDC;       // Layer center in NDC [-1, 1]
        float2 halfSizeNDC;     // Layer half-extents in NDC
        float2 parallaxOffset;  // Parallax + camera shake shift in NDC
        float2 uvOffset;        // Spritesheet frame UV origin (0,0 for full texture)
        float2 uvScale;         // Spritesheet / valid-content UV size
        float2 opacityMaskUVScale;
        float2 swayMaskUVScale;
        float2 waterFlowUVScale;
        float2 rippleMaskUVScale;
        float rotation;         // Radians
        float alpha;            // Base opacity
        float time;             // fmod-wrapped elapsed seconds
        float opacityAlpha;     // Multiplied with opacityMask.r when hasOpacityMask > 0.5
        float hasOpacityMask;
        float waterFlowSpeed;
        float waterFlowStrength;
        float hasWaterFlow;
        float rippleSpeed;
        float rippleStrength;
        float rippleScale;
        float swaySpeed;
        float swayAmp;
        float swayFreq;
        float scrollX;
        float scrollY;
        float pulseSpeed;
        float pulseMin;
        float pulseMax;
        float pulseTintOnly;
        float4 pulseTintHigh;   // rgb additive glow tint for PULSECOLOR
        float4 cloudParams;     // speedX, speedY, scaleX, scaleY
        float4 cloudColor;      // rgb + alpha in .w
        float4 godRayColor;     // rgb + strength in .w
        float godRaySpeed;
        float blurRadiusPx;
        float bloomStrength;
        float chromaStrength;
        float2 texelSize;       // 1.0 / texture dimensions for blur/bloom
        float2 padding0;
        float4 tintColor;       // rgb + strength in .w
        float vignetteStrength;
        float padding1;
        float2 padding2;
        WaterWaveSlot water[5];
        FlowShakeSlot shake[3];
    };

    struct LayerVertexOut {
        float4 position [[position]];
        float2 uv;      // Texture atlas UV (same as maskUV for standard quads)
        float2 maskUV;  // Assembled layer-space UV [0, 1] used for painted effect masks
    };

    struct PuppetMeshVertexIn {
        float2 position;     // Bind-pose ortho local position
        float2 uv;           // Texture atlas UV [0, 1]
        uint4 boneIndices;
        float4 boneWeights;
    };

    struct PuppetSkinUniforms {
        float2 invHalfLayerSize; // (2 / layer.width, 2 / layer.height)
        uint boneCount;
        uint padding;
    };

    // Two-triangle quad generated from vertex_id [0..5] (zero vertex buffer needed).
    vertex LayerVertexOut sceneLayerVertex(
        uint vid [[vertex_id]],
        constant LayerUniforms& u [[buffer(0)]]
    ) {
        const float2 corners[6] = {
            float2(-1.0f, -1.0f),
            float2( 1.0f, -1.0f),
            float2(-1.0f,  1.0f),
            float2(-1.0f,  1.0f),
            float2( 1.0f, -1.0f),
            float2( 1.0f,  1.0f)
        };
        const float2 uvs[6] = {
            float2(0.0f, 1.0f),
            float2(1.0f, 1.0f),
            float2(0.0f, 0.0f),
            float2(0.0f, 0.0f),
            float2(1.0f, 1.0f),
            float2(1.0f, 0.0f)
        };

        float2 local = corners[vid] * u.halfSizeNDC;
        float c = cos(u.rotation);
        float s = sin(u.rotation);
        float2 rotated = float2(local.x * c - local.y * s, local.x * s + local.y * c);

        LayerVertexOut out;
        out.position = float4(u.centerNDC + rotated + u.parallaxOffset, 0.0f, 1.0f);
        out.uv = uvs[vid];
        out.maskUV = uvs[vid];
        return out;
    }

    // GPU-skinned 2D triangle mesh vertex shader for Wallpaper Engine `.mdl` Puppet Warp layers.
    vertex LayerVertexOut scenePuppetVertex(
        uint vid [[vertex_id]],
        constant LayerUniforms& u [[buffer(0)]],
        const device PuppetMeshVertexIn* vertices [[buffer(1)]],
        constant PuppetSkinUniforms& skinInfo [[buffer(2)]],
        const device float4x4* boneMatrices [[buffer(3)]]
    ) {
        PuppetMeshVertexIn v = vertices[vid];
        float2 posOrtho = v.position;

        if (skinInfo.boneCount > 0) {
            float4 p = float4(v.position, 0.0f, 1.0f);
            float4 skinned = float4(0.0f);
            uint maxB = skinInfo.boneCount - 1;
            if (v.boneWeights.x > 0.0f) { skinned += (boneMatrices[min(v.boneIndices.x, maxB)] * p) * v.boneWeights.x; }
            if (v.boneWeights.y > 0.0f) { skinned += (boneMatrices[min(v.boneIndices.y, maxB)] * p) * v.boneWeights.y; }
            if (v.boneWeights.z > 0.0f) { skinned += (boneMatrices[min(v.boneIndices.z, maxB)] * p) * v.boneWeights.z; }
            if (v.boneWeights.w > 0.0f) { skinned += (boneMatrices[min(v.boneIndices.w, maxB)] * p) * v.boneWeights.w; }
            posOrtho = skinned.xy;
        }

        float2 normPos = posOrtho * skinInfo.invHalfLayerSize;
        float2 local = normPos * u.halfSizeNDC;
        float c = cos(u.rotation);
        float s = sin(u.rotation);
        float2 rotated = float2(local.x * c - local.y * s, local.x * s + local.y * c);

        LayerVertexOut out;
        out.position = float4(u.centerNDC + rotated + u.parallaxOffset, 0.0f, 1.0f);
        out.uv = v.uv;
        out.maskUV = float2(normPos.x * 0.5f + 0.5f, 0.5f - normPos.y * 0.5f);
        return out;
    }

    inline float hash21(float2 p) {
        p = fract(p * float2(123.34f, 456.21f));
        p += dot(p, p + 45.32f);
        return fract(p.x * p.y);
    }

    inline float valueNoise(float2 p) {
        float2 i = floor(p);
        float2 f = fract(p);
        float2 u = f * f * (3.0f - 2.0f * f);
        float a = hash21(i);
        float b = hash21(i + float2(1.0f, 0.0f));
        float c = hash21(i + float2(0.0f, 1.0f));
        float d = hash21(i + float2(1.0f, 1.0f));
        return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
    }

    inline float cloudFBM(float2 p) {
        float v = 0.0f;
        float a = 0.5f;
        for (int i = 0; i < 4; ++i) {
            v += a * valueNoise(p);
            p = p * 2.03f + float2(17.1f, 31.7f);
            a *= 0.5f;
        }
        return v;
    }

    inline float2 applyWaterWave(float2 baseUV, float t, WaterWaveSlot w, texture2d<half> maskTex, sampler s) {
        if (w.params.y <= 1e-5f) { return float2(0.0f); }
        float mask = float(maskTex.sample(s, baseUV * w.maskUVScale).r);
        if (mask <= 0.002f) { return float2(0.0f); }
        float2 dir = float2(sin(w.params.w), -cos(w.params.w));
        float2 perp = float2(dir.y, -dir.x);
        float dist = t * w.params.x + dot(baseUV, dir) * w.params.z;
        return sin(dist) * perp * w.params.y * mask;
    }

    inline float2 applyFlowShake(float2 sampleUV, float t, FlowShakeSlot sh, texture2d<half> flowTex, sampler s) {
        if (sh.active <= 0.5f || sh.params.y <= 1e-5f) { return float2(0.0f); }
        float2 flowRG = float2(flowTex.sample(s, clamp(sampleUV, 0.0f, 1.0f) * sh.flowUVScale).rg);
        float2 flowMask = (flowRG - float2(0.498f, 0.498f)) * 2.0f;
        // Exact shake.frag timing: sin(speed * t) * 0.498 + 0.5 clamped to [boundsMin, boundsMax]
        float raw = sin(sh.params.x * t) * 0.498f + 0.5f;
        float bMin = sh.params.z;
        float bMax = max(sh.params.w, bMin + 1e-4f);
        float offset = clamp((raw - bMin) / (bMax - bMin), 0.0f, 1.0f);
        if (sh.directionMode < 0.5f) {
            offset = offset * 2.0f - 1.0f;
        } else if (sh.directionMode > 1.5f) {
            offset = offset - 1.0f;
        }
        return offset * (sh.params.y * sh.params.y) * flowMask;
    }

    fragment half4 sceneLayerFragment(
        LayerVertexOut in [[stage_in]],
        constant LayerUniforms& u [[buffer(0)]],
        texture2d<half> tex [[texture(0)]],
        texture2d<half> waterMask0 [[texture(1)]],
        texture2d<half> waterMask1 [[texture(2)]],
        texture2d<half> waterMask2 [[texture(3)]],
        texture2d<half> waterMask3 [[texture(4)]],
        texture2d<half> waterMask4 [[texture(5)]],
        texture2d<half> shakeFlow0 [[texture(6)]],
        texture2d<half> shakeFlow1 [[texture(7)]],
        texture2d<half> shakeFlow2 [[texture(8)]],
        texture2d<half> opacityMaskTex [[texture(9)]],
        texture2d<half> swayMaskTex [[texture(10)]],
        texture2d<half> waterFlowTex [[texture(11)]],
        texture2d<half> rippleMaskTex [[texture(12)]]
    ) {
        constexpr sampler wrapSampler(coord::normalized, address::repeat, filter::linear);
        constexpr sampler clampSampler(coord::normalized, address::clamp_to_edge, filter::linear);

        float2 baseUV = in.maskUV;
        float2 uv = in.uv;
        float t = fmod(u.time, 3600.0f);
        bool usesScroll = (abs(u.scrollX) > 1e-5f || abs(u.scrollY) > 1e-5f);

        if (usesScroll) {
            uv.x = fract(uv.x + t * u.scrollX);
            uv.y = fract(uv.y + t * u.scrollY);
        }

        // Up to 5 simultaneous masked waterwaves effects per layer
        uv += applyWaterWave(baseUV, t, u.water[0], waterMask0, clampSampler);
        uv += applyWaterWave(baseUV, t, u.water[1], waterMask1, clampSampler);
        uv += applyWaterWave(baseUV, t, u.water[2], waterMask2, clampSampler);
        uv += applyWaterWave(baseUV, t, u.water[3], waterMask3, clampSampler);
        uv += applyWaterWave(baseUV, t, u.water[4], waterMask4, clampSampler);

        // Up to 3 simultaneous directional RG flow-map shake/breathing/blinking effects
        // Sampled in atlas UV (`in.uv`) so Puppet Warp eyelids & body parts align with their painted flow maps.
        uv += applyFlowShake(in.uv, t, u.shake[0], shakeFlow0, clampSampler);
        uv += applyFlowShake(in.uv, t, u.shake[1], shakeFlow1, clampSampler);
        uv += applyFlowShake(in.uv, t, u.shake[2], shakeFlow2, clampSampler);

        // Subtle dual-octave waterripple refraction (effects/waterripple)
        if (u.rippleStrength > 1e-5f) {
            float rMask = float(rippleMaskTex.sample(clampSampler, baseUV * u.rippleMaskUVScale).r);
            if (rMask > 0.002f) {
                float2 p1 = baseUV * (u.rippleScale * 14.0f) + float2(t * u.rippleSpeed * 3.0f, -t * u.rippleSpeed * 2.2f);
                float2 p2 = baseUV * (u.rippleScale * 21.0f) - float2(t * u.rippleSpeed * 2.4f, t * u.rippleSpeed * 2.8f);
                float nx = (valueNoise(p1) - 0.5f) + 0.5f * (valueNoise(p2) - 0.5f);
                float ny = (valueNoise(p1 + float2(5.2f, 1.3f)) - 0.5f) + 0.5f * (valueNoise(p2 + float2(2.7f, 8.1f)) - 0.5f);
                uv += float2(nx, ny) * (u.rippleStrength * rMask);
            }
        }

        // Masked foliage/grass sway with padded mask UV
        if (u.swayAmp > 1e-5f) {
            float mask = float(swayMaskTex.sample(clampSampler, baseUV * u.swayMaskUVScale).r);
            if (mask > 0.002f) {
                float swayX = sin(baseUV.y * u.swayFreq + t * u.swaySpeed + baseUV.x * 3.0f) * u.swayAmp * mask;
                float swayY = cos(baseUV.x * (u.swayFreq * 0.7f) + t * (u.swaySpeed * 0.8f)) * (u.swayAmp * 0.35f) * mask;
                uv += float2(swayX, swayY);
            }
        }

        // Map local [0, 1] UV into active spritesheet frame (identity for non-spritesheet textures).
        float2 clampedLocal = usesScroll ? fract(uv) : clamp(uv, 0.0f, 1.0f);
        float2 finalUV = u.uvOffset + clampedLocal * u.uvScale;

        half4 sampleColor;
        if (u.hasWaterFlow > 0.5f && u.waterFlowStrength > 1e-5f) {
            // Continuous 2-phase RG flow-map advection (effects/waterflow)
            float2 flowRG = float2(waterFlowTex.sample(clampSampler, baseUV * u.waterFlowUVScale).rg);
            float2 flowVec = (flowRG - float2(0.498f, 0.498f)) * 2.0f * u.waterFlowStrength;
            float phase0 = fract(t * u.waterFlowSpeed);
            float phase1 = fract(t * u.waterFlowSpeed + 0.5f);
            float blendW = abs(2.0f * phase0 - 1.0f);
            float2 uvA = clamp(finalUV - flowVec * phase0 * u.uvScale, 0.0f, 1.0f);
            float2 uvB = clamp(finalUV - flowVec * phase1 * u.uvScale, 0.0f, 1.0f);
            sampleColor = mix(tex.sample(clampSampler, uvA), tex.sample(clampSampler, uvB), half(blendW));
        } else {
            sampleColor = usesScroll
                ? tex.sample(wrapSampler, finalUV)
                : tex.sample(clampSampler, clamp(finalUV, 0.0f, 1.0f));
        }

        // Optional lightweight 5-tap half-precision soft blur / bloom glow
        if (u.blurRadiusPx > 0.1f) {
            float2 stepUV = u.texelSize * u.blurRadiusPx * u.uvScale;
            half4 b1 = tex.sample(clampSampler, clamp(finalUV + float2(stepUV.x, 0.0f), 0.0f, 1.0f));
            half4 b2 = tex.sample(clampSampler, clamp(finalUV - float2(stepUV.x, 0.0f), 0.0f, 1.0f));
            half4 b3 = tex.sample(clampSampler, clamp(finalUV + float2(0.0f, stepUV.y), 0.0f, 1.0f));
            half4 b4 = tex.sample(clampSampler, clamp(finalUV - float2(0.0f, stepUV.y), 0.0f, 1.0f));
            half4 blurred = sampleColor * 0.40h + (b1 + b2 + b3 + b4) * 0.15h;
            if (u.bloomStrength > 0.01f) {
                half luma = dot(blurred.rgb, half3(0.299h, 0.587h, 0.114h));
                half glowMask = smoothstep(0.55h, 1.0h, luma);
                sampleColor.rgb = clamp(sampleColor.rgb + blurred.rgb * glowMask * half(u.bloomStrength), 0.0h, 1.0h);
            } else {
                sampleColor = blurred;
            }
        }

        // Optional subtle RGB chromatic aberration split
        if (u.chromaStrength > 1e-5f) {
            float2 shift = float2(u.chromaStrength * u.uvScale.x, 0.0f);
            half rCh = tex.sample(clampSampler, clamp(finalUV + shift, 0.0f, 1.0f)).r;
            half bCh = tex.sample(clampSampler, clamp(finalUV - shift, 0.0f, 1.0f)).b;
            sampleColor.rgb = half3(rCh, sampleColor.g, bCh);
        }

        half alphaMult = half(u.alpha);
        half3 rgb = sampleColor.rgb;

        // Exact pulse.frag additive color pulse (BLENDMODE=9 Linear Dodge) or alpha pulse
        if (u.pulseSpeed > 1e-5f) {
            float p = smoothstep(0.0f, 1.0f, sin(t * u.pulseSpeed) * 0.5f + 0.5f);
            if (u.pulseTintOnly > 0.5f) {
                rgb = clamp(rgb + rgb * half3(u.pulseTintHigh.rgb) * half(p), 0.0h, 1.0h);
            } else {
                alphaMult *= half(mix(u.pulseMin, u.pulseMax, p));
            }
        }

        // Drifting atmospheric smoke/clouds overlay (effects/clouds)
        if (u.cloudColor.w > 1e-4f) {
            float2 cUV0 = (baseUV + t * u.cloudParams.xy * 0.25f) * max(u.cloudParams.zw, float2(0.5f)) * 3.0f;
            float2 cUV1 = (baseUV - t * u.cloudParams.xy * 0.14f) * max(u.cloudParams.zw, float2(0.5f)) * 1.8f;
            float c0 = cloudFBM(cUV0);
            float c1 = cloudFBM(cUV1);
            float cloudMask = smoothstep(0.18f, 0.78f, c0 * c1 * 1.65f) * u.cloudColor.w * 0.45f;
            rgb = mix(rgb, half3(u.cloudColor.rgb), half(clamp(cloudMask, 0.0f, 0.85f)));
        }

        // Volumetric directional light shafts / god rays
        if (u.godRayColor.w > 1e-4f) {
            float2 fromTop = baseUV - float2(0.5f, -0.15f);
            float angle = atan2(fromTop.x, max(fromTop.y, 0.01f));
            float rays = 0.5f + 0.5f * sin(angle * 16.0f + t * u.godRaySpeed) * cos(angle * 9.0f - t * u.godRaySpeed * 0.6f);
            float falloff = clamp(1.0f - baseUV.y * 0.9f, 0.0f, 1.0f);
            half shaft = half(pow(max(rays, 0.0f), 2.5f) * falloff * u.godRayColor.w * 0.45f);
            rgb = clamp(rgb + half3(u.godRayColor.rgb) * shaft, 0.0h, 1.0h);
        }

        if (u.tintColor.w > 1e-4f) {
            rgb = mix(rgb, rgb * half3(u.tintColor.rgb), half(u.tintColor.w));
        }

        if (u.vignetteStrength > 1e-4f) {
            float2 centered = baseUV - 0.5f;
            half vig = half(clamp(1.0f - dot(centered, centered) * u.vignetteStrength * 2.0f, 0.0f, 1.0f));
            rgb *= vig;
        }

        if (u.hasOpacityMask > 0.5f) {
            half oMask = opacityMaskTex.sample(clampSampler, baseUV * u.opacityMaskUVScale).r;
            alphaMult *= oMask * half(u.opacityAlpha);
        }

        half finalAlpha = clamp(sampleColor.a * alphaMult, 0.0h, 1.0h);
        return half4(rgb, finalAlpha);
    }

    // MARK: - GPU-Evaluated Particles (Textured Sprites & Procedural Ambient Motes)

    struct ParticleUniforms {
        float time;
        float lifetime;
        float minSize;
        float maxSize;
        float angularVelMax;
        float driftAmplitude;
        float fadeInFrac;
        float fadeOutFrac;
        float hasTexture;       // 1.0 = sample sprite texture(0), 0.0 = procedural soft bokeh
        float isEmitterMode;    // 1.0 = ortho emitter (origin + ortho velocity), 0.0 = full-screen ambient
        float emitterRotation;
        float padding0;
        float2 originOrtho;
        float2 spawnExtent;
        float2 emitterScale;
        float2 orthoSize;
        float2 velocityMin;
        float2 velocityMax;
        float2 gravity;
        float2 parallaxOffset;
        float2 aspectScale;
        float2 texContentUVScale;
        float2 resolution;
        float4 color;
    };

    struct ParticleVertexOut {
        float4 position [[position]];
        float2 uv;
        half alpha;
    };

    inline float hash11(float p) {
        p = fract(p * 0.1031f);
        p *= p + 33.33f;
        p *= p + p;
        return fract(p);
    }

    vertex ParticleVertexOut sceneParticleVertex(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        constant ParticleUniforms& u [[buffer(0)]]
    ) {
        const float2 corners[6] = {
            float2(-1.0f, -1.0f),
            float2( 1.0f, -1.0f),
            float2(-1.0f,  1.0f),
            float2(-1.0f,  1.0f),
            float2( 1.0f, -1.0f),
            float2( 1.0f,  1.0f)
        };
        const float2 quadUVs[6] = {
            float2(0.0f, 1.0f),
            float2(1.0f, 1.0f),
            float2(0.0f, 0.0f),
            float2(0.0f, 0.0f),
            float2(1.0f, 1.0f),
            float2(1.0f, 0.0f)
        };

        float id = float(iid + 1);
        float s0 = hash11(id * 17.13f);
        float s1 = hash11(id * 41.79f);
        float s2 = hash11(id * 73.31f);
        float s3 = hash11(id * 19.97f);
        float s4 = hash11(id * 53.61f);
        float s5 = hash11(id * 89.23f);

        float t = fmod(u.time, 3600.0f);
        float2 centerNDC;
        float2 halfSizeNDC;
        float angle = 0.0f;
        float lifeAlpha = 1.0f;

        if (u.isEmitterMode > 0.5f) {
            // Staggered lifecycle in [0, 1] per particle instance
            float lifeFrac = fract((t / max(u.lifetime, 0.2f)) + s0);
            float age = lifeFrac * u.lifetime;

            // Random spawn inside ellipse/box scaled by emitter scale
            float2 spawnOffset = float2((s1 * 2.0f - 1.0f) * u.spawnExtent.x, (s2 * 2.0f - 1.0f) * u.spawnExtent.y);
            float ec = cos(u.emitterRotation);
            float es = sin(u.emitterRotation);
            float2 rotSpawn = float2(spawnOffset.x * ec - spawnOffset.y * es, spawnOffset.x * es + spawnOffset.y * ec);
            float2 spawnPos = u.originOrtho + rotSpawn;

            float2 vel = mix(u.velocityMin, u.velocityMax, float2(s3, s4));
            float2 posOrtho = spawnPos + vel * age + 0.5f * u.gravity * age * age;

            float2 ortho = max(u.orthoSize, float2(1.0f));
            centerNDC = ((posOrtho / ortho) * 2.0f - 1.0f) * u.aspectScale + u.parallaxOffset;

            float sizeOrtho = mix(u.minSize, u.maxSize, s5);
            // Honor non-uniform emitter scale (e.g. stretched light shafts) while capping extreme aspect scale
            float2 clampedScale = clamp(abs(u.emitterScale), float2(0.02f), float2(4.0f));
            float2 scaleFactor = (abs(clampedScale.x - clampedScale.y) > 0.5f && min(clampedScale.x, clampedScale.y) < 0.2f)
                ? clampedScale
                : float2(1.0f);
            halfSizeNDC = ((float2(sizeOrtho * 0.45f) * scaleFactor) / ortho) * u.aspectScale;

            float angVel = mix(-u.angularVelMax, u.angularVelMax, s4);
            angle = u.emitterRotation + (u.angularVelMax > 0.01f ? s1 * 6.2831853f : 0.0f) + angVel * age;

            float fadeIn = smoothstep(0.0f, max(u.fadeInFrac, 0.02f), lifeFrac);
            float fadeOut = 1.0f - smoothstep(min(u.fadeOutFrac, 0.98f), 1.0f, lifeFrac);
            lifeAlpha = fadeIn * fadeOut;
        } else {
            // Full-screen ambient floating motes
            float speedScale = 0.65f + s2 * 0.85f;
            float x = fract(s0 + t * u.velocityMin.x * speedScale + sin(t * (0.6f + s3) + s1 * 6.28f) * u.driftAmplitude);
            float y = fract(s1 + t * u.velocityMin.y * speedScale);
            centerNDC = float2(x * 2.0f - 1.0f, y * 2.0f - 1.0f) + u.parallaxOffset;

            float sizePx = mix(u.minSize, u.maxSize, s2);
            halfSizeNDC = (float2(sizePx) / max(u.resolution, float2(1.0f))) * 2.0f;

            float edgeFade = smoothstep(0.0f, 0.12f, y) * smoothstep(1.0f, 0.88f, y);
            float twinkle = 0.55f + 0.45f * sin(t * (1.2f + s3 * 2.0f) + s0 * 12.0f);
            lifeAlpha = edgeFade * twinkle;
        }

        float c = cos(angle);
        float s = sin(angle);
        float2 local = corners[vid] * halfSizeNDC;
        float2 rotated = float2(local.x * c - local.y * s, local.x * s + local.y * c);

        ParticleVertexOut out;
        out.position = float4(centerNDC + rotated, 0.0f, 1.0f);
        out.uv = (u.hasTexture > 0.5f) ? (quadUVs[vid] * u.texContentUVScale) : corners[vid];
        out.alpha = half(u.color.a * lifeAlpha);
        return out;
    }

    fragment half4 sceneParticleFragment(
        ParticleVertexOut in [[stage_in]],
        constant ParticleUniforms& u [[buffer(0)]],
        texture2d<half> spriteTex [[texture(0)]]
    ) {
        constexpr sampler clampSampler(coord::normalized, address::clamp_to_edge, filter::linear);

        if (u.hasTexture > 0.5f) {
            half4 texCol = spriteTex.sample(clampSampler, clamp(in.uv, 0.0f, 1.0f));
            half finalAlpha = clamp(texCol.a * in.alpha, 0.0h, 1.0h);
            return half4(texCol.rgb * half3(u.color.rgb), finalAlpha);
        }

        float distSq = dot(in.uv, in.uv);
        if (distSq > 1.0f) {
            discard_fragment();
        }
        half falloff = half(exp(-distSq * 3.8f));
        return half4(half3(u.color.rgb), clamp(in.alpha * falloff, 0.0h, 1.0h));
    }
    """
}

/// Generates clean procedural `DecodedTexture` assets for the built-in Alpine Dusk demo scene.
public enum ProceduralSceneTextures {
    public static func generate(name: String) -> DecodedTexture {
        switch name {
        case "sky":
            return renderTexture(width: 512, height: 512) { ctx, w, h in
                let colors = [
                    CGColor(red: 0.03, green: 0.06, blue: 0.14, alpha: 1.0),
                    CGColor(red: 0.06, green: 0.16, blue: 0.30, alpha: 1.0),
                    CGColor(red: 0.14, green: 0.34, blue: 0.48, alpha: 1.0),
                    CGColor(red: 0.36, green: 0.52, blue: 0.58, alpha: 1.0)
                ] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.45, 0.78, 1.0]) {
                    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: h), end: CGPoint(x: 0, y: 0), options: [])
                }
                // Soft twilight moon/horizon glow
                let glowColors = [
                    CGColor(red: 0.72, green: 0.90, blue: 1.0, alpha: 0.45),
                    CGColor(red: 0.30, green: 0.72, blue: 0.85, alpha: 0.0)
                ] as CFArray
                if let radial = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: glowColors, locations: [0.0, 1.0]) {
                    ctx.drawRadialGradient(
                        radial,
                        startCenter: CGPoint(x: w * 0.68, y: h * 0.64),
                        startRadius: 4,
                        endCenter: CGPoint(x: w * 0.68, y: h * 0.64),
                        endRadius: w * 0.38,
                        options: []
                    )
                }
            }

        case "mountainsFar":
            return renderTexture(width: 1024, height: 512) { ctx, w, h in
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                let path = CGMutablePath()
                path.move(to: CGPoint(x: 0, y: 0))
                let pts: [(CGFloat, CGFloat)] = [
                    (0.00, 0.44), (0.12, 0.62), (0.24, 0.50), (0.38, 0.74),
                    (0.52, 0.55), (0.66, 0.70), (0.81, 0.52), (0.93, 0.64), (1.00, 0.48)
                ]
                for (px, py) in pts {
                    path.addLine(to: CGPoint(x: px * w, y: py * h))
                }
                path.addLine(to: CGPoint(x: w, y: 0))
                path.closeSubpath()
                ctx.addPath(path)
                ctx.setFillColor(CGColor(red: 0.08, green: 0.16, blue: 0.27, alpha: 0.92))
                ctx.fillPath()
            }

        case "mountainsNear":
            return renderTexture(width: 1024, height: 512) { ctx, w, h in
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                let path = CGMutablePath()
                path.move(to: CGPoint(x: 0, y: 0))
                let pts: [(CGFloat, CGFloat)] = [
                    (0.00, 0.48), (0.16, 0.36), (0.28, 0.54), (0.45, 0.30),
                    (0.60, 0.46), (0.76, 0.32), (0.90, 0.50), (1.00, 0.40)
                ]
                for (px, py) in pts {
                    path.addLine(to: CGPoint(x: px * w, y: py * h))
                }
                path.addLine(to: CGPoint(x: w, y: 0))
                path.closeSubpath()
                ctx.addPath(path)
                ctx.setFillColor(CGColor(red: 0.04, green: 0.08, blue: 0.15, alpha: 0.96))
                ctx.fillPath()
            }

        case "light_shaft":
            return renderTexture(width: 128, height: 256) { ctx, w, h in
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                let colors = [
                    CGColor(red: 1.0, green: 0.95, blue: 0.80, alpha: 0.0),
                    CGColor(red: 1.0, green: 0.95, blue: 0.82, alpha: 0.28),
                    CGColor(red: 1.0, green: 0.92, blue: 0.75, alpha: 0.0)
                ] as CFArray
                if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.5, 1.0]) {
                    ctx.addEllipse(in: CGRect(x: w * 0.1, y: 0, width: w * 0.8, height: h))
                    ctx.clip()
                    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: h), options: [])
                }
            }

        case "rain":
            return renderTexture(width: 32, height: 128) { ctx, w, h in
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                let colors = [
                    CGColor(red: 0.85, green: 0.94, blue: 1.0, alpha: 0.0),
                    CGColor(red: 0.88, green: 0.96, blue: 1.0, alpha: 0.75),
                    CGColor(red: 0.95, green: 0.99, blue: 1.0, alpha: 0.0)
                ] as CFArray
                if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.55, 1.0]) {
                    ctx.addEllipse(in: CGRect(x: w * 0.36, y: h * 0.06, width: w * 0.28, height: h * 0.88))
                    ctx.clip()
                    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: h), options: [])
                }
            }

        case "petal":
            return renderTexture(width: 64, height: 64) { ctx, w, h in
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                let colors = [
                    CGColor(red: 1.0, green: 0.84, blue: 0.90, alpha: 0.92),
                    CGColor(red: 1.0, green: 0.68, blue: 0.80, alpha: 0.70)
                ] as CFArray
                if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
                    ctx.addEllipse(in: CGRect(x: w * 0.22, y: h * 0.14, width: w * 0.56, height: h * 0.72))
                    ctx.clip()
                    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: h), end: CGPoint(x: w, y: 0), options: [])
                }
            }

        case "spark":
            return renderTexture(width: 64, height: 64) { ctx, w, h in
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                let colors = [
                    CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.95),
                    CGColor(red: 0.85, green: 0.95, blue: 1.0, alpha: 0.40),
                    CGColor(red: 0.75, green: 0.90, blue: 1.0, alpha: 0.0)
                ] as CFArray
                if let radial = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.35, 1.0]) {
                    ctx.drawRadialGradient(
                        radial,
                        startCenter: CGPoint(x: w * 0.5, y: h * 0.5),
                        startRadius: 1,
                        endCenter: CGPoint(x: w * 0.5, y: h * 0.5),
                        endRadius: w * 0.46,
                        options: []
                    )
                }
            }

        case "fog":
            return renderTexture(width: 256, height: 256) { ctx, w, h in
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                let puffs: [(CGFloat, CGFloat, CGFloat, CGFloat)] = [
                    (0.50, 0.50, 0.42, 0.22),
                    (0.36, 0.46, 0.30, 0.16),
                    (0.64, 0.54, 0.32, 0.16),
                    (0.48, 0.36, 0.28, 0.14),
                    (0.54, 0.64, 0.26, 0.12)
                ]
                for (px, py, rad, alpha) in puffs {
                    let colors = [
                        CGColor(red: 0.78, green: 0.90, blue: 0.96, alpha: alpha),
                        CGColor(red: 0.68, green: 0.84, blue: 0.92, alpha: alpha * 0.35),
                        CGColor(red: 0.60, green: 0.80, blue: 0.90, alpha: 0.0)
                    ] as CFArray
                    if let radial = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.45, 1.0]) {
                        ctx.drawRadialGradient(
                            radial,
                            startCenter: CGPoint(x: px * w, y: py * h),
                            startRadius: 2,
                            endCenter: CGPoint(x: px * w, y: py * h),
                            endRadius: rad * w,
                            options: []
                        )
                    }
                }
            }

        case "mist":
            return renderTexture(width: 512, height: 256) { ctx, w, h in
                ctx.clear(CGRect(x: 0, y: 0, width: w, height: h))
                let puffs: [(CGFloat, CGFloat, CGFloat)] = [
                    (0.18, 0.48, 0.28), (0.44, 0.52, 0.34), (0.72, 0.46, 0.30), (0.92, 0.50, 0.24)
                ]
                let colors = [
                    CGColor(red: 0.72, green: 0.88, blue: 0.96, alpha: 0.28),
                    CGColor(red: 0.55, green: 0.78, blue: 0.92, alpha: 0.0)
                ] as CFArray
                if let radial = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 1.0]) {
                    for (px, py, rad) in puffs {
                        ctx.drawRadialGradient(
                            radial,
                            startCenter: CGPoint(x: px * w, y: py * h),
                            startRadius: 2,
                            endCenter: CGPoint(x: px * w, y: py * h),
                            endRadius: rad * w,
                            options: []
                        )
                    }
                }
            }

        default: // "water"
            return renderTexture(width: 512, height: 256) { ctx, w, h in
                let colors = [
                    CGColor(red: 0.02, green: 0.06, blue: 0.12, alpha: 1.0),
                    CGColor(red: 0.07, green: 0.20, blue: 0.32, alpha: 1.0),
                    CGColor(red: 0.16, green: 0.38, blue: 0.48, alpha: 1.0)
                ] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0.0, 0.55, 1.0]) {
                    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: h), options: [])
                }
                // Soft reflected horizon shimmer
                let glow = [
                    CGColor(red: 0.60, green: 0.88, blue: 0.98, alpha: 0.38),
                    CGColor(red: 0.20, green: 0.55, blue: 0.70, alpha: 0.0)
                ] as CFArray
                if let radial = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: glow, locations: [0.0, 1.0]) {
                    ctx.drawRadialGradient(
                        radial,
                        startCenter: CGPoint(x: w * 0.68, y: h * 0.82),
                        startRadius: 4,
                        endCenter: CGPoint(x: w * 0.68, y: h * 0.82),
                        endRadius: w * 0.32,
                        options: []
                    )
                }
            }
        }
    }

    private static func renderTexture(
        width: Int,
        height: Int,
        draw: (CGContext, CGFloat, CGFloat) -> Void
    ) -> DecodedTexture {
        let bytesPerRow = width * 4
        var rgba = Data(count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return
            }
            draw(ctx, CGFloat(width), CGFloat(height))
        }
        return DecodedTexture(width: width, height: height, layout: .rgba8Unorm, data: rgba)
    }
}
