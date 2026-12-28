# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://path_scene.gd"

# Synthetic primary hits shared by the contrast probes. The caller owns
# the RenderingDevice inputs, motion pass and resolver on the render thread.
const Motion := preload("res://motion_pass.gd")
const Resolve := preload("res://path_resolve.gd")
const CONTRAST_SIZE := Vector2i(160, 64)

var sample_frame := 0

func generation() -> int: return 1
func frame_id() -> int: return sample_frame
func extent() -> Vector2i: return CONTRAST_SIZE

func check_pan(rd: RenderingDevice, vectors: Motion, target: Resolve) -> String:
    var size := extent()
    var distance := Image.create_empty(size.x, size.y, false, Image.FORMAT_RF)
    var color := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var guide := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var velocity := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGH)
    var valid := Image.create_empty(size.x, size.y, false, Image.FORMAT_R8)
    distance.fill(Color(8, 0, 0))
    guide.fill(Color(0, 0, 1, 0.49))
    velocity.fill(Color(0.25, 0, 0))
    valid.fill(Color.WHITE)
    if (rd.texture_update(depth, 0, distance.get_data()) != OK
            or rd.texture_update(vectors.previous_depth, 0, distance.get_data()) != OK
            or rd.texture_update(normals, 0, guide.get_data()) != OK
            or rd.texture_update(vectors.motion, 0, velocity.get_data()) != OK):
        return "pan_guides"
    var centers := [16, 48, 80, 112]
    var start := sample_frame + 1
    for i in 3:
        # Warm twice. The final blend must stay at age two even after a
        # successful gather. Only the left 75% matches the current albedo.
        guide.fill(Color(0.5, 0.5, 0.5))
        if i < 2:
            color.fill(Color(0.140625, 0.140625, 0.140625))
            for x: int in centers:
                guide.set_pixel(x + 1, 32, Color(0.05, 0.05, 0.05))
            color.set_pixel(80, 32, Color(0.140625, 0.25, 0.140625))
            # Inside the ordinary variance gate, outside the pan light gate.
            color.set_pixel(112, 32, Color(0.140625, 0.17578125, 0.140625))
        else:
            color.fill(Color(0.125, 0.125, 0.125))
            # Even a discarded tap must still have valid current flow.
            valid.set_pixel(49, 32, Color.BLACK)
        if (rd.texture_update(diffuse, 0, guide.get_data()) != OK
                or rd.texture_update(radiance, 0, color.get_data()) != OK
                or rd.texture_update(vectors.validity, 0, valid.get_data()) != OK):
            return "pan_upload_%d" % i
        sample_frame = start + i
        if not target.resolve(generation(), sample_frame, Vector2.ZERO, i == 0):
            return "pan_dispatch_%d_%s" % [i, target.last_error]
        var history := rd.texture_get_data(target.history_for_check(), 0)
        if history.size() != size.x * size.y * 8: return "pan_readback_%d" % i
        for x: int in centers:
            var p := (32 * size.x + x) * 8
            var age := history.decode_half(p + 6)
            var accepted := i == 1 or (i == 2 and x == 16)
            if age != (2.0 if accepted else 1.0): return "pan_age_%d_%d_%f" % [i, x, age]
            var expected := color.get_pixel(x, 32)
            if i == 2 and accepted: expected = Color(0.1328125, 0.1328125, 0.1328125)
            for channel in 3:
                var value := history.decode_half(p + 2 * channel)
                if not is_finite(value) or absf(value - expected[channel]) > 0.0002:
                    return "pan_rgb_%d_%d_%d_%f" % [i, x, channel, value]
    print("QR_PATH_TEMPORAL_PAN frames=3 accepted=1 rejected=3")
    return ""

# A moving strip passes over a matching wall within the usual depth tolerance.
# Check both history banks and preserve filtering inside each class.
func check_reveal(rd: RenderingDevice, vectors: Motion, target: Resolve) -> String:
    var size := extent()
    var distance := Image.create_empty(size.x, size.y, false, Image.FORMAT_RF)
    var color := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var guide := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var velocity := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGH)
    var valid := Image.create_empty(size.x, size.y, false, Image.FORMAT_R8)
    valid.fill(Color.WHITE)
    guide.fill(Color(0, 0, 1, 0.5))
    if (rd.texture_update(normals, 0, guide.get_data()) != OK
            or rd.texture_update(vectors.validity, 0, valid.get_data()) != OK):
        return "reveal_guides"
    guide.fill(Color(0.5, 0.5, 0.5))
    if rd.texture_update(diffuse, 0, guide.get_data()) != OK: return "reveal_diffuse"
    var low := Color(0.125, 0.125, 0.125)
    var high := Color(0.15625, 0.15625, 0.15625)
    for i in 3:
        var left := 32 + i
        var strip := Rect2i(left, 0, 4, size.y)
        distance.fill(Color(8, 0, 0))
        distance.fill_rect(strip, Color(7.99, 0, 0))
        color.fill(low)
        color.fill_rect(strip, high)
        velocity.fill(Color(0.25, 0, 0))
        velocity.fill_rect(strip, Color(-1, 0, 0))
        var ids := PackedByteArray()
        ids.resize(size.x * size.y * 16)
        ids.fill(0)
        for y in size.y:
            for x in range(left, left + 4):
                ids.encode_u32((y * size.x + x) * 16, 1)
            for x in range(80, 104):
                ids.encode_u32((y * size.x + x) * 16, 1)
        for x in range(81, 104, 2):
            color.fill_rect(Rect2i(x, 0, 1, size.y), high)
            color.fill_rect(Rect2i(x + 40, 0, 1, size.y), high)
        if (rd.texture_update(primary, 0, ids) != OK
                or rd.texture_update(depth, 0, distance.get_data()) != OK
                or rd.texture_update(vectors.previous_depth, 0, distance.get_data()) != OK
                or rd.texture_update(vectors.motion, 0, velocity.get_data()) != OK
                or rd.texture_update(radiance, 0, color.get_data()) != OK):
            return "reveal_upload_%d" % i
        sample_frame += 1
        if not target.resolve(generation(), sample_frame, Vector2.ZERO, i == 0):
            return "reveal_dispatch_%d_%s" % [i, target.last_error]
        var history := rd.texture_get_data(target.history_for_check(), 0)
        var output := rd.texture_get_data(target.color, 0)
        if history.size() != size.x * size.y * 8 or output.size() != history.size():
            return "reveal_readback_%d" % i
        var p := (32 * size.x + left - 1) * 8
        if history.decode_half(p + 6) != 1.0 or history.decode_half(p) != low.r:
            return "reveal_history_%d" % i
        for x in range(left - 4, left + 8):
            var value := output.decode_half((32 * size.x + x) * 8)
            var expected := high.r if x >= left and x < left + 4 else low.r
            if not is_finite(value) or absf(value - expected) > 0.0002:
                return "reveal_leak_%d_%d_%f" % [i, x, value]
        for x: int in [92, 132]:
            var value := output.decode_half((32 * size.x + x) * 8)
            if not is_finite(value) or absf(value - 0.140625) > 0.001:
                return "reveal_control_%d_%d_%f" % [i, x, value]
    print("QR_PATH_SPATIAL_REVEAL frames=3 controls=2")
    return ""
