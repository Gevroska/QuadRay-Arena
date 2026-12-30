#version 450
// SPDX-License-Identifier: GPL-2.0-or-later
layout(push_constant,std430,column_major) uniform Draw {
    mat4 mvp;
    vec4 depth;
    uvec4 flags;
    vec4 viewport;
    vec4 material_light;
} pc;
layout(set=0,binding=0) uniform sampler2D diffuse;
layout(set=0,binding=1) uniform sampler2D response_map;
layout(location=5) in vec3 view_position;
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
vec3 to_linear(vec3 c) {
    return mix(pow((c+0.055)/1.055,vec3(2.4)),c/12.92,lessThanEqual(c,vec3(0.04045)));
}
vec3 to_display(vec3 c) {
    return mix(1.055*pow(c,vec3(1.0/2.4))-0.055,12.92*c,lessThanEqual(c,vec3(0.0031308)));
}
// The packet has no vertex tangents. Invert the primary UV derivatives
// before orthogonalizing, retaining the sign of increasing V on mirrors.
vec3 mapped_normal(vec3 g,vec3 v,vec3 dx,vec3 dy,vec2 du,vec2 dv,vec2 encoded) {
    vec2 xy=clamp((encoded*255.0-128.0)/127.0,-1.0,1.0);
    float z2=1.0-dot(xy,xy);
    if(z2<=0.0 || all(lessThan(abs(xy),vec2(1e-6))))return g;
    float det=du.x*dv.y-du.y*dv.x;
    if(!(det*det>1e-10*dot(du,du)*dot(dv,dv)))return g;
    vec3 u=(dx*dv.y-dy*du.y)*sign(det);
    vec3 w=(dy*du.x-dx*dv.x)*sign(det);
    if(!(dot(u,u)>1e-20))return g;
    vec3 t=normalize(u);
    vec3 b=cross(g,t);
    float orientation=dot(b,w);
    if(!(orientation*orientation>1e-10*dot(w,w)))return g;
    vec3 n=normalize(t*xy.x+b*(sign(orientation)*xy.y)+g*sqrt(z2));
    return dot(n,v)>1e-5 ? n : g;
}
// Legacy R8 maps sample zero metallic. Use the unlit texture for metal
// reflectance and keep the existing lighting on the diffuse component.
vec3 highlight(vec3 base,vec3 albedo) {
    vec4 response=texture(response_map,tex0);
    float rough=response.r, metallic=response.g;
    vec3 dx=dFdx(view_position), dy=dFdy(view_position);
    vec2 du=dFdx(tex0), dv=dFdy(tex0);
    vec3 n=cross(dx,dy);
    if(dot(n,n)<1e-20 || dot(view_position,view_position)<1e-12)return base;
    n=normalize(n);
    vec3 v=normalize(-view_position);
    if(dot(n,v)<0.0)n=-n;
    vec3 l=pc.material_light.xyz;
    float nv=dot(n,v), nl=dot(n,l);
    if(nv<1e-5)return base;
    vec3 linear=to_linear(base)*(1.0-metallic);
    // Both the geometric and shading normals must face the light.
    if(nl<1e-5)return metallic==0.0 ? base : to_display(linear);
    if((pc.flags.z & 16u)!=0u){
        n=mapped_normal(n,v,dx,dy,du,dv,response.ba);
        nv=dot(n,v);
        nl=dot(n,l);
        if(nl<1e-5)return metallic==0.0 ? base : to_display(linear);
    }
    vec3 h=normalize(v+l);
    float nh=clamp(dot(n,h),0.0,1.0);
    float alpha=max(0.01,rough*rough);
    float a2=alpha*alpha;
    float q=1.0-nh*nh+a2*nh*nh;
    float distribution=a2/(3.14159265*q*q);
    float visibility=0.5/(nl*sqrt(a2+(1.0-a2)*nv*nv)+nv*sqrt(a2+(1.0-a2)*nl*nl));
    vec3 f0=mix(vec3(0.04),to_linear(albedo),metallic);
    vec3 fresnel=f0+(1.0-f0)*pow(1.0-clamp(dot(v,h),0.0,1.0),5.0);
    linear=min(vec3(1),linear+pc.material_light.w*nl*fresnel*distribution*visibility);
    return to_display(linear);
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
    if((pc.flags.z & 8u)!=0u)s.rgb=highlight(s.rgb,first.rgb);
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
