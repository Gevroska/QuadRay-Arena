#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
// Raster input only. Display transfer and the legacy lighting pass happen
// before reconstruction. No post-SR tone mapper or HUD is sampled here.
layout(local_size_x=8, local_size_y=8) in;
layout(set=0,binding=0) uniform sampler2D source_color;
layout(set=0,binding=1) uniform sampler2D distances;
layout(set=0,binding=2) uniform sampler2D depth_buffer;
layout(set=0,binding=3) uniform sampler2D shadow_map;
layout(set=0,binding=4,rgba16f) uniform writeonly image2D clean;
layout(set=0,binding=5,r32f) uniform writeonly image2D device_depth;
layout(set=0,binding=6,rg16f) uniform writeonly image2D motion;
layout(set=0,binding=7,r8) uniform writeonly image2D validity;
layout(set=0,binding=8,std430) readonly buffer Camera {
    mat4 current_clip;
    mat4 previous_clip;
    uvec2 counts;
    vec2 jitter;
    uvec4 history;
    float camera[14];
    vec2 planes;
    uint enhanced;
    uint rays;
};
// Presentation only. Never alter the six SR inputs or the RT shadow map.
layout(set=0,binding=9,r8) uniform writeonly image2D fallback_mask;

vec3 eye, ahead, left_axis, up_axis;
vec2 tangent, shift;
const float contact_strength = 0.65;
const float reflection_strength = 0.20;
const float bloom_strength = 0.18;
const float fog_strength = 0.14;

float distance_at(vec2 uv) {
    float depth = abs(textureLod(distances, uv, 0.0).r);
    return depth > 1.0 ? depth : 0.0;
}

// Input-resolution equivalent of lighting.gdshader. Positive texture Y
// points down here. Correct the ray and inverse projection for jitter.
const vec2 OFFSETS[8] = {
    vec2(1.0, 0.0), vec2(-1.0, 0.0), vec2(0.0, 1.0), vec2(0.0, -1.0),
    vec2(3.0, 3.0), vec2(-3.0, 3.0), vec2(3.0, -3.0), vec2(-3.0, -3.0)
};

vec3 view_ray(vec2 uv) {
    vec2 slope = ((uv - shift) * 2.0 - 1.0) * tangent;
    return ahead - left_axis * slope.x + up_axis * slope.y;
}

vec2 project_offset(vec3 offset) {
    vec2 plane = vec2(-dot(offset, left_axis), dot(offset, up_axis));
    return shift + 0.5 + 0.5 * plane / (dot(offset, ahead) * tangent);
}

bool in_frame(vec2 uv) {
    return all(greaterThanEqual(uv, vec2(0.0))) && all(lessThan(uv, vec2(1.0)));
}

// Pick the shorter valid one-sided difference at silhouettes. Missing taps
// have zero displacement. Reject a jump on both sides of the same axis.
vec3 surface_edge(vec3 plus, vec3 minus, float limit) {
    float a = length(plus);
    float b = length(minus);
    if (a > 0.0 && a < limit && (b == 0.0 || a <= b)) {
        return plus;
    }
    return b > 0.0 && b < limit ? -minus : vec3(0.0);
}

// Return source UV and confidence. Stop at the first depth crossing and
// reproject once at the sampled surface depth to reject foreground leaks.
vec3 floor_hit(vec3 offset, float depth, vec3 direction, vec2 pixel) {
    float rate = dot(direction, ahead);
    if (rate <= 0.1 || direction.z <= 0.0) {
        return vec3(0.0);
    }
    float travel = depth * 0.04;
    float previous = 0.0;
    for (int i = 0; i < 10; i++) {
        vec2 uv = project_offset(offset + direction * travel);
        if (!in_frame(uv)) {
            break;
        }
        float scene = distance_at(uv);
        if (scene <= depth) {
            break;
        }
        if (scene <= depth + rate * travel) {
            float hit = (scene - depth) / rate;
            if (hit < previous || hit < depth * 0.01) {
                break;
            }
            vec2 refined = project_offset(offset + direction * hit);
            if (!in_frame(refined)) {
                break;
            }
            // Validate the exact color tap, even on a HUD texel boundary.
            refined = (floor(refined / pixel) + 0.5) * pixel;
            float actual = distance_at(refined);
            if (actual <= 0.0) {
                break;
            }
            float confidence = 1.0 - smoothstep(0.01, 0.07, abs(actual - scene) / scene);
            vec2 margin = min(refined, 1.0 - refined);
            confidence *= smoothstep(0.0, 0.06, min(margin.x, margin.y));
            confidence *= 1.0 - smoothstep(1.0, 4.7, hit / depth);
            return vec3(refined, confidence);
        }
        previous = travel;
        travel *= 1.7;
    }
    return vec3(0.0);
}

vec3 light_scene(vec3 input_color, vec2 uv, vec2 pixel) {
    float depth = distance_at(uv);
    if (depth > 0.0) {
        vec3 offset = view_ray(uv) * depth;
        vec3 position = eye + offset;
        vec3 delta[8];
        vec3 glow = vec3(0.0);
        for (int i = 0; i < 8; i++) {
            vec2 tap = uv + OFFSETS[i] * pixel;
            delta[i] = vec3(0.0);
            if (in_frame(tap)) {
                float d = distance_at(tap);
                if (d > 0.0) {
                    delta[i] = eye + view_ray(tap) * d - position;
                    vec3 source = textureLod(source_color, tap, 0.0).rgb;
                    float peak = max(source.r, max(source.g, source.b));
                    float weight = i < 4 ? 0.17 : 0.08;
                    glow += source * smoothstep(0.78, 1.0, peak) * weight;
                }
            }
        }

        float limit = depth * 0.06;
        vec3 dx = surface_edge(delta[0], delta[1], limit);
        vec3 dy = surface_edge(delta[2], delta[3], limit);
        vec3 n = cross(dx, dy);
        n /= max(length(n), 0.000001);
        float contact = 0.0;
        for (int i = 0; i < 8; i++) {
            float dist = length(delta[i]);
            float horizon = dot(n, delta[i]) / max(dist, 0.001);
            contact += max(horizon - 0.08, 0.0) * (1.0 - smoothstep(3.0, 24.0, dist));
        }

        // The source already contains baked and dynamic lighting.
        vec3 color = input_color;
        float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
        color *= 1.0 + 0.10 * (luma - 0.45);
        color *= 1.0 - contact_strength * contact / 8.0;
        if (rays != 0u) {
            color *= 1.0 - 0.42 * textureLod(shadow_map, uv, 0.0).r;
        }

        vec3 incident = normalize(offset);
        float floor_weight = smoothstep(0.96, 0.995, n.z);
        if (floor_weight > 0.0 && incident.z < 0.0 && reflection_strength > 0.0) {
            vec3 hit = floor_hit(offset, depth, reflect(incident, n), pixel);
            if (hit.z > 0.0) {
                vec3 reflected = textureLod(source_color, hit.xy, 0.0).rgb;
                float grazing = 1.0 - clamp(dot(-incident, n), 0.0, 1.0);
                float weight = reflection_strength * floor_weight * hit.z;
                color = mix(color, reflected, weight * (0.25 + 0.75 * grazing * grazing));
            }
        }
        float fog = fog_strength * smoothstep(128.0, 1800.0, length(offset));
        color = mix(color, vec3(0.38, 0.46, 0.56), fog);
        return clamp(color + glow * bloom_strength, vec3(0.0), vec3(1.0));
    }
    return input_color;
}

vec3 to_linear(vec3 c) {
    return mix(pow((c + 0.055) / 1.055, vec3(2.4)), c / 12.92, lessThanEqual(c, vec3(0.04045)));
}

void main() {
    ivec2 px = ivec2(gl_GlobalInvocationID.xy);
    ivec2 size = imageSize(clean);
    if (any(greaterThanEqual(px,size))) return;
    eye = vec3(camera[0], camera[1], camera[2]);
    ahead = vec3(camera[3], camera[4], camera[5]);
    left_axis = vec3(camera[6], camera[7], camera[8]);
    up_axis = -vec3(camera[9], camera[10], camera[11]);
    tangent = vec2(camera[12], camera[13]);
    shift = jitter / vec2(size);
    vec2 uv = (vec2(px) + 0.5) / vec2(size);
    vec3 rgb = texelFetch(source_color,px,0).rgb;
    if (enhanced != 0u) rgb = light_scene(rgb,uv,1.0/vec2(size));
    imageStore(clean,px,vec4(to_linear(rgb),1.0));
    // D32 is the projected forward depth, including alpha-tested cutouts.
    // Always deliver it, including on reset and for unsupported motion.
    float z = texelFetch(depth_buffer,px,0).r;
    imageStore(device_depth,px,vec4(z));
    imageStore(motion,px,vec4(0));
    imageStore(validity,px,vec4(0));
    // Untracked color can cover a valid, stationary depth writer.
    bool untracked = texelFetch(distances,px,0).r < 0.0 || texelFetch(distances,px,0).g > 0.5;
    imageStore(fallback_mask,px,vec4(untracked ? 1.0 : 0.0));
    if (history.x != 0u || untracked) return;
    vec3 ray = view_ray(uv);
    vec4 old;
    if (z == 1.0) {
        old = previous_clip * vec4(ray,0.0);
    } else {
        float forward_z = planes.x / (1.0 - z * (1.0 - planes.x / planes.y));
        old = previous_clip * vec4(eye + forward_z * ray,1.0);
        if (old.z < 0.0 || old.z > old.w) return;
    }
    if (old.w <= 0.0 || any(isnan(old)) || any(isinf(old))) return;
    vec2 previous = old.xy / old.w;
    vec2 now = 2.0 * (uv - shift) - 1.0;
    vec2 velocity = (previous - now) * vec2(size) * 0.5;
    if (any(greaterThan(abs(velocity),vec2(65504.0)))) return;
    imageStore(motion,px,vec4(velocity,0,0));
    if (all(lessThanEqual(abs(previous),vec2(1.0)))) imageStore(validity,px,vec4(1));
}
