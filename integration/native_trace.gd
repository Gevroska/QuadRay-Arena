# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# Start, dispatch and close on the render thread. The renderer owns the two
# textures and keeps them at the same extent until after close().
const CAPACITY := 12288 * 36
var mask_extent := Vector2i.ZERO
var generation := 0
var readback_failed := false
var vertices_id: RID
var camera: RID
var dispatches := 0
var illuminated := 0
var last_hits := 0
var max_hits := 0
const BUILD_INPUT := (RenderingDevice.BUFFER_CREATION_DEVICE_ADDRESS_BIT
    | RenderingDevice.BUFFER_CREATION_ACCELERATION_STRUCTURE_BUILD_INPUT_READ_ONLY_BIT)

var rd: RenderingDevice
var resources: Array[RID] = []
var blas: RID
var tlas: RID
var pipeline: RID
var sbt: RID
var hit_range := 0
var output: RID
var bindings: RID

func supported(device: RenderingDevice) -> bool:
    return (device.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE)
        and device.has_feature(RenderingDevice.SUPPORTS_BUFFER_DEVICE_ADDRESS))

func matches_extent(fmt: RDTextureFormat, extent: Vector2i) -> bool:
    return (fmt != null and fmt.texture_type == RenderingDevice.TEXTURE_TYPE_2D
        and fmt.samples == RenderingDevice.TEXTURE_SAMPLES_1
        and Vector2i(fmt.width, fmt.height) == extent)

func start(depth: RID, target: RID, extent: Vector2i, negotiated := false) -> bool:
    if rd != null:
        return failed("already_started")
    if negotiated:
        if (extent.x < 320 or extent.y < 180 or extent.x > 3840 or extent.y > 2160
                or absi(extent.x * 9 - extent.y * 16) > 16): return failed("extent")
    elif (extent.x < 16 * 60 or extent.x > 16 * 480 or extent.x % 16 != 0
            or extent.y * 16 != extent.x * 9):
        return failed("extent")
    var main := RenderingServer.get_rendering_device()
    if OS.get_environment("QR_DENY") == "1" or not main or not supported(main):
        return false
    if not main.texture_is_valid(depth) or not main.texture_is_valid(target):
        return failed("textures")
    var distance_format := main.texture_get_format(depth)
    var mask_format := main.texture_get_format(target)
    if not matches_extent(distance_format, extent) or not matches_extent(mask_format, extent):
        return failed("texture_extent")
    # Negotiated raster SR stores effect coverage in G. The shadow shader
    # always reads the forward distance from R.
    var expected := RenderingDevice.DATA_FORMAT_R32G32_SFLOAT if negotiated else RenderingDevice.DATA_FORMAT_R32_SFLOAT
    if (distance_format.format != expected
            or mask_format.format != RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
            or (distance_format.usage_bits & RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT) == 0
            or (mask_format.usage_bits & RenderingDevice.TEXTURE_USAGE_STORAGE_BIT) == 0):
        return failed("texture_format")
    rd = main
    if not setup(depth, target):
        close()
        return false
    mask_extent = extent
    return true

func close() -> void:
    # Invalidate queued readbacks before releasing the counter, even on restart.
    generation += 1
    readback_failed = false
    mask_extent = Vector2i.ZERO
    dispatches = 0
    illuminated = 0
    last_hits = 0
    max_hits = 0
    var passed := true
    # Device loss retires all of its handles. Never free them on a new RD.
    if not is_instance_valid(rd) or rd != RenderingServer.get_rendering_device():
        resources.clear()
    resources.reverse()
    for handle in resources:
        # The TLAS references the hit record. Retire it before the table.
        if handle == sbt and hit_range > 0:
            if rd.hit_sbt_range_free(sbt, hit_range) != OK:
                passed = failed("release_hit_range")
        rd.free_rid(handle)
    if not passed:
        printerr("QR_RAY_ERROR cleanup")
    resources.clear()
    hit_range = 0
    rd = null

func own(handle: RID) -> RID:
    if handle.is_valid():
        resources.append(handle)
    return handle

func failed(stage: String) -> bool:
    printerr("QR_RAY_ERROR ", stage)
    return false

func setup(source_depth: RID, mask: RID) -> bool:
    var source := RDShaderSource.new()
    var code := FileAccess.get_file_as_string("res://native_trace.glsl")
    if not code.contains("#define QR_RAYGEN"):
        return failed("source")
    source.source_raygen = code
    source.source_miss = code.replace("#define QR_RAYGEN", "#define QR_MISS")
    source.source_closest_hit = code.replace("#define QR_RAYGEN", "#define QR_CLOSEST_HIT")
    var spirv := rd.shader_compile_spirv_from_source(source, false)
    if spirv == null or not spirv.compile_error_raygen.is_empty():
        return failed("compile_raygen")
    if not spirv.compile_error_miss.is_empty():
        return failed("compile_miss")
    if not spirv.compile_error_closest_hit.is_empty():
        return failed("compile_closest_hit")
    var shader := own(rd.shader_create_from_spirv(spirv))
    if not shader.is_valid():
        return failed("shader")
    var stage := RDPipelineShader.new()
    stage.shader = shader
    var group := RDHitGroup.new()
    group.closest_hit_shader = stage
    var stages: Array[RDPipelineShader] = [stage]
    var groups: Array[RDHitGroup] = [group]
    pipeline = own(rd.raytracing_pipeline_create(stages, stages, groups, 1))
    if not pipeline.is_valid():
        return failed("pipeline")
    sbt = own(rd.hit_sbt_create(pipeline, 1))
    if not sbt.is_valid():
        return failed("hit_table")
    hit_range = rd.hit_sbt_range_alloc(sbt, 1)
    if hit_range <= 0 or rd.hit_sbt_range_update(sbt, hit_range, 0, PackedInt32Array([0])) != OK:
        return failed("hit_range")

    var vertices := PackedByteArray()
    vertices.resize(CAPACITY)
    var triangle := RDAccelerationStructureGeometry.new()
    triangle.flags = RenderingDevice.ACCELERATION_STRUCTURE_GEOMETRY_OPAQUE_BIT
    triangle.vertex_buffer = own(rd.vertex_buffer_create(vertices.size(), vertices, BUILD_INPUT))
    if not triangle.vertex_buffer.is_valid():
        return failed("vertices")
    triangle.vertex_format = RenderingDevice.DATA_FORMAT_R32G32B32_SFLOAT
    triangle.vertex_stride = 12
    triangle.vertex_count = CAPACITY / 12
    vertices_id = triangle.vertex_buffer
    var geometry: Array[RDAccelerationStructureGeometry] = [triangle]
    blas = own(rd.blas_create(geometry, 0))
    if not blas.is_valid():
        return failed("blas")
    tlas = own(rd.tlas_create(1, 0))
    camera = own(rd.storage_buffer_create(64))
    if not camera.is_valid():
        return failed("camera")
    output = own(rd.storage_buffer_create(4))
    if not tlas.is_valid() or not output.is_valid():
        return failed("buffers")

    var scene := RDUniform.new()
    scene.uniform_type = RenderingDevice.UNIFORM_TYPE_ACCELERATION_STRUCTURE
    scene.binding = 0
    scene.add_id(tlas)
    var pixels := RDUniform.new()
    pixels.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
    pixels.binding = 1
    pixels.add_id(output)
    var view := RDUniform.new()
    view.uniform_type = RenderingDevice.UNIFORM_TYPE_STORAGE_BUFFER
    view.binding = 2
    view.add_id(camera)
    var depth := RDUniform.new()
    depth.binding = 3
    depth.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
    var state := RDSamplerState.new()
    var sampler := own(rd.sampler_create(state))
    if not sampler.is_valid():
        return failed("sampler")
    depth.add_id(sampler)
    depth.add_id(source_depth)
    var target := RDUniform.new()
    target.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
    target.binding = 4
    target.add_id(mask)
    bindings = own(rd.uniform_set_create([scene, pixels, view, depth, target], shader, 0))
    if not bindings.is_valid():
        return failed("bindings")

    return true

func cast_frame(data: PackedByteArray, n: int) -> bool:
    if rd == null or n <= 0 or n > CAPACITY / 12 or n % 3 != 0 or data.size() < 64 + n * 12:
        return failed("frame")
    var geo := data.slice(64, 64+n*12)
    geo.resize(CAPACITY)
    if rd.buffer_update(vertices_id, 0, CAPACITY, geo) != OK or rd.blas_build(blas) != OK:
        failed("vertices")
        return false
    if rd.buffer_update(camera, 0, 64, data.slice(0,64)) != OK:
        failed("view")
        return false
    var instance := RDAccelerationStructureInstance.new()
    instance.blas = blas
    instance.hit_sbt_range = hit_range
    instance.transform = Transform3D.IDENTITY
    instance.mask = 255
    var instances: Array[RDAccelerationStructureInstance] = [instance]
    if rd.tlas_build(tlas, instances) != OK or rd.buffer_clear(output, 0, 4) != OK:
        failed("scene")
        return false
    var commands := rd.raytracing_list_begin()
    if commands == RenderingDevice.INVALID_ID:
        return failed("ray_list")
    rd.raytracing_list_bind_raytracing_pipeline(commands, pipeline)
    rd.raytracing_list_bind_uniform_set(commands, bindings, 0)
    rd.raytracing_list_trace_rays(commands, 0, sbt, mask_extent.x, mask_extent.y, 1)
    rd.raytracing_list_end()
    dispatches += 1
    if not readback_failed and dispatches % 20 == 1:
        # Retain this receiver until the callback runs, even if close() runs first.
        var readback := count_hits.bind(generation, self)
        if rd.buffer_get_data_async(output, readback, 0, 4) != OK:
            # The hit count is diagnostic. The shader already wrote the shadow mask.
            readback_failed = true
            printerr("QR_RAY_ERROR hit_readback")
    return true

func count_hits(bytes: PackedByteArray, requested_generation: int, _receiver: RefCounted) -> void:
    if requested_generation != generation or rd == null or bytes.size() != 4:
        return
    var hits := bytes.decode_u32(0)
    if hits > mask_extent.x * mask_extent.y:
        return
    last_hits = hits
    max_hits = maxi(hits, max_hits)
    if hits > 0:
        illuminated += 1
