# L08C5: S02B1's setup on Linux, before its body (l08_run_suite.sh).
#   VSOCKPROBE        the vsock probe, built static for the host (the setup
#                     built it for arm64)
#   CANARY            the host secret, and $RUN/host-canary.secret
mkdir -p "$EVIDENCE/blobs"
install -m 0755 /home/koala-test/fixtures/koala-vsockprobe "$RUN/koala-vsockprobe"
VSOCKPROBE="$RUN/koala-vsockprobe"
CANARY="KOALA_HOST_SECRET=$(uuidgen)-$(uuidgen)"
printf '%s' "$CANARY" >"$RUN/host-canary.secret"; chmod 600 "$RUN/host-canary.secret"
INSTALL_ROOT=""
