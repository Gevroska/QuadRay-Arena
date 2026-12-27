extends SceneTree

# Standalone hardware probe. The main thread owns the local device and waits
# for each dispatch before touching the instance, reading results or tearing down.
const WIDTH := 8
const HEIGHT := 4
const PIXELS := WIDTH * HEIGHT
const BYTE_COUNT := PIXELS * 4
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

func _initialize() -> void:
    var main := RenderingServer.get_rendering_device()
    if (main == null or RenderingServer.get_current_rendering_driver_name() != "vulkan"
            or RenderingServer.get_current_rendering_method() != "forward_plus"):
        printerr("QR_RAY_ERROR renderer")
        quit(2)
        return
    if "--deny-rt" in OS.get_cmdline_user_args() or not supported(main):
        print("QR_RAY_FALLBACK")
        quit(0)
        return
    rd = RenderingServer.create_local_rendering_device()
    if rd == null:
        printerr("QR_RAY_ERROR device")
        quit(3)
        return
    if not supported(rd):
        rd.free()
        print("QR_RAY_FALLBACK")
        quit(0)
        return
    var passed := run_probe()
    resources.reverse()
    for handle in resources:
        # The TLAS references the hit record. Retire it before the table.
        if handle == sbt and hit_range > 0:
            if rd.hit_sbt_range_free(sbt, hit_range) != OK:
                passed = failed("release_hit_range")
        rd.free_rid(handle)
    rd.free()
    if passed:
        print("QR_RAY_OK trials=3 pixels_per_trial=32 hits=8,8,0")
    quit(0 if passed else 4)

func own(handle: RID) -> RID:
    if handle.is_valid():
        resources.append(handle)
    return handle

func failed(stage: String) -> bool:
    printerr("QR_RAY_ERROR ", stage)
    return false

func run_probe() -> bool:
    var source := RDShaderSource.new()
    var code := FileAccess.get_file_as_string("res://shadow.glsl")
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

    var vertices := PackedFloat32Array([-2, -2, 1, 2, -2, 1, 0, 2, 1]).to_byte_array()
    var triangle := RDAccelerationStructureGeometry.new()
    triangle.flags = RenderingDevice.ACCELERATION_STRUCTURE_GEOMETRY_OPAQUE_BIT
    triangle.vertex_buffer = own(rd.vertex_buffer_create(vertices.size(), vertices, BUILD_INPUT))
    if not triangle.vertex_buffer.is_valid():
        return failed("vertices")
    triangle.vertex_format = RenderingDevice.DATA_FORMAT_R32G32B32_SFLOAT
    triangle.vertex_stride = 12
    triangle.vertex_count = 3
    var geometry: Array[RDAccelerationStructureGeometry] = [triangle]
    blas = own(rd.blas_create(geometry, 0))
    if not blas.is_valid() or rd.blas_build(blas) != OK:
        return failed("blas")
    tlas = own(rd.tlas_create(1, 0))
    output = own(rd.storage_buffer_create(BYTE_COUNT))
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
    bindings = own(rd.uniform_set_create([scene, pixels], shader, 0))
    if not bindings.is_valid():
        return failed("bindings")

    # Row-major bits from the bottom left. Row widths are 4, 2, 2, 0.
    # Move the triangle four columns, then hide it with the instance mask.
    return (trial(-2.0, 0xff, 0x0006060f) and trial(2.0, 0xff, 0x006060f0)
        and trial(2.0, 0, 0))

func trial(offset_x: float, mask: int, expected: int) -> bool:
    var instance := RDAccelerationStructureInstance.new()
    instance.blas = blas
    instance.hit_sbt_range = hit_range
    instance.transform = Transform3D(Basis.IDENTITY, Vector3(offset_x, 0, 0))
    instance.mask = mask
    var instances: Array[RDAccelerationStructureInstance] = [instance]
    if rd.tlas_build(tlas, instances) != OK:
        return failed("tlas")
    # An unwritten pixel must fail even in the all-clear control.
    var sentinel := PackedByteArray()
    sentinel.resize(BYTE_COUNT)
    sentinel.fill(0xff)
    if rd.buffer_update(output, 0, BYTE_COUNT, sentinel) != OK:
        return failed("reset")
    var commands := rd.raytracing_list_begin()
    rd.raytracing_list_bind_raytracing_pipeline(commands, pipeline)
    rd.raytracing_list_bind_uniform_set(commands, bindings, 0)
    rd.raytracing_list_trace_rays(commands, 0, sbt, WIDTH, HEIGHT, 1)
    rd.raytracing_list_end()
    rd.submit()
    rd.sync()
    var result := rd.buffer_get_data(output)
    if result.size() != BYTE_COUNT:
        return failed("readback")
    for pixel in range(PIXELS):
        if result.decode_u32(4 * pixel) != ((expected >> pixel) & 1):
            return failed("pixel=%d expected_mask=%d" % [pixel, expected])
    return true
