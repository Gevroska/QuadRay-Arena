#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
layout(push_constant,std430,column_major) uniform Draw {
    mat4 mvp;
    vec4 depth;
    uvec4 flags;
    vec4 viewport;
} pc;
layout(set=0,binding=0) uniform sampler2D diffuse;
layout(set=1,binding=0) uniform sampler2D secondary;
layout(location=0) in vec2 tex0;
layout(location=1) in vec2 tex1;
layout(location=2) in vec4 tint;
layout(location=3) in vec2 clip_margin;
layout(location=4) in vec4 subview_margin;
layout(location=0) out vec4 fragment_color;
layout(location=1) out float distance_out;
float luma(vec3 x){return dot(x,vec3(0.2126,0.7152,0.0722));}
float detail(vec2 uv,vec3 center) {
    vec2 size=vec2(textureSize(diffuse,0));
    float footprint=max(length(dFdx(uv)*size),length(dFdy(uv)*size));
    float radius=max(3.0,2.0*footprint);
    vec3 local=textureGrad(diffuse,uv,vec2(radius/size.x,0),vec2(0,radius/size.y)).rgb;
    return clamp(luma(center-local),-0.18,0.18)*(1.0-smoothstep(0.8,3.0,footprint));
}
void main() {
    vec4 first=texture(diffuse,tex0);
    vec4 s=first*tint;
    if(pc.flags.y!=0u){
        vec4 b=texture(secondary,tex1);
        if(pc.flags.y==1u) s*=b;
        else if(pc.flags.y==2u) s=vec4(min(s.rgb+b.rgb,vec3(1)),s.a*b.a);
        else if(pc.flags.y==4u) s.a*=1.0-b.a;
        else s=b;
    }
    if(pc.flags.z==1u && pc.flags.w!=2u){
        float gain=0.16*(luma(s.rgb)-0.42)+0.65*detail(tex0,first.rgb);
        if(pc.flags.w==1u)gain+=0.1*smoothstep(0.35,0.95,luma(tint.rgb))*smoothstep(0.15,0.75,luma(s.rgb));
        if(pc.flags.w==3u)gain=0.42*smoothstep(0.05,0.75,max(max(s.r,s.g),s.b));
        s.rgb=clamp(s.rgb+gain*s.rgb*(1.0-s.rgb),0.0,1.0);
    }
    if(any(lessThan(clip_margin,vec2(0))))discard;
    if(pc.flags.z==2u && any(lessThan(subview_margin,vec4(0))))discard;
    uint test=pc.flags.x&0x70000000u;
    if((test==0x10000000u && s.a<=0.0)||(test==0x20000000u && s.a>=128.0/255.0)||(test==0x40000000u && s.a<128.0/255.0))discard;
    fragment_color=s;
    float forward_z=1.0/gl_FragCoord.w;
    distance_out=(pc.flags.w==2u||pc.depth.y<0.99||forward_z<7.0||forward_z>20000.0)?0.0:forward_z;
}
