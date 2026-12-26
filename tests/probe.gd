extends SceneTree

func _initialize() -> void:
    if GDExtensionManager.load_extension("res://probe.gdextension") != GDExtensionManager.LOAD_STATUS_OK:
        quit(2)
        return
    if "--gpu" in OS.get_cmdline_user_args():
        var rd := RenderingServer.get_rendering_device()
        if rd == null or RenderingServer.get_current_rendering_driver_name() != "vulkan" or RenderingServer.get_current_rendering_method() != "forward_plus":
            quit(3)
            return
        print("QR_VULKAN query=", rd.has_feature(RenderingDevice.SUPPORTS_RAY_QUERY),
              " pipeline=", rd.has_feature(RenderingDevice.SUPPORTS_RAYTRACING_PIPELINE))
    print("QR_SMOKE_OK")
    quit(0)
