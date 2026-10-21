// L06D2: see CKoalaSecretService.h. The libsecret and GLib declarations
// below mirror their public headers (libsecret 0.21, GLib 2.80); only the
// documented, stable ABI is used.
#include "CKoalaSecretService.h"

#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef __linux__
#include <dlfcn.h>
#include <pthread.h>

typedef int gboolean;
typedef char gchar;
typedef void *gpointer;
typedef long gssize;
typedef unsigned long gsize;
typedef unsigned int (*GHashFunc)(const void *);
typedef gboolean (*GEqualFunc)(const void *, const void *);
typedef struct { unsigned int domain; int code; gchar *message; } GError;
typedef struct GHashTable GHashTable;
typedef struct SecretValue SecretValue;
typedef struct GList GList;

typedef struct { const gchar *name; int type; } SecretSchemaAttribute;
typedef struct {
    const gchar *name;
    int flags;
    SecretSchemaAttribute attributes[32];
    int reserved;
    gpointer reserved1, reserved2, reserved3, reserved4, reserved5, reserved6, reserved7;
} SecretSchema;

static const SecretSchema schema = {
    "dev.koala.secret.v1", 0 /* SECRET_SCHEMA_NONE */,
    {{"koala-namespace", 0 /* STRING */}, {"koala-name", 0}, {NULL, 0}},
    0, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
};

static struct {
    GHashTable *(*hash_new)(GHashFunc, GEqualFunc);
    gboolean (*hash_insert)(GHashTable *, gpointer, gpointer);
    void (*hash_unref)(GHashTable *);
    GHashFunc str_hash;
    GEqualFunc str_equal;
    void (*error_free)(GError *);
    gboolean (*store)(const SecretSchema *, GHashTable *, const gchar *, const gchar *, SecretValue *, gpointer, GError **);
    SecretValue *(*lookup)(const SecretSchema *, GHashTable *, gpointer, GError **);
    gboolean (*clear)(const SecretSchema *, GHashTable *, gpointer, GError **);
    SecretValue *(*value_new)(const gchar *, gssize, const gchar *);
    const gchar *(*value_get)(SecretValue *, gsize *);
    void (*value_unref)(gpointer);
    GList *(*search)(const SecretSchema *, GHashTable *, int, gpointer, GError **);
    unsigned int (*list_length)(GList *);
    void (*list_free_full)(GList *, void (*)(gpointer));
    void (*object_unref)(gpointer);
} api;

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static int loaded = 0;
static char load_failure[256];

static void say(char *reason, size_t size, const char *text) {
    if (!reason || size == 0) return;
    size_t i = 0;
    // One line, bounded: control characters become spaces.
    for (; text && text[i] && i + 1 < size; i++) reason[i] = (text[i] < 0x20 || text[i] == 0x7f) ? ' ' : text[i];
    reason[i] = 0;
}

static void say_error(char *reason, size_t size, GError *error, const char *otherwise) {
    say(reason, size, error && error->message ? error->message : otherwise);
    if (error) api.error_free(error);
}

#define FIND(handle, field, symbol) \
    if (!(*(void **)&api.field = dlsym(handle, symbol))) { \
        snprintf(load_failure, sizeof load_failure, "%s is missing %s", #handle, symbol); return -1; }

static int load_locked(const char *library) {
    void *secret = dlopen(library, RTLD_NOW | RTLD_LOCAL);
    if (!secret) { snprintf(load_failure, sizeof load_failure, "cannot load %s", library); return -1; }
    void *glib = dlopen("libglib-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!glib) { snprintf(load_failure, sizeof load_failure, "cannot load libglib-2.0.so.0"); return -1; }
    void *gobject = dlopen("libgobject-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
    if (!gobject) { snprintf(load_failure, sizeof load_failure, "cannot load libgobject-2.0.so.0"); return -1; }
    FIND(glib, list_length, "g_list_length")
    FIND(glib, list_free_full, "g_list_free_full")
    FIND(gobject, object_unref, "g_object_unref")
    FIND(secret, search, "secret_password_searchv_sync")
    FIND(glib, hash_new, "g_hash_table_new")
    FIND(glib, hash_insert, "g_hash_table_insert")
    FIND(glib, hash_unref, "g_hash_table_unref")
    FIND(glib, str_hash, "g_str_hash")
    FIND(glib, str_equal, "g_str_equal")
    FIND(glib, error_free, "g_error_free")
    FIND(secret, store, "secret_password_storev_binary_sync")
    FIND(secret, lookup, "secret_password_lookupv_binary_sync")
    FIND(secret, clear, "secret_password_clearv_sync")
    FIND(secret, value_new, "secret_value_new")
    FIND(secret, value_get, "secret_value_get")
    FIND(secret, value_unref, "secret_value_unref")
    return 0;
}

static char loaded_library[256];

// Only success is kept: a library installed later is found on the next
// call, and asking for another library name (tests) never reuses the first.
int koala_ss_load(const char *library, char *reason, size_t reason_size) {
    pthread_mutex_lock(&lock);
    int result = 0;
    if (loaded == 1 && strcmp(library, loaded_library) != 0) {
        void *other = dlopen(library, RTLD_NOW | RTLD_LOCAL);
        if (!other) { snprintf(load_failure, sizeof load_failure, "cannot load %s", library); result = -1; }
        else dlclose(other);
    } else if (loaded != 1) {
        if (load_locked(library) == 0) {
            loaded = 1;
            snprintf(loaded_library, sizeof loaded_library, "%s", library);
        } else {
            result = -1;
        }
    }
    if (result != 0) say(reason, reason_size, load_failure);
    pthread_mutex_unlock(&lock);
    return result;
}

static GHashTable *attributes(const char *ns, const char *name) {
    GHashTable *table = api.hash_new(api.str_hash, api.str_equal);
    api.hash_insert(table, (gpointer)"koala-namespace", (gpointer)ns);
    api.hash_insert(table, (gpointer)"koala-name", (gpointer)name);
    return table;
}

// libsecret answers "nothing" when an item exists but its keyring stays
// locked (the unlock prompt failed or was dismissed). Found in L06D2's
// Verify: that read as "not found". This asks, without unlocking, whether
// the item exists: FOUND, NOT_FOUND or FAILED.
static int exists_without_unlocking(GHashTable *table, char *reason, size_t reason_size) {
    GError *error = NULL;
    GList *items = api.search(&schema, table, 1 << 1 /* SECRET_SEARCH_ALL, no UNLOCK */, NULL, &error);
    if (error) { say_error(reason, reason_size, error, "search failed"); return KOALA_SS_FAILED; }
    unsigned int count = items ? api.list_length(items) : 0;
    if (items) api.list_free_full(items, api.object_unref);
    return count > 0 ? KOALA_SS_FOUND : KOALA_SS_NOT_FOUND;
}

static const char *locked = "the keyring is locked: unlock it (log in to the desktop session), then try again";

#define READY(reason, size) \
    if (loaded != 1) { say(reason, size, "the Secret Service library is not loaded"); return KOALA_SS_FAILED; }

int koala_ss_store(const char *ns, const char *name, const char *label,
                   const uint8_t *value, size_t length, char *reason, size_t reason_size) {
    READY(reason, reason_size)
    pthread_mutex_lock(&lock);
    GHashTable *table = attributes(ns, name);
    SecretValue *secret = api.value_new((const gchar *)value, (gssize)length, "application/octet-stream");
    GError *error = NULL;
    gboolean stored = api.store(&schema, table, "default", label, secret, NULL, &error);
    api.value_unref(secret);
    api.hash_unref(table);
    int result = stored ? 0 : KOALA_SS_FAILED;
    if (!stored) say_error(reason, reason_size, error, "the keyring refused the item");
    else if (error) api.error_free(error);
    pthread_mutex_unlock(&lock);
    return result;
}

int koala_ss_lookup(const char *ns, const char *name, uint8_t **value, size_t *length,
                    char *reason, size_t reason_size) {
    READY(reason, reason_size)
    pthread_mutex_lock(&lock);
    GHashTable *table = attributes(ns, name);
    GError *error = NULL;
    SecretValue *secret = api.lookup(&schema, table, NULL, &error);
    int result;
    if (error) {
        say_error(reason, reason_size, error, "lookup failed");
        if (secret) api.value_unref(secret);
        result = KOALA_SS_FAILED;
    } else if (!secret) {
        result = exists_without_unlocking(table, reason, reason_size);
        if (result == KOALA_SS_FOUND) { say(reason, reason_size, locked); result = KOALA_SS_FAILED; }
    } else {
        gsize size = 0;
        const gchar *bytes = api.value_get(secret, &size);
        *value = malloc(size ? size : 1);
        if (!*value) {
            api.value_unref(secret); api.hash_unref(table);
            say(reason, reason_size, "out of memory"); pthread_mutex_unlock(&lock); return KOALA_SS_FAILED;
        }
        memcpy(*value, bytes, size);
        *length = size;
        api.value_unref(secret);  // libsecret wipes its own copy when freed
        result = KOALA_SS_FOUND;
    }
    api.hash_unref(table);
    pthread_mutex_unlock(&lock);
    return result;
}

int koala_ss_clear(const char *ns, const char *name, char *reason, size_t reason_size) {
    READY(reason, reason_size)
    pthread_mutex_lock(&lock);
    GHashTable *table = attributes(ns, name);
    GError *error = NULL;
    gboolean removed = api.clear(&schema, table, NULL, &error);
    int result = error ? KOALA_SS_FAILED : (removed ? KOALA_SS_FOUND : KOALA_SS_NOT_FOUND);
    if (error) say_error(reason, reason_size, error, "clear failed");
    // "Nothing removed" while the item is still there: the keyring is locked.
    if (result == KOALA_SS_NOT_FOUND) {
        result = exists_without_unlocking(table, reason, reason_size);
        if (result == KOALA_SS_FOUND) { say(reason, reason_size, locked); result = KOALA_SS_FAILED; }
    }
    api.hash_unref(table);
    pthread_mutex_unlock(&lock);
    return result;
}

int koala_ss_clear_namespace(const char *ns, char *reason, size_t reason_size) {
    READY(reason, reason_size)
    pthread_mutex_lock(&lock);
    GHashTable *table = api.hash_new(api.str_hash, api.str_equal);
    api.hash_insert(table, (gpointer)"koala-namespace", (gpointer)ns);
    GError *error = NULL;
    gboolean removed = api.clear(&schema, table, NULL, &error);  // every item matching the namespace
    api.hash_unref(table);
    int result = error ? KOALA_SS_FAILED : (removed ? KOALA_SS_FOUND : KOALA_SS_NOT_FOUND);
    if (error) say_error(reason, reason_size, error, "clear failed");
    pthread_mutex_unlock(&lock);
    return result;
}

void koala_ss_free(uint8_t *value, size_t length) {
    if (!value) return;
    volatile uint8_t *bytes = value;
    for (size_t i = 0; i < length; i++) bytes[i] = 0;
    free(value);
}

#else  // not Linux: no Secret Service.

static int unavailable(char *reason, size_t size) {
    if (reason && size) { strncpy(reason, "Secret Service is a Linux store", size - 1); reason[size - 1] = 0; }
    return KOALA_SS_FAILED;
}
int koala_ss_load(const char *library, char *reason, size_t reason_size) { (void)library; return unavailable(reason, reason_size); }
int koala_ss_store(const char *ns, const char *name, const char *label, const uint8_t *value, size_t length,
                   char *reason, size_t reason_size) {
    (void)ns; (void)name; (void)label; (void)value; (void)length; return unavailable(reason, reason_size);
}
int koala_ss_lookup(const char *ns, const char *name, uint8_t **value, size_t *length, char *reason, size_t reason_size) {
    (void)ns; (void)name; (void)value; (void)length; return unavailable(reason, reason_size);
}
int koala_ss_clear(const char *ns, const char *name, char *reason, size_t reason_size) {
    (void)ns; (void)name; return unavailable(reason, reason_size);
}
int koala_ss_clear_namespace(const char *ns, char *reason, size_t reason_size) {
    (void)ns; return unavailable(reason, reason_size);
}
void koala_ss_free(uint8_t *value, size_t length) { (void)length; free(value); }
#endif
