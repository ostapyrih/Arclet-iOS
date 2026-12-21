#include <metal_stdlib>
using namespace metal;

struct ArcletSample {
    float4 position [[position]];
    float2 uv;
};

vertex ArcletSample arclet_rgb565_vertex(uint i [[vertex_id]]) {
    constexpr float2 corners[] = {
        float2(-1,  1), float2(-1, -1), float2(1, 1), float2(1, -1)
    };
    constexpr float2 uv[] = {
        float2(0, 0), float2(0, 1), float2(1, 0), float2(1, 1)
    };
    return ArcletSample{float4(corners[i], 0, 1), uv[i]};
}

fragment float4 arclet_rgb565_fragment(ArcletSample in [[stage_in]],
                                      device const uchar *packed [[buffer(0)]]) {
    const uint2 pixel = min(uint2(clamp(in.uv, float2(0), float2(1)) * float2(320, 240)),
                            uint2(319, 239));
    const uint offset = (pixel.y * 320 + pixel.x) * 2;
    const uint rgb = uint(packed[offset]) | (uint(packed[offset + 1]) << 8);
    const uint r = (rgb >> 11) & 31;
    const uint g = (rgb >> 5) & 63;
    const uint b = rgb & 31;
    return float4(float((r << 3) | (r >> 2)),
                  float((g << 2) | (g >> 4)),
                  float((b << 3) | (b >> 2)), 255.0) / 255.0;
}
