// L06D2: the freedesktop Secret Service through libsecret, loaded at run
// time (dlopen) so Koala has no build or package dependency on it. Linux
// only; elsewhere every call fails with KOALA_SS_UNAVAILABLE.
#ifndef CKOALA_SECRET_SERVICE_H
#define CKOALA_SECRET_SERVICE_H

#include <stddef.h>
#include <stdint.h>

#define KOALA_SS_FOUND 1
#define KOALA_SS_NOT_FOUND 0
#define KOALA_SS_FAILED (-1)

/// Loads `library` (normally "libsecret-1.so.0") and GLib once. 0, or -1
/// with a reason in `reason`.
int koala_ss_load(const char *library, char *reason, size_t reason_size);

/// Stores `value` for (namespace, name), replacing any item. 0 or -1.
int koala_ss_store(const char *ns, const char *name, const char *label,
                   const uint8_t *value, size_t length, char *reason, size_t reason_size);

/// FOUND with `*value` (free with koala_ss_free) and `*length`, NOT_FOUND,
/// or FAILED.
int koala_ss_lookup(const char *ns, const char *name, uint8_t **value, size_t *length,
                    char *reason, size_t reason_size);

/// FOUND when an item was removed, NOT_FOUND when there was none, or FAILED.
int koala_ss_clear(const char *ns, const char *name, char *reason, size_t reason_size);

/// L06F2: removes every item in `ns` (a purge). FOUND when any was removed,
/// NOT_FOUND when there were none, or FAILED.
int koala_ss_clear_namespace(const char *ns, char *reason, size_t reason_size);

/// Zeroes and frees a value from koala_ss_lookup.
void koala_ss_free(uint8_t *value, size_t length);

#endif
