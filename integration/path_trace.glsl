#version 460
// SPDX-License-Identifier: GPL-2.0-or-later
#extension GL_EXT_ray_query : require

// Full scene v1. All geometry is in Quake world units. The atlas stores sRGB
// color and linear alpha. All lighting, tint and guide outputs are linear.
layout(local_size_x=8, local_size_y=8) in;
layout(set=0, binding=0) uniform accelerationStructureEXT scene;
layout(set=0, binding=1, std430) readonly buffer World { uint world[]; };
layout(set=0, binding=2, std430) readonly buffer Moving { uint moving[]; };
struct Material {
    vec4 tint_cutoff;
    vec4 emission_roughness;
    uvec4 rect;
};
struct Light {
    vec4 center_radius;
    vec4 intensity;
};
layout(set=0, binding=3, std430) readonly buffer Materials { Material materials[]; };
layout(set=0, binding=4, std430) readonly buffer Lights { Light lights[]; };
layout(set=0, binding=5) uniform sampler2D atlas;
layout(set=0, binding=6, rgba16f) uniform writeonly image2D radiance;
layout(set=0, binding=7, r32f) uniform writeonly image2D depth;
layout(set=0, binding=8, rgba16f) uniform writeonly image2D normals;
layout(set=0, binding=9, rgba16f) uniform writeonly image2D diffuse;
layout(set=0, binding=10, rgba16f) uniform writeonly image2D specular;
layout(set=0, binding=11, r32f) uniform writeonly image2D hit_distance;
layout(set=0, binding=12, rgba32ui) uniform writeonly uimage2D primary;
// Immutable static count and IDs, then current moving IDs in world numbering.
layout(set=0, binding=13, std430) readonly buffer Emitters { uint emitter_words[]; };
struct LayerUV {
    vec4 scroll_scale; // wrapped scroll, then final scale
    vec4 wave; // amplitude, whole and fractional phase slots, active flag
};
layout(set=0, binding=14, std430) readonly buffer Transforms { LayerUV transforms[]; };
#ifdef QR_SPLIT_LIGHTING
// Linear scene radiance before filtering, separate from the material guides.
// Alpha is reserved. The raw color and all reconstruction inputs stay intact.
layout(set=0, binding=15, rgba16f) uniform writeonly image2D diffuse_light;
layout(set=0, binding=16, rgba16f) uniform writeonly image2D specular_light;
layout(set=0, binding=17, rgba16f) uniform writeonly image2D emission_light;
#endif
layout(push_constant, std430) uniform View {
    vec4 eye_tan_x;
    vec4 forward_tan_y;
    vec4 left_jitter_x;
    vec4 up_jitter_y;
    vec4 sky; // environment RGB, one-based eye light index or zero
    uvec4 counts; // world triangles, local light count, low and high frame words
    vec4 planes; // forward near/far distances, moving emitter count, sun present
    uvec4 groups; // dynamic light prefix, range attenuation, opaque raster sky, skip mirror guide
} view;

const float PI = 3.14159265359;
const float BIAS = 0.015625;
const float MAX_DISTANCE = 524288.0;
// Specialization 0 counts surface interactions including the visible receiver.
// Diagnostics use the same limit for continuation and emitter MIS.
layout(constant_id = 0) const int MAX_BOUNCES = 4;
layout(constant_id = 1) const int PATH_SAMPLES = 1;
layout(constant_id = 2) const int REFLECTION_DEPTH = 4;
layout(constant_id = 3) const int SHADOW_SAMPLES = 1;
layout(constant_id = 4) const int GI_DEPTH = 3;
layout(constant_id = 5) const int DYNAMIC_SAMPLES = 1;
layout(constant_id = 6) const int EMISSIVE_SAMPLES = 1;
layout(constant_id = 7) const int DIRECT_SAMPLES = 1;
const uint SKY = 0xffffffffu;
// Dynamic material rect.x reserves these bits above both atlas coordinates.
const uint CAMERA_HIDDEN = 0x40000000u;
const uint NO_SHADOW = 0x80000000u;
const uint ACTOR_UNLIT = 0x4000u; // Atlas X bit 14. No scene emission.
const uint ABSORBER = 0x8000u; // Atlas X bit 15. Static, opaque, no scattering.
const uint LIGHT_ONLY = 0x4000u; // Atlas Y bit 14, never part of a coordinate.
const uint NORMAL_TILE = 0x8000u; // Height bit 15, signed tangent XY in BA.
const uint METALLIC_TILE = 0x4000u; // Height bit 14, only on opaque response tiles.
const float SPECULAR_CHANCE = 0.32;
uint seed;

uint scramble(uint x) {
    x ^= x >> 16;
    x *= 0x7feb352du;
    x ^= x >> 15;
    x *= 0x846ca68bu;
    return x ^ (x >> 16);
}

uint random_word() {
    seed += 0x9e3779b9u;
    return scramble(seed);
}

float random01() {
    return float(random_word() >> 8) * (1.0 / 16777216.0);
}

vec3 around(vec3 axis, float cosine) {
    vec3 other = abs(axis.z) < 0.99 ? vec3(0,0,1) : vec3(1,0,0);
    vec3 tangent = normalize(cross(other, axis));
    float angle = 2.0 * PI * random01();
    float sine = sqrt(max(0.0, 1.0 - cosine * cosine));
    return axis * cosine + sine *
        (tangent * cos(angle) + cross(axis, tangent) * sin(angle));
}

struct Vertex {
    vec3 position;
    vec2 uv;
    uint material;
    vec4 tint;
    vec3 normal;
};

Vertex vertex(uint id, uint corner) {
    bool dynamic_mesh = id >= view.counts.x;
    uint face = dynamic_mesh ? id - view.counts.x : id;
    uint base = (face * 3u + corner) * 10u;
    uint v[10];
    for (uint i = 0u; i < 10u; ++i) {
        v[i] = dynamic_mesh ? moving[base+i] : world[base+i];
    }
    return Vertex(uintBitsToFloat(uvec3(v[0], v[1], v[2])),
                  uintBitsToFloat(uvec2(v[3], v[4])), v[5], unpackUnorm4x8(v[6]),
                  uintBitsToFloat(uvec3(v[7], v[8], v[9])));
}

vec3 linear_rgb(vec3 c) {
    return mix(pow((c + 0.055) / 1.055, vec3(2.4)), c / 12.92, lessThanEqual(c, vec3(0.04045)));
}

vec4 texel(ivec2 position, ivec4 rect, bool edge, bool cutout) {
    // Filter only within the selected tile, including the alpha cutout.
    ivec2 uv = edge ? clamp(position, ivec2(0), rect.zw - 1) : (position + rect.zw) % rect.zw;
    vec4 s = texelFetch(atlas, rect.xy + uv, 0);
    return vec4(linear_rgb(s.rgb) * (cutout ? s.a : 1.0), s.a);
}

vec4 atlas_layer(vec2 st, uvec4 packed_rect, bool edge, bool cutout) {
    ivec4 r = ivec4(packed_rect & 0x3fffu);
    vec2 uv = (edge ? clamp(st, 0.0, 1.0) : fract(st)) * vec2(r.zw) - 0.5;
    ivec2 p = ivec2(floor(uv));
    vec2 f = fract(uv);
    // Transparent padding can be white. For cutouts, filter linear RGB
    // weighted by coverage, then recover straight color for the BSDF.
    vec4 lo = mix(texel(p,r,edge,cutout), texel(p+ivec2(1,0),r,edge,cutout), f.x);
    vec4 hi = mix(texel(p+ivec2(0,1),r,edge,cutout), texel(p+ivec2(1,1),r,edge,cutout), f.x);
    vec4 color = mix(lo,hi,f.y);
    if (cutout && color.a > 0.0) color.rgb /= color.a;
    return color;
}

// Linear UNORM data, without tint or color transfer. Filter perceptual
// roughness (R) before squaring it. Legacy RGBA8 tiles may have arbitrary G.
vec4 response_tap(ivec2 p, ivec2 origin, ivec2 size, bool edge) {
    ivec2 uv = edge ? clamp(p, ivec2(0), size - 1) : (p + size) % size;
    return texelFetch(atlas, origin + uv, 0);
}

vec4 surface_response(Vertex a, Vertex b, Vertex c, vec3 w, Material m) {
    if ((m.rect.z & 0x8000u) == 0u) return vec4(m.emission_roughness.a,0.0,0.0,0.0);
    vec2 st = w.x*a.uv + w.y*b.uv + w.z*c.uv;
    bool edge = (m.rect.z & 0x80000000u) != 0u;
    ivec2 origin = ivec2(m.rect.xy >> 16u);
    ivec2 size = ivec2(m.rect.zw & 0x3fffu);
    vec2 uv = (edge ? clamp(st, 0.0, 1.0) : fract(st)) * vec2(size) - 0.5;
    ivec2 p = ivec2(floor(uv));
    vec2 f = fract(uv);
    vec4 lo = mix(response_tap(p,origin,size,edge), response_tap(p+ivec2(1,0),origin,size,edge), f.x);
    vec4 hi = mix(response_tap(p+ivec2(0,1),origin,size,edge), response_tap(p+ivec2(1,1),origin,size,edge), f.x);
    vec4 response = mix(lo,hi,f.y);
    if ((m.rect.w & METALLIC_TILE) == 0u || m.tint_cutoff.a != 0.0) response.g = 0.0;
    return response;
}

vec2 background_uv(Vertex v, LayerUV uv, vec2 scroll, float phase) {
    vec2 st = v.uv + scroll;
    if (uv.wave.x != 0.0) {
        // The 1024 samples include both ends of a cycle. Truncate before
        // wrapping so negative fractional indices follow the same table.
        vec2 spatial = vec2(v.position.x + v.position.z, v.position.y);
        vec2 whole = floor(spatial) + phase;
        vec2 fraction = fract(spatial) + uv.wave.z;
        whole += floor(fraction);
        // Truncate toward zero after adding the two fractional parts.
        vec2 slot = mod(whole + mix(vec2(0), ceil(fract(fraction)), lessThan(whole,vec2(0))), 1024.0);
        st += uv.wave.x * sin(slot * (2.0 * PI / 1023.0));
    }
    return st * uv.scroll_scale.zw;
}

vec2 spin_uv(vec2 st, vec2 cs) {
    return mat2(cs, vec2(-cs.y, cs.x)) * (st - 0.5) + 0.5;
}

vec4 surface_color(Vertex a, Vertex b, Vertex c, vec3 w, Material m) {
    vec2 st = w.x*a.uv + w.y*b.uv + w.z*c.uv;
    vec2 base = st;
    vec2 inner = st;
    bool spin = (m.rect.y & 0x8000u) != 0u;
    bool layered = (m.rect.z & 0x40000000u) != 0u;
    if (layered || (m.rect.y & 0x40000000u) != 0u) {
        LayerUV uv = transforms[a.material];
        if (spin) {
            base = spin_uv(st, uv.scroll_scale.xy);
            inner = spin_uv(st, uv.scroll_scale.zw);
        } else if (uv.wave.w != 0.0) {
            vec2 scroll = uv.scroll_scale.xy;
            float phase = uv.wave.y;
            // Turbulence is nonlinear. Interpolate the three modified UVs.
            base = w.x * background_uv(a,uv,scroll,phase)
                 + w.y * background_uv(b,uv,scroll,phase)
                 + w.z * background_uv(c,uv,scroll,phase);
        }
    }
    // LT keeps low-alpha texels, including alpha zero. Filter their RGB
    // straight as in raster. Positive cutoffs keep coverage weighting.
    vec4 color = atlas_layer(base,m.rect,(m.rect.z & 0x80000000u) != 0u,m.tint_cutoff.a > 0.0);
    if (layered) {
        // Blend straight coverage in linear space before any lighting, for
        // camera, reflection and indirect hits alike. The base is opaque.
        bool clamp_cover = (m.rect.w & 0x40000000u) != 0u;
        if (spin) {
            vec4 detail = atlas_layer(inner, m.rect >> 16u, clamp_cover, false);
            color.rgb = mix(color.rgb, detail.rgb, detail.a);
        }
        vec4 cover = atlas_layer(st,m.rect >> 16u,clamp_cover,false);
        color = vec4(mix(color.rgb,cover.rgb,cover.a),1.0);
    }
    return color * (a.tint*w.x + b.tint*w.y + c.tint*w.z) * vec4(m.tint_cutoff.rgb,1.0);
}

struct Hit {
    uint id;
    vec3 weights;
    float distance;
    float first_skipped; // nearest BSDF-only obstacle on an emitter query
};

// A miss sees the environment but cannot prove a path out through the map.
bool sky_aperture(uint id) {
    if (id == SKY) return false;
    uint material = vertex(id,0u).material;
    return (materials[material].rect.w & 0x80000000u) != 0u;
}

Hit trace_scene(vec3 origin, vec3 direction, float minimum, float limit,
                uint skip_mask, uint target, bool any_hit) {
    rayQueryEXT query;
    float first_skipped = limit;
    uint flags = any_hit ? gl_RayFlagsTerminateOnFirstHitEXT : gl_RayFlagsNoneEXT;
    rayQueryInitializeEXT(query, scene, flags, 255u, origin, minimum, direction, limit);
    while (rayQueryProceedEXT(query)) {
        if (rayQueryGetIntersectionTypeEXT(query, false) != gl_RayQueryCandidateIntersectionTriangleEXT) continue;
        uint id = uint(rayQueryGetIntersectionPrimitiveIndexEXT(query, false))
                + uint(rayQueryGetIntersectionInstanceCustomIndexEXT(query, false));
        Vertex a = vertex(id, 0u);
        Material m = materials[a.material];
        // Additive layers transmit camera, indirect and shadow rays. Only
        // their own area sample can commit this intersection.
        if (id != target && (m.rect.y & LIGHT_ONLY) != 0u) continue;
        // The sampled emitter must still pass its own cutout and nearest-hit
        // tests even when it casts no shadow. SKY names no target triangle.
        bool skipped = id >= view.counts.x && id != target && (m.rect.x & skip_mask) != 0u;
        if (skipped && target == SKY) continue;
        if (m.tint_cutoff.a != 0.0) {
            vec2 uv = rayQueryGetIntersectionBarycentricsEXT(query, false);
            vec3 w = vec3(1.0-uv.x-uv.y, uv);
            vec4 color = surface_color(a, vertex(id, 1u), vertex(id, 2u), w, m);
            // Test filtered alpha after vertex tint for every ray type.
            if (m.tint_cutoff.a < 0.0 ? color.a >= 0.5 : color.a < m.tint_cutoff.a) continue;
        }
        // A no-shadow face can still intercept a BSDF ray. Track only solid
        // texels and compare against the final hit after unordered traversal.
        if (skipped) {
            first_skipped = min(first_skipped, rayQueryGetIntersectionTEXT(query, false));
            continue;
        }
        rayQueryConfirmIntersectionEXT(query);
    }
    if (rayQueryGetIntersectionTypeEXT(query, true) == gl_RayQueryCommittedIntersectionNoneEXT)
        return Hit(SKY, vec3(0.0), 0.0, first_skipped);
    vec2 uv = rayQueryGetIntersectionBarycentricsEXT(query, true);
    uint id = uint(rayQueryGetIntersectionPrimitiveIndexEXT(query, true))
            + uint(rayQueryGetIntersectionInstanceCustomIndexEXT(query, true));
    return Hit(id, vec3(1.0-uv.x-uv.y,uv), rayQueryGetIntersectionTEXT(query, true), first_skipped);
}

struct Surface {
    vec3 geometric;
    vec3 normal;
    vec3 color;
    vec3 emission;
    float roughness;
    float metallic;
    bool unlit;
    bool absorber;
    bool mirror;
};

// Both the light sample and the BSDF hit must use the same current set.
uint emitter_count() {
    return emitter_words[0] + uint(view.planes.z);
}

// Uniform triangle and area sampling give p_light = distance^2 / projected.
// Use the projected area directly in both balance weights to stay finite at
// grazing angles and for degenerate triangles. Emitters radiate on both sides.
float projected_area(vec3 edge_cross, vec3 direction) {
    return 0.5 * float(emitter_count()) * abs(dot(edge_cross,direction));
}

// Build the frame from unwrapped UV differences, before any atlas addressing.
// Only directions matter, so keep the sign of the inverse UV determinant.
vec3 mapped_normal(Vertex a, Vertex b, Vertex c, vec2 encoded, vec3 n, vec3 g, vec3 outgoing) {
    vec2 xy = clamp((encoded*255.0 - 128.0)/127.0,-1.0,1.0);
    float z2 = 1.0-dot(xy,xy);
    if (z2 <= 0.0 || all(lessThan(abs(xy),vec2(1e-6)))) return n;
    vec2 ab = b.uv - a.uv, ac = c.uv - a.uv;
    float det = ab.x*ac.y - ac.x*ab.y;
    if (!(det*det > 1e-10*dot(ab,ab)*dot(ac,ac))) return n;
    vec3 e = b.position - a.position, f = c.position - a.position;
    vec3 du = sign(det)*(e*ac.y - f*ab.y);
    vec3 dv = sign(det)*(f*ab.x - e*ac.x);
    vec3 t = du - n*dot(n,du);
    if (!(dot(t,t) > 1e-12*dot(du,du))) return n;
    t = normalize(t);
    vec3 bitangent = cross(n,t);
    float handed = dot(bitangent,dv);
    if (!(handed*handed > 1e-10*dot(dv,dv))) return n;
    vec3 mapped = normalize(t*xy.x + bitangent*(sign(handed)*xy.y) + n*sqrt(z2));
    // Keep offsets and visibility on the original geometric hemisphere.
    return dot(mapped,g) > 1e-5 && dot(mapped,outgoing) > 1e-5 ? mapped : n;
}

Surface evaluate(Hit hit, vec3 outgoing, float previous_pdf, bool camera_hit) {
    Vertex a = vertex(hit.id, 0u);
    Vertex b = vertex(hit.id, 1u);
    Vertex c = vertex(hit.id, 2u);
    Material m = materials[a.material];
    vec3 w = hit.weights;
    vec3 edge_cross = cross(b.position-a.position, c.position-a.position);
    float norm2 = dot(edge_cross,edge_cross);
    vec3 g = norm2 > 1e-30 ? edge_cross * inversesqrt(norm2) : outgoing;
    if (dot(g, outgoing) < 0.0) g = -g;
    vec3 n = a.normal*w.x + b.normal*w.y + c.normal*w.z;
    if (dot(n,n) < 1e-8) n = g;
    n = normalize(n);
    if (dot(n,g) < 0.0) n = -n;
    if (dot(n,outgoing) <= 0.0) n = g;
    // Ideal planar reflection uses the face plane, never the interpolated normal.
    if ((m.rect.z & 0x4000u) != 0u) {
        // Planar mirrors have no base texture. Keep an opaque neutral panel
        // on camera with reflections off, without making it an indirect light.
        if (camera_hit && REFLECTION_DEPTH == 0)
            return Surface(g, g, vec3(0.18), vec3(0.0), 1.0, 0.0, true, false, false);
        return Surface(g, g, vec3(0.0), vec3(0.0), 0.0, 0.0, false, false, true);
    }
    if ((m.rect.x & ABSORBER) != 0u)
        return Surface(g, n, vec3(0.0), vec3(0.0), m.emission_roughness.a, 0.0, true, true, false);
    vec3 color = surface_color(a,b,c,w,m).rgb;
    // The native additive stage draws the visible glow after tone mapping.
    // The background still reflects light. Keep the compiler's area source
    // for other surfaces, including indirect paths and reflections.
    bool composited = (m.rect.y & 0x80000000u) != 0u;
    vec3 emission = camera_hit && composited ? vec3(0.0) : color*m.emission_roughness.rgb;
    // Camera and perfect mirror hits have no competing light sample.
    if (previous_pdf > 0.0 && any(greaterThan(emission,vec3(0.0)))) {
        float projected = projected_area(edge_cross,outgoing);
        if (projected > 0.0) {
            float bsdf_term = previous_pdf * projected;
            emission *= bsdf_term / (hit.distance*hit.distance + bsdf_term);
        }
    }
    vec4 response = surface_response(a,b,c,w,m);
    if ((m.rect.w & NORMAL_TILE) != 0u)
        n = mapped_normal(a,b,c,response.ba,n,g,outgoing);
    return Surface(g, n, color, emission, response.r, response.g,
                   camera_hit && (m.rect.x & ACTOR_UNLIT) != 0u, false, false);
}

// GGX and Lambert diffuse share a mixture PDF for path sampling.
// The same BSDF evaluates next-event estimates and indirect transport.
float smith(float cosine, float a2) {
    return 2.0*cosine / (cosine + sqrt(a2 + (1.0-a2)*cosine*cosine));
}

float linear_roughness(float perceptual) {
    return max(0.01, perceptual*perceptual);
}

float alpha_squared(float roughness) {
    float a = linear_roughness(roughness);
    return a*a;
}

// Legacy textures have no separate cavity map. Approximate visibility of
// the broad reflection lobe from dark detail below linear middle gray.
// Fade this approximation out for metals whose base color is reflectance.
float specular_visibility(Surface s) {
    float luminance = dot(s.color,vec3(0.2126,0.7152,0.0722));
    float visibility = mix(1.0,smoothstep(0.0,0.18,luminance),s.roughness);
    return mix(visibility,1.0,s.metallic);
}

vec3 reflectance(Surface s) {
    return mix(vec3(0.04),s.color,s.metallic);
}

vec3 diffuse_color(Surface s) {
    return (1.0-s.metallic)*s.color;
}

const int MIXED = 0;
const int DIFFUSE_ONLY = 1;
const int DRAW_DIFFUSE = 2;
const int DRAW_GGX = 3;
const int GGX_ONLY = 4;

vec3 scatter(Surface s, vec3 wo, vec3 wi, int lobe, out float pdf, out float mixture_pdf, out vec3 gloss) {
    gloss = vec3(0.0);
    pdf = 0.0;
    mixture_pdf = 0.0;
    float nv = max(dot(s.normal, wo), 0.00001);
    float nl = dot(s.normal, wi);
    if (nl <= 0.0 || dot(s.geometric, wi) <= 0.0) return vec3(0.0);
    vec3 h = wo + wi;
    if (dot(h,h) <= 1e-30) return vec3(0.0);
    h = normalize(h);
    float nh = clamp(dot(s.normal,h), 0.0, 1.0);
    float vh = clamp(dot(wo,h), 0.00001, 1.0);
    vec3 f0 = reflectance(s);
    vec3 f = f0 + (1.0-f0)*pow(1.0-vh,5.0);
    if (lobe == DIFFUSE_ONLY) {
        pdf = nl/PI;
        mixture_pdf = pdf;
        return (1.0-f)*diffuse_color(s)*pdf;
    }
    float a2 = alpha_squared(s.roughness);
    float den = (a2-1.0)*nh*nh + 1.0;
    float d = a2 / (PI*den*den);
    float g = smith(nv,a2) * smith(nl,a2);
    // When future paths depend on the sampled lobe, divide only its
    // contribution by its joint probability. Emitter MIS still balances
    // the two proposals together against the light sampling density.
    float ggx_pdf = d*nh/(4.0*vh);
    mixture_pdf = mix(nl/PI, ggx_pdf, SPECULAR_CHANCE);
    if (lobe == DRAW_DIFFUSE) {
        pdf = (1.0-SPECULAR_CHANCE)*(nl/PI);
        return (1.0-f)*diffuse_color(s)*(nl/PI);
    }
    if (lobe == DRAW_GGX || lobe == GGX_ONLY) {
        pdf = lobe == GGX_ONLY ? ggx_pdf : SPECULAR_CHANCE*ggx_pdf;
        if (lobe == GGX_ONLY) mixture_pdf = pdf;
        gloss = specular_visibility(s)*f*d*g/(4.0*nv);
        return gloss;
    }
    pdf = mixture_pdf;
    gloss = specular_visibility(s)*f*d*g/(4.0*nv);
    return (1.0-f)*diffuse_color(s)*(nl/PI) + gloss;
}

// Direct lighting retains both lobes even when their continuations are off.
vec3 scatter(Surface s, vec3 wo, vec3 wi, out float pdf, out vec3 gloss) {
    float mixture_pdf;
    return scatter(s,wo,wi,s.metallic == 1.0 ? GGX_ONLY : MIXED,pdf,mixture_pdf,gloss);
}

vec3 sample_direction(Surface s, vec3 wo, bool glossy, bool matte, out bool specular_draw) {
    float u = random01();
    specular_draw = (random01() < SPECULAR_CHANCE || !matte) && glossy;
    if (!specular_draw) return around(s.normal, sqrt(u));
    float cosine = sqrt((1.0-u) / (1.0+(alpha_squared(s.roughness)-1.0)*u));
    return reflect(-wo, around(s.normal, cosine));
}

// Spot v1 packs a 14+14 bit octahedral emission axis into intensity.w.
// The radius slot holds the tangent of the outer half-angle instead.
const uint SPOT = 0x40000000u;
float spot_factor(uint tag, vec3 from_light, float tangent) {
    vec2 p = vec2(tag & 0x3fffu,(tag >> 14u) & 0x3fffu) / 8191.0 - 1.0;
    vec3 axis = vec3(p,1.0-abs(p.x)-abs(p.y));
    if (axis.z < 0.0) {
        vec2 signs = mix(vec2(1.0),vec2(-1.0),lessThan(p,vec2(0.0)));
        axis.xy = (1.0-abs(p.yx))*signs;
    }
    axis = normalize(axis);
    float projection = dot(from_light,axis);
    if (projection <= 0.0) return 0.0;
    // A cross product retains the lateral distance even for very narrow cones.
    float lateral = length(cross(from_light,axis));
    return 1.0-smoothstep(0.9,1.0,lateral/(projection*tangent));
}

float inverse_area(Light source, uint index, float d2) {
    // Game ranges give the reach of a bounded additive light. The engine
    // encodes color * (range / 2)^2 for gameplay flashes.
    // Keep the far field and color ratios, cap peak incident light at one.
    if (view.groups.y != 0u && index < view.groups.x && source.center_radius.w == 0.0) {
        vec3 power = source.intensity.rgb;
        d2 += max(power.r,max(power.g,power.b));
    }
    return 1.0 / d2;
}

// Approximate incident irradiance only for choosing a light. Allow spheres
// crossing either horizon and the full two-sided distribution inside one.
float light_importance(Surface s, vec3 origin, Light source, uint index) {
    vec3 offset = source.center_radius.xyz - origin;
    float d2 = dot(offset,offset);
    if (d2 <= 4.0*BIAS*BIAS) return 0.0;
    float r = source.center_radius.w;
    vec3 power = source.intensity.rgb;
    float peak = max(power.r,max(power.g,power.b));
    uint tag = floatBitsToUint(source.intensity.w);
    if ((tag & SPOT) != 0u) {
        peak *= spot_factor(tag,-offset,r);
        r = 0.0;
    }
    if (d2 <= r*r) return peak / (r*r);
    float height = min(dot(s.normal,offset),dot(s.geometric,offset)) + r;
    return peak * clamp(height * inversesqrt(d2),0.0,1.0) * inverse_area(source,index,d2);
}

// Draw one candidate per nonempty stratum, then resample one for visibility.
// The caller spends the same one random word as uniform light selection.
float choose_light(Surface s, vec3 origin, uint base, uint count, uint key,
                   out Light selected, out uint selected_index) {
    if (count == 1u) {
        selected = lights[base];
        selected_index = base;
        return 1.0;
    }
    const uint LIMIT = 8u;
    uint strata = min(count,LIMIT);
    uint extent = max(count,LIMIT);
    // Smallest power of two covering the widest stratum. With <=4096
    // lights the low nine random bits suffice, leaving 23 for replacement.
    uint span = 1u << (1 + findMSB((count-1u)/LIMIT));
    // Reserve 1/128 probability per stratum for uniform selection. This
    // protects glossy responses poorly predicted by the irradiance proxy.
    uint uniform_slot = key & 127u;
    float total = 0.0;
    float chosen_weight = 0.0;
    float chosen_mass = 0.0;
    for (uint i = 0u; i < strata; ++i) {
        uint word = scramble(key + i*0x9e3779b9u);
        uint first = base + i*extent/LIMIT;
        uint width = base + (i+1u)*extent/LIMIT - first;
        // Fold excess slots once. IDs reached twice have half the inverse
        // proposal probability. No retries or rounding at uneven boundaries.
        uint slot = word & (span-1u);
        if (slot >= width) slot -= width;
        float mass = float(span) * (slot < span-width ? 0.5 : 1.0);
        Light candidate = lights[first+slot];
        float weight = mass * light_importance(s,origin,candidate,first+slot);
        total += weight;
        float u = float(word >> 9) * (1.0 / 8388608.0);
        if (uniform_slot == i || (uniform_slot >= strata && u*total < weight)) {
            selected = candidate;
            selected_index = first+slot;
            chosen_weight = weight;
            chosen_mass = mass;
        }
    }
    if (chosen_mass == 0.0) return 0.0;
    // Conditional on these candidates the expectation is the sum of their
    // contributions times inverse proposal probabilities, one per stratum.
    float weighted_pdf = total > 0.0 ? chosen_weight / total : 0.0;
    float probability = (1.0 - float(strata)/128.0) * weighted_pdf + 1.0/128.0;
    return chosen_mass / probability;
}

// Sample a point, a focused point or a uniformly radiant sphere. Intensity is
// specified at one unit. Radius softens shadows without changing far-field power.
// Do not duplicate these analytical lights as emissive triangles.
vec3 light_group(Surface s, vec3 origin, vec3 wo, uint base, uint count, uint key, out vec3 gloss) {
    gloss = vec3(0.0);
    if (count == 0u) return vec3(0.0);
    Light source;
    uint selected_index;
    float correction = choose_light(s,origin,base,count,key,source,selected_index);
    if (correction == 0.0) return vec3(0.0);
    vec3 offset = source.center_radius.xyz - origin;
    float d2 = dot(offset,offset);
    float d = sqrt(d2);
    float r = source.center_radius.w;
    if (d <= 2.0*BIAS) return vec3(0.0);
    uint tag = floatBitsToUint(source.intensity.w);
    if (DIRECT_SAMPLES == 0 && selected_index >= view.groups.x) {
        // Only a selected sphere past the near cutoff consumes cosine and
        // azimuth. Preserve those draws for emitters and the next bounce.
        if ((tag & SPOT) == 0u && r > 0.0) {
            random_word();
            random_word();
        }
        return vec3(0.0);
    }
    vec3 wi = offset / d;
    float distance_to_light = d;
    float falloff = inverse_area(source,selected_index,d2);
    if ((tag & SPOT) != 0u) {
        falloff *= spot_factor(tag,-offset,r);
        if (falloff == 0.0) return vec3(0.0);
    } else if (r > 0.0) {
        if (d > r) {
            float cos_max = sqrt(max(0.0, 1.0-r*r/d2));
            float cosine = mix(cos_max,1.0,random01());
            wi = around(wi, cosine);
            distance_to_light = d*cosine - sqrt(max(0.0, r*r-d2*(1.0-cosine*cosine)));
            falloff *= 2.0 / (1.0+cos_max);
        } else {
            // Game effects can place surfaces inside a two-sided spherical light.
            float cosine = 2.0*random01()-1.0;
            wi = around(wi, cosine);
            distance_to_light = d*cosine + sqrt(max(0.0, r*r-d2*(1.0-cosine*cosine)));
            falloff = 4.0 / (r*r);
        }
    }
    float pdf;
    vec3 spec;
    vec3 bsdf = scatter(s,wo,wi,pdf,spec);
    if (pdf <= 0.0) return vec3(0.0);
    uint skip_mask = NO_SHADOW;
    if (selected_index + 1u == uint(view.sky.w)) skip_mask |= CAMERA_HIDDEN;
    if (SHADOW_SAMPLES > 0 && distance_to_light > 2.0*BIAS &&
        trace_scene(origin, wi, 0.001, distance_to_light-BIAS, skip_mask, SKY, true).id != SKY) return vec3(0.0);
    gloss = spec * source.intensity.rgb * (correction*falloff);
    return bsdf * source.intensity.rgb * (correction*falloff);
}

// A one-frame flash must not compete with hundreds of map fixtures for
// inclusion. Keep the map's key and draw order stable when points appear.
vec3 direct_light(Surface s, vec3 origin, vec3 wo, out vec3 gloss) {
    gloss = vec3(0.0);
    uint count = view.counts.y;
    if (count == 0u) return vec3(0.0);
    uint key = random_word();
    uint moving = view.groups.x;
    vec3 result = vec3(0.0);
    if (count > moving) {
        // Keep the first map draw on the original stream, even when Off.
        // Extra estimates resample both the fixture and its sphere direction.
        int samples = max(1, DIRECT_SAMPLES);
        if (samples > 1 && count - moving == 1u) {
            Light only = lights[moving];
            if (only.center_radius.w == 0.0 || (floatBitsToUint(only.intensity.w) & SPOT) != 0u)
                samples = 1;
        }
        uint fixture_resume = seed;
        for (int i = 0; i < samples; ++i) {
            uint fixture_key = key;
            if (i != 0) {
                fixture_key = scramble(key ^ (uint(i)*0x27d4eb2du));
                seed = fixture_key ^ 0x165667b1u;
            }
            vec3 spec;
            result += light_group(s,origin,wo,moving,count-moving,fixture_key,spec);
            gloss += spec;
            if (i == 0) fixture_resume = seed;
        }
        seed = fixture_resume;
        result /= float(samples);
        gloss /= float(samples);
    }
    if (moving == 0u || DYNAMIC_SAMPLES == 0) return result;

    // A lone gameplay point has no sampling variance. Isolate sphere draws
    // from emitters and continuation.
    int draws = moving == 1u && lights[0].center_radius.w == 0.0 ? 1 : DYNAMIC_SAMPLES;
    uint resume = seed;
    vec3 effects = vec3(0.0);
    vec3 highlights = vec3(0.0);
    for (int i = 0; i < draws; ++i) {
        uint effect_key = scramble(key ^ 0x85ebca6bu ^ (uint(i)*0xc2b2ae35u));
        seed = effect_key ^ 0xa511e9b3u;
        vec3 spec;
        effects += light_group(s,origin,wo,0u,moving,effect_key,spec);
        highlights += spec;
    }
    seed = resume;
    gloss += highlights / float(draws);
    return result + effects / float(draws);
}

// The additive CDF uses all 24 upper random bits. Use the actual bucket
// width for the inverse probability, including rounding at the boundaries.
uint additive_emitter(uint count, out float inverse_probability) {
    uint ticket = random_word() >> 8;
    uint lo = 0u, hi = count;
    while (lo < hi) {
        uint mid = (lo + hi) >> 1u;
        if (ticket < emitter_words[3u + 2u*mid]) hi = mid;
        else lo = mid + 1u;
    }
    uint first = lo == 0u ? 0u : emitter_words[1u + 2u*lo];
    uint last = emitter_words[3u + 2u*lo];
    inverse_probability = 16777216.0 / float(last-first);
    return emitter_words[2u + 2u*lo];
}

vec3 direct_emitter(Surface s, vec3 origin, vec3 wo, vec3 throughput, bool continuation, bool additive, out vec3 gloss) {
    gloss = vec3(0.0);
    uint count = emitter_count();
    uint extra = emitter_words[1];
    float inverse_probability;
    uint id;
    if (additive) {
        if (extra == 0u) return vec3(0.0);
        // Off advances the ordinary continuation stream without fetching
        // a light, sampling its material or tracing a visibility ray.
        if (EMISSIVE_SAMPLES == 0) {
            random_word(); random_word(); random_word();
            return vec3(0.0);
        }
        id = additive_emitter(extra,inverse_probability);
    } else {
        if (count == 0u) return vec3(0.0);
        // Discard the incomplete residue cycle so every ID has probability 1/N.
        uint threshold = (0u-count) % count;
        uint word = random_word();
        while (word < threshold) word = random_word();
        if (EMISSIVE_SAMPLES == 0) {
            random_word(); random_word();
            return vec3(0.0);
        }
        id = emitter_words[2u + 2u*extra + word % count];
        inverse_probability = float(count);
    }
    Vertex a = vertex(id,0u);
    Vertex b = vertex(id,1u);
    Vertex c = vertex(id,2u);
    vec3 ab = b.position-a.position;
    vec3 ac = c.position-a.position;
    float radius = sqrt(random01());
    float edge = random01();
    vec3 offset = (a.position-origin) + radius*mix(ab,ac,edge);
    float d2 = dot(offset,offset);
    if (d2 < 0.001*0.001 || d2 > MAX_DISTANCE*MAX_DISTANCE) return vec3(0.0);
    vec3 wi = offset * inversesqrt(d2);
    float projected = 0.5 * inverse_probability * abs(dot(cross(ab,ac),wi));
    if (projected <= 0.0) return vec3(0.0);
    float pdf;
    vec3 spec;
    vec3 bsdf = scatter(s,wo,wi,pdf,spec);
    if (pdf <= 0.0) return vec3(0.0);
    Material m = materials[a.material];
    bool competing = false;
    vec3 emission;
    if (SHADOW_SAMPLES > 0) {
        // Require the sampled face to be the first accepted surface.
        Hit visible = trace_scene(origin, wi, 0.001, MAX_DISTANCE, NO_SHADOW, id, false);
        if (visible.id != id) return vec3(0.0);
        emission = surface_color(a,b,c,visible.weights,m).rgb * m.emission_roughness.rgb;
        // No competition for additive emitters or if the continuation
        // would hit a nearer no-shadow face instead of this light.
        competing = continuation && (m.rect.y & LIGHT_ONLY) == 0u &&
                    visible.first_skipped >= visible.distance;
    } else {
        // Skip blockers, not the sampled emitter's own alpha cutout.
        vec3 w = vec3(1.0-radius,radius*(1.0-edge),radius*edge);
        vec4 color = surface_color(a,b,c,w,m);
        if (m.tint_cutoff.a < 0.0 ? color.a >= 0.5 : color.a < m.tint_cutoff.a) return vec3(0.0);
        emission = color.rgb * m.emission_roughness.rgb;
    }
    float bsdf_term = competing ? pdf * projected : 0.0;
    float scale = projected / (d2 + bsdf_term);
    vec3 weighted = throughput * (bsdf * emission);
    // A very close, large emitter can have a tiny PDF. Saturate only values
    // that would exceed the output range before multiplying by its reciprocal.
    if (scale > 1.0) weighted = min(weighted,vec3(65504.0 / scale));
    // Partition the already bounded sample, including its original MIS weight.
    gloss = (weighted * scale) * (spec / max(bsdf,vec3(1e-30)));
    return weighted * scale;
}

// The optional last record gives a unit surface-to-sun direction and normal
// irradiance. A delta direction needs neither area sampling nor MIS.
vec3 direct_sun(Surface s, vec3 origin, vec3 wo, out vec3 gloss) {
    gloss = vec3(0.0);
    Light sun = lights[view.counts.y];
    vec3 wi = sun.center_radius.xyz;
    float pdf;
    vec3 spec;
    vec3 bsdf = scatter(s,wo,wi,pdf,spec);
    if (pdf <= 0.0) return vec3(0.0);
    // Require the closest accepted triangle, independent of traversal order.
    if (SHADOW_SAMPLES > 0) {
        Hit visible = trace_scene(origin, wi, 0.001, MAX_DISTANCE, NO_SHADOW, SKY, false);
        if (!sky_aperture(visible.id)) return vec3(0.0);
    }
    gloss = spec * sun.intensity.rgb;
    return bsdf * sun.intensity.rgb;
}

void write_guides(ivec2 p, Hit hit, vec3 ray, vec3 origin, Surface s, out Hit reflected) {
    // The specular guide uses the unperturbed reflection, independent of the
    // random lobe selected for the continuation ray. Misses have zero length.
    vec3 reflection = reflect(ray,s.normal);
    float length_spec = 0.0;
    // Reuse the primary reflection query for all samples. Disabling the
    // distance guide must not remove radiance from native or SR frames.
    reflected = Hit(SKY, vec3(0.0), 0.0, 0.0);
    if (REFLECTION_DEPTH > 0 && (s.mirror || view.groups.w == 0u) &&
        !s.absorber && dot(reflection,s.geometric) > 0.0) {
        reflected = trace_scene(origin, reflection, 0.001, MAX_DISTANCE, 0u, SKY, false);
        if (view.groups.w == 0u && !sky_aperture(reflected.id)) length_spec = reflected.distance;
    }
    imageStore(depth, p, vec4(hit.distance * dot(ray,view.forward_tan_y.xyz)));
    imageStore(normals, p, vec4(s.normal,s.mirror ? 0.0 : linear_roughness(s.roughness)));
    // The native filters compensate lighting with diffuse albedo only.
    // Do not divide reflected radiance by a fading or zero diffuse guide.
    float filterable = s.mirror || s.unlit || s.metallic > 0.0
        || any(greaterThan(s.emission,vec3(0.0))) ? 0.0 : 1.0;
    vec3 f0 = reflectance(s);
    imageStore(diffuse, p, vec4(diffuse_color(s)*(1.0-f0),filterable));
    imageStore(specular, p, vec4(s.mirror ? vec3(1.0) : s.absorber ? vec3(0.0) : specular_visibility(s)*f0,1.0));
    imageStore(hit_distance, p, vec4(length_spec));
}

// Up to 2^20 triangles each for the world and moving geometry. Reserve
// luminance code zero for unfiltered hits. Do not tag reflected emitters,
// other mirrors, absorbers or sharp specular lobes as diffuse lighting.
uint mirror_tap(uint id, Surface s) {
    if (s.unlit || s.mirror || s.metallic > 0.0 || any(greaterThan(s.emission,vec3(0.0)))
        || s.roughness < 0.4 || id >= (1u << 21)) return 0u;
    float y = clamp(dot(s.color,vec3(0.2126,0.7152,0.0722)),0.0,1.0);
    uint code = 1u + uint(round(254.0*sqrt(y)));
    // Keep strongly colored texels separate at equal luminance.
    float hi = max(max(s.color.r,s.color.g),s.color.b);
    float lo = min(min(s.color.r,s.color.g),s.color.b);
    uint hue = hi-lo <= 0.5*hi ? 0u : (hi == s.color.r ? 1u : hi == s.color.g ? 2u : 3u);
    return (hue << 30) | (code << 22) | (id << 1);
}

void sky_guides(ivec2 p) {
    imageStore(depth, p, vec4(0.0));
    imageStore(normals, p, vec4(0.0));
    imageStore(diffuse, p, vec4(0.0));
    imageStore(specular, p, vec4(0.0));
    imageStore(hit_distance, p, vec4(0.0));
    imageStore(primary, p, uvec4(SKY,0u,0u,0u));
}

// Each path starts from a copy of the same jittered primary surface.
// Secondary emission and sky arrive through the first surface's BSDF.
// Both lobes may contribute even when only one proposal generated the ray.
struct Lighting {
    vec3 matte;
    vec3 gloss;
};

vec3 trace_path(Surface s, vec3 origin, vec3 ray, bool moving_primary, bool primary_mirror,
        inout Lighting lighting) {
    vec3 indirect = vec3(0.0);
    vec3 spec_fraction = vec3(0.0);
    vec3 result = vec3(0.0);
    vec3 throughput = vec3(1.0);
    int reflections = primary_mirror ? 1 : 0;
    int diffuse_events = 0;
    // A chain of ideal mirrors still shows the source itself. Once the
    // path scatters, even a mirror hit contributes indirect lighting.
    bool camera_chain = true;
    for (int bounce = 0; bounce < MAX_BOUNCES; ++bounce) {
        // Stop at the opaque boundary without erasing earlier bounces.
        if (s.absorber) break;
        int remaining = MAX_BOUNCES - bounce - 1;
        bool glossy = reflections < REFLECTION_DEPTH;
        bool matte = diffuse_events < GI_DEPTH && s.metallic < 1.0;
        bool continuation = remaining > 0 && (glossy || matte);
        if (s.mirror) {
            // Secondary mirrors consume a vertex and have no competing
            // direct-light PDF. Bound parallel facing mirrors by the same cap.
            if (!continuation || !glossy) break;
            ++reflections;
            ray = reflect(ray,s.geometric);
            Hit next_hit = trace_scene(origin, ray, 0.001, MAX_DISTANCE, 0u, SKY, false);
            if (next_hit.id == SKY || sky_aperture(next_hit.id)) {
                result += throughput * view.sky.rgb;
                indirect += throughput * view.sky.rgb;
                break;
            }
            s = evaluate(next_hit,-ray,0.0,false);
            if (EMISSIVE_SAMPLES == 0 && !camera_chain) s.emission = vec3(0.0);
            origin += ray*next_hit.distance + s.geometric*BIAS;
            continue;
        }
        vec3 wo = -ray;
        // Compete only when the continuation samples the full direct BSDF.
        // On a pure metal the GGX PDF alone covers the entire response.
        bool emitter_mis = continuation && glossy && (matte || s.metallic == 1.0)
            && SHADOW_SAMPLES > 0 && EMISSIVE_SAMPLES > 0;
        // Multiply the moving primary's existing four draws across paths.
        // Each draw keeps the same MIS partition against one continuation.
        int draws = moving_primary && bounce == 0 ? 4 / PATH_SAMPLES : 1;
        draws *= max(1, SHADOW_SAMPLES);
        uint start = seed;
        uint resume = seed;
        vec3 direct = vec3(0.0);
        vec3 primary_direct = vec3(0.0);
        vec3 primary_gloss = vec3(0.0);
        for (int i = 0; i < draws; ++i) {
            if (i != 0) seed = scramble(start ^ (uint(i)*0xd1b54a35u));
            vec3 spec;
            vec3 local = direct_light(s,origin,wo,spec);
            direct += throughput * (s.emission + local);
            if (bounce == 0) {
                primary_direct += local;
                primary_gloss += spec;
            }
            // Average extra light estimates with the same MIS partition
            // against one BSDF draw. Only the first estimate advances seed.
            uint area_start = seed;
            uint area_resume = seed;
            int samples = max(1, EMISSIVE_SAMPLES);
            for (int j = 0; j < samples; ++j) {
                if (j != 0) seed = scramble(area_start ^ (uint(j)*0x94d049bbu));
                vec3 area = direct_emitter(s,origin,wo,throughput,emitter_mis,false,spec);
                direct += area / float(samples);
                if (bounce == 0) {
                    primary_direct += area / float(samples);
                    primary_gloss += spec / float(samples);
                }
                if (emitter_words[1] != 0u) {
                    area = direct_emitter(s,origin,wo,throughput,emitter_mis,true,spec);
                    direct += area / float(samples);
                    if (bounce == 0) {
                        primary_direct += area / float(samples);
                        primary_gloss += spec / float(samples);
                    }
                }
                if (j == 0) area_resume = seed;
            }
            seed = area_resume;
            if (i == 0) resume = seed;
        }
        // Keep the original continuation stream, including secondary hits.
        seed = resume;
        result += direct / float(draws);
        if (bounce == 0) {
            lighting.matte += max(primary_direct - primary_gloss,vec3(0.0)) / float(draws);
            lighting.gloss += primary_gloss / float(draws);
        } else {
            indirect += direct / float(draws);
        }
        if (DIRECT_SAMPLES > 0 && view.planes.w == 1.0) {
            vec3 spec;
            vec3 sun = direct_sun(s,origin,wo,spec);
            result += throughput * sun;
            if (bounce == 0) {
                lighting.matte += max(sun - spec,vec3(0.0));
                lighting.gloss += spec;
            } else {
                indirect += throughput * sun;
            }
        }
        if (!continuation) break;
        camera_chain = false;
        bool specular_draw;
        ray = sample_direction(s,wo,glossy,matte,specular_draw);
        // Mix only when neither cap can restrict any remaining path. Otherwise
        // each draw carries just the energy of the event it consumes.
        int lobe = MIXED;
        if (!glossy) lobe = DIFFUSE_ONLY;
        else if (!matte) lobe = GGX_ONLY;
        else if (REFLECTION_DEPTH - reflections < remaining || GI_DEPTH - diffuse_events < remaining)
            lobe = specular_draw ? DRAW_GGX : DRAW_DIFFUSE;
        if (specular_draw) ++reflections;
        else ++diffuse_events;
        float pdf, mixture_pdf;
        vec3 spec;
        vec3 weighted = scatter(s,wo,ray,lobe,pdf,mixture_pdf,spec);
        if (bounce == 0) spec_fraction = spec / max(weighted,vec3(1e-30));
        if (pdf <= 0.0) break;
        throughput *= weighted / pdf;
        Hit hit = trace_scene(origin, ray, 0.001, MAX_DISTANCE, 0u, SKY, false);
        if (hit.id == SKY || sky_aperture(hit.id)) {
            result += throughput * view.sky.rgb;
            indirect += throughput * view.sky.rgb;
            break;
        }
        s = evaluate(hit,-ray,mixture_pdf,false);
        if (!emitter_mis) s.emission = vec3(0.0);
        origin += ray*hit.distance + s.geometric*BIAS;
    }
    lighting.matte += indirect * (1.0 - spec_fraction);
    lighting.gloss += indirect * spec_fraction;
    return result;
}

void main() {
    ivec2 p = ivec2(gl_GlobalInvocationID.xy);
    ivec2 size = imageSize(radiance);
    if (any(greaterThanEqual(p,size))) return;
    vec2 jitter = vec2(view.left_jitter_x.w,view.up_jitter_y.w);
    vec2 ndc = (vec2(p)+0.5-jitter)/vec2(size)*2.0-1.0;
    vec3 ray = normalize(view.forward_tan_y.xyz
        - ndc.x*view.eye_tan_x.w*view.left_jitter_x.xyz
        - ndc.y*view.forward_tan_y.w*view.up_jitter_y.xyz);
    vec3 origin = view.eye_tan_x.xyz;
    vec2 bounds = view.planes.xy / dot(ray,view.forward_tan_y.xyz);
    Hit hit = trace_scene(origin, ray, bounds.x, bounds.y, CAMERA_HIDDEN, SKY, false);
    vec3 result = vec3(0.0);
    Lighting lighting = Lighting(vec3(0.0), vec3(0.0));
    vec3 bypass = vec3(0.0);
    if (hit.id == SKY || sky_aperture(hit.id)) {
        sky_guides(p);
        // Opaque sky replaces the camera background after reconstruction.
        // Blended-only skies and secondary paths still need the environment.
        result = view.groups.z != 0u ? vec3(0.0) : view.sky.rgb;
        bypass = result;
    } else {
        Surface s = evaluate(hit,-ray,0.0,true);
        origin += ray*hit.distance + s.geometric*BIAS;
        Hit reflected;
        write_guides(p,hit,ray,origin,s,reflected);
        // Keep depth and motion on the mirror. Redirect the camera before
        // shading so even the one-vertex mode lights the reflected surface.
        uvec4 record = uvec4(hit.id,floatBitsToUint(hit.weights.yz),s.unlit ? 1u : 0u);
        bool environment = false;
        bool primary_mirror = s.mirror;
        if (primary_mirror) {
            hit = reflected;
            environment = hit.id == SKY || sky_aperture(hit.id);
            if (!environment) {
                ray = reflect(ray,s.geometric);
                s = evaluate(hit,-ray,0.0,false);
                record.w = mirror_tap(hit.id,s);
                origin += ray*hit.distance + s.geometric*BIAS;
            }
        }
        imageStore(primary,p,record);
        if (environment) {
            // Reflection misses see the environment even under raster sky.
            result = view.sky.rgb;
        } else if (s.unlit) {
            // Identity-colored actors and black absorbers need no scattering.
            result = s.color;
            bypass = result;
        } else {
            bypass = s.emission;
            // Two unused pixel-index bits separate the four streams.
            // Path zero retains the original seed and random draw order.
            uint key = uint(p.y * size.x + p.x) ^ scramble(view.counts.z) ^ scramble(view.counts.w + 17u);
            for (int path = 0; path < PATH_SAMPLES; ++path) {
                seed = scramble(key ^ (uint(path) << 30));
                result += trace_path(s,origin,ray,hit.id >= view.counts.x,primary_mirror,lighting);
            }
            result /= float(PATH_SAMPLES);
            lighting.matte /= float(PATH_SAMPLES);
            lighting.gloss /= float(PATH_SAMPLES);
        }
        if (primary_mirror) {
            lighting = Lighting(vec3(0.0), result);
            bypass = vec3(0.0);
        }
    }
#ifdef QR_SPLIT_LIGHTING
    // Share the final half-float ceiling across channels of the same signal.
    vec3 gain = vec3(65504.0) / max(result,vec3(65504.0));
    imageStore(diffuse_light,p,vec4(lighting.matte * gain,0.0));
    imageStore(specular_light,p,vec4(lighting.gloss * gain,0.0));
    imageStore(emission_light,p,vec4(bypass * gain,0.0));
#endif
    imageStore(radiance,p,vec4(clamp(result,vec3(0.0),vec3(65504.0)),1.0));
}
