#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
layout(set=0, binding=0) uniform sampler2D lighting;
layout(set=0, binding=1) uniform sampler2D linear_depth;
layout(set=0, binding=2) uniform sampler2D device_depth;
layout(set=0, binding=3, std430) readonly buffer Exposure { float stops; uint initialized; uint selected; };
layout(set=0, binding=4) uniform usampler2D primary;
layout(set=0, binding=5) uniform sampler2D radiance;
layout(set=0, binding=6) uniform sampler2D resolved_input;
layout(set=0, binding=7) uniform sampler2D motion_valid;
layout(set=0, binding=8) uniform sampler2D native_clean;
layout(push_constant, std430) uniform Frame {
    vec2 jitter;
    uint world_count;
    uint raw_path;
    vec2 framebuffer_extent;
    uint expected;
    uint reserved;
} frame;
layout(location=0) in vec2 uv;
layout(location=0) out vec4 fragment_color;
layout(location=1) out float distance_out;

vec3 encode_srgb(vec3 x) {
    return mix(1.055 * pow(x, vec3(1.0 / 2.4)) - 0.055,
               12.92 * x, lessThanEqual(x, vec3(0.0031308)));
}

// Interpolate only inside the nearest hit's display class. Raster sky
// cannot cover light already blended into a foreground silhouette.
bool moving_hit(uint id) {
    return frame.world_count != 0u && id >= frame.world_count && id != 0xffffffffu;
}

// The meter publishes its selected ticket even on zero-coverage frames.
bool use_fallback() {
    return frame.expected != 0u && selected != frame.expected;
}

vec3 native_tap(ivec2 tap) {
    if (use_fallback()) return texelFetch(native_clean, tap, 0).rgb;
    return texelFetch(lighting, tap, 0).rgb;
}

float depth_tolerance(float z) {
    return max(0.001, 0.005 * z);
}

const float PLANE_ERROR = 0.0002;

// A steep plane can cross the depth threshold inside one footprint.
// Check the midpoint in reciprocal forward depth, as in the spatial pass.
bool continues_at(ivec2 q, float z, float d, bool moving, bool identity) {
    float back = texelFetch(linear_depth, q, 0).r;
    if (back <= 0.0 || abs(z * (d + back) - 2.0 * d * back) > PLANE_ERROR * d * back) return false;
    uvec4 hit = texelFetch(primary, q, 0);
    return moving_hit(hit.x) == moving && ((hit.w & 1u) != 0u) == identity;
}

// A depth step can coincide with the extrapolated slope on one side.
// Require both continuations where visible and at least one at a border.
bool follows_plane(ivec2 center, ivec2 tap, ivec2 size, float z, float d, bool moving, bool identity) {
    ivec2 a = 2 * center - tap;
    ivec2 b = 2 * tap - center;
    bool before = all(greaterThanEqual(a, ivec2(0))) && all(lessThan(a, size));
    bool after = all(greaterThanEqual(b, ivec2(0))) && all(lessThan(b, size));
    return (before || after) && (!before || continues_at(a, z, d, moving, identity))
        && (!after || continues_at(b, d, z, moving, identity));
}

// A rotating face can pass just in front of another within the ordinary
// depth band. Across moving triangles allow only roundoff or a shared plane.
bool compatible_depth(ivec2 center, ivec2 tap, ivec2 size, float d, uint triangle, bool moving, bool identity) {
    bool seam = moving && texelFetch(primary, center, 0).x != triangle;
    float tolerance = seam ? PLANE_ERROR * distance_out : depth_tolerance(distance_out);
    return abs(d - distance_out) <= tolerance
        || follows_plane(center, tap, size, distance_out, d, moving, identity);
}

bool compatible_side(ivec2 center, ivec2 tap, ivec2 size, bool moving, bool identity) {
    uvec4 hit = texelFetch(primary, tap, 0);
    if (moving_hit(hit.x) != moving || ((hit.w & 1u) != 0u) != identity) return false;
    float d = texelFetch(linear_depth, tap, 0).r;
    return d > 0.0 && compatible_depth(center, tap, size, d, hit.x, moving, identity);
}

// Require both side taps before blending across a corner between faces.
// One thin triangle can still span the diagonal without either side hit.
bool connected_corner(ivec2 center, ivec2 tap, ivec2 size, uint triangle, bool moving, bool identity) {
    if (center.x == tap.x || center.y == tap.y || texelFetch(primary, center, 0).x == triangle) return true;
    return compatible_side(center, ivec2(center.x, tap.y), size, moving, identity)
        && compatible_side(center, ivec2(tap.x, center.y), size, moving, identity);
}

vec3 foreground_rgb(vec2 guide_px, ivec2 size, ivec2 center, bool identity, bool moving) {
    vec2 p = guide_px - 0.5;
    ivec2 base = ivec2(floor(p));
    vec2 f = fract(p);
    vec3 sum = vec3(0.0);
    float weight = 0.0;
    for (int y = 0; y < 2; ++y) for (int x = 0; x < 2; ++x) {
        ivec2 tap = clamp(base + ivec2(x, y), ivec2(0), size - 1);
        float d = texelFetch(linear_depth, tap, 0).r;
        if (d == 0.0) continue;
        uvec4 hit = texelFetch(primary, tap, 0);
        if (((hit.w & 1u) != 0u) != identity || moving_hit(hit.x) != moving) continue;
        if (!compatible_depth(center, tap, size, d, hit.x, moving, identity)) continue;
        if (!connected_corner(center, tap, size, hit.x, moving, identity)) continue;
        float w = (x == 0 ? 1.0 - f.x : f.x) * (y == 0 ? 1.0 - f.y : f.y);
        sum += w * (identity ? texelFetch(radiance, tap, 0).rgb : native_tap(tap));
        weight += w;
    }
    // The nearest hit always contributes at least a quarter of the footprint.
    return sum / weight;
}

// SR only. A newly exposed face may still have a geometric vector.
// Adjacent invalid faces can have nearly identical depth, so recover
// only from this frame's denoised samples on the same triangle.
vec3 current_actor(vec2 guide_px, ivec2 size, ivec2 center, float z, uint triangle) {
    vec2 p = guide_px - 0.5;
    ivec2 base = ivec2(floor(p));
    vec2 f = fract(p);
    vec3 sum = vec3(0.0);
    float weight = 0.0;
    for (int y = 0; y < 2; ++y) for (int x = 0; x < 2; ++x) {
        ivec2 tap = clamp(base + ivec2(x, y), ivec2(0), size - 1);
        uvec4 hit = texelFetch(primary, tap, 0);
        if (hit.x != triangle || (hit.w & 1u) != 0u || texelFetch(motion_valid, tap, 0).r >= 0.5
                || abs(texelFetch(linear_depth, tap, 0).r - z) > 0.01 * z) continue;
        float w = (x == 0 ? 1.0 - f.x : f.x) * (y == 0 ? 1.0 - f.y : f.y);
        sum += w * texelFetch(resolved_input, tap, 0).rgb;
        weight += w;
    }
    return weight > 0.0 ? sum / weight : texelFetch(resolved_input, center, 0).rgb;
}

// Only clean SR input provides a reliable upper envelope. RR must
// never be clipped to the brightness of a single noisy observation.
vec3 limit_sky_bleed(vec3 hdr, vec2 guide_px, ivec2 size, ivec2 center, bool moving) {
    ivec2 base = ivec2(floor(guide_px - 0.5));
    vec3 ceiling = vec3(0.0);
    bool sky = false;
    bool surface = false;
    for (int y = 0; y < 2; ++y) for (int x = 0; x < 2; ++x) {
        ivec2 q = clamp(base + ivec2(x, y), ivec2(0), size - 1);
        vec2 delta = vec2(q) + 0.5 - guide_px;
        if (any(greaterThanEqual(abs(delta), vec2(1.0)))) continue;
        uvec4 hit = texelFetch(primary, q, 0);
        if (hit.x == 0xffffffffu) {
            sky = true;
            continue;
        }
        // A bright mover or a second wall in the footprint must not
        // authorize sky color on the nearest surface.
        float d = texelFetch(linear_depth, q, 0).r;
        if (d <= 0.0 || (hit.w & 1u) != 0u || moving_hit(hit.x) != moving) continue;
        if (!compatible_depth(center, q, size, d, hit.x, moving, false)) continue;
        if (!connected_corner(center, q, size, hit.x, moving, false)) continue;
        surface = true;
        ceiling = max(ceiling, texelFetch(resolved_input, q, 0).rgb);
    }
    return sky && surface ? min(hdr, ceiling) : hdr;
}

// The raster sky uses unjittered triangles. A full viewport can still
// leave an uncovered sliver beside a jittered silhouette. Extend one
// guide texel of surface color there, with depth one for sky replay.
vec3 sky_underlay(vec3 hdr, vec2 guide_px, ivec2 center, ivec2 size, bool native_color, bool sr,
                  out bool identity) {
    identity = false;
    float nearest = 5.0;
    ivec2 surface = center;
    for (int y = -1; y <= 1; ++y) for (int x = -1; x <= 1; ++x) {
        ivec2 q = clamp(center + ivec2(x, y), ivec2(0), size - 1);
        if (q == center || texelFetch(linear_depth, q, 0).r <= 0.0) continue;
        vec2 delta = vec2(q) + 0.5 - guide_px;
        float d = dot(delta, delta);
        if (d >= nearest) continue;
        uvec4 id = texelFetch(primary, q, 0);
        if (id.x == 0xffffffffu) continue;
        identity = (id.w & 1u) != 0u;
        nearest = d;
        surface = q;
    }
    if (surface == center) return hdr;
    // An unlit hit still occludes a more distant bright neighbor.
    if (identity) return texelFetch(radiance, surface, 0).rgb;
    if (native_color) return native_tap(surface);
    // RR has no clean input. Use the aligned reconstructed surface when
    // its output pixel maps back to this same hit.
    if (!sr) {
        ivec2 output_size = textureSize(lighting, 0);
        vec2 scale = vec2(output_size) / vec2(size);
        ivec2 out_px = clamp(ivec2(floor((vec2(surface) + 0.5 - frame.jitter) * scale)),
                             ivec2(0), output_size - 1);
        if (ivec2(floor((vec2(out_px) + 0.5) / scale + frame.jitter)) == surface)
            return texelFetch(lighting, out_px, 0).rgb;
    }
    return texelFetch(resolved_input, surface, 0).rgb;
}

void main() {
    // Rays subtract the input jitter. Sample back on the unjittered grid
    // before compositing HUD and weapons. Upscaled color is already aligned.
    ivec2 size = textureSize(linear_depth, 0);
    bool fallback = use_fallback();
    bool native_color = fallback || (frame.raw_path & 2u) == 0u;
    bool raw_path = (frame.raw_path & 1u) != 0u;
    bool sr = !fallback && (frame.raw_path & 4u) != 0u;
    // At exact jitter ties, use one integer hit for depth, identity and
    // motion. A native fallback can have fewer texels than the framebuffer.
    vec2 extent = frame.framebuffer_extent.x > 0.0 && frame.framebuffer_extent.y > 0.0
        ? frame.framebuffer_extent : vec2(textureSize(lighting, 0));
    vec2 guide_px = gl_FragCoord.xy * vec2(size) / extent + frame.jitter;
    vec2 guide_uv = guide_px / vec2(size);
    ivec2 center = clamp(ivec2(floor(guide_px)), ivec2(0), size - 1);
    distance_out = texelFetch(linear_depth, center, 0).r;
    // A rounded far hit must still occlude the depth-one sky.
    gl_FragDepth = distance_out > 0.0
        ? min(texelFetch(device_depth, center, 0).r, uintBitsToFloat(0x3f7fffffu)) : 1.0;
    uvec4 hit = texelFetch(primary, center, 0);
    bool moving = moving_hit(hit.x);
    if (distance_out > 0.0 && (hit.w & 1u) != 0u) {
        vec3 raw = raw_path ? texelFetch(radiance, center, 0).rgb : foreground_rgb(guide_px, size, center, true, moving);
        fragment_color = vec4(encode_srgb(clamp(raw, 0.0, 1.0)), 1.0);
        return;
    }
    vec3 hdr;
    if (fallback) hdr = textureLod(native_clean, guide_uv, 0.0).rgb;
    else if (raw_path) hdr = texelFetch(radiance, center, 0).rgb;
    else hdr = texture(lighting, native_color ? guide_uv : uv).rgb;
    vec4 depths = textureGather(linear_depth, guide_uv);
    bool has_sky = any(equal(depths, vec4(0.0)));
    if (!raw_path && distance_out == 0.0 && hit.x == 0xffffffffu) {
        if ((frame.raw_path & 8u) != 0u) {
            bool identity;
            hdr = sky_underlay(hdr, guide_px, center, size, native_color, sr, identity);
            if (identity) {
                fragment_color = vec4(encode_srgb(clamp(hdr, 0.0, 1.0)), 1.0);
                return;
            }
        } else if (has_sky && any(greaterThan(depths, vec4(0.0)))) {
            // A blended sky needs the environment beneath it. A primary
            // miss has constant radiance even on the noisy RR route.
            hdr = texelFetch(radiance, center, 0).rgb;
        }
    } else if (!raw_path && sr && distance_out > 0.0 && has_sky && any(greaterThan(depths, vec4(0.0)))) {
        hdr = limit_sky_bleed(hdr, guide_px, size, center, moving);
    }
    if (!raw_path && native_color && distance_out > 0.0) {
        // The native filters already separate movers from the world. Keep
        // that separation when undoing jitter on both sides of a silhouette.
        bool mixed = has_sky || any(greaterThan(abs(depths - distance_out), vec4(depth_tolerance(distance_out))))
            || any(notEqual(textureGather(primary, guide_uv, 3) & uvec4(1u), uvec4(0u)));
        if (!mixed && frame.world_count != 0u) {
            uvec4 ids = textureGather(primary, guide_uv, 0);
            mixed = any(notEqual(greaterThanEqual(ids, uvec4(frame.world_count)), bvec4(moving)));
            // Reuse the two gathers. Only a moving seam with a depth
            // change needs the per-tap plane check inside the usual band.
            if (moving && any(notEqual(ids, uvec4(hit.x))))
                mixed = mixed || any(greaterThan(abs(depths - distance_out), vec4(PLANE_ERROR * distance_out)));
        }
        if (mixed) hdr = foreground_rgb(guide_px, size, center, false, moving);
    }
    if (!native_color && sr && moving && distance_out > 0.0 && texelFetch(motion_valid, center, 0).r < 0.5)
        hdr = current_actor(guide_px, size, center, distance_out, hit.x);
    vec3 x = max(hdr, vec3(0.0)) * exp2(stops);
    fragment_color = vec4(encode_srgb(x / (1.0 + x)), 1.0);
}
