// Godot 4.8 Windows x64, one session per scene-level load.
#include "contracts.hpp"
#include "gdextension_interface.h"
#include <cstdio>
#include <initializer_list>
#include <thread>

namespace {
using namespace qr::v1;
GDExtensionInterfaceGetProcAddress lookup;
GDExtensionClassLibraryPtr library;
GDExtensionInterfaceVariantGetType type_of;
GDExtensionTypeFromVariantConstructorFunc as_int;
GDExtensionInterfaceVariantNewNil nil;
Host *host;
std::uint64_t received, max_age;
bool failed;
std::thread::id owner;

template<class T> T api(const char *name) {
    return reinterpret_cast<T>(lookup(name));
}

// The selected engine's StringName is pointer-sized. Destroy each temporary
// after registration, before unloading any storage owned by this DLL.
struct Name {
    void *value;
    explicit Name(const char *s) {
        api<GDExtensionInterfaceStringNameNewWithLatin1Chars>(
            "string_name_new_with_latin1_chars")(&value, s, false);
    }
    ~Name() {
        api<GDExtensionInterfaceVariantGetPtrDestructor>("variant_get_ptr_destructor")(
            GDEXTENSION_VARIANT_TYPE_STRING_NAME)(&value);
    }
    Name(const Name &) = delete;
};

void consume(void *, const Input &event) noexcept {
    ++received;
    if (event.order != received || event.a != 3 || event.b != -7 || event.kind != Kind::motion)
        failed = true;
}

// One integer pumps due work. Two integers supply ingress time and sequence.
void dispatch(void *, GDExtensionClassInstancePtr, const GDExtensionConstVariantPtr *args,
              GDExtensionInt count, GDExtensionVariantPtr result, GDExtensionCallError *error) {
    nil(result);
    // Set before method registration. Unload only after all callers have joined.
    if (std::this_thread::get_id() != owner) {
        error->error = GDEXTENSION_CALL_ERROR_INVALID_METHOD;
        return;
    }
    error->error = GDEXTENSION_CALL_OK;
    if (count < 1 || count > 2 || !host) {
        failed = true;
        return;
    }
    GDExtensionInt values[2]{};
    for (int i = 0; i < count; ++i) {
        if (type_of(args[i]) != GDEXTENSION_VARIANT_TYPE_INT) {
            failed = true;
            return;
        }
        as_int(&values[i], const_cast<void *>(args[i]));
        if (values[i] < 0) {
            failed = true;
            return;
        }
    }
    auto now = static_cast<std::uint64_t>(values[0]);
    if (count == 2) {
        Input event{now, static_cast<std::uint64_t>(values[1]), Kind::motion, 3, -7};
        if (enqueue(host, event) != Status::ok) failed = true;
    } else {
        const auto batch = pump(host, now, 1, consume, nullptr);
        if (batch.status != Status::ok || batch.count != 1) failed = true;
        if (batch.oldest_age_us > max_age) max_age = batch.oldest_age_us;
    }
}

void initialize(void *, GDExtensionInitializationLevel level) {
    if (level != GDEXTENSION_INITIALIZATION_SCENE) return;
    owner = std::this_thread::get_id();
    received = max_age = 0;
    host = create();
    failed = !host || start(host, Mode::free, 1) != Status::ok;
    Name name("QuadRayProbe"), parent("Object"), method("dispatch");
    GDExtensionClassCreationInfo6 info{};
    info.is_abstract = info.is_exposed = true;
    info.free_instance_func = [](void *, GDExtensionClassInstancePtr) {};
    api<GDExtensionInterfaceClassdbRegisterExtensionClass6>("classdb_register_extension_class6")(
        library, &name.value, &parent.value, &info);
    GDExtensionClassMethodInfo call{};
    call.name = &method.value;
    call.method_flags = GDEXTENSION_METHOD_FLAG_STATIC | GDEXTENSION_METHOD_FLAG_VARARG;
    call.call_func = dispatch;
    api<GDExtensionInterfaceClassdbRegisterExtensionClassMethod>("classdb_register_extension_class_method")(
        library, &name.value, &call);
    std::puts("QR_OPEN");
    std::fflush(stdout);
}

void deinitialize(void *, GDExtensionInitializationLevel level) {
    if (level != GDEXTENSION_INITIALIZATION_SCENE) return;
    Name name("QuadRayProbe");
    api<GDExtensionInterfaceClassdbUnregisterExtensionClass>("classdb_unregister_extension_class")(
        library, &name.value);
    const auto stopped = stop(host);
    const auto freed = destroy(host);
    host = nullptr;
    if (!failed && received == 2 && stopped == Status::ok && freed == Status::ok)
        std::printf("QR_CLOSE max_age_us=%llu\n", static_cast<unsigned long long>(max_age));
    else std::puts("QR_FAILED");
    std::fflush(stdout);
}
} // namespace

extern "C" __declspec(dllexport) GDExtensionBool qr_entry(
    GDExtensionInterfaceGetProcAddress get, GDExtensionClassLibraryPtr lib,
    GDExtensionInitialization *init) {
    if (!get || !lib || !init) return false;
    lookup = get;
    library = lib;
    for (auto *key : {"classdb_register_extension_class6", "classdb_register_extension_class_method",
                      "classdb_unregister_extension_class", "string_name_new_with_latin1_chars",
                      "variant_get_ptr_destructor", "get_variant_to_type_constructor"})
        if (!lookup(key)) return false;
    type_of = api<GDExtensionInterfaceVariantGetType>("variant_get_type");
    nil = api<GDExtensionInterfaceVariantNewNil>("variant_new_nil");
    as_int = api<GDExtensionInterfaceGetVariantToTypeConstructor>(
        "get_variant_to_type_constructor")(GDEXTENSION_VARIANT_TYPE_INT);
    if (!type_of || !nil || !as_int) return false;
    init->minimum_initialization_level = GDEXTENSION_INITIALIZATION_SCENE;
    init->userdata = nullptr;
    init->initialize = initialize;
    init->deinitialize = deinitialize;
    return true;
}
