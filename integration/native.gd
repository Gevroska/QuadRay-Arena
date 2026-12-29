# SPDX-License-Identifier: GPL-2.0-or-later
extends SceneTree

var screen: TextureRect
var texture: Texture2DRD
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
    root.title = "QuadRay Arena  /  Native  |  Click to play  •  F5 restart  •  F10 quit"

func capture() -> void:
    # Loading a match may finish after the player switches applications.
    # Keep the cursor released until a click in this window.
    if not root.has_focus():
        release_cursor()
        return
    Input.mouse_mode = Input.MOUSE_MODE_CAPTURED
    released = false
    root.title = "QuadRay Arena  /  Native  |  Escape releases mouse  •  F5 restart  •  F10 quit"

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
var restart_count := 0
var restarted := false
var loaded_at := 0
func live_input() -> void:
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

var warm_epoch := 0
func exercise() -> void:
    if OS.get_environment("QR_WARM") == "1" and warm_epoch < 5:
        if FileAccess.file_exists(OS.get_environment("QR_START")+"-reload-"+str(warm_epoch+1)):
            warm_epoch += 1
            emit_packet(3,0,0)
            emit_packet(4,0,0)
            print("QR_WARM ",warm_epoch)
        return
    if OS.get_environment("QR_MODE")=="live":
        live_input()
        return
    if restart_count<2 and FileAccess.file_exists(OS.get_environment("QR_START")+str(restart_count+1)):
        restarted = true
        restart_count += 1
        emit_packet(3,0,0)
        emit_packet(4,0,0)
        entered=false
        loaded_at=Time.get_ticks_usec()
        tick=0
        print("QR_RESTART ",restart_count)
    if restarted and Time.get_ticks_usec()-loaded_at<2800000: return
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

var renderer = preload("res://native_render.gd").new()
var initialized := false
var pending := false
var resident := {}
var mode := "faithful"
var samples := 0
var light := ShaderMaterial.new()
var depth: Texture2DRD
var shadow: Texture2DRD
var hold := false
var paired := false
var casting := false
var has_camera := false
var world_probe: Variant = null

func set_mode(target: String) -> void:
    mode = target
    var main := RenderingServer.get_rendering_device()
    if mode == "rt" and (OS.get_environment("QR_DENY") == "1" or not main.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE) or not main.has_feature(RenderingDevice.SUPPORTS_BUFFER_DEVICE_ADDRESS)):
        mode = "faithful"
        print("QR_FALLBACK faithful")
    print("QR_PRESET ",mode)

func sample_screen() -> void:
    if samples >= 3: return
    var image := root.get_texture().get_image()
    var bytes := image.get_data()
    var colors := {}
    var bright := 0
    for i in range(0,bytes.size()-4,4*101):
        colors[bytes.decode_u32(i)] = true
        if bytes[i]+bytes[i+1]+bytes[i+2] > 120: bright += 1
    print("QR_NATIVE_IMAGE colors=",colors.size()," bright=",bright," checksum=",bytes.hex_encode().sha256_text().left(12))
    samples += 1

func completed(rid: RID, number: int) -> void:
    if number < 0:
        quit(6)
        return
    if not initialized:
        texture = Texture2DRD.new()
        texture.texture_rd_rid = rid
        screen.texture = texture
        var stage := Shader.new()
        stage.code = FileAccess.get_file_as_string("res://lighting.gdshader")
        light.shader = stage
        depth = Texture2DRD.new()
        depth.texture_rd_rid = renderer.distance_tex
        shadow = Texture2DRD.new()
        shadow.texture_rd_rid = renderer.mask
        light.set_shader_parameter("depth_map",depth)
        light.set_shader_parameter("shadow_map",shadow)
        initialized = true
        print("QR_VIEW_READY")
        return
    var now := Time.get_ticks_usec()
    if frames > 0 and durations.size() < 50000: durations.append(now-stamp)
    stamp = now
    frames = number
    if validating and frames in [85,165,245]:
        RenderingServer.frame_post_draw.connect(sample_screen,CONNECT_ONE_SHOT)
    if validating and not paired and mode != "faithful" and has_camera and frames > 130:
        if mode == "enhanced" or (casting and renderer.rt and renderer.rt.max_hits>100):
            hold = true
            RenderingServer.frame_post_draw.connect(compare_pair,CONNECT_ONE_SHOT)
    pending = false

var read_source := PackedByteArray()
var read_depth := PackedByteArray()
var read_mask := PackedByteArray()

func read_pair() -> void:
    read_source = renderer.rd.texture_get_data(renderer.target,0)
    read_depth = renderer.rd.texture_get_data(renderer.distance_tex,0)
    if casting: read_mask = renderer.rd.texture_get_data(renderer.mask,0)
    call_deferred("save_pair")

func compare_pair() -> void:
    if paired:
        save_pair()
    else:
        RenderingServer.call_on_render_thread(read_pair)

func save_pair() -> void:
    var local := OS.get_environment("QR_CAP")
    if not paired:
        FileAccess.open(local+"/source.raw",FileAccess.WRITE).store_buffer(read_source)
        var bytes := read_depth
        FileAccess.open(local+"/depth.raw",FileAccess.WRITE).store_buffer(bytes)
        if casting:
            var pixels := read_mask
            var hit := Image.create_from_data(960,540,false,Image.FORMAT_RGBA8,pixels)
            var pop := 0
            for i in range(0,pixels.size(),4):
                if pixels[i]: pop+=1
            if pop<100:
                hold=false
                return
            hit.save_png(local+"/shadow.png")
        root.get_texture().get_image().save_png(local+"/on.png")
        paired = true
        if mode=="rt": light.set_shader_parameter("use_rays",false)
        else: screen.material=null
        call_deferred("wait_pair")
    else:
        root.get_texture().get_image().save_png(local+"/off.png")
        print("QR_PAIR_OK")
        hold=false

func wait_pair() -> void:
    RenderingServer.frame_post_draw.connect(compare_pair,CONNECT_ONE_SHOT)

const HudLayout := preload("res://hud_layout.gd")
var sight: HudLayout.Sight

func _finalize() -> void:
    if is_instance_valid(sight): sight.detach()
    if texture:
        if is_instance_valid(screen): screen.material = null
        light.set_shader_parameter("depth_map",null)
        light.set_shader_parameter("shadow_map",null)
        depth.texture_rd_rid = RID()
        shadow.texture_rd_rid = RID()
        if is_instance_valid(screen): screen.texture = null
        texture.texture_rd_rid = RID()
    if renderer:
        RenderingServer.call_on_render_thread(renderer.close)

func _initialize() -> void:
    if RenderingServer.get_rendering_device() == null or RenderingServer.get_current_rendering_driver_name() != "vulkan" or RenderingServer.get_current_rendering_method() != "forward_plus":
        quit(2)
        return
    if GDExtensionManager.load_extension("res://native.gdextension") != GDExtensionManager.LOAD_STATUS_OK or not ClassDB.class_exists("ArenaTransport"):
        quit(3)
        return
    if OS.get_environment("QR_PATH_VIEW") == "1":
        var candidate: Variant = load("res://path_view.gd").new()
        if candidate.available(RenderingServer.get_rendering_device()):
            renderer.path_view = candidate
        else:
            print("QR_PATH_FALLBACK unsupported")
    elif OS.get_environment("QR_TRACE_WORLD") == "1":
        world_probe = load("res://world_trace.gd").new()
    screen = TextureRect.new()
    screen.flip_v = false
    screen.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
    screen.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
    screen.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
    root.add_child(screen)
    sight = HudLayout.Sight.new()
    screen.add_child(sight)
    renderer.sight_frame = sight.frame
    origin = Time.get_ticks_usec()
    validating = "--exercise" in OS.get_cmdline_user_args()
    root.window_input.connect(handle)
    root.focus_exited.connect(release_cursor)
    Input.use_accumulated_input = false
    release_cursor()
    if validating:
        root.title = "QuadRay Arena  /  Native  |  Offline input test  •  F10 stop"
    set_mode(OS.get_environment("QR_PRESET"))
    RenderingServer.call_on_render_thread(renderer.init.bind(completed))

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
    if not initialized or pending or hold: return false
    var packet: Variant = ClassDB.class_call_static("ArenaTransport", "receive", PackedByteArray())
    if packet == null: return false
    var b: PackedByteArray = packet
    var n := b.decode_u32(4)
    var length := b.decode_u32(8)
    var end := 64+length+n*144
    if b.decode_u32(0)!=0x51520004 or n>4096 or length%96!=0 or end+b.decode_u32(48)!=b.size():
        print("QR_NATIVE_FAIL layout ",b.size()," ",n," ",length)
        quit(7)
        return false
    var new_images := {}
    for p in range(64+length,end,144):
        for offset in [96,100]:
            var id := b.decode_u32(p+offset)
            if id == 0 or resident.has(id): continue
            var raw: Variant = ClassDB.class_call_static("ArenaTransport","receive",PackedByteArray(),id)
            if raw == null:
                print("QR_NATIVE_FAIL image ",id)
                quit(9)
                return false
            resident[id] = true
            new_images[id] = raw
    has_camera = b.decode_u32(48)>=64
    var snapshot: Dictionary = {}
    if renderer.path_view != null and has_camera and mode == "faithful":
        snapshot = renderer.path_view.prepare(b, end)
    if world_probe != null and has_camera:
        world_probe.submit(b, end)
    casting = false
    if mode != "faithful" and has_camera:
        var size := b.decode_s32(end+56)
        casting = mode == "rt" and size>0 and size<=36864 and size%3==0 and b.decode_s32(end+60)==0
        for k in 4:
            var j := end+k*12
            var value := Vector3(b.decode_float(j),b.decode_float(j+4),b.decode_float(j+8))
            if k==3: value = -value
            light.set_shader_parameter(["eye","ahead","left_axis","up_axis"][k],value)
        light.set_shader_parameter("tangent",Vector2(b.decode_float(end+48),b.decode_float(end+52)))
        light.set_shader_parameter("use_rays",casting)
        screen.material=light
    else:
        screen.material=null
    pending = true
    RenderingServer.call_on_render_thread(renderer.draw.bind(b,new_images,mode,snapshot))
    return false
