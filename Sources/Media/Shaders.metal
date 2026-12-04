#include <metal_stdlib>
using namespace metal;

struct QuadOut {
    float4 position [[position]];
    float2 uv;
};

// Full-viewport quad as a 4-vertex triangle strip; the viewport is the aspect-fit video rect.
vertex QuadOut sidecarchy_quad_vertex(uint vid [[vertex_id]]) {
    const float2 positions[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
    const float2 uvs[4] = { float2(0, 1), float2(1, 1), float2(0, 0), float2(1, 0) };
    QuadOut out;
    out.position = float4(positions[vid], 0, 1);
    out.uv = uvs[vid];
    return out;
}

// Affine YCbCr -> RGB transform (matrix and range offsets folded in), same layout as
// simd_float4x4 from YCbCrColorimetry.transform.
struct ColorTransform {
    float4x4 transform;
};

fragment float4 sidecarchy_ycbcr_fragment(QuadOut in [[stage_in]],
                                          texture2d<float, access::sample> lumaTexture [[texture(0)]],
                                          texture2d<float, access::sample> chromaTexture [[texture(1)]],
                                          constant ColorTransform &color [[buffer(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 ycc = float4(lumaTexture.sample(s, in.uv).r, chromaTexture.sample(s, in.uv).rg, 1.0);
    float3 rgb = saturate((color.transform * ycc).rgb);
    return float4(rgb, 1.0);
}
