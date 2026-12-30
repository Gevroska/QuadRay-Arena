# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

const HudLayout := preload("res://hud_layout.gd")
const Pipelines := preload("res://native_pipeline.gd")

var rd: RenderingDevice
var target: RID
var zbuffer: RID
var distance_tex: RID
var mask: RID
var rt: RefCounted
var path_view: Variant = null
# Optional raster camera consumer. Never installed on the path route.
var raster_sr: Variant = null
var raster_active := false
# Written by the render thread. The desktop copies these values during
# completion, while the next submission is still blocked by pending.
var frame_route := ""
var frame_sizes := Vector4i.ZERO
var fb: RID
var shader: RID
var mesh: RID
var mesh_set: RID
var pipelines := Pipelines.new()
var images := {}
var samplers := {}
# Before registration, provide a render-thread callback returning null, R8
# roughness, or matching R8 roughness and metallic planes with optional
# interleaved normal_xy (+U,+V, neutral 128). No CPU bytes are retained.
var roughness_source: Callable
# Optional render-thread override (image ID, original size, shader use ID).
# Keep the provider stable for the generation. Null means no response.
var material_use_source: Callable
# View-space direction toward a white light (right, up, forward), then intensity.
var material_light := Vector4.ZERO
var _roughness: Dictionary[int, RID] = {}
var _normal_maps: Dictionary[int, bool] = {}
class MaterialUse:
    var texture: RID
    var binding: RID
    var mapped := false

var _uses: Dictionary[Vector2i, MaterialUse] = {}
# Bound both rejected pairs and successful base-level response uploads by
# the static scene limits. Mip chains use the original sampler policy.
const MAX_USE_PAIRS := 8192
const MAX_USE_TEXELS := 8192 * 8192
var _use_texels := 0
var _use_epoch := 0
var _use_provider: Callable
var cumulative := PackedInt64Array([0,0,0,0,0,0,0,0])
var _reported_sky := false
var _reported_detail := false
var rendered := 0
var triangles := 0
var failed := false
var total_work := 0
var callback: Callable
var sight_frame: Callable

func fail(reason: String) -> void:
    failed = true
    print("QR_NATIVE_FAIL ",reason)
    callback.call_deferred(RID(),-1)

# Scene size v1. The owner snapshots the physical window at match start.
# The render thread owns all attachments until this renderer retires.
var extent := Vector2i.ZERO
# Set by the desktop before initialization. Immutable for the match.
var hud_scale := 1.0

static func scene_extent(window_pixels: Vector2i) -> Vector2i:
    var scale := clampi(mini(window_pixels.x / 16, window_pixels.y / 9), 60, 480)
    return Vector2i(16, 9) * scale

static func allocation_sizes(window_pixels: Vector2i) -> Array[Vector2i]:
    var sizes: Array[Vector2i] = [scene_extent(window_pixels)]
    for width: int in [3840, 2560, 1920, 1280, 960]:
        if width < sizes.back().x:
            sizes.append(Vector2i(width, width * 9 / 16))
    return sizes

func _free_targets() -> void:
    for rid: RID in [fb, mask, distance_tex, zbuffer, target]:
        if rid.is_valid(): rd.free_rid(rid)
    fb = RID()
    mask = RID()
    distance_tex = RID()
    zbuffer = RID()
    target = RID()
    extent = Vector2i.ZERO

func _allocate_targets(size: Vector2i) -> bool:
    var fmt := RDTextureFormat.new()
    fmt.width = size.x
    fmt.height = size.y
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_COLOR_ATTACHMENT_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
    target = rd.texture_create(fmt,RDTextureView.new())
    fmt.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
    distance_tex = rd.texture_create(fmt,RDTextureView.new())
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
    mask = rd.texture_create(fmt,RDTextureView.new())
    fmt.format = RenderingDevice.DATA_FORMAT_D32_SFLOAT
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
    zbuffer = rd.texture_create(fmt,RDTextureView.new())
    for image: RID in [target, distance_tex, mask, zbuffer]:
        if not image.is_valid(): return false
    fb = rd.framebuffer_create([target,distance_tex,zbuffer])
    return fb.is_valid()

# Standalone comparison and capture probes retain their reference size.
func init(cb: Callable, window_pixels := Vector2i(960, 540)) -> void:
    callback = cb
    rd = RenderingServer.get_rendering_device()
    var source := RDShaderSource.new()
    source.source_vertex = FileAccess.get_file_as_string("res://scene.vert")
    source.source_fragment = FileAccess.get_file_as_string("res://scene.frag")
    var code := rd.shader_compile_spirv_from_source(source)
    if code.compile_error_vertex != "" or code.compile_error_fragment != "":
        fail(code.compile_error_vertex+code.compile_error_fragment)
        return
    shader = rd.shader_create_from_spirv(code)
    if not shader.is_valid():
        fail("shader")
        return
    for size in allocation_sizes(window_pixels):
        if _allocate_targets(size):
            extent = size
            break
        _free_targets()
    if not fb.is_valid():
        fail("framebuffer")
        return
    print("QR_NATIVE_TARGET ", extent.x, "x", extent.y, " fallback=", extent != scene_extent(window_pixels))
    mesh = rd.storage_buffer_create(64 + 16777216)
    if not mesh.is_valid():
        fail("geometry buffer")
        return
    var attr := RDUniform.new()
    attr.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
    attr.binding = 0
    attr.add_id(mesh)
    mesh_set = rd.uniform_set_create([attr],shader,2)
    if not mesh_set.is_valid():
        fail("geometry binding")
        return
    pipelines.init(rd,shader,rd.framebuffer_get_format(fb))
    callback.call_deferred(target,0)

func register_image(id: int, b: PackedByteArray) -> bool:
    if images.has(id) or b.size() < 20: return false
    var w := b.decode_u32(0)
    var h := b.decode_u32(4)
    if w < 1 or h < 1 or w > 8192 or h > 8192 or b.size() != w*h*4+16: return false
    var edge := b.decode_u32(8)
    var mip := b.decode_u32(12)
    if edge > 1 or mip > 1: return false
    var key := edge + 2*mip
    if not samplers.has(key):
        var state := RDSamplerState.new()
        state.mag_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
        state.min_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
        state.mip_filter = RenderingDevice.SAMPLER_FILTER_LINEAR
        state.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE if edge else RenderingDevice.SAMPLER_REPEAT_MODE_REPEAT
        state.repeat_v = state.repeat_u
        state.max_lod = 16.0 if mip else 0.0
        samplers[key] = rd.sampler_create(state)
    var img := Image.create_from_data(w,h,false,Image.FORMAT_RGBA8,b.slice(16))
    if mip and img.generate_mipmaps() != OK: return false
    var fmt := RDTextureFormat.new()
    fmt.width = w
    fmt.height = h
    fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
    fmt.mipmaps = img.get_mipmap_count()+1
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    var tex := rd.texture_create(fmt,RDTextureView.new(),[img.get_data()])
    if not tex.is_valid(): return false
    var u := _sampled(0, samplers[key], tex)
    var response := RID()
    if not material_use_source.is_valid() and roughness_source.is_valid():
        response = _response_image(roughness_source.call(id, Vector2i(w,h)), w, h, mip != 0)
    var r := _sampled(1, samplers[key], response if response.is_valid() else tex)
    var a := rd.uniform_set_create([u,r],shader,0)
    var bset := rd.uniform_set_create([u],shader,1)
    if not a.is_valid() or not bset.is_valid():
        for rid: RID in [a,bset,response,tex]:
            if rid.is_valid(): rd.free_rid(rid)
        return false
    if response.is_valid():
        _roughness[id] = response
        if rd.texture_get_format(response).format == RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM:
            _normal_maps[id] = true
    images[id] = [tex,a,bset,Vector3i(w,h,key)]
    return true

static func _sampled(binding: int, sampler: RID, texture: RID) -> RDUniform:
    var uniform := RDUniform.new()
    uniform.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
    uniform.binding = binding
    uniform.add_id(sampler)
    uniform.add_id(texture)
    return uniform

static func _pack_response(planes: Dictionary, count: int) -> PackedByteArray:
    var mapped := planes.has("normal_xy")
    if (planes.size() != 2 + int(mapped) or not planes.get("roughness") is PackedByteArray
            or not planes.get("metallic") is PackedByteArray):
        return PackedByteArray()
    var roughness: PackedByteArray = planes["roughness"]
    var metallic: PackedByteArray = planes["metallic"]
    if roughness.size() != count or metallic.size() != count: return PackedByteArray()
    var xy: PackedByteArray
    if mapped:
        if not planes["normal_xy"] is PackedByteArray: return PackedByteArray()
        xy = planes["normal_xy"]
        if xy.size() != 2*count: return PackedByteArray()
    var stride := 4 if mapped else 2
    var bytes := PackedByteArray()
    if bytes.resize(stride*count) != OK: return PackedByteArray()
    for i in count:
        var offset := stride*i
        bytes[offset] = roughness[i]
        bytes[offset+1] = metallic[i]
        if mapped:
            bytes[offset+2] = xy[2*i]
            bytes[offset+3] = xy[2*i+1]
    return bytes

func _response_image(source: Variant, w: int, h: int, mip: bool) -> RID:
    var bytes: PackedByteArray
    var image_format := Image.FORMAT_R8
    var fmt := RDTextureFormat.new()
    fmt.format = RenderingDevice.DATA_FORMAT_R8_UNORM
    if source is Dictionary:
        bytes = _pack_response(source, w*h)
        if bytes.is_empty(): return RID()
        if source.has("normal_xy"):
            image_format = Image.FORMAT_RGBA8
            fmt.format = RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
        else:
            image_format = Image.FORMAT_RG8
            fmt.format = RenderingDevice.DATA_FORMAT_R8G8_UNORM
    elif source is PackedByteArray and source.size() == w*h:
        bytes = source
    else:
        return RID()
    var img := Image.create_from_data(w,h,false,image_format,bytes)
    if img == null or img.is_empty(): return RID()
    if mip and img.generate_mipmaps() != OK: return RID()
    fmt.width = w
    fmt.height = h
    fmt.mipmaps = img.get_mipmap_count()+1
    fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    if not rd.texture_is_format_supported_for_usage(fmt.format, fmt.usage_bits): return RID()
    return rd.texture_create(fmt,RDTextureView.new(),[img.get_data()])

func _lit() -> bool:
    return (material_light.is_finite() and material_light.w > 0.0
            and material_light.w <= 64.0 and Vector3(material_light.x,
            material_light.y,material_light.z).is_normalized())

static func _material_draw(data: PackedByteArray, p: int) -> bool:
    if (data.decode_u32(60) != 0x51520404 or data.decode_u32(p+140) != 1
            or data.decode_u32(p+136) != 0 or data.decode_u32(p+92) != 0
            or data.decode_u32(p+80) != 0x100 or data.decode_u32(p+108) != 0
            or not _full_world_view(data, p)): return false
    # The response is bound to the primary image. Modulation can retain
    # a separate lightmap without borrowing its sampler for the highlight.
    var combine := data.decode_u32(p + 84)
    var secondary := data.decode_u32(p + 100)
    return (combine == 0 and secondary == 0) or (combine == 1 and secondary != 0)

func _clear_uses() -> void:
    for entry: MaterialUse in _uses.values():
        if entry == null: continue
        rd.free_rid(entry.binding)
        rd.free_rid(entry.texture)
    _uses.clear()
    _use_texels = 0
    _use_provider = Callable()
    _use_epoch = 0

# Run before either world draw list opens. Cache misses as well as successes.
func prepare_material_uses(data: PackedByteArray, first: int, count: int) -> void:
    if not material_use_source.is_valid() and _uses.is_empty(): return
    var epoch := data.decode_u32(56)
    if epoch != _use_epoch or material_use_source != _use_provider:
        _clear_uses()
        _use_provider = material_use_source
        _use_epoch = epoch
    if (not _use_provider.is_valid() or not epoch or epoch > 0x7fffffff
            or data.decode_u32(60) != 0x51520404 or not _lit()): return
    for i in count:
        var p := first + i * 144
        var tag := data.decode_u32(p+88)
        if tag <= 0x51550000 or tag > 0x5155ffff: continue
        var id := data.decode_u32(p+96)
        var key := Vector2i(id, tag & 0xffff)
        if (_uses.has(key) or not images.has(id) or not _material_draw(data,p)
                or data.decode_u32(p+132) != 0): continue
        if _uses.size() >= MAX_USE_PAIRS: break
        _uses[key] = null
        var info: Vector3i = images[id][3]
        if info.x * info.y > MAX_USE_TEXELS - _use_texels: continue
        var source: Variant = _use_provider.call(id,Vector2i(info.x,info.y),key.y)
        var texture := _response_image(source, info.x, info.y, (info.z & 2) != 0)
        if not texture.is_valid(): continue
        var sampler: RID = samplers[info.z]
        var binding := rd.uniform_set_create([_sampled(0,sampler,images[id][0]),
                _sampled(1,sampler,texture)],shader,0)
        if not binding.is_valid():
            rd.free_rid(texture)
            continue
        var entry := MaterialUse.new()
        entry.texture = texture
        entry.binding = binding
        entry.mapped = rd.texture_get_format(texture).format == RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
        _uses[key] = entry
        _use_texels += info.x * info.y

# Expand only the GPU copy. Byte 88 in the transport is never a GPU flag.
func material_push(pc: PackedByteArray, data: PackedByteArray, p: int, id: int, enhanced: bool) -> void:
    pc.resize(128)
    if not enhanced: return
    var tag := data.decode_u32(p+88)
    var mapped := false
    if tag:
        if (tag <= 0x51550000 or tag > 0x5155ffff or data.decode_u32(p+132) != 0
                or not material_use_source.is_valid() or _use_provider != material_use_source
                or data.decode_u32(56) != _use_epoch): return
        var entry: MaterialUse = _uses.get(Vector2i(id, tag & 0xffff))
        if entry == null: return
        mapped = entry.mapped
    else:
        if material_use_source.is_valid() or not _roughness.has(id): return
        mapped = _normal_maps.has(id)
    if not _lit() or not _material_draw(data,p): return
    pc.encode_u32(88, pc.decode_u32(88) | 8 | (16 if mapped else 0))
    for k in 4: pc.encode_float(112 + k*4, material_light[k])

func material_set(pc: PackedByteArray, data: PackedByteArray, p: int, id: int) -> RID:
    if pc.decode_u32(88) & 8 and data.decode_u32(p+88):
        return _uses[Vector2i(id, data.decode_u32(p+88) & 0xffff)].binding
    return images[id][1]

# A single-texture world glow has a spare sampler. Its full viewport
# lets the draw carry the exact guide transform.
static func _can_guide_glow(data: PackedByteArray, p: int) -> bool:
    return (data.decode_u32(p + 84) == 0 and data.decode_u32(p + 100) == 0
            and _full_world_view(data, p))

static func _full_world_view(data: PackedByteArray, p: int) -> bool:
    return (data.decode_float(p + 64) == 0.0 and data.decode_float(p + 68) == 1.0
            and data.decode_s32(p + 116) == 0 and data.decode_s32(p + 120) == 0
            and data.decode_s32(p + 124) == 960 and data.decode_s32(p + 128) == 540)

# Projected impact marks share depth with the receiver. A single display
# pixel of slope bias can lose alternating rows to a coarser traced sample.
static func _projected_mark(data: PackedByteArray, p: int) -> bool:
    var state := data.decode_u32(p + 80)
    return ((state == 0x41 or state == 0x65) and data.decode_u32(p + 92) == 0
            and data.decode_u32(p + 96) != 0 and data.decode_u32(p + 108) == 1
            and data.decode_u32(p + 132) == 0 and data.decode_u32(p + 136) == 1
            and data.decode_u32(p + 140) == 7 and _can_guide_glow(data, p))

# The native animation pass uses the same triangles as the opaque surface.
# Raster and ray depths round differently even on a flat panel. Reuse the
# polygon-offset pipeline only for an immediate same-surface additive pass.
static func _surface_detail(data: PackedByteArray, p: int, first: int) -> bool:
    if p <= first or data.decode_u32(p+92) != 3 or data.decode_u32(p+132) != 0:
        return false
    # Depth-one clouds may use the same opaque/additive pairing. Pulling
    # them forward defeats even the closest representable far-plane hit.
    if data.decode_float(p + 64) == 1.0 and data.decode_float(p + 68) == 1.0: return false
    # Kind 3 includes ONE/ONE and SRC_ALPHA/ONE. A matched alpha-scaled
    # glow needs the same sky rejection. Leave other alpha effects alone.
    var state := data.decode_u32(p + 80)
    if (state & 0x301ff) != 0x22 and (state != 0x25 or not _can_guide_glow(data, p)):
        return false
    var prev := p - 144
    var prior := data.decode_u32(prev + 80)
    if prior in [0x22, 0x25]:
        # A second animated additive pass can share the same opaque base.
        # Validate its positions and state against the first glow as well.
        if (p < first + 288 or data.decode_u32(prev + 92) != 3
                or data.decode_u32(prev - 144 + 80) in [0x22, 0x25]
                or state not in [0x22, 0x25]
                or not _surface_detail(data, prev, first)):
            return false
        return _static_layers(data, prev, first, [prior, state], 3, 3)
    if prior in [0x53, 0x13]:
        # Split lightmap and diffuse. Bias only the glow on this surface.
        if p < first + 288 or p + 144 > data.size() or state not in [0x22, 0x25]: return false
        var diffuse := data.decode_u32(prev + 96)
        var baked := data.decode_u32(prev - 144 + 96)
        var glow := data.decode_u32(p + 96)
        return (baked != diffuse and baked != glow and diffuse != glow
                and _static_layers(data, p - 288, first, [0x100, prior, state], 3))
    var count := data.decode_u32(p+112)
    if (data.decode_u32(p+136) != 0
            or data.decode_u32(prev+92) != 0 or data.decode_u32(prev+136) != 0
            or (data.decode_u32(prev+80) & 0x301ff) != 0x100
            or count == 0 or count != data.decode_u32(prev+112)
            or data.slice(p,p+72) != data.slice(prev,prev+72)
            or data.slice(p+116,p+132) != data.slice(prev+116,prev+132)):
        return false
    var a := 64 + int(data.decode_float(prev+72)) * 32
    var b := 64 + int(data.decode_float(p+72)) * 32
    if a < 64 or b < 64 or maxi(a,b) + count * 32 > first: return false
    # Positions match, while animation changes UVs, colors and texture handles.
    return _same_positions(data, first, a, b, count)

# Compare position bits only. Animated UVs and colors may differ. The
# optional native helper borrows the packet until this call returns.
static func _same_positions(data: PackedByteArray, first: int, a: int, b: int, count: int) -> bool:
    if (first > data.size() or first % 32 or a < 64 or b < 64 or a % 32 or b % 32
            or count <= 0 or count > (first - maxi(a, b)) / 32):
        return false
    if ClassDB.class_exists(&"QRScenePacketV1"):
        return ClassDB.class_call_static(&"QRScenePacketV1", &"same_positions", data, first, a, b, count) == true
    for offset in range(0, count * 32, 32):
        for axis in [0, 4, 8]:
            if data.decode_u32(a + offset + axis) != data.decode_u32(b + offset + axis): return false
    return true

# A moving opaque background, two straight-alpha details and a stationary
# mask followed by a destination-alpha lightmap filter. Only the two inner
# draws are missing from the ray material. Require a single shared surface.
static func _alpha_cover(data: PackedByteArray, p: int, first: int) -> int:
    if p < first + 4 * 144 or p + 144 > data.size() or data.decode_u32(p + 80) != 0x83:
        return -1
    # World layer v1. A zero from a legacy packet or an omitted cover
    # cannot authorize replay just because the draws use matching states.
    if data.decode_float(p + 76) != data.decode_u32(p - 144 + 96): return -1
    if _static_layers(data, p - 576, first, [0x100, 0x65, 0x65, 0x65, 0x83], 0):
        return p - 144
    return -1

# Callers supply a bounded draw range. Require consecutive static triangles
# with identical positions and projections. UVs, colors and images may differ.
static func _static_layers(data: PackedByteArray, base: int, first: int,
        states: Array, last_kind: int, first_kind := 0) -> bool:
    var layers := states.size()
    var count := data.decode_u32(base + 112)
    var start := data.decode_float(base + 72)
    if (count == 0 or count % 3 or not is_finite(start) or start != floorf(start)
            or start < 0 or start + count * layers > (first - 64) / 32):
        return false
    for i in layers:
        var q := base + i * 144
        if (data.decode_u32(q + 80) != states[i]
                or data.decode_float(q + 72) != start + i * count
                or data.decode_u32(q + 112) != count
                or data.decode_u32(q + 92) != (last_kind if i == layers - 1 else first_kind)
                or data.decode_u32(q + 132) or data.decode_u32(q + 136)
                or data.decode_u32(q + 84) or data.decode_u32(q + 100)
                or not data.decode_u32(q + 96) or data.decode_u32(q + 108)
                or data.decode_u32(q + 104) != data.decode_u32(base + 104)
                or data.decode_float(q + 64) != 0.0 or data.decode_float(q + 68) != 1.0
                or data.slice(q, q + 64) != data.slice(base, base + 64)
                or data.slice(q + 116, q + 132) != data.slice(base + 116, base + 132)):
            return false
    var a := 64 + int(start) * 32
    for i in range(1, layers):
        var b := a + i * count * 32
        if not _same_positions(data, first, a, b, count): return false
    return true

# All eligible depth-tested sky layers still replay, including clouds and suns.
static func _raster_sky(data: PackedByteArray, p: int) -> bool:
    return (data.decode_u32(p+92) != 2 and data.decode_u32(p+136) != 2
            and data.decode_float(p+68) == 1.0 and data.decode_float(p+64) == 1.0
            and not data.decode_u32(p+132) and not (data.decode_u32(p+80) & 0x10000)
            and data.decode_u32(p+112) > 0)

# Only an opaque base replaces the primary environment. A cloud, cutout
# or additive sun alone still needs the destination below it. The packet
# viewport is in engine pixels even when the presentation size differs.
static func _opaque_sky(data: PackedByteArray, p: int) -> bool:
    if not _raster_sky(data, p): return false
    var state := data.decode_u32(p + 80)
    # No blending or ONE/ZERO. Any alpha test can leave holes.
    var blend := state & 0xff
    return ((blend == 0 or blend == 0x12) and (state & 0x70000000) == 0
            and data.decode_s32(p + 116) == 0 and data.decode_s32(p + 120) == 0
            and data.decode_s32(p + 124) == 960 and data.decode_s32(p + 128) == 540)

func _begin_path(snapshot: Dictionary, raster_sky: bool, sky_ready: bool) -> bool:
    if path_view == null: return false
    if not sky_ready: return path_view.skip_sky()
    return path_view.begin(rd, fb, extent, snapshot, raster_sky)

func draw(data: PackedByteArray, new_images: Dictionary, mode: String, snapshot: Dictionary = {}) -> void:
    if failed: return
    var start := Time.get_ticks_usec()
    if mode == "rt" and rt == null and raster_sr == null:
        rt = preload("res://native_trace.gd").new()
        if not rt.start(distance_tex,mask,extent):
            rt.close()
            rt = null
            fail("ray initialization")
            return
    for id in new_images:
        if not register_image(id,new_images[id]):
            fail("texture")
            return
    var count := data.decode_u32(4)
    var length := data.decode_u32(8)
    # Upload the header with the vertices to avoid a full scene copy.
    # scene.vert skips the header for both the main and cover vertex reads.
    if (length > 16777216 or data.size() < 64 + length
            or rd.buffer_update(mesh, 0, 64 + length, data) != OK):
        fail("vertex buffer")
        return
    var p := length+64
    # The traced scene contains only the main eye. Keep the mirror's
    # effects, sky and coverage out of it, including adjacent-pass lookups.
    var primary := Pipelines.main_depth_reset(data, p, count)
    var first_primary := p + 144 * maxi(primary, 0)
    var states: Array[RID] = []
    var detail_states: Dictionary[int,RID] = {}
    var glow: Dictionary[int,bool] = {}
    var masks: Dictionary[int,int] = {}
    var raster_sky := false
    var sky_ready := true
    # Keep the raster states intact until the path presenter has succeeded.
    # A later cover can still promote an earlier draw into the replay list.
    var replay := PackedByteArray()
    var footprint := 1
    var prev_state := -1
    var prev_cull := -1
    var prev_bias := false
    var base := RID()
    if p + count * 144 > data.size():
        fail("draw table")
        return
    states.resize(count)
    var trace_size := extent
    if path_view != null:
        if path_view.has_method(&"adapt_sr"): path_view.adapt_sr(rd, extent, snapshot)
        trace_size = path_view._trace_extent(extent, snapshot.get("epoch", 0), rd)
        replay.resize(count)
        replay.fill(0)
        # Bound nearest-depth displacement using this frame's adaptive size.
        footprint = clampi(ceili(maxf(float(extent.x)/trace_size.x, float(extent.y)/trace_size.y)), 1, 3)
    for i in count:
        # Only the renderer can select the cover and depth-guide modes.
        if data.decode_u32(p + 84) > 3:
            fail("texture combination")
            return
        var state := data.decode_u32(p+80)
        var cull := data.decode_u32(p+104)
        var bias := data.decode_u32(p+108) != 0
        if state != prev_state or cull != prev_cull or bias != prev_bias:
            base = pipelines.pipeline(state, cull, bias)
            if not base.is_valid():
                fail("pipeline %d %d %d" % [state, cull, data.size()])
                return
            prev_state = state
            prev_cull = cull
            prev_bias = bias
        states[i] = base
        if path_view == null or i < primary or data.decode_u32(p+132):
            p += 144
            continue
        var kind := data.decode_u32(p+92)
        var overlay := data.decode_u32(p+136)
        var far_depth := data.decode_float(p+68)
        var sky := (kind != 2 and overlay != 2 and far_depth == 1.0 and data.decode_float(p+64) == 1.0)
        if sky:
            # Even additive clouds must test depth. Never replay a biased sky.
            if _raster_sky(data, p):
                replay[i] = 2
                if not raster_sky: raster_sky = _opaque_sky(data, p)
                if bias:
                    var unbiased := pipelines.pipeline(state, cull, false)
                    if unbiased.is_valid(): detail_states[i] = unbiased
                    else: sky_ready = false
        elif overlay or kind == 2 or kind == 3 or (far_depth > 0.0 and far_depth < 0.99):
            replay[i] = 1
        if state == 0x83:
            var cover := _alpha_cover(data,p,first_primary)
            if cover >= 0:
                var inner := pipelines.pipeline(0x65, cull, true, footprint)
                if inner.is_valid():
                    for index in range(i - 3, i - 1):
                        replay[index] = 1
                        masks[index] = cover
                        detail_states[index] = inner
        if (kind == 3 and not sky and _surface_detail(data,p,first_primary)) or (
                kind == 0 and bias and _projected_mark(data, p)):
            # A biased decal may sit slightly above its receiver. Only
            # paired surface glows guarantee matching guide depth.
            if kind == 3 and _can_guide_glow(data, p):
                glow[i] = true
            var detail := pipelines.pipeline(state, cull, true, footprint)
            if detail.is_valid(): detail_states[i] = detail
        p += 144
    var layout := HudLayout.plan(data, hud_scale, extent)
    var sight := -1
    if sight_frame.is_valid():
        for key: int in layout:
            if data.decode_u32(key+140) != HudLayout.SIGHT or data.decode_u32(key+112) != 6:
                continue
            if not layout[key][0].present_last: continue
            var start_vertex: int = layout[key][0].first
            var size := HudLayout._quad(data, start_vertex).size * Vector2(0.75, 1.0) * hud_scale
            if size.x <= 0 or size.y <= 0 or maxf(size.x, size.y) > 240: continue
            sight = key
            var image: RID = images[data.decode_u32(key+96)][0]
            sight_frame.call_deferred(image, size, data.decode_u32(64+start_vertex*32+28))
            break
        if sight < 0: sight_frame.call_deferred(RID(), Vector2.ZERO, 0)
    var traced := _begin_path(snapshot, raster_sky, sky_ready)
    var coverage := RID()
    var jitter := Vector2.ZERO
    if traced and not glow.is_empty() and path_view.has_method("detail_coverage"):
        coverage = path_view.detail_coverage(shader)
        jitter = path_view.detail_jitter()
    raster_active = path_view == null and raster_sr != null and raster_sr.begin(self, data, mode, snapshot)
    if not raster_active and mode == "enhanced":
        prepare_material_uses(data, length+64, count)
    var dl := rd.draw_list_begin(fb,RenderingDevice.DRAW_CLEAR_ALL,PackedColorArray([Color(0.015,0.024,0.033,1),Color(0,0,0,0)]),1.0,0)
    if dl == RenderingDevice.INVALID_ID:
        fail("draw list")
        return
    if (raster_active and not raster_sr.draw(dl)) or (traced and not path_view.draw(dl, snapshot)):
        # A failed presenter may already have drawn. Clear before replaying
        # the original packet once, without re-registering images or sight.
        rd.draw_list_end()
        if raster_active: raster_sr.close()
        raster_active = false
        traced = false
        dl = rd.draw_list_begin(fb, RenderingDevice.DRAW_CLEAR_ALL,
                PackedColorArray([Color(0.015,0.024,0.033,1), Color(0,0,0,0)]), 1.0, 0)
        if dl == RenderingDevice.INVALID_ID:
            fail("raster fallback")
            return
    var last := RID()
    var first_draw: int = raster_sr.split if raster_active else 0
    p = length+64 + 144 * first_draw
    var reset_draw := -1 if traced or raster_active else primary
    for i in range(first_draw, count):
        if i == reset_draw:
            rd.draw_list_end()
            dl = rd.draw_list_begin(fb, RenderingDevice.DRAW_CLEAR_DEPTH, PackedColorArray(), 1.0, 0)
            if dl == RenderingDevice.INVALID_ID:
                fail("world depth")
                return
            last = RID()
        if p == sight:
            p += 144
            continue
        if traced:
            if replay[i] == 0:
                p += 144
                continue
            var sky := replay[i] == 2
            if detail_states.has(i):
                states[i] = detail_states[i]
                if not sky and not _reported_detail:
                    print("QR_PATH_DETAIL coplanar")
                    _reported_detail = true
            if sky and not _reported_sky:
                print("QR_PATH_SKY depth_tested")
                _reported_sky = true
        var first := data.decode_u32(p+96)
        var second := data.decode_u32(p+100)
        if traced and masks.has(i): second = data.decode_u32(masks[i] + 96)
        if not second: second = first
        if states[i] != last:
            rd.draw_list_bind_render_pipeline(dl,states[i])
            last = states[i]
            rd.draw_list_bind_uniform_set(dl,mesh_set,2)
        var guided := traced and coverage.is_valid() and glow.has(i) and not layout.has(p)
        rd.draw_list_bind_uniform_set(dl,coverage if guided else images[second][2],1)
        var pc := data.slice(p,p+112)
        if traced and masks.has(i):
            # Mode four borrows only the cover UVs, for this draw list.
            pc.encode_float(76, data.decode_float(masks[i] + 72))
            pc.encode_u32(84, 4)
        var status := layout.has(p) and data.decode_u32(p+136) == 2
        if status:
            # Reserve the nearest depth range for small 3D status subviews.
            pc.encode_float(64, pc.decode_float(64) * 0.0001)
            pc.encode_float(68, pc.decode_float(68) * 0.0001)
        pc.encode_u32(88, 2 if status else int(mode!="faithful"))
        material_push(pc, data, p, first, mode == "enhanced" and not traced and not layout.has(p))
        rd.draw_list_bind_uniform_set(dl,material_set(pc, data, p, first),0)
        if layout.has(p):
            for span: HudLayout.Span in layout[p]:
                pc.encode_float(72, float(span.first))
                for k in 4:
                    pc.encode_float(96+k*4, span.viewport[k])
                rd.draw_list_set_push_constant(dl,pc,128)
                rd.draw_list_draw(dl,false,1,span.count)
        else:
            if guided:
                pc.encode_u32(84, 5)
                pc.encode_float(96, jitter.x)
                pc.encode_float(100, jitter.y)
                pc.encode_float(104, extent.x)
                pc.encode_float(108, extent.y)
            else:
                for k in 4:
                    pc.encode_float(96+k*4,float(data.decode_s32(p+116+k*4)))
            rd.draw_list_set_push_constant(dl,pc,128)
            rd.draw_list_draw(dl,false,1,data.decode_u32(p+112))
        p += 144
    rd.draw_list_end()
    if traced: path_view.end_timing(snapshot)
    if raster_active and raster_sr.controller:
        raster_sr.controller.call(&"raster_end", raster_sr.epoch, raster_sr.camera.reset)
    if mode=="rt" and not raster_active and data.decode_u32(48)>=64:
        if not rt:
            rt = preload("res://native_trace.gd").new()
            if not rt.start(distance_tex, mask, extent):
                rt.close()
                rt = null
                fail("ray initialization")
                return
        var n := data.decode_s32(p+56)
        if n>0 and n<=36864 and n%3==0 and data.decode_s32(p+60)==0:
            if not rt.cast_frame(data.slice(p),n):
                fail("dispatch")
                return
    frame_route = ""
    frame_sizes = Vector4i.ZERO
    var actual_input := Vector2i.ZERO
    if raster_active:
        frame_route = "SR requested"
        actual_input = raster_sr.input_size
    elif traced and path_view.has_method("presented_route"):
        frame_route = path_view.presented_route()
        if frame_route.is_empty() and path_view.has_method(&"reconstruction_note"):
            frame_route = path_view.reconstruction_note()
        # A deferred provider cannot yet confirm which image the GPU used.
        # The completed trace size is known independently of that decision.
        if frame_route.is_empty() and path_view.has_method(&"adaptive_status"):
            var state: Dictionary = path_view.adaptive_status()
            if state.target_fps > 0: frame_route = "Trace"
        if not frame_route.is_empty(): actual_input = path_view.presented_input()
    if not frame_route.is_empty():
        frame_sizes = Vector4i(actual_input.x, actual_input.y, extent.x, extent.y)
    rendered += 1
    triangles += length/96
    total_work += Time.get_ticks_usec()-start
    for k in 8: cumulative[k] += data.decode_u32(12+k*4)
    if rendered == 1 or rendered % 500 == 0: report()
    callback.call_deferred(target,rendered)

func report() -> void:
    if rt: print("QR_CAST ",rt.dispatches," positive=",rt.illuminated," peak=",rt.max_hits)
    print("QR_NATIVE frames=",rendered," triangles=",triangles," textures=",images.size()," pipelines=",pipelines.cache.size()," counts=",cumulative," mean_us=",total_work/maxi(1,rendered))

func close() -> void:
    report()
    if not rd: return
    if raster_sr != null: raster_sr.close()
    if path_view != null: path_view.close()
    if rt: rt.close()
    pipelines.close()
    _clear_uses()
    material_use_source = Callable()
    for id in images:
        for i in [1,2,0]: rd.free_rid(images[id][i])
    for rid: RID in _roughness.values(): rd.free_rid(rid)
    _roughness.clear()
    _normal_maps.clear()
    roughness_source = Callable()
    images.clear()
    for key in samplers: rd.free_rid(samplers[key])
    _free_targets()
    for rid: RID in [mesh_set,mesh,shader]:
        if rid.is_valid(): rd.free_rid(rid)
    callback = Callable()
    sight_frame = Callable()
