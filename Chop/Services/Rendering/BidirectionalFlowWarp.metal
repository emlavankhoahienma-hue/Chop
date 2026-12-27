#include <metal_stdlib>
using namespace metal;

struct FlowWarpUniforms {
    float alpha;
    float flowWidth;
    float flowHeight;
    float flowYSign;
    float diagonalPixels;
    float refScale720;
    uint disableWarp;
    uint pad0;
};

static inline float2 sampleNormalizedFlow(
    texture2d<float, access::sample> flowTex,
    sampler s,
    float2 uv,
    float2 invFlowSize,
    float ySign
) {
    float2 rawPx = flowTex.sample(s, uv).rg;
    return float2(rawPx.x * invFlowSize.x, rawPx.y * ySign * invFlowSize.y);
}

kernel void bidirectionalWarp(
    texture2d<float, access::sample> frameA [[texture(0)]],
    texture2d<float, access::sample> frameB [[texture(1)]],
    texture2d<float, access::sample> flow01 [[texture(2)]],
    texture2d<float, access::sample> flow10 [[texture(3)]],
    texture2d<float, access::write> outputTex [[texture(4)]],
    constant FlowWarpUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = outputTex.get_width();
    uint outH = outputTex.get_height();
    if (gid.x >= outW || gid.y >= outH) {
        return;
    }

    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(outW, outH);
    float alpha = clamp(u.alpha, 0.0f, 1.0f);

    if (u.disableWarp != 0u || alpha <= 0.0001f || alpha >= 0.9999f) {
        float4 exact = (alpha < 0.5f) ? frameA.sample(linSampler, uv) : frameB.sample(linSampler, uv);
        outputTex.write(exact, gid);
        return;
    }

    float2 flowSize = float2(max(1.0f, u.flowWidth), max(1.0f, u.flowHeight));
    float2 invFlowSize = 1.0f / flowSize;

    // Candidate A from forward flow field (frame A -> frame B), Candidate B from backward flow (frame B -> frame A)
    float2 vA = sampleNormalizedFlow(flow01, linSampler, uv, invFlowSize, u.flowYSign);
    float2 vB = -sampleNormalizedFlow(flow10, linSampler, uv, invFlowSize, u.flowYSign);

    // Evaluate midpoint consistency for both candidates so leading & trailing object edges warp cleanly
    float2 u0A = clamp(uv - alpha * vA, float2(0.0f), float2(1.0f));
    float2 u1A = clamp(uv + (1.0f - alpha) * vA, float2(0.0f), float2(1.0f));
    float2 f01_at_u0A = sampleNormalizedFlow(flow01, linSampler, u0A, invFlowSize, u.flowYSign);
    float2 f10_at_u1A = sampleNormalizedFlow(flow10, linSampler, u1A, invFlowSize, u.flowYSign);
    float errA_px = length((f01_at_u0A + f10_at_u1A) * flowSize);
    float4 c0A = frameA.sample(linSampler, u0A);
    float4 c1A = frameB.sample(linSampler, u1A);
    float photoA = length(c0A.rgb - c1A.rgb);

    float2 u0B = clamp(uv - alpha * vB, float2(0.0f), float2(1.0f));
    float2 u1B = clamp(uv + (1.0f - alpha) * vB, float2(0.0f), float2(1.0f));
    float2 f01_at_u0B = sampleNormalizedFlow(flow01, linSampler, u0B, invFlowSize, u.flowYSign);
    float2 f10_at_u1B = sampleNormalizedFlow(flow10, linSampler, u1B, invFlowSize, u.flowYSign);
    float errB_px = length((f01_at_u0B + f10_at_u1B) * flowSize);
    float4 c0B = frameA.sample(linSampler, u0B);
    float4 c1B = frameB.sample(linSampler, u1B);
    float photoB = length(c0B.rgb - c1B.rgb);

    float scoreA = errA_px + photoA * 12.0f;
    float scoreB = errB_px + photoB * 12.0f;

    bool chooseA = (scoreA <= scoreB);
    float2 vBest = chooseA ? vA : vB;
    float4 col0 = chooseA ? c0A : c0B;
    float4 col1 = chooseA ? c1A : c1B;
    float errBestPx = chooseA ? errA_px : errB_px;
    float photoBest = chooseA ? photoA : photoB;

    // One-step midpoint refinement using flow sampled at warped endpoints
    float2 vRef = chooseA
        ? 0.5f * (f01_at_u0A - f10_at_u1A)
        : 0.5f * (f01_at_u0B - f10_at_u1B);
    float2 u0R = clamp(uv - alpha * vRef, float2(0.0f), float2(1.0f));
    float2 u1R = clamp(uv + (1.0f - alpha) * vRef, float2(0.0f), float2(1.0f));
    float2 f01_R = sampleNormalizedFlow(flow01, linSampler, u0R, invFlowSize, u.flowYSign);
    float2 f10_R = sampleNormalizedFlow(flow10, linSampler, u1R, invFlowSize, u.flowYSign);
    float errR_px = length((f01_R + f10_R) * flowSize);
    float4 c0R = frameA.sample(linSampler, u0R);
    float4 c1R = frameB.sample(linSampler, u1R);
    float photoR = length(c0R.rgb - c1R.rgb);

    if ((errR_px + photoR * 12.0f) < (errBestPx + photoBest * 12.0f)) {
        vBest = vRef;
        col0 = c0R;
        col1 = c1R;
        errBestPx = errR_px;
    }

    float errBest720 = errBestPx * u.refScale720;

    // One-sided occlusion check in source/target native domains
    float2 backFromA = sampleNormalizedFlow(flow10, linSampler, clamp(uv + vA, float2(0.0f), float2(1.0f)), invFlowSize, u.flowYSign);
    float e_fbA720 = length((vA + backFromA) * flowSize) * u.refScale720;

    float2 v10_native = -vB;
    float2 fwdFromB = sampleNormalizedFlow(flow01, linSampler, clamp(uv + v10_native, float2(0.0f), float2(1.0f)), invFlowSize, u.flowYSign);
    float e_fbB720 = length((v10_native + fwdFromB) * flowSize) * u.refScale720;

    float magA_px = length(vA * flowSize);
    float magB_px = length(vB * flowSize);
    float motionPx = length(vBest * flowSize);
    float motionRatio = motionPx / max(1.0f, u.diagonalPixels);

    // Tier 2: confidence drop on heavy occlusion (> 6.0px @ 720p) or fast motion (> 0.09L)
    float confErr = 1.0f - smoothstep(2.5f, 6.0f, errBest720);
    float confSpeed = 1.0f - smoothstep(0.06f, 0.09f, motionRatio);
    float wConf = confErr * confSpeed;

    float4 warpedColor;
    if (e_fbA720 < 2.5f && e_fbB720 > 5.0f && errBest720 < 4.5f) {
        warpedColor = col0;
    } else if (e_fbB720 < 2.5f && e_fbA720 > 5.0f && errBest720 < 4.5f) {
        warpedColor = col1;
    } else {
        warpedColor = mix(col0, col1, alpha);
    }

    // Converge to crisp nearest real frame when confidence drops instead of 50/50 ghosting;
    // for single-sided occlusion (moving foreground over slower background), reveal unoccluded background.
    float4 nearestReal = (alpha < 0.5f) ? frameA.sample(linSampler, uv) : frameB.sample(linSampler, uv);
    bool occludedInBOnly = (magA_px + 3.0f < magB_px) && (magA_px / max(1.0f, u.diagonalPixels) < 0.04f);
    bool disoccludedInBOnly = (magB_px + 3.0f < magA_px) && (magB_px / max(1.0f, u.diagonalPixels) < 0.04f);

    float4 fallbackColor = nearestReal;
    if (occludedInBOnly) {
        fallbackColor = frameA.sample(linSampler, clamp(uv - alpha * vA, float2(0.0f), float2(1.0f)));
    } else if (disoccludedInBOnly) {
        fallbackColor = frameB.sample(linSampler, clamp(uv + (1.0f - alpha) * vB, float2(0.0f), float2(1.0f)));
    }

    float4 finalColor;
    if (wConf <= 0.05f) {
        finalColor = fallbackColor;
    } else if (wConf >= 0.99f) {
        finalColor = warpedColor;
    } else {
        float2 dampedV = vBest * wConf;
        float2 u0D = clamp(uv - alpha * dampedV, float2(0.0f), float2(1.0f));
        float2 u1D = clamp(uv + (1.0f - alpha) * dampedV, float2(0.0f), float2(1.0f));
        float4 dampedColor = mix(frameA.sample(linSampler, u0D), frameB.sample(linSampler, u1D), alpha);
        finalColor = mix(fallbackColor, dampedColor, wConf);
    }

    finalColor.a = 1.0f;
    outputTex.write(finalColor, gid);
}

struct PreviewVertexOut {
    float4 position [[position]];
    float2 uv;
};

struct PreviewUniforms {
    float2 scale;
    float2 pad;
};

vertex PreviewVertexOut previewVertex(
    uint vertexID [[vertex_id]],
    constant PreviewUniforms &u [[buffer(0)]]
) {
    constexpr float2 positions[4] = {
        float2(-1.0f, -1.0f),
        float2( 1.0f, -1.0f),
        float2(-1.0f,  1.0f),
        float2( 1.0f,  1.0f)
    };
    constexpr float2 uvs[4] = {
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
        float2(0.0f, 0.0f),
        float2(1.0f, 0.0f)
    };

    PreviewVertexOut out;
    out.position = float4(positions[vertexID] * u.scale, 0.0f, 1.0f);
    out.uv = uvs[vertexID];
    return out;
}

fragment float4 previewFragment(
    PreviewVertexOut in [[stage_in]],
    texture2d<float, access::sample> tex [[texture(0)]]
) {
    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 color = tex.sample(linSampler, in.uv);
    return float4(color.rgb, 1.0f);
}
