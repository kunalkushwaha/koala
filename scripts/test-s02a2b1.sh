#!/bin/bash
# S02A2B1: the bounded registry and release clients still pull real content.
# Packages this tree, installs it into a temporary root (which pulls the
# published runtime from ghcr.io anonymously, through ReleaseOCI.pull), runs
# a job from a Docker Hub image (token, manifest, config and preparation),
# then purges the temporary root (a non-default root: the keychain is
# untouched).
set -euo pipefail
ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
cd "$ROOT"
E="$ROOT/.artifacts/s02a2b1/evidence/$(date -u +%Y%m%dT%H%M%SZ)-$(uuidgen | tr '[:upper:]' '[:lower:]')"
mkdir -p "$E/cases"
TOKEN="$(uuidgen | tr '[:upper:]' '[:lower:]')"
INSTALL_ROOT="/tmp/koala-s02a2b1-${TOKEN:0:8}"
OUT="$ROOT/.artifacts/s02a2b1/package-${TOKEN:0:8}"
VERSION="0.1.0-s02a2b1"
REFERENCE="$(python3 -c "import json;print(json.load(open('.artifacts/release/0.1.0-preview.1/publish.json'))['reference'])")"
IMAGE="docker.io/library/alpine:3"
echo "evidence: $E"

[[ ! -e "$HOME/Library/LaunchAgents/dev.koala.manager.plist" ]] || { echo "a Koala manager is installed; refusing" >&2; exit 2; }
KOALA=""
cleanup() {
  if [[ -n "$KOALA" ]]; then
    "$KOALA" system uninstall --root "$INSTALL_ROOT/root" --purge --yes --stop-vms >"$E/cleanup.txt" 2>&1 || true
  fi
  rm -rf "$INSTALL_ROOT"
}
trap cleanup EXIT

{ sw_vers; swift --version 2>&1; git rev-parse HEAD; git status --short; } >"$E/toolchain.txt" 2>&1
bash scripts/package-release.sh --version "$VERSION" --runtime-reference "$REFERENCE" \
  --trust packaging/trust/koala-release-1.json --release-repo kunalkushwaha/homebrew-koala \
  --tap kunalkushwaha/koala --output "$OUT" >"$E/package.txt" 2>&1
mkdir -p "$INSTALL_ROOT/payload"
tar -xzf "$OUT/koala-$VERSION-darwin-arm64.tar.gz" -C "$INSTALL_ROOT/payload"
KOALA="$INSTALL_ROOT/payload/koala-$VERSION/bin/koala"

step() {  # NAME ARGS...: koala with output kept
  local name="$1"; shift
  set +e; "$KOALA" "$@" </dev/null >"$E/cases/$name.out" 2>"$E/cases/$name.err"; echo $? >"$E/cases/$name.exit"; set -e
}

step install --json system install --root "$INSTALL_ROOT/root"
step pull --json --wait --timeout 600 image pull "$IMAGE"
step images --json image list
step run run --image "$IMAGE" -- /bin/sh -c 'echo s02a2b1-ok'
step uninstall --json system uninstall --root "$INSTALL_ROOT/root" --purge --yes --stop-vms
KOALA=""
pgrep -u "$(id -u)" -f 'koala-manager' >"$E/managers-final.txt" || true
python3 scripts/validate_s02a2b1.py "$E" "$IMAGE" | tee "$E/validator.txt"
