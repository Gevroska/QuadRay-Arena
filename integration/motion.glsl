#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
layout(local_size_x=8, local_size_y=8) in;
layout(set=0, binding=0, rgba32ui) uniform readonly uimage2D primary;
layout(set=0, binding=1, std430) readonly buffer StaticMesh { uint world[]; };
layout(set=0, binding=2, std430) readonly buffer DynamicMesh { uint moving[]; };
layout(set=0, binding=3, std430) readonly buffer HistoryMesh { vec4 pose[]; };
layout(set=0, binding=4, std430, column_major) readonly buffer Motion {
    mat4 current_clip;
    mat4 previous_clip;
    uint world_count;
    uint moving_count;
    vec2 jitter_px;
    uint reset;
};
layout(set=0, binding=5, rg16f) uniform writeonly image2D motion;
layout(set=0, binding=6, r8) uniform writeonly image2D validity;
layout(set=0, binding=7, r32f) uniform writeonly image2D device_depth;
layout(set=0, binding=8, r32f) uniform writeonly image2D previous_depth;

bool finite4(vec4 x) { return !any(isnan(x)) && !any(isinf(x)); }

vec3 vertex(bool animated, uint i) {
    uvec3 words;
    if (animated) words = uvec3(moving[i], moving[i+1], moving[i+2]);
    else words = uvec3(world[i], world[i+1], world[i+2]);
    return uintBitsToFloat(words);
}

// The signed XYW determinant gives the visible side at a positive-W hit,
// even if a corner is behind the eye. Transform edges as directions so
// the camera translation cancels before the products.
float facing(mat4 projection, vec4 hit, vec3 a, vec3 b, vec3 c) {
    vec3 u = (projection * vec4(b-a, 0)).xyw;
    vec3 v = (projection * vec4(c-a, 0)).xyw;
    return dot(cross(u,v),hit.xyw);
}

// Map world directions to (clip X, Y, W). Exclude translation and the
// depth row before inversion so a large eye position never enters the ray.
mat3 sky_projection(mat4 clip) {
    return mat3(clip[0].xyw, clip[1].xyw, clip[2].xyw);
}

void main() {
    ivec2 px = ivec2(gl_GlobalInvocationID.xy);
    ivec2 extent = imageSize(primary);
    if (any(greaterThanEqual(px, extent))) return;

    imageStore(motion, px, vec4(0));
    imageStore(validity, px, vec4(0));
    imageStore(device_depth, px, vec4(1));
    imageStore(previous_depth, px, vec4(0));

    uvec3 hit = imageLoad(primary, px).rgb;
    vec2 now;
    vec4 old;
    bool same_side = true;
    if (hit.x == 0xffffffffu) {
        // A sky direction rotates with the camera but has no translation parallax.
        if (reset != 0u) return;
        now = (vec2(px) + 0.5 - jitter_px) * 2.0 / vec2(extent) - 1.0;
        mat3 current = sky_projection(current_clip);
        mat3 prior = sky_projection(previous_clip);
        // Preserve exactly zero velocity through translations and zFar changes.
        vec3 projected = vec3(now, 1);
        if (current != prior) projected = prior * (inverse(current) * projected);
        old = vec4(projected.xy, 0, projected.z);
    } else {
        bool animated = hit.x >= world_count;
        uint index = animated ? hit.x - world_count : hit.x;
        uint available = animated ? uint(moving.length()) : uint(world.length());
        if (index >= available / 30u || (animated && index >= moving_count)) return;
        vec2 uv = uintBitsToFloat(hit.yz);
        vec3 w = vec3(1.0 - uv.x - uv.y, uv);
        if (any(lessThan(w, vec3(-0.0001)))) return;
        uint start = index * 30u;
        vec3 a = vertex(animated, start);
        vec3 b = vertex(animated, start + 10u);
        vec3 c = vertex(animated, start + 20u);
        vec3 pos = a * w.x + b * w.y + c * w.z;
        vec4 clip = current_clip * vec4(pos, 1);
        if (!finite4(clip) || clip.w <= 0.0) return;
        float z = clip.z / clip.w;
        // Match path_present.frag. Reserve one for sky even when a valid
        // far hit rounds to or above it. The primary ray already clipped
        // the hit. Reject ambiguous projections for history only.
        imageStore(device_depth, px, vec4(clamp(z, 0.0, uintBitsToFloat(0x3f7fffffu))));
        if (reset != 0u || clip.z < 0.0 || clip.z > clip.w) return;
        now = clip.xy / clip.w;
        if (animated) {
            uint j = index * 3u;
            if (index >= uint(pose.length()) / 3u || pose[j].w != 1.0) return;
            pos = pose[j].xyz * w.x + pose[j+1].xyz * w.y + pose[j+2].xyz * w.z;
            old = previous_clip * vec4(pos, 1);
            // A rotating face can project onto the screen even when it
            // was edge-on or the opposite side was visible. Preserve the
            // geometric vector, but never claim history for that side.
            float current_side = facing(current_clip, clip, a, b, c);
            float old_side = facing(previous_clip, old, pose[j].xyz, pose[j+1].xyz, pose[j+2].xyz);
            same_side = (current_side > 0.0 && old_side > 0.0)
                     || (current_side < 0.0 && old_side < 0.0);
        } else {
            old = previous_clip * vec4(pos, 1);
        }
        if (old.z < 0 || old.z > old.w) return;
    }
    if (!finite4(old) || old.w <= 0.0) return;
    vec2 previous = old.xy / old.w;
    vec2 delta = (previous - now) * vec2(extent) * 0.5;
    if (!finite4(vec4(now, delta)) || any(greaterThan(abs(delta), vec2(65504)))) return;
    imageStore(motion, px, vec4(delta, 0, 0));
    if (same_side && all(lessThanEqual(abs(previous), vec2(1)))) {
        if (hit.x != 0xffffffffu) imageStore(previous_depth, px, vec4(old.w));
        imageStore(validity, px, vec4(1));
    }
}
