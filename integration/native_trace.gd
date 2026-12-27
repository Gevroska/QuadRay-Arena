# SPDX-License-Identifier: GPL-2.0-or-later
extends RefCounted

# The render thread issues dynamic shadow commands on the shared RenderingDevice.
# Keep the producer's CPU geometry alive until the upload has completed.
const WIDTH := 960
const HEIGHT := 540
const PIXELS := WIDTH * HEIGHT
const BYTE_COUNT := PIXELS * 4
const CAPACITY := 12288 * 36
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

var source_depth: RID
var mask: RID
func start(depth: RID, target: RID) -> bool:
    source_depth = depth
    mask = target
    var main := RenderingServer.get_rendering_device()
    if OS.get_environment("QR_DENY") == "1" or not main or not supported(main):
        return false
    rd = main
    return rd != null and supported(rd) and setup()

func close() -> void:
    if rd == null:
        return
    var passed := true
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
    rd = null

func own(handle: RID) -> RID:
    if handle.is_valid():
        resources.append(handle)
    return handle

func failed(stage: String) -> bool:
    printerr("QR_RAY_ERROR ", stage)
    return false

func setup() -> bool:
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
    depth.add_id(own(rd.sampler_create(state)))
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
    rd.raytracing_list_bind_raytracing_pipeline(commands, pipeline)
    rd.raytracing_list_bind_uniform_set(commands, bindings, 0)
    rd.raytracing_list_trace_rays(commands, 0, sbt, WIDTH, HEIGHT, 1)
    rd.raytracing_list_end()
    dispatches += 1
    if dispatches % 20 == 1:
        rd.buffer_get_data_async(output, count_hits, 0, 4)
    return true

func count_hits(bytes: PackedByteArray) -> void:
    if bytes.size()!=4: return
    last_hits = bytes.decode_u32(0)
    if last_hits > PIXELS: return
    max_hits = maxi(last_hits,max_hits)
    if last_hits > 0: illuminated += 1
