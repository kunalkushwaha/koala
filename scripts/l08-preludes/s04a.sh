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
#   KOALA_S04A_CLI; (L08E3) the extractor's fault count, KOALA_S04A_EXTRACTOR
#   (the orphan check's confined launcher), the transfer helper's fault
#   build; and the setup's cleanup without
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
# L08E4: the fault builds of koala-net and koala-broker are the payload's
# (the runner's fault build); counted as the setup counted them.
strings "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["networkHelper"])' "$RUN/manager.json")" \
  | grep -c KOALA_FAULT_POINT >"$EVIDENCE/net-has-fault-points.txt" || true
# S04A2B3b: for a manifest with broker cases, B01A1's TLS upstream and the one
# policy, made by the setup's own lines (read from S04A1's script), before the
# manager restarts (on the Mac they existed before it started).
if python3 -c 'import json,sys;sys.exit(0 if any(c.get("scenario")=="broker" for c in json.load(open(sys.argv[1]))["cases"]) else 1)' "$MANIFEST"; then
  strings "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["brokerHelper"])' "$RUN/manager.json")" \
    | grep -c KOALA_FAULT_POINT >"$EVIDENCE/broker-has-fault-points.txt" || true
  awk '/^  openssl req -x509 -newkey rsa:2048 -nodes -days 1 -keyout "\$RUN\/up-key.pem"/ {on=1} on {print}
       on && /^  for _ in \$\(seq 50\); do \[\[ -s "\$RUN\/upstream.port" \]\]/ {exit}' "$SCRIPT_DIR/test-s04a1.sh" >"$RUN/upstream-lines.sh"
  awk '/^  mkdir -p -m 700 "\$STATE_ROOT\/broker\/policies"$/ {on=1} on {print}
       on && /^  cp "\$STATE_ROOT\/broker\/policies\/s04a-none.json"/ {exit}' "$SCRIPT_DIR/test-s04a1.sh" >"$RUN/policy-lines.sh"
  [ "$(wc -l <"$RUN/upstream-lines.sh")" -ge 4 ] && [ "$(wc -l <"$RUN/policy-lines.sh")" -ge 10 ] \
    || { echo "S04 prelude: the setup's broker lines were not found in test-s04a1.sh" >&2; exit 1; }
  . "$RUN/upstream-lines.sh"
  . "$RUN/policy-lines.sh"
fi
systemctl --user daemon-reload
systemctl --user restart koala-manager.service
for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
export KOALA_S04A_CLI="$KOALA"
# L08E3: the payload's extractor is the fault build; the orphan check starts
# it itself, which on Linux needs confinement: a copy beside
# koala-extractor-host-test, which confines itself and execs it in place.
EXTRACTOR_BIN="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["imageExtractor"])' "$RUN/manager.json")"
strings "$EXTRACTOR_BIN" | grep -c KOALA_FAULT_POINT >"$EVIDENCE/extractor-has-fault-points.txt" || true
install -d -m 700 "$RUN/xt"
install -m 0755 "$EXTRACTOR_BIN" "$RUN/xt/koala-image-extractor"
install -m 0755 /build/fault/debug/koala-extractor-host-test "$RUN/xt/koala-extractor-host-test"
export KOALA_S04A_EXTRACTOR="$RUN/xt/koala-extractor-host-test"
# S04A2B2: the host transfer helper with its own crash points, for
# `koala cp --transfer-helper` (as the setup built it), if the manifest has
# cp cases.
if python3 -c 'import json,sys;sys.exit(0 if any(c.get("scenario","").startswith("cp-") for c in json.load(open(sys.argv[1]))["cases"]) else 1)' "$MANIFEST"; then
  cc -O2 -DKOALA_TRANSFER_FAULTS -o "$RUN/koala-transfer-faults" /src/Experiments/F08/Guest/koala-transfer.c \
    2>>"$EVIDENCE/build.txt"
  chmod 700 "$RUN/koala-transfer-faults"
  strings "$RUN/koala-transfer-faults" | grep -c KOALA_TRANSFER_FAULT >"$EVIDENCE/transfer-helper-has-faults.txt" || true
  export KOALA_S04A_TRANSFER_HELPER="$RUN/koala-transfer-faults"
fi
cleanup() {
  systemctl --user stop koala-manager.service >/dev/null 2>&1 || true
  # This run's own processes only: everything lives under $RUN.
  pkill -f -- "$RUN/" >/dev/null 2>&1 || true
  sleep 1
  pgrep -fl -- "$RUN/" >"$EVIDENCE/processes-after-cleanup.txt" 2>/dev/null || true
}
