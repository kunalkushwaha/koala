// L06E: test support only (no product depends on it).
#ifndef CKOALA_TEST_SUPPORT_H
#define CKOALA_TEST_SUPPORT_H

/// Emits logind's PrepareForSleep(`sleeping`) on the system bus (as
/// DBUS_SYSTEM_BUS_ADDRESS names it), owning org.freedesktop.login1 first
/// when `own_name` is set (as logind does) and not otherwise (a spoof).
/// Returns 0, or a negative errno.
int koala_test_emit_prepare_for_sleep(int sleeping, int own_name);

#endif
