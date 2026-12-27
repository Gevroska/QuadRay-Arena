extends SceneTree

# These regions use source coordinates, measured from the bottom left.
# The artificial shadow deliberately covers part of the zero-depth HUD.
const SIZE := Vector2i(128, 128)
const HUD := Rect2i(5, 14, 31, 9)
const MASK := Rect2i(12, 9, 48, 24)
const EMITTER := Rect2i(80, 82, 20, 6)
const EYE_HEIGHT := 96.0
const WALL_DISTANCE := 1536.0

func _initialize() -> void:
    if (RenderingServer.get_rendering_device() == null
            or RenderingServer.get_current_rendering_driver_name() != "vulkan"
            or RenderingServer.get_current_rendering_method() != "forward_plus"):
        fail_probe("renderer")
        return
    root.size = SIZE
    run_probe.call_deferred()

func fail_probe(stage: String) -> void:
    printerr("QR_LIGHTING_ERROR ", stage)
    quit(2)

func fill_scene(source: Image, depth: Image, mask: Image) -> void:
    # A level camera faces a wall above a flat floor at world Z = 0.
    for y in range(SIZE.y):
        var slope := 1.0 - 2.0 * (y + 0.5) / SIZE.y
        var distance := WALL_DISTANCE
        if slope > 0.0:
            distance = minf(distance, EYE_HEIGHT / slope)
        var row_color := Color("236ca3") if distance < WALL_DISTANCE else Color("a43d18")
        for x in range(SIZE.x):
            source.set_pixel(x, y, row_color)
            depth.set_pixel(x, y, Color(distance, 0.0, 0.0))
    source.fill_rect(EMITTER, Color("ffcf61"))
    source.fill_rect(HUD, Color.MAGENTA)
    depth.fill_rect(HUD, Color.BLACK)
    mask.fill(Color.BLACK)
    mask.fill_rect(MASK, Color.WHITE)

# The scene tree owns the rectangle. Read each completed frame on the main
# thread before changing its material or uniforms for the next draw.
func capture_frame() -> Image:
    await process_frame
    await RenderingServer.frame_post_draw
    return root.get_texture().get_image()

func run_probe() -> void:
    var code := FileAccess.get_file_as_string("res://lighting.gdshader")
    if code.is_empty():
        fail_probe("source")
        return
    var source := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RGBA8)
    var depth := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_RF)
    var mask := Image.create_empty(SIZE.x, SIZE.y, false, Image.FORMAT_R8)
    fill_scene(source, depth, mask)
    var rect := TextureRect.new()
    rect.texture = ImageTexture.create_from_image(source)
    rect.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
    rect.flip_v = true
    rect.size = Vector2(SIZE)
    root.add_child(rect)
    var baseline := await capture_frame()

    var shader := Shader.new()
    shader.code = code
    var material := ShaderMaterial.new()
    material.shader = shader
    material.set_shader_parameter("depth_map", ImageTexture.create_from_image(depth))
    material.set_shader_parameter("shadow_map", ImageTexture.create_from_image(mask))
    material.set_shader_parameter("eye", Vector3(0, 0, EYE_HEIGHT))
    material.set_shader_parameter("ahead", Vector3(1, 0, 0))
    material.set_shader_parameter("left_axis", Vector3(0, 1, 0))
    material.set_shader_parameter("up_axis", Vector3(0, 0, 1))
    material.set_shader_parameter("tangent", Vector2.ONE)
    material.set_shader_parameter("use_rays", false)
    rect.material = material
    var enhanced := await capture_frame()
    material.set_shader_parameter("use_rays", true)
    var shadowed := await capture_frame()
    var error := compare_frames(baseline, enhanced, shadowed)
    if not error.is_empty():
        fail_probe(error)
        return
    print("QR_LIGHTING_OK")
    quit(0)

func compare_frames(baseline: Image, enhanced: Image, shadowed: Image) -> String:
    for frame in [baseline, enhanced, shadowed]:
        if frame == null or frame.get_size() != SIZE:
            return "readback"
    var top := baseline.get_pixel(64, 0)
    var bottom := baseline.get_pixel(64, SIZE.y - 1)
    if top.r <= top.b or bottom.b <= bottom.r:
        return "orientation"
    var changed := 0
    for y in range(SIZE.y):
        for x in range(SIZE.x):
            var source_pixel := Vector2i(x, SIZE.y - 1 - y)
            var original := baseline.get_pixel(x, y)
            var lit := enhanced.get_pixel(x, y)
            var cast := shadowed.get_pixel(x, y)
            if HUD.has_point(source_pixel):
                if original != Color.MAGENTA or lit != original or cast != original:
                    return "hud"
            elif MASK.has_point(source_pixel):
                if lit.get_luminance() - cast.get_luminance() < 0.05:
                    return "shadow"
            else:
                if cast != lit:
                    return "mask_leak"
                if absf(lit.b - original.b) > 0.02:
                    changed += 1
    if changed < 4096:
        return "enhancement"
    return ""
