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
    root.title = "QuadRay Classic  |  Click to play  •  F5 restart  •  F10 quit"

func capture() -> void:
    Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
    released = false
    root.title = "QuadRay Classic  |  Escape releases mouse  •  F5 restart  •  F10 quit"

func handle(event: InputEvent) -> void:
    if event is InputEventKey and not event.echo and event.pressed and event.keycode == KEY_F10:
        quit(0)
        return
    if validating:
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
func exercise() -> void:
    if not entered and FileAccess.file_exists(OS.get_environment("QR_START")):
        entered = true
        origin = Time.get_ticks_usec()
    if not entered:
        return
    var due := int((Time.get_ticks_usec() - origin)/100000)
    if tick <= due:
        var phase := tick % 60
        if phase == 0:
            emit_packet(1, 1, 1)
            emit_packet(1, 8, 1)
        if phase in [4, 23, 45]:
            emit_packet(1, 5, 1)
        if phase in [6, 25, 47]:
            emit_packet(1, 5, 0)
        if phase == 12:
            emit_packet(1, 4, 1)
        if phase == 24:
            emit_packet(1, 1, 0)
        if phase == 32:
            emit_packet(1, 4, 0)
        if phase == 47:
            emit_packet(1, 8, 0)
        if phase == 49:
            emit_packet(1, 8, 1)
        if phase == 56:
            emit_packet(3, 0, 0)
        if phase % 4 == 0:
            emit_packet(2, 67, 0)
        tick += 1

func _initialize() -> void:
    if RenderingServer.get_rendering_device() == null or RenderingServer.get_current_rendering_driver_name() != "vulkan" or RenderingServer.get_current_rendering_method() != "forward_plus":
        quit(2)
        return
    if GDExtensionManager.load_extension("res://play.gdextension") != GDExtensionManager.LOAD_STATUS_OK or not ClassDB.class_exists("ArenaTransport"):
        quit(3)
        return
    blank.resize(960 * 540 * 4)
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
        root.title = "QuadRay Classic  |  Offline input test  •  F10 stop"
    print("QR_VIEW_READY")

func _process(_delta: float) -> bool:
    var now := Time.get_ticks_usec()
    if validating:
        exercise()
    if validating and now - origin > 450000000:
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
    var data: Variant = ClassDB.class_call_static("ArenaTransport", "receive", blank)
    if data == null:
        return false
    var img := Image.create_from_data(960, 540, false, Image.FORMAT_RGBA8, data)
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
