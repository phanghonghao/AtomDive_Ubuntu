#include <metal_stdlib>
using namespace metal;

struct Pixel {
    float4 position [[position]];
    float2 uv;
};

vertex Pixel dockFullscreen(uint id [[vertex_id]]) {
    const float2 uv = float2((id << 1) & 2, id & 2);
    return {float4(uv * float2(2, -2) + float2(-1, 1), 0, 1), uv};
}

fragment half4 dockShutter(Pixel p [[stage_in]], texture2d<half> pigment [[texture(0)]],
                           constant float2 &shutter [[buffer(0)]]) {
    constexpr sampler tap(coord::normalized, address::clamp_to_zero, filter::linear);
    half4 color = pigment.sample(tap, p.uv);
    if (dot(shutter, shutter) < 0.000001) return color;
    for (int i = 1; i <= 3; ++i) {
        const float2 offset = shutter * (float(i) / 6.0);
        color += (pigment.sample(tap, p.uv + offset) + pigment.sample(tap, p.uv - offset))
               * (half(4 - i) * 0.25h);
    }
    return color * 0.25h;
}
