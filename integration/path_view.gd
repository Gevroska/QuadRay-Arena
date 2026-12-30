# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Only prepare() accesses the main-thread cache. Frames handed
# to the render thread own immutable snapshots, including the atlas revision.
const Probe := preload("res://world_trace.gd")
const Atlas := preload("res://world_atlas.gd")
const Scene := preload("res://path_scene.gd")
const Images := preload("res://reconstruction_images.gd")
const Targets := preload("res://path_targets.gd")
var _cache := preload("res://path_materials.gd").new()
# Set before prepare(). Changes take effect on the next map generation.
var roughness_source: Callable:
    get: return _cache.roughness_source
    set(value): _cache.roughness_source = value
var material_use_source: Callable:
    get: return _cache.material_use_source
    set(value): _cache.material_use_source = value
var _received := 0
var _retired := 0
var _exercise := "--exercise" in OS.get_cmdline_user_args()
var _check_targets := _exercise and OS.get_environment("QR_CHECK_TARGETS") == "1"
var _timing := _exercise and not _check_targets and OS.get_environment("QR_PATH_TIMING") == "1"

# Set once before handing the view to the renderer. Desktop sessions never
# opt into probe readback, target validation or timing through launch flags.
var raw_path := false
var path_vertices := Scene.MAX_PATH_VERTICES
var path_samples := 1
var reflection_depth := 4
var shadow_samples := 1
var gi_depth := 3
var dynamic_samples := 1
var emissive_samples := 1
var direct_samples := 1
var trace_limit := Images.INPUT
# An optional provider must confirm this exact pair before match creation.
var agreed_input := Vector2i.ZERO
var agreed_output := Vector2i.ZERO
var desktop := false:
    set(enabled):
        desktop = enabled
        if enabled:
            _exercise = false
            _check_targets = false
            _timing = false

var _status := "WAITING"

# Read only in the completion callback, before queuing the next frame.
func desktop_status() -> String:
    return _status

# Render thread only, after draw succeeds. A negotiated provider can still
# fall back to the clean image on this frame.
func presented_route() -> String:
    # Registration cannot prove which branch the GPU used.
    if (_completion.is_valid() or not desktop or raw_path or not _bound_color.is_valid()
            or _bound_color != _targets._output or not _present.reconstructed): return ""
    if _route_mode == Images.SR: return "DLSS SR"
    if _route_mode == Images.RR: return "DLSS RR"
    return ""

# Render thread, only after a traced draw. This note is never a receipt.
# The GPU can still choose the clean image for a deferred submission.
var _route_note := ""

func reconstruction_note() -> String:
    if not desktop or raw_path: return ""
    if _completion.is_valid() and _ticket and _route_mode:
        return "SR unconfirmed" if _route_mode == Images.SR else "RR unconfirmed"
    return _route_note

func presented_input() -> Vector2i:
    return _scene.extent()

# Borrow only between a successful begin and the end of the current list.
func detail_coverage(shader: RID) -> RID:
    return _present.detail_set(shader, _scene.depth)

func detail_jitter() -> Vector2:
    return _camera.jitter

func _trace_extent(framebuffer: Vector2i, epoch := 0, device: RenderingDevice = null) -> Vector2i:
    if _check_targets: return Images.INPUT
    # The coverage prepass runs before begin() retires the previous map.
    var retry := epoch > _generation or (device != null and device != _device)
    var grid := _launch_input if retry and _target_fps else agreed_input
    if (desktop and not raw_path and _provider and framebuffer == agreed_output
            and (framebuffer != _failed_output or retry)
            and Images.valid_extents(grid, framebuffer, true)): return grid
    # Match framebuffers are 16:9. Preserve smaller allocation fallbacks.
    if desktop and framebuffer.x > trace_limit.x: return trace_limit
    return framebuffer

func available(rd: RenderingDevice) -> bool:
    return Scene.supported(rd)

# Failure-only classification. The normal packet gate always runs first.
# Log fixed categories only, never raw values from the engine.
const ISSUES := ["unknown", "light", "map", "memory", "actor", "mesh", "material",
        "pose", "blend", "axis", "transform", "brush", "capacity"]

static func packet_issue(frame: PackedByteArray, tail: int, epoch: int) -> String:
    if tail < 0 or tail + 48 > frame.size(): return "short"
    var version := frame.decode_u32(tail)
    if not Probe.valid_version(version): return "version"
    var word := frame.decode_u32(tail + 44)
    if word & 0x80000000:
        var issue := frame.decode_u32(tail + 36) - 0x51520000
        if (version == 0x51524602 and word == 0x80000000 and tail + 48 == frame.size()
                and frame.decode_u32(tail + 24) == 0 and frame.decode_u32(tail + 32) == 0
                and issue > 0 and issue < ISSUES.size()):
            return ISSUES[issue]
        return "producer"
    if version == 0x51524601 and word: return "reserved"
    if (frame.decode_u32(tail + 36) & 0xffff0000) == 0x51520000: return "producer"
    if frame.decode_u32(tail + 4) != epoch: return "generation"
    var counts := frame.decode_u32(tail + 24)
    var dynamic_count := counts & 0xffff
    var lamps := counts >> 16
    if dynamic_count > 32 or not Probe.valid_lamp_count(version, lamps):
        return "counts"
    if frame.decode_u32(tail + 28) >> dynamic_count: return "mask"
    return "length"

func prepare(frame: PackedByteArray, pos: int, fetch: Callable = Probe._fetch) -> Dictionary:
    if pos < 64 or frame.size() < pos + 64 or frame.decode_u32(60) != 0x51520403: return {}
    var epoch := frame.decode_u32(56)
    # The pending-frame barrier ensures the previous render callback has
    # returned before the main thread observes any disabled generation.
    if _disabled > _retired:
        _retired = _disabled
        _cache.clear()
        fetch.call(-4294967296 - _retired)
    if epoch > _received and _received > 0:
        _cache.clear()
        _retired = maxi(_retired, _received)
        _received = 0
    if epoch <= _retired: return {"epoch": epoch, "error": "retired"}
    var count := frame.decode_s32(pos + 56)
    if epoch < _received or count < 0 or count > 36864 or count % 3:
        return {"epoch": epoch, "error": "layout"}
    var tail := pos + 64 + count * 12
    if not Probe.valid_frame(frame, tail, epoch):
        return {"epoch": epoch, "error": "packet", "issue": packet_issue(frame, tail, epoch)}
    var data := PackedByteArray()
    if epoch != _received:
        var response: Variant = fetch.call(-epoch)
        if not response is PackedByteArray: return {"epoch": epoch, "error": "world"}
        data = response
        _received = epoch
    var counts := frame.decode_u32(tail + 24)
    var first := tail + 48 + Probe.light_count(counts) * 32
    var end := first + frame.decode_u32(tail + 32)
    if not _cache.update(epoch, data, frame.slice(first, end), fetch):
        return {"epoch": epoch, "error": _cache.last_error}
    return {"epoch": epoch, "seq": frame.decode_u32(52), "time_ms": frame.decode_u32(tail + 8),
        "continuity": frame.decode_u32(tail + 44),
        "dynamic_count": counts & 0xffff, "map_lights": counts >> 16, "sun": Probe.has_sun(frame.decode_u32(tail)),
        "spots": bool(frame.decode_u32(tail) & Probe.SPOTS),
        "brushes": frame.slice(end),
        "camera": frame.slice(pos, pos + 56), "lights": frame.slice(tail + 48, first),
        "planes": Vector2(frame.decode_float(tail + 16), frame.decode_float(tail + 20)),
        "pack": _cache.pack, "revision": _cache.revision, "actors": _cache.actors,
        "skipped": frame.decode_u32(tail + 12) + frame.decode_u32(tail + 36)}

# The provisional eye light only supports maps without retained points or a sun.
# Dynamic effects must not switch it on and off as they enter the scene.
static func scene_lights(packet: Dictionary) -> PackedByteArray:
    if packet.map_lights > 0: return packet.lights
    return Probe.with_eye_light(packet.camera, packet.lights)

# Lamp strengths are already radiometric. Decode just the authored tint,
# preserving peak intensity and leaving transient effects and the eye lamp alone.
static func _tint(rgb: Vector3) -> Vector3:
    var peak := maxf(rgb.x, maxf(rgb.y, rgb.z))
    if peak <= 0.0: return Vector3.ZERO
    var linear := Color(rgb.x / peak, rgb.y / peak, rgb.z / peak).srgb_to_linear()
    return Vector3(linear.r, linear.g, linear.b)

# Approximate a glowing horizon when a strongly colored sun is the only
# sky color hint. Move a bounded share of its peak irradiance into the
# diffuse hemisphere. Leave neutral daylight and very dim suns alone.
static func _diffuse_share(tint: Vector3, peak: float) -> float:
    if peak < 0.0001 or peak > 65504.0: return 0.0
    var saturation := 1.0 - tint[tint.min_axis_index()]
    return minf(0.875 * peak, 0.2) * smoothstep(0.0, 0.5, saturation)

# Adapt cool daylight without whitening saturated colored skies. Classify
# the original linear tint once per contribution, before the horizon square
# can exaggerate its blue excess. Preserve each contribution's luminance.
static func _daylight(value: Vector3, tint: Vector3) -> Vector3:
    var blue := tint.z - maxf(tint.x, tint.y)
    if blue <= 0.0: return value
    var white := minf(tint.x, tint.y)
    var weight := smoothstep(0.0, 0.5, blue) * smoothstep(0.0, 1.0 / 3.0, white)
    var luminance := value.dot(Vector3(0.2126, 0.7152, 0.0722))
    return value.lerp(Vector3.ONE * luminance, weight)

static func map_lighting(lights: PackedByteArray, moving: int) -> PackedByteArray:
    var result := lights.duplicate()
    for pos in range(moving * Scene.LIGHT_BYTES, lights.size(), Scene.LIGHT_BYTES):
        var rgb := Scene._vector(lights, pos + 16)
        # Leave malformed or zero records intact for the scene validator.
        if not rgb.is_finite() or rgb[rgb.min_axis_index()] < 0.0:
            continue
        var peak := rgb[rgb.max_axis_index()]
        if peak == 0.0: continue
        var tint := _tint(rgb)
        var value := tint * peak
        if pos + Scene.LIGHT_BYTES == lights.size() and Scene._sun_count(lights):
            if peak > 65504.0: continue
            value = _daylight(tint * (peak - _diffuse_share(tint, peak)), tint)
        for axis in 3: result.encode_float(pos + 16 + axis * 4, value[axis])
    return result

# Use the authored sun as a hue estimate for diffuse skylight. A second
# tint factor deepens colored horizons. Neutral or absent suns stay gray.
static func skylight(lights: PackedByteArray) -> Vector3:
    var neutral := Vector3.ONE * 0.1
    if not Scene._sun_count(lights): return neutral
    var rgb := Scene._vector(lights, lights.size() - 16)
    if not rgb.is_finite() or rgb == Vector3.ZERO or rgb[rgb.min_axis_index()] < 0.0: return neutral
    var tint := _tint(rgb)
    var diffuse := _diffuse_share(tint, rgb[rgb.max_axis_index()])
    return _daylight((neutral + Vector3.ONE * (diffuse / PI)) * tint * tint, tint)

# Render thread only. All references below retire before the framebuffer.
var _scene := Scene.new()
var _motion := preload("res://motion_pass.gd").new()
var _resolve := preload("res://path_resolve.gd").new()
var _camera := preload("res://path_camera.gd").new()
var _present := preload("res://path_present.gd").new()
var _image := RID()
# Keep the immutable source alive for exactly the uploaded texture's lifetime.
var _atlas_source: Image
var _device: RenderingDevice
var _capacity := 0
var _revision := 0
var _bound_color := RID()
var _bound_fb := RID()
var _disabled := 0
var _generation := 0
var _frames := 0
var _eligible := 0
var _submitted := 0
var _reused := 0
var _fallbacks := 0
var _reasons: Dictionary[String, int] = {}
var _resets := 0

# The output allocation is reused. A matching RID alone does not identify
# a frame, especially when restarting the sequence on another map.
class Submission extends RefCounted:
    var color: RID
    var seq: int
    var epoch: int
    var history: int
    # Deferred providers must echo the borrowed pair on registration.
    # This validates routing only. The GPU still selects the visible color.
    var completion_word: RID
    var completion_ticket := 0

    func _init(image: RID, frame: int, generation: int, reset_id: int) -> void:
        color = image
        seq = frame
        epoch = generation
        history = reset_id

# Optional render-thread adapter. Calls are synchronous and non-reentrant.
# Borrow the call arguments only during evaluate. Pin any submitted native
# resources through their actual fences, including partial work on failure.
# A matching receipt identifies a candidate, not an ordered GPU write.
class ReconstructionProvider extends RefCounted:
    func configure(_rd: RenderingDevice, _input: Vector2i, _output: Vector2i) -> int:
        return 0

    func evaluate(_manifest: PackedByteArray, _textures: Array[RID], _params: PackedByteArray,
            _camera: PackedByteArray, _planes: Vector2, _history_epoch: int) -> Submission:
        return null

    # Called once after validating a candidate, before exposure or drawing.
    # Return true only if this exact write is guaranteed visible to both
    # Godot compute and fragment reads on this device. A queued callback
    # or a successful image lookup is insufficient. Never wait here for
    # a later render-thread callback. Refusal goes directly to retire().
    func order_for_sampling(_rd: RenderingDevice, _output: RID, _seq: int,
            _epoch: int, _history: int) -> bool:
        return false

    # Optional deferred contract v1. Select it once per route. A queued
    # callback must never pass the synchronous order_for_sampling gate.
    func deferred_contract() -> int:
        return 0

    # Render owner, outside lists. Success means this exact submission
    # registered all input reads, the slot-5 write and the completion write
    # in the same graph. Publish ticket only after a successful output write.
    # A refused recording leaves zero. Preserve tracked layouts, order both
    # writes before shader reads and retain native leases through the fence.
    # Never free the borrowed completion buffer or its captured allocation.
    func enqueue_deferred(_manifest: PackedByteArray, _textures: Array[RID],
            _params: PackedByteArray, _camera: PackedByteArray, _planes: Vector2,
            _history_epoch: int, _completion: RID, _ticket: int) -> Submission:
        return null

    # Check the prior recording before permitting history reuse. Never wait
    # on the graph owner. Unknown, cancelled and failed recordings retire
    # the route. An affirmative answer is not proof of GPU completion.
    func recorded_deferred(_completion: RID, _ticket: int) -> bool:
        return false

    # Scene growth or a new map can replace every input at once. Return true
    # only if all reads are ordered through resource retirement and the
    # provider can accept replacement inputs on the next reset.
    func release_inputs() -> bool:
        return false

    # Optional SR subrect negotiation between recordings. Existing bindings
    # remain pinned until their own fences. Refusal preserves the old route.
    func resize_sr(_next: Vector2i) -> bool:
        return false

    # Includes rejected configure, evaluate and order_for_sampling calls.
    # Cancel unrecorded callbacks and drain or transfer outstanding image
    # leases to fence-backed ownership before returning. The view can
    # release every borrowed RID immediately after this call.
    func retire() -> void:
        pass

var _provider: ReconstructionProvider
var _launch_mode := 0
var _launch_input := Vector2i.ZERO
var _launch_levels: Array[Vector2i] = []
var _target_fps := 0
var _frame_cap := 0

# Main thread, once on a fresh desktop view before the first render callback.
# Only a detached, feature-specific profile can select a grid. The factory
# must retain the requested quality, runtime and model and revalidate them
# against the live device in configure() and on any subsequent SR resize.
func bind_launch(plan: Dictionary, factory: Callable) -> bool:
    if (not desktop or raw_path or _provider or _generation
            or plan.get("renderer") != "path" or plan.get("raw_path") != false): return false
    _route_note = ""
    if plan.get("requested") in ["sr", "rr"]:
        _route_note = "SR unavailable" if plan.requested == "sr" else "RR unavailable"
    if not factory.is_valid() or not _read_profile(plan): return false
    var provider: Variant = factory.call(plan.duplicate(true))
    if not provider is ReconstructionProvider:
        _launch_mode = 0
        agreed_input = Vector2i.ZERO
        agreed_output = Vector2i.ZERO
        _target_fps = 0
        _launch_levels.clear()
        _launch_input = Vector2i.ZERO
        return false
    set_provider(provider)
    return true

# Raster uses the same profile validation and delayed GPU controller on
# a fresh instance. Only the presenter acquires and retires the provider.
func bind_raster(plan: Dictionary, renderer: String, factory: Callable,
        inputs: RefCounted, presenter: RefCounted) -> Variant:
    if (renderer not in ["faithful", "enhanced", "rt"] or renderer != plan.get("renderer")
            or plan.get("raw_path") != false or plan.get("requested") != "sr"
            or not factory.is_valid() or _generation or _provider or _launch_mode
            or not _read_profile(plan)): return null
    var provider: Variant = factory.call(plan.duplicate(true))
    if not provider is ReconstructionProvider or provider.deferred_contract() != 1: return null
    desktop = true
    inputs.input_size = agreed_input
    inputs.output_size = agreed_output
    if _target_fps: inputs.controller = self
    presenter.call(&"install", inputs, provider)
    return inputs

func _read_profile(plan: Dictionary) -> bool:
    var request: Variant = plan.get("supported")
    if not request is Dictionary or request.is_empty(): return false
    var feature: Variant = request.get("feature")
    var src: Variant = request.get("input")
    var dst: Variant = request.get("output")
    var levels: Variant = request.get("levels")
    var fps: Variant = request.get("target_fps")
    var runtime: Variant = request.get("runtime")
    if (feature not in ["sr", "rr"] or feature != plan.get("requested")
            or not request.get("quality") is String or request.quality != plan.get("quality")
            or not runtime is String or runtime.strip_edges().is_empty()
            or not request.get("preset") is String
            or not src is Vector2i or not dst is Vector2i or dst != plan.get("output")
            or not Images.valid_extents(src, dst, true) or not levels is Array or src not in levels
            or not fps is int or fps < 0 or fps > 240 or (fps > 0) != (levels.size() > 1)
            or (fps and (feature != "sr" or src == dst))): return false
    var approved: Array[Vector2i] = []
    for size: Variant in levels:
        if (not size is Vector2i or (fps and size == dst)
                or (not approved.is_empty() and size.x <= approved.back().x)
                or not Images.valid_extents(size, dst, true)): return false
        approved.append(size)
    agreed_input = src
    _launch_input = src
    agreed_output = dst
    _launch_mode = Images.SR if feature == "sr" else Images.RR
    _launch_levels = approved
    _target_fps = fps
    _frame_cap = 0
    return true

var _targets := Targets.new()
var _route_device: RenderingDevice
var _route_output := Vector2i.ZERO
var _route_input := Vector2i.ZERO
var _route_mode := 0
var _failed_output := Vector2i.ZERO
var _history_epoch := 0
# A separate zeroed storage word per route. Never reuse a ticket with
# this word, including retries, history resets, scene growth and resize.
var _completion: RID
var _ticket := 0

func _open_completion() -> bool:
    var version := _provider.deferred_contract()
    if version == 0: return true
    if version != 1 or not _route_device: return false
    _completion = _route_device.storage_buffer_create(4, PackedInt32Array([0]).to_byte_array())
    return _completion.is_valid()

# Poll each recording once across the prepass, resize and camera checks.
# A negative ticket remembers refusal until retirement. The GPU completion
# word remains the consumer's authority.
var _recorded_ticket := 0

func _can_continue() -> bool:
    if not _completion.is_valid() or _ticket == 0 or _ticket == _recorded_ticket: return true
    if _recorded_ticket == -_ticket: return false
    if _ticket < 0xffffffff and _provider.recorded_deferred(_completion, _ticket):
        _recorded_ticket = _ticket
        return true
    _recorded_ticket = -_ticket
    return false

# Between frames, outside active lists. Reinstalling the same adapter is
# an explicit retry. The ordinary desktop has no provider by default.
func set_provider(next: ReconstructionProvider) -> void:
    _end_route()
    _failed_output = Vector2i.ZERO
    _route_note = ""
    _provider = next
    _camera.discard()

# Keep the rejection across a rebuild at the native trace limit. That
# smaller grid might itself be a valid SR pair, but it was never agreed.
func _retire_provider(failed := true, reason := "frame failed") -> void:
    _reset_adaptive()
    if _target_fps: agreed_input = _launch_input
    _clear_resize_delays()
    _raise_watch = 0
    _unsettled_raises = 0
    _recovery_hold = RECOVERY_HOLD
    _sample_count = 0
    _reversals.clear()
    if failed:
        _failed_output = _route_output
        var feature := _launch_mode if _launch_mode else _route_mode
        if feature in [Images.SR, Images.RR]:
            _route_note = ("SR " if feature == Images.SR else "RR ") + reason
    if _bound_color.is_valid():
        _present.release_inputs()
        _bound_color = RID()
    _provider.retire()
    if (_completion.is_valid() and is_instance_valid(_route_device)
            and _route_device == RenderingServer.get_rendering_device()):
        _route_device.free_rid(_completion)
    _completion = RID()
    _ticket = 0
    _recorded_ticket = 0
    _targets.close()
    _route_mode = 0

func _end_route() -> void:
    if _route_mode: _retire_provider(false)
    _route_device = null
    _route_output = Vector2i.ZERO
    _route_input = Vector2i.ZERO

# Call before the coverage prepass selects its input grid. Only the live
# negotiated SR route can replace its input without retiring the provider.
func resize_sr(rd: RenderingDevice, generation: int, size: Vector2i, output: Vector2i) -> bool:
    if (not desktop or raw_path or not _provider or _route_mode != Images.SR
            or not rd or _device != rd or _route_device != rd or generation != _generation
            or _camera._pending or not _scene.frame_id()
            or _scene.generation() != generation or _scene.extent() != agreed_input
            or _route_input != agreed_input or _route_output != output or agreed_output != output
            or (_launch_mode and size not in _launch_levels)
            or size == output or not Images.valid_extents(size, output, true)): return false
    if not _can_continue(): return false
    if size == _route_input: return true
    return _scene.resize_outputs(size, _commit_sr_size)

# Render thread, between frames. Allocate and bind the replacement guides
# before asking the active SR lease to change. Rejection leaves the old
# presentation bindings, camera and temporal history untouched.
func _commit_sr_size(size: Vector2i) -> bool:
    var motion := preload("res://motion_pass.gd").new()
    var resolve := preload("res://path_resolve.gd").new()
    if (not motion.start(_scene, _motion.programs)
            or not resolve.start(_scene, motion, _resolve.programs)
            or not _targets.resize_sr(_device, _route_input, size, _route_output, _provider.resize_sr)):
        resolve.close()
        motion.close()
        return false
    _present.release_inputs()
    _bound_color = RID()
    _resolve.close()
    _motion.close()
    _motion = motion
    _resolve = resolve
    _reset_adaptive()
    _camera.discard()
    _route_input = size
    agreed_input = size
    return true

func _camera_output(rd: RenderingDevice, input: Vector2i, framebuffer: Vector2i) -> Vector2i:
    if raw_path:
        _end_route()
        return input
    if _check_targets:
        return Images.TARGETS[mini(_submitted, Images.TARGETS.size() - 1)]
    if not desktop or not _provider: return input
    if framebuffer == _failed_output: return input
    _failed_output = Vector2i.ZERO
    _route_note = ""
    var negotiated := input == agreed_input and framebuffer == agreed_output
    # A smaller framebuffer may also be a valid legacy pair. It has no
    # approval for this launch, even if the input happens to be 720p.
    if (_launch_mode and not negotiated) or not Images.valid_extents(input, framebuffer, negotiated):
        _end_route()
        if _launch_mode:
            _route_note = "SR size mismatch" if _launch_mode == Images.SR else "RR size mismatch"
        return input
    if _route_device != rd or _route_output != framebuffer or _route_input != input:
        _end_route()
        _route_device = rd
        _route_output = framebuffer
        _route_input = input
        _route_mode = _provider.configure(rd, input, framebuffer)
        if (_route_mode not in [Images.SR, Images.RR] or (_launch_mode and _route_mode != _launch_mode) or not
                (_targets.start(rd, framebuffer, input, true) if negotiated else _targets.start(rd, framebuffer))
                or not _open_completion()):
            _retire_provider(true, "setup failed")
    elif not _can_continue():
        _retire_provider(true, "recording failed")
    return framebuffer if _route_mode else input

# The resolve remains available even on RR. A failed evaluation keeps the
# current jitter through draw and commit. Returning to input size on the next
# prepare resets the camera and resolve together, including same-size DLAA.
func _frame_color(packet: Dictionary, clean: RID) -> RID:
    if not _route_mode: return clean
    var source := clean if _route_mode == Images.SR else RID()
    if (_camera.params.size() == 160 and _camera.params.decode_u64(152) == packet.seq
            and _targets.prepare(_scene, _motion, packet.epoch, packet.seq, _route_mode, source)):
        var textures := _targets.textures
        var manifest := _targets.manifest
        var count := 6 if _route_mode == Images.SR else 10
        if textures.size() == count and manifest.size() == Images.HEADER + Images.ENTRY * count:
            var expected := textures[5]
            if _camera.reset: _history_epoch += 1
            var result: Submission
            var deferred := _completion.is_valid()
            if deferred:
                if _ticket >= 0xffffffff:
                    _retire_provider()
                    return clean
                _ticket += 1
                result = _provider.enqueue_deferred(manifest, textures, _camera.params.duplicate(),
                        packet.camera.duplicate(), packet.planes, _history_epoch, _completion, _ticket)
            else:
                result = _provider.evaluate(manifest, textures, _camera.params.duplicate(),
                        packet.camera.duplicate(), packet.planes, _history_epoch)
            if (result and result.color.is_valid() and result.color == expected
                    and (not deferred or (result.completion_word == _completion
                            and result.completion_ticket == _ticket))
                    and result.epoch == packet.epoch and result.seq == packet.seq
                    and result.history == _history_epoch and textures.size() == count
                    and _targets.textures == textures
                    and (deferred or _provider.order_for_sampling(_route_device, expected, packet.seq,
                            packet.epoch, _history_epoch))
                    and textures.size() == count and _targets.textures == textures):
                # Use the validated target, never a mutable receipt field
                # after the adapter has run. The same RID is reused next frame.
                _targets.clear()
                return expected
    _retire_provider()
    return clean

func _bind_color(rd: RenderingDevice, fb: RID, color: RID, clean := RID()) -> bool:
    if _bound_fb != fb:
        if _bound_fb.is_valid(): _present.close()
        _bound_fb = fb
        _bound_color = RID()
    # A previous draw may have lost its uniform set. Rebind here, after
    # the caller has ended that draw list, even if the image is unchanged.
    if _bound_color == color and _present.last_error.is_empty():
        return color.is_valid() and (not _completion.is_valid()
                or _present.advance_ticket(_completion, clean, _ticket))
    if _bound_color.is_valid(): _present.release_inputs()
    _bound_color = RID()
    var sr := _route_mode == Images.SR and color != clean and clean.is_valid()
    if _completion.is_valid() and not _present.stage_ticket(_completion, clean, _ticket): return false
    if not _present.start(rd, fb, color, _scene.depth, _motion.device_depth,
            _scene.primary, _scene.radiance, _scene.world_count if sr else 0,
            clean if sr else RID(), _motion.validity if sr else RID()): return false
    _present.reconstructed = _route_mode != 0 and clean.is_valid() and color != clean
    _bound_color = color
    return true

# If an output cannot be sampled, retry only the presentation binding.
# Never evaluate twice or show the previous frame's reconstructed image.
func _bind_frame(rd: RenderingDevice, fb: RID, color: RID, clean: RID) -> bool:
    if _bind_color(rd, fb, color, clean): return true
    if not _route_mode: return false
    _retire_provider(true, "binding failed")
    return _bind_color(rd, fb, clean)

# One RenderingDevice report covers one device frame. Never splice incomplete
# reports together or wait for a late frame. Only successful draws enter the queue.
const TIME_LIMIT := 32
const TIME_STAGES := ["/start", "/cast", "/motion", "/resolve", "/overlay"]
var _timing_key := ""
var _pending_times: Dictionary[String, int] = {}

func _time_key(epoch: int, seq: int) -> String:
    return "QRPath_%d_%d_%d" % [get_instance_id(), epoch, seq]

func _queue_time(key: String, seq: int) -> void:
    if _pending_times.size() >= TIME_LIMIT:
        _pending_times.erase(_pending_times.keys()[0])
    _pending_times[key] = seq

func _time_line(key: String, seq: int, samples: Array) -> String:
    if key != _time_key(_generation, seq) or samples.size() != TIME_STAGES.size(): return ""
    var cpu := PackedStringArray()
    var gpu := PackedStringArray()
    var prev_us := 0
    var prev_ns := 0
    for i in samples.size():
        var sample: Dictionary = samples[i]
        if sample.name != key + TIME_STAGES[i]: return ""
        var us: int = sample.cpu_us
        var ns: int = sample.gpu_ns
        if us <= 0 or ns <= 0 or us < prev_us or ns < prev_ns: return ""
        if i > 0:
            cpu.append(str(us - prev_us))
            gpu.append(str(ns - prev_ns))
        prev_us = us
        prev_ns = ns
    return "QR_PATH_TIME generation=%d frame=%d cpu_us=%s gpu_ns=%s" % [
            _generation, seq, ",".join(cpu), ",".join(gpu)]

func _time_lines(report: Array[Dictionary]) -> PackedStringArray:
    var groups: Dictionary[String, Array] = {}
    for sample in report:
        var name: String = sample.name
        var key := name.get_slice("/", 0)
        if not _pending_times.has(key): continue
        if not groups.has(key): groups[key] = []
        groups[key].append(sample)
    var lines := PackedStringArray()
    for key in groups:
        var line := _time_line(key, _pending_times[key], groups[key])
        if line.is_empty(): continue
        lines.append(line)
        _pending_times.erase(key)
    return lines

func _read_times(rd: RenderingDevice) -> Array[Dictionary]:
    var report: Array[Dictionary] = []
    if _pending_times.is_empty(): return report
    for i in rd.get_captured_timestamps_count():
        var name := rd.get_captured_timestamp_name(i)
        if not name.begins_with("QRPath_"): continue
        report.append({"name": name, "cpu_us": rd.get_captured_timestamp_cpu_time(i) if _timing else 0,
                "gpu_ns": rd.get_captured_timestamp_gpu_time(i)})
    return report

func _poll_times(rd: RenderingDevice) -> void:
    for line in _time_lines(_read_times(rd)): print(line)

# Render thread only. Adaptive SR uses two GPU stamps, from the trace
# through reconstruction and overlay. Diagnostic stage logging stays off.
const MAX_SAMPLE_AGE := 8
const RESIZE_GUARD := 15
const RECOVERY_HOLD := 60
const MAX_RECOVERY_HOLD := 240
const FIRST_RETRY := 90
const MAX_RETRY := 720
var _adaptive_seq := 0
var _last_sample := 0
var _gpu_ns := 0
var _pressure := 0
var _cooldown := 0
var _raise_delay := 0
var _lower_delay := 0
var _raise_watch := 0
# Each accepted step up remains provisional until a grid settles.
var _unsettled_raises := 0
var _sample_count := 0
var _sample_grid := Vector2i.ZERO
# Per approved input size, store the hold and its last blocked sample.
var _reversals: Dictionary[Vector2i, Vector2i] = {}
var _recovery_hold := RECOVERY_HOLD
var _raise_retry := FIRST_RETRY
var _lower_retry := FIRST_RETRY
var _resizes := 0
var _refusals := 0

func _active_target() -> int:
    if (desktop and not raw_path and _provider and _launch_mode == Images.SR
            and _route_mode == Images.SR and _route_output == agreed_output
            and _route_input == agreed_input and _scene.extent() == agreed_input):
        return _budget_fps()
    return 0

func _budget_fps() -> int:
    # Camera continuity rejects gaps over 250 ms on both SR routes.
    if _frame_cap > 0 and _frame_cap < 4: return 0
    return mini(_target_fps, _frame_cap) if _frame_cap > 0 else _target_fps

func frame_limit(cap: int) -> void:
    var previous := _budget_fps()
    _frame_cap = cap
    # A delayed sample belongs to the budget under which it was recorded.
    if previous != _budget_fps(): _reset_adaptive()

# Snapshot after draw. A negotiated target is never a measured frame rate.
func adaptive_status() -> Dictionary:
    var target := _active_target() if _status == "TRACED" else 0
    return {"input": _scene.extent(), "target_fps": target, "gpu_ns": _gpu_ns if target else 0,
            "resizes": _resizes, "refusals": _refusals}

func _reset_adaptive() -> void:
    if not _target_fps: return
    _pending_times.clear()
    _timing_key = ""
    _adaptive_seq = 0
    _last_sample = 0
    _gpu_ns = 0
    _pressure = 0

# Poll one delayed device report without waiting. Use only its newest
# submitted pair. A partial pair cannot be completed by a later report.
func _sr_step(report: Array[Dictionary], current: int) -> Vector2i:
    if current - _last_sample > MAX_SAMPLE_AGE + 1:
        _gpu_ns = 0
        _pressure = 0
    var seq := _last_sample
    var key := ""
    var stamps: Array[Dictionary] = []
    for sample in report:
        var id: String = sample.name.get_slice("/", 0)
        var frame: int = _pending_times.get(id, 0)
        if frame <= _last_sample or frame >= current or current - frame > MAX_SAMPLE_AGE: continue
        if frame > seq:
            seq = frame
            key = id
            stamps.clear()
        if id == key: stamps.append(sample)
    if key.is_empty(): return Vector2i.ZERO
    _pending_times.erase(key)
    if (key != _time_key(_generation, seq) or stamps.size() != 2
            or stamps[0].name != key + "/start" or stamps[1].name != key + "/overlay"
            or stamps[0].gpu_ns <= 0 or stamps[1].gpu_ns <= stamps[0].gpu_ns):
        return Vector2i.ZERO
    var elapsed: int = stamps[1].gpu_ns - stamps[0].gpu_ns
    if elapsed > 250000000: return Vector2i.ZERO
    if seq != _last_sample + 1: _pressure = 0
    _last_sample = seq
    _sample_count += 1
    _sample_grid = agreed_input
    _gpu_ns = elapsed
    # Settling at a raised grid also clears debt on the way up to it.
    # Higher grids still need their own successful trial.
    # Only valid GPU samples count, including those in the shared guard.
    if _raise_watch > 0:
        _raise_watch -= 1
        if not _raise_watch:
            _unsettled_raises = 0
            for grid: Vector2i in _reversals.keys():
                if grid.x <= agreed_input.x: _reversals.erase(grid)
            _recovery_hold = RECOVERY_HOLD
    # Count valid draws once, including the shared lease guard. A refused
    # allocation only delays retries toward that same adjacent grid.
    var hold_raise := _raise_delay > 0
    var hold_lower := _lower_delay > 0
    if hold_raise: _raise_delay -= 1
    if hold_lower: _lower_delay -= 1
    if _cooldown > 0:
        _cooldown -= 1
        return Vector2i.ZERO
    # Move one approved step after sustained overload. Raising quality
    # needs longer headroom, including the next grid's extra pixels.
    var load_ratio := elapsed * _budget_fps() / 1.0e9
    var index := _launch_levels.find(agreed_input)
    if index < 0: return Vector2i.ZERO
    if not hold_lower and load_ratio > 1.04 and index > 0:
        _pressure = mini(0, _pressure) - 1
        if _pressure <= -6: return _launch_levels[index - 1]
    elif (not hold_raise and index + 1 < _launch_levels.size() and load_ratio < 0.8
            and _sample_count > _reversals.get(_launch_levels[index + 1], Vector2i.ZERO).y
            and load_ratio * _launch_levels[index + 1].x * _launch_levels[index + 1].y
                    < 0.94 * agreed_input.x * agreed_input.y):
        _pressure = maxi(0, _pressure) + 1
        if _pressure >= 18: return _launch_levels[index + 1]
    else:
        _pressure = 0
    return Vector2i.ZERO

# Raster uses successful draws as the sample clock, just like tracing.
# Read and resize before preparing a new camera. Keep old input bindings
# and history intact if the runtime rejects a proposed grid.
func raster_start(rd: RenderingDevice, inputs: Variant, steady: bool) -> void:
    if not _budget_fps() or not steady or not rd or rd != RenderingServer.get_rendering_device():
        _reset_adaptive()
        return
    _generation = inputs.epoch
    _device = rd
    var size := _sr_step(_read_times(rd), _frames + 1)
    if size != Vector2i.ZERO:
        var lowering := size.x < agreed_input.x
        var accepted: bool = inputs.resize_sr(rd, _generation, size, agreed_output)
        _resize_result(accepted, lowering)
        if accepted:
            agreed_input = size
            _reset_adaptive()
            return
    _timing_key = _time_key(_generation, _frames + 1)
    rd.capture_timestamp(_timing_key + "/start")

func raster_end(epoch: int, reset: bool) -> void:
    _frames += 1
    if reset: _reset_adaptive()
    elif not _timing_key.is_empty(): end_timing({"epoch": epoch})

func _steady_sr(output: Vector2i, packet: Dictionary) -> bool:
    var previous := _scene.frame_id()
    return (_active_target() > 0 and _status == "TRACED" and output == agreed_output
            and not packet.get("adaptive_paused", false) and not packet.has("error")
            and not packet.has("issue") and packet.get("epoch") == _generation
            and _scene.generation() == _generation and previous > 0
            and (packet.get("seq") == previous + 1 or packet.get("previous_presented") == previous)
            and packet.get("revision") == _revision and packet.actors.size() <= _scene.capacity() * 120
            and _camera.continues_sr(_generation, packet.seq, packet.time_ms, packet.camera,
                    packet.planes, packet.continuity, agreed_input, output, packet.get("previous_presented", 0)))

# Before the coverage prepass, outside all lists. Delay retries after a
# busy lease or a refused allocation without touching the old history.
func adapt_sr(rd: RenderingDevice, output: Vector2i, packet: Dictionary) -> void:
    if not _target_fps: return
    frame_limit(packet.get("frame_cap", 0))
    if (not rd or rd != _device or rd != _route_device or not _steady_sr(output, packet)
            or not _can_continue()):
        _reset_adaptive()
        return
    _adaptive_seq = packet.seq
    # Simulation may produce several packets between presentations.
    # Measure age and sustained pressure in draws after checking continuity.
    var size := _sr_step(_read_times(rd), _frames + 1)
    if size == Vector2i.ZERO: return
    var lowering := size.x < agreed_input.x
    _resize_result(resize_sr(rd, _generation, size, output), lowering)

# A confirmed predecessor permits timing a paced draw even if the
# provider requires a temporal reset. This does not authorize history reuse.
func _time_adaptive(seq: int) -> bool:
    return (_adaptive_seq == seq and seq > 0 and _active_target() > 0
            and (not _camera.reset or _camera.history_reason == &"frame_gap"))

# A new grid or a retired provider invalidates both prior retry candidates.
func _clear_resize_delays() -> void:
    _cooldown = 0
    _raise_delay = 0
    _lower_delay = 0
    _raise_retry = FIRST_RETRY
    _lower_retry = FIRST_RETRY

func _resize_result(accepted: bool, lowering: bool) -> void:
    if accepted:
        _resizes += 1
        _clear_resize_delays()
        # Remember a costly grid through a second drop. Both paths sample
        # before resizing, but they commit agreed_input at different times.
        _recovery_hold = RECOVERY_HOLD
        if lowering:
            if _raise_watch:
                _unsettled_raises -= 1
                var prior: Vector2i = _reversals.get(_sample_grid, Vector2i.ZERO)
                _recovery_hold = mini(MAX_RECOVERY_HOLD, maxi(RECOVERY_HOLD, prior.x) * 2)
                _reversals[_sample_grid] = Vector2i(_recovery_hold, _sample_count + _recovery_hold)
            _raise_delay = _recovery_hold
        else:
            _unsettled_raises += 1
        # A quick return from a higher grid still leaves the intermediate
        # raise unproven. Watch it again without delaying further drops.
        _raise_watch = RECOVERY_HOLD if _unsettled_raises else 0
    else:
        _reset_adaptive()
        _refusals += 1
        if lowering:
            _lower_delay = _lower_retry
            _lower_retry = mini(MAX_RETRY, _lower_retry * 2)
        else:
            _raise_delay = _raise_retry
            _raise_retry = mini(MAX_RETRY, _raise_retry * 2)
    _cooldown = RESIZE_GUARD

# Render thread, immediately after draw_list_end() for a traced frame.
func end_timing(packet: Dictionary) -> void:
    var index: int = packet.seq if _timing else _frames
    if _timing_key.is_empty() or _timing_key != _time_key(packet.epoch, index): return
    _device.capture_timestamp(_timing_key + "/overlay")
    _queue_time(_timing_key, index)
    _timing_key = ""

# A fixed RR lease belongs to the launch, not to the map. Only a live
# deferred route can keep its output and monotonically increasing tickets.
func _fixed_rr(rd: RenderingDevice, framebuffer: Vector2i) -> bool:
    return (desktop and not raw_path and _route_mode == Images.RR and _launch_mode == Images.RR
            and not _target_fps and _route_input == agreed_input and agreed_input == _launch_input
            and framebuffer == agreed_output and _route_output == framebuffer
            and rd == _device and rd == _route_device and _targets._device_current(rd)
            and _targets._live(_targets._output) and _targets._live(_targets._exposure)
            and _completion.is_valid() and _ticket > 0 and _provider.deferred_contract() == 1)

func _release(keep_meter := false, keep_rr := false) -> void:
    _status = "WAITING"
    if keep_meter:
        _present.release_inputs()
    else:
        _present.close()
        _bound_fb = RID()
        _capacity = 0
    _bound_color = RID()
    # Drain borrowed inputs before the scene, motion and resolve free them.
    # Preserve a failed preflight across atlas changes on this map.
    if keep_rr:
        # A registration is not a recording. Never carry a refused write
        # into the new history or immediately reopen a draining lease.
        if not _can_continue():
            _retire_provider(true, "recording failed")
        elif _scene.generation() and not _provider.release_inputs():
            _retire_provider(true, "input release failed")
        else:
            _targets.clear()
    elif not keep_meter or (_route_mode and not _provider.release_inputs()):
        _end_route()
    _resolve.close()
    _motion.close()
    _scene.close()
    _camera.discard()
    if _image.is_valid(): _device.free_rid(_image)
    _image = RID()
    _atlas_source = null
    _revision = 0

func _report() -> void:
    if _generation:
        print("QR_PATH_COVERAGE generation=", _generation, " eligible=", _eligible,
                " submitted=", _submitted, " reused=", _reused)

func close() -> void:
    if _timing and is_instance_valid(_device) and _device == RenderingServer.get_rendering_device():
        _poll_times(_device)
    _pending_times.clear()
    _timing_key = ""
    _report()
    _release()
    if _exercise:
        for reason in _reasons:
            print("QR_PATH_REASON ", reason, " count=", _reasons[reason])
    print("QR_PATH_SUMMARY frames=", _frames, " resets=", _resets, " fallbacks=", _fallbacks)

func _fallback(reason: String, disable_epoch := 0) -> bool:
    _reset_adaptive()
    _timing_key = ""
    _camera.discard()
    _fallbacks += 1
    if _exercise: _reasons[reason] = _reasons.get(reason, 0) + 1
    if _fallbacks == 1: print("QR_PATH_FALLBACK ", reason)
    if disable_epoch > 0:
        _disabled = disable_epoch
        _release()
    _status = "FALLBACK"
    return false

func _upload_atlas(rd: RenderingDevice, pack: Atlas) -> RID:
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.width = pack.atlas.get_width()
    fmt.height = pack.atlas.get_height()
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    return rd.texture_create(fmt, RDTextureView.new(), [pack.atlas.get_data()])

func _start(rd: RenderingDevice, extent: Vector2i, packet: Dictionary, moving: int,
        framebuffer := Vector2i.ZERO) -> bool:
    var current_map: bool = rd == _device and _scene.generation() == packet.epoch
    var same_map: bool = current_map and _scene.extent() == extent
    var pack: Atlas = packet.pack
    if current_map and (packet.revision < _revision or packet.seq <= _scene.frame_id()):
        return _fallback("stale")
    var reserve := mini(Scene.MAX_TRIANGLES, moving + 2048) if moving > 0 else 0
    var needed := maxi(reserve, nearest_po2(maxi(1024, moving)))
    if same_map and packet.revision > _revision and _scene.frame_id() > 0:
        # A new material can use the exact same immutable tiles. Size or
        # texture IDs alone cannot prove this after a repack.
        var reuse := is_same(pack.atlas, _atlas_source)
        var staged := _image if reuse else _upload_atlas(rd, pack)
        if staged.is_valid():
            if _scene.extend_materials(packet.epoch, pack.world, pack.materials, staged, pack.uv):
                if not reuse:
                    rd.free_rid(_image)
                    _image = staged
                    _atlas_source = pack.atlas
                _revision = packet.revision
                _camera.discard()
                if moving <= _capacity: return true
            elif not reuse:
                rd.free_rid(staged)
    if (same_map and packet.revision == _revision and moving > _capacity
            and _scene.grow_actors(packet.epoch, needed, _motion.grow_actors)):
        _capacity = needed
        return true
    # Map or input changes and rejected extensions use the full
    # rebuild. Never cast the new packet against the old material table.
    # begin() already closed the previous scene, even if the first packet
    # of this epoch was rejected. Recheck the device and sizes on retry.
    if _scene.generation() or extent != _route_input or not _fixed_rr(rd, framebuffer):
        _release(same_map)
    if not Scene.supported(rd): return _fallback("unsupported", packet.epoch)
    _device = rd
    _image = _upload_atlas(rd, pack)
    if not _image.is_valid(): return _fallback("atlas", packet.epoch)
    _atlas_source = pack.atlas
    _capacity = maxi(_capacity, needed)
    if not _scene.start(packet.epoch, extent, pack.world, _capacity, pack.materials, _image, pack.uv,
            path_vertices, path_samples, reflection_depth, shadow_samples, gi_depth, dynamic_samples,
            emissive_samples, direct_samples):
        return _fallback("scene_" + _scene.last_error, packet.epoch)
    if not _motion.start(_scene): return _fallback("motion_start", packet.epoch)
    if not raw_path and not _resolve.start(_scene, _motion): return _fallback("resolve_start", packet.epoch)
    _revision = packet.revision
    return true

# Test-only resource validation. Never display an unevaluated output.
func _check_images(epoch: int, seq: int, size: Vector2i) -> bool:
    if not _camera.reset: return false
    if size in Images.TARGETS:
        var targets := Targets.new()
        if not targets.start(_device, size): return false
        for mode in [Images.SR, Images.RR]:
            var color := _resolve.color if mode == Images.SR else RID()
            var count := 6 if mode == Images.SR else 10
            if (not targets.prepare(_scene, _motion, epoch, seq, mode, color)
                    or targets.textures.size() != count or targets.manifest.size() != 40 + count * 24):
                targets.close()
                return false
            print("QR_PATH_INPUTS generation=", epoch, " frame=", seq,
                    " mode=", mode, " input=1280x720 output=", size.x, "x", size.y, " images=", count)
            targets.clear()
        targets.close()
        return true
    return false

# Test-only readback. Inspect the resolved scene before any overlay draw.
func _sample(extent: Vector2i, packet: Dictionary) -> bool:
    var color := _device.texture_get_data(_resolve.color, 0)
    var depth := _device.texture_get_data(_scene.depth, 0)
    var pixels := extent.x * extent.y
    if color.size() != pixels * 8 or depth.size() != pixels * 4: return false
    var lit := 0
    var hits := 0
    for i in range(0, pixels, 31):
        var z := depth.decode_float(i * 4)
        if not is_finite(z) or z < 0: return false
        if z == 0: continue
        hits += 1
        var energy := 0.0
        for c in 3:
            var v := color.decode_half(i * 8 + c * 2)
            if not is_finite(v) or v < 0.0: return false
            energy += v
        if energy > 0.0001: lit += 1
    print("QR_PATH_SAMPLE generation=", packet.epoch, " frame=", packet.seq,
            " hits=", hits, " lit=", lit)
    return lit >= 100

# A missing unbiased sky pipeline forces raster before begin() can run.
# Publish a fresh status and cut history without retiring the map.
func skip_sky() -> bool:
    return _fallback("sky_pipeline")

# No readbacks during interactive play. Rejected frames use native raster.
func begin(rd: RenderingDevice, fb: RID, extent: Vector2i, packet: Dictionary,
        raster_sky := false) -> bool:
    _status = "WAITING"
    _timing_key = ""
    # Collect any results for the previous map before retiring its names.
    if _timing and rd != null and rd == _device: _poll_times(rd)
    if packet.is_empty():
        _camera.discard()
        return false
    var epoch: int = packet.epoch
    if epoch < _generation: return _fallback("stale")
    # Match the coverage prepass even if releasing the old inputs now
    # fails. Switch to the native trace limit on the next frame.
    var framebuffer := extent
    extent = _trace_extent(extent, epoch, rd)
    if epoch != _generation or rd != _device: _failed_output = Vector2i.ZERO
    if epoch != _generation:
        if _generation: _release(false, _fixed_rr(rd, framebuffer))
        _pending_times.clear()
        _report()
        _generation = epoch
        _eligible = 0
        _submitted = 0
        _reused = 0
    _eligible += 1
    if epoch <= _disabled: return _fallback("retired")
    if packet.has("issue"): return _fallback("packet_" + packet.issue)
    if packet.has("error"): return _fallback(packet.error)
    var seq: int = packet.seq
    var moving: int = packet.actors.size() / 120
    if rd != _device or _revision != packet.revision or moving > _capacity or _scene.extent() != extent:
        if not _start(rd, extent, packet, moving, framebuffer): return false
    var output := _camera_output(rd, extent, framebuffer)
    # An intentional skip before this native draw keeps the true frame ID.
    # Reuse still requires matching map, view, time, poses and the last resolve.
    var previous: int = packet.get("previous_presented", 0) if _route_mode == 0 and not raw_path else 0
    if not _camera.prepare(epoch, seq, packet.time_ms, packet.camera, packet.planes,
            _scene.world_count, moving, extent, output, packet.continuity,
            packet.actors, packet.get("brushes", PackedByteArray()), raw_path,
            _route_mode != 0 and extent == agreed_input and output == agreed_output, previous):
        return _fallback("camera")
    var lights := scene_lights(packet)
    var sky := skylight(lights)
    if packet.map_lights > 0: lights = map_lighting(lights, packet.dynamic_count)
    if (_timing and _submitted > 0) or _time_adaptive(seq):
        _timing_key = _time_key(epoch, seq if _timing else _frames + 1)
        rd.capture_timestamp(_timing_key + "/start")
    if not _scene.cast_frame(epoch, seq, packet.camera, packet.actors, lights,
            sky, _camera.jitter, packet.planes, packet.time_ms,
            lights.size() > packet.lights.size(), packet.dynamic_count, true, raster_sky,
            _route_mode != Images.RR and not _check_targets):
        return _fallback("trace_" + _scene.last_error, epoch)
    if _timing and not _timing_key.is_empty(): rd.capture_timestamp(_timing_key + "/cast")
    if not _motion.dispatch(epoch, seq, _camera.params, _camera.poses, previous):
        return _fallback("motion", epoch)
    if _timing and not _timing_key.is_empty(): rd.capture_timestamp(_timing_key + "/motion")
    if not raw_path and not _resolve.resolve(epoch, seq, _camera.jitter, _camera.reset, previous):
        return _fallback("resolve_" + _resolve.last_error, epoch)
    if _timing and not _timing_key.is_empty(): rd.capture_timestamp(_timing_key + "/resolve")
    var clean := _scene.radiance if raw_path else _resolve.color
    var color := clean if raw_path else _frame_color(packet, clean)
    if not _bind_frame(rd, fb, color, clean):
        return _fallback("present_" + _present.last_error, epoch)
    _present.framebuffer_extent = framebuffer
    _present.opaque_sky = raster_sky
    if not _present.meter(_camera.jitter): return _fallback("meter", epoch)
    if _check_targets and _submitted < Images.TARGETS.size() and not _check_images(epoch, seq, output):
        return _fallback("target_images", epoch)
    if _exercise and not raw_path and _submitted == 0 and not _sample(extent, packet):
        return _fallback("readback", epoch)
    return true

func draw(list: int, packet: Dictionary) -> bool:
    _present.draw(list, _camera.jitter, _scene.world_count if _scene.moving_count > 0 else 0)
    if not _present.last_error.is_empty(): return _fallback(_present.last_error)
    if not _camera.commit(packet.seq): return _fallback("commit")
    _status = "TRACED"
    _frames += 1
    if _camera.reset: _resets += 1
    elif packet.continuity > 0: _reused += 1
    _submitted += 1
    if _submitted == 1:
        if raw_path: print("QR_PATH_RAW fixed_grid")
        var spots := 0
        if packet.get("spots", false):
            var records: PackedByteArray = packet.lights
            for offset in range(28, records.size(), Scene.LIGHT_BYTES):
                if Scene._spot_tag(records.decode_u32(offset)): spots += 1
        print("QR_PATH_VIEW generation=", _generation, " triangles=", _scene.world_count,
                " moving=", packet.actors.size() / 120, " lights=", packet.lights.size() / 32,
                " map_lights=", packet.map_lights, " skipped=", packet.skipped, " sun=", int(packet.get("sun", false)),
                " spots=", spots)
    return true
