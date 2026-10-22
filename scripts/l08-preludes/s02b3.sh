# L08C1: S02B3's setup on Linux, before its body (l08_run_suite.sh).
#   TOOLS                 the guest tools: the runtime build's static amd64
#                         busybox, mounted at /guest-tools
#   $RUN/koala-netprobe   the probe, built static for the host (the setup
#                         built it for arm64); the body copies it into the
#                         full attacker with `koala cp`
TOOLS=/guest-tools
install -m 0755 /home/koala-test/fixtures/koala-netprobe "$RUN/koala-netprobe"
