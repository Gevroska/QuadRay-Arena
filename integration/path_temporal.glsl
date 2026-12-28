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
layout(set=0, binding=7) uniform sampler2D previous_color;
layout(set=0, binding=8) uniform sampler2D previous_depth;
layout(set=0, binding=9) uniform sampler2D previous_normals;
layout(set=0, binding=10) uniform sampler2D previous_diffuse;
layout(set=0, binding=11, rgba16f) uniform writeonly image2D accumulated;
layout(set=0, binding=12, r32f) uniform writeonly image2D saved_depth;
layout(set=0, binding=13, rgba16f) uniform writeonly image2D saved_normals;
layout(set=0, binding=14, rgba16f) uniform writeonly image2D saved_diffuse;
layout(push_constant, std430) uniform Temporal {
    vec2 previous_jitter_minus_current;
    uint reset;
    uint reserved;
} pc;

const float MAX_HISTORY = 16.0;
const float MAX_HDR = 65504.0;
const float DEPTH_FLOOR = 0.001;
const float DEPTH_SCALE = 0.005;
const float NORMAL_MIN = 0.95;
const float ROUGHNESS_LIMIT = 0.08;
const float ALBEDO_LIMIT = 0.08;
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

bool matches(float target, vec4 n, vec4 a, float z, vec4 other_n, vec4 other_a) {
    if (!valid_guides(z,other_n,other_a)) return false;
    if (target == 0.0 || z == 0.0) return target == z;
    if (a.a != 1.0 || other_a.a != 1.0) return false;
    return abs(z-target) <= max(DEPTH_FLOOR,DEPTH_SCALE*target)
        && dot(n.xyz,other_n.xyz) >= NORMAL_MIN && abs(n.w-other_n.w) <= ROUGHNESS_LIMIT
        && similar_diffuse(a.rgb,other_a.rgb);
}

// Reject the whole bilinear footprint at a silhouette. Renormalizing isolated
// surviving taps could keep pulling old foreground into newly visible pixels.
bool reproject(ivec2 p, ivec2 size, float z, vec4 n, vec4 a, out vec4 history) {
    if (pc.reset != 0u) return false;
    if (!(texelFetch(validity,p,0).r > 0.5)) return false;
    vec2 delta = texelFetch(motion,p,0).rg;
    vec2 old = vec2(p) + delta + pc.previous_jitter_minus_current;
    float target = texelFetch(expected_depth,p,0).r;
    if (!finite4(vec4(old,target,0.0)) || target < 0.0 || (target == 0.0) != (z == 0.0)
        || any(lessThan(old,vec2(0.0))) || any(greaterThan(old,vec2(size-1)))) return false;

    ivec2 base = ivec2(floor(old));
    vec2 f = fract(old);
    vec3 rgb = vec3(0.0);
    float age = MAX_HISTORY;
    for (int y=0; y<2; ++y) for (int x=0; x<2; ++x) {
        float weight = (x == 0 ? 1.0-f.x : f.x) * (y == 0 ? 1.0-f.y : f.y);
        if (weight <= 0.0) continue;
        ivec2 q = base + ivec2(x,y);
        vec4 old_n = texelFetch(previous_normals,q,0);
        vec4 old_a = texelFetch(previous_diffuse,q,0);
        if (!matches(target,n,a,texelFetch(previous_depth,q,0).r,old_n,old_a)) return false;
        vec4 tap = texelFetch(previous_color,q,0);
        if (!finite4(tap) || tap.a < 1.0 || tap.a > MAX_HISTORY
            || any(lessThan(tap.rgb,vec3(0.0)))) return false;
        rgb += weight*at_center(tap.rgb,a.rgb,old_a.rgb,min(n.w,old_n.w));
        age = min(age,tap.a);
    }
    // Primary motion cannot track reflected objects or moving illumination.
    float limit = (z > 0.0 && n.w < 0.1) || dot(delta,delta) > 64.0 ? 4.0 : MAX_HISTORY;
    history = vec4(rgb,min(age+1.0,limit));
    return true;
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
    imageStore(saved_diffuse,p,sane ? a : vec4(0.0));
    if (!sane) {
        imageStore(accumulated,p,vec4(0.0,0.0,0.0,1.0));
        return;
    }
    current = max(current,vec3(0.0));
    vec3 sum = vec3(0.0);
    vec3 squares = vec3(0.0);
    float count = 0.0;
    float brightest = 0.0;
    // The path scene has constant sky radiance. Only surface hits need a
    // neighborhood estimate. Never mix shadow or radiance into the guides.
    if (z > 0.0) {
        for (int y=-1; y<=1; ++y) for (int x=-1; x<=1; ++x) {
            ivec2 q = p + ivec2(x,y);
            if (q == p || any(lessThan(q,ivec2(0))) || any(greaterThanEqual(q,size))) continue;
            vec4 other_n = texelFetch(normals,q,0);
            vec4 other_a = texelFetch(diffuse,q,0);
            if (!matches(z,n,a,texelFetch(depth,q,0).r,other_n,other_a)) continue;
            vec3 c = texelFetch(radiance,q,0).rgb;
            if (!finite4(vec4(c,0.0))) continue;
            c = at_center(max(c,vec3(0.0)),a.rgb,other_a.rgb,min(n.w,other_n.w));
            brightest = max(brightest,peak(c));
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
    if (reproject(p,size,z,n,a,history)) {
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
