# Native scene and reconstruction experiments

This is a developer path for a standalone Godot project. The playable renderer still uses the existing faithful, enhanced and experimental shadow modes. The full scene producer, independent denoiser, engine presentation hooks and vendor runtime are open work. A successful CPU test, a shader compile or an accepted render command cannot qualify a lighting effect, measured latency or DLSS support.

## Scene contract v1

The render thread owns [the path scene](../integration/path_scene.gd) and [the motion pass](../integration/motion_pass.gd). Start a new scene for every loaded map, resized extent or device replacement. Use increasing positive generation and frame numbers up to the signed 64-bit maximum. Frame IDs identify actual frames and are independent of gameplay time. Close the motion pass before the scene, then release the immutable atlas. Retire submissions before releasing their native resources. If any stage fails, discard that history and use the existing renderer for the affected frame.

Supply all world triangles and patches without visibility culling. Supply current moving brushes, characters and effects in a second array, including contributors outside the frustum. The existing camera-visible draw stream alone cannot do this. Preserve the authoritative simulation. Every position, light and camera value is a read-only sample in engine coordinates.

The two triangle arrays use little-endian 40-byte vertices. Three consecutive vertices form one triangle. Bytes 0–11 store float32 XYZ, 12–19 store float32 UV, 20–23 store the uint32 material index, 24–27 store linear RGBA8 tint, and 28–39 store the float32 world normal. A zero normal requests flat shading. The 48-byte material contains linear float32 RGB and cutoff, emission RGB and perceptual roughness, then four uint32 atlas rectangle coordinates in pixels. Atlas RGB stores sRGB values and alpha is linear. A light uses eight float32 values for center, radius, linear RGB intensity and a reserved zero.

The shader squares perceptual roughness and clamps the result to at least 0.01 for both the GGX distribution and the reconstruction normal guide. The compute path samples one path per pixel and up to four surface interactions. It includes point and spherical sources, textured opaque and cutout surfaces, emissive geometry, a constant sky and dielectric reflection. It omits blended transmission, volumetric scattering, dedicated metal response, filtered texture levels and temporal denoising. Neither lightmaps nor the original direct-light pass contribute to the estimator. Validate noisy radiance separately from compositing the HUD at output resolution.

## Frame handoff

The [camera decoder](../integration/view_packet.hpp) reads the first 56 bytes of the native scene packet. Pass the original near and far planes for every view. The camera basis is forward, left, up. Convert it to right, down, forward with column-major matrices and positive forward clip W. Device depth ranges from zero to one. The primary ray subtracts positive-right, positive-down jitter from the pixel center. Motion vectors use unjittered current-to-previous positions in input pixels.

1. Configure [reconstruction](../integration/reconstruction.hpp) for a single render viewport. If no provider qualifies, keep the full native output. Use the paired [temporal history](latency.md) and [reconstruction](dlss.md) contracts. Never present a planned feature as active before successful evaluation.
2. Call `begin` with the current camera and ordered dynamic triangles. Use stable keys only for known matching topology. Advance the history epoch on discontinuities, including teleports, respawns, camera cuts, changes of projection or rendering mode. Keep previous vertex positions until motion submission.
3. Render the scene with the supplied jitter. Send the hit triangle IDs and barycentrics, matrices and previous positions to the motion pass. Its outputs are RG16F motion, R8 correspondence and R32F device depth. Correspondence only identifies an available previous projection. Depth rejection and disocclusion checks still belong to reconstruction.
4. Bind the exact frame and generation for each evaluation. The provider borrows resources through GPU completion. Use a single denoising route. Call `resolve` only for matching image inputs. Call `discard` on cancellation or pipeline failure. Neither success nor failure may advance an engine tick.

## Checks

Run the focused Python suites for view packets, path tracing, latency, DLSS and reconstruction as described in [setup](setup.md). The optional Vulkan dispatch harness needs `QUADRAY_VULKAN_INCLUDE` pointing to an external public header tree. No vendor library or account is required for the synthetic tests.

For the optional hardware probe, copy only `path_scene.gd`, `path_trace.glsl`, `motion_pass.gd`, `motion.glsl` and `path_check.gd` into an empty external Godot project. From that directory run the pinned Godot executable with `--path . --script path_check.gd`. An unsupported device does not qualify. The test reads a small central region, moves an occluder behind the camera, removes it and checks illumination recovery. Further samples exercise linear and device depth, camera motion, supplied dynamic poses, an unmatched spawn, near-plane clipping, history reset and stale packet rejection. GPU readback is confined to this probe. No actual gameplay, provider evaluation or performance measurement is included.
