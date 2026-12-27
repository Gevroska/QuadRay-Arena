#version 460
#extension GL_EXT_ray_tracing : require

// The probe specializes this directive for the two payload writers.
#define QR_RAYGEN

#ifdef QR_RAYGEN
layout(location = 0) rayPayloadEXT uint blocked;
layout(set = 0, binding = 0) uniform accelerationStructureEXT occluders;
layout(set = 0, binding = 1, std430) writeonly buffer Shadow {
    uint pixels[];
};

void main() {
    // Sample the z=0 receiver at pixel centers. The light is two units above it.
    uvec2 pixel = gl_LaunchIDEXT.xy;
    vec3 origin = vec3(vec2(pixel) - vec2(3.5, 1.5), 0.0);
    blocked = 0xffffffffu;
    traceRayEXT(occluders, gl_RayFlagsOpaqueEXT, 0xffu, 0u, 1u, 0u,
                origin, 0.001, vec3(0.0, 0.0, 1.0), 2.0, 0);
    pixels[pixel.y * gl_LaunchSizeEXT.x + pixel.x] = blocked;
}
#else
layout(location = 0) rayPayloadInEXT uint blocked;

void main() {
#ifdef QR_MISS
    blocked = 0u;
#elif defined(QR_CLOSEST_HIT)
    blocked = 1u;
#else
#error Missing ray stage
#endif
}
#endif
