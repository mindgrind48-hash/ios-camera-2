#include <metal_stdlib>
using namespace metal;

static inline float cam2Luma(float3 c) {
    return dot(c, float3(0.2126f, 0.7152f, 0.0722f));
}

static inline float cam2Hash21(float2 p) {
    p = fract(p * float2(123.34f, 456.21f));
    p += dot(p, p + 45.32f);
    return fract(p.x * p.y);
}

static inline float cam2SkinProbability(float3 rgb) {
    float r = clamp(rgb.r, 0.0f, 1.0f) * 255.0f;
    float g = clamp(rgb.g, 0.0f, 1.0f) * 255.0f;
    float b = clamp(rgb.b, 0.0f, 1.0f) * 255.0f;
    float y  =  0.299f * r + 0.587f * g + 0.114f * b;
    float cb = 128.0f - 0.168736f * r - 0.331264f * g + 0.5f * b;
    float cr = 128.0f + 0.5f * r - 0.418688f * g - 0.081312f * b;
    float cbW = smoothstep(70.0f, 86.0f, cb) * (1.0f - smoothstep(122.0f, 138.0f, cb));
    float crW = smoothstep(127.0f, 139.0f, cr) * (1.0f - smoothstep(170.0f, 186.0f, cr));
    float lumW = smoothstep(22.0f, 55.0f, y);
    return clamp(cbW * crW * lumW, 0.0f, 1.0f);
}

// MARK: - 1. GCam Edge-Preserving Bilateral Skin Smoothing + Pore Restoration

struct Cam2SkinParams {
    float smoothStrength;    // 0...1
    float textureRetention;  // 0...1 (higher keeps pores/micro-texture)
    float rednessCorrection; // 0...1
    float warmth;            // -1...1
};

kernel void cam2BilateralSkinSmooth(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::read> maskTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant Cam2SkinParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 center = inTex.read(gid);
    float maskVal = maskTex.read(gid).r;
    float skinWeight = maskVal * cam2SkinProbability(center.rgb);
    if (skinWeight < 0.02f || (p.smoothStrength < 0.005f && p.rednessCorrection < 0.005f && abs(p.warmth) < 0.005f)) {
        outTex.write(center, gid);
        return;
    }

    float3 sum = float3(0.0f);
    float wSum = 0.0f;
    int radius = 3;
    float sigmaColor = 0.075f + 0.05f * p.smoothStrength;
    float invSigmaC = 1.0f / (2.0f * sigmaColor * sigmaColor);

    for (int dy = -radius; dy <= radius; dy++) {
        int sy = clamp(int(gid.y) + dy * 2, 0, int(h) - 1);
        for (int dx = -radius; dx <= radius; dx++) {
            int sx = clamp(int(gid.x) + dx * 2, 0, int(w) - 1);
            float3 s = inTex.read(uint2(sx, sy)).rgb;
            float3 diff = s - center.rgb;
            float rangeW = exp(-dot(diff, diff) * invSigmaC);
            float spatialW = exp(-float(dx * dx + dy * dy) * 0.14f);
            float ww = rangeW * spatialW;
            sum += s * ww;
            wSum += ww;
        }
    }

    float3 lowFreq = sum / max(wSum, 1e-5f);
    float3 highFreq = center.rgb - lowFreq;
    float3 blended = lowFreq + highFreq * clamp(p.textureRetention, 0.0f, 1.0f);
    float3 result = mix(center.rgb, blended, clamp(skinWeight * p.smoothStrength, 0.0f, 0.90f));

    if (p.rednessCorrection > 0.005f) {
        float redExcess = max(0.0f, result.r - max(result.g, result.b) * 1.16f);
        result.r -= redExcess * p.rednessCorrection * skinWeight * 0.56f;
        result.g += redExcess * p.rednessCorrection * skinWeight * 0.13f;
    }

    if (abs(p.warmth) > 0.005f) {
        result.r += p.warmth * skinWeight * 0.032f;
        result.b -= p.warmth * skinWeight * 0.024f;
    }

    outTex.write(float4(clamp(result, 0.0f, 1.0f), center.a), gid);
}

// MARK: - 2. GCam Dual Exposure (Simultaneous Shadows + Highlights, Colour-Preserving)

struct Cam2DualExposureParams {
    float highlights; // -1...1 (+ boosts, - recovers)
    float shadows;    // -1...1 (+ lifts, - deepens)
};

kernel void cam2GCamDualExposure(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant Cam2DualExposureParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    float4 px = inTex.read(gid);
    float3 c = max(px.rgb, float3(0.0f));
    float luma = max(cam2Luma(c), 1e-4f);

    float shadowMask = pow(clamp(1.0f - luma, 0.0f, 1.0f), 1.85f);
    float highlightMask = smoothstep(0.42f, 0.98f, luma);

    // Proportional EV gain preserves hue and natural skin undertones when moving BOTH sliders together.
    float shadowGain = exp2(p.shadows * 1.18f * shadowMask);
    float highlightGain = exp2(p.highlights * 0.98f * highlightMask);
    float targetLuma = clamp(luma * shadowGain * highlightGain, 0.0f, 1.0f);
    float ratio = targetLuma / luma;

    float3 out = clamp(c * ratio, 0.0f, 1.0f);
    if (p.highlights > 0.05f) {
        float3 knee = (out * (2.51f * out + 0.03f)) / (out * (2.43f * out + 0.59f) + 0.14f);
        out = mix(out, clamp(knee, 0.0f, 1.0f), smoothstep(0.76f, 1.0f, cam2Luma(out)) * 0.42f);
    }
    outTex.write(float4(out, px.a), gid);
}

// MARK: - 3. GCam HDR+ Multi-Frame Ghost-Rejected Merge

struct Cam2HDRMergeParams {
    float ghostThreshold;
    float wellExposedSigma;
    float isFirstFrame;
};

kernel void cam2HDRMerge(
    texture2d<float, access::read> refTex [[texture(0)]],
    texture2d<float, access::read> frameTex [[texture(1)]],
    texture2d<float, access::read> accColorTex [[texture(2)]],
    texture2d<float, access::read> accWeightTex [[texture(3)]],
    texture2d<float, access::write> outColorTex [[texture(4)]],
    texture2d<float, access::write> outWeightTex [[texture(5)]],
    constant Cam2HDRMergeParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outColorTex.get_width() || gid.y >= outColorTex.get_height()) return;
    float3 refC = refTex.read(gid).rgb;
    float3 curC = frameTex.read(gid).rgb;

    float sigma2 = max(2.0f * p.wellExposedSigma * p.wellExposedSigma, 1e-4f);
    float3 d = curC - float3(0.5f);
    float wExp = exp(-(d.r * d.r + d.g * d.g + d.b * d.b) / (3.0f * sigma2));

    float refL = max(cam2Luma(refC), 0.05f);
    float curL = max(cam2Luma(curC), 0.05f);
    float3 refNorm = refC / refL;
    float3 curNorm = curC / curL;
    float dist = length(curNorm - refNorm) * 0.65f + abs(curL - refL) * 0.35f;
    float ghostW = 1.0f - smoothstep(p.ghostThreshold * 0.65f, p.ghostThreshold * 1.65f, dist);

    float w = max(wExp * mix(0.05f, 1.0f, ghostW), 0.015f);
    float3 prevC = (p.isFirstFrame > 0.5f) ? float3(0.0f) : accColorTex.read(gid).rgb;
    float prevW = (p.isFirstFrame > 0.5f) ? 0.0f : accWeightTex.read(gid).r;

    outColorTex.write(float4(prevC + curC * w, 1.0f), gid);
    outWeightTex.write(float4(prevW + w, 0.0f, 0.0f, 1.0f), gid);
}

kernel void cam2HDRNormalize(
    texture2d<float, access::read> accColorTex [[texture(0)]],
    texture2d<float, access::read> accWeightTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    float3 sumC = accColorTex.read(gid).rgb;
    float sumW = max(accWeightTex.read(gid).r, 1e-5f);
    outTex.write(float4(max(sumC / sumW, float3(0.0f)), 1.0f), gid);
}

// MARK: - 4. Organic Luminance-Weighted Film Grain (Styles 3 Film/Grain Preview)

struct Cam2GrainParams {
    float strength;
    float size;
    float seed;
};

kernel void cam2FilmGrain(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant Cam2GrainParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) return;
    float4 px = inTex.read(gid);
    float3 c = px.rgb;
    if (p.strength > 0.005f) {
        float2 cell = floor(float2(gid) / max(p.size, 0.5f));
        float gL = cam2Hash21(cell + p.seed) + cam2Hash21(cell * 1.73f + p.seed + 3.1f) - 1.0f;
        float lum = cam2Luma(c);
        float midWeight = 4.0f * lum * (1.0f - lum) + 0.25f;
        c += float3(gL) * (p.strength * 0.075f * midWeight);
    }
    outTex.write(float4(clamp(c, 0.0f, 1.0f), px.a), gid);
}

// MARK: - 5. Sobel Focus Peaking Overlay (Pro Manual Focus)

struct Cam2PeakingParams {
    float threshold;
};

kernel void cam2FocusPeaking(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant Cam2PeakingParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) return;

    float4 base = inTex.read(gid);
    float3 color = base.rgb;
    if (gid.x > 0 && gid.y > 0 && gid.x + 1 < w && gid.y + 1 < h) {
        float tl = cam2Luma(inTex.read(uint2(gid.x - 1, gid.y - 1)).rgb);
        float tc = cam2Luma(inTex.read(uint2(gid.x,     gid.y - 1)).rgb);
        float tr = cam2Luma(inTex.read(uint2(gid.x + 1, gid.y - 1)).rgb);
        float ml = cam2Luma(inTex.read(uint2(gid.x - 1, gid.y)).rgb);
        float mr = cam2Luma(inTex.read(uint2(gid.x + 1, gid.y)).rgb);
        float bl = cam2Luma(inTex.read(uint2(gid.x - 1, gid.y + 1)).rgb);
        float bc = cam2Luma(inTex.read(uint2(gid.x,     gid.y + 1)).rgb);
        float br = cam2Luma(inTex.read(uint2(gid.x + 1, gid.y + 1)).rgb);
        float gx = -tl - 2.0f * ml - bl + tr + 2.0f * mr + br;
        float gy = -tl - 2.0f * tc - tr + bl + 2.0f * bc + br;
        float grad = sqrt(gx * gx + gy * gy);
        if (grad > p.threshold) {
            float alpha = clamp((grad - p.threshold) * 3.0f, 0.0f, 0.88f);
            color = mix(color, float3(0.95f, 0.72f, 0.29f), alpha);
        }
    }
    outTex.write(float4(color, base.a), gid);
}
