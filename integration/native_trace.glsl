#version 460
// SPDX-License-Identifier: GPL-2.0-or-later
#extension GL_EXT_ray_tracing : require
#define QR_RAYGEN
#ifdef QR_RAYGEN
layout(location=0) rayPayloadEXT uint blocked;
layout(set=0,binding=0) uniform accelerationStructureEXT casters;
layout(set=0,binding=1,std430) buffer Mask { uint hits; };
layout(set=0,binding=2,std430) readonly buffer View { float v[]; };
layout(set=0,binding=3) uniform sampler2D depth_map;
layout(set=0,binding=4,rgba8) uniform writeonly image2D mask;
vec3 unpack3(int i){return vec3(v[i],v[i+1],v[i+2]);}
void main() {
    uvec2 p=gl_LaunchIDEXT.xy;
    float z=texelFetch(depth_map,ivec2(p),0).r;
    imageStore(mask,ivec2(p),vec4(0.));
    // Raster SR tags depth writers without reliable motion by sign.
    if(z<0.)z=z< -1.0 ? -z : 0.0;
    if(z<=0.)return;
    vec2 uv=(vec2(p)+0.5)/vec2(gl_LaunchSizeEXT.xy)*2.-1.;
    vec3 loc=unpack3(0)+z*(unpack3(3)-uv.x*v[12]*unpack3(6)-uv.y*v[13]*unpack3(9));
    vec3 key=normalize(vec3(-0.45,0.26,1.0));
    blocked=0u;
    traceRayEXT(casters,gl_RayFlagsOpaqueEXT|gl_RayFlagsTerminateOnFirstHitEXT,255u,0u,1u,0u,loc,0.65,key,155.0,0);
    if(blocked!=0u){imageStore(mask,ivec2(p),vec4(1.));atomicAdd(hits,1);}
}
#else
layout(location=0) rayPayloadInEXT uint blocked;
void main(){
#ifdef QR_MISS
    blocked=0u;
#else
    blocked=1u;
#endif
}
#endif
