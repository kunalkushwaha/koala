#!/bin/bash
# L06D2: runs "$@" in a private D-Bus session with an unlocked GNOME Keyring
# (its Secret Service). For tests only: the keyring password is fixed, and
# the keyring lives in $HOME/.local/share/keyrings.
set -euo pipefail
exec dbus-run-session -- bash -c '
  printf "%s" "${KOALA_TEST_KEYRING_PASSWORD:-koala-test}" |
    gnome-keyring-daemon --unlock --components=secrets >/dev/null
  exec "$@"' with-test-keyring "$@"
