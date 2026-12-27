# Real-frame latency and motion v1

The C++17 helpers in [latency.hpp](../integration/latency.hpp) and the [motion compute pass](../integration/motion.glsl) require host integration. Synthetic tests exercise dispatch and temporal pairing. A passing test does not qualify a driver, measure input-to-photon latency or enable a graphics option in the game.

## Timing ownership

Use one session-wide real frame ID from 1 through INT64_MAX. Copy it and the map generation through the input, engine, Godot and present boundaries. Preserve the engine's clocks, user commands and order. Never allocate a real frame for interpolated or generated output. Drop incomplete traces and count drops separately.

Populate a `qr::latency::Trace` per frame with unsigned 64-bit microseconds from `qpc_us()` at each source. Both Windows processes share the QPC origin. Do not mix in wrapped millisecond stamps, simulation ticks or wall time. Use synchronized publication and join only matching frame IDs and map generations. The stages are simulation start, sampling input, simulation end, start and end of Godot Vulkan submission, then immediately before and after the real queue present call. Submission excludes asynchronous GPU execution. Record the input sequence, original ingress stamp and actual consumption stamp together for the event being measured. Leave all three at zero when there is no event.

`correlate` validates the order and reports input queue age, simulation, handoff, CPU submission, present call, sample-to-return and optional event-arrival-to-return intervals. Present return can precede display. GPU, driver and OS queue durations from `Reflex::query` use the driver's microsecond domain and match by real ID only. Missing timestamps produce absent values. Measured PC latency and physical input-to-photon latency remain unknown without independent instrumentation. Report frame counts, valid sample counts, drops, median and tail percentiles separately by interval, profile, graphics mode and Reflex setting. Compare the same replay and scene with stable hardware settings. Never sum overlapping CPU and GPU intervals.

## Native Vulkan Reflex

The optional `QR_LATENCY_VULKAN` build uses external Vulkan headers. The [Khronos extension guide](https://docs.vulkan.org/refpages/latest/refpages/source/VK_NV_low_latency2.html) describes prerequisites and revision changes. This backend uses the [native Vulkan route described by NVIDIA](https://docs.nvidia.com/datacenter/tesla/pdf/Driver_Installation_Guide.pdf). It loads no vendor plugin, contacts no service and requires no Streamline session. Prevent simultaneous control by another latency provider.

1. Check the selected device for enabled `VK_NV_low_latency2` revision 2 or newer, timeline semaphore support and present ID support. Require a single device and a single real present path with implicit frame attribution. Check the active surface's [optimized present modes](https://docs.vulkan.org/refpages/latest/refpages/source/VkLatencySurfaceCapabilitiesNV.html) with `allows_latency`. Keep the user's presentation mode. Chain `VkSwapchainLatencyCreateInfoNV` with latency enabled at swapchain creation only on the supported path. Preserve the ordinary swapchain fallback.
2. Resolve the five typed device functions in `Device` from the active device and supply a dedicated zero-initialized timeline semaphore. The host owns the handles. Set the capability flags only after successful checks. Use `open` per swapchain, then `set_mode` between frames for Off, On or On with Boost. Boost can raise power consumption. Lack of support must leave ordinary timing and all independent graphics choices usable.
3. Serialize calls externally and use one in-flight real frame per instance. Call [begin](https://docs.vulkan.org/refpages/latest/refpages/source/vkLatencySleepNV.html) once before sampling input with a bounded wait in nanoseconds, at most 50 ms. Use a presentation pacing thread where a wait cannot block gameplay progression. Supply [live markers](https://docs.vulkan.org/refpages/latest/refpages/source/VkLatencyMarkerNV.html) via `mark` in the same order as the trace. Use `click` on a real left click during sampling. The Off mode retains markers with no requested pacing interval. Never replay a child process's stored timestamps into the Vulkan driver. If live simulation hooks or the actual Vulkan present boundary cannot be reached, keep `live_simulation_hooks` false and use CPU traces alone.
4. Query completed IDs after presentation. No GPU wait is needed for [timing reports](https://docs.vulkan.org/refpages/latest/refpages/source/VkGetLatencyMarkerInfoNV.html). On a timeout, invalid marker sequence, dropped presentation, resize, device change or failed configuration, end the session with `close`. An outstanding signal can require later nonblocking retries. Keep borrowed handles alive until success or use the engine's device-loss cleanup. Reopen with a fresh semaphore. Never retry by changing simulation timing.

## Temporal packet and shader

Maintain a `History` on one render owner per view. Pass `prepare` the real frame, map generation and history epoch (each 1 through INT64_MAX), input and output extents, a finite positive linear exposure multiplier, and the validated unjittered column-major world-to-clip matrix. Clip space has +X right, +Y down and forward depth 0 near to 1 far. Frame IDs increase over the session. Map generations increase on map changes and epochs increase within a map.

A cut, skipped real ID, new map, changed epoch or changed extent resets history and restarts the centered Halton sequence. Use a cut or increment the epoch for teleport, respawn, spectator switch, discontinuous FOV, demo seek, renderer or reconstruction mode change, device recreation and other camera or content discontinuities. The jitter cycle is 32 frames for 1280×720 to 2560×1440 and 72 for 1280×720 to 3840×2160. Positive jitter shifts the raster right and down. Subtract it in pixel units when constructing primary rays. Keep all UI outside reconstruction.

Provide dynamic triangles in current primary-buffer order. Each nonzero key must uniquely identify an entity lifetime, surface, topology and triangle with stable vertex order across frames. Submit final world positions after animation and deformation. For ambiguous identities, newly spawned objects or unmatched particles use key zero. Duplicate keys invalidate both matches. `previous_poses()` returns borrowed CPU storage until the next prepare or invalidate. Upload it and `motion_params` before dispatch. Retain all GPU resources until the corresponding fence completes.

Bind set 0 as follows. Keep all storage images at the same input extent and dispatch groups of 8×8 rounded up after a write-to-read barrier from tracing. Provide valid dummy buffers for zero counts.

| Binding | Resource |
| --- | --- |
| 0 | RGBA32_UINT primary image. R holds the zero-based triangle index, static first then dynamic. UINT32_MAX means sky. G and B hold float bits of vertex 1 and 2 barycentrics. |
| 1, 2 | Static and dynamic storage buffers of three 40-byte vertices per triangle, each starting with world XYZ floats. |
| 3 | Previous dynamic poses, three vec4 per current dynamic triangle. First W equals 1 for a match. |
| 4 | 160-byte `MotionParams` storage buffer, current and previous matrices, counts, jitter, reset, four padding bytes and the real frame ID at byte 152. |
| 5 | RG16F unjittered current-to-previous motion in input pixels. Divide by the corresponding input width and height for UV units. |
| 6 | R8_UNORM correspondence validity. Zero on reset, unmatched geometry or offscreen history. |
| 7 | R32F forward device depth, sky at 1. |

Insert a write-to-read barrier before temporal consumers. Sky motion uses rotation only. Correspondence validity cannot establish prior visibility behind an occluder. Use the consumer's depth and disocclusion checks before accumulation. Call `commit(frame_id)` once after successful reconstruction. Call `invalidate()` on failure or abandoned work. Discard history on teardown.

## Isolated verification

With a disposable external lab, UCRT64 compiler on PATH and `QUADRAY_VULKAN_INCLUDE` pointing to an existing external include directory containing `vulkan/vulkan_core.h`, run `python -B -m unittest discover -s tests -p test_latency.py -v`. The mock dispatch never opens a device. The operator must separately verify shader compilation, camera and animated motion, sky rotation, occlusion, cuts, resource lifetime, live markers, unsupported devices, resize, device loss, latency distributions and unchanged gameplay replay.
