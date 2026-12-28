#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
// One workgroup meters the resolved scene before view weapons and UI.
// Only the render thread resets this state. Presentation reads word zero.
layout(local_size_x=16, local_size_y=8) in;
layout(set=0, binding=0) uniform sampler2D lighting;
layout(set=0, binding=1, std430) buffer Exposure { float stops; uint initialized; };
layout(set=0, binding=2) uniform sampler2D linear_depth;
layout(set=0, binding=4) uniform usampler2D primary;
layout(push_constant, std430) uniform Frame { float seconds; uint first; vec2 jitter; } frame;
shared vec2 values[128];

const float MIDDLE_GRAY = 0.021;
const float MIN_SURFACES = 128.0;

void main() {
    // The raster sky replaces zero-depth misses. Sampling a bilinear color
    // on a silhouette would still admit that hidden environment radiance.
    uint id = gl_LocalInvocationIndex;
    ivec2 color_size = textureSize(lighting,0);
    ivec2 guide_size = textureSize(linear_depth,0);
    vec2 sample_sum = vec2(0.0);
    for (int y=0; y<4; ++y) for (int x=0; x<4; ++x) {
        vec2 cell = vec2(gl_LocalInvocationID.xy) + vec2(16*x,8*y);
        vec2 uv = (cell+0.5)/vec2(64,32);
        ivec2 pixel = ivec2(uv*vec2(color_size));
        ivec2 guide = pixel;
        if (color_size != guide_size) {
            // Reconstructed pixels are unjittered. Match the depth test
            // at the selected output pixel center, including edge clamping.
            vec2 center = (vec2(pixel)+0.5)*vec2(guide_size)/vec2(color_size);
            guide = clamp(ivec2(floor(center+frame.jitter)),ivec2(0),guide_size-1);
        }
        float z = texelFetch(linear_depth,guide,0).r;
        // Identity images bypass exposure. A close pickup must not dim
        // the surrounding scene as its label swings into view.
        if (!(z > 0.0) || isinf(z) || (texelFetch(primary, guide, 0).w & 1u) != 0u) continue;
        vec3 rgb = texelFetch(lighting,pixel,0).rgb;
        float luma = dot(rgb,vec3(0.2126,0.7152,0.0722));
        if (isnan(luma) || isinf(luma)) continue;
        sample_sum += vec2(log2(clamp(luma, 1.0 / 4096.0, 1.0)),1.0);
    }
    values[id] = sample_sum;
    barrier();
    for (uint stride=64u; stride>0u; stride>>=1u) {
        if (id < stride) values[id] += values[id+stride];
        barrier();
    }
    if (id == 0u) {
        if (frame.first != 0u) {
            stops = 0.0;
            initialized = 0u;
        }
        // Looking into the sky should not amplify the last visible sliver
        // of a wall. Wait for 1/16 of the grid before adapting again.
        if (values[0].y < MIN_SURFACES) return;
        float target = clamp(log2(MIDDLE_GRAY) - values[0].x/values[0].y, -2.5, 6.0);
        if (initialized == 0u) stops = target;
        else stops += clamp(target-stops, -3.0*frame.seconds, 2.0*frame.seconds);
        initialized = 1u;
    }
}
