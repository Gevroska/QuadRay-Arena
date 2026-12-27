# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

var screen: TextureRect
var texture: ImageTexture
var blank := PackedByteArray()
var frames := 0
var origin := 0
var stamp := 0
var durations: Array[int] = []

var validating := false
var entered := false
var tick := 0
var released := true
const KEYS := [0, KEY_W, KEY_A, KEY_S, KEY_D, KEY_SPACE, KEY_CTRL, KEY_SHIFT, 0, 0,
    0, 0, KEY_1, KEY_2, KEY_3, KEY_4, KEY_5, KEY_6, KEY_7, KEY_8, KEY_9, KEY_TAB, KEY_ENTER, KEY_E]

func emit_packet(kind: int, a: int, b: int) -> void:
    ClassDB.class_call_static("ArenaTransport", "send_event", kind, a, b)

func release_cursor() -> void:
    if not released:
        emit_packet(3, 0, 0)
    released = true
    Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
    root.title = "QuadRay Live  |  Click to play  •  F5 restart  •  F10 quit"

func capture() -> void:
    Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
    released = false
    root.title = "QuadRay Live  |  Escape releases mouse  •  F5 restart  •  F10 quit"

func handle(event: InputEvent) -> void:
    if event is InputEventKey and not event.echo and event.pressed and event.keycode == KEY_F10:
        quit(0)
        return
    if validating:
        return
    if event is InputEventKey and not event.echo and event.pressed and event.keycode in [KEY_F6, KEY_F7, KEY_F8]:
        set_mode({KEY_F6:"faithful", KEY_F7:"enhanced", KEY_F8:"rt"}[event.keycode])
        return
    if event is InputEventKey and not event.echo:
        if event.keycode == KEY_ESCAPE and event.pressed:
            release_cursor()
            return
        if event.keycode == KEY_F5 and event.pressed:
            emit_packet(3, 0, 0)
            emit_packet(4, 0, 0)
            return
        if released:
            return
        var key := KEYS.find(event.physical_keycode)
        if key < 1:
            key = KEYS.find(event.keycode)
        if key > 0:
            emit_packet(1, key, int(event.pressed))
    if event is InputEventMouseButton:
        if released:
            if event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
                capture()
            return
        if event.button_index == MOUSE_BUTTON_LEFT or event.button_index == MOUSE_BUTTON_RIGHT:
            emit_packet(1, 8 if event.button_index == MOUSE_BUTTON_LEFT else 9, int(event.pressed))
        elif event.pressed and event.button_index in [MOUSE_BUTTON_WHEEL_UP, MOUSE_BUTTON_WHEEL_DOWN]:
            var index := 10 if event.button_index == MOUSE_BUTTON_WHEEL_UP else 11
            emit_packet(1, index, 1)
            emit_packet(1, index, 0)
    if event is InputEventMouseMotion and not released:
        emit_packet(2, roundi(event.screen_relative.x), roundi(event.screen_relative.y))

# Offline exercise only. Schedule scripted events by elapsed time, never by frame count.
var restarted := false
var loaded_at := 0
func exercise() -> void:
    if not restarted and FileAccess.file_exists(OS.get_environment("QR_START")+"1"):
        restarted = true
        emit_packet(3, 0, 0)
        emit_packet(4, 0, 0)
        entered = false
        loaded_at = Time.get_ticks_usec()
        tick = 0
        print("QR_RESTART 1")
    if restarted and Time.get_ticks_usec()-loaded_at < 2800000:
        return
    if not entered and FileAccess.file_exists(OS.get_environment("QR_START")):
        entered = true
        origin = Time.get_ticks_usec()
    if not entered:
        return
    var due := int((Time.get_ticks_usec() - origin)/100000)
    if tick <= due:
        var phase := tick % 60
        if phase == 0:
            emit_packet(1,1,1)
            emit_packet(1,8,1)
        if phase in [6,21,39,50]:
            emit_packet(1,5,1)
        if phase in [8,23,41,52]:
            emit_packet(1,5,0)
        if phase == 10:
            emit_packet(1,4,1)
        if phase == 20:
            emit_packet(1,4,0)
        if phase == 31:
            emit_packet(1,2,1)
        if phase == 42:
            emit_packet(1,2,0)
        if phase in [12,35,48]:
            emit_packet(1,8,0)
        if phase in [14,37,49]:
            emit_packet(1,8,1)
        if phase % 3 == 0:
            var turn: int = [71,155,-92,256,-147,37,106,-50][int(tick/22)%8]
            emit_packet(2,turn,0)
        if phase == 58:
            emit_packet(3,0,0)
        tick += 1

const SIZE := 960 * 540 * 4
const HEADER := SIZE * 2
var mode := "faithful"
var light: ShaderMaterial
var depth: ImageTexture
var shadow: ImageTexture
var rt: RefCounted
var scenes := 0
var animated := 0
var peak := 0
var clipped := 0
var total_us := 0
var showed := false
var previous_signature := 0
var changed := 0
var check := 0

func set_mode(target: String) -> void:
    if target == "rt" and rt == null:
        rt = preload("res://dynamic.gd").new()
        if not rt.start():
            rt.close()
            rt = null
            print("QR_FALLBACK faithful")
            target = "faithful"
    mode = target
    screen.material = null
    print("QR_PRESET ", mode)
    root.title = "QuadRay Live  |  " + mode + "  •  F6 faithful  F7 enhanced  F8 RT  F10 exit"

func vec(data: PackedByteArray, index: int) -> Vector3:
    var start := HEADER + index * 4
    return Vector3(data.decode_float(start), data.decode_float(start + 4), data.decode_float(start + 8))

func update_tex(tex: ImageTexture, bytes: PackedByteArray, format: Image.Format) -> ImageTexture:
    var img := Image.create_from_data(960, 540, false, format, bytes)
    if tex == null:
        return ImageTexture.create_from_image(img)
    tex.update(img)
    return tex

func effect(data: PackedByteArray) -> void:
    if mode == "faithful" or data.decode_float(HEADER + 48) <= 0.0:
        screen.material = null
        return
    var started := Time.get_ticks_usec()
    scenes += 1
    var count := data.decode_s32(HEADER + 56)
    var valid := count > 0 and count <= 36864 and count % 3 == 0 and data.decode_s32(HEADER + 60) == 0
    if data.decode_s32(HEADER + 60) != 0:
        clipped += 1
    if valid:
        animated += 1
        peak = maxi(peak, count)
        var signature := hash(data.slice(HEADER + 64, HEADER + 64 + count * 12))
        if signature != previous_signature:
            changed += 1
        previous_signature = signature
    depth = update_tex(depth, data.slice(SIZE, HEADER), Image.FORMAT_RF)
    light.set_shader_parameter("depth_map", depth)
    light.set_shader_parameter("eye", vec(data, 0))
    light.set_shader_parameter("ahead", vec(data, 3))
    light.set_shader_parameter("left_axis", vec(data, 6))
    light.set_shader_parameter("up_axis", vec(data, 9))
    light.set_shader_parameter("tangent", Vector2(data.decode_float(HEADER+48), data.decode_float(HEADER+52)))
    var casting := valid and mode == "rt"
    if casting:
        var pixels: PackedByteArray = rt.cast_frame(data, count)
        if pixels.size() != SIZE:
            set_mode("faithful")
            return
        shadow = update_tex(shadow, pixels, Image.FORMAT_RGBA8)
        light.set_shader_parameter("shadow_map", shadow)
    light.set_shader_parameter("use_rays", casting)
    screen.material = light
    total_us += Time.get_ticks_usec() - started
    if scenes == 50 or scenes % 2000 == 0:
        summary()
    if validating and not showed and scenes > 100 and (mode != "rt" or (casting and rt.last_hits >= 1200)):
        showed = true
        check = 1
        var local := OS.get_environment("QR_CAP")
        FileAccess.open(local + "/source.raw", FileAccess.WRITE).store_buffer(data.slice(0, SIZE))
        FileAccess.open(local + "/depth.raw", FileAccess.WRITE).store_buffer(data.slice(SIZE, HEADER))
        if casting:
            shadow.get_image().save_png(local + "/shadow.png")
        RenderingServer.frame_post_draw.connect(compare_view, CONNECT_ONE_SHOT)

func compare_view() -> void:
    var local := OS.get_environment("QR_CAP")
    root.get_texture().get_image().save_png(local + ("/on.png" if check == 1 else "/off.png"))
    if check == 1:
        check = 2
        if mode == "rt":
            light.set_shader_parameter("use_rays", false)
        else:
            screen.material = null
        call_deferred("wait_pair")
    else:
        check = 0

func wait_pair() -> void:
    RenderingServer.frame_post_draw.connect(compare_view, CONNECT_ONE_SHOT)

func summary() -> void:
    print("QR_SCENES ", scenes, " valid=", animated, " changes=", changed, " peak=", peak, " clipped=", clipped, " avg_work_us=", total_us / maxi(1, scenes))
    if rt:
        print("QR_CAST ", rt.dispatches, " positive=", rt.illuminated, " peak=", rt.max_hits)

func _finalize() -> void:
    summary()
    if rt:
        rt.close()
        rt = null

func _initialize() -> void:
    if RenderingServer.get_rendering_device() == null or RenderingServer.get_current_rendering_driver_name() != "vulkan" or RenderingServer.get_current_rendering_method() != "forward_plus":
        quit(2)
        return
    if GDExtensionManager.load_extension("res://fx.gdextension") != GDExtensionManager.LOAD_STATUS_OK or not ClassDB.class_exists("ArenaTransport"):
        quit(3)
        return
    blank.resize(HEADER + 64 + 12288 * 36)
    light = ShaderMaterial.new()
    var shader := Shader.new()
    shader.code = FileAccess.get_file_as_string("res://lighting.gdshader")
    light.shader = shader
    screen = TextureRect.new()
    screen.flip_v = true
    screen.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
    screen.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
    screen.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
    root.add_child(screen)
    origin = Time.get_ticks_usec()
    validating = "--exercise" in OS.get_cmdline_user_args()
    root.window_input.connect(handle)
    root.focus_exited.connect(release_cursor)
    Input.use_accumulated_input = false
    release_cursor()
    if validating:
        root.title = "QuadRay Live  |  Offline input test  •  F10 stop"
    set_mode(OS.get_environment("QR_PRESET"))
    print("QR_VIEW_READY")

func _process(_delta: float) -> bool:
    var now := Time.get_ticks_usec()
    if validating:
        exercise()
    if validating and frames == 300 and not FileAccess.file_exists(OS.get_environment("QR_CAP")+"/scene.png"):
        root.get_texture().get_image().save_png(OS.get_environment("QR_CAP")+"/scene.png")
    if validating and now - origin > 650000000:
        quit(4)
        return false
    if FileAccess.file_exists(OS.get_environment("QR_FINISH")):
        if durations.is_empty():
            quit(8)
            return false
        durations.sort()
        print("QR_VIEW_OK frames=", frames, " median_us=", durations[durations.size()/2],
            " p95_us=", durations[int(durations.size() * 0.95)], " p99_us=", durations[int(durations.size() * 0.99)])
        quit(0)
        return false
    if check != 0:
        return false
    var data: Variant = ClassDB.class_call_static("ArenaTransport", "receive", blank)
    if data == null:
        return false
    effect(data)
    var img := Image.create_from_data(960, 540, false, Image.FORMAT_RGBA8, data.slice(0, SIZE))
    if texture == null:
        texture = ImageTexture.create_from_image(img)
        screen.texture = texture
    else:
        texture.update(img)
    if frames > 0:
        if durations.size() < 50000:
            durations.append(now - stamp)
    stamp = now
    frames += 1
    return false
