extends SceneTree

const EXT := "res://boundary.gdextension"
const PROBE := &"QuadRayProbe"
var step := 0
var origin_us := 0
var child: Dictionary
var pipe: FileAccess
var sent := 0
var stamp_us := 0
var latencies: Array[int] = []
var done := false

func _initialize() -> void:
    if "--gpu" in OS.get_cmdline_user_args():
        if RenderingServer.get_rendering_device() == null or RenderingServer.get_current_rendering_driver_name() != "vulkan" or RenderingServer.get_current_rendering_method() != "forward_plus":
            quit(8)
            return
        print("QR_FORWARD_VULKAN")
    child = OS.execute_with_pipe(ProjectSettings.globalize_path("res://fixture.exe"), ["--pipe-v1"], false)
    if child.is_empty():
        quit(4)
        return
    pipe = child.stdio
    origin_us = Time.get_ticks_usec()

func _finalize() -> void:
    if not child.is_empty() and not done and OS.is_process_running(child.pid):
        OS.kill(child.pid)

# Only one packet in flight. Never wait for the other process on the host thread.
func exchange() -> void:
    var now := Time.get_ticks_usec() - origin_us
    if now - stamp_us > 5000000:
        quit(5)
        return
    if sent == 65:
        if OS.is_process_running(child.pid):
            return
        if OS.get_process_exit_code(child.pid) != 0:
            quit(6)
            return
        done = true
        latencies.sort()
        print("QR_PIPE samples=64 p50_us=", latencies[31], " p95_us=", latencies[60], " p99_us=", latencies[63])
        return
    if sent > latencies.size():
        if pipe.get_length() < 16:
            return
        var reply := pipe.get_buffer(16)
        if reply.size() != 16 or reply.decode_u64(0) != sent or reply.decode_u64(8) != stamp_us:
            quit(7)
            return
        latencies.append(Time.get_ticks_usec() - origin_us - stamp_us)
    sent += 1
    stamp_us = Time.get_ticks_usec() - origin_us
    var message := PackedByteArray()
    message.resize(16)
    message.encode_u64(0, sent if sent <= 64 else 0)
    message.encode_u64(8, stamp_us if sent <= 64 else 1)
    if not pipe.store_buffer(message):
        quit(9)

func _process(_delta: float) -> bool:
    if not done:
        exchange()
        return false
    var phase := step % 4
    if phase == 0:
        if GDExtensionManager.load_extension(EXT) != GDExtensionManager.LOAD_STATUS_OK or not ClassDB.class_exists(PROBE):
            quit(2)
            return false
        origin_us = Time.get_ticks_usec()
        var stamp := Time.get_ticks_usec() - origin_us
        ClassDB.class_call_static(PROBE, &"dispatch", stamp, 1)
        ClassDB.class_call_static(PROBE, &"dispatch", stamp, 2)
    elif phase < 3:
        ClassDB.class_call_static(PROBE, &"dispatch", Time.get_ticks_usec() - origin_us)
    else:
        if GDExtensionManager.unload_extension(EXT) != GDExtensionManager.LOAD_STATUS_OK or ClassDB.class_exists(PROBE):
            quit(3)
            return false
    step += 1
    if step == 12:
        print("QR_LIFECYCLE_OK")
        quit(0)
    return false
