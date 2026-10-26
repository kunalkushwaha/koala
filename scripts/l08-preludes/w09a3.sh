# L08B: W09A3's setup on Linux, before its body (l08_run_suite.sh). On the
# Mac, two fixtures served the routes, each with a temporary keychain. Here
# the installed manager serves both, with its encrypted secret files:
#   IMG_SOCK, SEC_SOCK      the manager's socket
#   SEC_KEYCHAIN, SEC_PASSWORD   the store's directory and key file, which the
#                           Linux koala-secrets-fixture `check` takes in those
#                           places
#   start_images N          an empty image cache, so a pull authenticates
#                           again: the pulled image (private/busybox, the
#                           runner's SUBST for private/demo) removed, the manager
#                           restarted (the fixture was restarted with a fresh
#                           cache)
#   IMG_PID                 a placeholder the body kills before start_images
#   canaries, registry-password   as the setup wrote them, with this registry's
#                           password (the Mac fixture's fixed one is not used)
RUNTIME="$RUN/w09a3"; mkdir -p "$RUNTIME"
REL=/home/koala-test/fixtures
IMG_SOCK="$SOCK"; SEC_SOCK="$SOCK"
CONFIG="$(find ~/.config ~/.local -name manager.json | head -1)"
SEC_KEYCHAIN="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["secrets"]["root"])' "$CONFIG")"
SEC_PASSWORD="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["secrets"]["key"])' "$CONFIG")"
ln -sf /root/registry/audit.jsonl "$RUNTIME/registry-audit.jsonl"
python3 - "$RUNTIME" /home/koala-test/registry-password <<'PY'
import json, os, secrets, sys
runtime, password = sys.argv[1], open(sys.argv[2], "rb").read().strip()
values = {
    "registry-password": password,
    "secret-binary": b"w09a3-bin-" + secrets.token_bytes(40) + b"\n",
    "secret-prompted": ("w09a3-typed-" + secrets.token_hex(20)).encode(),
    "inline-option": ("w09a3-inline-" + secrets.token_hex(12)).encode(),
}
for name, value in values.items():
    open(os.path.join(runtime, name), "wb").write(value)
open(os.path.join(runtime, "password-line"), "wb").write(values["registry-password"] + b"\n")
open(os.path.join(runtime, "oversize"), "wb").write(b"x" * (64 * 1024 + 1))
open(os.path.join(runtime, "empty"), "wb").close()
json.dump({name: value.hex() for name, value in values.items()}, open(os.path.join(runtime, "canaries.json"), "w"))
PY
sleep 86400 & IMG_PID=$!
start_images() {
  "$KOALA" --socket "$SOCK" image rm "$REGISTRY/private/busybox:v1" >/dev/null 2>&1 || true
  systemctl --user restart koala-manager.service
  for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
}
