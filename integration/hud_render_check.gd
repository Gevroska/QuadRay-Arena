# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

# Opt-in Vulkan probe. The main thread owns the canvas and reads completed
# frames. The production renderer owns the device resources until retirement.
const Renderer := preload("res://native_render.gd")
const SIZES := [Vector2i(1360, 765), Vector2i(960, 720), Vector2i(1280, 720), Vector2i(1600, 1000),
        Vector2i(2520, 1080), Vector2i(1365, 767)]
const GEOMETRY := 10 * 6 * 32
const DRAWS := 64 + GEOMETRY
const CAMERA := DRAWS + 5 * 144
var renderer := Renderer.new()
var target := Texture2DRD.new()
var canvas := SubViewport.new()
var screen := TextureRect.new()
var sight := preload("res://hud_layout.gd").Sight.new()
signal completed(number: int)

func _image(ring: bool) -> PackedByteArray:
    var image := Image.create_empty(64, 64, false, Image.FORMAT_RGBA8)
    image.fill(Color.WHITE)
    if ring:
        image.fill(Color(1.0, 1.0, 1.0, 0.0))
        for y in 64:
            for x in 64:
                var radius := Vector2(x - 31.5, y - 31.5).length()
                if radius >= 16 and radius < 24: image.set_pixel(x, y, Color.WHITE)
    var bytes := PackedInt32Array([64, 64, 1, 0]).to_byte_array()
    bytes.append_array(image.get_data())
    return bytes

func _quad(data: PackedByteArray, index: int, rect: Rect2, rgba: int,
        units := Vector2(1.5, 1.125)) -> void:
    # VM quads expand from 640 x 480. Console cells already use packet pixels.
    var p := 64 + index * 6 * 32
    for uv: Vector2 in [Vector2.ZERO, Vector2.RIGHT, Vector2.ONE,
            Vector2.ZERO, Vector2.ONE, Vector2.DOWN]:
        var xy := (rect.position + rect.size * uv) * units
        data.encode_float(p, xy.x)
        data.encode_float(p + 4, xy.y)
        data.encode_float(p + 12, uv.x)
        data.encode_float(p + 16, uv.y)
        data.encode_u32(p + 28, rgba)
        p += 32

func _draw(data: PackedByteArray, index: int, first: int, count: int, role: int) -> void:
    var p := DRAWS + 144 * index
    data.encode_float(p, 2.0 / 960)
    data.encode_float(p + 20, -2.0 / 540)
    data.encode_float(p + 40, 1.0)
    data.encode_float(p + 48, -1.0)
    data.encode_float(p + 52, 1.0)
    data.encode_float(p + 60, 1.0)
    data.encode_float(p + 68, 1.0)
    data.encode_float(p + 72, first)
    data.encode_u32(p + 80, 0x00010065) # Source alpha and inverse source alpha, no depth test.
    data.encode_u32(p + 92, 2)
    data.encode_u32(p + 96, 1 if role == 1 else 2)
    data.encode_u32(p + 112, count)
    data.encode_u32(p + 124, 960)
    data.encode_u32(p + 128, 540)
    data.encode_u32(p + 140, role)

func _packet(seq: int, side: int, zoom: bool) -> PackedByteArray:
    var data := PackedByteArray()
    data.resize(CAMERA + 64)
    data.fill(0)
    data.encode_u32(0, 0x51520004)
    data.encode_u32(4, 5)
    data.encode_u32(20, 1)
    data.encode_u32(24, 1)
    data.encode_u32(8, GEOMETRY)
    data.encode_u32(28, 3)
    data.encode_u32(48, 64)
    data.encode_u32(52, seq)
    data.encode_u32(56, 1)
    data.encode_u32(60, 0x51520402)
    var size := Vector2.ONE * side
    # Also exercise a displaced source quad so unchanged input cannot pass
    # the centering check by accident.
    var aim := Vector2(322, 239) if seq == 3 else Vector2(320, 240)
    _quad(data, 0, Rect2(aim - size * 0.5, size), 0xffffffff)
    _quad(data, 1, Rect2(16, 16, 16, 16), 0xff0000ff)
    _quad(data, 2, Rect2(40, 16, 16, 16), 0xff0000ff)
    _quad(data, 3, Rect2(584, 16, 16, 16), 0xff00ff00)
    _quad(data, 4, Rect2(608, 16, 16, 16), 0xff00ff00)
    # Share a text draw with the VM. Sample two adjacent cells and the last
    # column of the same notification row, including a long gap of spaces.
    _quad(data, 5, Rect2(8, 0, 8, 16), 0xff00ffff, Vector2.ONE)
    _quad(data, 6, Rect2(16, 0, 8, 16), 0xffffff00, Vector2.ONE)
    _quad(data, 7, Rect2(944, 0, 8, 16), 0xffff00ff, Vector2.ONE)
    _draw(data, 0, 0, 6, 1)
    _draw(data, 1, 6, 12, 3)
    _draw(data, 2, 18, 30, 3)
    # A near foreground surface overlaps a status model whose geometry
    # extends beyond the source clip planes in both directions.
    _quad(data, 8, Rect2(0, 360, 180, 120), 0xff111111)
    _quad(data, 9, Rect2(-320, -240, 1280, 960), 0xffff0000)
    _draw(data, 3, 48, 6, 0)
    _draw(data, 4, 54, 6, 0)
    for i in [3, 4]:
        var p: int = DRAWS + 144 * i
        data.encode_u32(p + 80, 0x100)
        data.encode_u32(p + 92, i - 3)
        if i == 3:
            data.encode_float(p + 68, 0.1)
        else:
            data.encode_u32(p + 116, 24)
            data.encode_u32(p + 120, 18)
            data.encode_u32(p + 124, 72)
            data.encode_u32(p + 128, 54)
            data.encode_u32(p + 136, 2)
    for offset in [12, 28, 44]: data.encode_float(CAMERA + offset, 1.0)
    var tangent := 0.3 if zoom else 1.0
    data.encode_float(CAMERA + 48, tangent)
    data.encode_float(CAMERA + 52, tangent * 9.0 / 16.0)
    return data

func _bounds(image: Image, region: Rect2i, color: Color) -> Rect2i:
    region = region.intersection(Rect2i(Vector2i.ZERO, image.get_size()))
    var low := region.end
    var high := region.position
    for y in range(region.position.y, region.end.y):
        for x in range(region.position.x, region.end.x):
            var c := image.get_pixel(x, y)
            if (absf(c.r - color.r) < 0.4 and absf(c.g - color.g) < 0.4
                    and absf(c.b - color.b) < 0.4):
                low = low.min(Vector2i(x, y))
                high = high.max(Vector2i(x + 1, y + 1))
    return Rect2i(low, high - low) if high.x > low.x else Rect2i()

func _measure(image: Image, pixels: Vector2i, side: int, zoom: bool) -> String:
    if image == null or image.get_size() != pixels: return "readback"
    var center := Vector2(pixels) * 0.5
    var scale := minf(pixels.x / 960.0, pixels.y / 540.0)
    var corner := center - Vector2(480, 270) * scale
    var unit := scale * 540.0 / 480.0 * renderer.hud_scale
    var radius := ceili(side * unit)
    var ring := _bounds(image, Rect2i(Vector2i(center) - Vector2i.ONE * radius,
            Vector2i.ONE * 2 * radius), Color.WHITE)
    var error := (Vector2(ring.position + ring.end) * 0.5 - center).abs()
    print("QR_HUD_SAMPLE pixels=", pixels, " size=", side, " scale=", renderer.hud_scale, " zoom=", zoom,
            " ring=", ring.size, " error_px=", error)
    if ring.size.x != ring.size.y or absf(ring.size.x - side * unit * 0.75) > 2.5:
        return "ring size"
    if maxf(error.x, error.y) > 0.5: return "ring center"
    if image.get_pixelv(Vector2i(center)).r > 0.4: return "ring opening"
    # Account for rounding at both the scene attachment and the final canvas.
    var cell := 8.0 * scale * renderer.hud_scale
    var row := Rect2i(0, floori(corner.y) - 2, pixels.x, ceili(2 * cell) + 5)
    var first := _bounds(image, row, Color.YELLOW)
    var second := _bounds(image, row, Color.CYAN)
    var last := _bounds(image, row, Color.MAGENTA)
    for glyph: Rect2i in [first, second, last]:
        if (absf(glyph.size.x - cell) > 2.0 or absf(glyph.size.y - 2 * cell) > 2.0
                or absf(glyph.position.y - corner.y) > 1.5):
            return "notification cell"
    if absf(second.position.x - first.position.x - cell) > 2.0:
        return "notification pitch"
    if (absf(first.position.x - corner.x - cell) > 1.5
            or absf(last.end.x - corner.x - 119 * cell) > 1.5):
        return "notification row"
    var origin := Vector2(corner.x, pixels.y - corner.y - 80 * unit)
    var icon := _bounds(image, Rect2i(Vector2i(origin), Vector2i.ONE * ceili(80 * unit)), Color.BLUE)
    if (absf(icon.size.x - 48 * unit) > 1.5 or absf(icon.size.y - 48 * unit) > 1.5
            or absf(icon.position.x - corner.x - 16 * unit) > 1.5
            or absf(pixels.y - corner.y - icon.end.y - 16 * unit) > 1.5):
        return "status depth or clip"
    # One shared scale predicts both margins, each square and the gap in
    # each two-glyph run. Split the search in the middle of the expected gap.
    for right: bool in [false, true]:
        var edge := pixels.x - corner.x if right else corner.x
        var direction := -1 if right else 1
        var split := roundi(edge + direction * 36 * unit)
        var span := roundi(36 * unit)
        var previous := Rect2i()
        for i in 2:
            var start := split + (i - 1 if not right else -i) * span
            var region := Rect2i(start, floori(corner.y), span, ceili(48 * unit))
            var block := _bounds(image, region, Color.GREEN if right else Color.RED)
            var inset := edge - block.end.x if right else block.position.x - edge
            if (absf(inset - (16 + 24 * i) * unit) > 1.5
                    or absf(block.position.y - corner.y - 16 * unit) > 1.5
                    or absf(block.size.x - 16 * unit) > 1.5
                    or absf(block.size.y - 16 * unit) > 1.5):
                return "corner glyph"
            if i == 1:
                var gap := previous.position.x - block.end.x if right else block.position.x - previous.end.x
                if absf(gap - 8 * unit) > 1.5: return "group spacing"
            previous = block
    return ""

func _done(rid: RID, number: int) -> void:
    if number == 0: target.texture_rd_rid = rid
    completed.emit(number)

# Exercise the real post-trace draw filter and native pipelines independently
# of ray-query support. A red retained surface stands in front of a green
# cloud layer. A blue ordinary world pass must never cover the empty sky.
class TraceFilter:
    func _trace_extent(output: Vector2i) -> Vector2i:
        return output / 3
    func begin(_rd: RenderingDevice, _fb: RID, _size: Vector2i, _packet: Dictionary) -> bool:
        return true
    func draw(_list: int, _packet: Dictionary) -> bool:
        return true
    func end_timing(_packet: Dictionary) -> void:
        pass
    func close() -> void:
        pass

func _sky_layers() -> String:
    var packet := _packet(5, 32, false)
    packet.encode_u32(4, 3)
    _quad(packet, 0, Rect2(0, 0, 320, 480), 0xff0000ff)
    _quad(packet, 1, Rect2(0, 0, 640, 480), 0xff00ff00)
    _quad(packet, 2, Rect2(0, 0, 640, 480), 0xffff0000)
    for i in 3:
        var p := DRAWS + 144 * i
        _draw(packet, i, 6 * i, 6, 0)
        packet.encode_u32(p + 80, 0x100)
        packet.encode_u32(p + 92, 0)
        packet.encode_u32(p + 136, 1 if i == 0 else 0)
        packet.encode_float(p + 64, 1.0 if i == 1 else 0.0)
    renderer.path_view = TraceFilter.new()
    canvas.size = renderer.extent
    for i in 4:
        # Neither additive classification nor the overlay bit should allow
        # a depth-disabled sky texture to cover a foreground object.
        if i:
            packet.encode_u32(DRAWS + 144 + 80, 0x10022 if i == 2 else 0x10000)
            packet.encode_u32(DRAWS + 144 + 92, 3 if i == 2 else 0)
            packet.encode_u32(DRAWS + 144 + 136, 1 if i == 3 else 0)
        RenderingServer.call_on_render_thread(renderer.draw.bind(packet, {}, "path"))
        var drawn: int = await completed
        if drawn != 5 + i: return "sky draw"
        canvas.render_target_update_mode = SubViewport.UPDATE_ONCE
        await process_frame
        await RenderingServer.frame_post_draw
        var image := canvas.get_texture().get_image()
        if image == null or image.get_size() != renderer.extent: return "sky readback"
        var front := image.get_pixel(340, 382)
        var sky := image.get_pixel(1020, 382)
        if front.r < 0.9 or front.g > 0.1 or front.b > 0.1: return "sky covered foreground"
        if sky.b > 0.35 or sky.r > 0.35 or (sky.g > 0.35 if i else sky.g < 0.9):
            return "sky layer"
    print("QR_SKY_LAYER_OK")
    return ""

func _panel_layers() -> String:
    # Depth at the sampled ray is just in front of the overlay. A nearer
    # red object hides the left half, while the right should still animate.
    var packet := _packet(9, 32, false)
    packet.encode_u32(4, 4)
    for i in 4:
        var p := DRAWS + 144 * i
        for word in range(p,p+144,4): packet.encode_u32(word, 0)
        _draw(packet, i, 6 * i, 6, 0)
        var rect := Rect2(0, 0, 320 if i == 0 else 640, 480)
        _quad(packet, i, rect, [0xff0000ff, 0xff000000, 0xffff0000, 0xff00ff00][i])
        packet.encode_u32(p + 80, 0x22 if i == 3 else 0x100)
        packet.encode_u32(p + 92, 3 if i == 3 else 0)
        packet.encode_u32(p + 136, 1 if i < 2 else 0)
        if i == 0: packet.encode_float(p + 68, 0.5)
        if i == 1: packet.encode_float(p + 68, 0.99999994)
    var pass_offset := DRAWS + 3 * 144
    if not Renderer._surface_detail(packet, pass_offset, DRAWS): return "paired panel"
    var different := packet.duplicate()
    different.encode_float(64 + 20 * 32 + 4, 11)
    if Renderer._surface_detail(different, pass_offset, DRAWS): return "unrelated triangles"
    for i in 16:
        if i == 12:
            # Repeat the near-depth sweep with a separate diffuse draw.
            # The first two layers still simulate the traced foreground and wall.
            packet.encode_u32(4, 5)
            var last := pass_offset + 144
            for field in range(0, 144, 4):
                packet.encode_u32(last + field, packet.decode_u32(pass_offset + field))
            packet.encode_float(last + 72, 24.0)
            packet.encode_u32(pass_offset - 144 + 96, 1)
            packet.encode_u32(pass_offset + 96, 3)
            packet.encode_u32(pass_offset + 80, 0x53)
            packet.encode_u32(pass_offset + 92, 0)
            _quad(packet, 3, Rect2(0,0,640,480), 0xffff0000)
        # Project a diagonal panel. The simulated nearest input sample is
        # displaced by up to 1.4 output pixels per axis at threefold scaling.
        if i >= 2:
            var delta := 0.0004 * 960.0 / renderer.extent.x
            for index in [1,2,3]:
                var p: int = DRAWS + 144 * index
                packet.encode_float(p + 8, 0.0004)
                packet.encode_float(p + 24, 0.0004)
                if index == 1: packet.encode_float(p + 56, delta * (-2.8 if i == 2 or i >= 8 else 2.8))
        var phase := i % 2
        var tint := 0xffff0000 if phase else 0xff00ff00
        # Hold the white texture, UVs and depth fixed through each grayscale sweep.
        if i >= 4:
            var intensity: int = [0, 64, 160, 255][i % 4]
            tint = 0xff000000 | (intensity * 0x010101)
        _quad(packet, 4 if i >= 12 else 3, Rect2(0,0,640,480), tint)
        packet.encode_u32(52, 9 + i)
        RenderingServer.call_on_render_thread(renderer.draw.bind(packet, {}, "path"))
        var drawn: int = await completed
        if drawn != 9 + i: return "panel draw"
        canvas.render_target_update_mode = SubViewport.UPDATE_ONCE
        await process_frame
        await RenderingServer.frame_post_draw
        var image := canvas.get_texture().get_image()
        if image == null or image.get_size() != renderer.extent: return "panel readback"
        var front := image.get_pixel(340, 382)
        var panel := image.get_pixel(1020, 382)
        if front.r < 0.9 or front.g > 0.1 or front.b > 0.1: return "panel covered foreground"
        if i >= 4:
            if front.g8 > 2 or front.b8 > 2: return "panel intensity leaked over foreground"
            # Account for the kind 3 gain in scene.frag before UNORM rounding.
            var expected: int = [0, 68, 183, 255][i % 4]
            if (absi(panel.r8 - expected) > 2 or absi(panel.g8 - expected) > 2
                    or absi(panel.b8 - expected) > 2):
                return "panel intensity %d" % i
        elif panel.r > 0.1 or absf(panel.g - (1 - phase)) > 0.1 or absf(panel.b - phase) > 0.1:
            return "panel animation"
    print("QR_PANEL_LAYER_OK")
    return ""

func _split_panel() -> String:
    # Classification only. Let the last vertex end exactly at the draw table.
    # The lightmap, diffuse and pulse share positions but not UVs or colors.
    var packet := _packet(9, 32, false)
    packet.encode_u32(4, 3)
    var glow := DRAWS + 2 * 144
    for i in 3:
        var p := DRAWS + i * 144
        var start := (7 + i) * 6
        _draw(packet, i, start, 6, 0)
        _quad(packet, 7 + i, Rect2(40, 20, 320, 240), [0xffffffff, 0xffc0c0c0, 0xff404040][i])
        packet.encode_float(64 + start * 32 + 12, 0.25 * i)
        packet.encode_u32(p + 80, [0x100, 0x53, 0x22][i])
        packet.encode_u32(p + 92, 3 if i == 2 else 0)
        packet.encode_u32(p + 96, i + 1)
    if not Renderer._surface_detail(packet, glow, DRAWS): return "split panel"
    if Renderer._surface_detail(packet, glow, DRAWS + 144): return "missing lightmap draw"
    for i in 3:
        var p := DRAWS + i * 144
        for field: int in [80, 84, 92, 100, 104, 108, 112, 116, 128, 132, 136]:
            var changed := packet.duplicate()
            changed.encode_u32(p + field, changed.decode_u32(p + field) ^ 1)
            if Renderer._surface_detail(changed, glow, DRAWS):
                return "split draw %d field %d" % [i, field]
        for texture: int in [0, (i + 1) % 3 + 1]:
            var changed := packet.duplicate()
            changed.encode_u32(p + 96, texture)
            if Renderer._surface_detail(changed, glow, DRAWS):
                return "split draw %d texture %d" % [i, texture]
        # Reusing a neighboring range preserves every position but breaks
        # the contiguous ordering of the three draws.
        var last := 64 + ((8 + i) * 6 - 1) * 32
        for offset: int in [last, last + 4, last + 8, p + 48, p + 72]:
            var changed := packet.duplicate()
            changed.encode_float(offset, 6.0 * (7 + (i + 1) % 3) if offset == p + 72 else 0.5)
            if Renderer._surface_detail(changed, glow, DRAWS):
                return "split draw %d mismatch at %d" % [i, offset]
    # Equal depth ranges alone do not rule out a sky or weapon pass.
    for field: int in [64, 68]:
        var changed := packet.duplicate()
        for i in 3: changed.encode_float(DRAWS + i * 144 + field, 0.5)
        if Renderer._surface_detail(changed, glow, DRAWS): return "split depth %d" % field
    for start: float in [-1.0, 41.5, 43.0]:
        var changed := packet.duplicate()
        for i in 3: changed.encode_float(DRAWS + i * 144 + 72, start + i * 6)
        if Renderer._surface_detail(changed, glow, DRAWS): return "split range %s" % start
    var empty := packet.duplicate()
    for i in 3:
        empty.encode_float(DRAWS + i * 144 + 72, 0.0)
        empty.encode_u32(DRAWS + i * 144 + 112, 0)
    if Renderer._surface_detail(empty, glow, DRAWS): return "empty split panel"
    return ""

func _alpha_layers() -> String:
    # A rotating red ring over green is visible through a fixed ring mask.
    # Blue base and cover passes and the black lightmap must stay filtered.
    var packet := _packet(25, 32, false)
    var surface := Rect2(0, 0, 640, 480)
    for i in 5:
        var p := DRAWS + 144 * i
        for word in range(p, p + 144, 4): packet.encode_u32(word, 0)
        _draw(packet, i, 6 * i, 6, 0)
        _quad(packet, i, surface, [0xffff0000, 0xff00ff00, 0xff0000ff, 0xffff0000, 0xff000000][i])
        packet.encode_u32(p + 80, [0x100, 0x65, 0x65, 0x65, 0x83][i])
        packet.encode_u32(p + 92, 0)
        packet.encode_u32(p + 96, 1 if i == 2 or i == 3 else 2)
    var cover := DRAWS + 3 * 144
    var lightmap := cover + 144
    if Renderer._alpha_cover(packet, lightmap, DRAWS) != -1: return "absent cover marker"
    packet.encode_float(lightmap + 76, 2.0)
    if Renderer._alpha_cover(packet, lightmap, DRAWS) != -1: return "wrong cover marker"
    packet.encode_float(lightmap + 76, 1.0)
    # A single mismatch anywhere in the group must reject the pairing.
    for offset: int in [64 + 23 * 32 + 8, DRAWS + 80, DRAWS + 144 + 92, cover + 48,
            cover + 64, cover + 68, cover + 72, cover + 84, cover + 100, cover + 104,
            cover + 112, cover + 124, cover + 136, lightmap + 80]:
        var different := packet.duplicate()
        if offset < DRAWS or (offset >= cover and offset <= cover + 72):
            different.encode_float(offset, 12.0 if offset == cover + 72 else 0.5)
        else:
            different.encode_u32(offset, different.decode_u32(offset) ^ 1)
        if Renderer._alpha_cover(different, lightmap, DRAWS) != -1:
            return "alpha cover mismatch at %d" % offset
    for phase in 2:
        # Rotate off-center UVs by half a turn. Keep the solid layer UVs
        # inside the opening so using either detail's UVs as the mask fails.
        for vertex in 6:
            var uv := 64 + (6 + vertex) * 32 + 12
            packet.encode_float(uv, 0.5)
            packet.encode_float(uv + 4, 0.5)
            var source := uv + 12 * 32
            var u := packet.decode_float(source)
            var v := packet.decode_float(source + 4)
            packet.encode_float(uv + 6 * 32, (1.0 - u if phase else u) + 0.25)
            packet.encode_float(uv + 6 * 32 + 4, 1.0 - v if phase else v)
        if Renderer._alpha_cover(packet, lightmap, DRAWS) != cover: return "alpha cover pairing"
        RenderingServer.call_on_render_thread(renderer.draw.bind(packet, {}, "path"))
        var drawn: int = await completed
        if drawn != 25 + phase: return "alpha draw"
        canvas.render_target_update_mode = SubViewport.UPDATE_ONCE
        await process_frame
        await RenderingServer.frame_post_draw
        var image := canvas.get_texture().get_image()
        if image == null or image.get_size() != renderer.extent: return "alpha readback"
        var red := image.get_pixel(595 if phase else 765, 382)
        var green := image.get_pixel(765 if phase else 595, 382)
        if red.r < 0.9 or red.g > 0.1 or red.b > 0.1: return "alpha rotating detail"
        if green.g < 0.9 or green.r > 0.1 or green.b > 0.1: return "alpha solid detail"
        # Both rings overlap here. The stationary cover must leave the
        # traced background untouched, including where red was opaque.
        var blocked := image.get_pixel(850 if phase else 510, 167)
        if blocked.r > 0.35 or blocked.g > 0.35 or blocked.b > 0.35: return "alpha mask"
        # Linear sampling at the inner edge should yield partial coverage.
        var edge := image.get_pixel(1020 if phase else 340, 382)
        if edge.g < 0.3 or edge.g > 0.85: return "alpha mask edge"
    print("QR_ALPHA_COVER_OK")
    return ""

func _exercise() -> String:
    RenderingServer.call_on_render_thread(renderer.init.bind(_done, Vector2i(1360, 765)))
    var initialized: int = await completed
    if initialized != 0: return "initialization"
    screen.texture = target
    for seq in range(1, 5):
        var side := 48 if seq == 3 else 32
        if seq == 4:
            # Switch only between completed frames in this synthetic fixture.
            renderer.hud_scale = 0.75
        var zoom := seq > 1
        var textures := {1: _image(true), 2: _image(false), 3: _image(false)} if seq == 1 else {}
        var packet := _packet(seq, side, zoom)
        RenderingServer.call_on_render_thread(renderer.draw.bind(packet, textures, "faithful"))
        var drawn: int = await completed
        if drawn != seq: return "draw"
        for pixels: Vector2i in SIZES:
            canvas.size = pixels
            canvas.render_target_update_mode = SubViewport.UPDATE_ONCE
            await process_frame
            await RenderingServer.frame_post_draw
            var issue := _measure(canvas.get_texture().get_image(), pixels, side, zoom)
            if not issue.is_empty(): return issue
    var issue := await _sky_layers()
    if not issue.is_empty(): return issue
    issue = await _panel_layers()
    if not issue.is_empty(): return issue
    issue = _split_panel()
    if not issue.is_empty(): return issue
    return await _alpha_layers()

func _initialize() -> void:
    canvas.disable_3d = true
    canvas.transparent_bg = true
    root.add_child(canvas)
    screen.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
    screen.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
    screen.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
    canvas.add_child(screen)
    screen.add_child(sight)
    renderer.sight_frame = sight.frame
    _run.call_deferred()

func _run() -> void:
    if (RenderingServer.get_rendering_device() == null
            or RenderingServer.get_current_rendering_driver_name() != "vulkan"
            or RenderingServer.get_current_rendering_method() != "forward_plus"):
        _finish("renderer")
        return
    var issue := await _exercise()
    sight.detach()
    screen.texture = null
    target.texture_rd_rid = RID()
    RenderingServer.call_on_render_thread(_retire.bind(issue))

func _retire(issue: String) -> void:
    renderer.close()
    _finish.call_deferred(issue)

func _finish(issue: String) -> void:
    if issue.is_empty():
        print("QR_HUD_RENDER_OK")
        quit(0)
    else:
        printerr("QR_HUD_RENDER_FAIL ", issue)
        quit(2)
