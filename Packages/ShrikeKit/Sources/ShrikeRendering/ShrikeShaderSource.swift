//
//  ShrikeShaderSource.swift
//  ShrikeRendering
//
//  Minimal textured-quad vertex + fragment pair for the single-image viewer.
//  The quad is transformed by a 4x4 matrix. Keep this tiny; Lanczos
//  minification runs as a separate MPS pass before this shader.
//
//  The source is kept as a Swift string so SwiftPM needs no .metal resource
//  rule, and the same code builds with Xcode and with `swift build`.
//

import Foundation

enum ShrikeShaderSource {
    static let metal = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexIn {
        float2 position [[attribute(0)]];
        float2 texCoord [[attribute(1)]];
    };

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct Uniforms {
        float4x4 transform;
    };

    vertex VertexOut shrike_vertex(
        VertexIn in [[stage_in]],
        constant Uniforms &u [[buffer(1)]]
    ) {
        VertexOut out;
        out.position = u.transform * float4(in.position, 0.0, 1.0);
        out.texCoord = in.texCoord;
        return out;
    }

    // Sampled values are LINEAR (8-bit textures are read through an
    // `rgba8Unorm_srgb` view; 16F textures are stored linear). `toP3`
    // moves them to linear Display P3: sRGB primaries -> P3 for sRGB
    // files, identity otherwise. The drawable (rgba16Float linear P3, or
    // bgra8Unorm_srgb tagged Display P3) encodes on write.
    //
    // Transparent parts show `canvas` (linear P3). The colours arrive
    // multiplied by their alpha and are mixed with the canvas on
    // gamma-encoded values, as Preview, the Finder and the thumbnails do.
    // In 8-bit photos (`gammaPremultiplied`) they were multiplied BEFORE the
    // sRGB curve, so the filter between two pixels must see them that way
    // too: `stored` is the same picture without the curve taken off. Mixing
    // after the curve gave edges a bright fringe at every size but 1:1.
    // Where a photo is opaque nothing of this runs.
    // The result is opaque; `alpha` fades the whole quad: 1 normally, less
    // during the Reduce Motion swipe cross-fade. The output is multiplied by
    // it, to fit the pipeline's blending (source factor one). An 8-bit frame
    // holds 0...1 only, so `clamps` cuts the colour first: faded and then
    // cut, a very bright colour would not fade.
    struct FragUniforms {
        float3x3 toP3;
        float4 canvas;
        float alpha;
        uint gammaPremultiplied;
        uint clamps;
    };

    // The sRGB curve, kept odd so extended-range values survive.
    static float3 gamma_encode(float3 c) {
        float3 a = abs(c);
        return sign(c) * select(1.055 * pow(a, 1.0 / 2.4) - 0.055, a * 12.92, a <= 0.0031308);
    }
    static float3 gamma_decode(float3 c) {
        float3 a = abs(c);
        return sign(c) * select(pow((a + 0.055) / 1.055, 2.4), a / 12.92, a <= 0.04045);
    }

    fragment float4 shrike_fragment(
        VertexOut in [[stage_in]],
        texture2d<float, access::sample> tex [[texture(0)]],
        texture2d<float, access::sample> stored [[texture(1)]],
        sampler s [[sampler(0)]],
        constant FragUniforms &f [[buffer(0)]]
    ) {
        float4 c = tex.sample(s, in.texCoord);
        float3 rgb;
        if (c.a >= 1.0) {
            rgb = f.toP3 * c.rgb;
        } else if (c.a <= 0.0) {
            rgb = f.canvas.rgb;
        } else {
            float3 straight = f.gammaPremultiplied != 0
                ? gamma_decode(stored.sample(s, in.texCoord).rgb / c.a) : c.rgb / c.a;
            // A colour outside Display P3 is brought inside before the mix.
            float3 p3 = max(f.toP3 * straight, 0.0);
            rgb = gamma_decode(mix(gamma_encode(f.canvas.rgb), gamma_encode(p3), c.a));
        }
        if (f.clamps != 0) { rgb = saturate(rgb); }
        return float4(rgb * f.alpha, f.alpha);
    }
    """
}
