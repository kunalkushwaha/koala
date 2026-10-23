#!/bin/bash
# D13: the hermes-research template on this Mac's installed koala and manager.
#
#   scripts/test-d13.sh EVIDENCE [--phase all|static|live|cleanup] [--keep]
#
# Needs: koala on PATH with its manager running (the user's own; it is not
# unloaded), Ollama on this Mac with the model D13_MODEL (default gemma4:12b)
# pulled, internet access (the image, Slack, search), about 8 GiB of memory
# free beyond the model, and 25 GiB of disk. Every name it makes starts with
# d13-research; it refuses if any exists. See scripts/d13/run.py.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
[ $# -ge 1 ] || { echo "usage: $0 EVIDENCE [--phase PHASE] [--keep]" >&2; exit 2; }
if ioreg -r -k AppleClamshellState | grep -q '"AppleClamshellState" = Yes'; then
  echo "FAIL the lid is closed: caffeinate can't keep a closed Mac awake" >&2; exit 2
fi
if pgrep -fl 'koala-manager worker --run-dir' | grep -v "$HOME/.koala" >/dev/null; then
  echo "note: other koala-manager workers are running; admission may refuse the VM" >&2
fi
level=$(sysctl -n kern.memorystatus_vm_pressure_level)
[ "$level" = 1 ] || echo "note: macOS memory pressure is $level (1 is normal); koala refuses new VMs above normal" >&2
model="${D13_MODEL:-gemma4:12b}"
curl -fsS -m 5 http://127.0.0.1:11434/api/tags | grep -q "\"$model\"" \
  || { echo "FAIL Ollama doesn't answer, or hasn't $model" >&2; exit 2; }
# Load the model first: loading it mid-run can raise memory pressure, and
# koala stops VMs under pressure.
curl -fsS -m 600 http://127.0.0.1:11434/api/generate \
  -d "{\"model\":\"$model\",\"prompt\":\"hi\",\"stream\":false,\"keep_alive\":\"3h\",\"options\":{\"num_predict\":1}}" >/dev/null
exec caffeinate -is python3 "$HERE/d13/run.py" "$@"
