#!/bin/bash
# The research agent VM's main command. The template runs it as
# `bash /opt/research/vm/start.sh`, through the Hermes image's entrypoint:
# that runs the image's setup as root, then this script as the user `hermes`
# (uid 10000, HOME=/opt/data). /opt/research is this folder, shared read-only.
# Its log is /opt/data/.research/start.log.
#
# It picks the browser profile for the sign-in mode (RESEARCH_SIGN_IN, the
# template's `sign-in`), then runs, and stops in order:
#   websockify          the live view: noVNC on 0.0.0.0:6082, relayed to the
#                       screen's private socket, behind the view password;
#   hermes gateway run  the messaging gateway (Slack).
# Under Koala, Hermes is not PID 1, so the image's own supervisor (s6) doesn't
# run. This script supervises: the live view is started again if it exits;
# if the gateway exits, everything stops and the VM's service ends.
set -u
STATE=/opt/data/.research
mkdir -p "$STATE"
# Each line goes to the VM's output (koala logs) and to start.log on the
# volume, which keeps earlier boots: koala logs shows the current one.
log() { echo "[research] $*" | tee -a "$STATE/start.log"; }
log "start $(date -u +%FT%TZ), sign-in ${RESEARCH_SIGN_IN:-off}"
PY=/opt/hermes/.venv/bin/python
SCREEN=/opt/research/vm/screen.py

# The browser profile. The agent's browser and the screen's browser use the
# same one (AGENT_BROWSER_PROFILE); screen.py reads it from $STATE.
#   on:  /opt/browser/profile, on the browser volume: sign-ins are kept.
#   off: a profile emptied at every start: nothing signed in is kept.
EPHEMERAL="$STATE/browser-ephemeral"
mode="${RESEARCH_SIGN_IN:-off}"
case "$mode" in
  on)
    if mkdir -p /opt/browser/profile 2>/dev/null && [ -w /opt/browser/profile ]; then
      AGENT_BROWSER_PROFILE=/opt/browser/profile
    else
      # Before setup has given /opt/browser to hermes (the first boot only).
      log "browser: /opt/browser isn't writable yet; this boot keeps no sign-in"
      mode=off
    fi ;;
  off) ;;
  *) log "browser: sign-in is '$mode'; expected on or off. Using off"; mode=off ;;
esac
if [ "$mode" = off ]; then
  rm -rf "$EPHEMERAL"; mkdir -p "$EPHEMERAL"
  AGENT_BROWSER_PROFILE="$EPHEMERAL"
fi
export AGENT_BROWSER_PROFILE
# The VM has a new hostname at every boot, so Chromium would take its own
# lock from the last boot for "another computer" and refuse the profile. No
# browser runs yet: any lock here is stale.
rm -f "$AGENT_BROWSER_PROFILE/SingletonLock" "$AGENT_BROWSER_PROFILE/SingletonCookie" \
      "$AGENT_BROWSER_PROFILE/SingletonSocket"
# screen.py runs from koala exec, which doesn't get this process's
# environment: it reads the profile and the browser from these files, so the
# person's browser is the agent's (the template sets the browser:
# AGENT_BROWSER_EXECUTABLE_PATH, Debian's Chromium).
echo "$AGENT_BROWSER_PROFILE" >"$STATE/browser-profile"
echo "${AGENT_BROWSER_EXECUTABLE_PATH:-}" >"$STATE/browser-executable"
log "browser: profile $AGENT_BROWSER_PROFILE, ${AGENT_BROWSER_EXECUTABLE_PATH:-the image default Chromium}"

# The screen's dock is seeded once with the profile of the day. When the mode
# changes, remove its layout so the next screen start pins the right profile.
PANEL=/opt/data/bot-desktop/xdg/xfce4/xfconf/xfce-perchannel-xml/xfce4-panel.xml
if [ "$(cat "$STATE/browser-mode" 2>/dev/null)" != "$mode" ]; then
  rm -f "$PANEL"
  echo "$mode" >"$STATE/browser-mode"
fi

# The live view: websockify (Debian's, installed by the template's setup)
# serves noVNC and relays to the screen's RFB socket. Its auth plugin
# (view_auth.py) checks RESEARCH_VIEW_PASSWORD for the page and the WebSocket.
VIEW_PID="" GATEWAY_PID=""
start_view() {
  VIEW_PID=""
  if ! command -v websockify >/dev/null || [ ! -d /usr/share/novnc ]; then
    log "view: websockify or noVNC isn't installed yet (setup installs them); no live view this boot"
    return
  fi
  if [ -z "${RESEARCH_VIEW_PASSWORD:-}" ]; then
    log "view: no password (the screen secret); no live view"
    return
  fi
  PYTHONPATH=/opt/research/vm websockify --web /usr/share/novnc --web-auth \
    --auth-plugin view_auth.ViewPassword --unix-target=/opt/data/bot-desktop/rfb.sock \
    0.0.0.0:6082 >>"$STATE/view.log" 2>&1 &
  VIEW_PID=$!
  log "view: started ($VIEW_PID)"
}

# `koala stop` sends SIGTERM to this script. The screen's browser first, over
# DevTools, so it writes its cookies; then control back to the agent and the
# screen stopped (screen.py shutdown); then the live view and the gateway.
stopping() {
  log "stop: SIGTERM $(date -u +%FT%TZ)"
  timeout 25 "$PY" "$SCREEN" shutdown 2>&1 | while IFS= read -r line; do log "screen: $line"; done
  for pid in $VIEW_PID $GATEWAY_PID; do
    kill -TERM "$pid" 2>/dev/null
    for _ in $(seq 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    kill -KILL "$pid" 2>/dev/null && log "stop: $pid killed"
  done
  log "stop: done"
  exit 0
}
trap stopping TERM INT

start_view
hermes gateway run &
GATEWAY_PID=$!
log "gateway: started ($GATEWAY_PID)"

while true; do
  sleep 5 & wait $!
  if ! kill -0 "$GATEWAY_PID" 2>/dev/null; then
    wait "$GATEWAY_PID"; status=$?
    log "gateway: exited ($status); stopping"
    [ -n "$VIEW_PID" ] && kill -TERM "$VIEW_PID" 2>/dev/null
    exit "$status"
  fi
  if [ -n "$VIEW_PID" ] && ! kill -0 "$VIEW_PID" 2>/dev/null; then
    log "view: exited $(date -u +%FT%TZ); starting again"
    start_view
  fi
done
