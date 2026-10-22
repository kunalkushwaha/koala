# ---- L08C5: S02B1's profile setup on Linux (replaces the body's macOS block) ----
# On the Mac: lean was a packaged install whose own manager pulled Docker
# Hub's busybox; full was the fixture's manager, with the host canary in its
# environment. Here the installed manager serves both profiles:
#   BLOB_DIRS     the imported runtime (<artifactRoot>/bundles), through
#                 $RUN/versions, the name the Mac's lean install gave it
#   RUNTIME_ROOT  $RUN/rt (where the runner put the manager's runtime root)
ARTIFACTS="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["artifactRoot"])' "$RUN/manager.json")"
ln -sfn "$ARTIFACTS/bundles" "$RUN/versions"
BLOB_DIRS=("$RUN/versions"); RUNTIME_ROOT="$RUN/rt"
if [[ "$PROFILE" == lean ]]; then
  # Docker Hub's busybox, as the packaged install pulled it: without the
  # local registry's pin, the system trust store is used.
  python3 - "$RUN/manager.json" <<'PYC'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYC
  systemctl --user restart koala-manager.service
  for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
  for vm in atk healthy; do
    python3 - "$RUN/$vm.json" "$vm" <<'PYC'
import json, sys
path, name = sys.argv[1], sys.argv[2]
json.dump({"apiVersion": "koala.dev/v1alpha1", "kind": "VirtualMachine", "spec": {
    "name": name, "mode": "service", "profile": "lean",
    "image": {"kind": "oci", "reference": "docker.io/library/busybox:1.36", "platform": "linux/amd64"},
    "resources": {"vcpus": 1, "memoryMiB": 512, "diskMiB": 1024},
    "process": {"arguments": ["/bin/sh", "-c", "while true; do sleep 3600; done"]},
    "network": {"internet": True, "allow": [], "publish": []}}}, open(path, "w"))
PYC
    cli "create-$vm" create -f "$RUN/$vm.json" --wait --timeout 600
  done
else
  # The host canary in the manager's environment (the Mac's plist
  # EnvironmentVariables), through a drop-in for the service.
  DROPIN="$HOME/.config/systemd/user/koala-manager.service.d"; mkdir -p "$DROPIN"
  printf '[Service]\nEnvironment="KOALA_TEST_HOST_CANARY=%s"\n' "$CANARY" >"$DROPIN/l08-canary.conf"
  systemctl --user daemon-reload; systemctl --user restart koala-manager.service
  for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
  cli start system start --timeout 120
  printf '{"apiVersion":"koala.dev/v1alpha1","kind":"VirtualMachine","spec":{"name":"atk","mode":"environment","image":{"kind":"catalog","reference":"ubuntu-24.04","platform":"linux/amd64"}}}' >"$RUN/atk.json"
  cli create-atk create -f "$RUN/atk.json" --wait
  cli create-healthy create healthy --image "$REGISTRY/tools/busybox:v1" --profile lean --cpus 1 --memory 512 --disk 1024 --wait --timeout 300
fi
