# SPDX-License-Identifier: GPL-2.0-or-later
"""Synthetic headless and Vulkan checks for raster views, depth and SR draw splitting."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

from tools import prep

INTEGRATION = Path(__file__).resolve().parents[1] / "integration"
CHECK = r'''# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const Planner := preload("res://raster_inputs.gd")
const Renderer := preload("res://native_render.gd")
const Pipeline := preload("res://native_pipeline.gd")

func packet(entries: Array) -> PackedByteArray:
    var b := PackedByteArray()
    var count := entries.size()
    var start := 64 + count * 96
    var end := start + count * 144
    b.resize(end + 80)
    b.encode_u32(0, 0x51520004)
    b.encode_u32(4, count)
    b.encode_u32(8, count * 96)
    b.encode_u32(48, 80)
    b.encode_u32(52, 5)
    b.encode_u32(56, 1)
    b.encode_u32(60, 0x51520404)
    for k in [12, 28, 44, 48]: b.encode_float(end + k, 1.0)
    b.encode_float(end + 52, 0.5625)
    b.encode_float(end + 64, 4.0)
    b.encode_float(end + 68, 1024.0)
    b.encode_u32(end + 72, 100)
    b.encode_u32(end + 76, 7)
    for i in count:
        var p := start + 144 * i
        b.encode_float(p + 68, 1.0)
        b.encode_float(p + 72, 3.0 * i)
        b.encode_u32(p + 92, entries[i][0])
        b.encode_u32(p + 112, 3)
        b.encode_u32(p + 124, 96 if entries[i][1] == 2 else 960)
        b.encode_u32(p + 128, 54 if entries[i][1] == 2 else 540)
        b.encode_u32(p + 136, entries[i][1])
        b.encode_u32(p + 140, 2 if entries[i][0] == 1 else 1)
    return b

# Only allocation and presentation are simulated. Exercise the real resize
# transaction across inputs, presenter, target lease and camera history.
const HD := Vector2i(1280,720)
const QHD := Vector2i(2560,1440)
const UHD := Vector2i(3840,2160)
const LARGE := Vector2i(1920,1080)

class SyntheticInputs extends Planner:
    var connected := true
    var allocate := true
    var staged: Grid

    func _can_stage(_device: RenderingDevice) -> bool:
        return connected

    func _stage(grid: Grid, size: Vector2i) -> bool:
        staged = grid
        grid._size = size
        grid.clean = rid_from_int64(size.x)
        grid._resources.append(grid.clean)
        return allocate

class SyntheticTargets extends "res://path_targets.gd":
    func _device_current(_device: RenderingDevice) -> bool:
        return true

    func _live(handle: RID) -> bool:
        return handle.is_valid()

    func _release(_handle: RID) -> void:
        pass

class Provider extends RefCounted:
    var requests: Array[Vector2i] = []
    var fixed := false
    var failed := false

    func resize_sr(size: Vector2i) -> bool:
        requests.append(size)
        return not fixed and size.x >= 1280 and size.y >= 720

    func previous_failed() -> bool:
        return failed

    func retire() -> void:
        pass

class Presenter extends "res://raster_present.gd":
    func draw(_list: int, inputs: Inputs) -> bool:
        _seq = inputs.seq
        _epoch = inputs.epoch
        return true

func resize_check(target: Vector2i) -> String:
    var route := SyntheticInputs.new()
    var presenter := Presenter.new()
    var provider := Provider.new()
    provider.fixed = target == UHD
    presenter.install(route, provider)
    presenter._targets = SyntheticTargets.new()
    var lease := presenter._targets
    lease._negotiated = true
    lease._input_extent = HD
    lease._target = target
    lease._exposure = rid_from_int64(5)
    lease._output = rid_from_int64(6)
    presenter._set = rid_from_int64(7)
    presenter._word = rid_from_int64(8)
    route.input_size = HD
    route.output_size = target
    var previous := route._grid
    route._stage(previous, HD)
    var frame := packet([[0,0],[2,0]])
    for i in [0,1]:
        frame.encode_u32(52,5+i)
        frame.encode_u32(frame.size()-8,100+16*i)
        if not route.prepare(frame,"rt"): return "prepare"
        route._ready = true
        if route.resize_sr(null,1,LARGE,target): return "pending resize"
        if not route.draw(1): return "commit"
    var saved := route.camera.params.duplicate()
    if not route.resize_sr(null,1,HD,target) or route.resize_sr(null,2,LARGE,target): return "epoch"
    if route.resize_sr(null,1,LARGE,HD) or route.resize_sr(null,1,target,target): return "output"
    if route.resize_sr(null,1,Vector2i(1920,1079),target): return "aspect"
    route.connected = false
    if route.resize_sr(null,1,LARGE,target): return "device"
    route.connected = true
    route.allocate = false
    if route.resize_sr(null,1,LARGE,target) or not route.staged._resources.is_empty(): return "staging"
    route.allocate = true
    provider.failed = true
    if route.resize_sr(null,1,LARGE,target) or not provider.requests.is_empty(): return "failed provider"
    provider.failed = false
    var denied := LARGE if target == UHD else Vector2i(960,540)
    if route.resize_sr(null,1,denied,target) or provider.requests != [denied]: return "runtime bounds"
    if (route._grid != previous or previous._resources.size() != 1 or not route.staged._resources.is_empty()
            or route.camera.params != saved or route.camera.reset or route.input_size != HD
            or lease._input_extent != HD or presenter._word.get_id() != 8 or presenter._set.get_id() != 7):
        return "rollback"
    frame.encode_u32(52,7)
    frame.encode_u32(frame.size()-8,132)
    if not route.prepare(frame,"rt") or route.camera.reset: return "history after refusal"
    route._ready = true
    if not route.draw(1): return "draw after refusal"
    if target == QHD:
        if not route.resize_sr(null,1,LARGE,target): return "approval"
        if (route._grid == previous or not previous._resources.is_empty() or route.clean.get_id() != LARGE.x
                or route.input_size != LARGE or lease._input_extent != LARGE or route.output_size != target
                or lease._exposure.get_id() != 5 or lease._output.get_id() != 6
                or presenter._word.is_valid() or presenter._set.is_valid()
                or not route.camera.reset or not route.camera.params.is_empty() or route.split != -1):
            return "commit resize"
        if route.resize_sr(null,1,HD,target): return "second resize before draw"
        frame.encode_u32(52,8)
        frame.encode_u32(frame.size()-8,148)
        if not route.prepare(frame,"rt") or route.guide_params(true).decode_u32(144) != 1:
            return "stale history"
        route._ready = true
        if not route.draw(1) or not route.resize_sr(null,1,HD,target): return "return to HD"
        if route.prepare(frame,"rt"): return "lost sequence watermark"
    route.close()
    if route.resize_sr(null,1,LARGE,target): return "retired"
    return ""

func depth_reset_check() -> String:
    # A full secondary view alone qualifies for native depth isolation.
    # Raster SR still requires a preceding full-screen background.
    var data := packet([[0,0],[0,0]])
    var first := 64 + 2 * 96
    data.encode_u32(first+140,3)
    if Pipeline.main_depth_reset(data,first,2) != 1: return "native secondary"
    if Planner.world_draw_count(data) != -1: return "secondary without background split"
    if Pipeline.main_depth_reset(data.slice(0,first+287),first,2) != -1: return "short draw"
    for tag in [0x51520402,0x51520403]:
        data.encode_u32(60,tag)
        if Pipeline.main_depth_reset(data,first,2) != -1: return "legacy depth reset"

    data.encode_u32(first+140,6)
    if Pipeline.main_depth_reset(data,first,2) != -1: return "mixed view tags"
    data.encode_u32(first+144+140,7)
    if Pipeline.main_depth_reset(data,first,2) != 1: return "path view split"
    for patch in [[0,92,2],[0,124,80],[0,136,2],[1,136,2],[1,140,6],[1,140,0]]:
        var copy := data.duplicate()
        copy.encode_u32(first+144*patch[0]+patch[1],patch[2])
        if Pipeline.main_depth_reset(copy,first,2) != -1: return "invalid path split"
    for tag in [0x51520402,0x51520404]:
        data.encode_u32(60,tag)
        if Pipeline.main_depth_reset(data,first,2) != -1: return "path tags outside path packet"

    data = packet([[1,0],[0,0],[0,0],[1,0],[0,0],[2,0]])
    first = 64 + 6 * 96
    data.encode_u32(first+136,2)
    data.encode_u32(first+140,0)
    for i in [1,2]: data.encode_u32(first+144*i+140,3)
    var original := data.duplicate()
    if (Planner.world_draw_count(data) != 5 or Pipeline.main_depth_reset(data,first,6) != 3
            or Pipeline.main_depth_reset(data,first,5) != 3 or data != original):
        return "secondary group before actor"
    if Pipeline.main_depth_reset(data,first,3) != -1: return "no main depth"
    # Reject a cropped view, HUD, invalid source, or interrupted prefix.
    for edit in [[0,124,96],[0,140,1],[1,116,1],[1,92,2],[1,140,1],[2,136,2],
            [3,92,2],[3,120,1],[3,128,54],[3,136,2],[3,140,0],[3,140,4]]:
        var changed := data.duplicate()
        changed.encode_u32(first+144*edit[0]+edit[1],edit[2])
        if Pipeline.main_depth_reset(changed,first,6) != -1: return "invalid prefix %s" % [edit]
    return ""

func check() -> String:
    if RenderingServer.get_rendering_device() != null: return "expected a dummy renderer"
    var rough := PackedByteArray([31,127,255,1])
    var metal := PackedByteArray([0,8,90,255])
    var planes := {"metallic":metal,"roughness":rough}
    var packed := Renderer._pack_response(planes,4)
    if packed != PackedByteArray([31,0,127,8,255,90,1,255]): return "response interleave"
    var xy := PackedByteArray([128,128,255,0,19,53,98,170])
    var mapped := {"roughness":rough,"metallic":metal,"normal_xy":xy}
    if Renderer._pack_response(mapped,4) != PackedByteArray([
            31,0,128,128,127,8,255,0,255,90,19,53,1,255,98,170]):
        return "normal interleave"
    for bad in [{}, {"roughness":rough}, {"metallic":metal}, {"roughness":rough,"x":metal},
            {"roughness":rough,"metallic":metal,"extra":null},
            {"roughness":rough,"normal_xy":xy}, {"roughness":rough,"metallic":metal,"normal_xy":null},
            {"roughness":rough,"metallic":metal,"normal_xy":xy.slice(1)},
            {"roughness":rough,"metallic":metal,"normal_xy":xy+xy},
            {"roughness":rough,"metallic":metal,"normal_xy":xy,"extra":null},
            {"roughness":rough,"metallic":null}, {"roughness":[1,2,3,4],"metallic":metal},
            {"roughness":rough,"metallic":metal.slice(1)}, {"roughness":rough.slice(1),"metallic":metal}]:
        if not Renderer._pack_response(bad,4).is_empty(): return "malformed response accepted"
    if not Renderer._pack_response(planes,3).is_empty(): return "oversized response accepted"
    var depth_issue := depth_reset_check()
    if not depth_issue.is_empty(): return depth_issue
    for target in [QHD,UHD]:
        var issue := resize_check(target)
        if not issue.is_empty(): return issue
    var world := [0, 0]
    var model := [1, 0]
    var flat := [2, 0]
    var head := [1, 2]
    var flare := [3, 0]
    var entries := [world, model, [1, 1], flare, world, flat, head, [3, 2], flat]
    var b := packet(entries)
    var p := 64 + 96 * entries.size()
    b.encode_float(p + 144 * 2 + 68, 0.3) # Weapon.
    b.encode_u32(p + 144 * 3 + 132, 1) # Projected light.
    b.encode_float(p + 144 * 4 + 64, 1.0) # Sky.
    b.encode_u32(p + 144 * 5 + 140, 1) # Detached sight remains in output range.
    var original := b.duplicate()
    if Planner.world_draw_count(b) != 5 or b != original: return "world suffix"
    if Planner.world_draw_count(packet([world, model, flare])) != 3: return "no HUD"
    if Planner.world_draw_count(packet([world, head])) != 1: return "3D status"
    var background := packet([head, world, world, flat, head])
    var start := 64 + 96 * 5
    background.encode_u32(start + 124, 960)
    background.encode_u32(start + 128, 540)
    background.encode_u32(start + 140, 0)
    background.encode_u32(start + 144 + 140, 3)
    if Planner.world_draw_count(background) != 3: return "3D background"
    for j in [0,1]:
        if Planner.world_push(background, start + 144*j, Vector2.ZERO, false).decode_u32(88) != 4:
            return "background reprojection"
    var no_main := background.duplicate()
    no_main.encode_u32(start + 288 + 140, 3)
    if Planner.world_draw_count(no_main) != -1: return "no primary view"
    background.encode_u32(start + 124, 96)
    if Planner.world_draw_count(background) != -1: return "small status before world"
    if Planner.world_draw_count(packet([world, flat, model])) != -1: return "interleaved"
    if Planner.world_draw_count(packet([world, head, flare])) != -1: return "late effect"
    if Planner.world_draw_count(packet([flat, head])) != -1: return "menu"
    if Planner.world_draw_count(packet([[4, 0]])) != -1: return "kind"
    if Planner.world_draw_count(packet([[1, 3]])) != -1: return "overlay"
    for pair in [[0, 0], [4, 4097], [8, 1], [12, 1], [16, 1], [48, 0], [52, 0],
            [56, 0], [60, 0], [p + 72, 0x7fc00000], [p + 112, 6], [p + 124, 480],
            [p + 140, 3], [b.size() - 24, 3]]:
        var changed := b.duplicate()
        changed.encode_u32(pair[0], pair[1])
        if Planner.world_draw_count(changed) != -1: return "bad field %d" % pair[0]
    for length in [0, 63, 64, p, b.size() - 1]:
        if Planner.world_draw_count(b.slice(0, length)) != -1: return "truncated"
    for tag in [0x51520402, 0x51520403]:
        var legacy := b.duplicate()
        legacy.encode_u32(60, tag)
        if Planner.world_draw_count(legacy) >= 0: return "legacy"
    var pc := Planner.world_push(b, p, Vector2(1,-2), false)
    if pc.decode_u32(88) != 0 or pc.decode_float(100) != -2: return "world shift"
    pc = Planner.world_push(b, p + 144, Vector2.ZERO, true)
    if pc.decode_u32(88) != 5 or b != original: return "actor validity"
    pc = Planner.world_push(b, p + 288, Vector2.ZERO, false)
    if pc.decode_u32(88) != 4 or b != original: return "weapon validity"
    if Renderer.new().raster_sr != null: return "default"
    for mode in ["faithful","enhanced","rt"]:
        for sizes in [[1280,2560],[1280,3840],[1920,2560],[2560,2560]]:
            var route := Planner.new()
            route.input_size = Vector2i(sizes[0],sizes[0] * 9 / 16)
            route.output_size = Vector2i(sizes[1],sizes[1] * 9 / 16)
            var frame := b.duplicate()
            for i in [0,1,2,4,5]:
                frame.encode_u32(52, 5 + i)
                frame.encode_u32(frame.size() - 8, 100 + 16 * i)
                frame.encode_u32(frame.size() - 4, 7 if i < 2 else 8)
                frame.encode_float(frame.size() - 76, float(i))
                if not route.prepare(frame,mode): return "camera"
                if route.camera.reset != (i in [0,2,4]): return "reset"
                if route.camera.jitter == Vector2.ZERO: return "phase"
                if route.is_current(1,5+i): return "not dispatched"
                var u := route.guide_params(mode == "rt")
                if (u.size() != 240 or u.decode_u64(152) != 5+i or u.decode_u32(128) != 5
                        or u.decode_float(216) != 4 or u.decode_float(220) != 1024
                        or u.decode_u32(224) != int(mode != "faithful")
                        or u.decode_u32(228) != int(mode == "rt")): return "guide layout"
                # An object 64 units ahead moves left one unit in the previous view.
                if i == 1:
                    var previous_x := u.decode_float(64+16) + u.decode_float(64+48)
                    if previous_x != -1.0: return "previous projection"
                if not route.camera.commit(5 + i): return "commit"
            if route.prepare(frame, mode): return "duplicate"
            frame.encode_u32(52, 11)
            frame.encode_float(frame.size()-16, 1024)
            if route.prepare(frame,mode): return "planes"
            if route.prepare(packet([world,flat,model]),mode): return "partial HUD"
            var ray := Planner.shadow_camera(route.view, Vector2(0.25,-0.25),route.input_size)
            if (not is_equal_approx(ray.decode_float(16), 0.5/route.input_size.x)
                    or not is_equal_approx(ray.decode_float(20), -0.28125/route.input_size.y)):
                return "shadow jitter"
            route.close()
    for size in [Vector2i(1280,720), Vector2i(1920,1080), Vector2i(2560,1440), Vector2i(853,480)]:
        for j in [Vector2.ZERO, Vector2(0.25,-0.375), Vector2(-0.4,0.25)]:
            var delta := Planner.viewport_shift(j, size)
            var pixel_shift := delta / Vector2(960, 540) * Vector2(1, -1) * Vector2(size)
            if not pixel_shift.is_equal_approx(j): return "jitter"
    return ""

func _initialize() -> void:
    var issue := check()
    if not issue.is_empty():
        printerr(issue)
        quit(1)
        return
    print("QR_RASTER_INPUTS_OK dummy")
    quit()
'''

GPU = r'''# Exercise the real render-thread inputs and presenter without a vendor SDK.
const View := preload("res://path_view.gd")
const RasterPresenter := preload("res://raster_present.gd")

class ReadGrid extends Planner.Grid:
    func _texture(format: int, usage: int) -> RID:
        return super._texture(format, usage | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT)

func _initialize() -> void:
    RenderingServer.call_on_render_thread(_run)

func _run() -> void:
    var renderer := Renderer.new()
    var route := Planner.new()
    renderer.init(func(_target, _frame): pass)
    route.input_size = Vector2i(640, 360)
    route.output_size = renderer.extent
    route._grid = ReadGrid.new()
    var issue := _exercise(renderer, route)
    route.close()
    renderer.close()
    _finish.call_deferred(issue)

func _finish(issue: String) -> void:
    if issue.is_empty():
        print("QR_EFFECT_COVERAGE_OK")
        quit()
    else:
        printerr("QR_EFFECT_COVERAGE_FAIL ",issue)
        quit(1)

func _scene(draws: Array, i: int) -> PackedByteArray:
    var kinds := []
    for draw in draws: kinds.append([draw[4] - 1,0])
    var data := packet(kinds)
    data.encode_u32(52, 5 + i)
    data.encode_u32(data.size()-8, 100 + 16*i)
    for j in draws.size():
        var p := 64 + 96 * draws.size() + 144*j
        var spec: Array = draws[j]
        data.encode_float(p,spec[1])
        data.encode_float(p+20,spec[1])
        data.encode_float(p+56,spec[1]*spec[2])
        data.encode_float(p+60,spec[1])
        data.encode_u32(p+80,spec[0])
        data.encode_u32(p+96,1)
        for k in 3:
            var pos := 64 + 96*j + 32*k
            data.encode_float(pos, 3.0 if k == 1 else -1.0)
            data.encode_float(pos+4, 3.0 if k == 2 else -1.0)
            data.encode_u32(pos+28,spec[3])
    return data

func _cutout_threshold(renderer: Renderer) -> String:
    # Linear filtering gives alpha 180/255 at the midpoint. With tint
    # 181/255 the product lies strictly between 0.5 and 128/255.
    var tile := PackedInt32Array([2,1,1,0,0xb2ffffff,0xb6ffffff]).to_byte_array()
    if not renderer.register_image(2,tile): return "cutout image"
    var wall := [0x100,64.0,0.5,0xff0000ff,1]
    var size := renderer.extent
    for ge: bool in [false,true]:
        var state := 0x40000100 if ge else 0x20000100
        var data := _scene([wall,[state,32.0,0.0,0xb500ff00,1]],int(ge))
        data.encode_u32(64+2*96+144+96,2)
        for k in 3:
            var u := 2.0 if k == 1 else 0.0
            data.encode_float(64+96+32*k+12,u-0.5/size.x)
        renderer.draw(data,{},"enhanced")
        if renderer.failed: return "cutout draw"
        var pixels := renderer.rd.texture_get_data(renderer.target,0)
        var depth := renderer.rd.texture_get_data(renderer.zbuffer,0)
        if pixels.size() != size.x*size.y*4 or depth.size() != pixels.size(): return "cutout readback"
        # Sample left texel, filtered midpoint and right texel.
        for i in range(1,4):
            var p := 4*((size.y/2)*size.x+i*size.x/4)
            var visible := ge == (i >= 2)
            if (pixels.decode_u32(p) != (0xff00ff00 if visible else wall[3])
                    or depth.decode_float(p) != (0.5 if visible else 0.75)):
                return "cutout ge=%s tap=%d" % [ge,i]
    return ""

func _depth_isolation(renderer: Renderer, route: Planner, frame: int) -> String:
    # All three opaque draws reuse the same pipeline. The main triangles
    # overlap on the left and leave the secondary color exposed on the right.
    var secondary := [0x100,16.0,-0.5,0xffff0000,1]
    var main := [0x100,64.0,0.5,0xff00ff00,1]
    var behind := [0x100,96.0,0.75,0xff0000ff,1]
    var rd := renderer.rd
    for sr in [false,true]:
        var draws := [secondary,main,behind]
        if sr: draws.push_front([0x22,32.0,0.0,0xff000000,2])
        var data := _scene(draws,frame)
        var first := 64 + 96*draws.size()
        if sr:
            data.encode_u32(first+136,2)
            data.encode_u32(first+140,0)
        data.encode_u32(first+144*int(sr)+140,3)
        for j in [draws.size()-2,draws.size()-1]:
            data.encode_float(64+96*j+32,1.0)
            data.encode_float(64+96*j+64+4,1.0)
        var size := route.input_size if sr else renderer.extent
        var left := (size.y / 2) * size.x + size.x / 4
        var right := left + size.x / 2
        if sr:
            if rd.buffer_update(renderer.mesh,0,first,data) != OK: return "depth mesh"
            if not route.prepare(data,"faithful") or not route._world(renderer,data) or not route._guides(data):
                return "depth dispatch"
            var clean := rd.texture_get_data(route.clean,0)
            var mask := rd.texture_get_data(route.fallback_mask,0)
            if clean.decode_half(left*8+2) < 0.99 or clean.decode_half(right*8+4) < 0.99:
                return "SR primary or secondary color"
            if mask[left] != 0 or mask[right] != 255: return "secondary coverage"
            if not route.camera.commit(5+frame): return "depth commit"
        else:
            renderer.draw(data,{},"faithful")
            if renderer.failed: return "native depth draw"
            var pixels := rd.texture_get_data(renderer.target,0)
            if pixels.decode_u32(left*4) != main[3] or pixels.decode_u32(right*4) != secondary[3]:
                return "native primary or secondary color"
        var depth := rd.texture_get_data(route.device_depth if sr else renderer.zbuffer,0)
        if depth.decode_float(left*4) != 0.75 or depth.decode_float(right*4) != 1.0:
            return "depth isolation sr=%s" % sr
    return ""

func _exercise(renderer: Renderer, route: Planner) -> String:
    var rd := renderer.rd
    if not renderer.register_image(1, PackedInt32Array([1,1,1,0,-1]).to_byte_array()): return "image"
    var cutout_issue := _cutout_threshold(renderer)
    if not cutout_issue.is_empty(): return cutout_issue
    if not route._allocate(rd, renderer.fb): return "grid"
    # Wall, moving effect, hidden effect, static additive layer, opaque overwrite.
    # Each entry specifies blend, W, clip Z/W, tint and motion ownership.
    var wall := [0x100,64.0,0.5,0xff000040,1]
    var glow := [0x22,32.0,0.1,0xff004000,2]
    var hidden := [0x22,96.0,0.9,0xff004000,2]
    var layer := [0x22,32.0,0.0,0xff400000,1]
    var overwrite := [0x100,16.0,-0.5,0xff000040,1]
    var invisible := [0x65,32.0,0.1,0x0000ff00,2]
    var black := [0x22,32.0,0.1,0xff000000,2]
    var alpha := [0x65,32.0,0.1,0x8000ff00,2]
    var cutout := [0x40000022,32.0,0.1,0x0000ff00,2]
    var cases := [[wall],[wall,glow],[wall,hidden],[wall,glow,layer],
            [wall,glow,overwrite],[wall,invisible],[wall,black],[wall,glow,black],[wall],
            [wall,alpha],[wall,cutout],[wall,glow,glow]]
    for i in cases.size():
        var draws: Array = cases[i]
        var data := _scene(draws,i)
        if rd.buffer_update(renderer.mesh, 0, 64 + 96*draws.size(), data) != OK: return "mesh"
        if not route.prepare(data,"faithful") or not route._world(renderer,data) or not route._guides(data):
            return "dispatch"
        var center := 180*640+320
        var distance := rd.texture_get_data(route._grid._distance,0)
        var stride := distance.size() / (640*360)
        var depth := rd.texture_get_data(route.device_depth,0).decode_float(center*4)
        var green := rd.texture_get_data(route.clean,0).decode_half(center*8+2)
        var mask := rd.texture_get_data(route.fallback_mask,0)[center]
        var valid := rd.texture_get_data(route.validity,0)[center]
        var moving := i in [1,3,7,9,11]
        print("QR_EFFECT ",i," green=",green," depth=",depth," mask=",mask," valid=",valid)
        if not is_equal_approx(distance.decode_float(center*stride),16.0 if i == 4 else 64.0): return "distance"
        if not is_equal_approx(depth,0.25 if i == 4 else 0.75): return "depth"
        if (green > 0.01) != moving: return "color %d" % i
        if mask != (255 if moving else 0): return "coverage %d" % i
        if valid != (0 if moving or i == 0 else 255): return "validity %d" % i
        if not route.camera.commit(5+i): return "commit"
    # Untracked full-screen passes must preserve the current background
    # even without their own depth write. The primary layer is additive.
    for j in 2:
        var data := _scene([glow if j == 0 else black,black if j == 0 else glow,layer],cases.size()+j)
        var p := 64+96*3
        data.encode_u32(p+136,2)
        data.encode_u32(p+140,0)
        data.encode_u32(p+144+140,3)
        if rd.buffer_update(renderer.mesh,0,p,data) != OK: return "background mesh"
        if not route.prepare(data,"faithful") or not route._world(renderer,data) or not route._guides(data):
            return "background dispatch"
        if rd.texture_get_data(route.fallback_mask,0)[180*640+320] != 255: return "background mask %d" % j
        if not route.camera.commit(5+cases.size()+j): return "background commit"
    var issue := _depth_isolation(renderer,route,cases.size()+2)
    if not issue.is_empty(): return issue
    issue = _roughness(renderer,route,cases.size()+3)
    if not issue.is_empty(): return issue
    issue = _metallic(renderer,route,cases.size()+12)
    if not issue.is_empty(): return issue
    var first := cases.size()+12+METAL_CASES.size()
    issue = _normals(renderer,route,first)
    if not issue.is_empty(): return issue
    first += NORMAL_CASES.size()
    issue = _material_uses(renderer,route,first)
    if not issue.is_empty(): return issue
    return _presentation(renderer, route, first+USE_CASES.size())

func _panel(wall: Array, frame: int, id: int) -> PackedByteArray:
    var data := _scene([wall],frame)
    var p := 64+96
    data.encode_u32(p+96,id)
    # Symmetric perspective, W = forward position.
    data.encode_float(p,4.0)
    data.encode_float(p+20,4.0)
    data.encode_float(p+44,1.0)
    data.encode_float(p+60,0.0)
    for k in 3:
        var pos := 64+32*k
        data.encode_float(pos,16.0*data.decode_float(pos))
        data.encode_float(pos+4,16.0*data.decode_float(pos+4))
        data.encode_float(pos+8,64.0)
        data.encode_float(pos+12,2.0 if k == 1 else 0.0)
        data.encode_float(pos+16,0.5)
    return data

func _draw_panel(renderer: Renderer, route: Planner, data: PackedByteArray, mode: String, sr: bool) -> String:
    var original := data.duplicate()
    if sr:
        if renderer.rd.buffer_update(renderer.mesh,0,64+96,data) != OK: return "response mesh"
        if not route.prepare(data,mode) or not route._world(renderer,data) or not route._guides(data):
            return "response dispatch"
        if not route.camera.commit(data.decode_u32(52)): return "response commit"
    else:
        renderer.draw(data,{},mode)
        if renderer.failed: return "response draw"
    if original != data: return "response packet"
    return ""

func _roughness(renderer: Renderer, route: Planner, frame: int) -> String:
    var rd := renderer.rd
    var tile := PackedInt32Array([2,1,1,1,-1,-1]).to_byte_array()
    var samples := {3: [112,208], 4: [208,112], 5: [112]}
    renderer.roughness_source = func(id, size):
        if size != Vector2i(2,1) or not samples.has(id): return null
        return PackedByteArray(samples[id])
    for id in [3,4,5,6]:
        if not renderer.register_image(id,tile): return "roughness upload"
    renderer.roughness_source = Callable()
    renderer.material_light = Vector4(0,0,-1,1)
    var wall := [0x100,64.0,0.5,0xbf808080,1]
    for sr in [false,true]:
        var size := route.input_size if sr else renderer.extent
        var results := []
        for i in 9:
            var mode := "faithful" if i < 2 else "enhanced"
            var id: int = [3,6,3,4,5,6,3,3,3][i]
            var data := _panel(wall,frame+i,id)
            if i == 6: data.encode_u32(64+96+140,2)
            # Force the final mip. Its mean must match the filtered center.
            if i == 7: data.encode_float(64+32+12,4.0*size.x)
            if i == 8: renderer.material_light = Vector4(0,0,1,1)
            var issue := _draw_panel(renderer,route,data,mode,sr)
            if not issue.is_empty(): return issue
            var pixels := rd.texture_get_data(route._grid._resources[0] if sr else renderer.target,0)
            var depth := rd.texture_get_data(route.device_depth if sr else renderer.zbuffer,0)
            if pixels.size() != size.x*size.y*4 or depth.size() != pixels.size(): return "response size"
            var row := []
            for x in [size.x/4,size.x/2,3*size.x/4]:
                var index: int = 4*((size.y/2)*size.x+x)
                # Both scene attachments preserve opaque clear alpha even with translucent tint.
                if pixels[index+3] != 255 or depth.decode_float(index) != 0.75: return "response alpha/depth"
                row.append(pixels[index])
            results.append(row)
        renderer.material_light = Vector4(0,0,-1,1)
        print("QR_RASTER_RESPONSE sr=",sr," taps=",results)
        if results[0] != [128,128,128] or results[1] != results[0]: return "faithful changed"
        for k in [4,6,8]:
            if results[k] != results[5]: return "response fallback %d" % k
        var a: Array = results[2]
        var b: Array = results[3]
        if abs(results[7][1]-a[1]) > 1 or abs(results[7][0]-results[7][2]) > 1:
            return "response mip"
        if (a[0] < a[1]+4 or a[1] <= a[2] or a[2] <= results[5][2]
                or b[2] < b[1]+4 or b[1] <= b[0] or abs(a[1]-b[1]) > 1):
            return "response lighting"
    # Native without camera classification must retain its old image.
    var legacy := _scene([wall],frame+9)
    legacy.encode_u32(60,0x51520402)
    legacy.encode_u32(64+96+96,3)
    var copy := legacy.slice(64+96,64+96+112)
    renderer.material_push(copy,legacy,64+96,3,true)
    if copy.decode_u32(88) & 8: return "response unclassified"
    renderer.material_light = Vector4.ZERO
    return ""

const METAL_CASES := ["legacy","ramp","mip","lit","missing","malformed","off","moving","back","faithful",
        "modulate","additive","replace"]

func _metallic(renderer: Renderer, route: Planner, frame: int) -> String:
    var rd := renderer.rd
    var tile := PackedInt32Array([2,1,1,1,0xff1860c0,0xff1860c0]).to_byte_array()
    var rough := PackedByteArray([144,144])
    var metal := PackedByteArray([0,255])
    renderer.roughness_source = func(id, size):
        if size != Vector2i(2,1): return null
        if id == 7: return rough
        if id == 8: return {"roughness":rough,"metallic":metal}
        if id == 9: return {"roughness":rough,"metallic":metal.slice(1)}
        return null
    for id in [7,8,9,10]:
        if not renderer.register_image(id,tile): return "metallic upload"
    renderer.roughness_source = Callable()
    if not renderer.register_image(11,PackedInt32Array([1,1,1,0,0xff000000]).to_byte_array()):
        return "black lightmap upload"
    for sr in [false,true]:
        var size := route.input_size if sr else renderer.extent
        var results := {}
        for i in METAL_CASES.size():
            var label: String = METAL_CASES[i]
            var id: int = {"legacy":7,"malformed":9,"missing":10}.get(label,8)
            # Black vertex lighting isolates the specular term. Restore white
            # lighting to check that the metal end rejects baked diffuse.
            var tint := 0xff000000 if label in ["legacy","ramp","mip"] else 0xffffffff
            var data := _panel([0x100,64.0,0.5,tint,1],frame+i,id)
            # A black lightmap isolates the primary texture's specular
            # response under modulation. Other combine modes stay legacy.
            if label in ["modulate","additive","replace"]:
                data.encode_u32(64+96+84,{"modulate":1,"additive":2,"replace":3}[label])
                data.encode_u32(64+96+100,11)
            if label == "mip": data.encode_float(64+32+12,4.0*size.x)
            if label == "moving": data.encode_u32(64+96+140,2)
            renderer.material_light = Vector4(0,0,-1,1)
            if label == "off": renderer.material_light = Vector4.ZERO
            if label == "back": renderer.material_light = Vector4(0,0,1,1)
            var mode := "faithful" if label == "faithful" else "enhanced"
            var issue := _draw_panel(renderer,route,data,mode,sr)
            if not issue.is_empty(): return issue
            var pixels := rd.texture_get_data(route._grid._resources[0] if sr else renderer.target,0)
            var depth := rd.texture_get_data(route.device_depth if sr else renderer.zbuffer,0)
            if pixels.size() != size.x*size.y*4 or depth.size() != pixels.size(): return "metallic size"
            var row: Array[Vector3i] = []
            for x in [size.x/4,size.x/2,3*size.x/4]:
                var index: int = 4*((size.y/2)*size.x+x)
                if pixels[index+3] != 255 or depth.decode_float(index) != 0.75: return "metallic alpha/depth"
                row.append(Vector3i(pixels[index],pixels[index+1],pixels[index+2]))
            results[label] = row
            if sr and label in ["ramp","modulate"]:
                var clean := rd.texture_get_data(route.clean,0)
                var tap := 8*((size.y/2)*size.x+3*size.x/4)
                if (clean.size() != size.x*size.y*8 or clean.decode_half(tap) < 0.32
                        or clean.decode_half(tap+2) < 0.06 or clean.decode_half(tap+2) > 0.11
                        or clean.decode_half(tap+4) > 0.012): return "metallic SR clean"
        print("QR_RASTER_METAL sr=",sr," taps=",results.ramp," lit=",results.lit," back=",results.back)
        # GGX at roughness 144/255 gives D*V of 0.737 at each side and
        # 0.783 at center. Allow quantization and subpixel jitter.
        var expected := [Vector3i(48,48,48),Vector3i(130,70,38),Vector3i(167,83,19)]
        for c in 3:
            if abs(results.mip[1][c]-expected[1][c]) > 2: return "metallic mip"
            if abs(results.lit[2][c]-results.ramp[2][c]) > 2: return "metallic diffuse"
            if abs(results.legacy[0][c]-results.ramp[0][c]) > 2: return "metallic dielectric"
        for k in 3:
            for c in 3:
                if abs(results.ramp[k][c]-expected[k][c]) > 2: return "metallic ramp"
                if abs(results.modulate[k][c]-expected[k][c]) > 2: return "metallic lightmap"
            if results.replace[k] != Vector3i.ZERO: return "metallic replace"
            if results.faithful[k] != Vector3i(192,96,24): return "metallic faithful"
        # A valid light behind the panel leaves only the nonmetal diffuse.
        if (abs(results.back[0].x-results.missing[0].x) > 1
                or abs(results.back[1].x-140) > 3 or results.back[2] != Vector3i.ZERO):
            return "metallic backlight"
        for label in ["malformed","off","moving","additive"]:
            if results[label] != results.missing: return "metallic fallback " + label
    renderer.material_light = Vector4.ZERO
    return ""

const NORMAL_CASES := ["flat","neutral","u","-u","v","-v","mirror_u","mirror_v",
        "degenerate","grazing","malformed","faithful","back","mip"]

func _normals(renderer: Renderer, route: Planner, frame: int) -> String:
    var rd := renderer.rd
    var tile := PackedInt32Array([2,1,1,1,-1,-1]).to_byte_array()
    var samples := {13:[128,128],14:[185,128],15:[71,128],16:[128,185],17:[128,71],
            18:[255,128],19:[185]}
    renderer.roughness_source = func(id, _size):
        var planes := {"roughness":PackedByteArray([144,144]),"metallic":PackedByteArray([0,0])}
        if samples.has(id): planes["normal_xy"] = PackedByteArray(samples[id]+samples[id])
        if id == 20: planes["normal_xy"] = PackedByteArray([185,128,71,128])
        return planes
    for id in range(12,21):
        if not renderer.register_image(id,tile): return "normal upload"
    renderer.roughness_source = Callable()
    for sr in [false,true]:
        var size := route.input_size if sr else renderer.extent
        var results := {}
        for i in NORMAL_CASES.size():
            var label: String = NORMAL_CASES[i]
            var id: int = {"flat":12,"neutral":13,"-u":15,"v":16,"-v":17,"mirror_v":16,
                    "grazing":18,"malformed":19,"mip":20}.get(label,14)
            var data := _panel([0x100,64.0,0.5,0xbf000000,1],frame+i,id)
            # Increasing U points right and V points up before reflection.
            if label != "degenerate":
                data.encode_float(64+64+16,-1.5 if label == "mirror_v" else 2.5)
            if label == "mirror_u": data.encode_float(64+32+12,-2.0)
            if label == "mip": data.encode_float(64+32+12,4.0*size.x)
            renderer.material_light = Vector4(0.8,0,-0.6,1)
            if label in ["v","-v","mirror_v"]: renderer.material_light = Vector4(0,0.8,-0.6,1)
            # This light faces the perturbed normal from behind the panel.
            if label == "back": renderer.material_light = Vector4(0.96,0,0.28,32)
            var mode := "faithful" if label == "faithful" else "enhanced"
            var issue := _draw_panel(renderer,route,data,mode,sr)
            if not issue.is_empty(): return issue
            var pixels := rd.texture_get_data(route._grid._resources[0] if sr else renderer.target,0)
            var depth := rd.texture_get_data(route.device_depth if sr else renderer.zbuffer,0)
            if pixels.size() != size.x*size.y*4 or depth.size() != pixels.size(): return "normal size"
            var tap := (size.y/2)*size.x+size.x/2
            if pixels[4*tap+3] != 255 or depth.decode_float(4*tap) != 0.75: return "normal alpha/depth"
            results[label] = pixels[4*tap]
            if sr and label in ["u","v"]:
                var clean := rd.texture_get_data(route.clean,0)
                if clean.size() != size.x*size.y*8: return "normal SR size"
                var red := clean.decode_half(8*tap)
                if not is_finite(red) or red < 0.025 or red > 0.05: return "normal SR clean"
        print("QR_RASTER_NORMAL sr=",sr," taps=",results)
        # 57/127 almost aligns with the half vector's 1/sqrt(5) component.
        # With black diffuse, GGX gives roughly 52, 13 and 2 display codes.
        if abs(results.flat-13) > 2: return "normal baseline"
        for label in ["neutral","degenerate","grazing","mip"]:
            if abs(results[label]-results.flat) > 1: return "normal fallback " + label
        for label in ["u","v"]:
            if abs(results[label]-52) > 3: return "normal positive " + label
        for label in ["-u","-v","mirror_u","mirror_v"]:
            if results[label] > 5: return "normal negative " + label
        for label in ["malformed","faithful","back"]:
            if results[label] != 0: return "normal bypass " + label
    renderer.material_light = Vector4.ZERO
    return ""

const USE_CASES := ["flat","mapped","repeat","other_image","missing","malformed","bad_repeat",
        "untagged","zero","unknown","moving","cached_moving","faithful","epoch","disabled","legacy"]

# Image 14 already has a legacy +U normal. A tagged draw must never inherit
# it, even when the tagged provider is absent or rejects that particular use.
func _material_uses(renderer: Renderer, route: Planner, frame: int) -> String:
    var rd := renderer.rd
    for bad in [[2,0],[0,2],[-1,0],[0,-1]]:
        var tile := PackedInt32Array([1,1,bad[0],bad[1],-1]).to_byte_array()
        if renderer.register_image(100,tile): return "invalid material sampler"
    renderer.material_light = Vector4(0.8,0,-0.6,1)
    for sr in [false,true]:
        var size := route.input_size if sr else renderer.extent
        var results := {}
        var calls := []
        renderer.material_use_source = func(image, dimensions, use_id):
            calls.append(Vector2i(image,use_id))
            if dimensions != Vector2i(2,1): return null
            if use_id == 2: return null
            if use_id == 3: return PackedByteArray([144])
            var rough := PackedByteArray([144,144])
            if use_id == 1 and image == 14: return rough
            return {"roughness":rough,"metallic":PackedByteArray([0,0]),
                    "normal_xy":PackedByteArray([185,128,185,128])}
        for i in USE_CASES.size():
            var label: String = USE_CASES[i]
            var id := 13 if label == "other_image" else 14
            var data := _panel([0x100,64.0,0.5,0xbf000000,1],frame+i,id)
            data.encode_float(64+64+16,2.5)
            var tag: int = {"mapped":0x5155ffff,"missing":0x51550002,"malformed":0x51550003,
                    "bad_repeat":0x51550003,"untagged":0,"zero":0x51550000,"unknown":0x51560001,
                    "moving":0x51550004,"faithful":0x51550005,"legacy":0}.get(label,0x51550001)
            data.encode_u32(64+96+88,tag)
            if label in ["moving","cached_moving"]: data.encode_u32(64+96+140,2)
            # Keep the shared SR history in generation 1 for the presenter.
            if label == "epoch" and not sr: data.encode_u32(56,2)
            if label == "disabled": renderer.material_use_source = Callable()
            var mode := "faithful" if label == "faithful" else "enhanced"
            var issue := _draw_panel(renderer,route,data,mode,sr)
            if not issue.is_empty(): return issue
            var pixels := rd.texture_get_data(route._grid._resources[0] if sr else renderer.target,0)
            var depth := rd.texture_get_data(route.device_depth if sr else renderer.zbuffer,0)
            if pixels.size() != size.x*size.y*4 or depth.size() != pixels.size(): return "use size"
            var p := 4*((size.y/2)*size.x+size.x/2)
            if pixels[p+3] != 255 or depth.decode_float(p) != 0.75: return "use alpha/depth"
            results[label] = pixels[p]
        print("QR_RASTER_USE sr=",sr," taps=",results," calls=",calls)
        var expected := [Vector2i(14,1),Vector2i(14,65535),Vector2i(13,1),
                Vector2i(14,2),Vector2i(14,3)]
        if not sr: expected.append(Vector2i(14,1))
        if calls != expected: return "use admission"
        for label in USE_CASES:
            if label in ["flat","repeat","epoch"]:
                if abs(results[label]-13) > 2: return "use flat " + label
            elif label in ["mapped","other_image","legacy"]:
                if abs(results[label]-52) > 3: return "use mapped " + label
            elif results[label] != 0: return "use bypass " + label
    renderer.material_light = Vector4.ZERO
    return ""

# Allow a synthetic SR writer to clear slot 5 without an additional shader.
class ClearTargets extends "res://path_targets.gd":
    func _create(fmt: RDTextureFormat, data: Array[PackedByteArray]) -> RID:
        if fmt.usage_bits & WRITE: fmt.usage_bits |= RenderingDevice.TEXTURE_USAGE_CAN_COPY_TO_BIT
        return super._create(fmt, data)

class Deferred extends View.ReconstructionProvider:
    var rd: RenderingDevice
    var word: RID
    var output: RID
    var ticket := 0
    var checked := 0
    var prior := 0
    var calls := 0
    var retired := false

    func configure(device: RenderingDevice, _input: Vector2i, _output: Vector2i) -> int:
        rd = device
        return View.Images.SR

    func deferred_contract() -> int:
        return 1

    func recorded_deferred(buffer: RID, expected: int) -> bool:
        # Registration succeeds even when the GPU word is stale.
        if expected == checked: return false
        checked = expected
        return buffer == word and expected == ticket

    func accepted_prior(previous: int) -> int:
        # A stale provider confirmation must not authorize a missing presentation.
        return previous if previous else prior

    func enqueue_deferred(manifest: PackedByteArray, textures: Array[RID], _params: PackedByteArray,
            _camera: PackedByteArray, _planes: Vector2, history: int, buffer: RID, expected: int) -> View.Submission:
        if textures.size() != 6 or not buffer.is_valid() or expected <= ticket: return null
        if calls == 0:
            word = buffer
            output = textures[5]
        if buffer != word or textures[5] != output: return null
        calls += 1
        prior = manifest.decode_u64(8)
        ticket = expected
        # The second draw reuses both allocations untouched. The third publishes
        # a new color and ticket. The last receipt echoes a wrong ticket.
        if calls in [1,3]:
            var color := Color.RED if calls == 1 else Color.MAGENTA
            if rd.texture_clear(output, color, 0, 1, 0, 1) != OK: return null
            var value := PackedByteArray()
            value.resize(4)
            value.encode_u32(0, ticket)
            if rd.buffer_update(word, 0, 4, value) != OK: return null
        var receipt := View.Submission.new(output, manifest.decode_u64(8), manifest.decode_u64(16), history)
        receipt.completion_word = word
        receipt.completion_ticket = ticket - 1 if calls == 4 else ticket
        return receipt

    func retire() -> void:
        retired = true

func _presentation(renderer: Renderer, route: Planner, first: int) -> String:
    var provider := Deferred.new()
    var presenter := RasterPresenter.new()
    presenter._targets = ClearTargets.new()
    presenter.install(route, provider)
    var rd := renderer.rd
    var size := renderer.extent
    var actor_colors := [0xffffff00, 0xffff0000, 0xff00ffff, 0xffff0000]
    var expected := [0xff0000ff, 0xff00ff00, 0xffff00ff]
    var published := 0
    for i in 4:
        var wall := [0x100,64.0,0.5,0xffff0000 if i == 0 else 0xff00ff00,1]
        var actor := [0x100,32.0,0.0,actor_colors[i],2]
        var data := _scene([wall,actor],first+i)
        # Shrink the actor triangle to the lower left. At mid-height the
        # quarter-width pixel sees the actor and three-quarter sees the wall.
        data.encode_float(64+96+32,1.0)
        data.encode_float(64+96+64+4,1.0)
        if rd.buffer_update(renderer.mesh, 0, 64+2*96, data) != OK: return "present mesh"
        if i > 0:
            if presenter.previous_frame(0) != 0: return "missing presentation"
            if presenter.previous_frame(provider.prior) != provider.prior: return "previous frame"
        var ready := route.begin(renderer,data,"faithful", {"previous_presented": first+i+4})
        if i == 3:
            if ready or provider.calls != 4 or not provider.retired: return "bad receipt accepted"
            break
        if not ready: return "present begin %d" % i
        var list := rd.draw_list_begin(renderer.fb, RenderingDevice.DRAW_CLEAR_ALL,
                PackedColorArray([Color.BLACK, Color.BLACK]), 1.0, 0)
        if list == RenderingDevice.INVALID_ID: return "present list"
        var drawn := route.draw(list)
        rd.draw_list_end()
        if not drawn: return "present draw %d" % i
        var pixels := rd.texture_get_data(renderer.target,0)
        if pixels.size() != size.x * size.y * 4: return "present readback"
        var row := (size.y / 2) * size.x
        var left := pixels.decode_u32(4 * (row + size.x / 4))
        var right := pixels.decode_u32(4 * (row + 3 * size.x / 4))
        if i != 1: published = provider.ticket
        var value := rd.buffer_get_data(provider.word,0,4)
        if value.size() != 4 or value.decode_u32(0) != published: return "completion word %d" % i
        print("QR_RASTER_PRESENT ticket=%d word=%d actor=%08x wall=%08x" % [provider.ticket,published,left,right])
        if left != actor_colors[i] or right != expected[i]:
            return "present %d actor=%08x wall=%08x" % [i,left,right]
    return ""
'''

PREFIX = r"""
#include <assert.h>
#include <stdint.h>
#include <string.h>
#define QR_MAGIC 0x51520004u
#define QR_BLOCK 2048
typedef struct { int state; unsigned number,length; unsigned char data[QR_BLOCK]; } QRSlot;
typedef struct { int width,height,connected,produced,epoch,skipped; QRSlot slots[2]; } QRBus;
static QRBus bus, *stub=&bus;
// This synthetic camera test owns no Windows mapping. Check the publication
// boundary even when the optional timing sink is absent.
typedef struct QRLatencyFrames QRLatencyFrames;
static unsigned publications;
static void UnmapViewOfFile(QRLatencyFrames *f) { (void)f; assert(0); }
static void qr_cpu_publish(QRLatencyFrames *f,unsigned index,unsigned number,unsigned epoch) {
    assert(!f && index==0 && number==1 && epoch==42);
    assert(bus.slots[index].state==1 && bus.slots[index].number==number);
    ++publications;
}
static struct { int vidWidth,vidHeight; } glConfig;
static struct { struct { int time; unsigned qr_snapshot,qr_serial; } refdef; } backEnd;
static struct { float camera[14]; int count,overflow; float xyz[9]; } qr_scene;
static int qr_ready,qr_continuous,enabled;
// This fixture always starts with an empty first slot. The Windows C and
// C++ transport tests exercise contention and sparse frame reservations.
static int qr_cpu_acquire_slot(QRLatencyFrames *f, QRBus *target) {
    assert(!f && target==stub && !target->slots[0].state && !target->produced);
    target->slots[0].state=1;
    return 0;
}
#define InterlockedIncrement(x) (++*(x))
#define InterlockedExchange(x,n) (*(x)=(n))
#define QR_SubmitWorld() 0
#define qr_frame_size(a) 0u
#define qr_discard_frame() ((void)0)
#define qr_write_frame(dst) ((void)0)
#define connect_native() (shared=stub)
static const char *getenv(const char *name) {
    return (!strcmp(name,"QR_DESKTOP") || (enabled && !strcmp(name,"QR_RASTER_SR"))) ? "1" : NULL;
}
"""

MAIN = r"""
int main(void) {
    assert(sizeof(QRHead)==64 && sizeof(QRDraw)==144);
    for (int test=0; test<5; ++test) {
        enabled=test!=0;
        memset(&bus,0,sizeof(bus));
        bus.connected=1;
        bus.epoch=42;
        QR_Start();
        backEnd.refdef.time=555;
        backEnd.refdef.qr_serial=9;
        backEnd.refdef.qr_snapshot=test==3;
        QR_RasterCamera(4,2048);
        if (test==2) QR_RasterCamera(8,4096);
        qr_ready=1;
        qr_scene.count=3;
        qr_scene.xyz[8]=21;
        h.geometry=96;
        h.draws=1;
        if (test==4) h.geometry=QR_BLOCK-sizeof(h)-sizeof(QRDraw)-sizeof(qr_scene);
        QR_Geometry();
        assert(publications==(unsigned)test+1);
        const QRSlot *slot=&bus.slots[0];
        QRHead header;
        memcpy(&header,slot->data,sizeof(header));
        unsigned present=test==1 || test==3;
        assert(slot->state==2 && slot->number==1 && header.unused[0]==42);
        assert(header.unused[1]==(present ? 0x51520404u : 0x51520402u));
        assert(header.scene_bytes==sizeof(qr_scene)+present*16);
        assert(slot->length==64+144+h.geometry+header.scene_bytes);
        assert(!memcmp(slot->data+64+144+h.geometry,&qr_scene,sizeof(qr_scene)));
        if (present) {
            memset(&qr_raster,0,sizeof(qr_raster));
            memcpy(&qr_raster,slot->data+slot->length-16,16);
            assert(qr_raster.near_plane==4 && qr_raster.far_plane==2048);
            assert(qr_raster.time_ms==555 && qr_raster.continuity==(test==3 ? 0u : 9u));
        }
    }
}
"""


@unittest.skipUnless(os.environ.get("QUADRAY_LAB"), "External lab required")
class RasterInputsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(dir=prep.external("QUADRAY_LAB"), prefix="raster-sr-")
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name)
        self.env = dict(os.environ, TEMP=temp.name, TMP=temp.name, TMPDIR=temp.name,
                        HOME=temp.name, USERPROFILE=temp.name, APPDATA=temp.name, LOCALAPPDATA=temp.name,
                        XDG_DATA_HOME=temp.name, XDG_CACHE_HOME=temp.name, XDG_CONFIG_HOME=temp.name)

    @unittest.skipUnless(shutil.which("gcc"), "External C compiler required")
    def test_raster_camera(self):
        recipe = (INTEGRATION / "native.edits").read_text(encoding="utf-8")
        block = recipe.split("@@ renderergl1/tr_shade.c 163 0\n")[1].split("\n@@", 1)[0]
        code = "\n".join(line.removeprefix("+") for line in block.splitlines())
        parts = [code[code.index("typedef struct {"):code.index("static unsigned ids")],
                 code[code.index("static QRDraw calls"):code.index("static int qr_image")],
                 code[code.index("// Desktop raster camera"):code.index("static void *QR_Proc")],
                 code[code.index("void QR_Geometry(void)") :]]
        (self.work / "check.c").write_text(PREFIX + "\n".join(parts) + MAIN, encoding="ascii")
        exe = self.work / "check.exe"
        subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "check.c", "-o", exe],
                       cwd=self.work, env=self.env, check=True, timeout=30)
        subprocess.run([exe], cwd=self.work, env=self.env, check=True, timeout=5)

    @unittest.skipUnless(shutil.which("gcc"), "External C compiler required")
    def test_current_frame_mask(self):
        # Execute the actual scalar guide stores, including the early return.
        # The mocks stand in only for texture reads and single-channel writes.
        guides = (INTEGRATION / "raster_guides.glsl").read_text(encoding="utf-8")
        inputs = (INTEGRATION / "raster_inputs.gd").read_text(encoding="utf-8")
        fragment = (INTEGRATION / "scene.frag").read_text(encoding="utf-8")
        rays = (INTEGRATION / "native_trace.glsl").read_text(encoding="utf-8")
        self.assertIn("binding=9,r8) uniform writeonly image2D fallback_mask;", guides)
        self.assertIn("fallback_mask = _texture(RenderingDevice.DATA_FORMAT_R8_UNORM, WRITE)", inputs)
        self.assertIn("validity, _params, fallback_mask]", " ".join(inputs.split()))
        self.assertIn("elif u.binding == 8:", inputs)
        self.assertEqual(guides.count("imageStore(clean,"), 1)
        self.assertEqual(guides.count("imageStore(fallback_mask,"), 1)
        self.assertIn("imageStore(clean,px,vec4(to_linear(rgb),1.0));", guides)
        self.assertIn("distance_out.r = -max(1.0,distance_out.r)", fragment)
        code = guides[guides.index("float z = texelFetch(depth_buffer,px,0).r;"):
                      guides.index("vec3 ray = view_ray(uv);")]
        rt = rays[rays.index("if(z<0.)"):rays.index("if(z<=0.)return;")]
        harness = r"""
#include <assert.h>
#include <stdbool.h>
typedef struct { float r,g; } Texel;
static Texel depth_buffer = {0.375f,0}, distances;
static struct { unsigned x; } history;
static float device_depth, motion, validity, fallback_mask;
static bool reproject;
#define texelFetch(image,pixel,level) (image)
#define vec4(value) (value)
#define imageStore(image,pixel,colour) ((image)=(colour))
static void emit(void) {
""" + code + r"""
    reproject=true;
}
static float shadow_depth(float z) {
""" + rt + r"""
    return z;
}
int main(void) {
    // Gun, moving actor, ordinary surface, sky. Alternate states to catch
    // stale mask pixels and verify the tag is independent of temporal reset.
    const float samples[]={-1.0f,120.0f,-45.0f,0.0f,120.0f,120.0f};
    const float shadow[]={0.0f,120.0f,45.0f,0.0f,120.0f,120.0f};
    for (history.x=0;history.x<2;history.x++) for (int i=0;i<6;i++) {
        distances.r=samples[i];
        distances.g=i==4 ? 1.0f : 0.0f;
        device_depth=motion=validity=fallback_mask=-9.0f;
        reproject=false;
        emit();
        assert(fallback_mask==(i%2==0 ? 1.0f : 0.0f));
        assert(reproject==(!history.x && i%2==1));
        assert(device_depth==depth_buffer.r && motion==0 && validity==0);
        assert(shadow_depth(distances.r)==shadow[i]);
    }
}
"""
        (self.work / "mask.c").write_text(harness, encoding="ascii")
        exe = self.work / "mask.exe"
        subprocess.run(["gcc", "-std=c11", "-Wall", "-Wextra", "-Werror", "mask.c", "-o", exe],
                       cwd=self.work, env=self.env, check=True, timeout=30)
        subprocess.run([exe], cwd=self.work, env=self.env, check=True, timeout=5)

    def stage_scripts(self):
        for name in ("raster_inputs.gd", "raster_present.gd", "path_targets.gd",
                     "path_camera.gd", "reconstruction_images.gd",
                     "motion_pass.gd", "path_scene.gd", "native_render.gd", "native_pipeline.gd",
                     "native_trace.gd", "hud_layout.gd"):
            shutil.copyfile(INTEGRATION / name, self.work / name)
        (self.work / "project.godot").write_text("config_version=5\n", encoding="ascii")

    @unittest.skipUnless(os.environ.get("QUADRAY_GODOT") and os.environ.get("QUADRAY_RASTER_GPU") == "1",
                         "Opt-in Vulkan raster coverage check")
    def test_effect_coverage(self):
        if os.name == "nt":
            # Provide the local profile directory before Vulkan startup on a fresh Windows profile.
            (self.work / "AppData" / "Local").mkdir(parents=True)
        self.stage_scripts()
        for name in ("scene.vert", "scene.frag", "raster_guides.glsl", "path_present.vert", "raster_present.frag",
                     "path_view.gd", "path_materials.gd", "world_trace.gd", "world_atlas.gd",
                     "path_resolve.gd", "path_present.gd"):
            shutil.copyfile(INTEGRATION / name, self.work / name)
        script = CHECK[:CHECK.index("# Only allocation")] + GPU
        (self.work / "effects.gd").write_text(script, encoding="ascii")
        result = subprocess.run([self.env["QUADRAY_GODOT"], "--rendering-driver", "vulkan",
                                 "--rendering-method", "forward_plus", "--minimized", "--audio-driver", "Dummy",
                                 "--disable-crash-handler", "--path", self.work, "--script", "res://effects.gd",
                                 "--log-file", self.work / "effects.log"], cwd=self.work, env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=True, timeout=120)
        self.assertEqual(result.stdout.count(b"QR_RASTER_PRESENT ticket="), 3)
        self.assertEqual(result.stdout.count(b"QR_RASTER_RESPONSE sr="), 2)
        self.assertEqual(result.stdout.count(b"QR_RASTER_METAL sr="), 2)
        self.assertEqual(result.stdout.count(b"QR_RASTER_NORMAL sr="), 2)
        self.assertEqual(result.stdout.count(b"QR_RASTER_USE sr="), 2)
        self.assertIn(b"QR_EFFECT_COVERAGE_OK", result.stdout)
        self.assertNotIn(b"ERROR:", result.stdout)

    @unittest.skipUnless(os.environ.get("QUADRAY_GODOT"), "External Godot required")
    def test_raster_split(self):
        self.stage_scripts()
        (self.work / "check.gd").write_text(CHECK, encoding="ascii")
        result = subprocess.run([self.env["QUADRAY_GODOT"], "--headless", "--audio-driver", "Dummy",
                                 "--disable-crash-handler", "--path", self.work, "--script", "res://check.gd",
                                 "--log-file", self.work / "test.log"], cwd=self.work, env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=True, timeout=45)
        self.assertIn(b"QR_RASTER_INPUTS_OK dummy", result.stdout)
        self.assertNotIn(b"ERROR:", result.stdout)
