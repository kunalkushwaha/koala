# L08E1: S04's setup on Linux, before its body (S04A1's driver, the state
# backup, the cleanup and the validator), for every S04 manifest.
#   MANIFEST, TASK, LABEL, SERVICE   as the setup made them (the launchctl
#                                    shim maps any label to the manager's
#                                    service)
#   STATE_ROOT                       $RUN/roots/state (the runner's)
#   $RUN/identity                    the start-identity tool, built for Linux
#   $RUN/fault.json                  the fault file, given to the service by a
#                                    systemd drop-in (as L07G3), then restarted
#   manager-has-fault-points.txt     as the setup counted it
#   the config's socket (the default, $SOCK, written as the fixture did)
#   the registry pin and KOALA_S04A_REGISTRY, as the setup set them
#   KOALA_S04A_CLI, KOALA_S04A_EXTRACTOR, and the setup's cleanup without
#   launchd (it lists what remains in processes-after-cleanup.txt)
MANIFEST="/src/scripts/fixtures/$SUITE-points.json"
TASK="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["task"].lower())' "$MANIFEST")"
LABEL="dev.koala.$TASK.${TOKEN:0:8}"
SERVICE="gui/$(id -u)/$LABEL"
STATE_ROOT="$RUN/roots/state"
cp "$MANIFEST" "$EVIDENCE/manifest.json"
swiftc -O -o "$RUN/identity" /src/scripts/fixtures/s04a1-identity.swift 2>>"$EVIDENCE/build.txt"
strings "$MANAGER" | grep -c KOALA_FAULT_FILE >"$EVIDENCE/manager-has-fault-points.txt" || true
echo '{}' >"$RUN/fault.json"
# The driver reads the socket from the config, where the Mac fixture wrote it;
# the install leaves it to the default, which is $SOCK: written explicitly.
# The registry pin as the setup set it: the fixture registry's for a manifest
# that uses it (S04A2B1: the harness's registry, pinned by its leaf), else
# none (the others pull from Docker Hub).
FIXTURE_REGISTRY="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("registry",""))' "$MANIFEST")"
python3 - "$RUN/manager.json" "$SOCK" "$FIXTURE_REGISTRY" <<'PYC'
import json, sys
c = json.load(open(sys.argv[1])); c["socket"] = sys.argv[2]
if sys.argv[3] != "fixture":
    c.pop("registryLeafSHA256", None)
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PYC
if [ "$FIXTURE_REGISTRY" = fixture ]; then export KOALA_S04A_REGISTRY="$REGISTRY"; fi
mkdir -p -m 700 "$HOME/.config/systemd/user/koala-manager.service.d"
printf '[Service]\nEnvironment=KOALA_FAULT_FILE=%s\n' "$RUN/fault.json" \
  >"$HOME/.config/systemd/user/koala-manager.service.d/fault.conf"
systemctl --user daemon-reload
systemctl --user restart koala-manager.service
for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
export KOALA_S04A_CLI="$KOALA"
KOALA_S04A_EXTRACTOR="$(python3 -c 'import json,sys;c=json.load(open(sys.argv[1]));print(c.get("imageExtractor") or c.get("extractor") or "")' "$RUN/manager.json")"
export KOALA_S04A_EXTRACTOR
cleanup() {
  systemctl --user stop koala-manager.service >/dev/null 2>&1 || true
  # This run's own processes only: everything lives under $RUN.
  pkill -f -- "$RUN/" >/dev/null 2>&1 || true
  sleep 1
  pgrep -fl -- "$RUN/" >"$EVIDENCE/processes-after-cleanup.txt" 2>/dev/null || true
}
