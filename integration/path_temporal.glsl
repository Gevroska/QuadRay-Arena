#version 460
// SPDX-License-Identifier: GPL-2.0-or-later

// One invocation owns one pixel. Read the previous frame only from the other
// bank. Publish these four images together after the compute write barrier.
layout(local_size_x=8, local_size_y=8) in;
layout(set=0, binding=0) uniform sampler2D radiance;
layout(set=0, binding=1) uniform sampler2D depth;
layout(set=0, binding=2) uniform sampler2D normals;
layout(set=0, binding=3) uniform sampler2D diffuse;
layout(set=0, binding=4) uniform sampler2D motion;
layout(set=0, binding=5) uniform sampler2D validity;
layout(set=0, binding=6) uniform sampler2D expected_depth;
layout(set=0, binding=7) uniform usampler2D primary;
layout(set=0, binding=8) uniform sampler2D previous_color;
layout(set=0, binding=9) uniform sampler2D previous_depth;
layout(set=0, binding=10) uniform sampler2D previous_normals;
layout(set=0, binding=11) uniform sampler2D previous_diffuse;
layout(set=0, binding=12, rgba16f) uniform writeonly image2D accumulated;
layout(set=0, binding=13, r32f) uniform writeonly image2D saved_depth;
layout(set=0, binding=14, rgba16f) uniform writeonly image2D saved_normals;
layout(set=0, binding=15, rgba16f) uniform writeonly image2D saved_diffuse;
layout(push_constant, std430) uniform Temporal {
    vec2 previous_jitter_minus_current;
    uint reset;
    uint world_count;
} pc;

const float MAX_HISTORY = 16.0;
const float MAX_HDR = 65504.0;
const float DEPTH_FLOOR = 0.001;
const float DEPTH_SCALE = 0.005;
const float PLANE_LIMIT = 0.03;
const float PLANE_ERROR = 0.0001;
const float PLANE_ROUGHNESS = 0.40;
const float PLANE_MAX_MOTION = 0.5;
const float PLANE_FLOW_ERROR = 0.002;
const float PLANE_TANGENT_ERROR = 0.001;
const float NORMAL_MIN = 0.95;
const float ROUGHNESS_LIMIT = 0.08;
const float ALBEDO_LIMIT = 0.08;
const float MIN_TEXTURE_WEIGHT = 0.5;
const float MAX_TEXTURE_BIAS = 0.02;
const float FIREFLY_GAIN = 8.0;
const float FIREFLY_FLOOR = 0.25;
const float FIREFLY_SUPPORT = 4.0;

bool finite4(vec4 x) { return !any(isnan(x)) && !any(isinf(x)); }
float peak(vec3 x) { return max(max(x.r,x.g),x.b); }

// Transport a tap to the receiving texel before averaging. A common
// irradiance then retains diffuse texture. The floor bounds sensitivity
// near black. Keep glossy radiance unscaled and bypass primary emitters.
const float DIFFUSE_FLOOR = 0.01;
bool similar_diffuse(vec3 a, vec3 b) {
    vec3 delta = abs(a-b);
    return peak(delta) <= ALBEDO_LIMIT
        && all(lessThanEqual(3.0*delta,a+b+vec3(2.0*DIFFUSE_FLOOR)));
}

vec3 at_center(vec3 rgb, vec3 a, vec3 b, float roughness) {
    // Fade both reflectances toward the same midpoint. Swapping the
    // endpoints must invert the correction even at intermediate gloss.
    float t = smoothstep(0.10,0.40,roughness);
    vec3 mid = 0.5*(a+b);
    vec3 ratio = (mix(mid,a,t)+vec3(DIFFUSE_FLOOR))/(mix(mid,b,t)+vec3(DIFFUSE_FLOOR));
    return rgb*ratio;
}

bool valid_guides(float z, vec4 n, vec4 a) {
    if (isnan(z) || isinf(z) || z < 0.0 || !finite4(n) || !finite4(a)) return false;
    if (z == 0.0) return n == vec4(0.0) && a == vec4(0.0);
    return abs(dot(n.xyz,n.xyz)-1.0) < 0.01 && n.w >= 0.0 && n.w <= 1.0
        && all(greaterThanEqual(a.rgb,vec3(0.0)));
}

bool same_material(vec4 n, vec4 a, vec4 other_n, vec4 other_a) {
    if (a.a != 1.0 || other_a.a != 1.0) return false;
    return dot(n.xyz,other_n.xyz) >= NORMAL_MIN && abs(n.w-other_n.w) <= ROUGHNESS_LIMIT
        && similar_diffuse(a.rgb,other_a.rgb);
}

bool matches(float target, vec4 n, vec4 a, float z, vec4 other_n, vec4 other_a) {
    if (!valid_guides(z,other_n,other_a)) return false;
    if (target == 0.0 || z == 0.0) return target == z;
    return abs(z-target) <= max(DEPTH_FLOOR,DEPTH_SCALE*target)
        && same_material(n,a,other_n,other_a);
}

// Fit normalized reciprocal depth to the current frame only. A matching
// material on the other side of a step must not define the slope by itself.
bool support(ivec2 q, float z, vec4 n, vec4 a, vec2 delta, bool moving, out float slope) {
    // A brush flush with the wall can share its material, depth and camera
    // motion. Do not let either surface validate the other's slope.
    uint id = texelFetch(primary,q,0).x;
    if (id == 0xffffffffu || (id >= pc.world_count) != moving) return false;
    float d = texelFetch(depth,q,0).r;
    vec4 m = texelFetch(normals,q,0);
    vec4 b = texelFetch(diffuse,q,0);
    if (!(d > 0.0 && abs(d-z) <= PLANE_LIMIT*z && m.w >= PLANE_ROUGHNESS)
        || !valid_guides(d,m,b) || !same_material(n,a,m,b)) return false;
    slope = z/d-1.0;
    if (delta != vec2(0.0)) {
        // A translation parallel to the image plane preserves forward depth.
        // Motion in pixels times depth is constant, up to RG16F rounding.
        float target = texelFetch(expected_depth,q,0).r;
        vec2 v = texelFetch(motion,q,0).rg;
        if (!(texelFetch(validity,q,0).r > 0.5 && abs(target-d) <= PLANE_ERROR*d
            && length(v-delta*(z/d)) <= PLANE_FLOW_ERROR*length(delta))) return false;
    }
    return true;
}

bool jitter_plane(ivec2 p, ivec2 size, vec2 old, float z, float target, vec4 n, vec4 a,
                  vec2 delta, bool moving) {
    vec2 shift = old-vec2(p);
    if (z <= 0.0 || abs(target-z) > PLANE_ERROR*z || shift == vec2(0.0)
        || any(greaterThanEqual(abs(shift),vec2(1.0)))) return false;
    ivec2 dir = ivec2(sign(shift));
    vec2 gradient = vec2(0.0);
    for (int axis=0; axis<2; ++axis) {
        if (dir[axis] == 0 && delta == vec2(0.0)) continue;
        if (p[axis] == 0 || p[axis] == size[axis]-1) return false;
        ivec2 unit = axis == 0 ? ivec2(1,0) : ivec2(0,1);
        float front, back;
        if (!support(p+unit,z,n,a,delta,moving,front) || !support(p-unit,z,n,a,delta,moving,back)
            || abs(front+back) > 2.0*PLANE_ERROR) return false;
        gradient[axis] = 0.5*(front-back);
    }
    // Only motion along a depth contour preserves the reciprocal-depth
    // gradient used below. Fit both axes even if jitter cancels one shift.
    if (abs(dot(gradient,delta)) > PLANE_TANGENT_ERROR*length(gradient)*length(delta)) return false;
    if (dir.x != 0 && dir.y != 0) {
        float corner;
        if (!support(p+dir,z,n,a,delta,moving,corner)
            || abs(corner-dot(gradient,vec2(dir))) > PLANE_ERROR) return false;
    }
    // Recheck even the taps inside the ordinary depth tolerance. A single
    // off-plane tap invalidates the entire lookup, regardless of its weight.
    for (int y=0; y<=abs(dir.y); ++y) for (int x=0; x<=abs(dir.x); ++x) {
        ivec2 q = p+ivec2(x,y)*dir;
        float d = texelFetch(previous_depth,q,0).r;
        float predicted = 1.0+dot(gradient,vec2(q)-old);
        if (!(d > 0.0 && abs(d-target) <= PLANE_LIMIT*target
            && abs(target/d-predicted) <= PLANE_ERROR)) return false;
    }
    return true;
}

// Validate the current footprint only when recovering partial history
// during a small pan. The center already passed the motion and guide tests.
// A moving brush, hole, slope or inconsistent projection vetoes recovery.
bool flat_flow(ivec2 p, ivec2 base, vec2 f, vec2 delta, float z, vec4 n) {
    for (int y=0; y<2; ++y) for (int x=0; x<2; ++x) {
        ivec2 q = base+ivec2(x,y);
        if (q == p || (x == 1 && f.x == 0.0) || (y == 1 && f.y == 0.0)) continue;
        if (texelFetch(primary,q,0).x >= pc.world_count || !(texelFetch(validity,q,0).r > 0.5))
            return false;
        float d = texelFetch(depth,q,0).r;
        vec4 a = texelFetch(diffuse,q,0);
        if (a.a != 1.0 || texelFetch(normals,q,0) != n || !valid_guides(d,n,a)
            || !(abs(d-z) <= PLANE_ERROR*z
                 && abs(texelFetch(expected_depth,q,0).r-d) <= PLANE_ERROR*d
                 && length(texelFetch(motion,q,0).rg-delta) <= PLANE_FLOW_ERROR*length(delta)))
            return false;
    }
    return true;
}

// Primary triangle indices are local to this frame. Only compare adjacent
// moving hits, with a second sample on the opposite side to distinguish a
// jump from a smooth velocity gradient across triangles. Projected depth
// divided by current depth also varies smoothly on a moving plane.
vec3 actor_flow(ivec2 p, float z) {
    if (!(texelFetch(validity,p,0).r > 0.5)) return vec3(0.0);
    vec3 v = vec3(texelFetch(motion,p,0).rg,texelFetch(expected_depth,p,0).r/z);
    return v.z > 0.0 && finite4(vec4(v,0.0)) ? v : vec3(0.0);
}

bool actor_axis(ivec2 p, ivec2 size, ivec2 axis, float z, uint id, vec3 center) {
    // At an image boundary a missing diagonal has no opposite sample.
    // Clamping one coordinate would measure curvature on another line.
    ivec2 l = p-axis;
    ivec2 r = p+axis;
    if (any(lessThan(l,ivec2(0))) || any(greaterThanEqual(l,size))) l = p;
    if (any(lessThan(r,ivec2(0))) || any(greaterThanEqual(r,size))) r = p;
    uint li = texelFetch(primary,l,0).x;
    uint ri = texelFetch(primary,r,0).x;
    bool left = li >= pc.world_count && li != 0xffffffffu;
    bool right = ri >= pc.world_count && ri != 0xffffffffu;
    if ((!left || li == id) && (!right || ri == id)) return false;
    float lz = texelFetch(depth,l,0).r;
    float rz = texelFetch(depth,r,0).r;
    left = left && abs(lz-z) <= PLANE_LIMIT*z;
    right = right && abs(rz-z) <= PLANE_LIMIT*z;
    vec3 a = left ? actor_flow(l,lz) : center;
    vec3 b = right ? actor_flow(r,rz) : center;
    bool test_a = left && li != id;
    bool test_b = right && ri != id;
    if ((test_a && (a.z == 0.0) != (center.z == 0.0))
        || (test_b && (b.z == 0.0) != (center.z == 0.0))) return true;
    if (center.z == 0.0) return false;
    // Allow a quarter pixel, plus room for half-precision motion at high
    // speed. Without two valid samples there is no measured curvature.
    vec2 tolerance = vec2(0.25)+0.002*abs(center.xy);
    vec3 limit = vec3(tolerance,DEPTH_SCALE*center.z);
    vec3 da = a-center;
    vec3 db = b-center;
    vec3 gap = max(test_a ? abs(da) : vec3(0.0),test_b ? abs(db) : vec3(0.0));
    if (left && right && a.z > 0.0 && b.z > 0.0)
        gap = min(gap,abs(da+db));
    return any(greaterThan(gap,limit));
}


// Reject the whole bilinear footprint at a silhouette. Only a diffuse
// discontinuity on a constant-depth world surface may drop individual taps.
bool reproject(ivec2 p, ivec2 size, float z, vec4 n, vec4 a, float tag,
               vec3 current, out vec4 history) {
    if (pc.reset != 0u || tag == 3.0) return false;
    if (!(texelFetch(validity,p,0).r > 0.5)) return false;
    vec2 delta = texelFetch(motion,p,0).rg;
    vec2 old = vec2(p) + delta + pc.previous_jitter_minus_current;
    float target = texelFetch(expected_depth,p,0).r;
    if (!finite4(vec4(old,target,0.0)) || target < 0.0 || (target == 0.0) != (z == 0.0)
        || any(lessThan(old,vec2(0.0))) || any(greaterThan(old,vec2(size-1)))) return false;

    ivec2 base = ivec2(floor(old));
    vec2 f = fract(old);
    vec3 rgb = vec3(0.0);
    vec3 prior_normal = vec3(0.0);
    float age = MAX_HISTORY;
    float center_age = 1.0;
    float inverse_age = 0.0;
    bool check_plane = false;
    bool texture_edge = false;
    bool flat_world = tag == 1.0 && z > 0.0 && length(delta) <= PLANE_MAX_MOTION && n.w >= PLANE_ROUGHNESS
        && abs(target-z) <= PLANE_ERROR*z && all(lessThan(abs(old-vec2(p)),vec2(1.0)));
    bool stationary = flat_world && delta == vec2(0.0);
    float coverage = 0.0;
    vec3 projected_diffuse = vec3(0.0);
    float roughness = n.w;
    for (int y=0; y<2; ++y) for (int x=0; x<2; ++x) {
        float weight = (x == 0 ? 1.0-f.x : f.x) * (y == 0 ? 1.0-f.y : f.y);
        if (weight <= 0.0) continue;
        ivec2 q = base + ivec2(x,y);
        vec4 old_n = texelFetch(previous_normals,q,0);
        vec4 old_a = texelFetch(previous_diffuse,q,0);
        // A newly visible wall may have the same material and nearly the
        // same depth as the brush that covered it. Reject even one such tap.
        if (old_a.a != tag) return false;
        old_a.a = a.a;
        float d = texelFetch(previous_depth,q,0).r;
        // Check every tap, including those discarded for albedo. Require
        // identical stored normals and roughness for partial coverage.
        stationary = stationary && old_n == n;
        flat_world = flat_world && old_n == n && abs(d-target) <= PLANE_ERROR*target;
        vec4 tap = texelFetch(previous_color,q,0);
        if (!finite4(tap) || tap.a < 1.0 || tap.a > MAX_HISTORY
            || any(lessThan(tap.rgb,vec3(0.0)))) return false;
        roughness = min(roughness,old_n.w);
        if (!matches(target,n,a,d,old_n,old_a)) {
            if (!valid_guides(d,old_n,old_a)) return false;
            if (flat_world && !similar_diffuse(a.rgb,old_a.rgb)) {
                texture_edge = true;
                continue;
            }
            // Reconsider depth only for jitter or a small lateral step.
            if (length(delta) > PLANE_MAX_MOTION || roughness < PLANE_ROUGHNESS
                || !same_material(n,a,old_n,old_a)) return false;
            check_plane = true;
        }
        if (tag == 2.0) prior_normal += weight*old_n.xyz;
        coverage += weight;
        projected_diffuse += weight*at_center(old_a.rgb,a.rgb,old_a.rgb,min(n.w,old_n.w));
        rgb += weight*at_center(tap.rgb,a.rgb,old_a.rgb,min(n.w,old_n.w));
        age = min(age,tap.a);
        inverse_age += weight/tap.a;
        if (q == p) center_age = tap.a;
    }
    if (texture_edge) {
        if (!flat_world || check_plane || coverage < MIN_TEXTURE_WEIGHT) return false;
        // With unit lighting, the diffuse floor can bias dark channels.
        // Bound that error before reusing a short, renormalized history.
        vec3 expected = coverage*a.rgb;
        if (any(greaterThan(abs(projected_diffuse-expected),MAX_TEXTURE_BIAS*expected))) return false;
        rgb /= coverage;
        if (delta == vec2(0.0)) {
            age = min(age,3.0);
        } else {
            if (!flat_flow(p,base,f,delta,z,n)) return false;
            // Undo the bounded diffuse-floor bias on nonzero channels.
            // Limit the previous estimate to half the blend and reject
            // lighting changes even when local variance is high.
            rgb *= mix(vec3(1.0),expected/max(projected_diffuse,vec3(1e-12)),
                       greaterThan(expected,vec3(0.0)));
            if (any(greaterThan(abs(rgb-current),0.125*(rgb+current)+vec3(0.01)))) return false;
            age = 1.0;
        }
    } else if (stationary && age < center_age && (flat_world || check_plane
            || jitter_plane(p,size,old,z,target,n,a,delta,false))) {
        // Even a small step can pass ordinary depth tolerance. Require a
        // plane fit for extra history on slopes. When check_plane is set,
        // the mandatory fit below still vetoes the entire lookup on failure.
        // Treat reciprocal age as relative noise variance. Its
        // weighted mean bounds the variance of the blend even for
        // correlated taps. A newly revealed center must still rebuild
        // its own history one frame at a time, even beside older taps.
        age = min(center_age,max(age,coverage/inverse_age));
    }
    if (check_plane && (roughness < PLANE_ROUGHNESS
        || !jitter_plane(p,size,old,z,target,n,a,delta,tag == 2.0))) return false;
    // Primary motion cannot track reflected objects or moving illumination.
    float limit = (z > 0.0 && n.w < 0.1) || dot(delta,delta) > 64.0 ? 4.0 : MAX_HISTORY;
    if (tag == 2.0) {
        // A rotating pickup can keep its pivot at the same screen pixel.
        // Estimate the turn at the reprojected point, not at each corner.
        // For constant motion, an EMA of age N lags by N-1 steps on average.
        // Keep that lag within the existing normal gate in chord distance.
        vec3 change = normalize(n.xyz) - normalize(prior_normal);
        float step2 = dot(change,change);
        float budget2 = 2.0*(1.0-NORMAL_MIN);
        float lag = min(age+1.0,limit)-1.0;
        if (step2*lag*lag > budget2)
            limit = max(2.0,1.0+floor(sqrt(budget2/step2)));
    }
    history = vec4(rgb,min(age+1.0,limit));
    return true;
}

float mirror_albedo(uint word) {
    float root = (float((word >> 22) & 255u)-1.0)/254.0;
    return root*root;
}

// Reflected objects can move behind a stationary primary guide. Use only
// current radiance on the same reflected triangle. A diagonal must have
// both supporting sides so a one-pixel obstruction cannot leak across it.
vec3 mirror_resolve(ivec2 p, ivec2 size, float z, vec3 normal, uint word, vec3 center) {
    float a = mirror_albedo(word);
    vec3 sum = center;
    float weight = 1.0;
    bvec4 sides = bvec4(false);
    const ivec2 offsets[8] = ivec2[8](
        ivec2(-1,0), ivec2(1,0), ivec2(0,-1), ivec2(0,1),
        ivec2(-1,-1), ivec2(1,-1), ivec2(-1,1), ivec2(1,1));
    for (int i=0; i<8; ++i) {
        ivec2 dir = offsets[i];
        if (i >= 4 && (!sides[dir.x < 0 ? 0 : 1] || !sides[dir.y < 0 ? 2 : 3])) continue;
        ivec2 q = p+dir;
        if (any(lessThan(q,ivec2(0))) || any(greaterThanEqual(q,size))) continue;
        uint other = texelFetch(primary,q,0).w;
        if ((other & 0x3fc00000u) == 0u || ((word ^ other) & 0xc03fffffu) != 0u) continue;
        float d = texelFetch(depth,q,0).r;
        vec4 n = texelFetch(normals,q,0);
        if (!(d > 0.0 && abs(d-z) <= max(DEPTH_FLOOR,DEPTH_SCALE*z)
                && dot(n.xyz,normal) > 0.999 && n.w == 0.0)) continue;
        float b = mirror_albedo(other);
        float ratio = (a+DIFFUSE_FLOOR)/(b+DIFFUSE_FLOOR);
        if (ratio < 0.5 || ratio > 2.0) continue;
        vec3 c = texelFetch(radiance,q,0).rgb;
        if (!finite4(vec4(c,0.0))) continue;
        if (i < 4) sides[i] = true;
        float w = i < 4 ? 1.0 : 0.75;
        sum += w*ratio*max(c,vec3(0.0));
        weight += w;
    }
    return min(sum/weight,vec3(MAX_HDR));
}

// A rough floor at a shallow viewing angle can lose six of eight taps
// to the flat depth threshold. Confirm its slope on the other side of
// the center before using a distant world tap for this frame's moments.
// Reprojection and the actor boundary checks keep their own thresholds.
bool neighborhood_match(ivec2 opposite, ivec2 size, bool moving, float z, vec4 n, vec4 a,
        float d, vec4 m, vec4 b) {
    if (matches(z,n,a,d,m,b)) return true;
    if (moving || n.w < PLANE_ROUGHNESS || m.w < PLANE_ROUGHNESS
        || !(d > 0.0 && abs(d-z) <= PLANE_LIMIT*z) || !valid_guides(d,m,b)
        || !same_material(n,a,m,b) || any(lessThan(opposite,ivec2(0)))
        || any(greaterThanEqual(opposite,size))) return false;
    float back;
    return support(opposite,z,n,a,vec2(0.0),false,back)
        && abs(z/d - 1.0 + back) <= 2.0*PLANE_ERROR;
}

void main() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    ivec2 size = imageSize(accumulated);
    if (any(greaterThanEqual(p,size))) return;
    float z = texelFetch(depth,p,0).r;
    vec4 n = texelFetch(normals,p,0);
    vec4 a = texelFetch(diffuse,p,0);
    vec3 current = texelFetch(radiance,p,0).rgb;
    bool sane = valid_guides(z,n,a) && finite4(vec4(current,0.0));
    // A negative sentinel invalidates this pixel next frame, including for sky.
    imageStore(saved_depth,p,vec4(sane ? z : -1.0));
    imageStore(saved_normals,p,sane ? n : vec4(0.0));
    // Private diffuse tags 1 and 2 allow filtering inside the world and
    // moving geometry respectively. Tag 3 excludes both sides of a motion
    // discontinuity from spatial taps and current and next-frame reuse.
    uvec4 hit = texelFetch(primary,p,0);
    uint id = hit.x;
    float tag = a.a == 1.0 && id >= pc.world_count && id != 0xffffffffu ? 2.0 : a.a;
    if (sane && tag == 2.0 && z > 0.0) {
        vec3 flow = actor_flow(p,z);
        // The variance box can include diagonal neighbors. A moving highlight
        // touching only a corner can also keep stale history inside that box.
        if (actor_axis(p,size,ivec2(1,0),z,id,flow)
            || actor_axis(p,size,ivec2(0,1),z,id,flow)
            || actor_axis(p,size,ivec2(1,1),z,id,flow)
            || actor_axis(p,size,ivec2(1,-1),z,id,flow)) tag = 3.0;
    }
    imageStore(saved_diffuse,p,sane ? vec4(a.rgb,tag) : vec4(0.0));
    if (!sane) {
        imageStore(accumulated,p,vec4(0.0,0.0,0.0,1.0));
        return;
    }
    current = max(current,vec3(0.0));
    if ((hit.w & 0x3fc00000u) != 0u && z > 0.0 && n.w == 0.0 && tag == 0.0) {
        vec3 resolved = mirror_resolve(p,size,z,n.xyz,hit.w,current);
        imageStore(accumulated,p,vec4(resolved,1.0));
        return;
    }
    vec3 sum = vec3(0.0);
    vec3 squares = vec3(0.0);
    float count = 0.0;
    float brightest = 0.0;
    float runner_up = 0.0;
    vec3 strongest = vec3(0.0);
    // The path scene has constant sky radiance. Only surface hits need a
    // neighborhood estimate. Never mix shadow or radiance into the guides.
    if (z > 0.0) {
        // Visit the four sides before the diagonals. As in the spatial pass,
        // a corner across a cutout cannot support a highlight or widen the
        // variance box. Reuse the side tests without fetching guides twice.
        const ivec2 offsets[8] = ivec2[8](
            ivec2(-1,0), ivec2(1,0), ivec2(0,-1), ivec2(0,1),
            ivec2(-1,-1), ivec2(1,-1), ivec2(-1,1), ivec2(1,1));
        bvec4 sides = bvec4(false);
        for (int i=0; i<8; ++i) {
            ivec2 dir = offsets[i];
            if (i >= 4 && (!(dir.x < 0 ? sides.x : sides.y)
                        || !(dir.y < 0 ? sides.z : sides.w))) continue;
            ivec2 q = p + dir;
            if (any(lessThan(q,ivec2(0))) || any(greaterThanEqual(q,size))) continue;
            vec4 other_n = texelFetch(normals,q,0);
            vec4 other_a = texelFetch(diffuse,q,0);
            if (!neighborhood_match(p-dir,size,id >= pc.world_count,z,n,a,
                    texelFetch(depth,q,0).r,other_n,other_a)) continue;
            // Compatible guides alone can mix a pickup with a nearby wall,
            // widening the variance box enough to retain a stale highlight.
            // Both are positive-depth hits. Compare classes, never mesh IDs.
            if ((texelFetch(primary,q,0).x >= pc.world_count) != (id >= pc.world_count)) continue;
            vec3 c = texelFetch(radiance,q,0).rgb;
            if (!finite4(vec4(c,0.0))) continue;
            if (i < 4) sides[i] = true;
            c = at_center(max(c,vec3(0.0)),a.rgb,other_a.rgb,min(n.w,other_n.w));
            // Hold the strongest tap out of both moments. Subtracting its
            // square later can erase the variance of all the dimmer taps.
            float value = peak(c);
            runner_up = max(runner_up,min(brightest,value));
            if (value > brightest) {
                vec3 previous = strongest;
                strongest = c;
                c = previous;
                brightest = value;
            }
            sum += c;
            squares += c*c;
            count += 1.0;
        }
    }
    // Limit only extreme isolated samples, preserving chromaticity. This
    // biases rare highlights but prevents a single path poisoning many frames.
    float ceiling = FIREFLY_GAIN*brightest + FIREFLY_FLOOR;
    if (count >= FIREFLY_SUPPORT && peak(current) > ceiling) current *= ceiling/peak(current);
    vec4 history;
    float age = 1.0;
    if (reproject(p,size,z,n,a,tag,current,history)) {
        // A single noisy neighbor must not authorize stale lighting at
        // this pixel. The center and all other taps can support a real edge.
        float tap_ceiling = FIREFLY_GAIN*max(peak(current),runner_up) + FIREFLY_FLOOR;
        if (count >= FIREFLY_SUPPORT && brightest > tap_ceiling) strongest *= tap_ceiling/brightest;
        sum += strongest;
        squares += strongest*strongest;
        vec3 mean = (sum + current)/(count+1.0);
        vec3 variance = (squares + current*current)/(count+1.0) - mean*mean;
        vec3 radius = 2.0*sqrt(max(variance,vec3(0.0))) + 0.125*mean + 0.01;
        vec3 offset = history.rgb-mean;
        // Drop stale lighting outright outside the expanded variance box.
        // Otherwise clip it to the inner box before averaging in linear HDR.
        if (all(lessThanEqual(abs(offset),2.0*radius))) {
            age = history.a;
            vec3 clipped = max(mean+clamp(offset,-radius,radius),vec3(0.0));
            current = mix(clipped,current,1.0/age);
        }
    }
    imageStore(accumulated,p,vec4(clamp(current,vec3(0.0),vec3(MAX_HDR)),age));
}
