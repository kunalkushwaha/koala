// L06E: see CKoalaTestSupport.h. libsystemd's sd-bus, loaded at run time.
#include "CKoalaTestSupport.h"

#include <errno.h>

#ifdef __linux__
#include <dlfcn.h>
#include <unistd.h>

typedef struct sd_bus sd_bus;

int koala_test_emit_prepare_for_sleep(int sleeping, int own_name) {
    void *library = dlopen("libsystemd.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!library) return -ENOENT;
    int (*open_system)(sd_bus **) = (int (*)(sd_bus **))dlsym(library, "sd_bus_open_system");
    int (*request_name)(sd_bus *, const char *, unsigned long long) =
        (int (*)(sd_bus *, const char *, unsigned long long))dlsym(library, "sd_bus_request_name");
    int (*emit)(sd_bus *, const char *, const char *, const char *, const char *, ...) =
        (int (*)(sd_bus *, const char *, const char *, const char *, const char *, ...))dlsym(library, "sd_bus_emit_signal");
    int (*flush)(sd_bus *) = (int (*)(sd_bus *))dlsym(library, "sd_bus_flush");
    sd_bus *(*close_unref)(sd_bus *) = (sd_bus *(*)(sd_bus *))dlsym(library, "sd_bus_flush_close_unref");
    if (!open_system || !request_name || !emit || !flush || !close_unref) { dlclose(library); return -ENOSYS; }
    sd_bus *bus = NULL;
    int result = open_system(&bus);
    if (result < 0) { dlclose(library); return result; }
    if (own_name) {
        result = request_name(bus, "org.freedesktop.login1", 0);
        if (result < 0) { close_unref(bus); dlclose(library); return result; }
    }
    result = emit(bus, "/org/freedesktop/login1", "org.freedesktop.login1.Manager", "PrepareForSleep", "b", sleeping);
    if (result >= 0) result = flush(bus);
    usleep(200 * 1000);  // keep the name while the signal is delivered
    close_unref(bus);
    dlclose(library);
    return result < 0 ? result : 0;
}
#else
int koala_test_emit_prepare_for_sleep(int sleeping, int own_name) { (void)sleeping; (void)own_name; return -ENOSYS; }
#endif
