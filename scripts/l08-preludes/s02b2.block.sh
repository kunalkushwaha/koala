# ---- L08C5: S02B2's profile setup on Linux (replaces the body's macOS block) ----
# As S02B1's: the installed manager serves both profiles.
#   MANAGER_ROOT  the storage root, which holds vms/<id>/ and volumes/ (the
#                 Mac's install root and fixture roots held them)
#   IMG, NET      lean: Docker Hub's busybox with the internet on (the local
#                 registry's pin removed, as the packaged install had none);
#                 full: the local registry's busybox, no internet
MANAGER_ROOT="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["storageRoot"])' "$RUN/manager.json")"
if [[ "$PROFILE" == lean ]]; then
  python3 - "$RUN/manager.json" <<'PYC'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYC
  systemctl --user restart koala-manager.service
  for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
  IMG='"image": {"kind": "oci", "reference": "docker.io/library/busybox:1.36", "platform": "linux/amd64"}'
  NET='"network": {"internet": true, "allow": [], "publish": []}'
else
  # The canary in the manager's environment (its value, as the Mac's plist set it).
  DROPIN="$HOME/.config/systemd/user/koala-manager.service.d"; mkdir -p "$DROPIN"
  printf '[Service]\nEnvironment="KOALA_TEST_HOST_CANARY=%s"\n' "${CANARY#*=}" >"$DROPIN/l08-canary.conf"
  systemctl --user daemon-reload; systemctl --user restart koala-manager.service
  for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
  cli start system start --timeout 120
  IMG="\"image\": {\"kind\": \"oci\", \"reference\": \"$REGISTRY/tools/busybox:v1\", \"platform\": \"linux/amd64\"}"
  NET='"network": {"internet": false, "allow": [], "publish": []}'
fi
