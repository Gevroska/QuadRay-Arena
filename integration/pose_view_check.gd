# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const Appearance := preload("res://appearance.gd")
const FILES := ["lower.md3", "upper.md3", "head.md3", "animation.cfg",
        "lower_default.skin", "upper_default.skin", "head_default.skin"]
var _missing := -1
var _count := 0
var _failed := false

func _read(index: int, part: int) -> PackedByteArray:
    _count += 1
    if index != 0 or part == _missing: return PackedByteArray()
    if _missing == 11:
        if part == 7: return "panels.tga\n!hide".to_ascii_buffer()
        if part == 5:
            return ("harness,models/players/relay/hide.tga\n" +
                    "arms,models/players/relay/panels.tga").to_ascii_buffer()
    if part == 7: return ("*panels" if _missing == 10 else "panels.tga").to_ascii_buffer()
    if part == 8: return FileAccess.get_file_as_bytes("res://panels.tga")
    var bytes := FileAccess.get_file_as_bytes("res://" + FILES[part])
    if part == 0 and _missing == 9:
        var surface := bytes.decode_s32(100)
        var points := surface + bytes.decode_s32(surface + 100)
        var stride := bytes.decode_s32(surface + 80) * 8
        for frame in bytes.decode_s32(76):
            bytes.encode_s16(points + frame * stride, 32000)
    return bytes

func _check(ok: bool, label: String) -> void:
    if not ok:
        _failed = true
        push_error("Player pose check failed for " + label)

func _initialize() -> void:
    _run.call_deferred()

func _run() -> void:
    var menu := Appearance.new()
    root.add_child(menu)
    menu.pose_source = _read
    menu.show_choices(0, ["relay/default"], "relay/default")
    menu._process(0.01)
    menu._select(-1)
    _check(_count == 0 and not menu.is_processing(), "rapid browsing")
    menu._select(0)
    menu._process(0.2)
    _check(menu._view != null and _count == 9, "complete preview with shared material")
    if menu._view != null:
        var view := menu._view
        var transform := view._body.transform
        var first: Transform3D = view._parts[2].transform
        _check(view._parts.size() == 3 and first.origin.z > 0, "linked body")
        _check(view.advance(0.0625), "fractional update")
        _check(view._parts[1].get_blend_shape_value(0) > 0.1, "interpolated torso")
        _check(view._body.transform != transform, "rotation")
        _check(view.advance(0.2) and view._parts[2].transform != first, "head follows torso")
        _check(view.advance(16.0) and _count == 9, "loop without a new read")
        menu._select(-1)
        _check(menu._view == null and view.is_queued_for_deletion(), "release on change")
    for part in 10:
        _missing = part
        menu.show_choices(0, ["relay/default"], "relay/default")
        menu._process(0.2)
        _check(menu._view == null and menu._selected == 0 and not menu.is_processing(), "fallback %d" % part)
    _missing = 10
    menu.show_choices(0, ["relay/default"], "relay/default")
    menu._process(0.2)
    _check(menu._view != null, "shader paint fallback")
    _missing = 11
    menu.show_choices(0, ["relay/default"], "relay/default")
    menu._process(0.2)
    _check(menu._view != null and menu._view._parts[1].mesh.get_surface_count() == 1, "hidden surface")
    menu.clear_choices()
    menu.queue_free()
    await process_frame
    if not _failed: print("QR_POSE_VIEW_OK")
    quit(1 if _failed else 0)
