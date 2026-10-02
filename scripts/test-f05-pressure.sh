#!/bin/bash
set -euo pipefail

if [[ $# != 3 ]]; then
  echo "usage: test-f05-pressure.sh KOALA_F05_BIN TEMPLATE EVIDENCE_DIR" >&2
  exit 64
fi

BIN="$1"
TEMPLATE="$2"
EVIDENCE="$3"
IMAGE="$EVIDENCE/enospc.sparseimage"
MOUNT="$EVIDENCE/enospc-volume"
ATTACHED=0

cleanup() {
  if [[ "$ATTACHED" == 1 ]]; then
    hdiutil detach "$MOUNT" -force >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

mkdir -p "$MOUNT"
hdiutil create -quiet -size 64m -fs APFS -volname KOALA_F05_ENOSPC -type SPARSE -ov "$IMAGE"
hdiutil attach -quiet -nobrowse -noautoopen -mountpoint "$MOUNT" "$IMAGE"
ATTACHED=1
printf 'persistent-data-must-survive\n' > "$MOUNT/persistent-sentinel"
SENTINEL_BEFORE="$(shasum -a 256 "$MOUNT/persistent-sentinel" | awk '{print $1}')"
AVAILABLE_KIB="$(df -k "$MOUNT" | awk 'NR==2 {print $4}')"
FILL_MIB=$((AVAILABLE_KIB / 1024 - 1))
if (( FILL_MIB < 1 )); then
  echo "F05: disposable APFS image has insufficient initial space" >&2
  exit 1
fi
# APFS metadata/COW allocation can consume the nominal final MiB. Reaching
# ENOSPC here is the intended pressure state; the image is disposable.
dd if=/dev/zero of="$MOUNT/filler" bs=1m count="$FILL_MIB" status=none || true

set +e
"$BIN" prepare \
  --strategy sparseCopy \
  --template "$TEMPLATE" \
  --destination "$MOUNT/retry.ext4" \
  --capacity "$((8 * 1024 * 1024 * 1024))" \
  --operation-id pressure \
  > "$EVIDENCE/enospc-failure.json" \
  2> "$EVIDENCE/enospc-failure.stderr"
FAIL_STATUS=$?
set -e
if [[ "$FAIL_STATUS" != 75 ]]; then
  echo "F05: expected typed preparation failure, got $FAIL_STATUS" >&2
  exit 1
fi

rm "$MOUNT/filler"
"$BIN" prepare \
  --strategy sparseCopy \
  --template "$TEMPLATE" \
  --destination "$MOUNT/retry.ext4" \
  --capacity "$((8 * 1024 * 1024 * 1024))" \
  --operation-id pressure \
  > "$EVIDENCE/enospc-retry.json"
SENTINEL_AFTER="$(shasum -a 256 "$MOUNT/persistent-sentinel" | awk '{print $1}')"

hdiutil detach "$MOUNT" -force >/dev/null
ATTACHED=0
python3 - "$EVIDENCE" "$SENTINEL_BEFORE" "$SENTINEL_AFTER" <<'PY'
import json
import pathlib
import sys

root = pathlib.Path(sys.argv[1])
result = {
    "schemaVersion": 1,
    "failure": json.loads((root / "enospc-failure.json").read_text()),
    "retry": json.loads((root / "enospc-retry.json").read_text()),
    "sentinelSHA256Before": sys.argv[2],
    "sentinelSHA256After": sys.argv[3],
    "imageDetached": True,
    "imageLogicalBytes": 64 * 1024 * 1024,
}
(root / "enospc-evidence.json").write_text(json.dumps(result, indent=2, sort_keys=True) + "\n")
PY
