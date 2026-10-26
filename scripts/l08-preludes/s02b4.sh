# L08C1: S02B4's setup on Linux, before its body (l08_run_suite.sh).
#   TOOLS, $RUN/koala-netprobe   as S02B3's
#   the log quota                the setup's tight quota (perRunMiB 2,
#                                totalMiB 3), so the flood crosses it, with
#                                the manager restarted
TOOLS=/guest-tools
install -m 0755 /home/koala-test/fixtures/koala-netprobe "$RUN/koala-netprobe"
python3 - "$RUN/manager.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["logs"] = {"perRunMiB": 2, "totalMiB": 3, "completedRetentionHours": 1}
json.dump(c, open(sys.argv[1], "w"), indent=2, sort_keys=True)
PY
systemctl --user restart koala-manager.service
for _ in $(seq 100); do "$KOALA" --socket "$SOCK" list >/dev/null 2>&1 && break; sleep 0.2; done
