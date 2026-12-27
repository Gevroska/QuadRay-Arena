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

void main() {
    // Rays subtract the input jitter. Sample back on the unjittered grid
    // before compositing HUD and weapons. Upscaled color is already aligned.
    ivec2 size = textureSize(linear_depth, 0);
    vec2 guide_uv = uv + frame.jitter / vec2(size);
    vec2 color_uv = textureSize(lighting, 0) == size ? guide_uv : uv;
    fragment_color = vec4(display_rgb(texture(lighting, color_uv).rgb), 1.0);
    // Both nearest samples identify the same primary hit, including sky (0, 1).
    distance_out = texture(linear_depth, guide_uv).r;
    gl_FragDepth = texture(device_depth, guide_uv).r;
}
