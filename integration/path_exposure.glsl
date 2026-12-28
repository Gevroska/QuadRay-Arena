#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
// One workgroup meters the resolved scene before view weapons and UI.
// Keep a single exposure in stops on the GPU. No host readback.
layout(local_size_x=16, local_size_y=8) in;
layout(set=0, binding=0) uniform sampler2D lighting;
layout(set=0, binding=1, std430) buffer Exposure { float stops; };
layout(push_constant, std430) uniform Frame { float seconds; uint first; } frame;
shared float values[128];

void main() {
    // Stratify the samples across the frame. Limit the effect of small
    // bright emitters and black borders on the geometric mean.
    uint id = gl_LocalInvocationIndex;
    float sum = 0.0;
    for (int y=0; y<4; ++y) for (int x=0; x<4; ++x) {
        vec2 cell = vec2(gl_LocalInvocationID.xy) + vec2(16*x,8*y);
        vec2 uv = (cell+0.5)/vec2(64,32);
        vec3 rgb = textureLod(lighting, uv, 0.0).rgb;
        float luma = dot(rgb,vec3(0.2126,0.7152,0.0722));
        if (isnan(luma) || isinf(luma)) luma = 0.035;
        sum += log2(clamp(luma, 1.0 / 4096.0, 1.0));
    }
    values[id] = sum;
    barrier();
    for (uint stride=64u; stride>0u; stride>>=1u) {
        if (id < stride) values[id] += values[id+stride];
        barrier();
    }
    if (id == 0u) {
        // Keep midtones near the authored low-key palette while preserving
        // headroom for emissive surfaces and the native additive passes.
        float target = clamp(log2(0.035) - values[0]/2048.0, -2.5, 6.0);
        // Keep muzzle flashes from causing a sudden loss of visibility.
        // On startup use the measured scene without a fade from black.
        if (frame.first != 0u) stops = target;
        else stops += clamp(target-stops, -3.0*frame.seconds, 2.0*frame.seconds);
    }
}
