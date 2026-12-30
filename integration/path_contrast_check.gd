# SPDX-License-Identifier: GPL-2.0-or-later
extends "res://path_scene.gd"

# Synthetic primary hits shared by the contrast probes. The caller owns
# the RenderingDevice inputs, motion pass and resolver on the render thread.
const Motion := preload("res://motion_pass.gd")
const Camera := preload("res://path_camera.gd")
const Resolve := preload("res://path_resolve.gd")
const CONTRAST_SIZE := Vector2i(160, 64)

var sample_frame := 0

# Reference for a repeating two-channel ramp with a moving background.
# Evaluate scroll in authored order, including negative scroll after scale.
static func animated_ramp(time_ms: int, column: int, uv: PackedByteArray, scroll_last: bool) -> Vector3:
    var seconds: float = time_ms * 0.001 - 2.0
    var phase := 639.5 + 512.0 * seconds
    if scroll_last:
        seconds = time_ms * 0.001 + 1.25
        phase = (-0.75 + 4.0 * seconds) * 1024.0
    var left := sin(float(int(phase-192.0) & 1023) * TAU / 1023.0)
    var right := sin(float(int(phase+192.0) & 1023) * TAU / 1023.0)
    var low := sin(float(int(phase+2048.0-192.0) & 1023) * TAU / 1023.0)
    var high := sin(float(int(phase+2048.0+192.0) & 1023) * TAU / 1023.0)
    var u: float = (56.0 - column) / 48.0
    var s := (u + fposmod(uv.decode_float(0)*seconds,1.0) + 0.125*(low+high))*0.5
    var t := (0.5 + fposmod(-0.25*seconds,1.0) + 0.25*lerpf(left,right,u))*1.5
    if scroll_last:
        s = (u + 0.0625*(low+high))*2.0 + fposmod(0.25*seconds,1.0)
        t = (0.5 + 0.125*lerpf(left,right,u))*4.0 + fposmod(-0.5*seconds,1.0)
    return Vector3(1-absf(fposmod(s*2-0.5,2)-1),1-absf(fposmod(t*2-0.5,2)-1),0)

# Vary one linear data tile on an unchanged gray receiver. Test both
# the guide consumed by reconstruction and the actual direct GGX lobe.
static func check_roughness(probe) -> String:
    const Atlas := preload("res://world_atlas.gd")
    var world := PackedByteArray()
    world.resize(Atlas.PREFIX)
    world.fill(0)
    var header := PackedInt32Array([3, Atlas.VERSION, 1, 2, 1, 1, 0, 0, 1])
    for i in header.size(): world.encode_u32(i*4, header[i])
    world.encode_float(44, 0.7)
    world.append_array(probe._quad(8, 0, 8))
    var rd: RenderingDevice = probe.rd
    var size := Vector2i(64,64)
    var metallic_issue := _check_metallic(probe, world, size)
    if not metallic_issue.is_empty(): return "metallic_" + metallic_issue
    var normal_issue := _check_normal_map(probe, world, size)
    if not normal_issue.is_empty(): return "normal_" + normal_issue
    var center_light: Array[float] = []
    for pair: Array in [[], [64,192], [192,64], [64,64], [64,128,192,224]]:
        var tiled := pair.size() == 4
        var fetch := func(_id):
            var color := PackedInt32Array([2,2 if tiled else 1,int(not tiled),0]).to_byte_array()
            for pixel in (4 if tiled else 2):
                color.append_array(PackedByteArray([128,128,128,255]))
            return color
        if tiled:
            for v in range(Atlas.PREFIX, world.size(), VERTEX_BYTES):
                for offset in [12,16]:
                    world.encode_float(v+offset, 2.0 * world.decode_float(v+offset) - 1.0)
        var atlas := Atlas.new()
        var source := func(_generation, _slot, _id, _size):
            return null if pair.is_empty() else PackedByteArray(pair)
        if not atlas.build_pair(world, PackedByteArray(), 1, fetch, null, source):
            return atlas.last_error
        var fmt := RDTextureFormat.new()
        fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
        fmt.width = atlas.atlas.get_width()
        fmt.height = atlas.atlas.get_height()
        fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
        var pixels := atlas.atlas.get_data()
        if pair.is_empty():
            var orphan: PackedByteArray = atlas.materials.duplicate()
            orphan.encode_u32(44, orphan.decode_u32(44) | METALLIC_TILE)
            if _valid_materials(orphan, fmt): return "orphan_metallic"
        else:
            if _valid_mesh(atlas.world, 1, _kinds(atlas.materials)): return "actor"
            if atlas.materials.decode_u32(44) & METALLIC_TILE: return "legacy_flag"
            if pair == [64,64]:
                # Direct RGBA8 callers may supply a grayscale response.
                # Nonzero green must not change its dielectric guides.
                var x: int = atlas.materials.decode_u32(32) >> 16
                var y: int = atlas.materials.decode_u32(36) >> 16
                for i in 2: pixels.encode_u32(4 * (y * fmt.width + x + i), 0xff404040)
            var bad: PackedByteArray = atlas.materials.duplicate()
            for offset in [32,36]:
                var origin := bad.decode_u32(offset) & 0x3fff
                bad.encode_u32(offset, origin | (origin << 16))
            if _valid_materials(bad, fmt): return "overlap"
            bad.encode_u32(32, fmt.width << 16)
            if _valid_materials(bad, fmt): return "range"
        var tex := rd.texture_create(fmt, RDTextureView.new(), [pixels])
        if not tex.is_valid(): return "upload"
        var issue := _check_response(probe, size, atlas, tex, pair, center_light)
        probe.scene.close()
        rd.free_rid(tex)
        if probe.scene.last_error == "release_hit_range": return probe.scene.last_error
        if not issue.is_empty(): return issue
    if (center_light[1] <= center_light[0] or center_light[1] != center_light[2]
            or center_light[3] <= center_light[1]):
        return "light_%s" % [center_light]
    print("QR_PATH_ROUGHNESS_OK center=", center_light)
    return ""

# Reuse the metallic probe's clamped quad and direct lighting path. The
# signed normal channels share the response tile, never the base alpha.
static func _check_normal_map(probe, world: PackedByteArray, size: Vector2i) -> String:
    const Atlas := preload("res://world_atlas.gd")
    var fetch := func(_id):
        var image := PackedInt32Array([2,1,1,0]).to_byte_array()
        image.append_array(PackedByteArray([128,128,128,255, 128,128,128,255]))
        return image
    var source := func(_generation, _slot, _id, _size):
        return {"roughness": PackedByteArray([128,128]), "metallic": PackedByteArray([0,0]),
                "normal_xy": PackedByteArray([64,96, 192,160])}
    var atlas := Atlas.new()
    if not atlas.build_pair(world, PackedByteArray(), 1, fetch, null, source): return atlas.last_error
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.width = atlas.atlas.get_width()
    fmt.height = atlas.atlas.get_height()
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    var height := atlas.materials.decode_u32(44)
    if not (height & NORMAL_TILE): return "missing_flag"
    for field: Vector2i in [Vector2i(44,METALLIC_TILE), Vector2i(40,ROUGHNESS_TILE)]:
        var bad: PackedByteArray = atlas.materials.duplicate()
        bad.encode_u32(field.x, bad.decode_u32(field.x) & ~field.y)
        if _valid_materials(bad, fmt): return "orphan_%d" % field.x
    if _valid_mesh(atlas.world, 1, _kinds(atlas.materials)): return "actor"
    var rd: RenderingDevice = probe.rd
    fmt.usage_bits |= RenderingDevice.TEXTURE_USAGE_CAN_UPDATE_BIT
    var tex := rd.texture_create(fmt, RDTextureView.new(), [atlas.atlas.get_data()])
    if not tex.is_valid(): return "upload"
    var issue := ""
    for mode: String in ["mapped", "mirror_u", "degenerate", "disabled", "grazing"]:
        if mode == "grazing":
            # Tangent-only -V would pass the face and view tests on this smooth quad.
            var origin := Vector2i(atlas.materials.decode_u32(32) >> 16, atlas.materials.decode_u32(36) >> 16)
            for x in 2:
                atlas.atlas.set_pixel(origin.x+x,origin.y,Color8(128,0,128,1))
            if rd.texture_update(tex,0,atlas.atlas.get_data()) != OK:
                issue = "grazing_upload"
                break
        var mesh: PackedByteArray = atlas.world.duplicate()
        var table: PackedByteArray = atlas.materials.duplicate()
        for p in range(0, mesh.size(), VERTEX_BYTES):
            if mode == "mirror_u": mesh.encode_float(p+12, 1.0 - mesh.decode_float(p+12))
            if mode == "degenerate": mesh.encode_float(p+16, 0.5)
            if mode in ["degenerate", "grazing"]:
                # Preserve the vertex normal even when it differs from the face.
                mesh.encode_float(p+28, -0.8)
                mesh.encode_float(p+36, 0.6)
        if mode == "disabled": table.encode_u32(44, height & ~NORMAL_TILE)
        if not probe.scene.start(1, size, mesh, 0, table, tex, atlas.uv, 1):
            issue = "start_" + probe.scene.last_error
        else:
            issue = _normal_pixels(probe, size, mode)
        probe.scene.close()
        if probe.scene.last_error == "release_hit_range": issue = probe.scene.last_error
        if not issue.is_empty():
            issue = mode + "_" + issue
            break
    rd.free_rid(tex)
    if issue.is_empty(): print("QR_PATH_NORMAL_MAP_OK")
    return issue

static func _normal_pixels(probe, size: Vector2i, mode: String) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    # The +Y light is below the tilted shading horizon at x=48, but
    # above the geometric horizon everywhere on the plane.
    var point := PackedFloat32Array([0,20,0,0, 512,512,512,0]).to_byte_array()
    if not scene.cast_frame(1, 1, camera, PackedByteArray(), point, Vector3.ZERO,
            Vector2(0.5,0.5), Vector2(0.5,32)): return "cast_" + scene.last_error
    var guide := rd.texture_get_data(scene.normals, 0)
    var distance := rd.texture_get_data(scene.depth, 0)
    var light := rd.texture_get_data(scene.radiance, 0)
    if (guide.size() != size.x * size.y * 8 or distance.size() * 2 != guide.size()
            or light.size() != guide.size()): return "readback"
    var mapped := mode == "mapped" or mode == "mirror_u"
    for x: int in [16,24,32,40,48]:
        # U and V increase along +Y and +Z. Mirroring U reverses both
        # texel order and tangent, so only the world Z tilt changes sign.
        # At x=32 the two opposite texels interpolate to neutral (128,128).
        var slope := Vector2(64,32) * ((32 - x) / (16.0 * 127.0)) if mapped else Vector2.ZERO
        if mode == "mirror_u": slope.y = -slope.y
        var expected := Vector3(-sqrt(1.0 - slope.length_squared()), slope.x, slope.y)
        if mode in ["degenerate", "grazing"]: expected = Vector3(-0.8,0,0.6)
        var offset := (32 * size.x + x) * 8
        var actual := Vector3(guide.decode_half(offset), guide.decode_half(offset+2), guide.decode_half(offset+4))
        var alpha := guide.decode_half(offset+6)
        var z := distance.decode_float(offset >> 1)
        var red := light.decode_half(offset)
        if not actual.is_finite() or actual.distance_to(expected) > 0.001:
            return "guide_%d_%s" % [x, actual]
        if not is_finite(alpha) or absf(alpha - pow(128.0/255.0, 2)) > 0.001: return "roughness"
        if not is_equal_approx(z, 8.0): return "depth_%d_%f" % [x, z]
        if not is_finite(red) or red < 0.0 or (red == 0.0) != (mapped and x == 48):
            return "light_%d_%f" % [x, red]
    return ""

# One clamped tile. Only metallic changes across the two texels.
static func _check_metallic(probe, world: PackedByteArray, size: Vector2i) -> String:
    const Atlas := preload("res://world_atlas.gd")
    var fetch := func(_id):
        var image := PackedInt32Array([2,1,1,0]).to_byte_array()
        image.append_array(PackedByteArray([128,48,16,255, 128,48,16,255]))
        return image
    var source := func(_generation, _slot, _id, _size):
        return {"roughness": PackedByteArray([128,128]), "metallic": PackedByteArray([0,255])}
    var atlas := Atlas.new()
    if not atlas.build_pair(world, PackedByteArray(), 1, fetch, null, source): return atlas.last_error
    var rd: RenderingDevice = probe.rd
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.width = atlas.atlas.get_width()
    fmt.height = atlas.atlas.get_height()
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    if not (atlas.materials.decode_u32(44) & METALLIC_TILE): return "missing_flag"
    for cutoff in [0.5,-0.5]:
        var bad: PackedByteArray = atlas.materials.duplicate()
        bad.encode_float(12, cutoff)
        if _valid_materials(bad, fmt): return "cutout"
    if atlas.materials.decode_u32(44) & NORMAL_TILE: return "unexpected_normal"
    var tex := rd.texture_create(fmt, RDTextureView.new(), [atlas.atlas.get_data()])
    if not tex.is_valid(): return "upload"
    var means: Array[Vector3] = []
    var issue := ""
    for mode: Vector2i in [Vector2i(0,1), Vector2i(1,0), Vector2i(1,1)]:
        issue = _metallic_energy(probe, size, atlas, tex, mode, means)
        probe.scene.close()
        if probe.scene.last_error == "release_hit_range": issue = probe.scene.last_error
        if not issue.is_empty(): break
    rd.free_rid(tex)
    if not issue.is_empty(): return issue
    # Unit environment at normal incidence. Independent hemispherical GGX
    # quadrature in test_path_trace.py, with sampling and half-float tolerance.
    const EXPECTED := Vector3(0.197408,0.027054,0.004766)
    if means[0] != Vector3.ZERO or not means[1].is_equal_approx(means[2]):
        return "lobes_%s" % [means]
    for channel in 3:
        if absf(means[1][channel] - EXPECTED[channel]) > 0.04 * EXPECTED[channel]:
            return "sky_%s" % [means]
    print("QR_PATH_METALLIC_OK sky=", means)
    return ""

static func _metallic_energy(probe, size: Vector2i, atlas, tex: RID, mode: Vector2i,
        means: Array[Vector3]) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    if not scene.start(1, size, atlas.world, 0, atlas.materials, tex, atlas.uv, 2, 1, mode.x, 1, mode.y):
        return "start_" + scene.last_error
    const BASE := Vector3(0.215861,0.029557,0.005182)
    # Luminance 0.067405 falls below the dielectric cavity threshold.
    # Full metal must reflect the unattenuated linear base instead.
    const DIELECTRIC_VISIBILITY := 0.656491
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 0.001,0.001]).to_byte_array()
    var point := PackedFloat32Array([0,0,0,0, 64,64,64,0]).to_byte_array()
    var alpha := pow(128.0/255.0, 2)
    var offset := (32 * size.x + 32) * 8
    for i in 3:
        # Move the eye and light together, keeping exact normal incidence.
        var y := (i - 1) * 6.0
        camera.encode_float(4, y)
        point.encode_float(4, y)
        if not scene.cast_frame(1, i + 1, camera, PackedByteArray(), point, Vector3.ZERO,
                Vector2(0.5,0.5), Vector2(0.5,32)): return "direct_" + scene.last_error
        var diffuse_data := rd.texture_get_data(scene.diffuse, 0)
        var specular_data := rd.texture_get_data(scene.specular, 0)
        var normal_data := rd.texture_get_data(scene.normals, 0)
        var light := rd.texture_get_data(scene.radiance, 0)
        for data: PackedByteArray in [diffuse_data, specular_data, normal_data, light]:
            if data.size() != size.x * size.y * 8: return "readback"
        var rough := normal_data.decode_half(offset + 6)
        if not is_finite(rough) or absf(rough - alpha) > 0.001: return "roughness"
        if diffuse_data.decode_half(offset + 6) != (1.0 if i == 0 else 0.0): return "filter"
        for channel in 3:
            var m := 0.5 * i
            var f0 := lerpf(0.04, BASE[channel], m)
            var spec := lerpf(DIELECTRIC_VISIBILITY, 1.0, m) * f0
            var albedo := (1.0 - f0) * (1.0 - m) * BASE[channel]
            var irradiance := 64.0 / pow(8.0 - 1.0/64.0, 2)
            var expected := irradiance * (albedo + spec / (4.0 * alpha * alpha)) / PI
            var p := offset + 2 * channel
            var d := diffuse_data.decode_half(p)
            var s := specular_data.decode_half(p)
            var e := light.decode_half(p)
            if (not is_finite(d) or not is_finite(s) or not is_finite(e)
                    or absf(d - albedo) > 0.001 or absf(s - spec) > 0.001 or absf(e - expected) > 0.001):
                return "direct_%d_%d_%s" % [i, channel, Vector3(d,s,e)]
    # All rays now hit the pure metal. With reflections off no diffuse
    # continuation may survive. GI must not change the glossy draw or PDF.
    if not scene.cast_frame(1, 4, camera, PackedByteArray(), PackedByteArray(), Vector3.ONE,
            Vector2(0.5,0.5), Vector2(0.5,32)): return "sky_" + scene.last_error
    var sky := rd.texture_get_data(scene.radiance, 0)
    if sky.size() != size.x * size.y * 8: return "sky_readback"
    var total := Vector3.ZERO
    for p in range(0, sky.size(), 8):
        total += Vector3(sky.decode_half(p), sky.decode_half(p+2), sky.decode_half(p+4))
    if not total.is_finite(): return "sky_nonfinite"
    means.append(total / (size.x * size.y))
    return ""

static func _check_response(probe, size: Vector2i, atlas, tex: RID, pair: Array,
        center_light: Array[float]) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    if not scene.start(1, size, atlas.world, 0, atlas.materials, tex, atlas.uv, 1):
        return "start_" + scene.last_error
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    var point := PackedFloat32Array([0,0,0,0, 64,64,64,0]).to_byte_array()
    if not scene.cast_frame(1, 1, camera, PackedByteArray(), point, Vector3.ZERO,
            Vector2(0.5,0.5), Vector2(0.5,32)): return "cast_" + scene.last_error
    var guide := rd.texture_get_data(scene.normals, 0)
    var color := rd.texture_get_data(scene.diffuse, 0)
    var light := rd.texture_get_data(scene.radiance, 0)
    if guide.size() != 64*64*8 or color.size() != guide.size() or light.size() != guide.size():
        return "readback"
    if pair.size() == 4:
        # Texel centers across two periods of U and V, including negative UVs.
        for y in [8,24,40,56]:
            for x in [8,24,40,56]:
                var index: int = (1 - (x >> 4) % 2) + 2 * (1 - (y >> 4) % 2)
                var value: float = pair[index] / 255.0
                var observed := guide.decode_half((64*y+x)*8 + 6)
                if not is_finite(observed) or absf(observed - value*value) > 0.001:
                    return "repeat_%d_%d_%f" % [x,y,observed]
        return ""
    for x in [4,16,24,32,40,48,60]:
        # Screen right points along negative Y. Vertex U increases along +Y.
        var mix_weight := clampf((48.0 - x) / 32.0, 0.0, 1.0)
        var r := 0.7 if pair.is_empty() else lerpf(pair[0],pair[1],mix_weight) / 255.0
        var offset: int = (32*64+x)*8
        var alpha := guide.decode_half(offset + 6)
        var diffuse_red := color.decode_half(offset)
        if not is_finite(alpha) or absf(alpha - r*r) > 0.001:
            return "guide_%s_%d_%f" % [pair,x,alpha]
        if not is_finite(diffuse_red) or absf(diffuse_red - 0.207226) > 0.001:
            return "color_%d_%f" % [x,diffuse_red]
        if x == 32:
            var energy := light.decode_half(offset)
            if not is_finite(energy): return "finite"
            center_light.append(energy)
    return ""

func generation() -> int: return 1
func frame_id() -> int: return sample_frame
func extent() -> Vector2i: return CONTRAST_SIZE

# A stationary panel reflects a moving stripe. Perfect primary reprojection
# must not preserve the stripe after it leaves. The high triangle bit is
# significant even when two reflected surfaces have the same luminance.
func check_mirror(rd: RenderingDevice, vectors: Motion, target: Resolve) -> String:
    var size := extent()
    var ids := PackedByteArray()
    ids.resize(size.x * size.y * 16)
    var z := Image.create_empty(size.x, size.y, false, Image.FORMAT_RF)
    var pixels := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var velocity := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGH)
    var valid := Image.create_empty(size.x, size.y, false, Image.FORMAT_R8)
    z.fill(Color(8, 0, 0))
    pixels.fill(Color(-1, 0, 0, 0))
    valid.fill(Color.WHITE)
    velocity.fill(Color.BLACK)
    if (rd.texture_update(depth, 0, z.get_data()) != OK
            or rd.texture_update(vectors.previous_depth, 0, z.get_data()) != OK
            or rd.texture_update(vectors.motion, 0, velocity.get_data()) != OK
            or rd.texture_update(vectors.validity, 0, valid.get_data()) != OK
            or rd.texture_update(normals, 0, pixels.get_data()) != OK):
        return "mirror_guides"
    pixels.fill(Color(0, 0, 0, 0))
    if rd.texture_update(diffuse, 0, pixels.get_data()) != OK: return "mirror_diffuse"
    const WALL := (128 << 22) | (1 << 30)
    const ACTOR := WALL | (1 << 21)
    for i in 4:
        var left := 64 + 2 * i
        pixels.fill(Color(0.125, 0, 0))
        for x in range(1, 40, 2):
            pixels.fill_rect(Rect2i(x, 0, 1, size.y), Color(0.375, 0, 0))
        pixels.fill_rect(Rect2i(left, 0, 4, size.y), Color(0, 0.15625, 0))
        pixels.set_pixel(90, 32, Color(0, 0.03716, 0))
        pixels.set_pixel(100, 32, Color(4, 2, 1))
        pixels.set_pixel(110, 32, Color(1, 0, 0))
        pixels.set_pixel(121, 33, Color(2, 0, 0))
        for y in size.y:
            for x in size.x:
                var word := ACTOR if x >= left and x < left + 4 else WALL
                if x == 90 and y == 32: word = (128 << 22) | (2 << 30)
                if x == 100 and y == 32: word = 0 # Untagged emitter
                if x == 110 and y == 32: word = (255 << 22) | (1 << 30) # Texture edge
                if x == 121 and y == 32: word = ACTOR # Block diagonal
                ids.encode_u32((y * size.x + x) * 16 + 12, word)
        if (rd.texture_update(primary, 0, ids) != OK
                or rd.texture_update(radiance, 0, pixels.get_data()) != OK):
            return "mirror_upload"
        sample_frame += 1
        if not target.resolve(generation(), sample_frame, Vector2.ZERO, i == 0 or i == 3):
            return "mirror_dispatch_" + target.last_error
        var history := rd.texture_get_data(target.history_for_check(), 0)
        var output := rd.texture_get_data(target.color, 0)
        if output.size() != size.x * size.y * 8 or history.size() != output.size():
            return "mirror_readback"
        for x in range(1, 123):
            var offset := (32 * size.x + x) * 8
            if history.decode_half(offset + 6) != 1.0: return "mirror_history"
            var expected := pixels.get_pixel(x, 32)
            if x < 39: expected.r = 0.25
            elif x < 42 or x > 120: continue
            for channel in 3:
                var value := output.decode_half(offset + 2 * channel)
                var tolerance := 0.035 if x < 39 else 0.001
                if not is_finite(value) or absf(value - expected[channel]) > tolerance:
                    return "mirror_filter_%d_%d_%d_%f" % [i, x, channel, value]
    print("QR_MIRROR_FILTER_OK frames=4")
    return ""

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
    return _check_wall_history(rd, vectors, target)

# Reuse the flat, rough world guides left by check_pan. A single fresh
# diagonal sample contributes 1/16 after the final quarter-pixel jitter.
func _check_wall_history(rd: RenderingDevice, vectors: Motion, target: Resolve) -> String:
    var size := extent()
    var distance := Image.create_empty(size.x, size.y, false, Image.FORMAT_RF)
    var color := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var velocity := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGH)
    var valid := Image.create_empty(size.x, size.y, false, Image.FORMAT_R8)
    velocity.fill(Color.BLACK)
    for i in 9:
        distance.fill(Color(8, 0, 0))
        # Quarter-pixel jitter on a receding floor. The diagonal history
        # tap exceeds the ordinary depth band and must pass the plane fit.
        for x: int in [32, 64, 96]:
            for y in range(29, 36):
                var offset := float(y - 32) + (0.25 if i == 8 else 0.0)
                distance.fill_rect(Rect2i(x - 3, y, 7, 1), Color(8.0 / (1.0 + 0.012 * offset), 0, 0))
        valid.fill(Color.WHITE)
        color.fill(Color(0.125, 0.125, 0.125))
        if i == 7:
            for x: int in [16, 80, 112, 144]:
                valid.set_pixel(x + 1, 33, Color.BLACK)
            distance.set_pixel(81, 33, Color(7, 0, 0))
            # A shallow diagonal step passes ordinary depth tolerance but
            # cannot establish a slope. Keep its conservative minimum age.
            valid.set_pixel(129, 33, Color.BLACK)
            distance.set_pixel(129, 33, Color(8.01, 0, 0))
            valid.set_pixel(33, 33, Color.BLACK)
            valid.set_pixel(64, 32, Color.BLACK)
            distance.set_pixel(97, 33, Color(7.97, 0, 0))
        elif i == 8:
            color.fill(Color(0.140625, 0.140625, 0.140625))
            velocity.set_pixel(112, 32, Color(0.25, 0, 0))
            color.fill_rect(Rect2i(143, 31, 3, 3), Color.WHITE)
        if (rd.texture_update(depth, 0, distance.get_data()) != OK
                or rd.texture_update(vectors.motion, 0, velocity.get_data()) != OK
                or rd.texture_update(vectors.validity, 0, valid.get_data()) != OK
                or rd.texture_update(radiance, 0, color.get_data()) != OK):
            return "wall_history_upload_%d" % i
        if rd.texture_update(vectors.previous_depth, 0, distance.get_data()) != OK:
            return "floor_history_depth_%d" % i
        sample_frame += 1
        var jitter := Vector2(-0.25, -0.25) if i == 8 else Vector2.ZERO
        if not target.resolve(generation(), sample_frame, jitter, i == 0):
            return "wall_history_dispatch_%d_%s" % [i, target.last_error]
    var history := rd.texture_get_data(target.history_for_check(), 0)
    if history.size() != size.x * size.y * 8: return "wall_history_readback"
    # Mixed ages, uniform control, depth break, camera motion, light change.
    var ages := [1.0 + 128.0 / 23.0, 9.0, 1.0, 2.0, 1.0]
    for k in ages.size():
        var p := (32 * size.x + 16 + 32 * k) * 8
        var expected: float = ages[k]
        var age := history.decode_half(p + 6)
        var value := history.decode_half(p)
        var wanted := 1.0 if k == 4 else 0.125 + 0.015625 / expected
        if (not is_finite(age) or absf(age - expected) > 0.004
                or not is_finite(value) or absf(value - wanted) > 0.0002):
            return "wall_history_%d_age%f_value%f" % [k, age, value]
    # Mixed age, fresh center, off-plane diagonal and a shallow step.
    for x: int in [32, 64, 96, 128]:
        var p := (32 * size.x + x) * 8
        var age := history.decode_half(p + 6)
        var value := history.decode_half(p)
        var expected := 1.0 + 128.0 / 23.0 if x == 32 else (1.0 if x == 96 else 2.0)
        if (not is_finite(age) or absf(age - expected) > 0.004
                or not is_finite(value) or absf(value - (0.125 + 0.015625 / expected)) > 0.0002):
            return "floor_history_%d_age%f_value%f" % [x, age, value]
    print("QR_PATH_FLOOR_HISTORY frames=9 controls=3")
    print("QR_PATH_WALL_HISTORY frames=9 controls=4")
    return ""

# Rotate a narrow moving surface at the edge of a matching wall. Both
# guides pass ordinary depth and material checks. Red fades on the actor
# and green on the wall. Neither may authorize stale light on the other.
static func _rotating_edge(i: int, distance: Image, color: Image, velocity: Image,
        ids: PackedByteArray) -> void:
    var pivot := Vector2(6 + i, 32)
    var area := Rect2i(0, 16, 21, 32)
    var dark := 0.5 if i == 0 else 0.125
    color.fill_rect(area, Color(0.5, dark, 0.125))
    velocity.fill_rect(area, Color.BLACK)
    for y in range(area.position.y, area.end.y):
        for x in range(area.end.x):
            var offset := Vector2(x, y) - pivot
            var point := offset.rotated(-0.125 * i)
            if point.x < -0.5 or point.x > 4.5 or absf(point.y) > 8.5: continue
            var delta := offset.rotated(-0.125) - offset - Vector2.RIGHT
            ids.encode_u32((y * CONTRAST_SIZE.x + x) * 16, 12 + i)
            distance.set_pixel(x, y, Color(7.99, 0, 0))
            color.set_pixel(x, y, Color(dark, 0.5, 0.125))
            velocity.set_pixel(x, y, Color(delta.x, delta.y, 0))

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
        # Repeat the reveal on another moving surface. Triangle indices
        # change every frame. Only the local flow identifies the seam.
        var edge := left + 28
        var actor := Rect2i(edge, 0, 4, size.y)
        distance.fill_rect(actor, Color(7.99, 0, 0))
        color.fill_rect(actor, high)
        velocity.fill_rect(actor, Color(-1, 0, 0))
        var ids := PackedByteArray()
        ids.resize(size.x * size.y * 16)
        ids.fill(0)
        _rotating_edge(i, distance, color, velocity, ids)
        # Two stationary wall patches dim together. Only the lower patch
        # has a second bright tap supporting the first one on frame two.
        for y: int in [8, 56]:
            var patch := Rect2i(10, y - 2, 5, 5)
            velocity.fill_rect(patch, Color.BLACK)
            if i == 0: color.fill_rect(patch, Color(8, 8, 8))
            if i == 1: color.set_pixel(12, y, Color(64, 64, 64))
        if i == 1: color.set_pixel(13, 56, Color(64, 64, 64))
        # Isolated spikes on rough planes in both directions. Neither a
        # depth step nor an actor continuing the slope can support a tap.
        if i == 0:
            for row: int in [6, 14, 22, 44, 56]:
                for dy in range(-1, 2):
                    for dx in range(-1, 2):
                        var slope := dx if row == 14 else dy
                        if row == 22 and dy < 0: slope = 1
                        if row == 44 and dy > 0:
                            ids.encode_u32(((row + dy) * size.x + 25 + dx) * 16, 1)
                        var z := 8.0 / (1.0 + slope / 64.0)
                        distance.set_pixel(25 + dx, row + dy, Color(z, 0, 0))
                color.set_pixel(25, row, Color(64, 32, 16))
            color.set_pixel(25, 57, Color(64, 32, 16))
        var projected := distance.get_data()
        for y in size.y:
            for x in range(left, left + 4):
                ids.encode_u32((y * size.x + x) * 16, 1)
            for x in range(48, 76):
                var part := 2 if x >= edge and x < edge + 4 else 3
                ids.encode_u32((y * size.x + x) * 16, part + 8 * i)
            for x in range(80, 104):
                ids.encode_u32((y * size.x + x) * 16, 4 + x % 2 + 8 * i)
            # Equal motion, different projected depth on opposite sides.
            for x in range(104, 120):
                ids.encode_u32((y * size.x + x) * 16, 6 if x < 112 else 7)
                if x >= 112: projected.encode_float((y * size.x + x) * 4, 8.125)
        color.fill_rect(Rect2i(112, 0, 8, size.y), high)
        # Affine Y shear across distinct moving triangles must still filter.
        for x in range(80, 104):
            velocity.fill_rect(Rect2i(x, 0, 1, size.y), Color(0, 0.5 * (x - 92), 0))
        for x in range(81, 104, 2):
            color.fill_rect(Rect2i(x, 0, 1, size.y), high)
            color.fill_rect(Rect2i(x + 40, 0, 1, size.y), high)
        # In each quadrant, a bright wall texel touches the center only
        # diagonally. Flush actor pixels block X, Y, both or neither side.
        # The center dims on frame two. Only the open control may blend.
        for quadrant: int in 4:
            var y := 8 + 16 * quadrant
            var dx := -1 if (quadrant & 1) == 0 else 1
            var dy := -1 if (quadrant & 2) == 0 else 1
            for mask: int in 4:
                var x := 146 + 4 * mask
                velocity.set_pixel(x, y, Color.BLACK)
                if i == 0: color.set_pixel(x, y, Color(0.5, 0.5, 0.5))
                color.set_pixel(x + dx, y + dy, Color.WHITE)
                if (mask & 1) != 0: ids.encode_u32((y * size.x + x + dx) * 16, 1)
                if (mask & 2) != 0: ids.encode_u32(((y + dy) * size.x + x) * 16, 1)
        if (rd.texture_update(primary, 0, ids) != OK
                or rd.texture_update(depth, 0, distance.get_data()) != OK
                or rd.texture_update(vectors.previous_depth, 0, projected) != OK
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
        if i == 0:
            for row: int in [6, 14, 22, 44, 56]:
                var offset := (row * size.x + 25) * 8
                var expected := 1.25 if row in [6, 14] else 64.0
                for channel in 3:
                    var actual := history.decode_half(offset + channel * 2)
                    if actual != expected / float(1 << channel):
                        return "tilted_spike_%d_%d_%f" % [row, channel, actual]
            print("QR_PATH_TILTED_SPIKE planes=2 controls=3")
        if i == 1:
            for y in range(7, 10):
                for x in range(11, 14):
                    var offset := (y * size.x + x) * 8
                    var expected := 1.25 if x == 12 and y == 8 else low.r
                    if history.decode_half(offset) != expected or history.decode_half(offset + 6) != 1.0:
                        return "firefly_history_%d_%d_%f" % [x, y, history.decode_half(offset)]
            # With two bright taps the neighboring history remains valid,
            # and both lit texels must still blend their full HDR values.
            for y: int in [55, 56]:
                for x: int in [12, 13]:
                    var offset := (y * size.x + x) * 8
                    var expected := 36.0 if y == 56 else 4.0625
                    if history.decode_half(offset) != expected or history.decode_half(offset + 6) != 2.0:
                        return "firefly_support_%d_%d_%f" % [x, y, history.decode_half(offset)]
        for quadrant: int in 4:
            for mask: int in 4:
                var offset := ((8 + 16 * quadrant) * size.x + 146 + 4 * mask) * 8
                var age := i + 1 if mask == 0 else maxi(1, i)
                var expected := 0.125 + 0.375 / age if mask == 0 or i == 0 else 0.125
                var value := history.decode_half(offset)
                if history.decode_half(offset + 6) != age or not is_finite(value) or absf(value - expected) > 0.0002:
                    return "corner_history_%d_%d_%d" % [i, quadrant, mask]
        # The pivot reprojects one pixel left. The wall just beyond the
        # opposite edge has zero motion. Both must re-accumulate on frame 3.
        for channel in 2:
            var x := 6 + i + 5 * channel
            var offset := (32 * size.x + x) * 8
            var value := output.decode_half(offset + 2 * channel)
            var wanted := 0.5 if i == 0 else 0.125
            if (history.decode_half(offset + 6) != (2.0 if i == 2 else 1.0)
                    or history.decode_half(offset + 2 * channel) != wanted
                    or not is_finite(value) or absf(value - wanted) > 0.0002):
                return "rotating_edge_%d_%d" % [i, channel]
        var p := (32 * size.x + left - 1) * 8
        if history.decode_half(p + 6) != 1.0 or history.decode_half(p) != low.r:
            return "reveal_history_%d" % i
        for x in range(left - 4, left + 8):
            var value := output.decode_half((32 * size.x + x) * 8)
            var expected := high.r if x >= left and x < left + 4 else low.r
            if not is_finite(value) or absf(value - expected) > 0.0002:
                return "reveal_leak_%d_%d_%f" % [i, x, value]
        for x: int in [edge - 1, edge, edge + 3, edge + 4, 111, 112]:
            var offset := (32 * size.x + x) * 8
            var expected := color.get_pixel(x, 32).r
            var pixel := output.decode_half(offset)
            if (history.decode_half(offset + 6) != 1.0 or history.decode_half(offset) != expected
                    or not is_finite(pixel) or absf(pixel - expected) > 0.0002):
                return "actor_edge_%d_%d_%f" % [i, x, pixel]
        if history.decode_half((32 * size.x + 92) * 8 + 6) != i + 1:
            return "actor_shear_age_%d" % i
        for x: int in [92, 132]:
            var value := output.decode_half((32 * size.x + x) * 8)
            if not is_finite(value) or absf(value - 0.140625) > 0.001:
                return "reveal_control_%d_%d_%f" % [i, x, value]
    print("QR_PATH_FIREFLY_HISTORY neighbors=8 supported=4")
    print("QR_PATH_CORNER_HISTORY frames=3 blocked=12 controls=4")
    print("QR_PATH_ROTATING_EDGE frames=3 sides=2")
    print("QR_PATH_ACTOR_SEAMS frames=3 motion=4 projection=2 shear=1")
    print("QR_PATH_SPATIAL_REVEAL frames=3 controls=2")
    var issue := _check_wide_floor(rd, target, distance, color)
    if not issue.is_empty(): return issue
    return _check_rotation(rd, vectors, target)

# Identical four-row bands on flat and tilted receivers need the same
# filtering. At right, a single row interrupts the slope with a depth
# break or a flush actor. Neither permits color from across the fence.
func _check_wide_floor(rd: RenderingDevice, target: Resolve, distance: Image, color: Image) -> String:
    var size := extent()
    var ids := PackedByteArray()
    ids.resize(size.x * size.y * 16)
    ids.fill(0)
    for y in size.y:
        var z := 8.0 / (1.0 + (y - 32) / 96.0)
        var v := 0.125 if (y & 4) == 0 else 0.5
        for x in size.x:
            var value := v if x < 64 else (0.125 if y < 32 else 0.5)
            var d := 8.0 if x < 32 else z
            if y == 32 and x >= 64:
                if x < 96: d = 8.125
                elif x < 128: ids.encode_u32((y * size.x + x) * 16, 1)
                else: d = 0.0
            distance.set_pixel(x, y, Color(d, 0, 0))
            color.set_pixel(x, y, Color(value, value, value))
    # Only the (+4,+4) final tap can reach these patches from row 9.
    # An actor or step on either flank leaves the diagonal itself clear.
    for x: int in [80, 112, 144]:
        color.fill_rect(Rect2i(x + 5, 14, 3, 3), Color(0.5, 0.5, 0.5))
    ids.encode_u32((12 * size.x + 114) * 16, 1)
    distance.set_pixel(147, 11, Color(8, 0, 0))
    if (rd.texture_update(primary, 0, ids) != OK
            or rd.texture_update(depth, 0, distance.get_data()) != OK
            or rd.texture_update(radiance, 0, color.get_data()) != OK):
        return "wide_floor_upload"
    sample_frame += 1
    if not target.resolve(generation(), sample_frame, Vector2.ZERO, true): return "wide_floor_dispatch"
    var output := rd.texture_get_data(target.color, 0)
    if output.size() != size.x * size.y * 8: return "wide_floor_readback"
    for y in range(24, 40):
        var start := y * size.x
        var flat := output.decode_half((start + 16) * 8)
        var tilted := output.decode_half((start + 48) * 8)
        if not is_finite(flat) or flat <= 0.2 or flat >= 0.425 or tilted != flat:
            return "wide_floor_%d_%f_%f" % [y, flat, tilted]
        for x: int in [80, 112, 144]:
            var value := output.decode_half((start + x) * 8)
            if y != 32 and value != (0.125 if y < 32 else 0.5):
                return "wide_fence_%d_%d_%f" % [x, y, value]
    for x: int in [80, 112, 144]:
        var v := output.decode_half((9 * size.x + x) * 8)
        if not is_finite(v) or (v <= 0.125 if x == 80 else v != 0.125):
            return "diagonal_flank_%d_%f" % [x, v]
    print("QR_PATH_WIDE_FLOOR rows=16 fences=3 flanks=2")
    return ""

# Isolate lighting lag at a stationary pickup pivot. Adjacent normals
# all pass the ordinary 0.95 gate, even for the 64 ms sample. Stop after
# eight frames to verify accumulation resumes on the new orientation.
func _check_rotation(rd: RenderingDevice, vectors: Motion, target: Resolve) -> String:
    var size := extent()
    var ids := PackedByteArray()
    ids.resize(size.x * size.y * 16)
    ids.fill(0)
    for y in size.y:
        for x in range(32, size.x):
            ids.encode_u32((y * size.x + x) * 16, x >> 5)
    var z := Image.create_empty(size.x, size.y, false, Image.FORMAT_RF)
    z.fill(Color(8, 0, 0))
    var velocity := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGH)
    velocity.fill(Color.BLACK)
    velocity.fill_rect(Rect2i(32, 0, 32, size.y), Color(0.25, 0, 0))
    # Reuse the valid motion mask and constant diffuse from check_reveal.
    if (rd.texture_update(primary, 0, ids) != OK or rd.texture_update(depth, 0, z.get_data()) != OK
            or rd.texture_update(vectors.previous_depth, 0, z.get_data()) != OK
            or rd.texture_update(vectors.motion, 0, velocity.get_data()) != OK):
        return "rotation_guides"
    var guide := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var light := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    # World, translating actor and three turns at one revolution per 2048 ms.
    var steps := [0, 0, 16, 32, 64]
    var limits := [16, 16, 7, 4, 2]
    var expected := PackedFloat64Array([0.5, 0.5, 0.5, 0.5, 0.5])
    for i in 10:
        for k in steps.size():
            var rect := Rect2i(k * 32, 0, 32, size.y)
            var theta := float(steps[k]) * mini(i, 7) * TAU / 2048.0
            guide.fill_rect(rect, Color(cos(theta), sin(theta), 0, 0.5))
            # Small directional change within the variance box at each step.
            var value := 0.5 - 0.125 * sin(theta)
            light.fill_rect(rect, Color(value, 0.25, 0.25))
            var age := mini(i + 1, limits[k] + maxi(0, i - 7))
            expected[k] += (value - expected[k]) / age
        if (rd.texture_update(normals, 0, guide.get_data()) != OK
                or rd.texture_update(radiance, 0, light.get_data()) != OK):
            return "rotation_upload"
        sample_frame += 1
        if not target.resolve(generation(), sample_frame, Vector2.ZERO, i == 0):
            return "rotation_dispatch_%d" % i
        var history := rd.texture_get_data(target.history_for_check(), 0)
        var output := rd.texture_get_data(target.color, 0)
        if history.size() != size.x * size.y * 8 or output.size() != history.size():
            return "rotation_readback"
        for k in steps.size():
            var p := (32 * size.x + 16 + k * 32) * 8
            var age := history.decode_half(p + 6)
            var accumulated := history.decode_half(p)
            var resolved := output.decode_half(p)
            if (age != mini(i + 1, limits[k] + maxi(0, i - 7))
                    or not is_finite(accumulated) or absf(accumulated - expected[k]) > 0.002
                    or not is_finite(resolved) or absf(resolved - expected[k]) > 0.002):
                return "rotation_%d_%d_age%f_temporal%f_output%f" % [i, k, age, accumulated, resolved]
    print("QR_PATH_TURN_HISTORY frames=10 rates=3 controls=2")
    return _check_wide_texture(rd, target, guide, light)

# Reuse the flat, rough world and translating actor in the first two
# columns of the rotation probe. Horizontal motion leaves the rows intact.
# Red carries correlated lighting noise or a strong HDR edge. In the
# second strip bright blue is constant after diffuse compensation and
# can mask the red edge in a shared color gate. Green stays evenly lit.
func _check_wide_texture(rd: RenderingDevice, target: Resolve, guide: Image, light: Image) -> String:
    var size := extent()
    for y in size.y:
        var width := 2 if y < 16 else 4
        var high := (y & width) == 0
        var a := 0.16 if high else 0.09
        var row := Rect2i(0, y, size.x, 1)
        guide.fill_rect(row, Color(a, a, a))
        var red := 0.208 if high else 0.063
        if (y & 16) != 0: red = 8.0 if high else 0.01
        var blue := 400.0 * (a + 0.01) if y >= 16 and y < 32 else a
        light.fill_rect(row, Color(red, a, blue))
    if (rd.texture_update(diffuse, 0, guide.get_data()) != OK
            or rd.texture_update(radiance, 0, light.get_data()) != OK):
        return "wide_texture_upload"
    for age in range(1, 5):
        sample_frame += 1
        if not target.resolve(generation(), sample_frame, Vector2.ZERO, age == 1):
            return "wide_texture_dispatch_%d" % age
        var history := rd.texture_get_data(target.history_for_check(), 0)
        var output := rd.texture_get_data(target.color, 0)
        if history.size() != size.x * size.y * 8 or output.size() != history.size():
            return "wide_texture_readback"
        for x: int in [16, 48]:
            for y: int in [8, 24, 40, 56]:
                var hdr := y == 24 or y == 56
                var p := ((y - 1) * size.x + x) * 8
                var q := p + size.x * 8
                var before := Vector2(history.decode_half(p), history.decode_half(q))
                var expected := Vector2(0.01, 8.0) if hdr else Vector2(0.063, 0.208)
                if (history.decode_half(p + 6) != age or history.decode_half(q + 6) != age
                        or not before.is_finite() or absf(before.x - expected.x) > 0.001
                        or absf(before.y - expected.y) > (1.0 / 256.0 if hdr else 0.001)):
                    return "wide_texture_input_%d_%d_%d" % [age, x, y]
                if y == 24:
                    var blue := Vector2(history.decode_half(p + 4), history.decode_half(q + 4))
                    if not blue.is_finite() or blue.distance_to(Vector2(40, 68)) > 0.1:
                        return "wide_texture_blue_%d_%d" % [age, x]
                # Normalize by the same diffuse floor as the transport.
                var low := output.decode_half(p) / 0.10
                var high := output.decode_half(q) / 0.17
                var gap := high - low
                var mean := (high + low) * 0.5
                var green := Vector2(output.decode_half(p + 2), output.decode_half(q + 2))
                var preserved := gap >= 0.27 and gap <= 0.42
                if x == 16 and age <= 2: preserved = absf(gap) <= 0.12
                if x == 16 and age == 3: preserved = gap >= 0.15 and gap <= 0.30
                if hdr: preserved = gap >= 25.0 and gap <= 47.0
                if hdr and x == 16:
                    # The actor shares the ordinary color penalty and first
                    # pass. Bound extra leakage on each side independently.
                    var actor_low := output.decode_half(p + 32 * 8) / 0.10
                    var actor_high := output.decode_half(q + 32 * 8) / 0.17
                    if absf(low - actor_low) > 2.0 or absf(high - actor_high) > 2.0:
                        return "wide_texture_leak_%d_%d_%f_%f" % [age, y, low - actor_low, high - actor_high]
                var report := "age=%d x=%d y=%d gap=%.6f mean=%.6f green=%s" % [age, x, y, gap, mean, green]
                print("QR_PATH_WIDE_TEXTURE ", report)
                if (not preserved or (not hdr and absf(mean - 0.927) > 0.02) or not green.is_finite()
                        or absf(green.x - 0.09) > 0.005 or absf(green.y - 0.16) > 0.005):
                    return "wide_texture_" + report
    return ""

# Pass reconstructed red over a moving green column, adjacent to a blue
# foreground at another depth. Rebuild the jittered hit, including one
# stable moving control whose valid vector should retain reconstruction.
static func check_pickup(probe: SceneTree) -> String:
    for frame in 4:
        var issue := _pickup_frame(probe, frame)
        if not issue.is_empty(): return "pickup_%d_%s" % [frame, issue]
    for frame in 8:
        var issue := _native_pickup(probe, frame)
        if not issue.is_empty(): return "native_pickup_%d_%s" % [frame, issue]
    for frame in 8:
        var issue := _native_pickup(probe, frame, true)
        if not issue.is_empty(): return "identity_pickup_%d_%s" % [frame, issue]
    print("QR_PATH_IDENTITY_PICKUP frames=8")
    print("QR_PATH_NATIVE_PICKUP frames=8")
    print("QR_PATH_PICKUP_CORNERS cases=7 directions=2 shading=2")
    print("QR_PATH_PICKUP_STEP frames=8 shading=2")
    print("QR_PATH_PICKUP moving=4 controls=3")
    return ""

# Put a red diagonal next to green moving faces. Block the horizontal
# side by class, the vertical side by shading, then both by depth or
# class. Keep a single thin triangle and an open corner as controls.
# Finally block just one side with a step inside the normal depth band.
static func _pickup_corners(hdr: Image, z: Image, device: Image, ids: PackedByteArray,
        dx: int, identity: bool) -> void:
    for k in 7:
        var center := Vector2i(16, 4 + 4 * k)
        for i in 4:
            var q := center + Vector2i(dx * (i & 1), i >> 1)
            var side := i == 1 or i == 2
            var world := (k == 0 and i == 1) or (k in [3, 4] and side)
            var other := k == 1 and i == 2
            var far := k == 2 and side
            var step_side := k == 6 and i == 1
            var blocked := world or other or far or step_side
            var p := (q.y * 64 + q.x) * 16
            var face := 8 if i == 0 or (i == 3 and k == 4) else 8 + i
            ids.encode_u32(p, 0 if world else face)
            ids.encode_u32(p + 12, int(identity != other))
            hdr.set_pixelv(q, Color.BLUE if blocked else (Color.RED if i == 3 else Color.GREEN))
            var d := 4.015 if step_side else (8.0 if far else 4.0)
            z.set_pixelv(q, Color(d, 0, 0))
            device.set_pixelv(q, Color(1.0 - 1.0 / d, 0, 0))

# Put a one-pixel moving column against a blue wall. Two adjacent triangles
# within the column must still interpolate, even when flush with the wall.
# Repeat with an unlit foreground and an unlit model twice as far away.
# Both have moving IDs, so neither the class nor the identity bit separates them.
static func _native_pickup(probe, frame: int, identity := false) -> String:
    var rd: RenderingDevice = probe.rd
    # 32 and 40 both map to a 64-pixel framebuffer. Make the horizontal
    # sample land on an integer and the vertical one 1/4 past a texel center.
    var side := 64 if frame < 4 else (32 if frame < 6 else 40)
    var x := 28 + frame if frame < 4 else (side >> 1)
    var scale := side / 64.0
    var jitter := Vector2([-0.375, 0.375, -0.5, 0.5][frame % 4], 0.25)
    if frame >= 4: jitter = Vector2((-0.5 if frame % 2 == 0 else 0.5) * scale, 0.75 - 0.5 * scale)
    var hdr := Image.create_empty(side, side, false, Image.FORMAT_RGBAH)
    var z := Image.create_empty(side, side, false, Image.FORMAT_RF)
    var device := Image.create_empty(side, side, false, Image.FORMAT_RF)
    var ids := PackedByteArray()
    ids.resize(side * side * 16)
    ids.fill(0)
    hdr.fill(Color.BLUE)
    z.fill(Color(8, 0, 0))
    device.fill(Color(0.875, 0, 0))
    if identity:
        for i in side * side:
            ids.encode_u32(i * 16, 7)
            ids.encode_u32(i * 16 + 12, 1)
    for y in side:
        ids.encode_u32((y * side + x) * 16, 5 + y % 2)
        hdr.set_pixel(x, y, Color.GREEN if y % 2 == 0 else Color.RED)
        if identity or frame < 2:
            z.set_pixel(x, y, Color(4, 0, 0))
            device.set_pixel(x, y, Color(0.75, 0, 0))
    if frame < 2: _pickup_corners(hdr, z, device, ids, -1 if frame == 0 else 1, identity)
    # Two moving faces at 8 and 8.03. A bright blue sample leaking onto
    # green would retain the green face's depth. Check both directions.
    var row := (3 * side) >> 2
    for y in range(row - 1, row + 2):
        for col in side:
            var left := col < (side >> 1)
            var d := 8.0 if left else 8.03
            ids.encode_u32((y * side + col) * 16, 8 if left else 9)
            hdr.set_pixel(col, y, Color.GREEN if left else Color.BLUE)
            z.set_pixel(col, y, Color(d, 0, 0))
            device.set_pixel(col, y, Color(1.0 - 1.0 / d, 0, 0))
    var inputs: Array[RID] = probe._present_images(hdr, z, device, ids, hdr if identity else null)
    var issue: String = probe._present_draw(inputs, jitter, 5) if RID() not in inputs else "inputs"
    if issue.is_empty():
        var rgb := rd.texture_get_data(probe.attachments[0], 0)
        var depth_map := rd.texture_get_data(probe.attachments[1], 0)
        if rgb.size() != 16384 or depth_map.size() != 16384:
            issue = "readback"
        else:
            for col in 64:
                var pickup := floori((col + 0.5) * scale + jitter.x) == x
                var p := (32 * 64 + col) * 4
                var mixed := rgb[p] > 0 and rgb[p+1] > rgb[p] and rgb[p+2] == 0
                var wall := rgb[p] == 0 and rgb[p+1] == 0 and rgb[p+2] > 0
                if (not (mixed if pickup else wall) or rgb[p+3] != 255
                        or depth_map.decode_float(p) != (4.0 if pickup and (identity or frame < 2) else 8.0)):
                    issue = "column_%d" % col
                    break
                var left := (col + 0.5) * scale + jitter.x < (side >> 1)
                var step_pixel := (48 * 64 + col) * 4
                var channel := 1 if left else 2
                if (rgb[step_pixel + channel] == 0 or rgb[step_pixel + 3 - channel] != 0
                        or absf(depth_map.decode_float(step_pixel) - (8.0 if left else 8.03)) > 0.00001):
                    issue = "step_%d" % col
                    break
            if frame < 2 and issue.is_empty():
                for k in 7:
                    var p := ((4 + 4 * k) * 64 + 16) * 4
                    if ((rgb[p] > 0) != (k in [4, 5]) or rgb[p+1] <= rgb[p] or rgb[p+2] != 0
                            or rgb[p+3] != 255 or depth_map.decode_float(p) != 4.0):
                        issue = "corner_%d" % k
                        break
    probe.presenter.close()
    for rid in inputs:
        if rid.is_valid(): rd.free_rid(rid)
    return issue

static func _pickup_frame(probe, frame: int) -> String:
    var rd: RenderingDevice = probe.rd
    var x := 10 + frame
    var jitter := Vector2([-0.375, 0.375, -0.25, 0.25][frame], 0.25)
    var output := Image.create_empty(64, 64, false, Image.FORMAT_RGBAH)
    var z := Image.create_empty(32, 32, false, Image.FORMAT_RF)
    var device := Image.create_empty(32, 32, false, Image.FORMAT_RF)
    var clean := Image.create_empty(32, 32, false, Image.FORMAT_RGBAH)
    var valid := Image.create_empty(32, 32, false, Image.FORMAT_R8)
    var ids := PackedByteArray()
    ids.resize(32 * 32 * 16)
    ids.fill(0)
    output.fill(Color.RED)
    clean.fill(Color.BLUE)
    z.fill(Color(8, 0, 0))
    device.fill(Color(0.875, 0, 0))
    valid.fill(Color.BLACK)
    for y in 32:
        for i: int in [x, x+1, 24]:
            ids.encode_u32((y * 32 + i) * 16, 5 + frame)
        z.set_pixel(x, y, Color(4, 0, 0))
        device.set_pixel(x, y, Color(0.75, 0, 0))
        clean.set_pixel(x, y, Color.GREEN)
        valid.set_pixel(24, y, Color.WHITE)
    var images: Array[RID] = probe._present_images(output, z, device, ids)
    images.append(probe._contrast_input(clean, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT))
    images.append(probe._contrast_input(valid, RenderingDevice.DATA_FORMAT_R8_UNORM))
    var issue := "inputs"
    if RID() not in images:
        issue = probe._present_draw(images, jitter)
    if issue.is_empty():
        var pixels := rd.texture_get_data(probe.attachments[0], 0)
        var depth_map := rd.texture_get_data(probe.attachments[1], 0)
        if pixels.size() != 16384 or depth_map.size() != 16384:
            issue = "readback"
        else:
            for column in 64:
                var pos := floori((column + 0.5) * 0.5 + jitter.x)
                var c := 1 if pos == x else (2 if pos == x+1 else 0)
                var offset := (32 * 64 + column) * 4
                if (pixels[offset+c] < 32 or pixels[offset+(c+1)%3] != 0
                        or pixels[offset+(c+2)%3] != 0 or pixels[offset+3] != 255
                        or depth_map.decode_float(offset) != (4.0 if pos == x else 8.0)):
                    issue = "coverage_%d" % column
                    break
    probe.presenter.close()
    for rid in images:
        if rid.is_valid(): rd.free_rid(rid)
    return issue

# The first miss can remain visible where the sky triangles end. Preserve
# the wall there, even at exact texel centers and with poisoned sky color.
static func _opaque_edge(probe, route: String, phase: int) -> String:
    var rd: RenderingDevice = probe.rd
    var side := 64 if route == "native" else 32
    var shift := Vector2(Vector4(-0.375, -0.25, 0.0, 0.375)[phase], 0.25)
    if route == "raw": shift = Vector2.ZERO
    var edge := (side >> 1) + phase - 2
    var z := Image.create_empty(side, side, false, Image.FORMAT_RF)
    var device := Image.create_empty(side, side, false, Image.FORMAT_RF)
    var source := Image.create_empty(side, side, false, Image.FORMAT_RGBAH)
    var ids := PackedByteArray()
    ids.resize(side * side * 16)
    ids.fill(0)
    z.fill(Color.BLACK)
    device.fill(Color.WHITE)
    source.fill(Color.BLACK)
    var wall := Rect2i(0, 0, edge, side)
    source.fill_rect(wall, Color.RED)
    z.fill_rect(wall, Color(8, 0, 0))
    for y in side:
        for x in range(edge, side):
            ids.encode_u32((y * side + x) * 16, 0xffffffff)
    var first_miss := ceili((edge - shift.x) * 64.0 / side - 0.5)
    var hdr := source
    if route in ["sr", "rr"]:
        hdr = Image.create_empty(64, 64, false, Image.FORMAT_RGBAH)
        hdr.fill(Color.WHITE)
        hdr.fill_rect(Rect2i(0, 0, first_miss, 64), Color.RED)
        if route == "rr": source.fill_rect(wall, Color.BLUE)
    var inputs: Array[RID] = probe._present_images(hdr, z, device, ids, source)
    var owned := inputs.duplicate()
    if route == "raw": inputs[0] = inputs[4]
    if route == "sr":
        var valid := Image.create_empty(side, side, false, Image.FORMAT_R8)
        valid.fill(Color.WHITE)
        inputs.append(inputs[4])
        inputs[4] = probe._contrast_input(source, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT)
        inputs.append(probe._contrast_input(valid, RenderingDevice.DATA_FORMAT_R8_UNORM))
        owned.append_array([inputs[4], inputs[6]])
    var issue: String = probe._present_draw(inputs, shift, 5, true) if RID() not in inputs else "inputs"
    if issue.is_empty():
        var rgb := rd.texture_get_data(probe.attachments[0], 0)
        var depth := rd.texture_get_data(probe.attachments[2], 0)
        if rgb.size() != 16384 or depth.size() != 16384:
            issue = "readback"
        else:
            for column in 64:
                var offset := (32 * 64 + column) * 4
                var miss := floori((column + 0.5) * side / 64.0 + shift.x) >= edge
                var red := rgb[offset] > 0 and rgb[offset + 1] == 0 and rgb[offset + 2] == 0
                var gap := column == first_miss and route != "raw"
                if (miss != (depth.decode_float(offset) == 1.0) or rgb[offset + 3] != 255
                        or ((not miss or gap) and not red)
                        or (miss and route == "raw" and (rgb[offset] | rgb[offset+1] | rgb[offset+2]) != 0)):
                    issue = "column_%d" % column
                    break
    probe.presenter.release_inputs()
    for rid in owned:
        if rid.is_valid(): rd.free_rid(rid)
    return issue

# Two occlusions, a slope and a flat control share the same color seam.
# The second occlusion continues the foreground slope for just one tap.
static func _wall_edge(probe, side: int, shift: float, moving: bool) -> String:
    var rd: RenderingDevice = probe.rd
    var hdr := Image.create_empty(side, side, false, Image.FORMAT_RGBAH)
    var z := Image.create_empty(side, side, false, Image.FORMAT_RF)
    var device := Image.create_empty(side, side, false, Image.FORMAT_RF)
    var ids := PackedByteArray()
    ids.resize(side * side * 16)
    ids.fill(0)
    for y in side:
        for x in side:
            var left := x < (side >> 1)
            var d := 8.0
            if y < side / 4.0:
                d = 8.0 if left else 16.0
            elif y < side / 2.0:
                d = 16.0 / 3.0 if x < (side >> 1) - 1 else (8.0 if left else 16.0)
            elif y < side * 0.75:
                d = 8.0 / (1.0 + 0.05 * clampi(x - (side >> 1), -8, 8))
            ids.encode_u32((y * side + x) * 16, (5 if moving else 0) + int(left))
            hdr.set_pixel(x, y, Color.BLUE if left else Color.RED)
            z.set_pixel(x, y, Color(d, 0, 0))
            device.set_pixel(x, y, Color(1.0 - 1.0 / d, 0, 0))
    var inputs: Array[RID] = probe._present_images(hdr, z, device, ids)
    var jitter := Vector2(shift, 0.25)
    var issue: String = probe._present_draw(inputs, jitter, 5) if RID() not in inputs else "inputs"
    if issue.is_empty():
        var rgb := rd.texture_get_data(probe.attachments[0], 0)
        var blended := false
        if rgb.size() != 16384:
            issue = "readback"
        else:
            for col in range(28, 36):
                var left := (col + 0.5) * side / 64.0 + shift < side * 0.5
                var channel := 2 if left else 0
                for row: int in [8, 24]:
                    var step := (row * 64 + col) * 4
                    if rgb[step + channel] < 32 or rgb[step + 2 - channel] != 0:
                        issue = "bleed_%d_%d" % [col, row]
                        break
                if not issue.is_empty(): break
                var p := (40 * 64 + col) * 4
                var flat := (56 * 64 + col) * 4
                blended = blended or (rgb[flat] > 0 and rgb[flat + 2] > 0)
                if absi(rgb[p] - rgb[flat]) > 1 or absi(rgb[p+2] - rgb[flat+2]) > 1:
                    issue = "slope_%d" % col
                    break
            if not blended and issue.is_empty(): issue = "flat"
    probe.presenter.release_inputs()
    for rid in inputs:
        if rid.is_valid(): rd.free_rid(rid)
    return issue

# Trace a light behind the eye, then the environment. Deliberately wrong
# vertex normals must not rotate a planar reflection or its RR guide.
static func check_planar(probe, camera: PackedByteArray) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    var atlas: RID = probe.atlas
    var size: Vector2i = scene.extent()
    var mirror := PackedFloat32Array([1,1,1,0, 0,0,0,0, 0,0,0,0]).to_byte_array()
    mirror.encode_u32(40, PLANAR_MIRROR | 1)
    mirror.encode_u32(44, 1)
    var panel: PackedByteArray = probe._quad(8, 0, 3)
    for p in range(0, panel.size(), VERTEX_BYTES):
        panel.encode_float(p + 28, -0.8)
        panel.encode_float(p + 32, 0.6)
    var light: PackedByteArray = probe._quad(-1, 0, 2)
    for p in range(0, light.size(), VERTEX_BYTES): light.encode_u32(p + 20, 1)
    var lamp := mirror.duplicate()
    lamp.encode_u32(40, 1)
    lamp.encode_float(20, 4.0)
    lamp.encode_float(28, 0.7)
    var center := 32 * size.x + 32
    for target in [true, false]:
        scene.close()
        if scene.last_error == "release_hit_range": return scene.last_error
        var world := panel.duplicate()
        var table := mirror.duplicate()
        if target:
            world.append_array(light)
            table.append_array(lamp)
        if not scene.start(16, size, world, 0, table, atlas, PackedByteArray(), 1 if target else 4):
            return "start_" + scene.last_error
        for frame in range(1, 4):
            var skip := frame == 2
            if not scene.cast_frame(16, frame, camera, PackedByteArray(), PackedByteArray(),
                    Vector3(2,0,0), Vector2(0.5,0.5), Vector2(1,32), 0, false, 0, false, true, skip):
                return "cast_" + scene.last_error
            var ids := rd.texture_get_data(scene.primary, 0)
            if ids.size() != size.x * size.y * 16 or ids.decode_u32(center * 16 + 12) != 0:
                return "nonfilterable"
            var expected := [0,4,0] if target else [2,0,0]
            var images := [scene.radiance, scene.diffuse, scene.specular, scene.normals]
            var values := [expected, [0,0,0,0], [1,1,1,1], [-1,0,0,0]]
            for i in images.size():
                var pixels := rd.texture_get_data(images[i], 0)
                if pixels.size() != size.x * size.y * 8: return "readback"
                for j in values[i].size():
                    var value := pixels.decode_half(center * 8 + j * 2)
                    if not is_finite(value) or absf(value - float(values[i][j])) > 0.001:
                        return "guide_%d_%d_%f" % [i, j, value]
            var depth := rd.texture_get_data(scene.depth, 0)
            var spec := rd.texture_get_data(scene.hit_distance, 0)
            if depth.size() != size.x * size.y * 4 or spec.size() != depth.size(): return "distance"
            var length := 9.0 - 1.0 / 64.0 if target and not skip else 0.0
            if (not is_equal_approx(depth.decode_float(center * 4), 8.0)
                    or not is_equal_approx(spec.decode_float(center * 4), length)):
                return "depth_%d" % frame
    # Move a rough object behind the camera. The reflected triangle
    # changes independently of the mirror and of the RR distance option.
    scene.close()
    if scene.last_error == "release_hit_range": return scene.last_error
    lamp.encode_float(20, 0.0)
    var table := mirror.duplicate()
    table.append_array(lamp)
    if not scene.start(16, size, panel, 2, table, atlas, PackedByteArray(), 1):
        return "moving_start_" + scene.last_error
    for frame in range(1, 5):
        var away := frame == 3
        var moving: PackedByteArray = probe._quad(-1, 5 if away else 0, 2)
        for p in range(0, moving.size(), VERTEX_BYTES): moving.encode_u32(p + 20, 1)
        if not scene.cast_frame(16, frame, camera, moving, PackedByteArray(),
                Vector3(2,0,0), Vector2(0.5,0.5), Vector2(1,32), 0, false, 0, false, true, frame == 2):
            return "moving_cast_" + scene.last_error
        var ids := rd.texture_get_data(scene.primary, 0)
        if ids.size() != size.x * size.y * 16: return "moving_ids"
        var word := ids.decode_u32(center * 16 + 12)
        if ids.decode_u32(center * 16) >= 2 or (word & 1) != 0: return "moving_panel"
        if away:
            if word != 0: return "moving_trail"
        elif (word >> 22) != 255 or ((word >> 1) & 0x1fffff) not in [2, 3]:
            return "moving_word_%d_%d" % [frame, word]
    print("QR_PLANAR_MOVING_OK frames=4")
    print("QR_PLANAR_OK frames=6")
    return _check_effects(probe, size, mirror, lamp)

# Put the direct-light receiver and mirror staircase in the same scene.
# Reuse the two white materials and the caller's atlas on the render thread.
static func _check_effects(probe, size: Vector2i, mirror: PackedByteArray, wall: PackedByteArray) -> String:
    var scene = probe.scene
    var sky := wall.duplicate()
    sky.encode_u32(44, 0x80000001)
    var blue := wall.duplicate()
    blue.encode_u32(36, LIGHT_ONLY)
    blue.encode_float(24, 8.0)
    var glossy := wall.duplicate()
    for channel in 3: glossy.encode_float(channel * 4, 0.0)
    glossy.encode_float(28, 0.3)
    var table := wall.duplicate()
    table.append_array(sky)
    table.append_array(blue)
    table.append_array(mirror)
    table.append_array(glossy)
    var world: PackedByteArray = probe._quad(8, 0, 2)
    world.append_array(probe._quad(8, 23.375, 0.5))
    for face: Vector4 in [Vector4(-8,0,3,1), Vector4(-4,0,2,2), Vector4(8,21.5,1.25,4),
            Vector4(8,26,2,3), Vector4(-8,30,2,3), Vector4(8,34,2,3), Vector4(-8,38,2,3)]:
        var mesh: PackedByteArray = probe._quad(face.x, face.y, face.z)
        for p in range(0, mesh.size(), VERTEX_BYTES): mesh.encode_u32(p + 20, int(face.w))
        world.append_array(mesh)
    # One vertex isolates direct lighting. Test both switches together and
    # separately, then raise the global cap to expose longer specular paths.
    const CASES := [Vector3i(1,0,0), Vector3i(1,0,1), Vector3i(1,1,0), Vector3i(1,1,1),
            Vector3i(1,1,2), Vector3i(1,4,4), Vector3i(4,0,1), Vector3i(4,2,0),
            Vector3i(4,3,2), Vector3i(4,4,1)]
    for config: Vector3i in CASES:
        scene.close()
        if scene.last_error == "release_hit_range": return scene.last_error
        if not scene.start(17, size, world, 2, table, probe.atlas, PackedByteArray(),
                config.x, 1, config.y, config.z):
            return "effects_start_%s_%s" % [config, scene.last_error]
        var issue := _reflection_steps(probe, size, config.x, config.y)
        if issue.is_empty() and config.x == 1: issue = _shadow_steps(probe, size, config.z)
        if not issue.is_empty(): return "effects_%s_%s" % [config, issue]
        print("QR_PATH_EFFECTS vertices=", config.x, " reflections=", config.y, " shadows=", config.z)
    print("QR_PATH_EFFECTS_OK cases=", CASES.size())
    var reference := PackedByteArray()
    for samples: int in [0, 1, 2, 4]:
        scene.close()
        if scene.last_error == "release_hit_range": return scene.last_error
        if not scene.start(17, size, world, 2, table, probe.atlas, PackedByteArray(),
                1, 1, 1, 1, 3, samples):
            return "dynamic_start_" + scene.last_error
        var issue := _local_steps(probe, size, samples, reference, false)
        if not issue.is_empty(): return "dynamic_%d_%s" % [samples, issue]
    print("QR_PATH_DYNAMIC_OK budgets=4")
    reference.clear()
    for samples: int in [0, 1, 2, 4]:
        scene.close()
        if scene.last_error == "release_hit_range": return scene.last_error
        if not scene.start(17, size, world, 2, table, probe.atlas, PackedByteArray(),
                1, 1, 1, 1, 3, 1, 1, samples):
            return "direct_start_" + scene.last_error
        var issue := _local_steps(probe, size, samples, reference, true)
        if not issue.is_empty(): return "direct_%d_%s" % [samples, issue]
    print("QR_PATH_DIRECT_OK budgets=4")
    return _emissive_steps(probe, size, mirror, wall, blue)

# Duplicate each panel behind the receiver. Both the ordinary red draw and
# the additive blue draw then miss with probability 1/2, independently.
static func _emissive_steps(probe, size: Vector2i, mirror: PackedByteArray,
        wall: PackedByteArray, blue: PackedByteArray) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    var red := wall.duplicate()
    red.encode_float(16, 16.0)
    var table := wall.duplicate()
    table.append_array(red)
    table.append_array(blue)
    table.append_array(mirror)
    var world: PackedByteArray = probe._quad(8, 0, 2.1)
    for face: Vector4 in [Vector4(-22,0,8,1), Vector4(16,0,8,1), Vector4(-2,0,8,2),
            Vector4(18,0,8,2), Vector4(8,4,1,3)]:
        var mesh: PackedByteArray = probe._quad(face.x, face.y, face.z)
        for p in range(0, mesh.size(), VERTEX_BYTES): mesh.encode_u32(p + 20, int(face.w))
        world.append_array(mesh)
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 0.25,0.25]).to_byte_array()
    var point := PackedFloat32Array([4,0,0,0, 0,16,0,0]).to_byte_array()
    var count := size.x * size.y
    for samples: int in [0, 1, 2, 4]:
        scene.close()
        if scene.last_error == "release_hit_range": return scene.last_error
        # Off allows a BSDF hit on the far panel. One vertex isolates the
        # direct draws for the other budgets. Vary the gameplay prefix separately.
        var dynamic := 0 if samples == 2 else 1
        if not scene.start(1, size, world, 0, table, probe.atlas, PackedByteArray(),
                2 if samples == 0 else 1, 1, 4, 1, 3, dynamic, samples):
            return "emissive_start_" + scene.last_error
        if not scene.cast_frame(1, 1, camera, PackedByteArray(), point, Vector3.ZERO,
                Vector2.ZERO, Vector2(1,32), 0, false, 1):
            return "emissive_cast_" + scene.last_error
        var hdr := rd.texture_get_data(scene.radiance, 0)
        if hdr.size() != count * 8: return "emissive_readback"
        var mean := Vector2.ZERO
        var misses := Vector2.ZERO
        for pixel in count:
            var p := pixel * 8
            var pair := Vector2(hdr.decode_half(p), hdr.decode_half(p + 4))
            var green := hdr.decode_half(p + 2)
            if not pair.is_finite() or not is_finite(green) or (green > 0) != (dynamic > 0):
                return "emissive_channels_%d" % samples
            if samples == 0 and pair != Vector2.ZERO: return "emissive_leak"
            misses += Vector2(float(pair.x == 0.0), float(pair.y == 0.0))
            mean += pair
        mean /= count
        misses /= count
        print("QR_PATH_EMISSIVE samples=", samples, " mean=", mean, " misses=", misses)
        if samples > 0:
            var expected := Vector2(probe.FAR_LARGE_MEAN, 0.5 * probe.EMITTER_LARGE_MEAN)
            for c in 2:
                if absf(misses[c] - pow(0.5, samples)) > 0.04: return "emissive_budget_%d_%d" % [samples, c]
                if absf(mean[c] / expected[c] - 1.0) > 0.08: return "emissive_weight_%d_%d" % [samples, c]
            continue
        # A camera shifted onto the mirror must still see the far red glow.
        var reflected := camera.duplicate()
        reflected.encode_float(4, 4.0)
        if not scene.cast_frame(1, 2, reflected, PackedByteArray(), PackedByteArray(),
                Vector3.ZERO, Vector2(0.5,0.5), Vector2(1,32)):
            return "emissive_mirror_" + scene.last_error
        hdr = rd.texture_get_data(scene.radiance, 0)
        if hdr.size() != count * 8 or hdr.decode_half((32 * size.x + 32) * 8) != 16.0:
            return "emissive_mirror_glow"
        var issue: String = probe._panel_face(scene, camera, false)
        if not issue.is_empty(): return "emissive_" + issue
    # A large near source gets substantial energy from both direct draws
    # and continuation. Count its light once at every enabled budget.
    world = probe._quad(8, 0, 2.1)
    var panel: PackedByteArray = probe._quad(-2, 0, 8)
    for p in range(0, panel.size(), VERTEX_BYTES): panel.encode_u32(p + 20, 1)
    world.append_array(panel)
    for samples: int in [1, 2, 4]:
        scene.close()
        if scene.last_error == "release_hit_range": return scene.last_error
        if not scene.start(1, size, world, 0, table, probe.atlas, PackedByteArray(),
                2, 1, 4, 1, 3, 1, samples):
            return "emissive_mis_start_" + scene.last_error
        if not scene.cast_frame(1, 1, camera, PackedByteArray(), PackedByteArray(),
                Vector3.ZERO, Vector2.ZERO, Vector2(1,32)):
            return "emissive_mis_cast_" + scene.last_error
        var pixels := rd.texture_get_data(scene.radiance, 0)
        if pixels.size() != count * 8: return "emissive_mis_readback"
        var energy := 0.0
        for pixel in count: energy += pixels.decode_half(pixel * 8)
        energy /= count
        print("QR_PATH_EMISSIVE_MIS samples=", samples, " mean=", energy)
        if not is_finite(energy) or absf(energy / probe.EMITTER_LARGE_MEAN - 1.0) > 0.08:
            return "emissive_mis_weight_%d" % samples
    print("QR_PATH_EMISSIVE_OK budgets=4")
    return ""

# Red comes from a half-covered sphere, then a pair of points. Swap the
# static and gameplay groups. The other group (green) and area emitter
# (blue) must retain their exact samples across all four budgets.
static func _local_steps(probe, size: Vector2i, samples: int, reference: PackedByteArray,
        fixtures: bool) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 0.001,0.001]).to_byte_array()
    var blocker: PackedByteArray = probe._quad(-1, 3, 3)
    var full_red: float = probe.SUN_RED * 144.0 / pow(12.0 - 1.0 / 64.0, 2)
    for count in [1, 2]:
        var lights := PackedFloat32Array([-4,0,0,0.125, 144,0,0,0]).to_byte_array()
        if count == 2:
            lights = PackedFloat32Array([-4,1,0,0, 72,0,0,0, -4,-1,0,0, 72,0,0,0]).to_byte_array()
        var fixed := PackedFloat32Array([4,0,0,0, 0,16,0,0]).to_byte_array()
        lights = fixed + lights if fixtures else lights + fixed
        if not scene.cast_frame(17, count, camera, blocker, lights, Vector3.ZERO,
                Vector2.ZERO, Vector2(1,32), 0, false, 1 if fixtures else count, not fixtures and count == 2):
            return "cast_" + scene.last_error
        var hdr := rd.texture_get_data(scene.radiance, 0)
        if hdr.size() != size.x * size.y * 8: return "readback"
        if samples == 0: reference.append_array(hdr)
        var levels := 0
        var total := 0.0
        var squares := 0.0
        var lit_blue := 0
        # The gameplay pair has unit lateral offsets and bounded falloff.
        # The narrow view keeps its angular correction within two percent.
        var scale: float = full_red if count == 1 or fixtures else probe.SUN_RED * 144.0 / (pow(12.0 - 1.0 / 64.0, 2) + 1.0 + 72.0)
        for pixel in size.x * size.y:
            var p := pixel * 8
            var red := hdr.decode_half(p)
            var green := hdr.decode_half(p + 2)
            if not is_finite(red) or red < 0.0 or not is_finite(green) or green < 0.3: return "energy"
            var blue := hdr.decode_half(p + 4)
            if not is_finite(blue) or blue < 0.0: return "emitter"
            if blue > 0.0: lit_blue += 1
            if hdr.decode_u32(p + 2) != reference.decode_u32((count - 1) * hdr.size() + p + 2):
                return "stream"
            if samples == 0 and red != 0.0: return "disabled"
            if count == 1:
                var draws := red * samples / full_red
                var k := roundi(draws)
                if k < 0 or k > samples or absf(draws - k) > 0.01: return "level"
                levels |= 1 << k
            total += red / scale
            squares += pow(red / scale, 2)
        if lit_blue == 0 or lit_blue == size.x * size.y: return "emitter_mask"
        if count == 1 and levels != (1 << (samples + 1)) - 1: return "levels"
        var fraction := total / (size.x * size.y)
        var variance := squares / (size.x * size.y) - fraction * fraction
        if samples > 0 and absf(variance - 0.25 / samples) > 0.025: return "variance_%f" % variance
        if samples > 0 and absf(fraction - 0.5) > 0.05: return "mean_%f" % fraction
        print("QR_PATH_DIRECT" if fixtures else "QR_PATH_DYNAMIC", " lights=", count,
                " samples=", samples, " fraction=", fraction, " variance=", variance)
    if fixtures:
        var sun := PackedFloat32Array([-1,0,0,0, 1,0,0,0]).to_byte_array()
        sun.encode_u32(28, 1)
        if not scene.cast_frame(17, 3, camera, PackedByteArray(), sun, Vector3.ZERO,
                Vector2.ZERO, Vector2(1,32)): return "sun_" + scene.last_error
        var lit := rd.texture_get_data(scene.radiance, 0)
        if lit.size() != size.x * size.y * 8: return "sun_readback"
        var expected: float = probe.SUN_RED if samples else 0.0
        for pixel in size.x * size.y:
            var r := lit.decode_half(pixel * 8)
            if not is_finite(r) or absf(r - expected) > 0.001: return "sun_energy_%f" % r
    return ""

static func _reflection_steps(probe, size: Vector2i, vertices: int, reflections: int) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    var camera := PackedFloat32Array([0,24,0, 1,0,0, 0,1,0, 0,0,1, 0.5,0.125]).to_byte_array()
    if not scene.cast_frame(17, 1, camera, PackedByteArray(), PackedByteArray(),
            Vector3(2,0,0), Vector2(0.5,0.5), Vector2(1,32)):
        return "reflection_cast_" + scene.last_error
    var hdr := rd.texture_get_data(scene.radiance, 0)
    var z := rd.texture_get_data(scene.depth, 0)
    var ids := rd.texture_get_data(scene.primary, 0)
    var guide := rd.texture_get_data(scene.hit_distance, 0)
    var count := size.x * size.y
    if (hdr.size() != count * 8 or z.size() != count * 4 or ids.size() != count * 16
            or guide.size() != count * 4):
        return "reflection_readback"
    # Column 16 advances four lateral units between panels. Varying the
    # upward slope makes the ray clear their top after 1, 2, 3 or 4 hits.
    const ROWS := [8, 16, 21, 32]
    for i in ROWS.size():
        var pixel: int = ROWS[i] * size.x + 16
        var red := hdr.decode_half(pixel * 8)
        var distance := guide.decode_float(pixel * 4)
        var dz: float = (32 - ROWS[i]) / 256.0
        var length := (16.0 - 1.0 / 64.0) * sqrt(1.0 + 0.25 * 0.25 + dz * dz)
        var expected := 2.0 if i < mini(vertices, reflections) else 0.0
        if reflections == 0: expected = 0.18
        if (not is_finite(red) or absf(red - expected) > 0.001
                or not is_finite(distance) or absf(distance - (length if i > 0 and reflections > 0 else 0.0)) > 0.001
                or not is_equal_approx(z.decode_float(pixel * 4), 8.0)
                or ids.decode_u32(pixel * 16 + 12) != int(reflections == 0)):
            return "reflection_step_%d_%f_%f" % [i + 1, red, distance]
    if vertices == 1: return ""
    # Only the red sky can illuminate these strips in red. A black glossy
    # strip isolates specular transport, the white strip must retain diffuse.
    var hits := 0
    var diffuse_hits := 0
    for y in range(24, 40):
        for x in range(48, 56):
            var value := hdr.decode_half((y * size.x + x) * 8)
            if not is_finite(value) or value < 0: return "glossy_value"
            if value > 0: hits += 1
        var white := hdr.decode_half((y * size.x + 37) * 8)
        if not is_finite(white): return "diffuse_value"
        if white > 0.1: diffuse_hits += 1
    if diffuse_hits < 8 or (hits != 0 if reflections == 0 else hits < 16):
        return "indirect_%d_%d" % [hits, diffuse_hits]
    return ""

static func _shadow_steps(probe, size: Vector2i, samples: int) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 0.001,0.001]).to_byte_array()
    # Red point, green sun through a sky aperture, blue additive emitter.
    # Then give the point a small radius and cover half its apparent disk.
    var lights := PackedFloat32Array([-4,0,0,0, 144,0,0,0, -1,0,0,0, 0,1,0,0]).to_byte_array()
    lights.encode_u32(60, 1)
    var full_red: float = probe.SUN_RED * 144.0 / pow(12.0 - 1.0 / 64.0, 2)
    var levels := 0
    for frame in range(2, 5):
        var moving := PackedByteArray()
        if frame == 3: moving = probe._quad(-1, 0, 3)
        if frame == 4:
            moving = probe._quad(-1, 3, 3)
            lights.encode_float(12, 0.125)
        if not scene.cast_frame(17, frame, camera, moving, lights, Vector3.ZERO,
                Vector2.ZERO, Vector2(1,32)):
            return "shadow_cast_" + scene.last_error
        var hdr := rd.texture_get_data(scene.radiance, 0)
        if hdr.size() != size.x * size.y * 8: return "shadow_readback"
        for pixel in size.x * size.y:
            var p := pixel * 8
            var rgb := Vector3(hdr.decode_half(p), hdr.decode_half(p + 2), hdr.decode_half(p + 4))
            if not rgb.is_finite(): return "shadow_value"
            if frame == 3 and samples > 0:
                if rgb != Vector3.ZERO: return "shadow_blocked_%s" % rgb
            elif frame != 4 or samples == 0:
                if (absf(rgb.x - full_red) > 0.001 or absf(rgb.y - probe.SUN_RED) > 0.001
                        or rgb.z < 0.20 or rgb.z > 0.30):
                    return "shadow_lit_%d_%s" % [frame, rgb]
            else:
                # The narrow cone keeps angular falloff below the half-float
                # tolerance. Each visible draw adds one equal red increment.
                var draws := rgb.x * samples / full_red
                var k := roundi(draws)
                if k < 0 or k > samples or absf(draws - k) > 0.01:
                    return "shadow_level_%f" % draws
                levels |= 1 << k
    if samples > 0 and levels != (1 << (samples + 1)) - 1:
        return "shadow_levels_%d" % levels
    return ""

# Use the scrolling probe's red/white tile without a transform. The same
# center ray tests a point shadow looking forward and depth looking back.
static func check_inverse_cutout(probe, camera: PackedByteArray, reverse: PackedByteArray) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    var atlas: RID = probe.atlas
    var size: Vector2i = scene.extent()
    scene.close()
    if scene.last_error == "release_hit_range": return scene.last_error
    var table := PackedFloat32Array([1,1,1,0, 0,0,0,0.7, 0,0,0,0]).to_byte_array()
    table.encode_u32(40, 1)
    table.encode_u32(44, 1)
    var mask := table.duplicate()
    mask.encode_u32(32, 1)
    mask.encode_u32(40, 2)
    for cutoff: float in [-0.5, 0.5]:
        mask.encode_float(12, cutoff)
        table.append_array(mask)
    var fmt := rd.texture_get_format(atlas)
    for pair in [[12,0xbf000001], [12,0xbeffffff], [12,0x7fc00000], [16,0x3f800000],
            [32,0x4001], [32,0x8001], [36,0x40000000], [44,0x80000001]]:
        var bad := table.slice(MATERIAL_BYTES, 2 * MATERIAL_BYTES)
        bad.encode_u32(pair[0], pair[1])
        if _valid_materials(bad, fmt): return "invalid_record"
    if not scene.start(20, size, probe._quad(8, 0, 10), 2, table, atlas, PackedByteArray(), 1):
        return "start_" + scene.last_error
    var point := PackedFloat32Array([-2,0,0,0, 100,0,0,0]).to_byte_array()
    var center := (size.y >> 1) * size.x + (size.x >> 1)
    # Filtered alpha, vertex alpha on the left and right, expected LT.
    # The third product lies between half and 128/255. The fourth falls
    # below half only after interpolating and applying the vertex tint.
    var cases := [[0.0,255,255,true], [0.5,255,255,false],
            [180.0/255,181,181,false], [0.75,128,192,true]]
    var frame := 0
    for slot in [1, 2]:
        for sample: Array in cases:
            var alpha: float = sample[0]
            var blocked: bool = sample[3] if slot == 1 else not sample[3]
            var panel: PackedByteArray = probe._quad(-1, 0, 16)
            for p in range(0, panel.size(), VERTEX_BYTES):
                var tint: int = sample[1] if panel.decode_float(p + 4) < 0.0 else sample[2]
                panel.encode_float(p + 12, 0.75 - 0.5 * alpha)
                panel.encode_u32(p + 20, slot)
                panel.encode_u32(p + 24, (tint << 24) | 0xffffff)
            for backward: bool in [false, true]:
                frame += 1
                if not scene.cast_frame(20, frame, reverse if backward else camera, panel,
                        point, Vector3.ZERO, Vector2(0.5,0.5), Vector2(0.5,32)):
                    return "cast_" + scene.last_error
                var z := rd.texture_get_data(scene.depth, 0)
                var image := rd.texture_get_data(scene.diffuse if backward else scene.radiance, 0)
                if z.size() != size.x * size.y * 4 or image.size() != z.size() * 2:
                    return "readback"
                var expected := (1.0 if blocked else 0.0) if backward else 8.0
                if not is_equal_approx(z.decode_float(center * 4), expected):
                    return "depth_%d" % frame
                var red := image.decode_half(center * 8)
                if not is_finite(red): return "nonfinite_%d" % frame
                if not backward:
                    if (red != 0.0 if blocked else red < 0.3): return "shadow_%d" % frame
                    var hit := rd.texture_get_data(scene.hit_distance, 0)
                    if hit.size() != z.size(): return "mirror_readback"
                    var distance := hit.decode_float(center * 4)
                    var expected_hit := 9.0 - 1.0 / 64.0 if blocked else 0.0
                    if not is_finite(distance) or absf(distance - expected_hit) > 0.001:
                        return "mirror_%d" % frame
                elif blocked:
                    var green := image.decode_half(center * 8 + 2)
                    var target := 0.96 * (1.0 - alpha) if slot == 1 else 0.0
                    if not is_finite(green) or absf(red - 0.96) > 0.001 or absf(green - target) > 0.001:
                        return "color_%d" % frame
    print("QR_PATH_INVERSE_CUTOUT frames=", frame)
    return ""

# Read the actual reconstruction guides before the presentation depth guard.
# The center panel is one unit inside zFar, but its projected R32F rounds to one.
static func _check_sky_guides(probe, origin_x: int) -> String:
    var rd: RenderingDevice = probe.rd
    var scene = probe.scene
    var flow: Motion = probe.flow
    var view := Camera.new()
    var size := Vector2i(33, 33)
    var panel: PackedByteArray = probe._quad(origin_x + 16383, 65536, 4096, -65536)
    var material := PackedFloat32Array([1,1,1,0, 0,0,0,0.7, 0,0,0,0]).to_byte_array()
    material.encode_u32(40, 1)
    material.encode_u32(44, 1)
    if not scene.start(1, size, panel, 0, material, probe.atlas, PackedByteArray(), 1):
        return "start_" + scene.last_error
    if not flow.start(scene): return "flow"
    var camera := PackedFloat32Array([origin_x,65536,-65536, 1,0,0, 0,1,0, 0,0,1, 1,0.5625]).to_byte_array()
    # At the second origin the projected depth can round above one.
    # Check that a valid hit still retains surface depth on reset.
    var frames := 6 if origin_x == 0 else 1
    for frame in range(1, frames + 1):
        if frame == 3: camera.encode_float(4, 65552)
        if frame == 6:
            camera.encode_float(12, 0.96)
            camera.encode_float(16, 0.28)
            camera.encode_float(24, -0.28)
            camera.encode_float(28, 0.96)
        var planes := Vector2(1, 8192 if frame == 4 else 16384)
        if (not view.prepare(1, frame, frame * 16, camera, planes, scene.world_count, 0, size, size, 1)
                or view.reset != (frame == 1)
                or not scene.cast_frame(1, frame, camera, PackedByteArray(), PackedByteArray(),
                        Vector3.ZERO, view.jitter, planes)
                or not flow.dispatch(1, frame, view.params, view.poses) or not view.commit(frame)):
            return "dispatch_%d" % frame
        var linear := rd.texture_get_data(scene.depth, 0)
        var device := rd.texture_get_data(flow.device_depth, 0)
        var mask := rd.texture_get_data(flow.validity, 0)
        var vectors := rd.texture_get_data(flow.motion, 0)
        if (mask.size() != size.x * size.y or device.size() != mask.size() * 4
                or linear.size() != device.size() or vectors.size() != device.size()):
            return "readback_%d" % frame
        if frame < 6:
            # Frame four really clips the panel. Frame five sees it again,
            # but its previous projection still lies beyond the old far plane.
            # Sky in frame four has a valid direction even over a previous hit.
            # The resolve pass checks depth to decide whether to reuse it.
            var center := (size.x * size.y) / 2
            var z := linear.decode_float(4 * center)
            if (not is_finite(z) or absf(z - (0.0 if frame == 4 else 16383.0)) > 0.02
                    or device.decode_u32(4 * center) != (0x3f800000 if frame == 4 else 0x3f7fffff)
                    or mask[center] != (255 if frame in [2, 3, 4] else 0)):
                return "panel_%d" % frame
        for x: int in [3, 8, 24]:
            var pixel := size.x * 4 + x
            var offset := pixel * 4
            var actual := Vector2(vectors.decode_half(offset), vectors.decode_half(offset + 2))
            var expected := Vector2.ZERO
            if frame == 6:
                # Project the yawed ray onto the old +X camera without translation.
                var ndc := (Vector2(x, 4) + Vector2(0.5, 0.5) - view.jitter) * 2.0 / Vector2(size) - Vector2.ONE
                var old := Vector2(0.96 * ndc.x - 0.28, ndc.y) / (0.96 + 0.28 * ndc.x)
                expected = (old - ndc) * Vector2(size) * 0.5
            var valid := frame != 1 and not (frame == 6 and x == 3)
            if (linear.decode_float(offset) != 0.0 or device.decode_float(offset) != 1.0
                    or mask[pixel] != (255 if valid else 0) or not actual.is_finite()
                    or actual.distance_to(expected) > (0.01 if frame == 6 else 0.0)):
                return "ray_%d_%d" % [frame, x]
    print("QR_PATH_SKY_GUIDES frames=", frames, " origin_x=", origin_x)
    return ""

# Test depth-one collision and mixed sky coverage independently of sky art.
static func check_edge(probe) -> String:
    for origin_x: int in [0, -49134]:
        var guides := _check_sky_guides(probe, origin_x)
        probe.flow.close()
        probe.scene.close()
        if probe.scene.last_error == "release_hit_range": return probe.scene.last_error
        if not guides.is_empty(): return "sky_guides_%d_" % origin_x + guides
    var rd: RenderingDevice = probe.rd
    for route: String in ["native", "sr", "rr", "raw"]:
        var side := 32 if route in ["sr", "rr"] else 64
        var hdr := Image.create_empty(64, 64, false, Image.FORMAT_RGBAH)
        var source := Image.create_empty(side, side, false, Image.FORMAT_RGBAH)
        var z := Image.create_empty(side, side, false, Image.FORMAT_RF)
        var device := Image.create_empty(side, side, false, Image.FORMAT_RF)
        var ids := PackedByteArray()
        ids.resize(side * side * 16)
        ids.fill(0)
        hdr.fill(Color.WHITE)
        source.fill(Color.WHITE)
        device.fill(Color.WHITE)
        z.fill(Color.BLACK)
        var edge := side / 2
        for y in side:
            for x in side:
                if x < edge:
                    z.set_pixel(x, y, Color(8, 0, 0))
                    source.set_pixel(x, y, Color.GREEN)
                    # RR keeps reconstructed blue at a moving silhouette.
                    # A nonzero world split must never turn on SR recovery.
                    if route == "rr": ids.encode_u32((y * side + x) * 16, 5)
                else:
                    ids.encode_u32((y * side + x) * 16, 0xffffffff)
        if route in ["native", "sr"]:
            # Equal-depth world and moving faces touch only diagonally
            # across sky. Keep one thin triangle as a control. The last
            # corner has a flush wall on one side and sky on the other.
            for y: int in [4, 8, 12, 16]:
                var face := 1 if y == 4 else 5
                ids.encode_u32((y * side + 4) * 16, face)
                ids.encode_u32(((y + 1) * side + 3) * 16, face if y == 12 else face + 1)
                source.set_pixel(3, y + 1, Color(256, 256, 256))
                for q: Vector2i in [Vector2i(3, y), Vector2i(4, y + 1)]:
                    if y == 16 and q.x == 3: continue
                    source.set_pixelv(q, Color.WHITE)
                    z.set_pixelv(q, Color.BLACK)
                    ids.encode_u32((q.y * side + q.x) * 16, 0xffffffff)
        if route == "native": hdr = source
        if route == "rr": hdr.fill_rect(Rect2i(0, 0, 32, 64), Color.BLUE)
        if route == "sr":
            # At column 31, rows 32 and 33 both hit green (15,16).
            # White neighbors are a flush mover above and a depth step
            # below. Row 37 has a bright tap on the same flat wall.
            for y: int in [15, 17, 19]:
                source.set_pixel(15, y, Color.WHITE)
            ids.encode_u32((15 * side + 15) * 16, 5)
            z.set_pixel(15, 17, Color(4, 0, 0))
        var inputs: Array[RID] = probe._present_images(hdr, z, device, ids, source)
        var owned := inputs.duplicate()
        if route == "raw": inputs[0] = inputs[4]
        if route == "sr":
            var valid := Image.create_empty(side, side, false, Image.FORMAT_R8)
            valid.fill(Color.WHITE)
            inputs.append(inputs[4])
            inputs[4] = probe._contrast_input(source, RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT)
            inputs.append(probe._contrast_input(valid, RenderingDevice.DATA_FORMAT_R8_UNORM))
            owned.append_array([inputs[4], inputs[6]])
        var shift := Vector2(-0.25, 0.25) if route == "native" else Vector2.ZERO
        var issue: String = probe._present_draw(inputs, shift, 5) if RID() not in inputs else "inputs"
        if issue.is_empty():
            var rgb := rd.texture_get_data(probe.attachments[0], 0)
            var depth_map := rd.texture_get_data(probe.attachments[2], 0)
            var offset := (32 * 64 + 31) * 4
            # With no opaque replay the first miss is visible. Its white
            # environment must match the next pure sky pixel on all routes.
            var channel := 2 if route == "rr" else 1
            if (rgb.size() != 16384 or depth_map.size() != 16384
                    or rgb[offset] != 0 or rgb[offset+channel] < 32
                    or depth_map.decode_float(offset) >= 1.0
                    or depth_map.decode_float(offset+4) != 1.0
                    or rgb[offset+8] == 0 or rgb[offset+9] != rgb[offset+8] or rgb[offset+10] != rgb[offset+8]
                    or rgb.decode_u32(offset+4) != rgb.decode_u32(offset+8)):
                issue = "coverage"
            elif route == "sr":
                if rgb.decode_u32(offset + 64 * 4) != rgb.decode_u32(offset):
                    issue = "depth_step"
                elif rgb.decode_u32(offset + 5 * 64 * 4) != rgb.decode_u32(offset + 8):
                    issue = "flat_wall"
            if issue.is_empty() and route in ["native", "sr"]:
                for y: int in [4, 8, 12, 16]:
                    var pixel := Vector2i(4, y) if route == "native" else Vector2i(8, 2 * y + 1)
                    var p := (pixel.y * 64 + pixel.x) * 4
                    if (depth_map.decode_float(p) >= 1.0 or rgb[p + 1] < 32
                            or (rgb[p] > 0) != (y == 12) or rgb[p] != rgb[p + 2]):
                        issue = "corner_%d" % y
                        break
        probe.presenter.close()
        for rid in owned:
            if rid.is_valid(): rd.free_rid(rid)
        if not issue.is_empty(): return "sky_" + route + "_" + issue
    print("QR_PATH_SKY_EDGE routes=4")
    for name: String in ["native", "scaled", "sr", "rr", "raw"]:
        for phase in 4:
            var mismatch := _opaque_edge(probe, name, phase)
            if not mismatch.is_empty(): return "opaque_%s_%d_%s" % [name, phase, mismatch]
    probe.presenter.close()
    print("QR_PATH_OPAQUE_SKY routes=5 phases=4")
    for side: int in [64, 32]:
        for shift: float in [-0.375, 0.375]:
            for moving: bool in [false, true]:
                var issue := _wall_edge(probe, side, shift, moving)
                if not issue.is_empty(): return "wall_%d_%f_%s_%s" % [side, shift, moving, issue]
    probe.presenter.close()
    print("QR_PATH_WALL_EDGE cases=8")
    return ""

func check_jitter(rd: RenderingDevice, vectors: Motion, target: Resolve) -> String:
    # Lateral translation preserves forward depth_image. Use a separate input
    # to test a bad projection without changing the current plane.
    var size := extent()
    var depth_image := Image.create_empty(size.x, size.y, false, Image.FORMAT_RF)
    var color := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var normals_image := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var diffuse_image := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var velocity := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGH)
    var valid := Image.create_empty(size.x, size.y, false, Image.FORMAT_R8)
    for frame in range(4, 7):
        var jitter := Vector2(0, -0.25 if frame == 5 else 0.0)
        velocity.fill(Color.BLACK)
        valid.fill(Color.WHITE)
        color.fill(Color(0.125, 0.125, 0.125))
        normals_image.fill(Color(0, 0, 1, 0.49))
        diffuse_image.fill(Color(0.11, 0.11, 0.11))
        for y in size.y:
            var z := 8.0 / (1.0 + 0.016 * (y - 32 - jitter.y))
            depth_image.fill_rect(Rect2i(0, y, size.x, 1), Color(z, 0, 0))
            if frame == 5:
                velocity.fill_rect(Rect2i(128, y, 24, 1), Color(2.0 / z, 0, 0))
                velocity.fill_rect(Rect2i(152, y, 4, 1), Color(2.0 / z, 0.008 / z, 0))
                velocity.fill_rect(Rect2i(156, y, 4, 1), Color(5.0 / z, 0, 0))
        if frame == 4:
            # At row 32 the next lookup uses 75% of this row and 25% of
            # the row below. Only the latter fails the ordinary depth test.
            color.fill_rect(Rect2i(0, 33, size.x, 1), Color(0.140625, 0.125, 0.125))
            # Same-material fence, then a smaller error on the in-band tap.
            depth_image.set_pixel(24, 33, Color(8.12, 0, 0))
            depth_image.set_pixel(40, 32, Color(7.98, 0, 0))
            # A sky hole, a nonfilterable hit and stale illumination.
            depth_image.set_pixel(56, 33, Color.BLACK)
            normals_image.set_pixel(56, 33, Color(0, 0, 0, 0))
            diffuse_image.set_pixel(56, 33, Color(0, 0, 0, 0))
            diffuse_image.set_pixel(72, 33, Color(0.11, 0.11, 0.11, 0))
            color.fill_rect(Rect2i(80, 0, 16, size.y), Color.WHITE)
            # Off-plane history inside the ordinary depth band.
            depth_image.set_pixel(150, 32, Color(7.98, 0, 0))
        normals_image.fill_rect(Rect2i(96, 0, 16, size.y), Color(0, 0, 1, 0.39))
        if frame == 5:
            # Break only the current opposite support, outside the lookup.
            depth_image.set_pixel(120, 31, Color(8, 0, 0))
            # Corrupt one opposite validity, axial flow or corner flow.
            valid.set_pixel(136, 32, Color.BLACK)
            velocity.set_pixel(141, 31, Color.BLACK)
            velocity.set_pixel(146, 33, Color.BLACK)
        var projected := depth_image.get_data()
        if frame == 5:
            # Only the opposite support of x=129 has a stale projection.
            # Its true depth is 8/1.004, within the ordinary 0.5% band.
            projected.encode_float((32 * size.x + 128) * 4, 8.0)
        if (rd.texture_update(depth, 0, depth_image.get_data()) != OK
                or rd.texture_update(vectors.previous_depth, 0, projected) != OK
                or rd.texture_update(vectors.motion, 0, velocity.get_data()) != OK
                or rd.texture_update(vectors.validity, 0, valid.get_data()) != OK
                or rd.texture_update(radiance, 0, color.get_data()) != OK
                or rd.texture_update(normals, 0, normals_image.get_data()) != OK
                or rd.texture_update(diffuse, 0, diffuse_image.get_data()) != OK):
            return "slope_upload_%d" % frame
        sample_frame = frame
        if not target.resolve(1, frame, jitter, frame == 4):
            return "slope_dispatch_%d_%s" % [frame, target.last_error]
        var history := rd.texture_get_data(target.history_for_check(), 0)
        if history.size() != size.x * size.y * 8: return "slope_readback_%d" % frame
        var p := 32 * size.x * 8
        var age := history.decode_half(p + 8 * 8 + 6)
        if age != frame - 3: return "slope_age_%d_%f" % [frame, age]
        if frame != 5: continue
        var red := history.decode_half(p + 8 * 8)
        if not is_finite(red) or absf(red - 0.126953125) > 0.0002:
            return "slope_red_%f" % red
        for x: int in [24, 40, 56, 72, 88, 104, 120, 124, 126]:
            var rejected := history.decode_half(p + x * 8 + 6)
            if rejected != 1.0 or history.decode_half(p + x * 8) != 0.125:
                return "slope_rejection_%d_%f" % [x, rejected]
        # Last two controls have coherent flow, but cross a depth contour
        # or exceed the half-pixel bound. Only the first patch can blend.
        for x: int in [133, 129, 137, 141, 145, 149, 153, 157]:
            var count := history.decode_half(p + x * 8 + 6)
            var value := history.decode_half(p + x * 8)
            var expected := 0.126953125 if x == 133 else 0.125
            if count != (2.0 if x == 133 else 1.0) or not is_finite(value) or absf(value - expected) > 0.0002:
                return "slope_flow_%d_%f_%f" % [x, count, value]
    print("QR_PATH_TEMPORAL_SLOPE frames=3 rejected=7")
    print("QR_PATH_ACTOR_SLOPE rejected=2")
    print("QR_PATH_TEMPORAL_FLOW accepted=1 rejected=7")
    return ""

func check_halton(rd: RenderingDevice, phases: Array, vectors: Motion, target: Resolve) -> String:
    # Native phases one and two reproject by (+1/4, -1/3) pixels.
    # Four identical patches isolate each corruption from its neighbors.
    var view := Camera.new()
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,0.4]).to_byte_array()
    var size := extent()
    var depth_image := Image.create_empty(size.x, size.y, false, Image.FORMAT_RF)
    var color := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    var guide := Image.create_empty(size.x, size.y, false, Image.FORMAT_RGBAH)
    guide.fill(Color(0, 0, 1, 0.49))
    if rd.texture_update(normals, 0, guide.get_data()) != OK: return "halton_normals"
    guide.fill(Color(0.11, 0.11, 0.11))
    if rd.texture_update(diffuse, 0, guide.get_data()) != OK: return "halton_diffuse"
    var centers := [16, 48, 80, 112]
    for i in 2:
        var frame := 7 + i
        var phase: Vector2 = phases[i] / Vector2(16, 18)
        if (not view.prepare(1, frame, frame * 16, camera, Vector2(1, 32), 1, 0, size, size, 1)
                or view.reset != (i == 0) or not view.jitter.is_equal_approx(phase)):
            return "halton_camera_%d" % frame
        depth_image.fill(Color(8, 0, 0))
        color.fill(Color(0.125, 0.125, 0.125))
        for cx: int in centers:
            for y in range(-4, 5):
                for x in range(-4, 5):
                    var q := Vector2(x, y) - view.jitter
                    var z := 8.0 / (1.0 + 0.012 * q.x + 0.018 * q.y)
                    depth_image.set_pixel(cx + x, 32 + y, Color(z, 0, 0))
            if i == 0:
                # Encode right, upper and diagonal weights in separate channels.
                color.set_pixel(cx + 1, 32, Color(0.15625, 0.125, 0.125))
                color.set_pixel(cx, 31, Color(0.125, 0.15625, 0.125))
                color.set_pixel(cx + 1, 31, Color(0.125, 0.125, 0.15625))
        if i == 0:
            depth_image.set_pixel(81, 31, Color(8.12, 0, 0))
            # Predicted center is 8/1.003. The altered value still passes
            # the ordinary 0.5% test against the current center at 8.
            depth_image.set_pixel(112, 32, Color(8.0 / 1.002, 0, 0))
        else:
            # Keep all axial samples intact, corrupt only the current corner.
            depth_image.set_pixel(49, 31, Color(8.0 / 0.992, 0, 0))
        if (rd.texture_update(depth, 0, depth_image.get_data()) != OK
                or rd.texture_update(vectors.previous_depth, 0, depth_image.get_data()) != OK
                or rd.texture_update(radiance, 0, color.get_data()) != OK):
            return "halton_upload_%d" % frame
        sample_frame = frame
        if not target.resolve(1, frame, view.jitter, view.reset) or not view.commit(frame):
            return "halton_dispatch_%d_%s" % [frame, target.last_error]
        var history := rd.texture_get_data(target.history_for_check(), 0)
        if history.size() != size.x * size.y * 8: return "halton_readback_%d" % frame
        for cx: int in centers:
            var p := (32 * size.x + cx) * 8
            var age := history.decode_half(p + 6)
            var accepted := i == 1 and cx == 16
            if age != (2.0 if accepted else 1.0): return "halton_age_%d_%d_%f" % [frame, cx, age]
            var expected := Vector3.ONE * 0.125
            if accepted: expected += Vector3(2, 3, 1) * (0.03125 / 24.0)
            for channel in 3:
                var value := history.decode_half(p + 2 * channel)
                if not is_finite(value) or absf(value - expected[channel]) > 0.0002:
                    return "halton_rgb_%d_%d_%d_%f" % [frame, cx, channel, value]
    print("QR_PATH_TEMPORAL_HALTON phases=1,2 accepted=1 rejected=3")
    return ""

func check_frames(rd: RenderingDevice, target: Resolve) -> String:
    var failures := PackedStringArray()
    for frame in range(1, 4):
        sample_frame = frame
        # Stress half-pixel reprojection without changing the guide pattern,
        # then hold the phase to distinguish rejection from disabled history.
        var jitter := Vector2.ZERO if frame == 1 else Vector2(-0.5, 0)
        if not target.resolve(1, frame, jitter, frame == 1):
            return "dispatch_%d_%s" % [frame, target.last_error]
        var history := rd.texture_get_data(target.history_for_check(), 0)
        var resolved := rd.texture_get_data(target.color, 0)
        if history.size() != CONTRAST_SIZE.x * CONTRAST_SIZE.y * 8 or resolved.size() != history.size():
            return "readback_%d" % frame
        var bright := history.decode_half((32 * CONTRAST_SIZE.x + 80) * 8)
        print("QR_PATH_CONTRAST_BRIGHT frame=%d temporal=%.6f error=%.6f" % [frame, bright, bright - 2.8])
        if not is_finite(bright) or absf(bright - 2.8) > 0.01:
            failures.append("frame%d_temporal_bright_%.6f" % [frame, bright])
        var plane := _contrast_plane(history, resolved, frame)
        if not plane.is_empty(): failures.append(plane)
        if frame == 1:
            var rough := _contrast_rough(history, resolved)
            if not rough.is_empty(): failures.append(rough)
        for width: int in [1, 4]:
            var failure := _contrast_tile(history, resolved, frame, width)
            if not failure.is_empty(): failures.append(failure)
    return ",".join(failures)

func _contrast_plane(history: PackedByteArray, resolved: PackedByteArray, frame: int) -> String:
    # Horizontal jitter cannot attenuate this pattern. Verify it reaches
    # the spatial pass intact, then distinguish lighting from reflectance.
    var samples := PackedFloat32Array()
    for y: int in [8, 9, 24, 25, 40, 56]:
        var offset := (y * CONTRAST_SIZE.x + 112) * 8
        var input := history.decode_half(offset)
        var expected := 0.10 if (y & 1) == 0 else 0.12
        if y >= 32: expected = 8.0
        var value := resolved.decode_half(offset)
        # HDR history is RGBA16F. A weighted mix can round to the
        # immediately preceding half value below 8 on the third frame.
        var tolerance := 1.0 / 256.0 if expected == 8.0 else 0.001
        if not is_finite(input) or absf(input - expected) > tolerance or not is_finite(value):
            print("QR_PATH_PLANE_INPUT frame=", frame, " y=", y, " history=", input, " resolved=", value)
            return "plane_input_%d_%d" % [frame, y]
        samples.append(value)
    var noise := absf(samples[1] - samples[0])
    var texture := samples[3] - samples[2]
    print("QR_PATH_PLANE frame=%d noise=%.6f texture=%.6f glossy=%.6f step=%.6f" % [
            frame, noise, texture, samples[4], samples[5]])
    if (noise > 0.005 or absf(samples[0] + samples[1] - 0.22) > 0.002
            or texture < 0.016 or absf(samples[2] + samples[3] - 0.22) > 0.002
            or absf(samples[4] - 8.0) > 0.01 or absf(samples[5] - 8.0) > 0.01):
        return "plane_%d" % frame
    return ""

func _contrast_rough(history: PackedByteArray, resolved: PackedByteArray) -> String:
    # The central pair in each strip has a seven-pixel margin. Only
    # stride one can mix the alternating rows on the receding plane.
    var samples := PackedFloat32Array()
    for y: int in [7, 8, 23, 24, 39, 40, 55, 56]:
        var offset := (y * CONTRAST_SIZE.x + 136) * 8
        var expected := 0.208 if (y & 1) == 0 else 0.063
        if y == 23: expected = 0.09
        if y == 24: expected = 0.16
        var input := history.decode_half(offset)
        var value := resolved.decode_half(offset)
        if not is_finite(input) or absf(input - expected) > 0.001 or not is_finite(value):
            return "rough_input_%d" % y
        samples.append(value)
    # Include the 0.01 floor in the transport ratio. The original filter
    # leaves a lighting gap near 0.51 here, as on the mixed-roughness pair.
    var low := samples[0] / 0.10
    var high := samples[1] / 0.17
    var mixed := samples[7] / 0.17 - samples[6] / 0.10
    print("QR_PATH_ROUGH gap=%.6f mean=%.6f texture=%.6f edge=%.6f mixed=%.6f" % [
            absf(high - low), (low + high) * 0.5, samples[3] - samples[2], samples[5] - samples[4], mixed])
    if (absf(high - low) > 0.15 or absf((low + high) * 0.5 - 0.927) > 0.02
            or absf(samples[2] - 0.09) > 0.005 or absf(samples[3] - 0.16) > 0.005
            or absf(samples[4] - 0.063) > 0.001 or absf(samples[5] - 0.208) > 0.001
            or mixed < 0.45 or mixed > 0.55):
        return "rough_filter"
    # Measure green in both cases. The transport floor dominates the
    # dark endpoint, so require contrast relative to the actual radiance.
    var dark_failures := PackedStringArray()
    for y: int in [15, 47]:
        var p := (y * CONTRAST_SIZE.x + 152) * 8 + 2
        var q := p + CONTRAST_SIZE.x * 8
        var dim := history.decode_half(p)
        var bright := history.decode_half(q)
        var retained := (resolved.decode_half(q) - resolved.decode_half(p)) / 0.36
        print("QR_PATH_DARK y=%d retention=%.6f" % [y, retained])
        if (not is_finite(dim) or absf(dim - 0.04) > 0.001
                or not is_finite(bright) or absf(bright - 0.4) > 0.001
                or not is_finite(retained) or retained < 0.70):
            dark_failures.append("rough_dark_%d" % y)
    return ",".join(dark_failures)

func _contrast_tile(history: PackedByteArray, resolved: PackedByteArray, frame: int, width: int) -> String:
    # A seven-pixel spatial radius plus the half-pixel lookup fits inside
    # the excluded eight-pixel border. Each stripe class has 128 samples.
    var start := 8 if width == 1 else 40
    var means := Vector2.ZERO
    var squared_error := 0.0
    var min_age := 16.0
    for y in range(8, 24):
        for x in range(start, start + 16):
            var p := (y * CONTRAST_SIZE.x + x) * 8
            var q := p + 32 * CONTRAST_SIZE.x * 8
            var value := resolved.decode_half(p)
            var error := resolved.decode_half(q) - 0.11
            var age := history.decode_half(p + 6)
            var control_age := history.decode_half(q + 6)
            if (not is_finite(value) or not is_finite(error) or not is_finite(age)
                    or control_age != frame or age != frame):
                return "frame%d_width%d_pixel%d_%d_age%s_control%s" % [frame, width, x, y, age, control_age]
            if frame == 2 and width == 1:
                # A half-pixel footprint blends both previous stripes, then
                # combines that result with the current sample at age two.
                var expected := 0.100385 if (x & 1) == 0 else 0.119545
                var temporal := history.decode_half(p)
                if not is_finite(temporal) or absf(temporal - expected) > 0.0002:
                    return "reprojection_%d_%f" % [x, temporal]
            min_age = minf(min_age, age)
            means[int((x & width) != 0)] += value / 128.0
            squared_error += error * error / 256.0
    var retained := (means.y - means.x) / 0.02
    var bias := 0.5 * (means.x + means.y) - 0.11
    var rms := sqrt(squared_error)
    var report := "frame=%d width=%d low=%.6f high=%.6f retention=%.4f bias=%.6f noise_rms=%.6f min_age=%d" % [
            frame, width, means.x, means.y, retained, bias, rms, min_age]
    print("QR_PATH_CONTRAST ", report)
    if (retained < 0.80 or absf(bias) > 0.001 or rms > 0.005):
        return report
    return ""

# Compare the two real pipelines at identical frame IDs and sample counts.
# Use odd dimensions so the center ray is exactly normal to the surface.
static func check_split(probe) -> String:
    if not supported(probe.rd, true): return "split_unsupported"
    for kind in ["direct", "mixed", "capped", "mirror", "sky", "saturated", "actor", "area", "sun"]:
        var original: Array[PackedByteArray] = []
        for split in [false, true]:
            var issue := _split_case(probe, kind, split, original)
            probe.scene.close()
            if probe.scene.last_error == "release_hit_range": return probe.scene.last_error
            if not issue.is_empty(): return "split_" + kind + "_" + issue
    print("QR_PATH_SPLIT cases=9 pairs=20")
    return "ok"

static func _split_case(probe, kind: String, split: bool, original: Array[PackedByteArray]) -> String:
    var scene = probe.scene
    var rd: RenderingDevice = probe.rd
    var size := Vector2i(33, 33)
    var world: PackedByteArray = probe._quad(8, 0, 10)
    var material := PackedFloat32Array([1,1,1,0, 0,0,0,0.7, 0,0,0,0]).to_byte_array()
    material.encode_u32(40, 1)
    material.encode_u32(44, 1)
    if kind == "mirror":
        material.encode_float(28, 0.0)
        material.encode_u32(40, PLANAR_MIRROR | 1)
    if kind == "direct": material.encode_float(20, 0.25)
    var camera := PackedFloat32Array([0,0,0, 1,0,0, 0,1,0, 0,0,1, 1,1]).to_byte_array()
    if kind == "sky": camera.encode_float(0, 10.0)
    var lights := PackedByteArray()
    if kind in ["direct", "saturated", "actor"]:
        # Match the 1/64 unit origin offset so the center sees unit irradiance.
        lights = PackedFloat32Array([-1.0/64.0,0,0,0, 64,64,64,0]).to_byte_array()
        if kind == "saturated": lights.encode_float(16, 1e9)
    var sky := Vector3.ZERO if kind in ["direct", "saturated"] else Vector3(0.5, 0.25, 1)
    var moving := PackedByteArray()
    if kind == "actor": moving = probe._quad(4, 0, 1)
    if kind == "area":
        # Off-camera two-sided emitter illuminates the wall. Exercise both
        # direct emitter sampling and paths hitting this moving light.
        material.append_array(material.duplicate())
        material.encode_float(MATERIAL_BYTES + 16, 8.0)
        moving = probe._quad(-2, 0, 3)
        for pos in range(20, moving.size(), VERTEX_BYTES): moving.encode_u32(pos, 1)
        sky = Vector3.ZERO
    if kind == "sun":
        material.append_array(material.duplicate())
        material.encode_u32(MATERIAL_BYTES + 44, 0x80000001)
        var aperture: PackedByteArray = probe._quad(-2, 0, 20)
        for pos in range(20, aperture.size(), VERTEX_BYTES): aperture.encode_u32(pos, 1)
        world.append_array(aperture)
        lights = PackedFloat32Array([-1,0,0,0, 1,1,1,0]).to_byte_array()
        lights.encode_u32(28, 1)
        sky = Vector3.ZERO
    if not scene.start(1, size, world, 2, material, probe.atlas, PackedByteArray(),
            4, 4 if kind == "mixed" else 1, 1 if kind == "capped" else 4, 1, 3, 1, 1, 1, split):
        return scene.last_error
    var frames := 4 if kind == "actor" else 2
    for frame in range(1, frames + 1):
        if (scene.diffuse_light.is_valid() != split or scene.specular_light.is_valid() != split
                or scene.emission_light.is_valid() != split): return "layout"
        if not scene.cast_frame(1, frame, camera, moving, lights, sky, Vector2.ZERO, Vector2(1,32)):
            return scene.last_error
        var raw := rd.texture_get_data(scene.radiance, 0)
        if raw.size() != size.x * size.y * 8: return "raw"
        if not split:
            original.append(raw)
        else:
            if original[frame-1] != raw: return "changed_raw"
            var d := rd.texture_get_data(scene.diffuse_light, 0)
            var s := rd.texture_get_data(scene.specular_light, 0)
            var e := rd.texture_get_data(scene.emission_light, 0)
            if d.size() != raw.size() or s.size() != raw.size() or e.size() != raw.size():
                return "size"
            var check := "unlit" if kind == "actor" and frame >= 2 else kind
            # Three pixels right of center, the actor moves off the ray at growth.
            if check == "unlit" and frame in [2, 3]:
                var edge := (raw.size() / 16 + 3) * 8
                if (e.decode_half(edge) > 0) != (frame == 2): return "stale_actor"
            var issue := _split_pixels(check, raw, d, s, e)
            if not issue.is_empty(): return issue
        var old: RID = scene.diffuse_light
        var next_size := Vector2i(25, 17)
        if frame == 1:
            if (scene.resize_outputs(next_size, func(_size): return false) or scene.diffuse_light != old
                    or scene.frame_id() != frame): return "rollback"
        # Draw once after each rebind. A later resize would mask a stale set.
        if kind == "actor" and frame == 1:
            var more := material.duplicate()
            more.append_array(material)
            more.encode_u32(MATERIAL_BYTES + 32, ACTOR_UNLIT)
            more.encode_float(MATERIAL_BYTES, 0.125)
            var uv := PackedByteArray()
            uv.resize(64)
            uv.fill(0)
            if not scene.extend_materials(1, world, more, probe.atlas, uv): return "extend"
            for pos in range(20, moving.size(), VERTEX_BYTES): moving.encode_u32(pos, 1)
        elif kind == "actor" and frame == 2:
            if not scene.grow_actors(1, 4, func(_scene, _buffer, _capacity): return true):
                return "growth"
            moving = probe._quad(4, 0.5, 1)
            for pos in range(20, moving.size(), VERTEX_BYTES): moving.encode_u32(pos, 1)
        elif frame == frames - 1:
            size = next_size
            if not scene.resize_outputs(size, func(_size): return true): return "resize"
            if split and scene.diffuse_light == old: return "stale"
    return ""

static func _split_pixels(kind: String, raw: PackedByteArray, d: PackedByteArray,
        s: PackedByteArray, e: PackedByteArray) -> String:
    var dual := 0
    for pos in range(0, raw.size(), 8):
        if d.decode_half(pos) > 0 and s.decode_half(pos) > 0: dual += 1
        for offset in [0, 2, 4]:
            var i: int = pos + offset
            var a := d.decode_half(i)
            var b := s.decode_half(i)
            var c := e.decode_half(i)
            var total := raw.decode_half(i)
            if not is_finite(a+b+c+total) or minf(minf(a,b),c) < 0: return "invalid"
            if absf(a+b+c-total) > maxf(0.0000003, 0.0011 * total): return "sum"
            if kind == "mirror" and (a != 0 or c != 0 or b != total or b <= 0): return "mirror"
            if kind == "sky" and (a != 0 or b != 0 or c != total or c <= 0): return "sky"
            # Allow one half-float step for barycentric color interpolation.
            if kind == "direct" and offset == 2:
                if absf(c - 0.25) > 0.000123: return "emission_%d_%f" % [pos, c]
            elif kind == "unlit" and c != 0.0:
                if a != 0 or b != 0 or c != total: return "filtered_actor"
            elif kind != "sky" and c != 0.0:
                return "leak_%d_%f" % [i, c]
    var center := (raw.size() / 16) * 8
    if kind == "area" and dual < raw.size() / 16: return "area"
    if kind in ["direct", "sun"]:
        if (absf(d.decode_half(center) - 0.96 / PI) > 0.0004
                or absf(s.decode_half(center) - 0.01 / (PI * pow(0.7,4))) > 0.00004):
            return "lobes"
    if kind == "unlit" and absf(e.decode_half(center) - 0.125) > 0.00007: return "actor"
    if kind == "saturated" and raw.decode_half(center) != 65504.0: return "ceiling"
    if kind == "mixed" and dual < raw.size() / 16: return "mixed"
    if kind == "capped" and dual != 0: return "budget"
    return ""
