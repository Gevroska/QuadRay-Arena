// SPDX-License-Identifier: GPL-2.0-or-later
// Local Godot frame receiver, Windows x64, stock 4.8 ABI.
#include <cstdio>
#include <cstring>
#include <thread>
#include "gdextension_interface.h"
#include "native_bus.h"
#include <timeapi.h>
namespace {
GDExtensionInterfaceGetProcAddress lookup;
GDExtensionClassLibraryPtr library;
std::thread::id owner;
QRBus *bus;
unsigned last;
template<class T> T api(const char *s) {return reinterpret_cast<T>(lookup(s));}
struct Name {
    void *p;
    explicit Name(const char *s) {api<GDExtensionInterfaceStringNameNewWithLatin1Chars>(
        "string_name_new_with_latin1_chars")(&p,s,false);}
    ~Name() {api<GDExtensionInterfaceVariantGetPtrDestructor>("variant_get_ptr_destructor")(
        GDEXTENSION_VARIANT_TYPE_STRING_NAME)(&p);}
};
void receive(void *,GDExtensionClassInstancePtr,const GDExtensionConstVariantPtr *args,
             GDExtensionInt n,GDExtensionVariantPtr result,GDExtensionCallError *error) {
    auto nil=api<GDExtensionInterfaceVariantNewNil>("variant_new_nil");
    auto type=api<GDExtensionInterfaceVariantGetType>("variant_get_type");
    constexpr auto bytes=GDEXTENSION_VARIANT_TYPE_PACKED_BYTE_ARRAY;
    error->error=GDEXTENSION_CALL_OK;
if (std::this_thread::get_id()!=owner || !bus || (n!=1 && n!=2) || type(args[0])!=bytes) {
        nil(result); return;
    }
    const unsigned char *data=nullptr;
    unsigned length=0;
    QRSlot *acquired=nullptr;
    if(n==2) {
        if(type(args[1])!=GDEXTENSION_VARIANT_TYPE_INT) {nil(result);return;}
        GDExtensionInt id=0;
        api<GDExtensionInterfaceGetVariantToTypeConstructor>("get_variant_to_type_constructor")(
            GDEXTENSION_VARIANT_TYPE_INT)(&id,const_cast<void *>(args[1]));
        if(id<=0 || id>=QR_TEXTURES){nil(result);return;}
        auto &t=bus->textures[id];
        length=InterlockedCompareExchange(&t.size,0,0);
        if(length<20 || length>QR_POOL || t.start>QR_POOL-length){nil(result);return;}
        data=bus->pool+t.start;
    } else {
        for(auto &slot:bus->slots) {
            if(InterlockedCompareExchange(&slot.state,3,2)!=2) continue;
            if(slot.number<=last || slot.length<64 || slot.length>QR_BLOCK) {InterlockedExchange(&slot.state,0);continue;}
            acquired=&slot;
            data=slot.data;length=slot.length;
            break;
        }
    }
    if(!data) {nil(result);return;}
    api<GDExtensionInterfaceVariantNewCopy>("variant_new_copy")(result,args[0]);
    Name resize("resize");
    alignas(16) unsigned char arg[64]{},outcome[64]{};
    int64_t want=length;
    auto encode=api<GDExtensionInterfaceGetVariantFromTypeConstructor>("get_variant_from_type_constructor");
    encode(GDEXTENSION_VARIANT_TYPE_INT)(arg,&want);
    GDExtensionConstVariantPtr a[1]={arg};
    GDExtensionCallError e{};
    auto call=api<GDExtensionInterfaceVariantCall>("variant_call");
    call(result,&resize.p,a,1,outcome,&e);
    auto destroy=api<GDExtensionInterfaceVariantDestroy>("variant_destroy");
    destroy(arg);destroy(outcome);
    Name size("size");
    call(result,&size.p,nullptr,0,outcome,&e);
    int64_t actual=0;
    if(e.error==GDEXTENSION_CALL_OK && type(outcome)==GDEXTENSION_VARIANT_TYPE_INT)
        api<GDExtensionInterfaceGetVariantToTypeConstructor>("get_variant_to_type_constructor")(
            GDEXTENSION_VARIANT_TYPE_INT)(&actual,outcome);
    destroy(outcome);
    bool ok=false;
    if(actual==want) {
        void *array=api<GDExtensionInterfaceGetVariantGetInternalPtrFunc>("variant_get_ptr_internal_getter")(bytes)(result);
        auto dst=api<GDExtensionInterfacePackedByteArrayOperatorIndex>("packed_byte_array_operator_index")(array,0);
        if(dst){memcpy(dst,data,length);ok=true;}
    }
    if(!ok){destroy(result);nil(result);}
    if(acquired){
        if(ok){last=acquired->number;InterlockedIncrement(&bus->displayed);}
        InterlockedExchange(&acquired->state,0);
    }
}

void send_event(void *,GDExtensionClassInstancePtr,const GDExtensionConstVariantPtr *args,
                GDExtensionInt n,GDExtensionVariantPtr result,GDExtensionCallError *error) {
    api<GDExtensionInterfaceVariantNewNil>("variant_new_nil")(result);
    error->error=GDEXTENSION_CALL_OK;
    if (std::this_thread::get_id()!=owner || !bus || n!=3) {
        error->error=GDEXTENSION_CALL_ERROR_INVALID_METHOD;
        return;
    }
    const DWORD stamp=qr_stamp();
    auto type=api<GDExtensionInterfaceVariantGetType>("variant_get_type");
    auto decode=api<GDExtensionInterfaceGetVariantToTypeConstructor>(
        "get_variant_to_type_constructor")(GDEXTENSION_VARIANT_TYPE_INT);
    GDExtensionInt words[3]{};
    for (unsigned i=0;i<3;i++) {
        if (type(args[i])!=GDEXTENSION_VARIANT_TYPE_INT) {InterlockedIncrement(&bus->wrong);return;}
        decode(words+i,const_cast<void *>(args[i]));
        if (words[i]<-32768 || words[i]>32767) {InterlockedIncrement(&bus->wrong);return;}
    }
    LONG index=bus->write;
    if ((index+1)%512==InterlockedCompareExchange(&bus->read,0,0)) {
        InterlockedIncrement(&bus->overflow);
        return;
    }
    auto &ev=bus->events[index];
    ev.stamp=stamp;ev.kind=(uint32_t)words[0];ev.a=(int32_t)words[1];ev.b=(int32_t)words[2];
    InterlockedExchange(&bus->write,(index+1)%512);
}
void init(void *,GDExtensionInitializationLevel level) {
    if(level!=GDEXTENSION_INITIALIZATION_SCENE) return;
    owner=std::this_thread::get_id();
    bus=qr_connect();
    if(!bus) return;
    Name cls("ArenaTransport"), parent("Object"), method("receive"), empty("");
    GDExtensionClassCreationInfo6 info{};
    info.is_abstract=info.is_exposed=true;
    info.free_instance_func=[](void *,GDExtensionClassInstancePtr){};
    api<GDExtensionInterfaceClassdbRegisterExtensionClass6>("classdb_register_extension_class6")(
        library,&cls.p,&parent.p,&info);
    void *hint=nullptr;
    api<GDExtensionInterfaceStringNewWithLatin1Chars>("string_new_with_latin1_chars")(&hint,"");
    GDExtensionPropertyInfo property{};
    property.type=GDEXTENSION_VARIANT_TYPE_NIL;
    property.name=property.class_name=&empty.p;
    property.hint_string=&hint;
    property.usage=131072; // Variant
    GDExtensionClassMethodInfo call{};
    call.name=&method.p;
    call.method_flags=GDEXTENSION_METHOD_FLAG_STATIC|GDEXTENSION_METHOD_FLAG_VARARG;
    call.has_return_value=true;
    call.return_value_info=&property;
    call.call_func=receive;
    api<GDExtensionInterfaceClassdbRegisterExtensionClassMethod>("classdb_register_extension_class_method")(
        library,&cls.p,&call);
    Name send("send_event");
    call.name=&send.p;
    call.has_return_value=false;
    call.return_value_info=nullptr;
    call.call_func=send_event;
    api<GDExtensionInterfaceClassdbRegisterExtensionClassMethod>("classdb_register_extension_class_method")(
        library,&cls.p,&call);
    api<GDExtensionInterfaceVariantGetPtrDestructor>("variant_get_ptr_destructor")(
        GDEXTENSION_VARIANT_TYPE_STRING)(&hint);
}
void fini(void *,GDExtensionInitializationLevel level) {
    if(level!=GDEXTENSION_INITIALIZATION_SCENE || !bus) return;
    Name cls("ArenaTransport");
    api<GDExtensionInterfaceClassdbUnregisterExtensionClass>("classdb_unregister_extension_class")(
        library,&cls.p);
    InterlockedExchange(&bus->shutdown,1);
    UnmapViewOfFile(bus); bus=nullptr;
}
}
extern "C" __declspec(dllexport) GDExtensionBool arena_entry(
    GDExtensionInterfaceGetProcAddress get,GDExtensionClassLibraryPtr lib,GDExtensionInitialization *i) {
    if(!get || !lib || !i) return false;
    lookup=get; library=lib;
    i->minimum_initialization_level=GDEXTENSION_INITIALIZATION_SCENE;
    i->userdata=nullptr; i->initialize=init; i->deinitialize=fini;
    return true;
}
