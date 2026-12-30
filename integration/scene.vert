#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
layout(push_constant,std430,column_major) uniform Draw {
    mat4 mvp;
    vec4 depth;
    uvec4 flags;
    vec4 viewport;
    vec4 material_light;
} pc;
// Keep the packet's 64-byte header ahead of vertex zero on upload.
layout(set=2,binding=0,std430) readonly buffer Mesh { uvec4 header[4]; uint words[]; } mesh;
layout(location=0) out vec2 tex0;
layout(location=1) out vec2 tex1;
layout(location=2) out vec4 tint;
layout(location=3) out vec2 clip_margin;
layout(location=4) out vec4 subview_margin;
layout(location=5) out vec3 view_position;
float f(uint i) {return uintBitsToFloat(mesh.words[i]);}
void main() {
    uint i=(uint(gl_VertexIndex)+uint(pc.depth.z))*8u;
    vec4 p=pc.mvp*vec4(f(i),f(i+1u),f(i+2u),1.0);
    view_position=vec3(0);
    if((pc.flags.z & 8u)!=0u){
        // Symmetric perspective, before viewport placement and SR jitter.
        vec3 right=vec3(pc.mvp[0].x,pc.mvp[1].x,pc.mvp[2].x);
        vec3 up=vec3(pc.mvp[0].y,pc.mvp[1].y,pc.mvp[2].y);
        vec2 scale=vec2(length(right),length(up));
        if(all(greaterThan(scale,vec2(1e-6))))view_position=vec3(p.xy/scale,p.w);
    }
    clip_margin=vec2(p.w+p.z,p.w-p.z);
    subview_margin=p.wwww+vec4(p.xy,-p.xy);
    // Mode five is restricted to the full world viewport.
    vec4 viewport = pc.flags.y == 5u ? vec4(0,0,960,540) : pc.viewport;
    p.xy=((p.xy+p.ww)*viewport.zw+2.0*p.w*viewport.xy)/vec2(960,540)-p.ww;
    p.y=-p.y;
    p.z=pc.depth.x*p.w+0.5*(pc.depth.y-pc.depth.x)*clip_margin.x;
    gl_Position=p;
    tex0=vec2(f(i+3u),f(i+4u));
    if(pc.flags.y==4u) {
        uint cover=(uint(gl_VertexIndex)+uint(pc.depth.w))*8u;
        tex1=vec2(f(cover+3u),f(cover+4u));
    } else tex1=vec2(f(i+5u),f(i+6u));
    tint=unpackUnorm4x8(mesh.words[i+7u]);
}
