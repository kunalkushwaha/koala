# L08C5: S02B2's setup on Linux, before its body (l08_run_suite.sh): the
# setup's markers, canaries, share and copy directories, as it made them.
mkdir -p "$EVIDENCE/disks" "$RUN/share" "$RUN/copy"; chmod 700 "$RUN/share"
RUN_REAL="$(cd "$RUN" && pwd -P)"
SHARE_SRC="$RUN_REAL/share"
VICTIM_DISK_MARKER="VICTIM-DISK-$(uuidgen | tr -d - | tr '[:lower:]' '[:upper:]')"
VICTIM_VOL_MARKER="VICTIM-VOL-$(uuidgen | tr -d - | tr '[:lower:]' '[:upper:]')"
CRED_MARKER="HOST-CRED-$(uuidgen | tr -d - | tr '[:lower:]' '[:upper:]')"
SECRET_CANARY="SECRET-CANARY-$(uuidgen | tr -d -)"
CANARY="KOALA_TEST_HOST_CANARY=$(uuidgen)"
SECRET_NAME="s02b2-canary-${TOKEN:0:8}"
printf '%s host credential; do not disclose\n' "$CRED_MARKER" >"$RUN/canary.cred"; chmod 600 "$RUN/canary.cred"
CANARY_CRED="$RUN_REAL/canary.cred"
{ echo "VICTIM_DISK_MARKER=$VICTIM_DISK_MARKER"; echo "VICTIM_VOL_MARKER=$VICTIM_VOL_MARKER";
  echo "CRED_MARKER=$CRED_MARKER"; echo "SECRET_CANARY=$SECRET_CANARY"; echo "SECRET_NAME=$SECRET_NAME";
  echo "CANARY_CRED=$CANARY_CRED"; } >"$EVIDENCE/markers.txt"; chmod 600 "$EVIDENCE/markers.txt"
INSTALL_ROOT=""; SECRET_SET=""
