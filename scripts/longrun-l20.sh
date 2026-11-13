#!/bin/bash
# L20: the weeks-long run of a published release on Linux (docs/tasks/L20.md).
# L09H's clean machine, kept as longrun-l20 (restarts with the host), with the
# release's .deb installed by apt, a driver tick every 5 minutes as the user,
# and L16's sampler as root. Data goes to OUT (default .artifacts/l20).
#   longrun-l20.sh start RELEASE_DIR VERSION [OUT]   set up and start the run
#   longrun-l20.sh status                            the machine, the VMs, the last ops
#   longrun-l20.sh stop                              stop the machine (data kept)
# RELEASE_DIR holds koala_VERSION_amd64.deb and its .sha256, downloaded from
# the published release.
set -uo pipefail
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"; ROOT="$(dirname "$SCRIPT_DIR")"
MACHINE=longrun-l20
UBUNTU="ubuntu@sha256:68ee22004a9109b44973313b02ff7b1de250f1de0f5ecb628d73f579aaff33ac"  # 24.04, as L09H
USER_NAME=koala-user

as_user() {  # in the user's systemd session
  local uid; uid="$(docker exec "$MACHINE" id -u "$USER_NAME")"
  docker exec -u "$USER_NAME" -e XDG_RUNTIME_DIR="/run/user/$uid" -w "/home/$USER_NAME" "$MACHINE" \
    systemd-run --user --wait --pipe --quiet --collect --working-directory="/home/$USER_NAME" bash -c "$1"
}

start() {
  local dir="$1" version="$2" out="${3:-$ROOT/.artifacts/l20}"
  local deb="koala_${version}_amd64.deb"
  docker inspect "$MACHINE" >/dev/null 2>&1 && { echo "$MACHINE exists; stop and remove it first" >&2; exit 1; }
  (cd "$dir" && sha256sum -c "$deb.sha256") || { echo "the .deb doesn't match its .sha256" >&2; exit 1; }
  mkdir -p "$out" && chmod 777 "$out"
  cp "$SCRIPT_DIR/l20_driver.py" "$SCRIPT_DIR/l16_sampler.py" "$out/"
  mkdir -p "$out/release" && cp "$dir/$deb" "$dir/$deb.sha256" "$out/release/"
  local kvm_gid; kvm_gid="$(stat -c %g /dev/kvm)"
  docker run -d --name "$MACHINE" --restart unless-stopped --privileged --cgroupns=private \
    --tmpfs /run --tmpfs /run/lock -v "$out":/out "$UBUNTU" bash -c '
      command -v systemctl >/dev/null || for attempt in 1 2 3; do
        apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq systemd systemd-sysv dbus dbus-user-session python3 iproute2 >/dev/null 2>&1 && break
        sleep 10
      done
      exec /lib/systemd/systemd' >/dev/null
  for i in $(seq 900); do docker exec "$MACHINE" systemctl is-system-running 2>/dev/null | grep -qE "running|degraded" && break; sleep 1; done
  # As L09E: never let the package's apparmor reach this host's policy.
  docker exec "$MACHINE" grep -q securityfs /proc/mounts && { echo "securityfs is mounted in the machine; refusing" >&2; exit 1; }
  docker exec -e KVM_GID="$kvm_gid" "$MACHINE" bash -c '
    groupadd -g "$KVM_GID" kvm-host 2>/dev/null || true
    useradd -m -G "$(getent group "$KVM_GID" | cut -d: -f1)" '"$USER_NAME"' && loginctl enable-linger '"$USER_NAME"'
    for i in $(seq 30); do [ -S /run/user/$(id -u '"$USER_NAME"')/systemd/private ] && break; sleep 1; done
    apt-get install -y /out/release/'"$deb"' >/out/apt-install.log 2>&1 || exit 1
    cat >/etc/systemd/system/l20-sampler.service <<EOF
[Unit]
Description=L20 telemetry sampler
[Service]
ExecStart=/usr/bin/python3 /out/l16_sampler.py /out '"$USER_NAME"' 300
Restart=always
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload && systemctl enable --now l20-sampler.service' || { echo "machine setup failed (see $out/apt-install.log)" >&2; exit 1; }
  as_user "koala system install" 2>&1 | tee "$out/install.txt"
  [ "${PIPESTATUS[0]}" -eq 0 ] || { echo "koala system install failed; the run isn't started" >&2; exit 1; }
  as_user "koala system info" >"$out/system-info.txt" 2>&1
  as_user "mkdir -p ~/.config/systemd/user && cat >~/.config/systemd/user/l20-tick.service <<'EOF'
[Unit]
Description=L20 driver tick
[Service]
Type=oneshot
ExecStart=/usr/bin/python3 /out/l20_driver.py tick /out
EOF
cat >~/.config/systemd/user/l20-tick.timer <<'EOF'
[Unit]
Description=L20 driver tick every 5 minutes
[Timer]
OnBootSec=2min
OnUnitInactiveSec=5min
[Install]
WantedBy=timers.target
EOF
systemctl --user daemon-reload && systemctl --user enable --now l20-tick.timer && systemctl --user start --no-block l20-tick.service"
  echo "started $MACHINE: data in $out; status with $0 status; report with scripts/l20_report.py $out"
}

status() {
  docker ps -a --filter "name=^${MACHINE}\$" --format '{{.Names}}  {{.Status}}'
  as_user "koala system info | head -3; koala list; systemctl --user list-timers l20-tick.timer --no-pager | head -2"
}

case "${1:-}" in
  start) shift; [ $# -ge 2 ] || { echo "usage: $0 start RELEASE_DIR VERSION [OUT]" >&2; exit 64; }; start "$@" ;;
  status) status ;;
  stop) docker stop "$MACHINE" ;;
  *) echo "usage: $0 start RELEASE_DIR VERSION [OUT] | status | stop" >&2; exit 64 ;;
esac
