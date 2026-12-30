# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const View := preload("res://path_view.gd")
const Atlas := preload("res://world_atlas.gd")
const TargetCheck := preload("res://path_targets_check.gd")
const HD := Vector2i(1280, 720)
const QHD := Vector2i(2560, 1440)
const UHD := Vector2i(3840, 2160)
var requested: Array[int] = []

class MockPresent extends "res://path_present.gd":
    var events: Array[int] = []
    var rejected: RID
    var split := -1

    func start(_device: RenderingDevice, _fb: RID, color: RID, depth: RID, device_depth: RID,
            primary: RID, radiance: RID, sr_world_count := 0, resolved := RID(), valid := RID()) -> bool:
        last_error = ""
        events.append(color.get_id())
        if color.get_id() == 22:
            if sr_world_count != 1 or resolved.get_id() != 1 or valid.get_id() != 4: return false
        elif sr_world_count or resolved.is_valid() or valid.is_valid(): return false
        if color == rejected:
            last_error = "inputs"
            return false
        return (depth.get_id() == 12 and device_depth.get_id() == 2
                and primary.get_id() == 13 and radiance.get_id() == 11)

    func release_inputs() -> void:
        events.append(-1)

    func close() -> void:
        events.append(-2)

    func draw(_list: int, _jitter: Vector2, world_count := 0) -> void:
        split = world_count
        if _list == RenderingDevice.INVALID_ID: last_error = "draw_inputs"

# Reuse the synthetic manifest encoder, but give each new target a distinct RID.
class MockTargets extends TargetCheck.Synthetic:
    func _create(_fmt: RDTextureFormat, _data: Array[PackedByteArray]) -> RID:
        created += 1
        return rid_from_int64(20 + created)

class MockMotion extends "res://motion_pass.gd":
    func is_current(_scene: Scene, generation: int, frame: int) -> bool:
        return generation == 7 and frame == _last

class MockProvider extends View.ReconstructionProvider:
    var mode := 0
    var accepted := HD
    var configured := 0
    var retired := 0
    var evaluated := 0
    var target := Vector2i.ZERO
    var history := 0
    var fault := ""
    var targets: MockTargets
    var packet: Dictionary
    var expected_params: PackedByteArray
    var retiring_motion: MockMotion
    var retain := false
    var drains: Array[int] = []
    var pending: RID
    var orders := 0
    var cancelled := 0
    var freed_early := false
    var recordings := 0

    func recorded_deferred(_word: RID, ticket: int) -> bool:
        recordings += 1
        return recordings == ticket

    func release_inputs() -> bool:
        drains.append(retiring_motion._last)
        return retain

    func configure(_rd: RenderingDevice, input: Vector2i, output: Vector2i) -> int:
        configured += 1
        target = output
        return mode if input == accepted else 0

    func evaluate(manifest: PackedByteArray, textures: Array[RID], params: PackedByteArray,
            camera: PackedByteArray, planes: Vector2, history_epoch: int) -> View.Submission:
        evaluated += 1
        var rr := mode == View.Images.RR
        if (textures.size() != (10 if rr else 6) or textures[0].get_id() != (11 if rr else 1)
                or manifest.decode_u32(4) != mode or manifest.decode_u64(8) != packet.seq
                or manifest.decode_u64(16) != packet.epoch or manifest.decode_u32(32) != target.x
                or manifest.decode_u32(36) != target.y or camera != packet.camera
                or planes != packet.planes or params != expected_params):
            return null
        history = history_epoch
        pending = textures[5]
        var receipt := View.Submission.new(textures[5], manifest.decode_u64(8),
                manifest.decode_u64(16), history)
        match fault:
            "failed": return null
            "old": receipt.color = targets.freed[0]
            "lost": targets.lost = textures[5]
            "frame": receipt.seq -= 1
            "map": receipt.epoch -= 1
            "history": receipt.history -= 1
        return receipt

    func order_for_sampling(_rd: RenderingDevice, output: RID, seq: int,
            epoch: int, reset_id: int) -> bool:
        orders += 1
        if (output != pending or seq != packet.seq or epoch != packet.epoch
                or reset_id != history or fault == "queued"): return false
        if fault == "lost_on_order": targets.lost = output
        pending = RID()
        return true

    func retire() -> void:
        if pending.is_valid():
            if pending in targets.freed or targets._output != pending: freed_early = true
            pending = RID()
            cancelled += 1
        retired += 1

# Only the allocation is synthetic. Observe the actual full _start path at
# the headless device check, then let its ordinary fallback retire the route.
class RoundView extends View:
    var start_ticket := -1
    var started_at := Vector2i.ZERO
    var adaptations := 0

    func adapt_sr(rd: RenderingDevice, output: Vector2i, packet: Dictionary) -> void:
        adaptations += 1
        super(rd, output, packet)

    func _start(rd: RenderingDevice, extent: Vector2i, packet: Dictionary, moving: int,
            framebuffer := Vector2i.ZERO) -> bool:
        started_at = extent
        return super(rd, extent, packet, moving, framebuffer)

    func _open_completion() -> bool:
        _completion = rid_from_int64(31)
        return true

    func _fallback(reason: String, disable_epoch := 0) -> bool:
        if reason == "unsupported": start_ticket = _ticket
        return super(reason, disable_epoch)

class RoundMotion extends MockMotion:
    func is_current(scene: Scene, generation: int, frame: int) -> bool:
        return generation == scene.generation() and frame == _last

class RoundProvider extends MockProvider:
    func deferred_contract() -> int:
        return 0 if fault == "contract" else 1

    func recorded_deferred(word: RID, ticket: int) -> bool:
        return word.get_id() == 31 and super(word, ticket) and fault != "recording"

    func enqueue_deferred(manifest: PackedByteArray, textures: Array[RID],
            params: PackedByteArray, _camera: PackedByteArray, _planes: Vector2,
            reset_id: int, word: RID, ticket: int) -> View.Submission:
        var epoch := manifest.decode_u64(16)
        var seq := manifest.decode_u64(8)
        if (word.get_id() != 31 or ticket != evaluated + 1 or reset_id != history + 1
                or params.decode_u32(144) != 1 or epoch != ticket + 6 or seq != ticket + 40
                or textures.size() != 10 or textures[4].get_id() != 21 or textures[5].get_id() != 22):
            return null
        # The exposure scalar and output survive. All eight scene inputs change.
        for slot in [0, 1, 2, 3, 6, 7, 8, 9]:
            if textures[slot].get_id() != epoch * 100 + slot: return null
        evaluated += 1
        history = reset_id
        var receipt := View.Submission.new(textures[5], seq, epoch, reset_id)
        receipt.completion_word = word
        receipt.completion_ticket = ticket
        return receipt

func _round_frame(view: RoundView, ticket: int) -> bool:
    var epoch := view._generation
    var seq := ticket + 40
    var base := epoch * 100
    var scene := view._scene
    scene._generation = epoch
    scene._extent = HD
    scene.radiance = rid_from_int64(base)
    scene.diffuse = rid_from_int64(base + 6)
    scene.specular = rid_from_int64(base + 7)
    scene.normals = rid_from_int64(base + 8)
    scene.hit_distance = rid_from_int64(base + 9)
    view._motion._last = seq
    view._motion.device_depth = rid_from_int64(base + 1)
    view._motion.motion = rid_from_int64(base + 2)
    view._motion.validity = rid_from_int64(base + 3)
    var output := view._camera_output(null, HD, view.agreed_output)
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 2,1]).to_byte_array()
    var packet := {"epoch": epoch, "seq": seq, "camera": camera, "planes": Vector2(4, 256)}
    if (output != view.agreed_output or not view._camera.prepare(epoch, seq, seq * 10,
            camera, packet.planes, 1, 0, HD, output, 1, PackedByteArray(), PackedByteArray(), false, true)):
        return false
    view._bound_color = view._frame_color(packet, rid_from_int64(1))
    view._bound_fb = rid_from_int64(14)
    return (view._bound_color.get_id() == 22 and view._camera.commit(seq)
            and view._ticket == ticket and view._history_epoch == ticket)

func _check_rounds() -> String:
    for fault: String in ["", "4k", "recording", "release", "device", "output", "input",
            "contract", "target", "empty", "sr", "raw", "retry_size", "retry_device",
            "wrap", "no_word", "native", "coverage", "dynamic"]:
        var dst := UHD if fault == "4k" else QHD
        var quality := "performance" if dst == QHD else "ultra_performance"
        var feature := "sr" if fault in ["sr", "dynamic"] else "rr"
        var plan := {"renderer": "path", "raw_path": false, "requested": feature, "quality": quality,
                "output": dst, "supported": {"feature": feature, "quality": quality, "input": HD,
                "output": dst, "runtime": "test", "preset": "", "target_fps": 0, "levels": [HD]}}
        var provider := RoundProvider.new()
        provider.mode = View.Images.SR if feature == "sr" else View.Images.RR
        var larger := Vector2i(1536, 864)
        if fault == "dynamic":
            plan.supported.levels.append(larger)
            plan.supported.target_fps = 60
        provider.retain = fault not in ["release", "coverage"]
        provider.targets = MockTargets.new()
        provider.retiring_motion = RoundMotion.new()
        var view := RoundView.new()
        view.desktop = true
        view._targets = provider.targets
        view._motion = provider.retiring_motion
        var present := MockPresent.new()
        view._present = present
        if fault != "native" and not view.bind_launch(plan, func(_plan: Dictionary) -> RoundProvider: return provider):
            return "round_launch"
        view._generation = 7
        if fault == "native":
            view._scene._generation = 7
            view._scene.radiance = rid_from_int64(11)
        elif fault == "dynamic":
            # A new map returns to the launch grid after a prior SR resize.
            view.agreed_input = larger
            provider.accepted = larger
            if view._camera_output(null, larger, dst) != dst: return "round_dynamic_setup"
            var first := {"epoch": 8, "seq": 42, "actors": PackedByteArray(), "revision": 1, "pack": Atlas.new()}
            view.adapt_sr(null, dst, first)
            if (view._trace_extent(dst, 7) != larger or view._trace_extent(dst, 8) != HD
                    or view.begin(null, RID(), dst, first) or view.started_at != HD
                    or view.agreed_input != HD or provider.retired != 1 or view.adaptations != 1):
                return "round_dynamic"
            continue
        elif fault in ["sr", "empty"]:
            if view._camera_output(null, HD, dst) != dst: return "round_configure"
            if fault == "sr": view._ticket = 1
        elif not _round_frame(view, 1): return "round_first"
        provider.fault = fault
        match fault:
            "wrap": view._ticket = 0xffffffff
            "no_word": view._completion = RID()
            "device": provider.targets.connected = false
            "target": provider.targets.lost = provider.targets._output
            "input": view.agreed_input = Vector2i(1536, 864)
            "raw": view.raw_path = true
        if fault == "coverage":
            view.trace_limit = Vector2i(960, 540)
            var grid := view._trace_extent(dst, 8)
            var valid := {"epoch": 8, "seq": 42, "actors": PackedByteArray(), "revision": 1, "pack": Atlas.new()}
            if (grid != HD or view.begin(null, RID(), dst, valid) or view.started_at != grid
                    or view._trace_extent(dst, 8) != view.trace_limit or provider.retired != 1
                    or view._camera_output(null, view.trace_limit, dst) != view.trace_limit
                    or provider.configured != 1 or view._route_mode):
                return "round_coverage"
            continue
        # A missing first packet must still tear down the old scene and meter.
        var fb := UHD if fault == "output" else dst
        if (view.begin(null, RID(), fb, {"epoch": 8, "error": "packet"})
                or view._bound_color.is_valid() or view._bound_fb.is_valid() or present.events != [-2]
                or view._scene.radiance.is_valid() or view._motion._last or view._scene.generation()
                or not view._camera.params.is_empty() or not view._camera._clip.is_empty()
                or not view._targets.textures.is_empty() or not view._targets.manifest.is_empty()):
            return "round_clear_" + fault
        if fault == "native":
            if (view._camera_output(null, HD, dst) != HD or provider.configured or provider.retired
                    or view._route_mode or view._ticket or view._completion.is_valid()):
                return "round_native"
            continue
        if fault not in ["", "4k", "retry_size", "retry_device"]:
            if (provider.retired != 1 or view._route_mode or view._completion.is_valid()
                    or view._ticket or provider.drains != ([41] if fault == "release" else [])):
                return "round_retire_" + fault
            if fault in ["recording", "release", "wrap"] and (view._camera_output(null, HD, dst) != HD
                    or provider.configured != 1 or not view.reconstruction_note().ends_with("failed")):
                return "round_reopen_" + fault
            continue
        if (provider.retired or provider.drains != [41] or provider.recordings != 1
                or view._ticket != 1 or view._recorded_ticket != 1 or not provider.targets.freed.is_empty()):
            return "round_lease"
        var retry := fault.begins_with("retry")
        if not retry:
            if (not _round_frame(view, 2) or provider.configured != 1 or provider.recordings != 1
                    or provider.evaluated != 2 or view.reconstruction_note() != "RR unconfirmed"):
                return "round_second"
        if fault == "retry_device": provider.targets.connected = false
        if fault == "retry_size": fb = UHD
        var packet := {"epoch": 8 if retry else 9, "seq": 43, "actors": PackedByteArray(),
                "revision": 1, "pack": Atlas.new()}
        if (view.begin(null, RID(), fb, packet) or view.start_ticket != (0 if retry else 2)
                or provider.drains != ([41] if retry else [41, 42]) or provider.retired != 1
                or view._ticket or view._completion.is_valid() or view._route_mode):
            return "round_start_" + fault
    return ""

func _check_launch() -> String:
    for dst: Vector2i in [QHD, UHD]:
        var other := UHD if dst == QHD else QHD
        for feature: String in ["sr", "rr"]:
            var name := feature.to_upper()
            var quality := "performance" if dst == QHD else "ultra_performance"
            var expected := View.Images.SR if feature == "sr" else View.Images.RR
            var request := {"feature": feature, "quality": quality, "input": HD, "output": dst,
                    "runtime": "test", "preset": "K" if feature == "sr" else "F",
                    "target_fps": 0, "levels": [HD]}
            var plan := {"renderer": "path", "raw_path": false, "requested": feature,
                    "quality": quality, "output": dst, "supported": request}
            var provider := MockProvider.new()
            var calls: Array[Dictionary] = []
            var factory := func(snapshot: Dictionary) -> MockProvider:
                calls.append(snapshot)
                return provider
            var view := View.new()
            view.desktop = true
            view._targets = MockTargets.new()
            for bad: Dictionary in [{"renderer": "rt"}, {"raw_path": true}, {"requested": "off"},
                    {"supported": {}}, {"output": other}, {"quality": "custom"}]:
                if view.bind_launch(plan.merged(bad, true), factory): return "launch_guard"
            view.raw_path = true
            if view.bind_launch(plan, factory): return "launch_raw"
            view.raw_path = false
            if feature == "rr":
                var dynamic := request.merged({"levels": [HD, Vector2i(1536, 864)], "target_fps": 60}, true)
                if view.bind_launch(plan.merged({"supported": dynamic}, true), factory): return "launch_rr_resize"
            if (not calls.is_empty() or view.bind_launch(plan, Callable())
                    or view.reconstruction_note() != name + " unavailable"
                    or not view.bind_launch(plan, factory) or calls.size() != 1
                    or calls[0] != plan or provider.configured or not view.presented_route().is_empty()
                    or not view.reconstruction_note().is_empty()):
                return "launch_factory"
            request.levels.clear()
            request.preset = ""
            if (calls[0].supported.preset.is_empty() or calls[0].supported.levels != [HD]
                    or view._launch_levels != [HD] or view._camera_output(null, HD, other) != HD
                    or view.reconstruction_note() != name + " size mismatch" or provider.configured):
                return "launch_snapshot"
            provider.mode = View.Images.RR if feature == "sr" else View.Images.SR
            if (view._camera_output(null, HD, dst) != HD or provider.configured != 1
                    or provider.retired != 1 or view._route_mode or view._targets.created
                    or view.reconstruction_note() != name + " setup failed" or not view.presented_route().is_empty()):
                return "launch_wrong_mode"
            view.set_provider(provider)
            provider.mode = expected
            if (view._camera_output(null, HD, dst) != dst or view._route_mode != expected or view._active_target()
                    or not view.reconstruction_note().is_empty() or not view.presented_route().is_empty()):
                return "launch_configure"
            view._completion = rid_from_int64(123)
            view._ticket = 1
            if view.reconstruction_note() != name + " unconfirmed" or not view.presented_route().is_empty():
                return "launch_deferred"
            view._ticket = 2
            if (view._camera_output(null, HD, dst) != HD or view.reconstruction_note() != name + " recording failed"
                    or not view.presented_route().is_empty()): return "launch_recording"
            view.set_provider(null)
            if provider.retired != 2 or not view.reconstruction_note().is_empty(): return "launch_retire"
    return ""

func _sr_pair(view: View, frame: int, elapsed: int) -> Array[Dictionary]:
    var key := view._time_key(7, frame)
    view._queue_time(key, frame)
    return [{"name": key + "/start", "gpu_ns": 8000000000},
            {"name": key + "/overlay", "gpu_ns": 8000000000 + elapsed}]

func _check_adaptive() -> String:
    var large := Vector2i(1408, 792)
    var limited := View.new()
    limited._generation = 7
    limited._target_fps = 90
    limited._launch_levels.assign([HD, large])
    limited.agreed_input = large
    limited.frame_limit(2)
    if limited._budget_fps() or limited._target_fps != 90: return "adaptive_cap_pause"
    limited.frame_limit(60)
    for frame in range(1, 7):
        if limited._sr_step(_sr_pair(limited, frame, 13000000), frame + 1) != Vector2i.ZERO:
            return "adaptive_cap_reduction"
    var obsolete := _sr_pair(limited, 7, 25000000)
    limited.frame_limit(0)
    limited._sr_step(obsolete, 8)
    if limited._gpu_ns or limited._pressure or limited._budget_fps() != 90: return "adaptive_cap_history"
    for frame in range(8, 14):
        limited.frame_limit(120)
        var step := limited._sr_step(_sr_pair(limited, frame, 13000000), frame + 1)
        if step != (HD if frame == 13 else Vector2i.ZERO): return "adaptive_cap_release"
    var request := {"feature": "sr", "quality": "performance", "input": HD, "output": QHD,
            "runtime": "test", "preset": "K", "target_fps": 60, "levels": [HD, large]}
    var plan := {"renderer": "path", "raw_path": false, "requested": "sr",
            "quality": "performance", "output": QHD, "supported": request}
    var provider := MockProvider.new()
    provider.mode = View.Images.SR
    var factory := func(_plan: Dictionary) -> MockProvider: return provider
    var view := View.new()
    view.desktop = true
    view._targets = MockTargets.new()
    for bad: Dictionary in [{"levels": [large, HD]}, {"levels": [HD, QHD]}, {"target_fps": 0},
            {"levels": [HD]}, {"target_fps": 241}]:
        if view.bind_launch(plan.merged({"supported": request.merged(bad, true)}, true), factory):
            return "adaptive_bounds"
    if not view.bind_launch(plan, factory) or view._camera_output(null, HD, QHD) != QHD:
        return "adaptive_launch"
    view._completion = rid_from_int64(123)
    view._ticket = 1
    if not view._can_continue() or not view._can_continue() or view._camera_output(null, HD, QHD) != QHD:
        return "adaptive_duplicate_record"
    view._ticket = 2
    if not view._can_continue() or provider.recordings != 2: return "adaptive_next_record"
    request.levels.clear()
    view._generation = 7
    view._scene._generation = 7
    view._scene._extent = HD
    view._scene._last_frame = 1
    view._status = "TRACED"
    view._revision = 1
    var packet := {"epoch": 7, "seq": 2, "revision": 1, "time_ms": 116, "continuity": 9,
            "actors": PackedByteArray(), "planes": Vector2(1, 32),
            "camera": PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 2,1]).to_byte_array()}
    if (not view._camera.prepare(7, 1, 100, packet.camera, packet.planes, 1, 0, HD, QHD, 9,
                    PackedByteArray(), PackedByteArray(), false, true)
            or not view._camera.commit(1) or not view._steady_sr(QHD, packet)
            or view._steady_sr(UHD, packet) or view.adaptive_status().target_fps != 60):
        return "adaptive_continuity"
    for change: Dictionary in [{"adaptive_paused": true}, {"error": "loading"}, {"epoch": 8},
            {"seq": 1}, {"time_ms": 100}, {"revision": 2}, {"continuity": 10},
            {"actors": PackedByteArray([1])}]:
        if view._steady_sr(QHD, packet.merged(change, true)): return "adaptive_cut"
    var paced := packet.merged({"seq": 5, "previous_presented": 1}, true)
    if (not view._steady_sr(QHD, paced)
            or view._steady_sr(QHD, paced.merged({"previous_presented": 2}, true))
            or view._steady_sr(QHD, paced.merged({"seq": 11}, true))
            or view._steady_sr(QHD, paced.merged({"time_ms": 100}, true))):
        return "adaptive_paced"
    view._scene._awaiting_cast = true
    if view._steady_sr(QHD, packet): return "adaptive_unsettled"
    view._scene._awaiting_cast = false
    view.raw_path = true
    if view._steady_sr(QHD, packet) or view.adaptive_status().target_fps: return "adaptive_raw"
    view.raw_path = false
    for frame in range(1, 6):
        var bad := _sr_pair(view, frame, 10000000)
        match frame:
            1: bad.pop_back()
            2: bad.reverse()
            3: bad.append(bad[1])
            4: bad[1].gpu_ns = bad[0].gpu_ns
            5: bad[0].gpu_ns = 0
        view._sr_step(bad, frame + 3)
    view._sr_step(_sr_pair(view, 6, 10000000), 15)
    if view._last_sample or view._gpu_ns: return "adaptive_invalid_sample"
    var delayed := _sr_pair(view, 16, 20000000)
    var latest := _sr_pair(view, 17, 10000000)
    view._sr_step(latest, 20)
    view._sr_step(delayed, 21)
    view._sr_step(latest, 21)
    if view._pressure != 1 or view._gpu_ns != 10000000: return "adaptive_replay"
    for frame in range(18, 38):
        var elapsed := 17000000 if frame == 18 else 10000000
        var next := view._sr_step(_sr_pair(view, frame, elapsed), frame + 3)
        if frame < 36 and next != Vector2i.ZERO: return "adaptive_early"
        if frame == 36:
            if next != large: return "adaptive_raise"
            view._resize_result(false, false)
        if frame == 37 and (next != Vector2i.ZERO or view._cooldown != 14 or view._raise_delay != 89
                or view.adaptive_status().refusals != 1 or not view._steady_sr(QHD, packet)):
            return "adaptive_refusal"
    view._adaptive_seq = paced.seq
    if (not view._camera.prepare(7, paced.seq, paced.time_ms, paced.camera, paced.planes, 1, 0,
            HD, QHD, 9, PackedByteArray(), PackedByteArray(), false, true)
            or not view._camera.reset or not view._time_adaptive(paced.seq)
            or view._time_adaptive(6) or not view._camera.commit(paced.seq)):
        return "adaptive_paced_timing"
    # Simulate the input replacement and history cut of a committed resize.
    view._reset_adaptive()
    view.agreed_input = large
    view._route_input = large
    view._scene._extent = large
    view._resize_result(true, false)
    for frame in range(38, 59):
        var next := view._sr_step(_sr_pair(view, frame, 19000000), frame + 3)
        if next != (HD if frame == 58 else Vector2i.ZERO): return "adaptive_lower"
    if (view._trace_extent(QHD, 7) != large or view._trace_extent(QHD, 8) != HD
            or view.adaptive_status().input != large or view.adaptive_status().resizes != 1):
        return "adaptive_restart"
    view._ticket = 4
    if view._can_continue() or view._can_continue() or provider.recordings != 3:
        return "adaptive_record_refused"
    view._resize_result(true, true)
    if view._raise_delay != 120: return "adaptive_quick_drop"
    _sr_pair(view, 59, 19000000)
    view.set_provider(null)
    if (view.agreed_input != HD or view.adaptive_status().target_fps or view._gpu_ns or view._raise_delay
            or view._raise_watch or view._unsettled_raises or not view._reversals.is_empty() or view._recovery_hold != 60
            or not view._pending_times.is_empty()): return "adaptive_retire"
    return ""

func _check_sr_refusals() -> String:
    var middle := Vector2i(1408, 792)
    var high := Vector2i(1536, 864)
    for rejected_lower: bool in [true, false]:
        for reverse: bool in [true, false]:
            var view := View.new()
            view._generation = 7
            view._target_fps = 60
            view._launch_levels = [HD, middle, high]
            view.agreed_input = middle
            var lowering := rejected_lower != reverse
            var elapsed := 20000000 if lowering else 10000000
            var target := HD if lowering else high
            var frame := 0
            # A different candidate can proceed after the shared guard.
            # Retrying the same one retains the bounded exponential backoff.
            for delay: int in ([15] if reverse else [90, 180, 360, 720, 720]):
                view._resize_result(false, rejected_lower)
                var due := frame + delay + (6 if lowering else 18)
                while frame < due:
                    frame += 1
                    var next := view._sr_step(_sr_pair(view, frame, elapsed), frame + 3)
                    if next != (target if frame == due else Vector2i.ZERO):
                        return "adaptive_retry_%s_%s_%d" % [rejected_lower, reverse, frame]
            view._resize_result(true, lowering)
            if (view._lower_delay or view._raise_delay != (60 if lowering else 0)
                    or view._lower_retry != 90 or view._raise_retry != 90):
                return "adaptive_retry_reset"
    return ""

func _check_sr_recovery() -> String:
    var low := Vector2i(1920, 1080)
    var middle := Vector2i(2048, 1152)
    var high := Vector2i(2176, 1224)
    var top := Vector2i(2304, 1296)
    for overloaded: bool in [true, false]:
        var view := View.new()
        view._generation = 7
        view._target_fps = 30
        view._launch_levels = [low, middle, high, top]
        view.agreed_input = high
        for frame in range(1, 28 if overloaded else 119):
            var elapsed := 37000000 if frame <= 6 or overloaded else 24000000
            var pair := _sr_pair(view, frame, elapsed)
            if frame == 40: pair.pop_back()
            var next := view._sr_step(pair, frame + 3)
            # A brief recovery (48 or 57 draws) cannot reverse the drop.
            # One incomplete report delays the first raise by one draw.
            var expected := Vector2i.ZERO
            match frame:
                6: expected = middle
                27: expected = low if overloaded else Vector2i.ZERO
                85: expected = high
                118: expected = top
            if next != expected: return "adaptive_recovery_%d" % frame
            if next != Vector2i.ZERO:
                view._resize_result(true, next.x < view.agreed_input.x)
                view.agreed_input = next
                view._reset_adaptive()
    return ""

func _check_sr_reversals() -> String:
    var low := Vector2i(1408, 792)
    var middle := Vector2i(1536, 864)
    var high := Vector2i(1664, 936)
    # Short excursions extend only the return climb, up to 240 + 18.
    var error := _check_sr_steps([low, middle, high], high, [
            [6, middle], [78, high], [23, middle], [138, high],
            [38, middle], [258, high], [21, middle], [258, high],
            # A stable raise restores ordinary recovery. A further drop
            # can still proceed after 15 + 6 despite a new reversal.
            [66, middle], [78, high], [21, middle], [21, low], [78, middle],
            # Returning via a lower grid spends 21 + 78 samples of the
            # high grid's hold. Next time both raises reverse, spending
            # 21 + 138 of the high grid's doubled hold before retrying.
            [39, high], [21, middle], [21, low], [138, middle], [99, high]], false)
    if not error.is_empty(): return error

    var top := Vector2i(1792, 1008)
    # A stable top first permits normal recovery. Then two quick round
    # trips must increase the delay at 1664 even after stepping to 1792.
    # Settling at the top again forgives both grids for the next trial.
    return _check_sr_steps([middle, high, top], middle, [
            [18, high], [35, top, 17], [62, high], [30, middle],
            [78, high], [35, top, 17], [23, high], [23, middle],
            [138, high], [41, top, 23], [24, high], [23, middle],
            [258, high], [33, top], [66, high], [21, middle],
            [78, high], [33, top], [21, high], [21, middle], [138, high]], true)

# Each step specifies valid draws to the next accepted resize, the target
# grid and optionally the number of neutral draws before headroom starts.
func _check_sr_steps(levels: Array[Vector2i], start: Vector2i, steps: Array, traced: bool) -> String:
    var view := View.new()
    view._generation = 7
    view._target_fps = 60
    view._launch_levels = levels
    view.agreed_input = start
    var frame := 0
    for step: Array in steps:
        var draws: int = step[0]
        var target: Vector2i = step[1]
        var lowering := target.x < view.agreed_input.x
        if traced and view._unsettled_raises >= 2:
            var watch := view._raise_watch
            var samples := view._sample_count
            frame += 1
            var incomplete := _sr_pair(view, frame, 10000000)
            incomplete.pop_back()
            if (view._sr_step(incomplete, frame + 3) != Vector2i.ZERO
                    or view._raise_watch != watch or view._sample_count != samples):
                return "adaptive_partial_reversal"
        for draw in range(1, draws + 1):
            frame += 1
            var elapsed := 10000000
            if lowering: elapsed = 20000000 if draw > draws - 6 else 16000000
            elif step.size() > 2 and draw <= step[2]: elapsed = 16000000
            var next := view._sr_step(_sr_pair(view, frame, elapsed), frame + 3)
            if next != (target if draw == draws else Vector2i.ZERO):
                return "adaptive_reversal_%s_%d" % [traced, frame]
        # Tracing updates the agreement during the resize callback.
        if traced:
            view._reset_adaptive()
            view.agreed_input = target
        view._resize_result(true, lowering)
        if not traced:
            view.agreed_input = target
            view._reset_adaptive()
    return ""

func _check_failed_grid() -> String:
    for source: Vector2i in [Vector2i(1920, 1080), UHD]:
        for reject: bool in [true, false]:
            var view := View.new()
            var provider := MockProvider.new()
            view.desktop = true
            view._generation = 7
            view.agreed_input = source
            view.agreed_output = UHD
            view._targets = MockTargets.new()
            provider.accepted = source
            provider.mode = 0 if reject else View.Images.SR
            view.set_provider(provider)
            if view._trace_extent(UHD, 7) != source: return "provider_agreed_grid"
            var output := view._camera_output(null, source, UHD)
            if output != (source if reject else UHD) or bool(view._route_mode) == reject:
                return "provider_grid_setup"
            if not reject:
                # Missing current parameters must fail before provider evaluation.
                var clean := rid_from_int64(1)
                if view._frame_color({"epoch": 7, "seq": 1}, clean) != clean or provider.evaluated:
                    return "provider_grid_prepare"
            if view._trace_extent(UHD, 7) != HD: return "provider_grid_cap"
            view._release(false)
            if (view._trace_extent(UHD, 7) != HD or view._camera_output(null, HD, UHD) != HD
                    or provider.configured != 1 or provider.retired != 1):
                return "provider_grid_retry"
            if view._trace_extent(UHD, 8) != source or view._trace_extent(UHD, 7) != HD:
                return "provider_grid_prepass"
            if not reject:
                # Advance the map through begin without allocating a real device.
                if view.reconstruction_note() != "SR frame failed": return "provider_grid_note"
                if (view.begin(null, RID(), UHD, {"epoch": 8, "error": "packet"})
                        or view._camera_output(null, source, UHD) != UHD
                        or not view.reconstruction_note().is_empty()): return "provider_grid_new_map"
            view.set_provider(provider)
            if view._trace_extent(UHD, 7) != source: return "provider_grid_reinstall"
            view.set_provider(null)
    return ""

func _check_reconstruction() -> String:
    var view := View.new()
    var provider := MockProvider.new()
    var present := MockPresent.new()
    var fb := rid_from_int64(14)
    var clean := rid_from_int64(1)
    provider.targets = MockTargets.new()
    view._targets = provider.targets
    view._present = present
    view._scene._extent = HD
    view._scene.world_count = 1
    view._scene.depth = rid_from_int64(12)
    view._scene.primary = rid_from_int64(13)
    view._scene.radiance = rid_from_int64(11)
    view._scene.diffuse = rid_from_int64(7)
    view._scene.specular = rid_from_int64(8)
    view._scene.normals = rid_from_int64(9)
    view._scene.hit_distance = rid_from_int64(10)
    view._motion = MockMotion.new()
    view._motion.device_depth = rid_from_int64(2)
    view._motion.motion = rid_from_int64(3)
    view._motion.validity = rid_from_int64(4)
    view._check_targets = true
    if view._camera_output(null, HD, HD) != QHD: return "provider_probe"
    view.desktop = true
    if (view._camera_output(null, HD, UHD) != HD or view._frame_color({}, clean) != clean
            or provider.targets.created): return "provider_absent"
    view.set_provider(provider)
    view.raw_path = true
    for target: Vector2i in [QHD, UHD]:
        provider.mode = View.Images.SR if target == QHD else View.Images.RR
        if (view._camera_output(null, HD, target) != HD or provider.configured
                or provider.evaluated or view._route_mode): return "raw_provider"
    view.raw_path = false
    provider.mode = 0
    if (view._camera_output(null, HD, Vector2i(1920, 1080)) != HD
            or view._camera_output(null, QHD, UHD) != QHD or provider.configured):
        return "provider_extent"
    for i in 2:
        if view._camera_output(null, HD, QHD) != HD: return "provider_denied"
    if provider.configured != 1 or provider.retired != 1: return "provider_busy_retry"
    view.set_provider(provider)
    var packet := {"epoch": 7, "seq": 0, "planes": Vector2(4, 256),
            "camera": PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 2,1]).to_byte_array()}
    provider.packet = packet
    var history := 0
    for target: Vector2i in [QHD, UHD]:
        provider.mode = View.Images.SR if target == QHD else View.Images.RR
        var period := 32 if target == QHD else 72
        var phases := PackedVector2Array()
        for i in period + 1:
            packet.seq += 1
            view._motion._last = packet.seq
            var output := view._camera_output(null, HD, target)
            if (output != target or not view._camera.prepare(7, packet.seq, packet.seq * 10,
                    packet.camera, packet.planes, 1, 0, HD, output, 1)): return "provider_camera"
            var jitter := view._camera.jitter
            if view._camera.reset != (i == 0) or (phases.has(jitter) if i < period else jitter != phases[0]):
                return "provider_jitter_%d_%d" % [period, i]
            phases.append(jitter)
            provider.expected_params = view._camera.params
            var color := view._frame_color(packet, clean)
            if (color != provider.targets._output or not color.is_valid() or provider.target != target
                    or provider.orders != packet.seq or provider.pending.is_valid()
                    or provider.evaluated != packet.seq or not provider.targets.manifest.is_empty()
                    or not view._bind_frame(null, fb, color, clean) or not view._camera.commit(packet.seq)):
                return "provider_submit"
            if (provider.history <= history if i == 0 else provider.history != history):
                return "provider_history"
            history = provider.history
    if (provider.configured != 3 or provider.retired != 2 or present.events != [22, -1, 24]
            or not view._bind_color(null, fb, clean) or not view._bind_color(null, fb, clean)
            or not view._bind_color(null, rid_from_int64(15), clean)
            or present.events != [22, -1, 24, -1, 1, -2, 1]): return "provider_bindings"
    var bound := rid_from_int64(15)
    var event_count := present.events.size()
    if (view.draw(RenderingDevice.INVALID_ID, packet) or present.events.size() != event_count
            or not view._bind_color(null, bound, clean) or not present.last_error.is_empty()
            or present.events.slice(event_count) != [-1, 1]): return "provider_rebind"
    for fault in ["old", "failed", "lost", "frame", "map", "history", "queued", "lost_on_order"]:
        provider.fault = fault
        var attempts := provider.configured
        var calls := provider.evaluated
        var ordered := provider.orders
        var cancelled := provider.cancelled
        for fallback in [false, true]:
            packet.seq += 1
            view._motion._last = packet.seq
            var output := view._camera_output(null, HD, UHD)
            if (output != (HD if fallback else UHD)
                    or not view._camera.prepare(7, packet.seq, packet.seq * 10, packet.camera,
                        packet.planes, 1, 0, HD, output, 1)
                    or (fallback and not view._camera.reset)): return "provider_reset_" + fault
            provider.expected_params = view._camera.params
            if (view._frame_color(packet, clean) != clean or provider.retired != attempts
                    or provider.configured != attempts or provider.evaluated != calls + 1
                    or view.reconstruction_note() != "RR frame failed"
                    or not view._camera.commit(packet.seq)): return "provider_fallback_" + fault
        if (provider.pending.is_valid() or provider.freed_early or view._route_mode
                or provider.orders != ordered + int(fault in ["queued", "lost_on_order"])
                or provider.cancelled != cancelled + int(fault != "lost_on_order")
                or not view.presented_route().is_empty()): return "provider_order_" + fault
        view.set_provider(provider)
        if view._camera_output(null, HD, UHD) != UHD or not view.reconstruction_note().is_empty():
            return "provider_retry"
    present.rejected = provider.targets._output
    var before_bind := provider.evaluated
    if (not view._bind_frame(null, bound, present.rejected, clean)
            or view.reconstruction_note() != "RR binding failed"
            or view._bound_color != clean or view._route_mode or not present.last_error.is_empty()
            or provider.evaluated != before_bind or provider.retired != provider.configured
            or present.events.slice(-2) != [present.rejected.get_id(), 1]):
        return "provider_clean_bind"
    view._release(true)
    if view._camera_output(null, HD, UHD) != HD: return "provider_failed_retry"
    view.set_provider(provider)
    provider.retiring_motion = view._motion
    var attempts_before_growth := provider.configured
    for keep in [true, false]:
        provider.retain = keep
        if view._camera_output(null, HD, UHD) != UHD: return "provider_growth_setup"
        view._motion._last = 123
        view._release(true)
        if (provider.drains.back() != 123 or view._motion._last != 0
                or bool(view._route_mode) != keep or provider.configured != attempts_before_growth + 1):
            return "provider_growth_order"
    if (provider.drains.size() != 2 or view._camera_output(null, HD, UHD) != UHD
            or provider.configured != attempts_before_growth + 2): return "provider_growth_retry"
    view.set_provider(null)
    if provider.retired != provider.configured: return "provider_close"
    return ""

func _check_spin_clock() -> String:
    # First active record at byte 32. Leave a stationary gap before the
    # pair. The packed upload starts at 32, not at the start of the table.
    var scene := View.Scene.new()
    var source := PackedByteArray()
    source.resize(96)
    source.fill(0)
    source.encode_float(32, 0.5)
    source.append_array(PackedFloat32Array([-23.5,120,1,0.5,
            129.0/1024,385.0/1024,0,0.25]).to_byte_array())
    scene._uv_source = source.duplicate()
    scene._uv_slots = PackedInt32Array([32,96])
    scene._spin_slots[96] = true
    scene._uv_values = source.slice(32)
    # Signed time -250 ms, paired elapsed time -0.5 s. Truncate
    # -33.42 and 170.66, then wrap the negative sine indices.
    scene._resolve_uv(0xffffff06)
    var out := scene._uv_values
    if (out.decode_float(0) != 0.875 or out.slice(32,64) != source.slice(64,96)
            or scene._uv_source != source): return "paired_clock_gap"
    for layer in 2:
        var stretch := 1.0 + 0.5 * sin((960.0 - 128.0 * layer) * TAU / 1023.0)
        var turn := 991 if layer == 0 else 170
        for axis in 2:
            var slot := (turn + (256 if axis == 0 else 0)) & 1023
            var value := out.decode_float(64 + 8 * layer + 4 * axis)
            if not is_finite(value) or absf(value - sin(slot * TAU / 1023.0) / stretch) > 0.000001:
                return "paired_signed_phase"
    return ""

func _check_desktop() -> String:
    var view := View.new()
    var full := Vector2i(1920, 1080)
    var cap := Vector2i(1280, 720)
    view._check_targets = false
    if view.desktop or view._trace_extent(full) != full: return "diagnostic_extent"
    view._exercise = true
    view._check_targets = true
    if view._trace_extent(Vector2i(960, 540)) != cap: return "probe_extent"
    view._timing = true
    view.desktop = true
    if view._exercise or view._check_targets or view._timing: return "desktop_probe"
    for scale in range(60, 241):
        var size := Vector2i(16, 9) * scale
        if view._trace_extent(size) != (size if scale <= 80 else cap): return "desktop_extent"
    view.trace_limit = Vector2i(2560, 1440)
    if view._trace_extent(full) != full: return "small_framebuffer"
    if view._trace_extent(Vector2i(3840, 2160)) != view.trace_limit: return "trace_limit"
    view.trace_limit = cap
    if view.desktop_status() != "WAITING": return "desktop_initial"
    # Exercise commit and discard with a real camera and no GPU submission.
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 2,1]).to_byte_array()
    var extent := view._trace_extent(full)
    if not view._camera.prepare(1, 1, 100, camera, Vector2(4, 256), 1, 0, extent, extent):
        return "desktop_camera"
    var display := MockPresent.new()
    view._present = display
    view._scene.world_count = 1
    view._submitted = 1 # Suppress first-frame diagnostics for a synthetic draw.
    if not view.draw(1, {"seq": 1}) or view.desktop_status() != "TRACED": return "desktop_draw"
    if display.split != 0: return "desktop_static"
    view._scene.moving_count = 1
    if (not view._camera.prepare(1, 2, 116, camera, Vector2(4, 256), 1, 1, extent, extent)
            or not view.draw(1, {"seq": 2, "continuity": 1}) or display.split != 1):
        return "desktop_moving"
    if (view.skip_sky() or view.desktop_status() != "FALLBACK" or view._disabled
            or not view._camera._clip.is_empty()): return "desktop_sky_skip"
    if (not view._camera.prepare(1, 3, 132, camera, Vector2(4, 256), 1, 1, extent, extent)
            or not view._camera.reset or view._camera.history_reason != &"discard"
            or not view.draw(1, {"seq": 3, "continuity": 1}) or view.desktop_status() != "TRACED"):
        return "desktop_sky_recover"
    if view.draw(1, {"seq": 3}) or view.desktop_status() != "FALLBACK": return "desktop_commit"
    if view.begin(null, RID(), full, {}) or view.desktop_status() != "WAITING": return "desktop_empty"
    if (view.begin(null, RID(), full, {"epoch": 2, "error": "packet"})
            or view.desktop_status() != "FALLBACK"): return "desktop_packet"
    view.close()
    if view.desktop_status() != "WAITING": return "desktop_close"
    return ""

func _fetch(id: int) -> Variant:
    requested.append(id)
    if id < -4294967296: return null
    var data := PackedByteArray()
    data.resize(Atlas.PREFIX + 120)
    data.fill(0)
    var words := [3, Atlas.VERSION, -id, 1, 1, 1, 0, 1, 0, 1]
    for i in words.size(): data.encode_u32(i * 4, words[i])
    return data

func _markers(view: View, epoch: int, seq: int) -> Array[Dictionary]:
    var key := view._time_key(epoch, seq)
    var stages := ["/start", "/cast", "/motion", "/resolve", "/overlay"]
    var report: Array[Dictionary] = []
    for i in stages.size():
        report.append({"name": key + stages[i], "cpu_us": 9000000000 + [0, 1, 3, 6, 10][i],
                "gpu_ns": 8000000000000 + [0, 5, 11, 18, 26][i]})
    return report

func _check_times() -> String:
    var view := View.new()
    view._generation = 1
    var one := _markers(view, 1, 23)
    var two := _markers(view, 1, 24)
    if not view._time_lines(one).is_empty(): return "time_unsubmitted"
    for seq in [23, 24]: view._queue_time(view._time_key(1, seq), seq)
    if not view._time_lines(_markers(view, 2, 23)).is_empty(): return "time_other_map"
    if not view._time_lines(_markers(View.new(), 1, 23)).is_empty(): return "time_other_view"
    if not view._time_lines(one.slice(0, 3)).is_empty(): return "time_missing"
    if not view._time_lines(one.slice(3)).is_empty(): return "time_split"
    for fault in ["order", "duplicate", "extra", "cpu", "gpu", "unavailable"]:
        var bad := _markers(view, 1, 23)
        match fault:
            "order":
                bad[1].name = one[2].name
                bad[2].name = one[1].name
            "duplicate": bad[2].name = one[1].name
            "extra": bad.append(one[4])
            "cpu": bad[3].cpu_us = one[2].cpu_us - 1
            "gpu": bad[3].gpu_ns = one[2].gpu_ns - 1
            "unavailable": bad[0].gpu_ns = 0
        if not view._time_lines(bad).is_empty(): return "time_" + fault
    two.insert(2, {"name": "unrelated"})
    two.insert(3, one[2])
    two[1].cpu_us = two[0].cpu_us
    var newer := "QR_PATH_TIME generation=1 frame=24 cpu_us=0,3,3,4 gpu_ns=5,6,7,8"
    var older := "QR_PATH_TIME generation=1 frame=23 cpu_us=1,2,3,4 gpu_ns=5,6,7,8"
    if view._time_lines(two) != PackedStringArray([newer]): return "time_interleaved"
    if view._time_lines(one) != PackedStringArray([older]): return "time_delayed"
    if not view._time_lines(one).is_empty(): return "time_repeat"
    for seq in range(25, 26 + View.TIME_LIMIT): view._queue_time(view._time_key(1, seq), seq)
    if (view._pending_times.size() != View.TIME_LIMIT
            or not view._time_lines(_markers(view, 1, 25)).is_empty()): return "time_bound"
    view._generation = 2
    if not view._time_lines(_markers(view, 1, 26)).is_empty(): return "time_stale"
    return ""

func _check_mesh_words(sample: PackedByteArray, mask: PackedByteArray, table: PackedByteArray) -> String:
    # Vary one word at a time in the final triangle, after a valid prefix.
    var data := sample.duplicate()
    var start := data.size() - View.Scene.TRIANGLE_BYTES
    var mode := "static" if mask.is_empty() else "moving"
    var ids := PackedInt32Array()
    for corner in 3:
        var base := start + corner * View.Scene.VERTEX_BYTES
        # RGBA8 can look like a float NaN, infinity or a negative integer.
        data.encode_u32(base + 24, [0xffffffff, 0x7f800000, 0x80000000][corner])
        data.encode_u32(base + 20, 0)
        if View.Scene._valid_mesh(data, 4, mask, 0, ids, table):
            return "mesh_%s_mismatch_%d" % [mode, corner]
        data.encode_u32(base + 20, sample.decode_u32(base + 20))
        for field: int in [0, 4, 8, 12, 16, 28, 32, 36]:
            var pos := base + field
            var limit := 131072.0 if field < 12 else (1048576.0 if field < 20 else 1.01)
            data.encode_float(pos, limit)
            # Increment the positive float32 encoding by one ULP before applying the sign.
            var edge := data.decode_u32(pos)
            for sign_bit: int in [0, 0x80000000]:
                for bits: int in [0, edge, edge + 1, 0x7f800000, 0x7fc00000]:
                    data.encode_u32(pos, bits | sign_bit)
                    var valid := View.Scene._valid_mesh(data, 4, mask, 0, ids, table)
                    if valid != (bits == 0 or bits == edge):
                        return "mesh_%s_corner_%d_byte_%d_%08x" % [mode, corner, field, bits | sign_bit]
            data.encode_u32(pos, 0)
    for index: int in [3, 4, 0x80000000, 0xffffffff]:
        for corner in 3: data.encode_u32(start + corner * View.Scene.VERTEX_BYTES + 20, index)
        if View.Scene._valid_mesh(data, 4, mask, 0, ids, table) != (index == 3):
            return "mesh_%s_index_%08x" % [mode, index]
    return ""

func _check_daylight(rgb: Vector3, tint: Vector3, weight: float) -> String:
    # All samples have peak 2 and saturation above 0.5, so the sky receives 0.2.
    var point := PackedFloat32Array([0,1,0,0,rgb.x,rgb.y,rgb.z,0]).to_byte_array()
    var packet := point + point + point
    packet.encode_u32(92, 1)
    var original := packet.duplicate()
    var mapped := View.map_lighting(packet, 1)
    var sky := View.skylight(packet)
    if (packet != original or mapped.size() != packet.size() or not View.Scene._valid_lights(mapped, 1)
            or mapped.slice(0, 32) != point or mapped.slice(64, 80) != point.slice(0, 16)
            or mapped.decode_u32(92) != 1):
        return "packet"
    if (not View.Scene._vector(mapped, 48).is_equal_approx(tint * 2.0)
            or not View.skylight(point).is_equal_approx(Vector3.ONE * 0.1)):
        return "point"
    var sun := View.Scene._vector(mapped, 80)
    var luma := Vector3(0.2126, 0.7152, 0.0722)
    var direct := tint * 1.8
    var diffuse := tint * tint * (0.1 + 0.2 / PI)
    if (not is_equal_approx(sun.dot(luma), direct.dot(luma))
            or not is_equal_approx(sky.dot(luma), diffuse.dot(luma))):
        return "luminance"
    if not sun.is_equal_approx(direct.lerp(Vector3.ONE * direct.dot(luma), weight)): return "sun"
    if not sky.is_equal_approx(diffuse.lerp(Vector3.ONE * diffuse.dot(luma), weight)): return "sky"
    return ""

class ResizeScene extends "res://path_scene.gd":
    var released: Array[RID] = []
    var published := -1

    func _free_outputs(group: Array[RID]) -> void:
        released.append(group[0])
        group.clear()

    func stage(_size: Vector2i, accept: bool) -> bool:
        published = frame_id()
        return accept

    func group(first: int) -> Array[RID]:
        var handles: Array[RID] = []
        for i in 8: handles.append(rid_from_int64(first + i))
        return handles

func _check_resize() -> String:
    var scene := ResizeScene.new()
    scene._use_outputs(scene.group(20), HD)
    scene._last_frame = 41
    if scene._swap_outputs(QHD, scene.group(30), scene.stage.bind(false)): return "resize_refusal"
    if (scene.published != 0 or scene.frame_id() != 41 or scene.extent() != HD
            or scene.primary != rid_from_int64(26) or scene.released != [rid_from_int64(30)]):
        return "resize_restore"
    scene.published = -1
    if not scene._swap_outputs(QHD, scene.group(40), scene.stage.bind(true)): return "resize_accept"
    if (scene.published != 0 or scene.frame_id() != 0 or scene._last_frame != 41
            or scene.primary != rid_from_int64(46) or scene.extent() != QHD
            or scene.released != [rid_from_int64(30), rid_from_int64(20)]):
        return "resize_unwritten"
    scene.close()
    return ""

func _run() -> String:
    var resize_error := _check_resize()
    if not resize_error.is_empty(): return resize_error
    var spin_error := _check_spin_clock()
    if not spin_error.is_empty(): return spin_error
    var desktop_error := _check_desktop()
    if not desktop_error.is_empty(): return desktop_error
    var launch_error := _check_launch()
    if not launch_error.is_empty(): return launch_error
    var rounds_error := _check_rounds()
    if not rounds_error.is_empty(): return rounds_error
    var adaptive_error := _check_adaptive()
    if not adaptive_error.is_empty(): return adaptive_error
    var refusal_error := _check_sr_refusals()
    if not refusal_error.is_empty(): return refusal_error
    var recovery_error := _check_sr_recovery()
    if not recovery_error.is_empty(): return recovery_error
    var reversal_error := _check_sr_reversals()
    if not reversal_error.is_empty(): return reversal_error
    var grid_error := _check_failed_grid()
    if not grid_error.is_empty(): return grid_error
    var provider_error := _check_reconstruction()
    if not provider_error.is_empty(): return provider_error
    var timing_error := _check_times()
    if not timing_error.is_empty(): return timing_error
    var sun := PackedFloat32Array([-1, 0, 0, 0, 1, 0, 0, 0]).to_byte_array()
    sun.encode_u32(28, 1)
    var local := PackedFloat32Array([3, 5, 6, 0, 10, 10, 10, 0]).to_byte_array()
    if (not View.Scene._valid_lights(local + sun) or not View.Scene._valid_lights(sun)
            or View.Scene._valid_lights(sun + local) or View.Scene._valid_lights(sun + sun)):
        return "ordered_sun"
    var camera := PackedFloat32Array([7, 8, 9]).to_byte_array()
    var eye := PackedFloat32Array([7, 8, 9, 0, 32768, 32768, 32768, 0]).to_byte_array()
    var spot := local.duplicate()
    spot.encode_float(12, 1.0)
    spot.encode_u32(28, 0x4fffbffe)
    if (not View.Scene._valid_lights(spot + local + spot + sun)
            or View.Probe.with_eye_light(camera, spot + sun) != spot + eye + sun):
        return "ordered_spots"
    # Transient lights precede all static lights, the eye point and sun.
    var flashes := PackedByteArray()
    for i in 32: flashes.append_array(local)
    if (not View.Scene._valid_lights(flashes, 32)
            or not View.Scene._valid_lights(flashes + spot + eye + sun, 32, true)
            or View.Scene._valid_lights(flashes + local, 33)
            or View.Scene._valid_lights(local, -1)
            or View.Scene._valid_lights(PackedByteArray(), 1)
            or View.Scene._valid_lights(local + sun, 2)
            or View.Scene._valid_lights(local + spot, 2)
            or View.Scene._valid_lights(local + eye + sun, 2, true)):
        return "dynamic_prefix"
    for tag in [0x40003fff, 0x4fffc000, 0x50000000, 0x80000000, 0xffffffff]:
        var invalid := spot.duplicate()
        invalid.encode_u32(28, tag)
        if View.Scene._valid_lights(invalid): return "spot_tag"
    for slope in [0.0, -1.0, 0.0009, 1024.1, INF, NAN]:
        var invalid := spot.duplicate()
        invalid.encode_float(12, slope)
        if View.Scene._valid_lights(invalid): return "spot_cone"
    var amber := PackedFloat32Array([0,1,0,0,4,2,1,0]).to_byte_array()
    var warm_sun := amber.duplicate()
    warm_sun.encode_u32(28, 1)
    var lit := View.map_lighting(amber + amber + warm_sun, 1)
    var ambient := View.skylight(warm_sun)
    if (lit.slice(0,32) != amber or lit.decode_float(48) != 4.0
            or absf(lit.decode_float(52) - 0.85616) > 0.001
            or lit.decode_float(56) >= 0.21 or lit.decode_u32(92) != 1
            or not View.Scene._valid_lights(lit,1)
            or not View.skylight(amber).is_equal_approx(Vector3.ONE * 0.1)
            or not is_equal_approx(lit.decode_float(80),3.8)
            or not is_equal_approx(ambient.x,0.1 + 0.2 / PI)
            or ambient.y >= 0.01 or ambient.z >= ambient.y):
        return "map_tint"
    var sky_source := warm_sun.duplicate()
    for channel in 3: sky_source.encode_float(16 + channel * 4, 0.2)
    if (View.map_lighting(sky_source,0) != sky_source
            or not View.skylight(sky_source).is_equal_approx(Vector3.ONE * 0.1)):
        return "neutral_sky"
    sky_source.encode_float(24,0.0)
    var direct := View.map_lighting(sky_source,0).decode_float(16)
    var diffuse := View.skylight(sky_source)
    if (not is_equal_approx(direct,0.025) or diffuse.z != 0.0
            or not is_equal_approx(direct + PI * (diffuse.x - 0.1),0.2)):
        return "sky_budget"
    # Reference linear tints from normalized sRGB. Both ramps are fractional in the second case.
    var full := _check_daylight(Vector3(1.25, 1.375, 2), Vector3(0.3485102, 0.4303934, 1), 1.0)
    if not full.is_empty(): return "daylight_full_" + full
    var partial := _check_daylight(Vector3(1, 1.75, 2), Vector3(0.2140411, 0.7388447, 1), 0.3773813)
    if not partial.is_empty(): return "daylight_partial_" + partial
    var blue := _check_daylight(Vector3(0, 0, 2), Vector3(0, 0, 1), 0.0)
    if not blue.is_empty(): return "daylight_blue_" + blue
    var swapped := _check_daylight(Vector3(1.75, 1, 2), Vector3(0.7388447, 0.2140411, 1), 0.3773813)
    if not swapped.is_empty(): return "daylight_swapped_" + swapped
    # Whitening could hide a peak beyond the sun limit. This same strength
    # remains valid for local lamps, which have a separate range.
    var oversized := PackedFloat32Array([0,1,0,0,40960,45056,65536,0]).to_byte_array()
    if not View.Scene._valid_lights(View.map_lighting(oversized,0)): return "bright_local"
    oversized.encode_u32(28,1)
    var mapped_sun := View.map_lighting(oversized,0)
    if mapped_sun != oversized or View.Scene._valid_lights(mapped_sun): return "oversized_sun"
    var negative := amber.duplicate()
    negative.encode_float(20, -1.0)
    if View.Scene._valid_lights(View.map_lighting(negative,0)): return "negative_tint"
    var original := local + sun
    var probe := View.Probe.with_eye_light(camera, original)
    if (probe != local + eye + sun or original != local + sun or not View.Scene._valid_lights(probe)
            or View.Probe.with_eye_light(camera, sun) != eye + sun
            or View.Probe.with_eye_light(camera, local) != local + eye
            or View.Probe.with_eye_light(camera, PackedByteArray()) != eye): return "probe_eye"
    var all_local := PackedByteArray()
    for i in View.Scene.MAX_LIGHTS: all_local.append_array(local)
    for packet in [all_local, all_local + sun]:
        if (View.Probe.with_eye_light(camera, packet) != packet
                or not View.Scene._valid_lights(packet)): return "probe_capacity"
    for pair in [[0, 0], [0, 0x7fc00000], [12, 0x3f800000], [16, 0], [28, 2]]:
        var bad := sun.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if View.Scene._valid_lights(bad): return "invalid_sun"
    var geometry := PackedByteArray()
    var materials := PackedByteArray()
    geometry.resize(5 * 120)
    materials.resize(4 * 48)
    geometry.fill(0)
    materials.fill(0)
    for i in 5:
        for j in 3: geometry.encode_u32(i * 120 + j * 40 + 20, [1, 0, 3, 1, 2][i])
    if View.Scene._emitters(geometry, materials).to_int32_array() != PackedInt32Array([0, 0]):
        return "dark_scene"
    for channel in 3:
        materials.encode_float((channel + 1) * 48 + 16 + channel * 4, 1.0)
    if View.Scene._emitters(geometry, materials).to_int32_array() != PackedInt32Array([4, 0, 0, 2, 3, 4]):
        return "emitter_indices"
    var panels := materials.duplicate()
    panels.encode_u32(48 + 36, View.Scene.LIGHT_ONLY)
    var scene_mesh := geometry.duplicate()
    # Both panels initially have zero area, so their probabilities must be equal.
    var expected_ids := PackedInt32Array([2, 2, 0, 8388608, 3, 16777216, 2, 4])
    if View.Scene._emitters(scene_mesh, panels).to_int32_array() != expected_ids:
        return "degenerate_panels"
    for face: int in [0, 3]:
        scene_mesh.encode_float(face * 120 + 40, 1.0)
        scene_mesh.encode_float(face * 120 + 84, 1.0 if face == 0 else -3.0)
    # Opposite winding, areas 1:3. First mass = 7/8 * 1/4 + 1/8 * 1/2.
    expected_ids[3] = 4718592
    if View.Scene._emitters(scene_mesh, panels).to_int32_array() != expected_ids:
        return "weighted_panels"
    scene_mesh.encode_float(40, 0.0)
    expected_ids[3] = 1048576
    if View.Scene._emitters(scene_mesh, panels).to_int32_array() != expected_ids:
        return "panel_minimum_mass"
    var mask := PackedByteArray([0, 1, 1, 1])
    var ids := PackedInt32Array()
    var mesh_error := _check_mesh_words(geometry, PackedByteArray(), materials)
    if not mesh_error.is_empty(): return mesh_error
    mesh_error = _check_mesh_words(geometry, PackedByteArray([0, 0, 0, 0]), PackedByteArray())
    if not mesh_error.is_empty(): return mesh_error
    if not View.Scene._valid_mesh(PackedByteArray(), 4, mask): return "mesh_empty"
    for size: int in [40, 80, 119, 121, 239]:
        if View.Scene._valid_mesh(geometry.slice(0, size), 4): return "mesh_size_%d" % size
    for delta: int in [-1, 1]:
        var table := materials.duplicate()
        table.resize(materials.size() + delta)
        if View.Scene._valid_mesh(geometry, 4, PackedByteArray(), 0, ids, table):
            return "mesh_table_size_%d" % table.size()
        if View.Scene._valid_mesh(geometry.slice(0, 120), 4 + delta, mask):
            return "mesh_mask_count_%d" % (4 + delta)
    ids.append(3)
    if (not View.Scene._valid_mesh(geometry, 4, mask, 7, ids)
            or ids != PackedInt32Array([3, 7, 9, 10, 11])): return "moving_emitter_ids"
    ids.clear()
    if (not View.Scene._valid_mesh(geometry.slice(120, 240), 4, mask, 7, ids)
            or not ids.is_empty()): return "moving_emitter_removed"
    mask[1] = View.Scene.SKY_APERTURE
    if View.Scene._valid_mesh(geometry, 4, mask, 7, ids): return "moving_sky_aperture"
    if not View.Scene._valid_mesh(geometry, 4): return "static_sky_aperture"
    mask[1] = View.Scene.STATIC_ONLY
    if View.Scene._valid_mesh(geometry, 4, mask, 7, ids): return "moving_cover"
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    fmt.width = 8
    fmt.height = 4
    var layered := PackedByteArray()
    layered.resize(48)
    layered.fill(0)
    layered.encode_u32(32, 4 << 16)
    layered.encode_u32(36, 2 << 16)
    layered.encode_u32(40, 0xc0040004)
    layered.encode_u32(44, 0x40020004)
    if not View.Scene._valid_materials(layered, fmt): return "cover_rect"
    for pair in [[32, 5 << 16], [36, 3 << 16], [32, 0x40040000], [36, 0xc000], [36, 0x40020000],
            [40, 0x80040004], [40, 0xc0000004], [44, 0x40000004], [44, 0xc0020004],
            [40, 0xc0040009], [44, 0x40020005], [12, 0x3f000000]]:
        var bad := layered.duplicate()
        bad.encode_u32(pair[0],pair[1])
        if View.Scene._valid_materials(bad, fmt): return "invalid_cover_rect"
    var spin := layered.duplicate()
    spin.encode_u32(36, 0x8000)
    var paired := PackedFloat32Array([-45,60,0.5,-0.375,2,1,-1,0.25]).to_byte_array()
    if not View.Scene._valid_materials(spin, fmt) or not View.Scene._valid_uv(spin, paired):
        return "paired_rotation"
    for pair in [[32, 0], [36, 0x40008000], [40, 4], [16, 0x3f800000]]:
        var bad := spin.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if View.Scene._valid_materials(bad, fmt): return "paired_material"
    for value in [0.49, NAN, INF]:
        var bad := paired.duplicate()
        bad.encode_float(8, value)
        if View.Scene._valid_uv(spin, bad): return "paired_stretch"
    var actor_rect := PackedByteArray()
    actor_rect.resize(48)
    actor_rect.fill(0)
    actor_rect.encode_u32(40, 8)
    actor_rect.encode_u32(44, 4)
    var scroll := actor_rect.duplicate()
    scroll.encode_u32(36, 0x40000000)
    scroll.encode_float(12, 0.5)
    if not View.Scene._valid_materials(scroll, fmt): return "scroll_cutout"
    var record := PackedByteArray()
    record.resize(View.Scene.UV_BYTES)
    record.fill(0)
    if (View.Scene._valid_uv(scroll, record) or not View.Scene._valid_uv(actor_rect, record)
            or not View.Scene._valid_uv(layered, record)): return "stationary_uv"
    record.encode_float(0, -0.5)
    if (not View.Scene._valid_uv(scroll, record) or View.Scene._valid_uv(actor_rect, record)
            or not View.Scene._valid_uv(layered, record)): return "active_uv"
    record.encode_float(4, NAN)
    if View.Scene._valid_uv(scroll, record): return "nonfinite_uv"
    scroll.encode_float(12, 0.0)
    for pair in [[32, 0x40000000], [32, 0x80000000], [36, 0x80000000], [44, 0x80000004]]:
        var bad := scroll.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if View.Scene._valid_materials(bad, fmt): return "invalid_scroll"
    var panel := actor_rect.duplicate()
    panel.encode_u32(36, 0x80000000)
    panel.encode_float(16, 1.0)
    if not View.Scene._valid_materials(panel, fmt): return "composited_panel"
    for pair in [[32, 0x40000000], [32, 0x80000000], [36, 0xc0000000], [44, 0x80000004],
            [12, 0x3f000000], [16, 0]]:
        var bad := panel.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if View.Scene._valid_materials(bad, fmt): return "invalid_panel"
    var unlit := actor_rect.duplicate()
    unlit.encode_u32(32, 0x4000)
    var absorber := actor_rect.duplicate()
    absorber.encode_u32(32, 0x8000)
    if not View.Scene._valid_materials(absorber, fmt): return "absorber"
    for pair in [[32, 0xc000], [32, 0x40008000], [32, 0x80008000], [36, 0x40000000],
            [44, 0x80000004], [12, 0x3f000000], [16, 0x3f800000]]:
        var bad := absorber.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if View.Scene._valid_materials(bad, fmt): return "invalid_absorber"
    for pair in [[32, 0xc000], [36, 0x40000000], [36, 0x4000], [44, 0x80000004],
            [12, 0x3f000000], [16, 0x3f800000]]:
        var bad := unlit.duplicate()
        bad.encode_u32(pair[0], pair[1])
        if View.Scene._valid_materials(bad, fmt): return "invalid_unlit"
    for bits in [0x40000000, 0x80000000, 0xc0000000, 0x4000, 0xc0004000]:
        actor_rect.encode_u32(32, bits)
        if not View.Scene._valid_materials(actor_rect, fmt): return "valid_visibility"
        actor_rect.encode_u32(44, 0x80000004)
        if View.Scene._valid_materials(actor_rect, fmt): return "sky_visibility"
        actor_rect.encode_u32(44, 4)
        materials.encode_u32(48+32, bits)
        if View.Scene._valid_mesh(geometry, 4, PackedByteArray(), 0, PackedInt32Array(), materials):
            return "static_visibility"
        if not View.Scene._valid_mesh(geometry.slice(120,240), 4, PackedByteArray(), 0,
                PackedInt32Array(), materials): return "static_unused_visibility"
    var view := View.new()
    var raw := PackedByteArray()
    raw.resize(64 + 64 + 48 + 32)
    raw.fill(0)
    raw.encode_u32(52, 1)
    raw.encode_u32(56, 7)
    raw.encode_u32(60, 0x51520403)
    raw.encode_u32(128, 0x51524601)
    raw.encode_u32(132, 7)
    raw.encode_u32(136, 1234)
    raw.encode_float(144, 4)
    raw.encode_float(148, 256)
    raw.encode_u32(152, 1)
    if not view.prepare(raw.slice(0, 128), 64, _fetch).has("error"): return "missing"
    raw.encode_u32(60, 0x51520402)
    if not view.prepare(raw, 64, _fetch).is_empty(): return "unconnected"
    raw.encode_u32(60, 0x51520403)
    if not view.prepare(raw.slice(0, 200), 64, _fetch).has("error"): return "short"
    raw.encode_u32(172, 1)
    if view.prepare(raw, 64, _fetch).get("error") != "packet": return "reserved_v1"
    raw.encode_u32(128, 0x51524602)
    raw.encode_u32(172, 0x80000000)
    if view.prepare(raw, 64, _fetch).get("error") != "packet": return "invalid_v2"
    var rejected := raw.slice(0, 176)
    rejected.encode_u32(152, 0)
    rejected.encode_u32(156, 1)
    rejected.encode_u32(164, 0x5152000c)
    if view.prepare(rejected, 64, _fetch).get("issue") != "capacity": return "slot_limit"
    rejected.encode_u32(164, 0x51520009)
    if view.prepare(rejected, 64, _fetch).get("issue") != "axis": return "singular"
    rejected.encode_u32(164, 0x515200ff)
    if view.prepare(rejected, 64, _fetch).get("issue") != "producer": return "unknown"
    if View.packet_issue(rejected, 129, 7) != "short": return "short_reason"
    rejected.encode_u32(156, 0)
    rejected.encode_u32(172, 0)
    rejected.encode_u32(164, 0x51520009)
    if view.prepare(rejected, 64, _fetch).get("issue") != "producer": return "lost_failure"
    if not requested.is_empty(): return "early_read"
    raw.encode_u32(128, 0x51524601)
    raw.encode_u32(172, 0)
    var one := view.prepare(raw, 64, _fetch)
    if (one.get("epoch") != 7 or one.seq != 1 or one.time_ms != 1234 or one.get("continuity") != 0
            or one.camera.size() != 56 or one.lights.size() != 32
            or one.planes != Vector2(4, 256) or not one.actors.is_empty()): return "first"
    raw.encode_u32(52, 2)
    raw.encode_u32(128, 0x51524602)
    raw.encode_u32(136, 1244)
    raw.encode_u32(172, 0x7fffffff)
    var two := view.prepare(raw, 64, _fetch)
    if (two.get("seq") != 2 or one.time_ms != 1234 or one.pack != two.pack
            or two.get("continuity") != 0x7fffffff or one.continuity != 0
            or two.revision != one.revision or requested != [-7]): return "reuse"
    if (two.map_lights or two.dynamic_count != 1 or View.scene_lights(two).size() != 64
            or two.lights.size() != 32):
        return "eye_light"
    raw.encode_u32(172, 0)
    var old := raw.duplicate()
    raw.encode_u32(56, 8)
    if not view.prepare(raw, 64, _fetch).has("error"): return "generation"
    raw.encode_u32(132, 8)
    raw.encode_u32(128, 0x51524603)
    raw.encode_u32(152, 65537)
    raw.append_array(PackedFloat32Array([4, 5, 6, 0, 12, 15, 20, 0]).to_byte_array())
    var three := view.prepare(raw, 64, _fetch)
    if (three.get("epoch") != 8 or three.get("continuity") != 0
            or three.pack == two.pack or three.revision <= two.revision
            or requested != [-7, -8]): return "restart"
    if (three.dynamic_count != 1 or three.map_lights != 1 or three.lights.size() != 64 or three.lights.decode_float(32) != 4
            or View.scene_lights(three) != raw.slice(176) or not three.actors.is_empty()): return "map_lights"
    if view.prepare(old, 64, _fetch).get("error") != "retired" or requested != [-7, -8]:
        return "stale_after_restart"
    var mixed := raw.duplicate()
    var actor: PackedByteArray = _fetch(-8)
    mixed.encode_u32(160, actor.size())
    mixed.encode_u32(172, 37)
    mixed.append_array(actor)
    var combined := view.prepare(mixed, 64, _fetch)
    if (combined.get("continuity") != 37 or combined.actors.size() != 120
            or combined.actors.decode_u32(20) != 1 or combined.lights != three.lights): return "mixed"
    var daylight := raw.duplicate()
    daylight.encode_u32(128, 0x51524604)
    daylight.encode_u32(152, (2 << 16) | 1)
    daylight.encode_u32(160, actor.size())
    daylight.append_array(sun)
    daylight.append_array(actor)
    var four := view.prepare(daylight, 64, _fetch)
    if (not four.get("sun", false) or four.map_lights != 2 or four.actors != combined.actors
            or four.lights != three.lights + sun or View.scene_lights(four) != four.lights
            or not View.Scene._valid_lights(four.lights)): return "sun_with_actors"
    # A range extension must not change the actor payload or the sun.
    var ranges := PackedInt32Array([0x51525001, 7, 42, 1, 3, 0, 1]).to_byte_array()
    for base: PackedByteArray in [mixed, daylight]:
        var extended := base.duplicate()
        var has_sun := base == daylight
        var start := base.size() - actor.size()
        extended.encode_u32(128, 0x51524606 if has_sun else 0x51524605)
        extended.encode_u32(start + 4, Atlas.ACTOR_VERSION)
        if View.Probe.valid_frame(extended, 128, 8): return "missing_ranges"
        extended.append_array(ranges)
        var sample := view.prepare(extended, 64, _fetch)
        if (sample.get("brushes") != ranges or sample.actors != combined.actors
                or sample.sun != has_sun or sample.lights != (four.lights if has_sun else three.lights)):
            return "brush_split"
        var rotating := extended.duplicate()
        rotating.encode_u32(base.size(), 0x51525002)
        rotating.encode_u32(base.size() + 16, 256)
        var pickup := view.prepare(rotating, 64, _fetch)
        if (pickup.get("brushes") != rotating.slice(base.size()) or pickup.actors != combined.actors
                or pickup.lights != sample.lights): return "pickup_split"
        rotating.encode_u32(base.size(), 0x51525003)
        if View.Probe.valid_frame(rotating, 128, 8): return "unknown_range_version"
        if View.Probe.valid_frame(extended.slice(0, -1), 128, 8): return "short_ranges"
        for damage in [[128, 0x51524604], [128, 0x51524607], [160, 0], [start + 4, Atlas.VERSION],
                [base.size(), 0], [base.size() + 12, 0], [base.size() + 12, 2], [base.size() + 12, 256]]:
            var bad := extended.duplicate()
            bad.encode_u32(damage[0], damage[1])
            if View.Probe.valid_frame(bad, 128, 8): return "invalid_ranges"
    for version in [0x51524613, 0x51524614, 0x51524615, 0x51524616]:
        var solar_spot: bool = View.Probe.has_sun(version)
        var tracked: bool = version >= 0x51524615
        var sample := (daylight if solar_spot else mixed).duplicate()
        sample.encode_u32(128, version)
        if tracked:
            sample.encode_u32(sample.size() - actor.size() + 4, Atlas.ACTOR_VERSION)
            sample.append_array(ranges)
        if View.Probe.valid_frame(sample, 128, 8): return "missing_spot"
        sample.encode_float(220, 1.0)
        sample.encode_u32(236, 0x4fffbffe)
        var received := view.prepare(sample, 64, _fetch)
        if (not received.get("spots", false) or received.sun != solar_spot
                or received.actors != combined.actors or received.brushes.is_empty() == tracked
                or received.dynamic_count != 1
                or not View.Scene._valid_lights(received.lights, received.dynamic_count)): return "spot_mix"
        sample.encode_u32(128, version & ~View.Probe.SPOTS)
        if View.Probe.valid_frame(sample, 128, 8): return "undeclared_spot"
        sample.encode_u32(128, version)
        sample.encode_u32(204, 0x4fffbffe)
        if View.Probe.valid_frame(sample, 128, 8): return "dynamic_spot"
    var dark := mixed.slice(0, 176)
    dark.encode_u32(128, 0x51524605)
    dark.encode_u32(152, 0)
    dark.encode_u32(156, 0)
    dark.append_array(actor)
    dark.encode_u32(180, Atlas.ACTOR_VERSION)
    dark.append_array(ranges)
    if not View.Probe.valid_frame(dark, 128, 8): return "brush_no_lights"
    dark.encode_u32(128, 0x51524606)
    if View.Probe.valid_frame(dark, 128, 8): return "brush_missing_sun"
    var just_sun := raw.slice(0, 176)
    just_sun.encode_u32(128, 0x51524604)
    just_sun.encode_u32(152, 1 << 16)
    just_sun.encode_u32(156, 0)
    just_sun.append_array(sun)
    var solar := view.prepare(just_sun, 64, _fetch)
    if (not solar.get("sun", false) or solar.map_lights != 1 or not solar.actors.is_empty()
            or solar.dynamic_count != 0 or View.scene_lights(solar) != sun): return "sun_without_eye"
    if (view.begin(null, RID(), Vector2i(16, 16), three)
            or view.desktop_status() != "FALLBACK"): return "unsupported"
    var retired := view.prepare(raw, 64, _fetch)
    if retired.get("error") != "retired" or requested.back() != -4294967304: return "retire"
    if view.begin(null, RID(), Vector2i(16, 16), retired): return "retry"
    view.close()
    return ""

# Optional Vulkan probe. Keep the normal headless run free of device calls.
# Use a white tile and an unused black tile, then exchange their positions
# and tint the new tile green. A stale layout sees black and stale guides stay white.
func _atlas_revisions(view: View, rd: RenderingDevice) -> String:
    if not View.Scene.supported(rd): return "unsupported"
    const SIZE := Vector2i(16, 16)
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var world := PackedByteArray()
    for corner: Vector2 in [Vector2(-8, -8), Vector2(0, 8), Vector2(8, -8)]:
        var vertex := PackedFloat32Array([4, corner.x, corner.y, 0, 0, 0, 0, -1, 0, 0]).to_byte_array()
        vertex.encode_u32(24, 0xffffffff)
        world.append_array(vertex)
    var original := Image.create_from_data(2, 1, false, Image.FORMAT_RGBA8,
            PackedByteArray([255,255,255,255, 0,0,0,255]))
    var swapped := Image.create_from_data(2, 1, false, Image.FORMAT_RGBA8,
            PackedByteArray([0,0,0,255, 0,255,0,255]))
    for seq in range(1, 6):
        var pack := Atlas.new()
        pack.world = world
        pack.atlas = original if seq < 3 else swapped
        pack.uv.resize(seq * View.Scene.UV_BYTES)
        pack.uv.fill(0)
        for i in seq:
            var surface := PackedFloat32Array([1,1,1,0, 0,0,0,0.7, 0,0,0,0]).to_byte_array()
            surface.encode_float(28, 0.1 * (i + 1))
            surface.encode_u32(32, int(seq >= 3))
            surface.encode_u32(40, 1)
            surface.encode_u32(44, 1)
            pack.materials.append_array(surface)
        # Changing a published surface rejects the extension. The ordinary
        # rebuild must retire the borrowed image exactly once and cast again.
        if seq == 5: pack.materials.encode_float(28, 0.9)
        var packet := {"epoch": 1, "seq": seq, "revision": seq, "pack": pack}
        var previous := view._image
        var blas := view._scene._world_blas
        if not view._start(rd, SIZE, packet, 0): return "start_%d" % seq
        if previous.is_valid() and rd.texture_is_valid(previous) != (seq in [2, 4]):
            return "lifetime_%d" % seq
        if ((view._image == previous) != (seq in [2, 4])
                or (view._scene._world_blas == blas) != (seq in [2, 3, 4])
                or view._scene._atlas != view._image or view._revision != seq
                or not rd.uniform_set_is_valid(view._scene._bindings)): return "binding_%d" % seq
        if not view._scene.cast_frame(1, seq, camera, PackedByteArray(), PackedByteArray(),
                Vector3.ZERO, Vector2.ZERO, Vector2(1, 32)): return "cast_%d" % seq
        var data := rd.texture_get_data(view._scene.diffuse, 0)
        const CENTER := (8 * SIZE.x + 8) * 8
        if (data.size() != SIZE.x * SIZE.y * 8 or not (data.decode_half(CENTER + 2) > 0.9)
                or not (absf(data.decode_half(CENTER) - (0.96 if seq < 3 else 0.0)) < 0.05)):
            return "tile_%d" % seq
    return ""

func _atlas_gpu() -> void:
    var view := View.new()
    var rd := RenderingServer.get_rendering_device()
    var reason := _atlas_revisions(view, rd)
    var last := view._image
    view.close()
    if (view._atlas_source != null or view._image.is_valid()
            or (last.is_valid() and rd.texture_is_valid(last))): reason = "release"
    print("QR_PATH_ATLAS_GPU ", "ok" if reason.is_empty() else reason)
    quit.call_deferred(0 if reason.is_empty() else 2)

func _initialize() -> void:
    if "--atlas-gpu" in OS.get_cmdline_user_args():
        RenderingServer.call_on_render_thread(_atlas_gpu)
        return
    var reason := _run()
    if not reason.is_empty():
        print("QR_PATH_VIEW_FAILED ", reason)
        quit(2)
        return
    print("QR_PATH_VIEW_OK")
    quit(0)
