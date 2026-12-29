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
layout(location=1) out vec2 distance_out;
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
    if(pc.flags.y!=0u && pc.flags.y!=5u){
        vec4 b=texture(secondary,tex1);
        if(pc.flags.y==1u) s*=b;
        else if(pc.flags.y==2u) s=vec4(min(s.rgb+b.rgb,vec3(1)),s.a*b.a);
        else if(pc.flags.y==4u) s.a*=1.0-b.a;
        else s=b;
    }
    if((pc.flags.z & 3u)==1u && pc.flags.w!=2u){
        float gain=0.16*(luma(s.rgb)-0.42)+0.65*detail(tex0,first.rgb);
        if(pc.flags.w==1u)gain+=0.1*smoothstep(0.35,0.95,luma(tint.rgb))*smoothstep(0.15,0.75,luma(s.rgb));
        if(pc.flags.w==3u)gain=0.42*smoothstep(0.05,0.75,max(max(s.r,s.g),s.b));
        s.rgb=clamp(s.rgb+gain*s.rgb*(1.0-s.rgb),0.0,1.0);
    }
    // A coplanar glow can pass the depth test on a sky miss. Match the
    // presenter's nearest hit even at subpixel jitter and reduced input.
    if(pc.flags.y==5u){
        ivec2 size=textureSize(secondary,0);
        vec2 guide=gl_FragCoord.xy*vec2(size)/pc.viewport.zw+pc.viewport.xy;
        ivec2 tap=clamp(ivec2(floor(guide)),ivec2(0),size-1);
        float distance=texelFetch(secondary,tap,0).r;
        // Reciprocal forward depth is affine on the projected triangle.
        // Evaluate it at the traced ray, not at the display pixel. Only
        // a unit view axis gives clip W in the same units as the guide.
        vec3 axis=vec3(pc.mvp[0].w,pc.mvp[1].w,pc.mvp[2].w);
        vec2 delta=(vec2(tap)+0.5-guide)*pc.viewport.zw/vec2(size);
        vec2 slope=vec2(dFdx(gl_FragCoord.w),dFdy(gl_FragCoord.w));
        float inverse_depth=gl_FragCoord.w+dot(slope,delta);
        if(distance==0.0 || (abs(dot(axis,axis)-1.0)<0.0001 &&
                abs(distance*inverse_depth-1.0)>0.005))discard;
    }
    if(any(lessThan(clip_margin,vec2(0))))discard;
    if(pc.flags.z==2u && any(lessThan(subview_margin,vec4(0))))discard;
    uint test=pc.flags.x&0x70000000u;
    // Filtering and vertex tint can put alpha between 0.5 and 128/255.
    // Keep the reference half threshold shared with traced cutouts.
    if((test==0x10000000u && s.a<=0.0)||(test==0x20000000u && s.a>=0.5)||(test==0x40000000u && s.a<0.5))discard;
    fragment_color=s;
    float forward_z=1.0/gl_FragCoord.w;
    distance_out.r=(pc.flags.w==2u||pc.depth.y<0.99||forward_z<7.0||forward_z>20000.0)?0.0:forward_z;
    // Only the raster SR framebuffer stores G. A depth writer replaces
    // both channels. A moving overlay marks G without changing R or D32.
    distance_out.g=0.0;
    if ((pc.flags.z & 4u) != 0u) {
        distance_out.r = -max(1.0,distance_out.r);
        if ((pc.flags.x & 0x10100u) != 0x100u) {
            uint blend=pc.flags.x & 255u;
            // Exact no-ops must leave earlier coverage intact.
            if ((blend==0x65u && s.a==0.0) ||
                    ((blend==0x22u || blend==0x25u) && all(equal(s.rgb,vec3(0)))) ||
                    (blend==0x25u && s.a==0.0)) discard;
            distance_out.g=1.0;
        }
    }
}
