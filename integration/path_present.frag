#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
layout(set=0, binding=0) uniform sampler2D lighting;
layout(set=0, binding=1) uniform sampler2D linear_depth;
layout(set=0, binding=2) uniform sampler2D device_depth;
layout(set=0, binding=3, std430) readonly buffer Exposure { float stops; };
layout(push_constant, std430) uniform Frame { vec2 jitter; } frame;
layout(location=0) in vec2 uv;
layout(location=0) out vec4 fragment_color;
layout(location=1) out float distance_out;

vec3 display_rgb(vec3 hdr) {
    // Apply display exposure only here. Keep linear HDR and guides unchanged.
    vec3 x = max(hdr, vec3(0.0)) * exp2(stops);
    x = x / (1.0 + x);
    return mix(1.055 * pow(x, vec3(1.0 / 2.4)) - 0.055,
               12.92 * x, lessThanEqual(x, vec3(0.0031308)));
}

// A raster sky pass replaces misses, but cannot cover sky light already
// blended into a foreground pixel. Keep interpolation along the silhouette.
vec3 foreground_rgb(vec2 guide_uv, ivec2 size) {
    vec2 p = guide_uv * vec2(size) - 0.5;
    ivec2 base = ivec2(floor(p));
    vec2 f = fract(p);
    vec3 sum = vec3(0.0);
    float weight = 0.0;
    for (int y = 0; y < 2; ++y) for (int x = 0; x < 2; ++x) {
        ivec2 tap = clamp(base + ivec2(x, y), ivec2(0), size - 1);
        if (texelFetch(linear_depth, tap, 0).r == 0.0) continue;
        float w = (x == 0 ? 1.0 - f.x : f.x) * (y == 0 ? 1.0 - f.y : f.y);
        sum += w * texelFetch(lighting, tap, 0).rgb;
        weight += w;
    }
    // The nearest hit always contributes at least a quarter of the footprint.
    return sum / weight;
}

void main() {
    // Rays subtract the input jitter. Sample back on the unjittered grid
    // before compositing HUD and weapons. Upscaled color is already aligned.
    ivec2 size = textureSize(linear_depth, 0);
    vec2 guide_uv = uv + frame.jitter / vec2(size);
    bool native_color = textureSize(lighting, 0) == size;
    vec3 hdr = texture(lighting, native_color ? guide_uv : uv).rgb;
    // Both nearest samples identify the same primary hit, including sky (0, 1).
    distance_out = texture(linear_depth, guide_uv).r;
    gl_FragDepth = texture(device_depth, guide_uv).r;
    if (native_color && distance_out > 0.0 &&
            any(equal(textureGather(linear_depth, guide_uv), vec4(0.0)))) {
        hdr = foreground_rgb(guide_uv, size);
    }
    fragment_color = vec4(display_rgb(hdr), 1.0);
}
