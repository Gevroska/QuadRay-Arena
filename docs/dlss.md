# DLSS Super Resolution and Ray Reconstruction

## Player preferences

Open **Setup → Video** and scroll to the graphics controls. Choose **Apply graphics** to save graphics preferences. Display changes use **Preview** and a separate confirmation. The public source includes settings, validation, shaders and tests. Building it alone does not supply the custom Godot host, NVIDIA runtime or a working vendor provider. Without a verified provider the player keeps the native rendering path.

1. Choose **Output resolution** independently of the window size. **Match display** starts at 100%. **Output scale** requests 50% to 200% of the display width, rounded to a 16:9 scene between 960 × 540 and 7680 × 4320. Check the displayed pixel dimensions before applying.
2. Enable **DLSS** to choose **Scaling quality**. The choices are DLAA, Ultra Quality, Quality, Balanced, Performance, Ultra Performance and Custom. Custom uses whole percentages from 34% to 100%, subject to the runtime limits. DLAA requests native size. Performance at 2560 × 1440 and Ultra Performance at 3840 × 2160 both request 1280 × 720.
3. For adaptive Super Resolution, choose **Auto scaling target FPS** below quality. With multiple approved input sizes, **Minimum input** and **Maximum input** bound the adjustments. GPU time drives input changes while output and HUD stay fixed. A single approved size, DLAA or Ray Reconstruction keeps the resolution fixed. The target cannot override the frame limit or monitor refresh rate.
4. With path tracing, leave **Ray Reconstruction** off for native denoising with optional Super Resolution. Turning it on requests a single pass from noisy radiance and guides to the final image. Turning DLSS scaling off with reconstruction on requests equal input and output sizes. Raw debug mode bypasses both filters and reconstruction while preserving the saved choices. Other renderers may request Super Resolution when the host supports it.
5. **DLSS Model** defaults to **Auto (recommended)**. Each feature remembers its own manual preset. A request does not confirm the active model. **NVIDIA Reflex** is independent of these settings.

## Provider integration

Pass the actual GPU name, feature-specific runtime version, supported letters and render and output dimensions to [the model policy](../integration/dlss_model.gd). Evaluate again after a device, feature, resolution or capability change. The menu shows a target until the renderer verifies the dimensions. A requested letter is a hint. Only an independently confirmed readback for the current configuration may replace the unconfirmed label. Never restore capabilities or a readback from a save.

Supply a fresh snapshot after device or display changes. For launch, [the settings controller](../integration/dlss_page.gd) checks the selected feature's availability, runtime and quality profile for the exact input and output pair. Provide `sr_profiles` and `rr_profiles` independently or answer the main-thread `query_profiles` callback. A failed query clears prior approval. Legacy preset lists alone cannot authorize a launch.

A generic runtime version cannot enable either feature. Supply separate `sr_runtime` and `rr_runtime` fields. The player may report `active_feature`, `active_input` and `active_output` after measuring the current pass. Only the matching feature and dimensions can confirm the active scale. Include `active_manual` and, for Manual, `active_preferred` from the configuration actually submitted. A saved preference alone cannot confirm a letter. Report `sr_effective` or `rr_effective` only for an independently verified active request. Clear stale fields on reconfiguration. A draft can show the Auto recommendation alongside a different manual request. Editing a letter leaves the verified dimensions intact while the effective letter returns to unconfirmed.

The provisional policy for synthetic 310.9.16 capability reports cites [NVIDIA's Super Resolution guidance](https://www.nvidia.com/en-gb/geforce/news/dlss-4-5-super-resolution-available-now/) and [Ray Reconstruction guidance](https://www.nvidia.com/en-us/geforce/news/gamescom-2026-nvidia-geforce-rtx-dlss-4-5-announcements/). The latter also has an [independent D and F comparison](https://www.techspot.com/article/3164-nvidia-dlss-45-ray-reconstruction/). Keep measured local results separate from the suggested presets. Filter the reviewed subset against actual per-feature support for the selected runtime. A new version needs another review. The headless tests use simulated capabilities and do not establish support or speed.

### Vulkan extension discovery

Use [ReconstructionStartup](../integration/reconstruction_startup.hpp) on the startup thread. Version 1 accepts a complete enumeration and the engine's enabled names at each creation step. Supply the instance callback first. After successful instance creation, pass each physical device to the device callback through `device()`. Keep the provider context alive until `reset()`. The sink copies valid names and checks the requested minimum revision against the inventory, even for an extension already enabled by the host. A failed feature loses its own additions. The other feature keeps its independent result.

Append the returned names to a temporary copy of the engine list. Keep the queue descriptions, feature chain and Reflex requirements intact. The list allows 64 additional names. Inventories and enabled lists allow 4096 entries each. A new GPU query invalidates the device list. A new instance query or reset invalidates both lists. Reset before unloading the provider or retrying with the original engine configuration. A `requested` result only confirms extension discovery. Verify actual device creation and per-feature support separately.

Run [the synthetic startup test](../tests/test_reconstruction_startup.py) with the external Vulkan headers. The test exercises SR and RR without a vendor runtime or GPU.

## Resource checks

Use `python -B integration/play.py classic --quick --path-view --check-targets` with the authorized local environment and rebuilt native engine. The developer exercise traces at 1280 × 720. It prepares SR with resolved color and RR with noisy radiance. Each generation uses its first submitted view for 2560 × 1440 and its second for 3840 × 2160. Each target starts with fresh history and its own jitter cycle of 32 or 72 samples respectively. The exercise keeps the second target for later views. It validates six or ten resource descriptors respectively against the same frame and generation. The [target owner](../integration/path_targets.gd) allocates constant unit exposure and a writable HDR output. It clears the borrowed bindings before switching routes and retires each allocation after inspection. The normal developer window displays the independent resolve. No provider writes or presents those target images. Keep this exercise separate from timing measurements.

The [Vulkan validator](../integration/reconstruction_device.hpp) checks the selected device, queue family, frame, generation, lifetime token, image role, depth convention, usage, format, descriptor layout and nonoverlapping memory ranges. A future host adapter must supply accurate native metadata and keep the backing resources alive through GPU completion. The synchronous callback borrows those bindings. Opaque engine IDs are never converted directly to Vulkan handles. The [mock tests](../tests/test_reconstruction_device.py) use external Vulkan headers and synthetic metadata.

## Godot presentation and resource lifetime

The [path view](../integration/path_view.gd) accepts an optional reconstruction provider on its render thread. Install it between frames outside active draw lists. The regular desktop has no vendor adapter installed. Without a provider, the ordinary desktop uses its local resolve and does not allocate reconstruction targets. Unsupported framebuffer sizes use the same path.

A provider chooses a supported pass during configuration. It receives a copy of the current view and temporal parameters, the resource manifest and a borrowed image list. It must track GPU access on the same device, order its output write before sampling, and finish using each input before reuse or destruction. On a same-map scene rebuild, `release_inputs()` may return true only after arranging safe retirement of every old input. Otherwise the view retires the entire provider configuration before freeing the scene. The replacement inputs start a fresh camera history. A configuration that failed stays disabled on that map across scene growth.

A fixed desktop RR launch can also keep its configuration across a new round or map. The device, negotiated dimensions, live targets and deferred completion contract must still match. The view confirms the last recording and calls `release_inputs()` before freeing the old scene. It keeps the output, exposure texture and increasing completion tickets while resetting the camera history and meter. If recording or input retirement fails, the view uses local denoising for that generation. The transition frame keeps the grid chosen for coverage. The next frame uses the native trace limit.

A successful submission identifies the output image, frame number, map generation and history epoch. The image remains owned by the view. A stale receipt, lost texture or failed output binding selects the local resolve for this frame and retires the failed configuration. No second evaluation runs on that frame. Returning to the native jitter cycle resets history on the next frame. The local resolve remains available as a standby image during RR. Only the original noisy radiance feeds RR.

### Synthetic Vulkan presentation check

In an empty external Godot project, copy the files listed by `PATH_FILES` in [desktop.py](../integration/desktop.py) and [provider_gpu_check.gd](../integration/provider_gpu_check.gd) from the integration directory. Run the pinned Godot executable with `--rendering-method forward_plus --rendering-driver vulkan --audio-driver Dummy --path . --script provider_gpu_check.gd`. Use a device that supports the scene tracer. The check is excluded from the desktop package.

Each of the four combinations of pass and output size uses four frames. The first dispatch writes a split color pattern. Changing the atlas revision replaces the input images and resets history. The second dispatch reverses the pattern in the same output allocation. The third evaluation fails without writing, leaving the previous pattern in memory. The third and fourth frames must show the local resolve. Six sampled output pixels per frame check the two corners and the center boundary. Require four `QR_PROVIDER_CASE` records with successful growth, readback, rebind and reset, then `QR_PROVIDER_GPU ok frame=16`. This verifies the presentation path with a compute shader. It does not evaluate DLSS or measure image quality.

## Scope and evidence

[dlss.hpp](../integration/dlss.hpp) implements the render-thread routing and validation contract. [The synthetic test](../tests/test_dlss.py) drives a CPU mock provider with no vendor files or GPU. Run `python -B -m unittest discover -s tests -p test_dlss.py -v` with g++ and an external lab as described in [setup](setup.md). A skipped test provides no evidence.

The mock exercises option selection, image metadata, reset sequencing, rejection, cleanup and retry. A successful mock evaluation says nothing about driver support, real images, latency, license clearance or a working runtime. No SDK, vendor provider, runtime loader or download is included here. Keep the existing renderer available with no provider.

The [Godot resource adapter](../integration/reconstruction_images.gd) collects matching scene and motion outputs on the render thread. Its [wire format](scene.md#reconstruction-resource-manifest-v1) feeds the [native decoder](../integration/reconstruction.hpp). Run `python -B -m unittest discover -s tests -p test_reconstruction.py -v` with the pinned external Godot executable available through `QUADRAY_GODOT` to test the four synthetic route and resolution combinations across both languages.

## Contract v1

One render thread constructs, calls and destroys a noncopyable `qr::dlss::Session` per device and viewport. It borrows a provider that must outlive it. Pass a null pointer when unavailable. Recreate the session on device or viewport replacement. The provider owns any native frame token, command buffer association, feature state, resource resolution and GPU fences. All callbacks are synchronous and nonthrowing. No simulation clock, input, server or prediction state crosses this interface.

Call `configure` at a settings change or explicit retry, before selecting scene inputs. The request names the output extent and the desired SR and RR flags. RR requires SR. The router asks for support on the bound device and queries the recommended input independently for each requested feature. Only these fixed pairs qualify.

| Input | Output | Quality |
|---|---|---|
| 1280 × 720 | 2560 × 1440 | Performance |
| 1280 × 720 | 3840 × 2160 | Ultra Performance |

Reject a different recommendation even if a dynamic range includes 720p. Select SR alone if the RR probe fails and SR qualifies. Supply a clean, separately denoised or raster scene in that case. Use the fallback renderer if no such input exists. An RR plan consumes noisy path-traced radiance. RR performs the upscale in the same pass. Never run SR after RR.

`Plan` describes preflight. Only a successful `Result` authorizes using the output. Report `evaluated` for the actual pass, `upscaled()` for resolution reconstruction and `reconstructed()` for ray denoising. On a failed setup or evaluation, retire even partial resources, discard the output, restore normal rendering and wait for explicit reconfiguration. Never retry a failed evaluation on the same frame. Invalid packets bypass the provider. A rejected sequence cannot overwrite newer history.

### Frame handoff

The temporal and view adapters supply unjittered column-major float matrices, including current and previous world-to-clip, both view transforms and both projection transforms. Use the same camera as the raster or path pass. Convert conventions and validate projections and inverses at the provider boundary. The router checks finite, nonempty matrices only. Pixel jitter uses the top-left origin with right and down positive. Exposure is a positive linear multiplier matching the exposure image.

Use unsigned 64-bit counters in 1 through 2⁶³ − 1. Increase the real presentation frame ID throughout a session. Never reuse it for a generated frame. Map generation cannot decrease. History epoch cannot decrease within a map. Force a reset on first use, reconfiguration, gaps, changed map or epoch, explicit cuts and recovery from invalid inputs. Use current transforms as previous on reset. Stamp the image set with the same frame and map generation.

| Image | Required representation |
|---|---|
| Color and output | Linear HDR RGBA16F before UI and tone mapping. Input at 720p and distinct writable output at target size |
| Depth | Forward device depth in D32F or R32F. RR also accepts R32F linear view depth consistent with motion |
| Motion and validity | Dense RG16F current-to-previous pixels without jitter, including camera and object motion. Scale by reciprocal input dimensions. R8 validity is for the adapter to resolve invalid motion before tagging |
| Exposure | 1 × 1 R32F |
| RR guides | Linear diffuse and specular albedo in separate RGBA16F images, normalized world-space shading normals with linear roughness in alpha in RGBA16F, primary-surface specular hit distance in R32F world units |

Use 720p for all inputs except exposure. IDs refer to distinct full images. The provider must verify actual ownership, usage flags, extents, formats, depth and sky conventions, synchronization and tags, including any aliasing hidden by distinct IDs. Borrow CPU references only for the call. Hold images until GPU completion, including failure paths. Defer feature destruction until previous GPU work retires.

## Vendor steps still blocked or unverified

These are candidate references for a future reviewed provider. The project fork has a different Streamline revision. Check the actual package and engine ABI again before integration.

1. Resolve the [rights review](rights.md) first. Under NVIDIA's [DLSS 310.9.16 license and supplement](https://github.com/NVIDIA/DLSS/blob/v310.9.16/LICENSE.txt), use constitutes acceptance. Review sections 1–4 on object distribution, notices, downstream terms and restrictions on subjecting SDK material to open-source obligations. Review the supplement for hardware, cloud, notification, updates and branding. No agreement was accepted here. No GPL exception or permission to combine or distribute is assumed. The [Streamline 2.14.16 license](https://github.com/NVIDIA-RTX/Streamline/blob/v2.14.16/license.txt) separately identifies Nsight Perf files. Exclude them and review [third-party notices](https://github.com/NVIDIA-RTX/Streamline/blob/v2.14.16/3rd-party-licenses.md) and plugins individually.
2. Follow the [Streamline initialization and Vulkan guide](https://github.com/NVIDIA-RTX/Streamline/blob/v2.14.16/docs/ProgrammingGuide.md). Establish approved application identity, signed modules, offline behavior and private logging controls. Disable downloaded plugins and OTA flags. Verify actual network behavior separately. Initialize before Vulkan calls, check required extensions, features and queues before device creation, register the Vulkan device as required and recheck support on the selected adapter after initialization. This requires an engine integration point before normal rendering starts.
3. Map each probe to `slIsFeatureSupported` and the feature-specific optimal-settings query. Use the [SR guide](https://github.com/NVIDIA-RTX/Streamline/blob/v2.14.16/docs/ProgrammingGuideDLSS.md) for `slDLSSGetOptimalSettings` and the [RR guide](https://github.com/NVIDIA-RTX/Streamline/blob/v2.14.16/docs/ProgrammingGuideDLSS_RR.md) for `slDLSSDGetOptimalSettings`. Apply compatible options, including packed normals for RR. Submit constants and tags on the same frame token and viewport as the single `slEvaluateFeature` call. Restore command state on every exit. Handle asynchronous errors, device loss, feature release and shutdown before destroying the device.
4. Qualify both resolutions separately with real runtime evidence. Verify disocclusions, moving models, camera cuts, map switches, restarts, HUD isolation, driver denial and clean fallback. Compare gameplay state and real frame timing against the native baseline. Keep raw captures and logs external.
