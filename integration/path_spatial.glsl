#version 460
// SPDX-License-Identifier: GPL-2.0-or-later

// Dispatch at widths 1, 2 and 4, alternating disjoint color images with a
// write-to-read barrier. Always use the current unfiltered primary guides.
layout(local_size_x=8, local_size_y=8) in;
layout(set=0, binding=0) uniform sampler2D source_color;
layout(set=0, binding=1) uniform sampler2D depth;
layout(set=0, binding=2) uniform sampler2D normals;
layout(set=0, binding=3) uniform sampler2D diffuse;
layout(set=0, binding=4, rgba16f) uniform writeonly image2D filtered;
layout(push_constant, std430) uniform Spatial {
    uint step_width;
    uint last_pass;
    uint reserved0;
    uint reserved1;
} pc;

const float DEPTH_FLOOR = 0.001;
const float DEPTH_SCALE = 0.005;
const float NORMAL_MIN = 0.95;
const float ROUGHNESS_LIMIT = 0.08;
const float ALBEDO_LIMIT = 0.08;
const float MAX_HDR = 65504.0;
const int SIDE = 16; // 8 pixels plus a maximum halo of 4 on each side
shared vec4 normal_tile[SIDE*SIDE];
shared vec4 albedo_depth_tile[SIDE*SIDE];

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

bool same_surface(int center, int i) {
    vec4 a = albedo_depth_tile[i];
    vec4 n = normal_tile[i];
    vec4 ref = normal_tile[center];
    return a.w != 0.0 && (a.w < 0.0) == (albedo_depth_tile[center].w < 0.0)
        && dot(n.xyz,ref.xyz) >= NORMAL_MIN && abs(n.w-ref.w) <= ROUGHNESS_LIMIT
        && similar_diffuse(a.rgb,albedo_depth_tile[center].rgb);
}

// Forward depth can change by more than 0.5% per pixel on a plane at
// grazing incidence. Its reciprocal is affine in screen coordinates.
// Restore adjacent taps only where the opposite sample confirms that
// slope. Restrict this to the fully diffuse-compensated roughness range.
bool compatible(int center, int i, float previous_z, bool adjacent) {
    float z = abs(albedo_depth_tile[i].w);
    if (abs(z-previous_z) <= max(DEPTH_FLOOR,DEPTH_SCALE*previous_z))
        return same_surface(center,i);
    if (!adjacent || min(normal_tile[center].w,normal_tile[i].w) < 0.40
        || abs(z-previous_z) > 0.03*previous_z || !same_surface(center,i)) return false;
    int opposite = 2*center-i;
    if (normal_tile[opposite].w < 0.40 || !same_surface(center,opposite)) return false;
    float back = abs(albedo_depth_tile[opposite].w);
    // Relative midpoint residual in reciprocal depth, without division.
    return abs(previous_z*(z+back)-2.0*z*back) <= 0.0002*z*back;
}

// Even the widest pass checks every intervening pixel. A sparse kernel
// checking only its endpoints would jump across one-pixel fences.
bool ordinary_path(int center, ivec2 dir, int stride, float center_z, bvec4 sides) {
    if ((dir.x < 0 && !sides.x) || (dir.x > 0 && !sides.y)
        || (dir.y < 0 && !sides.z) || (dir.y > 0 && !sides.w)) return false;
    bool diagonal = dir.x != 0 && dir.y != 0;
    int offset = dir.x + dir.y*SIDE;
    int i = center + offset;
    if (diagonal && !compatible(center,i,center_z,stride == 1)) return false;
    for (int k=1; k<stride; ++k) {
        float z = abs(albedo_depth_tile[i].w);
        // A diagonal must not pass between two disconnected corners.
        if (diagonal && (!compatible(center,i+dir.x,z,false)
                     || !compatible(center,i+dir.y*SIDE,z,false))) return false;
        i += offset;
        if (!compatible(center,i,z,false)) return false;
    }
    return true;
}

// Recover wider taps on rough world planes only. Validate every visited
// cell against one reciprocal-depth fit anchored at the center. A series
// of individually small changes must not turn a corner on the way out.
bool plane_cell(int center, int i, float z, float predicted) {
    float d = albedo_depth_tile[i].w;
    return d > 0.0 && normal_tile[i].w >= 0.40
        && abs(z - predicted*d) <= 0.0001*d && same_surface(center,i);
}

bool plane_axis(int center, int step, float z, out float gradient) {
    gradient = 0.0;
    if (step == 0) return true;
    float d = albedo_depth_tile[center+step].w;
    float back = albedo_depth_tile[center-step].w;
    if (abs(d-z) > 0.03*z || abs(back-z) > 0.03*z) return false;
    gradient = 0.5*(z/d-z/back);
    return plane_cell(center,center+step,z,1.0+gradient)
        && plane_cell(center,center-step,z,1.0-gradient);
}

bool connected(int center, ivec2 dir, int stride, float center_z, bvec4 sides) {
    if (ordinary_path(center,dir,stride,center_z,sides)) return true;
    if (stride == 1 || albedo_depth_tile[center].w <= 0.0 || normal_tile[center].w < 0.40) return false;
    int x = dir.x;
    int y = dir.y*SIDE;
    float dx, dy;
    if (!plane_axis(center,x,center_z,dx) || !plane_axis(center,y,center_z,dy)) return false;
    bool diagonal = x != 0 && y != 0;
    float slope = dx + dy;
    float previous = center_z;
    for (int k=1; k<=stride; ++k) {
        int i = center + k*(x+y);
        float predicted = 1.0 + float(k)*slope;
        if (diagonal && k > 1 && (!plane_cell(center,i-y,center_z,predicted-dy)
                || !plane_cell(center,i-x,center_z,predicted-dx))) return false;
        float d = albedo_depth_tile[i].w;
        if (abs(d-previous) > 0.03*previous || !plane_cell(center,i,center_z,predicted)) return false;
        previous = d;
    }
    return true;
}

void main() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    ivec2 size = imageSize(filtered);
    int stride = int(clamp(pc.step_width,1u,4u));
    ivec2 local = ivec2(gl_LocalInvocationID.xy);
    ivec2 origin = p-local-ivec2(stride);
    int span = 8+2*stride;
    // Load only the required part of the 8 KiB tile. All lanes participate,
    // including the out-of-bounds lanes of a partial workgroup.
    for (int j=int(gl_LocalInvocationIndex); j<span*span; j+=64) {
        ivec2 offset = ivec2(j%span,j/span);
        ivec2 q = clamp(origin+offset,ivec2(0),size-1);
        int i = offset.x + offset.y*SIDE;
        vec4 n = texelFetch(normals,q,0);
        vec4 albedo = texelFetch(diffuse,q,0);
        vec4 a = vec4(albedo.rgb,texelFetch(depth,q,0).r);
        // Reuse the depth sign in this tile only. Positive is world,
        // negative is moving geometry and zero excludes a tap entirely.
        if ((albedo.a != 1.0 && albedo.a != 2.0) || a.w <= 0.0 || !finite4(n) || !finite4(a) || abs(dot(n.xyz,n.xyz)-1.0) >= 0.01
            || n.w < 0.0 || n.w > 1.0 || any(lessThan(a.rgb,vec3(0.0)))) a.w = 0.0;
        else if (albedo.a == 2.0) a.w = -a.w;
        normal_tile[i] = n;
        albedo_depth_tile[i] = a;
    }
    barrier();
    if (any(greaterThanEqual(p,size))) return;
    int center = (local.y+stride)*SIDE + local.x+stride;
    vec4 base = texelFetch(source_color,p,0);
    if (!finite4(base)) base = vec4(0.0,0.0,0.0,1.0);
    base.rgb = max(base.rgb,vec3(0.0));
    float age = clamp(base.a,1.0,16.0);
    float alpha = pc.last_pass != 0u ? 1.0 : age;
    if (albedo_depth_tile[center].w == 0.0) {
        imageStore(filtered,p,vec4(base.rgb,alpha));
        return;
    }

    // A separable [1 2 1] product with joint edge weights. Linear radiance
    // stays in HDR throughout. Tighten the color gate as history converges.
    vec3 sum = 4.0*base.rgb;
    float total = 4.0;
    vec3 a = albedo_depth_tile[center].rgb;
    vec4 n = normal_tile[center];
    float wide_trust = albedo_depth_tile[center].w > 0.0 ? 1.0-smoothstep(2.0,4.0,age) : 0.0;
    // Each first step also guards two diagonals. The clamped halo covers
    // all four directions even at the image boundary. Keep tap order below.
    float center_z = abs(albedo_depth_tile[center].w);
    bool adjacent = stride == 1;
    bvec4 sides = bvec4(compatible(center,center-1,center_z,adjacent),
                        compatible(center,center+1,center_z,adjacent),
                        compatible(center,center-SIDE,center_z,adjacent),
                        compatible(center,center+SIDE,center_z,adjacent));
    for (int y=-1; y<=1; ++y) for (int x=-1; x<=1; ++x) {
        ivec2 dir = ivec2(x,y);
        ivec2 q = p+stride*dir;
        if (q == p || any(lessThan(q,ivec2(0))) || any(greaterThanEqual(q,size))) continue;
        if (!connected(center,dir,stride,center_z,sides)) continue;
        vec3 c = texelFetch(source_color,q,0).rgb;
        if (!finite4(vec4(c,0.0))) continue;
        c = max(c,vec3(0.0));
        int i = center + stride*(x+y*SIDE);
        vec3 b = albedo_depth_tile[i].rgb;
        vec4 m = normal_tile[i];
        c = at_center(c,a,b,min(n.w,m.w));
        vec3 texture_edge = abs(a-b)/(a+b+vec3(0.04));
        float color_edge = peak(abs(base.rgb-c))/(peak(base.rgb+c)+0.04);
        vec3 dn = n.xyz-m.xyz;
        // Rough taps compensate for diffuse texture before averaging. On
        // static surfaces, let the wider passes use that correction while
        // history is short. Fade back to the tighter texture gate as the
        // estimate converges. Keep near-black channels protected at all ages.
        vec3 cost = vec3(64.0);
        if (min(n.w,m.w) >= 0.40 && (adjacent || wide_trust > 0.0)) {
            float trust = 1.0;
            if (!adjacent) {
                // A bright channel must not mask a lighting edge in another.
                float contrast = peak(abs(base.rgb-c)/(base.rgb+c+vec3(0.04)));
                trust = wide_trust*(1.0-smoothstep(0.30,0.80,contrast));
            }
            vec3 support = smoothstep(vec3(DIFFUSE_FLOOR),vec3(4.0*DIFFUSE_FLOOR),min(a,b));
            cost = mix(cost,vec3(8.0),trust*support);
        }
        float penalty = peak(cost*texture_edge*texture_edge) + 24.0*dot(dn,dn)
                      + 0.5*age*color_edge*color_edge;
        float weight = float((2-abs(x))*(2-abs(y)))*exp2(-penalty);
        sum += weight*c;
        total += weight;
    }
    // Primary guides cannot separate coincident surfaces with identical
    // materials, or resolve geometry smaller than a single path sample.
    imageStore(filtered,p,vec4(clamp(sum/total,vec3(0.0),vec3(MAX_HDR)),alpha));
}
