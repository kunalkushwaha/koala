# L08C1: S01G's setup on Linux, before its body (l08_run_suite.sh).
#   LABEL      "after": this build has S01G's change (the validator then
#              requires the 64 and 128 connects)
#   IMAGE      the setup's Debian image, by its digest on Docker Hub
#   SHARE      the guest's scripts (start.sh, measure.py), read-only
#   the config without registryLeafSHA256, so Docker Hub's own certificate
#   is trusted (as the setup did), with the manager restarted
LABEL=after; REPOSITORY=docker.io/library/debian; TAG_NAME=trixie-slim
mkdir -p "$EVIDENCE/cases" "$EVIDENCE/guest" "$RUN/share"
echo "$LABEL" >"$EVIDENCE/label.txt"
date +%s >"$EVIDENCE/started-epoch.txt"
HUB_TOKEN="$(curl -s -m 30 'https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/debian:pull' \
  | python3 -c 'import json, sys; print(json.load(sys.stdin)["token"])')"
DIGEST="$(curl -sI -m 30 -H "Authorization: Bearer $HUB_TOKEN" -H 'Accept: application/vnd.oci.image.index.v1+json' \
  -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
  "https://registry-1.docker.io/v2/library/debian/manifests/$TAG_NAME" | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p')"
unset HUB_TOKEN
IMAGE="$REPOSITORY@$DIGEST"
echo "$REPOSITORY:$TAG_NAME -> $IMAGE" >"$EVIDENCE/image-reference.txt"
cp "$ROOT/examples/x-agent/vm/start.sh" "$SCRIPT_DIR/s01g/measure.py" "$RUN/share/"
chmod -R go+rX "$RUN/share"
SHARE="$(cd "$RUN/share" && pwd -P)"
python3 - "$RUN/manager.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c.pop("registryLeafSHA256", None)
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
systemctl --user restart koala-manager.service
for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
