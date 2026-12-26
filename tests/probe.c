/* Asset-free C ABI check. Use the interface emitted by the selected editor. */
#include <stdio.h>
#include "gdextension_interface.h"

static void start(void *data, GDExtensionInitializationLevel level) {
    (void)data;
    if (level == GDEXTENSION_INITIALIZATION_SCENE) {
        puts("QR_EXTENSION_READY");
        fflush(stdout);
    }
}

static void stop(void *data, GDExtensionInitializationLevel level) {
    (void)data;
    (void)level;
}

__declspec(dllexport) GDExtensionBool qr_probe(
    GDExtensionInterfaceGetProcAddress lookup, GDExtensionClassLibraryPtr library,
    GDExtensionInitialization *init) {
    if (!library || !lookup || !init || !lookup("get_godot_version")) return 0;
    init->minimum_initialization_level = GDEXTENSION_INITIALIZATION_SCENE;
    init->userdata = NULL;
    init->initialize = start;
    init->deinitialize = stop;
    return 1;
}
