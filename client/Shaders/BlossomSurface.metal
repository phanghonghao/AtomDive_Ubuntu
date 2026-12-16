#include <metal_stdlib>
using namespace metal;

// Same order and alignment as BlossomUniformSlots in BlossomMotion.swift.
struct Light {
    float4 viewport, lens, motion, center, lighting;
    float4 highlightX, highlightY, neutralWeights, voiceWeights;
    float4 shape, material, tint;
};

struct Sample {
    float4 position [[position]];
    float2 point;
};

vertex Sample blossomVertex(uint id [[vertex_id]], constant float4 *rim [[buffer(0)]],
                            constant Light &u [[buffer(1)]]) {
    const uint rings = uint(u.motion.z);
    float2 p = u.center.xy;
    if (id != 0) {
        const float r = float((id - 1) % rings + 1) / float(rings);
        float2 edge = rim[(id - 1) / rings].xy - u.viewport.zw;
        // Keep the lip at the outer glass boundary through an inhale.
        float2 scale = mix(u.viewport.xy / u.lens.xy, float2(1), 0.22);
        p = mix(p, u.viewport.zw + edge * scale, r);
    }
    return {float4(p / u.viewport.xy * float2(2, -2) + float2(-1, 1), 0, 1), p};
}

fragment float4 blossomFragment(Sample s [[stage_in]], constant Light &u [[buffer(1)]]) {
    const float2 p = s.point - u.viewport.zw;
    const float2 halfSize = mix(u.viewport.xy, u.lens.xy, 0.22) * 0.5;
    const float h = halfSize.y;
    const float2 xy = p / halfSize;
    const float phase = u.motion.x;
    const float voice = u.lens.w;
    const float2 cap = float2(max(abs(p.x) - halfSize.x + h, 0.0), p.y);
    const float depth = saturate(1.0 - length(cap) / h);

    // Four rotating glints, each driven by a group of microphone bands.
    const float2 dir = xy * rsqrt(dot(xy, xy) + 0.001);
    const float4 incidence = u.highlightX * dir.x + u.highlightY * dir.y;
    const float4 glints = smoothstep(1.0 - u.shape.x - u.shape.y, 1.0, incidence);
    const float silver = dot(glints, u.neutralWeights) * u.lighting.z;
    const float sound = dot(glints, u.voiceWeights) * voice * u.shape.w;
    const float wave = sin(phase * 0.97 + 5.1 * xy.x + 1.7 * xy.y)
                     + 0.53 * sin(phase * 0.72 - 8.0 * xy.x + xy.y);
    const float bend = depth + wave * 0.055 * u.lens.z * u.material.y;
    // The native clear lens supplies the backdrop. Leave the middle open and
    // concentrate reflected light at the curved ends and on the moving lip.
    const float caustic = exp(-abs(bend - 0.17) * 9.0);
    const float falloff = exp(-depth * 1.9 / (u.lighting.x * u.shape.z));
    const float rim = exp(-depth * 21.0) * u.lighting.y;
    const float end = smoothstep(0.63, 1.0, abs(xy.x));
    const float3 blue = mix(u.tint.rgb, float3(0.37, 0.91, 1.0),
                            saturate(0.4 + 0.29 * wave - 0.42 * xy.y));
    const float film = voice * (0.14 + falloff * 0.35 + caustic * 0.35 + sound * 0.17);
    const float shine = rim * 0.55 + end * (0.25 + silver * 0.25)
                      + falloff * (0.35 + silver * 0.5) + caustic * (0.2 + u.center.z * 0.1);
    const float3 color = mix(blue, float3(1.0), saturate(shine + 0.42 - 0.42 * voice));
    const float alpha = clamp((0.07 + film * u.material.x + shine * 0.44) * u.lighting.w * u.motion.w,
                              0.02, 0.86);
    return float4(color * alpha, alpha);
}
