# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const View := preload("res://path_view.gd")
const Atlas := preload("res://world_atlas.gd")
var requested: Array[int] = []

class MockPresent extends "res://path_present.gd":
    func draw(_list: int, _jitter: Vector2) -> void:
        pass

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
    if view.desktop_status() != "WAITING": return "desktop_initial"
    # Exercise commit and discard with a real camera and no GPU submission.
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 2,1]).to_byte_array()
    var extent := view._trace_extent(full)
    if not view._camera.prepare(1, 1, 100, camera, Vector2(4, 256), 1, 0, extent, extent):
        return "desktop_camera"
    view._present = MockPresent.new()
    view._submitted = 1 # Suppress first-frame diagnostics for a synthetic draw.
    if not view.draw(1, {"seq": 1}) or view.desktop_status() != "TRACED": return "desktop_draw"
    if view.draw(1, {"seq": 1}) or view.desktop_status() != "FALLBACK": return "desktop_commit"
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

func _run() -> String:
    var desktop_error := _check_desktop()
    if not desktop_error.is_empty(): return desktop_error
    var timing_error := _check_times()
    if not timing_error.is_empty(): return timing_error
    var geometry := PackedByteArray()
    var materials := PackedByteArray()
    geometry.resize(5 * 120)
    materials.resize(4 * 48)
    geometry.fill(0)
    materials.fill(0)
    for i in 5:
        for j in 3: geometry.encode_u32(i * 120 + j * 40 + 20, [1, 0, 3, 1, 2][i])
    if View.Scene._emitters(geometry, materials).to_int32_array() != PackedInt32Array([0]):
        return "dark_scene"
    for channel in 3:
        materials.encode_float((channel + 1) * 48 + 16 + channel * 4, 1.0)
    if View.Scene._emitters(geometry, materials).to_int32_array() != PackedInt32Array([4, 0, 2, 3, 4]):
        return "emitter_indices"
    var mask := PackedByteArray([0, 1, 1, 1])
    var ids := PackedInt32Array()
    if (not View.Scene._valid_mesh(geometry, 4, mask, 7, ids)
            or ids != PackedInt32Array([7, 9, 10, 11])): return "moving_emitter_ids"
    ids.clear()
    if (not View.Scene._valid_mesh(geometry.slice(120, 240), 4, mask, 7, ids)
            or not ids.is_empty()): return "moving_emitter_removed"
    if View.Scene._valid_mesh(geometry, 3, mask, 7, ids): return "moving_emitter_mask"
    geometry.encode_u32(20, 4)
    if View.Scene._valid_mesh(geometry, 4, mask, 7, ids): return "moving_bad_material"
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
    if two.map_lights or View.scene_lights(two).size() != 64 or two.lights.size() != 32:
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
    if (three.map_lights != 1 or three.lights.size() != 64 or three.lights.decode_float(32) != 4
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
    if (view.begin(null, RID(), Vector2i(16, 16), three)
            or view.desktop_status() != "FALLBACK"): return "unsupported"
    var retired := view.prepare(raw, 64, _fetch)
    if retired.get("error") != "retired" or requested.back() != -4294967304: return "retire"
    if view.begin(null, RID(), Vector2i(16, 16), retired): return "retry"
    view.close()
    return ""

func _initialize() -> void:
    var reason := _run()
    if not reason.is_empty():
        print("QR_PATH_VIEW_FAILED ", reason)
        quit(2)
        return
    print("QR_PATH_VIEW_OK")
    quit(0)
