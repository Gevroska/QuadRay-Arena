# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Full scene v1. Use on the main RenderingDevice render thread, outside any
# active lists. The caller retains each immutable atlas through a successful
# replacement or close(). Submitted world bytes remain immutable. The
# scene owns every returned RID. Consume only after a successful cast_frame,
# before the next cast_frame or close. Close before changing map or extent.
# A false return leaves the caller responsible for switching to raster.
# No readback, waits, history, simulation ticks or HUD rendering occur here.
const VERTEX_BYTES := 40
const TRIANGLE_BYTES := 3 * VERTEX_BYTES
const MATERIAL_BYTES := 48
const ACTOR_UNLIT := 0x4000
const ROUGHNESS_TILE := 0x8000 # Width bit 15, upper XY holds a second origin.
const NORMAL_TILE := 0x8000 # Height bit 15, requires a metallic plane.
const METALLIC_TILE := 0x4000 # Height bit 14, green is linear metallic.
const PLANAR_MIRROR := 0x4000 # Width bit 14, static only.
const ABSORBER := 0x8000
const ACTOR_VISIBILITY := 0xc0000000
const LIGHT_ONLY := 0x4000 # Y bit 14. Static additive area source.
const SPIN_PAIR := 0x8000 # Y bit 15. Two centered transforms and a stationary cover.
const UV_BYTES := 32
const LIGHT_BYTES := 32
const MAX_LIGHTS := 4096
const MAX_DYNAMIC_LIGHTS := 32
const MAX_PATH_VERTICES := 4
const MAX_TRIANGLES := 1048576
const MAX_MATERIALS := 65536
const BUILD_INPUT := (RenderingDevice.BUFFER_CREATION_DEVICE_ADDRESS_BIT
    | RenderingDevice.BUFFER_CREATION_AS_STORAGE_BIT
    | RenderingDevice.BUFFER_CREATION_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT)
const OUTPUT_USAGE := (RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
    | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
    | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT)
const HDR := RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
const SCALAR := RenderingDevice.DATA_FORMAT_R32_SFLOAT
const IDS := RenderingDevice.DATA_FORMAT_R32G32B32A32_UINT

# Linear HDR before HUD, positive forward distance in Quake units (sky 0),
# signed world normal and linear GGX roughness, linear albedos, mirror-ray
# distance in Quake units (miss 0), and temporal geometry correspondence.
# primary = triangle ID (world followed by moving, sky UINT32_MAX), two
# float32 barycentric weights for corners 1 and 2 as raw bits. Bit 0 of
# the fourth word selects identity color on a primary hit. For filterable
# mirrors only, bits 1..21 hold the reflected triangle and 22..29 hold a
# nonzero encoded luminance. Bits 30..31 mark the dominant channel.
# These IDs are valid for one frame only.
var radiance: RID
var depth: RID
var normals: RID
var diffuse: RID
var specular: RID
var hit_distance: RID
# A skipped guide is zeroed for this frame and cannot be submitted to RR.
var mirror_guide_skipped := false
var primary: RID
# Optional raw scene-linear diffuse and specular path radiance, plus emission
# that bypasses filtering. RGB only, alpha reserved. Invalid unless requested.
var diffuse_light: RID
var specular_light: RID
var emission_light: RID
var world_vertices: RID
var moving_vertices: RID
var world_count := 0
var moving_count := 0
var last_error := ""

var _rd: RenderingDevice
var _resources: Array[RID] = []
var _extent := Vector2i.ZERO
var _generation := 0
var _last_frame := 0
var _awaiting_cast := false
var _capacity := 0
var _material_count := 0
# Retain the immutable geometry while the static BLAS is live. Compare exact
# bytes on atlas revisions only. No vertex loop or second CPU mesh copy.
var _world_snapshot := PackedByteArray()
var _material_snapshot := PackedByteArray()
var _uv_snapshot := PackedByteArray()
var _world_blas: RID
var _moving_blas: RID
var _tlas: RID
var _sbt: RID
var _hit_range := 0
var _lights: RID
var _uv_buffer: RID
var _uv_source := PackedByteArray()
var _uv_values := PackedByteArray()
var _uv_slots := PackedInt32Array()
var _spin_slots := {}
var _uv_time := -1
var _source_buffer: RID
var _source_offset := 0
const EMISSIVE := 1
const SKY_APERTURE := 2
const STATIC_ONLY := 3 # Covered, transformed or separately composited map texture.
var _material_kind := PackedByteArray()
var _pipeline: RID
var _bindings: RID
# The atlas is borrowed from the view. Other immutable dependencies are
# owned by _resources. Size-specific RIDs are retired as a separate group.
var _atlas: RID
var _shader: RID
var _surfaces: RID
var _sampler: RID
var _split_lighting := false
# Images in shader order, followed by their uniform set for reverse retirement.
var _attachments: Array[RID] = []

# A failed or closed pass exposes no consumable frame. Keep the sequence
# watermark private so a retry cannot reissue an older accepted frame.
func generation() -> int:
    return _generation

func frame_id() -> int:
    return _last_frame if last_error.is_empty() and not _awaiting_cast else 0

func capacity() -> int:
    return _capacity

func extent() -> Vector2i:
    return _extent

func _fail(reason: String) -> bool:
    last_error = reason
    return false

func _own(handle: RID) -> RID:
    if handle.is_valid():
        _resources.append(handle)
    return handle

func close() -> void:
    _free_outputs(_attachments)
    _atlas = RID()
    _shader = RID()
    _surfaces = RID()
    _sampler = RID()
    _resources.reverse()
    for handle in _resources:
        # Retire TLAS before its hit record, and bindings before all inputs.
        if handle == _sbt and _hit_range > 0:
            if _rd.hit_sbt_range_free(_sbt, _hit_range) != OK:
                last_error = "release_hit_range"
        _rd.free_rid(handle)
    _resources.clear()
    _rd = null
    _extent = Vector2i.ZERO
    _generation = 0
    _last_frame = 0
    _awaiting_cast = false
    _capacity = 0
    _material_count = 0
    _world_snapshot = PackedByteArray()
    _material_snapshot = PackedByteArray()
    _uv_snapshot = PackedByteArray()
    _hit_range = 0
    world_count = 0
    moving_count = 0
    world_vertices = RID()
    moving_vertices = RID()
    radiance = RID()
    depth = RID()
    normals = RID()
    diffuse = RID()
    specular = RID()
    hit_distance = RID()
    mirror_guide_skipped = false
    primary = RID()
    diffuse_light = RID()
    specular_light = RID()
    emission_light = RID()
    _split_lighting = false
    _sbt = RID()
    _bindings = RID()
    _pipeline = RID()
    _world_blas = RID()
    _moving_blas = RID()
    _tlas = RID()
    _lights = RID()
    _uv_buffer = RID()
    _uv_source = PackedByteArray()
    _uv_values = PackedByteArray()
    _uv_slots.clear()
    _spin_slots.clear()
    _uv_time = -1
    _source_buffer = RID()
    _source_offset = 0
    _material_kind.clear()

static func _image_count(split_lighting: bool) -> int:
    return 10 if split_lighting else 7

static func supported(device: RenderingDevice, split_lighting: bool = false) -> bool:
    var required := _image_count(split_lighting)
    return (device != null and OS.get_environment("QR_DENY") != "1"
        and device.has_feature(RenderingDevice.SUPPORTS_RAY_QUERY)
        and device.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE)
        and device.has_feature(RenderingDevice.SUPPORTS_BUFFER_DEVICE_ADDRESS)
        and device.limit_get(RenderingDevice.LIMIT_MAX_STORAGE_IMAGES_PER_SHADER_STAGE) >= required
        and device.limit_get(RenderingDevice.LIMIT_MAX_STORAGE_IMAGES_PER_UNIFORM_SET) >= required
        and device.limit_get(RenderingDevice.LIMIT_MAX_STORAGE_BUFFERS_PER_SHADER_STAGE) >= 6
        and device.texture_is_format_supported_for_usage(HDR, OUTPUT_USAGE)
        and device.texture_is_format_supported_for_usage(SCALAR, OUTPUT_USAGE)
        and device.texture_is_format_supported_for_usage(IDS, OUTPUT_USAGE)
        and device.texture_is_format_supported_for_usage(RenderingDevice.DATA_FORMAT_R16G16_SFLOAT, OUTPUT_USAGE)
        and device.texture_is_format_supported_for_usage(RenderingDevice.DATA_FORMAT_R8_UNORM, OUTPUT_USAGE))

static func _vector(data: PackedByteArray, offset: int) -> Vector3:
    return Vector3(data.decode_float(offset), data.decode_float(offset+4), data.decode_float(offset+8))

static func _in_range(value: float, limit: float) -> bool:
    return value >= 0.0 and value <= limit

static func _bounded(v: Vector3, limit: float) -> bool:
    return v.is_finite() and absf(v.x) <= limit and absf(v.y) <= limit and absf(v.z) <= limit

static func _rgb(v: Vector3, limit: float) -> bool:
    return _in_range(v.x,limit) and _in_range(v.y,limit) and _in_range(v.z,limit)

# Nonindexed triangles, little endian. Each vertex contains position xyz,
# repeated UV, uint material index, linear RGBA8 tint, world normal xyz.
# A zero normal requests flat shading. All three vertices share a material.
# Collect moving lights during validation. Never consume a partial list on failure.
static func _valid_mesh(data: PackedByteArray, material_count: int,
        mask := PackedByteArray(), offset := 0, sources := PackedInt32Array(),
        static_table := PackedByteArray()) -> bool:
    if data.size() % TRIANGLE_BYTES != 0 or (not mask.is_empty() and mask.size() != material_count):
        return false
    if not static_table.is_empty() and static_table.size() != material_count * MATERIAL_BYTES:
        return false
    # Live actor packets have a complete material mask. The optional
    # native validator returns emitter IDs or null for a malformed packet.
    # Static table validation and the stock engine use the path below.
    if (not mask.is_empty() and static_table.is_empty() and sources.is_empty()
            and offset >= 0 and offset + data.size() / TRIANGLE_BYTES <= MAX_TRIANGLES
            and ClassDB.class_exists(&"QRScenePacketV1")):
        var ids: Variant = ClassDB.class_call_static(&"QRScenePacketV1", &"actor_mesh", data, mask, offset)
        if not ids is PackedInt32Array: return false
        sources.append_array(ids)
        return sources.size() == ids.size()
    # Read IEEE 754 binary32 magnitudes in place. Clearing the sign bit
    # preserves magnitude order. Both infinities and all NaNs sort above
    # these finite limits. This avoids vector construction and mesh copies.
    const MAGNITUDE := 0x7fffffff
    const POSITION_MAX := 0x48000000 # 131072
    const UV_MAX := 0x49800000 # 1048576
    const NORMAL_MAX := 0x3f8147ae # Largest binary32 value at most 1.01
    for start in range(0, data.size(), TRIANGLE_BYTES):
        var material := data.decode_u32(start + 20)
        if material >= material_count: return false
        if not static_table.is_empty() and (static_table.decode_u32(material * MATERIAL_BYTES + 32) & (ACTOR_VISIBILITY | ACTOR_UNLIT)):
            return false
        var kind := 0 if mask.is_empty() else mask[material]
        if kind == SKY_APERTURE or kind == STATIC_ONLY: return false
        if kind == EMISSIVE:
            var appended := sources.size() + 1
            sources.append(offset + start / TRIANGLE_BYTES)
            if sources.size() != appended: return false
        for i in range(start, start + TRIANGLE_BYTES, VERTEX_BYTES):
            if (data.decode_u32(i + 20) != material
                    or (data.decode_u32(i) & MAGNITUDE) > POSITION_MAX
                    or (data.decode_u32(i + 4) & MAGNITUDE) > POSITION_MAX
                    or (data.decode_u32(i + 8) & MAGNITUDE) > POSITION_MAX
                    or (data.decode_u32(i + 12) & MAGNITUDE) > UV_MAX
                    or (data.decode_u32(i + 16) & MAGNITUDE) > UV_MAX
                    or (data.decode_u32(i + 28) & MAGNITUDE) > NORMAL_MAX
                    or (data.decode_u32(i + 32) & MAGNITUDE) > NORMAL_MAX
                    or (data.decode_u32(i + 36) & MAGNITUDE) > NORMAL_MAX):
                return false
    return true

# Each material contains float4s (linear tint RGB, alpha cutoff) and
# (linear emissive multiplier RGB, roughness), then uint4 atlas xywh in pixels.
# Bits 0..13 and 16..29 are two atlas rectangles. Width bits 31 and 30
# are base clamp and cover presence. Height bits 31 and 30 are sky and cover clamp.
# Y bit 14 permits emission only during explicit area sampling.
# Y bit 15 identifies paired rotation with a shared inner and outer image.
# Y bit 30 marks a transformed base without a cover. Bit 31 reserves
# primary emission for a separately composited animation.
# X bit 15 marks a static black absorber. It still occludes all rays.
# X bits 30 and 31 hide actors from the camera and direct shadow rays respectively.
# The atlas is RGBA8 UNORM, mip 0. Color uses sRGB and linear alpha.
# Width bit 15 selects a linear data tile at upper XY instead of a cover.
# Height bit 14 opts in to metallic on opaque data tiles. Height bit 15 adds tangent XY.
static func _valid_materials(data: PackedByteArray, fmt: RDTextureFormat) -> bool:
    if (fmt == null or fmt.texture_type != RenderingDevice.TEXTURE_TYPE_2D
            or fmt.samples != RenderingDevice.TEXTURE_SAMPLES_1
            or (fmt.usage_bits & RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT) == 0
            or fmt.format != RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM):
        return false
    if data.size() % MATERIAL_BYTES: return false
    for p in range(0,data.size(),MATERIAL_BYTES):
        var x := data.decode_u32(p+32)
        var y := data.decode_u32(p+36)
        var width := data.decode_u32(p+40)
        var height := data.decode_u32(p+44)
        if width & PLANAR_MIRROR:
            if (width != (PLANAR_MIRROR | 1) or height != 1 or ((x | y) & ~0x3fff)
                    or data.decode_float(p+12) != 0.0 or data.decode_float(p+28) != 0.0
                    or _vector(data,p+16) != Vector3.ZERO or _vector(data,p) != Vector3.ONE):
                return false
        elif (height & NORMAL_TILE) and not (height & METALLIC_TILE): return false
        if (height & METALLIC_TILE) and (not (width & ROUGHNESS_TILE) or data.decode_float(p+12) != 0.0):
            return false
        if width & ROUGHNESS_TILE:
            # One base-sized response tile with optional metallic (G) and tangent XY (BA).
            # No covers, alternate coordinates or special shading in this layout.
            if ((width & 0x7fff0000) or (height & 0xffff0000) or ((x | y) & 0xc000c000)
                    or _vector(data,p+16) != Vector3.ZERO):
                return false
            var size := Vector2i(width & 0x3fff, height & 0x3fff)
            var tile := Rect2i(Vector2i(x >> 16, y >> 16), size)
            if (tile.end.x > fmt.width or tile.end.y > fmt.height
                    or tile.intersects(Rect2i(Vector2i(x & 0x3fff, y & 0x3fff), size))):
                return false
        var light_only := (y & LIGHT_ONLY) != 0
        var composited := (y & 0x80000000) != 0
        var sky := (height & 0x80000000) != 0
        var cover := (width & 0x40000000) != 0
        var standalone := (y & 0x40000000) != 0
        var cutoff := data.decode_float(p+12)
        if cutoff == -0.5:
            if standalone or _vector(data,p+16) != Vector3.ZERO: return false
        elif not _in_range(cutoff,1.0): return false
        if (x & ABSORBER) and (x & (ACTOR_UNLIT | ACTOR_VISIBILITY)): return false
        if (x & (ACTOR_UNLIT | ABSORBER)) and (light_only or composited or cover or sky or standalone
                or cutoff != 0.0 or _vector(data,p+16) != Vector3.ZERO):
            return false
        if light_only and composited: return false
        if (composited or light_only) and (cover or sky or standalone or (x & ACTOR_VISIBILITY)
                or cutoff != 0.0 or _vector(data,p+16) == Vector3.ZERO):
            return false
        if (y & SPIN_PAIR) and (not cover or _vector(data,p+16) != Vector3.ZERO
                or ((x >> 16) == (x & 0x3fff) and (y >> 16) == (y & 0x3fff))):
            return false
        if standalone and (cover or sky): return false
        if (x & ACTOR_VISIBILITY) and (cover or sky or standalone): return false
        if sky and (cover or cutoff != 0.0 or _vector(data,p+16) != Vector3.ZERO):
            return false
        if cover:
            var w := (width >> 16) & 0x3fff
            var h := (height >> 16) & 0x3fff
            if (cutoff != 0.0 or w == 0 or h == 0
                    or (x >> 16) + w > fmt.width or (y >> 16) + h > fmt.height):
                return false
        elif not (width & ROUGHNESS_TILE) and (((x | y | width | height) & 0x3fff0000)
                or (height & 0x40000000)):
            return false
        width &= 0x3fff
        height &= 0x3fff
        if (width == 0 or height == 0 or (x & 0x3fff)+width > fmt.width
                or (y & 0x3fff)+height > fmt.height
                or not _rgb(_vector(data,p),1.0)
                or not _rgb(_vector(data,p+16),65504.0) or not _in_range(data.decode_float(p+28),1.0)):
            return false
    return true

# Local lights use tag zero, center, radius and RGB intensity at one unit.
# One optional final tag-one record carries direction and RGB irradiance.
# Spot v1 encodes two unsigned octahedral coordinates. The upper endpoint
# 16383 is unused so both poles and an exact zero are representable.
static func _spot_tag(kind: int) -> bool:
    return ((kind & 0xf0000000) == 0x40000000 and (kind & 0x3fff) != 0x3fff
            and ((kind >> 14) & 0x3fff) != 0x3fff)

static func _sun_count(data: PackedByteArray) -> int:
    return int(data.size() >= LIGHT_BYTES and data.decode_u32(data.size()-4) == 1)

# The optional eye point and final sun are outside the dynamic prefix.
static func _valid_lights(data: PackedByteArray, dynamic_count: int = 0, eye_light: bool = false) -> bool:
    if data.size() % LIGHT_BYTES != 0: return false
    var local_count := data.size() / LIGHT_BYTES - _sun_count(data)
    if (local_count > MAX_LIGHTS or dynamic_count < 0 or dynamic_count > MAX_DYNAMIC_LIGHTS
            or dynamic_count > local_count - int(eye_light)):
        return false
    for p in range(0,data.size(),LIGHT_BYTES):
        var point := _vector(data,p)
        var rgb := _vector(data,p+16)
        var radius := data.decode_float(p+12)
        var kind := data.decode_u32(p+28)
        if p < dynamic_count * LIGHT_BYTES and kind != 0: return false
        if kind == 1:
            if (p + LIGHT_BYTES != data.size() or not point.is_finite()
                    or absf(point.length_squared() - 1.0) > 0.001 or radius != 0.0
                    or not _rgb(rgb,65504.0) or rgb == Vector3.ZERO): return false
        elif _spot_tag(kind):
            if (not _bounded(point,131072.0) or not _in_range(radius,1024.0)
                    or radius < 0.001 or not _rgb(rgb,1.0e12) or rgb == Vector3.ZERO): return false
        elif (kind != 0 or not _bounded(point,131072.0) or not _in_range(radius,131072.0)
                or not _rgb(rgb,1.0e12)):
            return false
    return true

# Validate the expanded GPU table independently of the native packet reader.
# Only a covered background permits both a stationary and a moving base.
static func _valid_uv(materials: PackedByteArray, uv: PackedByteArray) -> bool:
    if materials.size() % MATERIAL_BYTES or uv.size() != materials.size() / MATERIAL_BYTES * UV_BYTES:
        return false
    for i in materials.size() / MATERIAL_BYTES:
        var active := false
        for offset in range(0, UV_BYTES, 4):
            var value := uv.decode_float(i * UV_BYTES + offset)
            if not is_finite(value) or absf(value) > 4096.0: return false
            active = active or value != 0.0
        var standalone := (materials.decode_u32(i * MATERIAL_BYTES + 36) & 0x40000000) != 0
        var cover := (materials.decode_u32(i * MATERIAL_BYTES + 40) & 0x40000000) != 0
        if materials.decode_u32(i * MATERIAL_BYTES + 36) & SPIN_PAIR:
            var at := i * UV_BYTES
            if not cover or uv.decode_float(at+8) - absf(uv.decode_float(at+12)) < 0.125:
                return false
        if standalone and cover or not cover and active != standalone: return false
    return true

# Keep transport depth fixed over the scene lifetime. Shorter paths isolate
# light contributions in matched diagnostic scenes. Play defaults to all four.
func start(generation: int, extent: Vector2i, world: PackedByteArray, dynamic_capacity: int,
        materials: PackedByteArray, atlas: RID, uv := PackedByteArray(),
        path_vertices: int = MAX_PATH_VERTICES, path_samples: int = 1,
        reflection_depth: int = 4, shadow_samples: int = 1, gi_depth: int = 3,
        dynamic_samples: int = 1, emissive_samples: int = 1, direct_samples: int = 1,
        split_lighting: bool = false) -> bool:
    if _rd != null:
        return _fail("already_started")
    last_error = ""
    if path_vertices < 1 or path_vertices > MAX_PATH_VERTICES:
        return _fail("path_vertices")
    if path_samples not in [1, 2, 4]:
        return _fail("path_samples")
    if reflection_depth < 0 or reflection_depth > 4:
        return _fail("reflection_depth")
    if shadow_samples not in [0, 1, 2, 4]:
        return _fail("shadow_samples")
    if gi_depth < 0 or gi_depth > 3:
        return _fail("gi_depth")
    if dynamic_samples not in [0, 1, 2, 4]:
        return _fail("dynamic_samples")
    if emissive_samples not in [0, 1, 2, 4]:
        return _fail("emissive_samples")
    if direct_samples not in [0, 1, 2, 4]:
        return _fail("direct_samples")
    if (generation <= 0 or extent.x <= 0 or extent.y <= 0 or extent.x > 3840 or extent.y > 2160
            or world.is_empty() or world.size() > MAX_TRIANGLES * TRIANGLE_BYTES
            or dynamic_capacity < 0 or dynamic_capacity > MAX_TRIANGLES
            or materials.is_empty() or materials.size() % MATERIAL_BYTES != 0
            or materials.size() > MAX_MATERIALS * MATERIAL_BYTES):
        return _fail("scene_limits")
    var expected := materials.size() / MATERIAL_BYTES * UV_BYTES
    if uv.is_empty():
        uv = PackedByteArray()
        if uv.resize(expected) != OK: return _fail("uv_size")
        uv.fill(0)
    elif uv.size() != expected:
        return _fail("uv_size")
    if not _valid_uv(materials, uv): return _fail("uv_range")
    var device := RenderingServer.get_rendering_device()
    if not supported(device, split_lighting):
        return _fail("unsupported")
    if not device.texture_is_valid(atlas) or not _valid_materials(materials,device.texture_get_format(atlas)):
        return _fail("materials")
    if not _valid_mesh(world,materials.size()/MATERIAL_BYTES, PackedByteArray(), 0,
            PackedInt32Array(), materials):
        return _fail("world")
    _rd = device
    _split_lighting = split_lighting
    _extent = extent
    _generation = generation
    _material_count = materials.size()/MATERIAL_BYTES
    world_count = world.size()/TRIANGLE_BYTES
    _capacity = dynamic_capacity
    if not _setup(world,materials,atlas,uv,path_vertices,path_samples,
            reflection_depth,shadow_samples,gi_depth,dynamic_samples,emissive_samples,direct_samples):
        close()
        return false
    _world_snapshot = world
    _material_snapshot = materials.duplicate()
    _uv_snapshot = uv.duplicate()
    return true

# Godot requires a valid hit range on every non-null TLAS instance. The
# compute kernel performs inline ray queries and never dispatches this table.
func _setup_hit_range() -> bool:
    var source := RDShaderSource.new()
    var stage_code := "#version 460\n#extension GL_EXT_ray_tracing : require\nvoid main() {}\n"
    source.source_raygen = stage_code
    source.source_miss = stage_code
    source.source_closest_hit = stage_code
    var code := _rd.shader_compile_spirv_from_source(source,false)
    if (code == null or not code.compile_error_raygen.is_empty() or not code.compile_error_miss.is_empty()
            or not code.compile_error_closest_hit.is_empty()):
        return _fail("table_compile")
    var shader := _own(_rd.shader_create_from_spirv(code))
    if not shader.is_valid():
        return _fail("table_shader")
    var stage := RDPipelineShader.new()
    stage.shader = shader
    var group := RDHitGroup.new()
    group.closest_hit_shader = stage
    var stages: Array[RDPipelineShader] = [stage]
    var groups: Array[RDHitGroup] = [group]
    var pipeline := _own(_rd.raytracing_pipeline_create(stages,stages,groups,1))
    if not pipeline.is_valid():
        return _fail("table_pipeline")
    _sbt = _own(_rd.hit_sbt_create(pipeline,1))
    if not _sbt.is_valid():
        return _fail("table")
    _hit_range = _rd.hit_sbt_range_alloc(_sbt,1)
    if _hit_range <= 0 or _rd.hit_sbt_range_update(_sbt,_hit_range,0,PackedInt32Array([0])) != OK:
        return _fail("hit_range")
    return true

func _blas(buffer: RID, triangles: int) -> RID:
    var geometry := RDAccelerationStructureGeometry.new()
    # Candidate intersections must pass material cutout tests, including shadows.
    geometry.flags = 0
    geometry.vertex_buffer = buffer
    geometry.vertex_format = RenderingDevice.DATA_FORMAT_R32G32B32_SFLOAT
    geometry.vertex_stride = VERTEX_BYTES
    geometry.vertex_count = triangles * 3
    var geometries: Array[RDAccelerationStructureGeometry] = [geometry]
    return _rd.blas_create(geometries,0)

func _output(size: Vector2i, format_id: RenderingDevice.DataFormat) -> RID:
    var fmt := RDTextureFormat.new()
    fmt.width = size.x
    fmt.height = size.y
    fmt.format = format_id
    fmt.usage_bits = OUTPUT_USAGE
    return _rd.texture_create(fmt,RDTextureView.new())

static func _uniform(slot: int, kind: RenderingDevice.UniformType, handle: RID) -> RDUniform:
    var u := RDUniform.new()
    u.uniform_type = kind
    u.binding = slot
    u.add_id(handle)
    return u

# Build once with the static BLAS. Additive triangles have no competing
# continuation path. Give them a separate proposal weighted by area and
# peak emission, reserving 1/8 for uniform sampling of every triangle.
const LIGHT_TICKETS := 1 << 24

static func _emitters(world: PackedByteArray, materials: PackedByteArray) -> PackedByteArray:
    var indices := PackedInt32Array()
    var pairs := PackedInt32Array()
    var prefix := PackedFloat64Array()
    var total := 0.0
    var ordinary := 0
    var count := 0
    var capacity := world.size() / TRIANGLE_BYTES
    if (indices.resize(capacity) != OK or pairs.resize(capacity * 2) != OK
            or prefix.resize(capacity) != OK):
        return PackedByteArray()
    for i in range(0, world.size(), TRIANGLE_BYTES):
        var offset := world.decode_u32(i + 20) * MATERIAL_BYTES
        var energy := _vector(materials, offset + 16)
        if energy == Vector3.ZERO: continue
        var id := i / TRIANGLE_BYTES
        if not (materials.decode_u32(offset + 36) & LIGHT_ONLY):
            indices[ordinary] = id
            ordinary += 1
            continue
        var a := _vector(world, i)
        var ab := _vector(world, i + VERTEX_BYTES) - a
        var ac := _vector(world, i + 2 * VERTEX_BYTES) - a
        total += float(ab.cross(ac).length()) * energy[energy.max_axis_index()]
        prefix[count] = total
        pairs[count * 2] = id
        count += 1
    if indices.resize(ordinary) != OK or pairs.resize(count * 2) != OK:
        return PackedByteArray()
    for i in count:
        var uniform := float(i + 1) / count
        var fraction := lerpf(uniform, prefix[i] / total, 0.875) if total > 0 else uniform
        pairs[2 * i + 1] = roundi(fraction * LIGHT_TICKETS)
    var table := PackedInt32Array([indices.size(), count])
    table.append_array(pairs)
    table.append_array(indices)
    if table.size() != 2 + pairs.size() + indices.size(): return PackedByteArray()
    return table.to_byte_array()

static func _kinds(materials: PackedByteArray) -> PackedByteArray:
    var kinds := PackedByteArray()
    if kinds.resize(materials.size() / MATERIAL_BYTES) != OK: return PackedByteArray()
    for i in kinds.size():
        var offset := i * MATERIAL_BYTES
        if materials.decode_u32(offset + 44) & 0x80000000:
            kinds[i] = SKY_APERTURE
        elif ((materials.decode_u32(offset + 32) & ABSORBER)
                or (materials.decode_u32(offset + 40) & (0x40000000 | PLANAR_MIRROR | ROUGHNESS_TILE))
                or (materials.decode_u32(offset + 36) & (0xc0000000 | LIGHT_ONLY))):
            kinds[i] = STATIC_ONLY
        elif _vector(materials, offset + 16) != Vector3.ZERO:
            kinds[i] = EMISSIVE
        else:
            kinds[i] = 0
    return kinds

func _setup(world: PackedByteArray, materials: PackedByteArray, atlas: RID,
        uv: PackedByteArray, path_vertices: int, path_samples: int,
        reflection_depth: int, shadow_samples: int, gi_depth: int, dynamic_samples: int,
        emissive_samples: int, direct_samples: int) -> bool:
    var source := RDShaderSource.new()
    source.source_compute = FileAccess.get_file_as_string("res://path_trace.glsl")
    if source.source_compute.is_empty():
        return _fail("source")
    if _split_lighting:
        var newline := source.source_compute.find("\n")
        if newline < 0 or not source.source_compute.begins_with("#version "):
            return _fail("source_version")
        source.source_compute = source.source_compute.insert(newline + 1, "#define QR_SPLIT_LIGHTING 1\n")
    var code := _rd.shader_compile_spirv_from_source(source,false)
    if code == null or not code.compile_error_compute.is_empty():
        return _fail("compute_compile")
    var shader := _own(_rd.shader_create_from_spirv(code))
    if not shader.is_valid():
        return _fail("compute_shader")
    var limit := RDPipelineSpecializationConstant.new()
    limit.constant_id = 0
    limit.value = path_vertices
    var samples := RDPipelineSpecializationConstant.new()
    samples.constant_id = 1
    samples.value = path_samples
    var reflections := RDPipelineSpecializationConstant.new()
    reflections.constant_id = 2
    reflections.value = reflection_depth
    var shadows := RDPipelineSpecializationConstant.new()
    shadows.constant_id = 3
    shadows.value = shadow_samples
    var gi := RDPipelineSpecializationConstant.new()
    gi.constant_id = 4
    gi.value = gi_depth
    var effects := RDPipelineSpecializationConstant.new()
    effects.constant_id = 5
    effects.value = dynamic_samples
    var emission := RDPipelineSpecializationConstant.new()
    emission.constant_id = 6
    emission.value = emissive_samples
    var direct := RDPipelineSpecializationConstant.new()
    direct.constant_id = 7
    direct.value = direct_samples
    _pipeline = _own(_rd.compute_pipeline_create(shader, [limit, samples, reflections, shadows, gi, effects, emission, direct]))
    if not _pipeline.is_valid():
        return _fail("compute_pipeline")
    if not _setup_hit_range():
        return false
    world_vertices = _own(_rd.vertex_buffer_create(world.size(),world,BUILD_INPUT))
    var size := maxi(1,_capacity) * TRIANGLE_BYTES
    moving_vertices = _own(_rd.vertex_buffer_create(size,PackedByteArray(),BUILD_INPUT))
    var surfaces := _own(_rd.storage_buffer_create(materials.size(),materials))
    var transforms := _own(_rd.storage_buffer_create(uv.size(),uv))
    _lights = _own(_rd.storage_buffer_create((MAX_LIGHTS + 1) * LIGHT_BYTES))
    var sampler := _own(_rd.sampler_create(RDSamplerState.new()))
    var table := _emitters(world, materials)
    if table.size() < 8: return _fail("emitter_table")
    # The static prefix is immutable. Append the current moving IDs in a
    # reserved tail. The per-dispatch count excludes every stale tail entry.
    _source_offset = table.size()
    if table.resize(_source_offset + _capacity * 4) != OK: return _fail("emitter_capacity")
    _material_kind = _kinds(materials)
    if _material_kind.size() != _material_count: return _fail("emitter_mask")
    var emitters := _own(_rd.storage_buffer_create(table.size(), table))
    _uv_buffer = transforms
    for p in range(0, uv.size(), UV_BYTES):
        if materials.decode_u32((p / UV_BYTES) * MATERIAL_BYTES + 36) & SPIN_PAIR:
            _spin_slots[p] = true
        for offset in range(0, UV_BYTES, 4):
            if uv.decode_float(p + offset) != 0.0:
                _uv_slots.append(p)
                break
    if not _uv_slots.is_empty():
        _uv_source = uv.duplicate()
        _uv_values = uv.slice(_uv_slots[0], _uv_slots[-1] + UV_BYTES)
    _source_buffer = emitters
    for rid: RID in [world_vertices,moving_vertices,surfaces,_lights,sampler,emitters,transforms]:
        if not rid.is_valid():
            return _fail("buffers")
    _world_blas = _own(_blas(world_vertices,world_count))
    if not _world_blas.is_valid() or _rd.blas_build(_world_blas) != OK:
        return _fail("world_blas")
    if _capacity > 0:
        _moving_blas = _own(_blas(moving_vertices,_capacity))
        if not _moving_blas.is_valid():
            return _fail("moving_blas")
    _tlas = _own(_rd.tlas_create(2,0))
    if not _tlas.is_valid():
        return _fail("tlas")
    _atlas = atlas
    _shader = shader
    _surfaces = surfaces
    _sampler = sampler
    var initial := _make_outputs(_extent)
    if initial.is_empty(): return _fail("outputs")
    _use_outputs(initial, _extent)
    return true

# Free the uniform set before any image it references. Also accepts the
# partial prefix left by an allocation failure.
func _free_outputs(group: Array[RID]) -> void:
    while not group.is_empty():
        _rd.free_rid(group.pop_back())

func _make_outputs(size: Vector2i) -> Array[RID]:
    var group: Array[RID] = []
    var formats := [HDR, SCALAR, HDR, HDR, HDR, SCALAR, IDS]
    if _split_lighting: formats.append_array([HDR, HDR, HDR])
    for format_id in formats:
        var image := _output(size, format_id)
        if not image.is_valid():
            _free_outputs(group)
            return group
        group.append(image)
    var bindings := _bind_outputs(group, _surfaces, _atlas, _uv_buffer,
            moving_vertices, _source_buffer, _tlas)
    if bindings.is_valid(): group.append(bindings)
    else: _free_outputs(group)
    return group

func _bind_outputs(images: Array[RID], surfaces: RID, atlas: RID, transforms: RID,
        vertices: RID, sources: RID, tlas: RID) -> RID:
    if images.size() != _image_count(_split_lighting): return RID()
    var uniforms: Array[RDUniform] = [_uniform(0, RenderingDevice.UNIFORM_TYPE_ACCELERATION_STRUCTURE, tlas)]
    for buffer: RID in [world_vertices, vertices, surfaces, _lights]:
        uniforms.append(_uniform(uniforms.size(), RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, buffer))
    var texture := _uniform(5, RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE, _sampler)
    texture.add_id(atlas)
    uniforms.append(texture)
    for image in images.slice(0, 7):
        uniforms.append(_uniform(uniforms.size(), RenderingDevice.UNIFORM_TYPE_IMAGE, image))
    uniforms.append(_uniform(13, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, sources))
    uniforms.append(_uniform(14, RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER, transforms))
    for i in range(7, images.size()):
        uniforms.append(_uniform(uniforms.size(), RenderingDevice.UNIFORM_TYPE_IMAGE, images[i]))
    return _rd.uniform_set_create(uniforms, _shader, 0)

func _use_outputs(group: Array[RID], size: Vector2i) -> void:
    _attachments = group
    _extent = size
    radiance = group[0]
    depth = group[1]
    normals = group[2]
    diffuse = group[3]
    specular = group[4]
    hit_distance = group[5]
    primary = group[6]
    diffuse_light = group[7] if _split_lighting else RID()
    specular_light = group[8] if _split_lighting else RID()
    emission_light = group[9] if _split_lighting else RID()
    _bindings = group[-1]

func _outputs_bound() -> bool:
    return (_attachments.size() == _image_count(_split_lighting) + 1
            and _attachments[-1] == _bindings and _rd.uniform_set_is_valid(_bindings))

# Render owner only, outside command lists. The callback sees the staged
# outputs and must close all dependants of the losing set before returning.
# Neither the sequence watermark nor scene acceleration structures change.
func resize_outputs(size: Vector2i, commit: Callable) -> bool:
    if (not _rd or _rd != RenderingServer.get_rendering_device() or not _outputs_bound()
            or not last_error.is_empty() or not commit.is_valid() or size == _extent
            or size.x < 1 or size.y < 1 or size.x > 3840 or size.y > 2160): return false
    var staged := _make_outputs(size)
    if staged.is_empty(): return false
    return _swap_outputs(size, staged, commit)

func _swap_outputs(size: Vector2i, staged: Array[RID], commit: Callable) -> bool:
    var previous := _attachments
    var pending := _awaiting_cast
    # Fresh images cannot publish the last frame's guides. Keep its ID
    # privately so that cast_frame still rejects a duplicate sequence.
    _awaiting_cast = true
    var old_size := _extent
    _use_outputs(staged, size)
    var accepted: Variant = commit.call(size)
    if not accepted is bool or not accepted:
        _use_outputs(previous, old_size)
        _awaiting_cast = pending
        _free_outputs(staged)
        return false
    _free_outputs(previous)
    return true

func _stage_actors(capacity: int, staged: Array[RID]) -> bool:
    var vertices := _rd.vertex_buffer_create(capacity * TRIANGLE_BYTES, PackedByteArray(), BUILD_INPUT)
    if not vertices.is_valid(): return false
    staged.append(vertices)
    var sources := _rd.storage_buffer_create(_source_offset + capacity * 4)
    if not sources.is_valid(): return false
    staged.append(sources)
    # Only the static light prefix survives. cast_frame supplies the new tail.
    if _rd.buffer_copy(_source_buffer, sources, 0, 0, _source_offset) != OK: return false
    var blas := _blas(vertices, capacity)
    if not blas.is_valid(): return false
    staged.append(blas)
    var tlas := _rd.tlas_create(2, 0)
    if not tlas.is_valid(): return false
    staged.append(tlas)
    return true

# The render owner prepares a new moving BLAS, instance table and light
# tail between draws. Keep the static world, shaders and guide images.
# The motion pass must either reject without mutation or replace its
# bindings before the old vertices retire. No fallible work follows it.
func grow_actors(generation: int, capacity: int, rebind: Callable) -> bool:
    if (not _rd or _rd != RenderingServer.get_rendering_device() or generation != _generation
            or not last_error.is_empty() or _last_frame <= 0 or _capacity <= 0
            or capacity <= _capacity or capacity > MAX_TRIANGLES or not rebind.is_valid()
            or not _outputs_bound()): return false
    var old: Array[RID] = [moving_vertices, _source_buffer, _moving_blas, _tlas]
    for handle in old:
        if not handle.is_valid() or not _resources.has(handle): return false
    var next: Array[RID] = []
    if not _stage_actors(capacity, next):
        _free_outputs(next)
        return false
    var vertices := next[0]
    var sources := next[1]
    var images: Array[RID] = _attachments.slice(0, -1)
    var bindings := _bind_outputs(images, _surfaces, _atlas, _uv_buffer, vertices, sources, next[3])
    if not bindings.is_valid():
        _free_outputs(next)
        return false
    var accepted: Variant = rebind.call(self, vertices, capacity)
    if not accepted is bool or not accepted:
        _rd.free_rid(bindings)
        _free_outputs(next)
        return false
    _rd.free_rid(_bindings)
    for handle in old: _resources.erase(handle)
    _free_outputs(old)
    _resources.append_array(next)
    moving_vertices = vertices
    _source_buffer = sources
    _moving_blas = next[2]
    _tlas = next[3]
    _attachments[-1] = bindings
    _bindings = bindings
    _capacity = capacity
    _awaiting_cast = true
    return true

# Actor slots are append-only for one map. Existing base and cover tiles
# may move within the atlas. All flags, dimensions, response, emission and
# animated transforms must survive unchanged to reuse the static light table.
func _extends_materials(materials: PackedByteArray, uv: PackedByteArray) -> bool:
    if (_material_snapshot.size() != _material_count * MATERIAL_BYTES
            or _uv_snapshot.size() != _material_count * UV_BYTES
            or materials.size() <= _material_snapshot.size()
            or materials.size() > MAX_MATERIALS * MATERIAL_BYTES
            or not _valid_uv(materials, uv)
            or uv.slice(0, _uv_snapshot.size()) != _uv_snapshot): return false
    for p in range(_uv_snapshot.size(), uv.size(), 4):
        if uv.decode_u32(p) != 0: return false
    for p in range(0, _material_snapshot.size(), MATERIAL_BYTES):
        for offset in [0, 8, 16, 24, 40]:
            if materials.decode_u64(p + offset) != _material_snapshot.decode_u64(p + offset):
                return false
        for offset in [32, 36]:
            if (materials.decode_u32(p + offset) ^ _material_snapshot.decode_u32(p + offset)) & 0xc000c000:
                return false
    return true

# Render owner between lists. On rejection the current set, sequence and
# outputs are untouched. The view owns both atlas textures until return.
func extend_materials(generation: int, world: PackedByteArray, materials: PackedByteArray,
        atlas: RID, uv: PackedByteArray) -> bool:
    if (not _rd or _rd != RenderingServer.get_rendering_device() or generation != _generation
            or frame_id() <= 0 or world != _world_snapshot or not _outputs_bound()
            or not atlas.is_valid() or not _rd.texture_is_valid(atlas)
            or not _extends_materials(materials, uv)
            or not _valid_materials(materials, _rd.texture_get_format(atlas))): return false
    var surface_slot := _resources.find(_surfaces)
    var uv_slot := _resources.find(_uv_buffer)
    if surface_slot < 0 or uv_slot < 0 or surface_slot == uv_slot: return false
    var kinds := _kinds(materials)
    if kinds.size() != materials.size() / MATERIAL_BYTES: return false
    for i in range(_material_count, kinds.size()):
        if kinds[i] == STATIC_ONLY or kinds[i] == SKY_APERTURE: return false

    var next_materials := materials.duplicate()
    var next_uv := uv.duplicate()
    if next_materials.size() != materials.size() or next_uv.size() != uv.size(): return false
    var images: Array[RID] = _attachments.slice(0, -1)
    var surfaces := _rd.storage_buffer_create(materials.size(), materials)
    if not surfaces.is_valid(): return false
    var transforms := _rd.storage_buffer_create(uv.size(), uv)
    if not transforms.is_valid():
        _rd.free_rid(surfaces)
        return false
    var bindings := _bind_outputs(images, surfaces, atlas, transforms,
            moving_vertices, _source_buffer, _tlas)
    if not bindings.is_valid():
        _rd.free_rid(transforms)
        _rd.free_rid(surfaces)
        return false

    # Release the old set before its dependencies. The view can now retire
    # the previous atlas. All output images and their consumers stay bound.
    _rd.free_rid(_bindings)
    _rd.free_rid(_surfaces)
    _rd.free_rid(_uv_buffer)
    _bindings = bindings
    _attachments[-1] = bindings
    _surfaces = surfaces
    _resources[surface_slot] = surfaces
    _uv_buffer = transforms
    _resources[uv_slot] = transforms
    _atlas = atlas
    _material_count = kinds.size()
    _material_kind = kinds
    _world_snapshot = world
    _material_snapshot = next_materials
    _uv_snapshot = next_uv
    # Existing UV slots are unchanged. Reapply them even at the same tick.
    _uv_time = -1
    _awaiting_cast = true
    return true

func _instance(blas: RID, offset: int) -> RDAccelerationStructureInstance:
    var instance := RDAccelerationStructureInstance.new()
    instance.blas = blas
    instance.hit_sbt_range = _hit_range
    instance.transform = Transform3D.IDENTITY
    instance.mask = 255
    instance.id = offset
    return instance

# Unjittered QRScene prefix (56 bytes), then independent positive raster
# offsets in input pixels, right and down. Negate camera left/up for view XY.
static func _view(camera: PackedByteArray, sky: Vector3, jitter: Vector2) -> PackedByteArray:
    var empty := PackedByteArray()
    if (camera.size() < 56 or not _rgb(sky,65504.0) or not jitter.is_finite()
            or absf(jitter.x) > 1.0 or absf(jitter.y) > 1.0):
        return empty
    var eye := _vector(camera,0)
    var forward := _vector(camera,12)
    var left := _vector(camera,24)
    var up := _vector(camera,36)
    var tx := camera.decode_float(48)
    var ty := camera.decode_float(52)
    if (not _bounded(eye,131072.0) or not _in_range(tx,1024.0) or not _in_range(ty,1024.0)
            or tx <= 0.0 or ty <= 0.0 or not forward.is_normalized() or not left.is_normalized()
            or not up.is_normalized() or not forward.cross(left).is_equal_approx(up)):
        return empty
    return PackedFloat32Array([
        eye.x,eye.y,eye.z,tx, forward.x,forward.y,forward.z,ty,
        left.x,left.y,left.z,jitter.x, up.x,up.y,up.z,jitter.y,
        sky.x,sky.y,sky.z,0.0, 0.0,0.0,0.0,0.0]).to_byte_array()

# Truncate signed indices before wrapping. Both ends of the sine table
# are present. The quarter-cycle offset is measured in table entries.
static func _spin_coefficients(source: PackedByteArray, p: int, elapsed: float,
        values: PackedByteArray, dst: int) -> void:
    const SLOTS_PER_DEGREE := 2.844444513320923 # 1024 / 360 rounded to binary32
    for axis in [0, 4]:
        var turn := int(-elapsed * source.decode_float(p + axis) * SLOTS_PER_DEGREE)
        var phase := source.decode_float(p + 24) + elapsed * source.decode_float(p + 16 + axis)
        var wave := sin(float(int(phase * 1024.0) & 1023) * TAU / 1023.0)
        var stretch := source.decode_float(p + 8) + source.decode_float(p + 12) * wave
        values.encode_float(dst + 2 * axis, sin(float((turn + 256) & 1023) * TAU / 1023.0) / stretch)
        values.encode_float(dst + 2 * axis + 4, sin(float(turn & 1023) * TAU / 1023.0) / stretch)

# Resolve only active slots on the render thread. A negative scroll can be
# just below an integer in double precision yet round up before a float
# shader wraps it. A fractional final scale makes that a visible jump.
func _resolve_uv(time_ms: int) -> void:
    var seconds := float(time_ms if time_ms <= 0x7fffffff else time_ms - 0x100000000) * 0.001
    for p in _uv_slots:
        var elapsed := seconds - _uv_source.decode_float(p + 28)
        var dst := p - _uv_slots[0]
        if _spin_slots.has(p):
            _spin_coefficients(_uv_source, p, elapsed, _uv_values, dst)
            continue
        for axis in [0,4]:
            var delta := elapsed * _uv_source.decode_float(p + axis)
            _uv_values.encode_float(dst + axis, delta - floorf(delta))
        var phase := _uv_source.decode_float(p + 20) + elapsed * _uv_source.decode_float(p + 24)
        # World coordinates contribute up to 256 cycles. Outside that
        # interval remove whole cycles without changing truncation sign.
        if absf(phase) > 256.0:
            phase = signf(phase) * (256.0 + fmod(absf(phase),1.0))
        var slots := phase * 1024.0
        _uv_values.encode_float(dst + 20, floorf(slots))
        _uv_values.encode_float(dst + 24, slots - floorf(slots))
        _uv_values.encode_float(dst + 28, 1.0)

func _update_uv(time_ms: int) -> bool:
    if _uv_slots.is_empty() or time_ms == _uv_time: return true
    _resolve_uv(time_ms)
    if _rd.buffer_update(_uv_buffer, _uv_slots[0], _uv_values.size(), _uv_values) != OK:
        return _fail("uv_upload")
    _uv_time = time_ms
    return true

# Positive signed 64-bit generation and real frame sequence. Frame gaps are
# allowed. Inputs are borrowed for this call. Include all shadow casters and
# reflected objects, even outside the camera frustum. Never truncate a scene.
func cast_frame(generation: int, frame_id: int, camera: PackedByteArray, moving: PackedByteArray,
        lights: PackedByteArray, sky: Vector3, jitter: Vector2, planes: Vector2,
        time_ms: int = 0, eye_light: bool = false, dynamic_count: int = 0,
        range_lights: bool = false, raster_sky: bool = false, skip_mirror_guide := false) -> bool:
    if _rd == null or generation != _generation or frame_id <= _last_frame:
        return _fail("stale_frame")
    var sources := PackedInt32Array()
    if (moving.size() > _capacity * TRIANGLE_BYTES
            or not _valid_mesh(moving, _material_count, _material_kind, world_count, sources)):
        return _fail("moving")
    if not _valid_lights(lights, dynamic_count, eye_light):
        return _fail("lights")
    var pc := _view(camera,sky,jitter)
    if pc.is_empty() or not planes.is_finite() or planes.x <= 0.0 or planes.y <= planes.x or planes.y > 524288.0:
        return _fail("camera")
    # Use the signed renderer clock from this snapshot, never wall time.
    if time_ms < 0 or time_ms > 0xffffffff: return _fail("frame_time")
    if not _update_uv(time_ms): return false
    pc.encode_u32(80,world_count)
    var sun_count := _sun_count(lights)
    # A fallback point at the eye would otherwise sit inside the hidden
    # local model. Tag only the explicitly appended point, never infer it
    # from a position shared by a real projectile or muzzle flash.
    if eye_light:
        var eye_end := lights.size() - sun_count * LIGHT_BYTES
        if (eye_end < LIGHT_BYTES or _vector(lights, eye_end - LIGHT_BYTES) != _vector(camera, 0)
                or lights.decode_float(eye_end - LIGHT_BYTES + 12) != 0.0):
            return _fail("eye_source")
        pc.encode_float(76, float(eye_end / LIGHT_BYTES))
    pc.encode_u32(84,lights.size()/LIGHT_BYTES - sun_count)
    pc.encode_u64(88,frame_id)
    # MAX_TRIANGLES is below the exact integer limit of float32.
    pc.append_array(PackedFloat32Array([planes.x, planes.y, sources.size(), sun_count]).to_byte_array())
    pc.append_array(PackedInt32Array([dynamic_count, int(range_lights), int(raster_sky),
            int(skip_mirror_guide)]).to_byte_array())
    if not sources.is_empty():
        var ids := sources.to_byte_array()
        if ids.size() != sources.size() * 4 or _rd.buffer_update(
                _source_buffer, _source_offset, ids.size(), ids) != OK:
            return _fail("emitter_upload")
    var instances: Array[RDAccelerationStructureInstance] = [_instance(_world_blas,0)]
    if not moving.is_empty():
        # Pad unused capacity with degenerate triangles so a shrinking pool
        # can never leave old objects in a query. An empty pool omits its BLAS.
        var tail := _capacity * TRIANGLE_BYTES - moving.size()
        if tail > 0 and _rd.buffer_clear(moving_vertices,moving.size(),tail) != OK:
            return _fail("moving_clear")
        if _rd.buffer_update(moving_vertices,0,moving.size(),moving) != OK:
            return _fail("moving_upload")
        if _rd.blas_build(_moving_blas) != OK:
            return _fail("moving_build")
        instances.append(_instance(_moving_blas,world_count))
    if not lights.is_empty() and _rd.buffer_update(_lights,0,lights.size(),lights) != OK:
        return _fail("light_upload")
    if _rd.tlas_build(_tlas,instances) != OK:
        return _fail("scene_build")
    var commands := _rd.compute_list_begin()
    if commands == RenderingDevice.INVALID_ID:
        return _fail("compute_list")
    _rd.compute_list_bind_compute_pipeline(commands,_pipeline)
    _rd.compute_list_bind_uniform_set(commands,_bindings,0)
    _rd.compute_list_set_push_constant(commands,pc,pc.size())
    _rd.compute_list_dispatch(commands,(_extent.x+7)/8,(_extent.y+7)/8,1)
    _rd.compute_list_end()
    mirror_guide_skipped = skip_mirror_guide
    moving_count = moving.size()/TRIANGLE_BYTES
    _last_frame = frame_id
    _awaiting_cast = false
    last_error = ""
    return true
