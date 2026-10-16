#!/bin/bash
# R02R: what 0.1.0-preview.9 adds, from an installed release archive. The
# archive is installed into a test root (`system install --root`), the way a
# user installs it, then:
#   templates  `template list` shows hermes v1, `template inspect hermes` its
#              plan, `help template update` its page; the archive carries
#              share/koala/vm-templates/hermes.json (W14, W15)
#   update     `template update` from the real tap over https, with a
#              temporary home: serial 1, signed by koala-release-1 (W15, R02Q)
#   plan       `create hermes --template hermes` without --yes and with no
#              terminal shows the plan and refuses; nothing is made. A dummy
#              key goes on stdin; nothing is stored before confirmation (W14)
#   create     a whole `create --template` from a small template file (alpine,
#              a parameter, a volume, setup, a note) on a real VM: the setup
#              ran, the labels are set, a second create refuses (W14)
# Run on an older archive, it is the control: those checks should fail there.
# No keychain item is written.
#
#   test-r02r.sh ARCHIVE EXPECTED_VERSION
set -euo pipefail
umask 077
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
ROOT="$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)"
ARCHIVE="$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")"
EXPECTED="$2"
PLIST="$HOME/Library/LaunchAgents/dev.koala.manager.plist"
JOB="gui/$(id -u)/dev.koala.manager"
if ioreg -r -k AppleClamshellState -d 1 2>/dev/null | grep -q '"AppleClamshellState" = Yes'; then
  echo "refusing: the lid is closed (clamshell sleep would suspend the VMs' network)" >&2; exit 1
fi
if [[ -e "$PLIST" || -L "$PLIST" ]] || launchctl print "$JOB" >/dev/null 2>&1; then
  echo "refusing: an existing dev.koala.manager installation is present" >&2; exit 1
fi
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"; TAG="${TOKEN:0:8}"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)-$TOKEN"
EVIDENCE="$ROOT/.artifacts/r02r/evidence/$STAMP"
RUN="/tmp/koala-r02r-$TAG"           # short: worker socket paths live under the root
INSTALL="$RUN/root"
TEMP_HOME="$RUN/home"                # for template update: the user's own cache stays untouched
USER_CACHE="$HOME/Library/Application Support/Koala/templates"
mkdir -p "$EVIDENCE/cases" "$RUN/pkg" "$TEMP_HOME"; chmod 700 "$EVIDENCE" "$RUN"
echo "evidence: $EVIDENCE"
echo "$EXPECTED" >"$EVIDENCE/expected-version.txt"
if [[ -e "$USER_CACHE" ]]; then echo present >"$EVIDENCE/user-cache-before.txt"; else echo absent >"$EVIDENCE/user-cache-before.txt"; fi
INSTALLED=""
K() { "$KOALA" "$@"; }
kcase() {  # NAME -- ARGS...
  local name="$1"; shift; shift
  set +e; K "$@" </dev/null >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
}
cleanup() {
  if [[ -n "$INSTALLED" ]]; then
    K system uninstall --root "$INSTALL" --purge --yes --stop-vms >"$EVIDENCE/purge.txt" 2>&1 || true
  fi
  launchctl bootout "$JOB" >/dev/null 2>&1 || true; rm -f "$PLIST"
  pkill -f -- "$INSTALL/" >/dev/null 2>&1 || true
  pgrep -f -- "$INSTALL/" >"$EVIDENCE/processes-after.txt" || true
  rm -rf "$RUN"
  # A --root purge also removes the user's shared ~/.koala/run (R02L): put it back.
  mkdir -p "$HOME/.koala/run"; chmod 700 "$HOME/.koala" "$HOME/.koala/run"
  if [[ -e "$USER_CACHE" ]]; then echo present >"$EVIDENCE/user-cache-after.txt"; else echo absent >"$EVIDENCE/user-cache-after.txt"; fi
}
trap cleanup EXIT
trap 'cleanup; trap - EXIT; exit 130' INT TERM
{ sw_vers; git -C "$ROOT" rev-parse HEAD; shasum -a 256 "$ARCHIVE"; } >"$EVIDENCE/toolchain.txt" 2>&1
date +%s >"$EVIDENCE/started-epoch.txt"

tar -xzf "$ARCHIVE" -C "$RUN/pkg"
PREFIX="$(ls -d "$RUN"/pkg/koala-*)"
KOALA="$PREFIX/bin/koala"
if [[ -f "$PREFIX/share/koala/vm-templates/hermes.json" ]]; then echo present; else echo absent; fi \
  >"$EVIDENCE/packaged-hermes.txt"
kcase version -- --version
kcase install -- system install --root "$INSTALL" --json
INSTALLED=1

# --- templates
kcase template-list -- template list --json
kcase template-inspect -- template inspect hermes
kcase help-template-update -- help template update

# --- update: the real tap over https, into a temporary home.
for name in template-update template-list-after-update; do
  args=(template update); [[ "$name" == template-list-after-update ]] && args=(template list)
  set +e
  CFFIXED_USER_HOME="$TEMP_HOME" "$KOALA" "${args[@]}" </dev/null \
    >"$EVIDENCE/cases/$name.out" 2>"$EVIDENCE/cases/$name.err"
  echo $? >"$EVIDENCE/cases/$name.exit"; set -e
done

# --- plan: no --yes and no terminal (a new session has none); nothing is made.
set +e
printf 'r02r-dummy-key-never-stored' | python3 -c 'import os, sys; os.setsid(); os.execv(sys.argv[1], sys.argv[1:])' \
  "$KOALA" create hermes --template hermes --value-stdin \
  >"$EVIDENCE/cases/hermes-plan.out" 2>"$EVIDENCE/cases/hermes-plan.err"
echo $? >"$EVIDENCE/cases/hermes-plan.exit"; set -e
kcase after-plan-list -- list --json
kcase after-plan-volumes -- volume list --json
kcase after-plan-policies -- policy list --json
kcase after-plan-credential -- credential inspect hermes-openai --json

# --- create: a whole template run on a real VM.
cat >"$RUN/agent.json" <<'EOF'
{"format": 1, "name": "r02r-agent", "version": 1,
 "description": "A release check: a VM with a volume, setup and a note",
 "parameters": {"greeting": {"description": "What the setup writes", "default": "hello"}},
 "volumes": [{"name": "{{vm}}-data", "size": "256MiB"}],
 "vm": {"mode": "service",
        "image": {"kind": "oci", "reference": "docker.io/library/alpine:3", "platform": "linux/arm64"},
        "process": {"arguments": ["sleep", "3600"]},
        "network": {"internet": false},
        "volumes": [{"name": "{{vm}}-data", "destination": "/data", "readOnly": false}]},
 "setup": {"ready": {"command": ["test", "-d", "/data"], "timeoutSeconds": 120},
           "commands": [{"command": ["sh", "-c", "echo {{greeting}} from {{vm}} > /data/marker"]}],
           "restart": false},
 "notes": ["{{vm}} is ready; its setup wrote /data/marker"]}
EOF
cp "$RUN/agent.json" "$EVIDENCE/agent.json"
kcase template-create -- create r02r --template "$RUN/agent.json" --set greeting=hi --yes --timeout 900
kcase inspect-created -- inspect r02r --json
kcase marker -- exec r02r -- cat /data/marker
kcase create-again -- create r02r --template "$RUN/agent.json" --yes
kcase stop -- stop r02r --wait --timeout 120
kcase rm -- rm r02r --wait --timeout 120
kcase volume-rm -- volume rm r02r-data
kcase purge -- system uninstall --root "$INSTALL" --purge --yes --stop-vms --json
INSTALLED=""

date +%s >"$EVIDENCE/ended-epoch.txt"
cleanup; trap - EXIT
python3 "$SCRIPT_DIR/validate_r02r.py" "$EVIDENCE" | tee "$EVIDENCE/validation.txt"
grep -q "^RESULT: PASS" "$EVIDENCE/validation.txt"
