#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
layout(location=0) in vec2 uv;
layout(location=0) out vec4 fragment_color;
layout(location=1) out float distance_out;
layout(set=0,binding=0) uniform sampler2D reconstructed;
layout(set=0,binding=1) uniform sampler2D current_frame;
layout(set=0,binding=2) uniform sampler2D device_depth;
layout(set=0,binding=3) uniform sampler2D fallback_mask;
layout(set=0,binding=4,std430) readonly buffer Reconstruction { uint complete; };
layout(push_constant,std430) uniform Frame { vec2 jitter; uint expected; uint reserved; } frame;

// Use only current-frame neighbors on the same side of an actor edge.
// For forward depth the distance from the far plane in device space
// is proportional to inverse view depth minus inverse far distance.
vec3 recover(vec2 pixel, ivec2 size, ivec2 center, float z, bool actor) {
    vec2 p = pixel - 0.5;
    ivec2 base = ivec2(floor(p));
    vec2 f = fract(p);
    vec3 sum = vec3(0.0);
    float weight = 0.0;
    for (int y = 0; y < 2; ++y) for (int x = 0; x < 2; ++x) {
        ivec2 tap = clamp(base + ivec2(x, y), ivec2(0), size - 1);
        if ((texelFetch(fallback_mask, tap, 0).r > 0.5) != actor) continue;
        if (abs(texelFetch(device_depth, tap, 0).r - z) > 0.01 * (1.0 - z)) continue;
        float w = (x == 0 ? 1.0 - f.x : f.x) * (y == 0 ? 1.0 - f.y : f.y);
        sum += w * texelFetch(current_frame, tap, 0).rgb;
        weight += w;
    }
    return weight > 0.0 ? sum / weight : texelFetch(current_frame, center, 0).rgb;
}

void main() {
    ivec2 size = textureSize(current_frame, 0);
    vec2 pixel = uv * vec2(size) + frame.jitter;
    ivec2 center = clamp(ivec2(floor(pixel)), ivec2(0), size - 1);
    float z = texelFetch(device_depth, center, 0).r;
    bool actor = texelFetch(fallback_mask, center, 0).r > 0.5;
    // Coverage includes untracked effects over stationary surfaces. Use
    // current color and retain the actual depth writer for the HUD.
    vec3 rgb;
    if (frame.expected == 0u || complete != frame.expected || actor)
        rgb = recover(pixel, size, center, z, actor);
    else
        rgb = texelFetch(reconstructed, ivec2(gl_FragCoord.xy), 0).rgb;
    rgb = clamp(rgb, 0.0, 1.0);
    vec3 srgb = mix(1.055 * pow(rgb, vec3(1.0 / 2.4)) - 0.055,
                    12.92 * rgb, lessThanEqual(rgb, vec3(0.0031308)));
    fragment_color = vec4(srgb, 1.0);
    gl_FragDepth = z;
    distance_out = 0.0;
}
