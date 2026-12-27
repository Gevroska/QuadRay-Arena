# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Render-thread HUD layout v1. A camera packet's 640 by 480 logical HUD
# was expanded to 960 by 540 by the VM. The full scene is aspect-fitted at
# presentation. Shift each group's viewport once so its X and Y units agree.
const LEFT := 0.0
const CENTER := 480.0
const RIGHT := 960.0
const SIGHT := 1
const SCORE := 2
const TEXT := 3
const DIGIT := 4
const SELECT := 5
# Internal only. The client and the VM share the same font and draw batch.
const NOTIFY := -1

# Render the sight at output resolution so scene scaling, reconstruction and
# window changes cannot resample it into a non-square footprint. The original
# texture remains owned by the renderer. Detach before retiring its images.
class Sight extends TextureRect:
    var retired := false
    var source := Texture2DRD.new()
    var stage := ShaderMaterial.new()

    func _init() -> void:
        visible = false
        mouse_filter = Control.MOUSE_FILTER_IGNORE
        expand_mode = TextureRect.EXPAND_IGNORE_SIZE
        stretch_mode = TextureRect.STRETCH_SCALE
        anchor_left = 0.25
        anchor_right = 0.75
        anchor_top = 0.25
        anchor_bottom = 0.75
        var program := Shader.new()
        program.code = """
shader_type canvas_item;
render_mode unshaded;
uniform vec2 size_fraction;
uniform vec4 tint;
void fragment() {
    vec2 pixels = round(1.0 / SCREEN_PIXEL_SIZE);
    float fit = min(pixels.x / 960.0, pixels.y / 540.0);
    vec2 center = floor(0.5 * pixels);
    vec2 uv = (FRAGCOORD.xy - center) / (size_fraction * fit) + 0.5;
    if (any(lessThan(uv,vec2(0.0))) || any(greaterThan(uv,vec2(1.0)))) discard;
    COLOR = textureLod(TEXTURE,uv,0.0) * tint;
}
"""
        stage.shader = program
        material = stage

    func frame(image: RID, size_px: Vector2, rgba: int) -> void:
        if retired or not is_inside_tree(): return
        if not image.is_valid():
            hide()
            return
        if source.texture_rd_rid != image:
            source.texture_rd_rid = image
            texture = source
        stage.set_shader_parameter("size_fraction", size_px)
        stage.set_shader_parameter("tint", Color8(rgba & 255, (rgba >> 8) & 255,
                (rgba >> 16) & 255, (rgba >> 24) & 255))
        show()

    func detach() -> void:
        retired = true
        hide()
        texture = null
        source.texture_rd_rid = RID()

class Span:
    var first: int
    var count: int
    var viewport: Vector4
    var present_last := false

    func _init(start: int, length: int, area: Vector4) -> void:
        first = start
        count = length
        viewport = area

static func _quad(b: PackedByteArray, first: int) -> Rect2:
    var index := 64 + first * 32
    var bounds := Rect2(Vector2(b.decode_float(index), b.decode_float(index + 4)), Vector2.ZERO)
    for i in range(1, 6):
        index += 32
        bounds = bounds.expand(Vector2(b.decode_float(index), b.decode_float(index + 4)))
    return bounds

static func _anchor(box: Rect2, category: int, board: bool) -> float:
    if category == SIGHT or board: return CENTER
    # Compare in the original UI's units. The status groups occupy separate
    # horizontal ranges. Preserve the head's animated displacement with health.
    var x := box.get_center().x / 1.5
    var y := box.get_center().y / 1.125
    var left := box.position.x / 1.5
    var right := box.end.x / 1.5
    if y >= 425.0:
        if x < 166.0: return LEFT
        if x >= 370.0 and left >= 364.0: return RIGHT
        return CENTER
    # Weapon slots start at y=380. Their highlight and name share a center
    # even when many weapons reach into the left and right thirds.
    if y >= 374.0 and y < 417.0 and left >= 60.0 and right <= 580.0:
        if category == SELECT or (box.size.y >= 31.0 and box.size.y <= 46.0):
            return CENTER
    if absf(x - 320.0) <= 24.0: return CENTER
    if left <= 24.0 and right < 616.0: return LEFT
    if right >= 608.0 and left > 24.0: return RIGHT
    if x < 156.0: return LEFT
    if x >= 484.0: return RIGHT
    return CENTER

static func _viewport(box: Rect2, category: int, board: bool, scale: float) -> Vector4:
    # Preserve edge-to-edge color blends, team ribbons and full-screen effects.
    if box.position.x <= 0.01 and box.end.x >= 959.99:
        return Vector4(0, 0, 960, 540)
    var anchor := _anchor(box, category, board)
    var vertical := 270.0
    if not board and category != SIGHT:
        if box.get_center().y < 180.0: vertical = 540.0
        elif box.get_center().y > 360.0: vertical = 0.0
    var result := Vector4(anchor * (1.0 - 0.75 * scale), vertical * (1.0 - scale),
            720.0 * scale, 540.0 * scale)
    if category == SIGHT:
        # Keep the aiming center independent of zoom, pulse size and rounding.
        result.x += (480.0 - box.get_center().x) * 0.75 * scale
        result.y += (box.get_center().y - 270.0) * scale
    return result

static func _status(raw: Vector4, board: bool, scale: float) -> Vector4:
    var box := Rect2(raw.x, 540.0 - raw.y - raw.w, raw.z, raw.w)
    var transform := _viewport(box, 0, board, scale)
    var width := raw.z * 0.75
    # The VM truncates the two viewport dimensions to integer pixels.
    if absf(width - raw.w) <= 1.0: width = raw.w
    return Vector4(transform.x + raw.x * 0.75 * scale, transform.y + raw.y * scale,
            width * scale, raw.w * scale)

static func _role(category: int, box: Rect2) -> int:
    # Con_DrawNotify uses SCR_DrawSmallChar in packet pixels at con_scale 1.
    # VM small text is 12 x 18 here, even when it shares this shader and row.
    if (category == TEXT and box.size == Vector2(8, 16)
            and box.position.y >= 0 and fmod(box.position.y, 16.0) == 0.0):
        return NOTIFY
    return category

static func _row(a: Rect2, b: Rect2, category: int) -> bool:
    if category not in [TEXT, DIGIT]: return false
    if absf(a.position.y - b.position.y) > 3.0 or absf(a.size.y - b.size.y) > 3.0:
        return false
    var gap := maxf(b.position.x - a.end.x, a.position.x - b.end.x)
    return gap <= maxf(6.0, b.size.x * 2.5)

class Run:
    var draw: int
    var first: int
    var count: int
    var box: Rect2
    var role: int
    var model: Vector4

    func _init(p: int, offset: int, length: int, bounds: Rect2, category: int,
            raw := Vector4.ZERO) -> void:
        draw = p
        first = offset
        count = length
        box = bounds
        role = category
        model = raw

# Scoreboard headers can be rendered with the fallback texture. Match the
# first column's rectangle as well as the optional shader hint. The adjacent
# title and its shadow precede that column in submission order.
static func _header(run: Run) -> bool:
    return run.role == SCORE or (run.model == Vector4.ZERO and run.role == 0
            and run.box.is_equal_approx(Rect2(264, 96.75, 96, 36)))

static func _title(run: Run) -> bool:
    var y := run.box.position.y / 1.125
    return (run.role == TEXT and ((y >= 40 and y <= 42) or (y >= 60 and y <= 62))
            and absf(run.box.get_center().x - CENTER) <= 24.0)

static func _arrange(runs: Array[Run], scale: float, extent: Vector2i) -> Dictionary:
    var board := runs.size()
    for i in runs.size():
        if _header(runs[i]):
            board = i
            while board > 0 and _title(runs[board - 1]): board -= 1
            break
    var aim := Rect2()
    var sight: Span
    var panel := Rect2()
    var pickup := Rect2()
    var result := {}
    for i in runs.size():
        var run := runs[i]
        var bounds := run.box
        var viewport: Vector4
        if run.role == NOTIFY:
            # Keep the native grid at the top left even after a scoreboard
            # or a long gap. Only the player's uniform HUD scale applies.
            viewport = Vector4(0, 540 * (1.0 - scale), 960 * scale, 540 * scale)
        elif run.model != Vector4.ZERO:
            viewport = _status(run.model, i >= board, scale)
        else:
            if i < board and run.role != SIGHT:
                # The team panel is submitted before its rows, including
                # text and icons batched separately by the renderer.
                if (run.role == 0 and bounds.size.x >= 180 and bounds.size.x < 900
                        and (bounds.position.x == 0 or bounds.end.x == RIGHT)):
                    panel = bounds
                elif panel.has_area() and panel.grow(4).has_point(bounds.get_center()):
                    bounds = panel
                elif (run.role == 0 and bounds.position.x == 12
                        and bounds.size.is_equal_approx(Vector2(72, 54))):
                    pickup = bounds
                elif (run.role == TEXT and pickup.has_area()
                        and absf(bounds.get_center().y - pickup.get_center().y) <= 3
                        and absf(bounds.position.x - pickup.end.x - 18) <= 10):
                    bounds = pickup
            viewport = _viewport(bounds, run.role, i >= board, scale)
            # An odd attachment height would put the vertical diameter on
            # pixel centers and the horizontal one on boundaries. Snap the
            # sight alone to the nearest common grid, at most half a pixel.
            if run.role == SIGHT and extent.y % 2:
                viewport.y += 270.0 / extent.y
        if not result.has(run.draw): result[run.draw] = []
        var spans: Array = result[run.draw]
        if not spans.is_empty() and spans[-1].viewport == viewport:
            spans[-1].count += run.count
        else:
            spans.append(Span.new(run.first, run.count, viewport))
        if sight != null or run.role == SIGHT:
            var region := Rect2(viewport.x, 540 - viewport.y - viewport.w, viewport.z, viewport.w)
            if run.model == Vector4.ZERO:
                var factor := region.size / Vector2(960, 540)
                region = Rect2(region.position + run.box.position * factor, run.box.size * factor)
            # Later center text, blends and score rows must cover the sight
            # in submission order. In that case retain the in-scene draw.
            if sight != null and region.intersects(aim):
                sight.present_last = false
                sight = null
            if run.role == SIGHT:
                sight = spans[-1]
                sight.present_last = true
                aim = region.grow(1.0)
    return result

# The packet remains immutable. Offsets are bytes except for first/count,
# which index the original vertex stream. No image or pointer survives draw.
static func plan(b: PackedByteArray, scale := 1.0, extent := Vector2i(960, 540)) -> Dictionary:
    var result := {}
    if b.size() < 64 or b.decode_u32(48) < 64: return result
    var count := b.decode_u32(4)
    var length := b.decode_u32(8)
    var start := 64 + length
    if count > 4096 or length % 96 or start + count * 144 + 64 > b.size(): return result
    if not is_finite(scale) or scale < 0.5 or scale > 1.0: scale = 1.0
    var runs: Array[Run] = []
    for p in range(start, start + count * 144, 144):
        var flat := b.decode_u32(p + 92) == 2
        if not flat and b.decode_u32(p + 136) != 2: continue
        var offset := b.decode_float(p + 72)
        var vertices := b.decode_u32(p + 112)
        if not is_finite(offset) or offset < 0 or offset > length / 32 or offset != floorf(offset):
            continue
        var first := int(offset)
        if not vertices or first + vertices > length / 32: continue
        var raw := Vector4(b.decode_s32(p + 116), b.decode_s32(p + 120),
                b.decode_s32(p + 124), b.decode_s32(p + 128))
        if not flat:
            if raw.z > 0 and raw.w > 0 and raw.z < 480 and raw.w < 270:
                runs.append(Run.new(p, first, vertices, Rect2(), 0, raw))
            continue
        if vertices % 6 or raw != Vector4(0, 0, 960, 540): continue
        var category := b.decode_u32(p + 140)
        var head := first
        while head < first + vertices:
            var bounds := _quad(b, head)
            var role := _role(category, bounds)
            var stop := head + 6
            while stop < first + vertices and category in [TEXT, DIGIT]:
                var next := _quad(b, stop)
                if _role(category, next) != role: break
                if role != NOTIFY and not _row(bounds, next, role): break
                bounds = bounds.merge(next)
                stop += 6
            runs.append(Run.new(p, head, stop - head, bounds, role))
            head = stop
    return _arrange(runs, scale, extent)
