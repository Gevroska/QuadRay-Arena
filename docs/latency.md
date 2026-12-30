# Real-frame latency and motion v1

The C++17 helpers in [latency.hpp](../integration/latency.hpp) and the [motion compute pass](../integration/motion.glsl) require host integration. Synthetic tests exercise dispatch and temporal pairing. A passing test does not qualify a driver, measure input-to-photon latency or enable a graphics option in the game.

## Developer event queue

Use `python -B integration/play.py classic --quick --input-timing` after rebuilding the native engine. The developer launcher appends an optional 88,336-byte block to the scene mapping. Each input owner maps the same suffix. The desktop, campaign and comparison layouts stay unchanged. No raw input value goes into the timing block.

The extension samples QPC on entry to its native event handler. It stores a sequence and microsecond stamp for the slot before publishing the ring write index. The engine stamps the dequeue before releasing that slot. Existing ring ownership orders these reads and writes. The clock never supplies an event timestamp to gameplay. A discarded queue leaves gaps, and a reused slot receives a fresh identity. The two processes must stop before reading the histogram.

The launcher reports counts, nearest-rank p50, p95 and p99 upper bounds in 10-microsecond buckets through 100 ms and the exact maximum in microseconds. A percentile beyond the last regular bucket prints `>100000`. Counts exclude events refused before enqueue. Unmeasured enqueues can include shutdown and overflow losses. Failed stamps or inconsistent records invalidate the run. The delay covers native handler ingress through ring dequeue. It excludes device polling, later command processing, rendering, presentation and display. No driver mode is changed.

## Timing ownership

Use one session-wide real frame ID from 1 through INT64_MAX. Copy it and the map generation through the input, engine, Godot and present boundaries. Preserve the engine's clocks, user commands and order. Never allocate a real frame for interpolated or generated output. Drop incomplete traces and count drops separately.

Populate a `qr::latency::Trace` per frame with unsigned 64-bit microseconds from `qpc_us()` at each source. Both Windows processes share the QPC origin. Do not mix in wrapped millisecond stamps, simulation ticks or wall time. Use synchronized publication and join only matching frame IDs and map generations. The stages are simulation start, sampling input, simulation end, start and end of Godot Vulkan submission, then immediately before and after the real queue present call. Submission excludes asynchronous GPU execution. Record the input sequence, original ingress stamp and actual consumption stamp together for the event being measured. Leave all three at zero when there is no event.

`correlate` validates the order and reports input queue age, simulation, handoff, CPU submission, present call, sample-to-return and optional event-arrival-to-return intervals. Present return can precede display. GPU, driver and OS queue durations from `Reflex::query` use the driver's microsecond domain and match by real ID only. Missing timestamps produce absent values. Measured PC latency and physical input-to-photon latency remain unknown without independent instrumentation. Report frame counts, valid sample counts, drops, median and tail percentiles separately by interval, profile, graphics mode and Reflex setting. Compare the same replay and scene with stable hardware settings. Never sum overlapping CPU and GPU intervals.

## Scene slots during sparse presentation

A simulation can predict several views between two display updates. If both scene slots fill with intermediate views, the requested view has nowhere to go. The next scene then has a different ID and cannot complete the earlier marker chain.

An integrated host may call `qr_cpu_unpaced` on the simulation thread after prediction, only when its successful end callback has explicitly confirmed that this ID and epoch had no render request. An accepted mark limits that view to slot zero, including subsequent flushes. Timing is still published at most once. View exit or the next simulation clears the restriction. The public standalone recipe has no such callback and continues using both slots.

`qr_cpu_acquire_slot` never waits or evicts a scene. A requested view may try both slots, even with Reflex Off. If neither allowed slot is available, the producer increments the skip counter once without issuing a scene sequence. A busy second slot can still cause a miss. Keep the original frame IDs and retire incomplete marker chains through the host's recovery path.

A loading scene without timing can occupy the second slot while the first repeatedly supplies newer frames. An integrated host may use `qr_cpu_stale_untimed` during idle polling. First confirm that the latest accepted sequence equals the committed reader sequence and atomically claim a ready slot (state 2 to 3). The helper requires an older scene in the same live epoch, a valid packet header and an entirely empty timing record. It leaves the reader and slot unchanged. Recheck the epoch before releasing a verified stale packet to state 0. Otherwise restore state 2 or apply the separate timed-scene checks. Never advance the reader or issue a presentation receipt for a discarded packet.

## Native Vulkan Reflex

The optional `QR_LATENCY_VULKAN` build uses external Vulkan headers. The [Khronos extension guide](https://docs.vulkan.org/refpages/latest/refpages/source/VK_NV_low_latency2.html) describes prerequisites and revision changes. This backend uses the [native Vulkan route described by NVIDIA](https://docs.nvidia.com/datacenter/tesla/pdf/Driver_Installation_Guide.pdf). It loads no vendor plugin, contacts no service and requires no Streamline session. Prevent simultaneous control by another latency provider.

1. Check the selected device for enabled `VK_NV_low_latency2` revision 2 or newer, timeline semaphore support and present ID support. Require a single device and a single real present path with implicit frame attribution. Check the active surface's [optimized present modes](https://docs.vulkan.org/refpages/latest/refpages/source/VkLatencySurfaceCapabilitiesNV.html) with `allows_latency`. Keep the user's presentation mode. Chain `VkSwapchainLatencyCreateInfoNV` with latency enabled at swapchain creation only on the supported path. Preserve the ordinary swapchain fallback.
2. Resolve the five typed device functions in `Device` from the active device and supply a dedicated zero-initialized timeline semaphore. The host owns the handles. Set the capability flags only after successful checks. Use `open` per swapchain, then `set_mode` between frames for Off, On or On with Boost. Boost can raise power consumption. Lack of support must leave ordinary timing and all independent graphics choices usable.
3. Serialize calls externally and use one in-flight real frame per instance. Call [begin](https://docs.vulkan.org/refpages/latest/refpages/source/vkLatencySleepNV.html) once before sampling input with a bounded wait in nanoseconds, at most 50 ms. Use a presentation pacing thread where a wait cannot block gameplay progression. Supply [live markers](https://docs.vulkan.org/refpages/latest/refpages/source/VkLatencyMarkerNV.html) via `mark` in the same order as the trace. Use `click` on a real left click during sampling. The Off mode retains markers with no requested pacing interval. Never replay a child process's stored timestamps into the Vulkan driver. If live simulation hooks or the actual Vulkan present boundary cannot be reached, keep `live_simulation_hooks` false and use CPU traces alone.
4. Query completed IDs after presentation. No GPU wait is needed for [timing reports](https://docs.vulkan.org/refpages/latest/refpages/source/VkGetLatencyMarkerInfoNV.html). On an invalid marker sequence, dropped presentation, resize, device change or failed configuration, end the session with `close`. Close on timeout too unless the same-chain recovery conditions below hold. An outstanding signal can require later nonblocking retries. Keep borrowed handles alive until success or use the engine's device-loss cleanup. Reopen with a fresh semaphore. Never retry by changing simulation timing.

### Match suspension and receipt accounting

The desktop presenter polls before each draw. When the player opens a menu after warm-up, it sends one optional `REFLEX SUSPEND` hint on the owner thread. A supporting host can retire outstanding scene demand while leaving simulation, rendering and the event loop available. Only optional pacing requests can be suspended. Ordinary scene reads must remain available, including if the command channel fails before resume. A legacy host may decline the hint. The presenter continues polling during the pause. It sends a matching `REFLEX RESUME` before drawing again only if the host acknowledged suspension. An idle generation with no outstanding work can wait for the next request without retiring the last presented ID. It requires a newly accepted scene and a fresh matching mode receipt before showing active tracking again.

Keep staged draws separate from verified presentations. A host that needs a successful untagged present before granting the first simulation frame should log that warm-up ID separately on each activation. A paused or retired simulation sample does not count as a presentation. Validate the epoch, ID and complete marker chain against the actual queue result before claiming a tracked frame.

### Device and swapchain creation

The optional [device adapter](../integration/latency_device.hpp) takes engine dispatch functions, the physical device, public extension properties and the active surface. It requires Vulkan 1.2 or newer and an instance with the surface capabilities query enabled. It leaves the original creation structures untouched. An empty optional means the extension route was unavailable. A returned Vulkan result must be handled before deciding whether a normal retry is safe. A successful creation transfers the handle even if the optional pacing path subsequently fails.

Keep one adapter per device lifetime. Only try the latency swapchain for a fresh surface binding with no old swapchain, after establishing the single live presentation route. The session owns its timeline semaphore. All driver pointers, allocators and parent objects must outlive it. Check actual availability after creation. Retire the session before releasing its swapchain. A timeout alone does not permit semaphore destruction.

For a timed-out sleep on the same live device, unretired swapchain and unchanged presentation route, the presentation owner can call `LatencySession::recover_timeout`. Capture the session ticket before installing callbacks. Detach them and wait for all users to leave before attempting recovery. Check shutdown, device loss and route changes before every attempt. Retire immediately if recovery is no longer appropriate.

The first zero-time poll is immediate. Only `pending` permits another attempt on a later frame. Repeated calls within 12 ms of the last poll return `pending` after validation without calling Vulkan or spending another poll. The session uses a steady clock and allows at most eight actual polls per timeout. Teardown can still check for an outstanding signal immediately. A rejected request leaves the session untouched. On failure retire the session. On success the drained timeline has been replaced. Refresh the ticket and diagnostics, continue with increasing frame IDs and retain the host recovery budget across attempts. Hosts must opt into this adapter explicitly.

Keep one `RecoveryBudget` on the presentation owner across retries. Check `available()` before spending a callback slot. Charge once after successful detach. Only pass a nonzero timestamp to `charge(recovered_timeout_us)` when `recover_timeout` has returned `Recovery::reopened` for that timeout. Sample the clock at that success. For other recoverable tracking losses, call `charge()`. A pending drain, failure or rejected ticket cannot authorize reattachment.

Call `ready_after_warmup(now_us)` once per successful, fresh, untagged main swapchain presentation. Use the same monotonic microsecond clock for both calls, such as `qpc_us()`. At retry debt two or three, the third or any subsequent warmup can permit a retry once 200,000 microseconds have elapsed since the confirmed drain. A zero, omitted or regressing stamp disables this shortcut for the current charge. Never wait for the clock or delay a retry already due by count.

The first charge permits immediate retry. By count, charges two through eight skip 4, 8, 16, 32, 64, 64 and 64 successful warmups respectively, then permit retry on the next one. Only completed tracked presentations count toward `presented()`, which repays one outstanding charge every 64 such presentations. Keep the eight-charge limit and recheck the live route before reattaching. A ready budget alone cannot establish that tracking has resumed.

Use ordinary teardown for a healthy device. For confirmed device loss, record the driver result for the affected device and call `close_after_device_loss` only after external users have stopped and before destroying the device.

The current process split cannot place [live markers](https://docs.vulkan.org/refpages/latest/refpages/source/VkLatencyMarkerNV.html) directly at both simulation and presentation boundaries. Receiving a scene packet occurs later. The renderer must leave the live simulation flag disabled here. Actual support requires direct device callbacks at those boundaries and verified real submission attribution without a simulation wait.

## Temporal packet and shader

Maintain a `History` on one render owner per view. Pass `prepare` the real frame, map generation and history epoch (each 1 through INT64_MAX), input and output extents, a finite positive linear exposure multiplier, and the validated unjittered column-major world-to-clip matrix. Clip space has +X right, +Y down and forward depth 0 near to 1 far. Frame IDs increase over the session. Map generations increase on map changes and epochs increase within a map.

A cut, skipped real ID, new map, changed epoch or changed extent resets history and restarts the centered Halton sequence. Use a cut or increment the epoch for teleport, respawn, spectator switch, discontinuous FOV, demo seek, renderer or reconstruction mode change, device recreation and other camera or content discontinuities. The jitter cycle is 32 frames for 1280×720 to 2560×1440 and 72 for 1280×720 to 3840×2160. Positive jitter shifts the raster right and down. Subtract it in pixel units when constructing primary rays. Keep all UI outside reconstruction.

Provide dynamic triangles in current primary-buffer order. Each nonzero key must uniquely identify an entity lifetime, surface, topology and triangle with stable vertex order across frames. Submit final world positions after animation and deformation. For ambiguous identities, newly spawned objects or unmatched particles use key zero. Duplicate keys invalidate both matches. `previous_poses()` returns borrowed CPU storage until the next prepare or invalidate. Upload it and `motion_params` before dispatch. Retain all GPU resources until the corresponding fence completes.

Bind set 0 as follows. Keep all storage images at the same input extent and dispatch groups of 8×8 rounded up after a write-to-read barrier from tracing. Provide valid dummy buffers for zero counts.

| Binding | Resource |
| --- | --- |
| 0 | RGBA32_UINT primary image. R holds the zero-based triangle index, static first then dynamic. UINT32_MAX means sky. G and B hold float bits of vertex 1 and 2 barycentrics. The motion pass ignores A. Its low bit marks identity-colored actor hits and static black absorbers for display. |
| 1, 2 | Static and dynamic storage buffers of three 40-byte vertices per triangle, each starting with world XYZ floats. |
| 3 | Previous dynamic poses, three vec4 per current dynamic triangle. First W equals 1 for a match. |
| 4 | 160-byte `MotionParams` storage buffer, current and previous matrices, counts, jitter, reset, four padding bytes and the real frame ID at byte 152. |
| 5 | RG16F unjittered current-to-previous motion in input pixels. Divide by the corresponding input width and height for UV units. |
| 6 | R8_UNORM correspondence validity. Zero on reset, unmatched geometry or offscreen history. |
| 7 | R32F forward device depth, sky at 1. |
| 8 | R32F expected previous linear depth in engine units, zero for sky or invalid correspondence. |

Insert a write-to-read barrier before temporal consumers. Sky motion uses rotation only. Correspondence validity cannot establish prior visibility behind an occluder. Use the consumer's depth and disocclusion checks before accumulation. Call `commit(frame_id)` once after successful reconstruction. Call `invalidate()` on failure or abandoned work. Discard history on teardown.

## Developer trace timings

Use `python -B integration/play.py classic --path-view --exercise --path-timing` from the operator environment. The quick, series and warm exercises also accept this switch. Keep target allocation checks separate. Timing is off by default. The path viewer tags five render-thread timestamps outside active lists. They surround scene tracing, motion, independent resolution and the final draw including native overlays. For this developer route the initial sample reads the scene back and is excluded in each map generation. The viewer polls before a map transition and again at shutdown without waiting. Short runs can end before the device returns any timestamps. Use enough frames for at least one complete pair on every map. Missing results count against coverage.

The launcher groups valid results by generation and reports complete and missing counts. Each clock reports nearest-rank p50, p95 and p99 values for the four stages and for their per-frame sum. CPU microseconds measure elapsed time between the render-thread calls. GPU nanoseconds use the Vulkan timestamp query results. These intervals include any work between markers and the instrumentation itself. Keep CPU and GPU clocks separate. The interval ends before presentation and excludes input, simulation and preceding resource setup. These measurements cannot establish end-to-end response, Reflex operation or a frame-rate target.

## Per-run diagnostics

On the render owner, call `Diagnostics::reset(reflex, map_generation)` between frames. The borrowed Reflex instance must outlive the collector. Call `record(trace)` after the actual present-end marker and before the next frame begins. Call `poll()` for delayed driver reports. The first valid value per interval and frame wins. A device, swapchain, mode, map, content or graphics settings change requires a new run.

Collect at most 4,096 valid frames per run. Outside the measured loop, `summary()` returns separate valid counts and nearest-rank median, p95 and p99 microseconds for each interval. Missing fields stay absent. Check the dropped count for invalid traces or excess samples. Record incomplete coverage with the result. These metrics do not measure display scanout, PC latency or end-to-end response. The synthetic harness exercises the collector with a mock driver. The live desktop still lacks the required source markers.

## Isolated verification

With a disposable external lab, UCRT64 compiler on PATH and `QUADRAY_VULKAN_INCLUDE` pointing to an existing external include directory containing `vulkan/vulkan_core.h`, run `python -B -m unittest discover -s tests -p "test_latency*.py" -v`. The mock dispatch never opens a device. The operator must separately verify shader compilation, camera and animated motion, sky rotation, occlusion, cuts, resource lifetime, live markers, unsupported devices, resize, device loss, latency distributions and unchanged gameplay replay.
