# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

const Layout := preload("res://hud_layout.gd")
const FULL := Vector4(0, 0, 960, 540)
var failed := false

func _expect(condition: bool, label: String) -> void:
    if condition: return
    failed = true
    printerr("QR_HUD_LAYOUT_FAIL ", label)

func _run(index: int, role: int, logical: Rect2) -> Layout.Run:
    var ratio := Vector2(1.5, 1.125)
    return Layout.Run.new(index, index * 6, 6, Rect2(logical.position * ratio,
            logical.size * ratio), role)

func _groups(scale: float, header: int) -> void:
    var runs: Array[Layout.Run] = [
        _run(0, 0, Rect2(0, 0, 640, 480)),
        _run(1, 0, Rect2(376, 0, 264, 64)),
        _run(2, Layout.TEXT, Rect2(384, 0, 40, 8)),
        _run(3, Layout.TEXT, Rect2(384, 8, 216, 8)),
        _run(4, 0, Rect2(8, 372, 48, 48)),
        _run(5, Layout.TEXT, Rect2(72, 388, 240, 16)),
        _run(6, Layout.TEXT, Rect2(74, 390, 48, 16)),
        _run(7, Layout.DIGIT, Rect2(16, 432, 64, 32)),
        _run(8, Layout.DIGIT, Rect2(208, 432, 80, 32)),
        _run(9, Layout.DIGIT, Rect2(372, 432, 72, 32)),
        _run(10, Layout.SELECT, Rect2(96, 376, 40, 40)),
        _run(11, 0, Rect2(500, 380, 32, 32)),
        _run(12, 0, Rect2(592, 336, 48, 48)),
        _run(13, Layout.TEXT, Rect2(208, 42, 224, 16)),
        _run(14, Layout.TEXT, Rect2(240, 60, 160, 16)),
        _run(15, header, Rect2(176, 86, 64, 32)),
        _run(16, 0, Rect2(80, 118, 32, 32)),
        _run(17, Layout.TEXT, Rect2(464, 118, 160, 16)),
        Layout.Run.new(18, 108, 6, Rect2(), 0, Vector4(120, 360, 48, 36)),
    ]
    var map := Layout._arrange(runs, scale, Vector2i(1280, 720))
    var margin := 960 - 720 * scale
    _expect(map[0][0].viewport == FULL, "blend")
    for i in [1, 2, 3, 9, 12]:
        _expect(map[i][0].viewport.x == margin, "right %d" % i)
    for i in [4, 5, 6, 7]:
        _expect(map[i][0].viewport.x == 0, "left %d" % i)
    for i in [8, 10, 11]:
        _expect(map[i][0].viewport.x == margin / 2, "center %d" % i)
    var center := Vector4(margin / 2, 270 * (1 - scale), 720 * scale, 540 * scale)
    for i in range(13, 18):
        _expect(map[i][0].viewport == center, "scoreboard %d" % i)
    _expect(map[18][0].viewport == Vector4(center.x + 90 * scale,
            center.y + 360 * scale, 36 * scale, 36 * scale), "board head")
    for pos in [Vector4(120, 6, 71, 54), Vector4(432, 6, 72, 54), Vector4(705, 6, 72, 54)]:
        var status := Layout._status(pos, false, scale)
        var anchor := 0.0 if pos.x < 300 else (margin if pos.x > 600 else margin / 2)
        _expect(status.x == anchor + pos.x * 0.75 * scale and status.z == status.w, "model")

func _packet() -> void:
    var data := PackedByteArray()
    var start := 64 + 4 * 6 * 32
    data.resize(start + 144 + 64)
    data.encode_u32(4, 1)
    data.encode_u32(8, start - 64)
    data.encode_u32(start + 92, 2)
    data.encode_u32(start + 112, 24)
    data.encode_u32(start + 124, 960)
    data.encode_u32(start + 128, 540)
    data.encode_u32(start + 140, Layout.TEXT)
    for i in 4:
        var p := 64 + i * 6 * 32
        var left := [12, 36, 880, 904][i] as int
        for j in 6:
            data.encode_float(p, left + (24 if j % 2 else 0))
            data.encode_float(p+4, 10 + (18 if j > 2 else 0))
            p += 32
    _expect(Layout.plan(data).is_empty(), "menu")
    data.encode_u32(48, 64)
    var copy := data.duplicate()
    var map := Layout.plan(data)
    _expect(map[start].size() == 2 and map[start][0].count == 12
            and map[start][1].first == 12 and map[start][1].viewport.x == 240, "batch split")
    _expect(data == copy, "immutable packet")
    _expect(Layout.plan(data.slice(0, -1)).is_empty(), "truncated camera")
    data.encode_u32(start + 112, 30)
    _expect(Layout.plan(data).is_empty(), "invalid range")
    var box := Rect2(459, 248, 48, 36)
    var view := Layout._viewport(box, Layout.SIGHT, false, 1.0)
    var stack: Array[Layout.Run] = [
        _run(0, Layout.SIGHT, Rect2(304, 224, 32, 32)),
        _run(1, Layout.TEXT, Rect2(580, 40, 60, 16)),
    ]
    _expect(Layout._arrange(stack, 1, Vector2i(1280, 720))[0][0].present_last, "clear sight")
    stack.append(_run(2, 0, Rect2(300, 220, 40, 40)))
    _expect(not Layout._arrange(stack, 1, Vector2i(1280, 720))[0][0].present_last, "occluded sight")
    _expect(view.x + box.get_center().x * 0.75 == 480
            and box.get_center().y - view.y == 270, "aim")

func _notifications() -> void:
    # The first and last VM glyphs are close enough for the row tolerance
    # to consume a native glyph if the coordinate systems are mixed.
    var cells := [Rect2(0, 0, 12, 18), Rect2(16, 0, 8, 16), Rect2(24, 0, 8, 16),
            Rect2(944, 0, 8, 16), Rect2(8, 16, 8, 16), Rect2(18, 18, 12, 18)]
    var data := PackedByteArray()
    var start := 64 + cells.size() * 6 * 32
    data.resize(start + 144 + 64)
    data.encode_u32(4, 1)
    data.encode_u32(8, start - 64)
    data.encode_u32(48, 64)
    data.encode_u32(start + 92, 2)
    data.encode_u32(start + 112, cells.size() * 6)
    data.encode_u32(start + 124, 960)
    data.encode_u32(start + 128, 540)
    data.encode_u32(start + 140, Layout.TEXT)
    for i in cells.size():
        var cell: Rect2 = cells[i]
        for j in 6:
            var p := 64 + (i * 6 + j) * 32
            data.encode_float(p, cell.position.x if j % 2 else cell.end.x)
            data.encode_float(p + 4, cell.position.y if j < 3 else cell.end.y)
    var copy := data.duplicate()
    for scale: float in [1.0, 0.75]:
        var spans: Array = Layout.plan(data, scale)[start]
        var grid := Vector4(0, 540 * (1 - scale), 960 * scale, 540 * scale)
        _expect(spans.size() == 3 and spans[0].viewport.z == 720 * scale
                and spans[1].first == 6 and spans[1].count == 24 and spans[1].viewport == grid
                and spans[2].first == 30 and spans[2].viewport.z == 720 * scale, "native text split")
        var stack: Array[Layout.Run] = [
            _run(0, Layout.SCORE, Rect2(176, 86, 64, 32)),
            Layout.Run.new(1, 6, 6, cells[3], Layout.NOTIFY)]
        _expect(Layout._arrange(stack, scale, Vector2i(1280, 720))[1][0].viewport == grid,
                "notification over scoreboard")
    _expect(copy == data, "immutable notifications")
    data.encode_u32(48, 0)
    _expect(Layout.plan(data).is_empty(), "menu text bypass")

func _initialize() -> void:
    for scale in [0.75, 1.0]:
        _groups(scale, Layout.SCORE)
        _groups(scale, 0)
    _packet()
    _notifications()
    if not failed: print("QR_HUD_LAYOUT_OK")
    quit(1 if failed else 0)
