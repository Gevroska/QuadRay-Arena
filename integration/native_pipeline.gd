# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

var rd: RenderingDevice
var shader: RID
var fb_format: int
var cache := {}

# Desktop raster camera v1 shares a color target across views. A reflected
# view uses a different eye, so its depth cannot occlude the primary view.
# Only recognize a leading group of full secondary views. HUD draws reuse
# the source field, and a background model alone is not a secondary view.
static func main_depth_reset(data: PackedByteArray, first: int, count: int) -> int:
    if first < 64 or count < 2 or count > 4096 or first > data.size() - count * 144:
        return -1
    var tag := data.decode_u32(60)
    if tag != 0x51520404 and tag != 0x51520403: return -1
    # Path packets use dedicated view tags instead of motion categories.
    var path_packet := tag == 0x51520403
    var secondary := false
    for i in count:
        var p := first + i * 144
        var kind := data.decode_u32(p + 92)
        var overlay := data.decode_u32(p + 136)
        var source := data.decode_u32(p + 140)
        if (kind == 2 or kind > 3 or overlay > 2
                or data.decode_s32(p + 116) != 0 or data.decode_s32(p + 120) != 0
                or data.decode_s32(p + 124) != 960 or data.decode_s32(p + 128) != 540):
            return -1
        if overlay == 2:
            if secondary or source != 0: return -1
            continue
        if path_packet:
            if source != 6: return i if secondary and source == 7 else -1
        elif source != 3:
            return i if secondary and source in [1, 2] else -1
        secondary = true
    return -1

func init(device: RenderingDevice, program: RID, fmt: int) -> void:
    rd = device
    shader = program
    fb_format = fmt

func pipeline(state: int, cull: int, bias: bool, footprint := 1, keep_distance := false,
        mark_effect := false) -> RID:
    if footprint < 1 or footprint > 3: return RID()
    var key := (state & 0x301ff) | (cull << 18) | (int(bias) << 20) | ((footprint - 1) << 21)
    if keep_distance: key |= 1 << 23
    if mark_effect: key |= 1 << 24
    if cache.has(key):
        return cache[key]
    var src := state & 15
    var dst := (state >> 4) & 15
    var blend := src != 0 or dst != 0
    if blend and (src < 1 or src > 9 or dst < 1 or dst > 8):
        return RID()
    var raster := RDPipelineRasterizationState.new()
    raster.front_face = RenderingDevice.POLYGON_FRONT_FACE_COUNTER_CLOCKWISE
    raster.cull_mode = RenderingDevice.POLYGON_CULL_DISABLED
    if cull == 1: raster.cull_mode = RenderingDevice.POLYGON_CULL_FRONT
    if cull == 2: raster.cull_mode = RenderingDevice.POLYGON_CULL_BACK
    raster.depth_bias_enabled = bias
    raster.depth_bias_slope_factor = -float(footprint)
    raster.depth_bias_constant_factor = -2.0
    var depth := RDPipelineDepthStencilState.new()
    depth.enable_depth_test = (state & 0x10000) == 0
    depth.enable_depth_write = depth.enable_depth_test and (state & 0x100) != 0
    depth.depth_compare_operator = RenderingDevice.COMPARE_OP_EQUAL if state & 0x20000 else RenderingDevice.COMPARE_OP_LESS_OR_EQUAL
    var a := RDPipelineColorBlendStateAttachment.new()
    # The scene is an opaque window. Preserve clear alpha while blending source coverage into RGB.
    a.write_a = false
    a.enable_blend = blend
    if blend:
        var factors := [RenderingDevice.BLEND_FACTOR_ZERO, RenderingDevice.BLEND_FACTOR_ONE,
            RenderingDevice.BLEND_FACTOR_DST_COLOR, RenderingDevice.BLEND_FACTOR_ONE_MINUS_DST_COLOR,
            RenderingDevice.BLEND_FACTOR_SRC_ALPHA, RenderingDevice.BLEND_FACTOR_ONE_MINUS_SRC_ALPHA,
            RenderingDevice.BLEND_FACTOR_DST_ALPHA, RenderingDevice.BLEND_FACTOR_ONE_MINUS_DST_ALPHA,
            RenderingDevice.BLEND_FACTOR_SRC_ALPHA_SATURATE]
        a.src_color_blend_factor = factors[src-1]
        factors[2] = RenderingDevice.BLEND_FACTOR_SRC_COLOR
        factors[3] = RenderingDevice.BLEND_FACTOR_ONE_MINUS_SRC_COLOR
        a.dst_color_blend_factor = factors[dst-1]
        a.src_alpha_blend_factor = RenderingDevice.BLEND_FACTOR_ONE
        a.dst_alpha_blend_factor = RenderingDevice.BLEND_FACTOR_ONE_MINUS_SRC_ALPHA
    var color := RDPipelineColorBlendState.new()
    var distance := RDPipelineColorBlendStateAttachment.new()
    if keep_distance:
        distance.write_r = false
        # A tracked overlay must also preserve any earlier untracked effect.
        distance.write_g = mark_effect
    color.attachments = [a, distance]
    var rid := rd.render_pipeline_create(shader,fb_format,RenderingDevice.INVALID_ID,RenderingDevice.RENDER_PRIMITIVE_TRIANGLES,raster,RDPipelineMultisampleState.new(),depth,color)
    if rid.is_valid(): cache[key] = rid
    return rid

func close() -> void:
    for key in cache: rd.free_rid(cache[key])
    cache.clear()
