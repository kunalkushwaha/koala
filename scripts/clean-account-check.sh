#!/bin/bash
# R02C: the clean-account check, run by a person on another Mac, in a fresh
# user account (System Settings > Users & Groups), without sudo.
#   clean-account-check.sh --archive PATH --sha256 HEX     the downloaded release archive
#   clean-account-check.sh --brew                         after `brew install kunalkushwaha/koala/koala`
#   --root DIR   (development only) a non-default root; the keychain part is skipped
# It installs Koala for this user, runs a job and a persistent VM with a volume,
# uninstalls keeping data, reinstalls, then purges. Evidence goes to
# ~/koala-clean-account-<time>.tar.gz; copy that file back.
set -uo pipefail
ARCHIVE=""; SHA=""; BREW=""; ROOT_ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --archive) ARCHIVE="$2"; shift 2 ;; --sha256) SHA="$2"; shift 2 ;; --brew) BREW=1; shift ;;
    --root) ROOT_ARGS=(--root "$2"); shift 2 ;; *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
[[ -n "$BREW" || ( -n "$ARCHIVE" && -n "$SHA" ) ]] || { echo "use --archive PATH --sha256 HEX, or --brew" >&2; exit 2; }
[[ $(id -u) -ne 0 ]] || { echo "run as your user, not root" >&2; exit 2; }
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
E="$HOME/koala-clean-account-$STAMP"; mkdir -p "$E"; chmod 700 "$E"
FAILURES=0
note() { printf '%s\n' "$*" | tee -a "$E/summary.txt"; }
check() {  # DESCRIPTION COMMAND...: records pass/fail
  local description="$1"; shift
  if "$@" >>"$E/checks.log" 2>&1; then note "PASS  $description"; else note "FAIL  $description"; FAILURES=$((FAILURES + 1)); fi
}
step() {  # NAME ARGS...: runs koala, keeps stdout/stderr/exit
  local name="$1"; shift
  "$KOALA" "$@" </dev/null >"$E/$name.out" 2>"$E/$name.err"; local code=$?
  echo "$code" >"$E/$name.exit"; return $code
}

note "Koala clean-account check $STAMP"
{ sw_vers; uname -m; id -un; xcode-select -p 2>&1 || echo "no developer tools"; ls -l /usr/bin/codesign; } >"$E/host.txt" 2>&1
note "host: $(sw_vers -productVersion) $(uname -m), developer tools: $(xcode-select -p >/dev/null 2>&1 && echo present || echo absent)"
check "no earlier Koala for this user" test ! -e "$HOME/Library/LaunchAgents/dev.koala.manager.plist"

if [[ -n "$BREW" ]]; then
  KOALA="$(command -v koala || true)"
  check "koala is on PATH from Homebrew" test -n "$KOALA"
  { brew --version; brew info kunalkushwaha/koala/koala; } >"$E/brew.txt" 2>&1
else
  check "archive checksum matches" bash -c "[[ \$(shasum -a 256 '$ARCHIVE' | awk '{print \$1}') == '$SHA' ]]"
  xattr -l "$ARCHIVE" >"$E/archive-xattrs.txt" 2>&1
  note "archive quarantine attribute: $(xattr -p com.apple.quarantine "$ARCHIVE" >/dev/null 2>&1 && echo present || echo absent)"
  DEST="$HOME/koala-preview"; rm -rf "$DEST"; mkdir -p "$DEST"
  tar -xzf "$ARCHIVE" -C "$DEST"
  TOP="$(ls "$DEST")"; KOALA="$DEST/$TOP/bin/koala"
  # The documented step for browser downloads (release notes): only after the checksum passed.
  xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true
fi
[[ -x "${KOALA:-}" ]] || { note "FAIL  no koala executable"; exit 1; }

step version --version; check "koala --version" grep -q "^koala " "$E/version.out"
step install --json system install ${ROOT_ARGS[@]+"${ROOT_ARGS[@]}"}; check "system install" grep -q '"action":"installed"' "$E/install.out"
step info --json system info; check "manager running" grep -q '"serverBuild"' "$E/info.out"
step job run --image docker.io/library/alpine:3 -- /bin/sh -c 'echo clean-account-ok'
check "a job from Docker Hub" grep -q clean-account-ok "$E/job.out"

TOKEN="$(uuidgen)"
step volume volume create data --size 128MiB --wait --timeout 120
step create create dev --image docker.io/library/alpine:3 --volume data:/data --wait --timeout 300
step start start dev --wait --timeout 300
step write exec dev -- /bin/sh -c "echo $TOKEN >/data/file && sync && cat /data/file"
check "data written in a persistent VM" grep -q "$TOKEN" "$E/write.out"

step uninstall-refused system uninstall ${ROOT_ARGS[@]+"${ROOT_ARGS[@]}"}
check "uninstall refuses a running VM" grep -q INSTALL_VMS_RUNNING "$E/uninstall-refused.err"
step uninstall --json system uninstall ${ROOT_ARGS[@]+"${ROOT_ARGS[@]}"} --stop-vms
check "uninstall keeps the data" grep -q '"retained":\[".*storage' "$E/uninstall.out"
check "launchd agent removed" test ! -e "$HOME/Library/LaunchAgents/dev.koala.manager.plist"

step reinstall --json system install ${ROOT_ARGS[@]+"${ROOT_ARGS[@]}"}; check "reinstall" grep -q '"action":"installed"' "$E/reinstall.out"
step start-again start dev --wait --timeout 300
step read exec dev -- /bin/cat /data/file
check "the data survived uninstall and reinstall" grep -q "$TOKEN" "$E/read.out"

if [[ ${#ROOT_ARGS[@]} -eq 0 ]]; then
  # A registry login (a dummy password; no registry is contacted to store it), which purge must delete.
  printf 'dummy-%s' "$TOKEN" | "$KOALA" registry login registry.example.com --username koala-check --password-stdin --json \
    >"$E/login.out" 2>"$E/login.err"
  check "a registry login is in the keychain" security find-generic-password -s dev.koala.registry.v1
fi
step purge-refused system uninstall ${ROOT_ARGS[@]+"${ROOT_ARGS[@]}"} --purge
check "purge needs --yes" grep -q INSTALL_PURGE_NEEDS_YES "$E/purge-refused.err"
step purge --json system uninstall ${ROOT_ARGS[@]+"${ROOT_ARGS[@]}"} --purge --yes --stop-vms
check "purge" grep -q '"removed"' "$E/purge.out"
if [[ ${#ROOT_ARGS[@]} -eq 0 ]]; then
  check "the Koala data folder is gone" test ! -e "$HOME/Library/Application Support/Koala"
  check "the registry login is gone from the keychain" bash -c '! security find-generic-password -s dev.koala.registry.v1'
fi
check "~/.koala is gone" test ! -e "$HOME/.koala"
check "no manager or worker left" bash -c '! pgrep -u "$(id -u)" -f "koala-manager" >/dev/null'

note "failures: $FAILURES"
tar -czf "$E.tar.gz" -C "$HOME" "$(basename "$E")"
note "evidence: $E.tar.gz"
[[ $FAILURES -eq 0 ]]
