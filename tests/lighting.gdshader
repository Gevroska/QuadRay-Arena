shader_type canvas_item;
render_mode unshaded;

// One frame in source texture coordinates, with the bottom row at v = 0.
// Depth is forward distance in game units. Zero excludes a pixel from all effects.
uniform sampler2D depth_map : filter_nearest, repeat_disable;
uniform sampler2D shadow_map : filter_nearest, repeat_disable;
uniform bool use_rays = false;
uniform vec3 eye;
uniform vec3 ahead;
uniform vec3 left_axis;
uniform vec3 up_axis;
uniform vec2 tangent;

uniform float contact_strength : hint_range(0.0, 1.0) = 0.65;
uniform float reflection_strength : hint_range(0.0, 0.5) = 0.20;
uniform float bloom_strength : hint_range(0.0, 0.5) = 0.18;
uniform float fog_strength : hint_range(0.0, 0.5) = 0.14;

const vec2 OFFSETS[8] = {
    vec2(1.0, 0.0), vec2(-1.0, 0.0), vec2(0.0, 1.0), vec2(0.0, -1.0),
    vec2(3.0, 3.0), vec2(-3.0, 3.0), vec2(3.0, -3.0), vec2(-3.0, -3.0)
};

vec3 view_ray(vec2 uv) {
    vec2 slope = (uv * 2.0 - 1.0) * tangent;
    return ahead - left_axis * slope.x + up_axis * slope.y;
}

vec2 project_offset(vec3 offset) {
    vec2 plane = vec2(-dot(offset, left_axis), dot(offset, up_axis));
    return 0.5 + 0.5 * plane / (dot(offset, ahead) * tangent);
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
        float scene = textureLod(depth_map, uv, 0.0).r;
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
            float actual = textureLod(depth_map, refined, 0.0).r;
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

void fragment() {
    vec2 pixel = TEXTURE_PIXEL_SIZE;
    vec2 uv = (floor(UV / pixel) + 0.5) * pixel;
    float depth = textureLod(depth_map, uv, 0.0).r;
    if (depth > 0.0) {
        vec3 offset = view_ray(uv) * depth;
        vec3 position = eye + offset;
        vec3 delta[8];
        vec3 glow = vec3(0.0);
        for (int i = 0; i < 8; i++) {
            vec2 tap = uv + OFFSETS[i] * pixel;
            delta[i] = vec3(0.0);
            if (in_frame(tap)) {
                float d = textureLod(depth_map, tap, 0.0).r;
                if (d > 0.0) {
                    delta[i] = eye + view_ray(tap) * d - position;
                    vec3 source = textureLod(TEXTURE, tap, 0.0).rgb;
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
        vec3 color = COLOR.rgb;
        float luma = dot(color, vec3(0.2126, 0.7152, 0.0722));
        color *= 1.0 + 0.10 * (luma - 0.45);
        color *= 1.0 - contact_strength * contact / 8.0;
        if (use_rays) {
            color *= 1.0 - 0.42 * textureLod(shadow_map, uv, 0.0).r;
        }

        vec3 incident = normalize(offset);
        float floor_weight = smoothstep(0.96, 0.995, n.z);
        if (floor_weight > 0.0 && incident.z < 0.0 && reflection_strength > 0.0) {
            vec3 hit = floor_hit(offset, depth, reflect(incident, n), pixel);
            if (hit.z > 0.0) {
                vec3 reflected = textureLod(TEXTURE, hit.xy, 0.0).rgb;
                float grazing = 1.0 - clamp(dot(-incident, n), 0.0, 1.0);
                float weight = reflection_strength * floor_weight * hit.z;
                color = mix(color, reflected, weight * (0.25 + 0.75 * grazing * grazing));
            }
        }
        float fog = fog_strength * smoothstep(128.0, 1800.0, length(offset));
        color = mix(color, vec3(0.38, 0.46, 0.56), fog);
        COLOR.rgb = clamp(color + glow * bloom_strength, vec3(0.0), vec3(1.0));
    }
}
