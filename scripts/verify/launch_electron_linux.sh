#!/usr/bin/env bash
# Install the Electron .deb (its Depends already declare the Chromium/Electron
# runtime libraries), launch the shell headless (to start the bundled backend),
# wait for the backend port, and export BASE_URL to $GITHUB_ENV for the verifier
# step.
#
# Runs inside the ubuntu:20.04 arm64 container used by the Linux build job.
# '--no-sandbox' is required because the container runs as root.
set -euo pipefail

DEB="$(ls dist/QwenPaw-*-linux-*.deb 2>/dev/null | head -1)"
if [ -z "$DEB" ]; then
  echo "::error::Electron .deb not found in dist/"
  exit 1
fi
echo "[launch_electron_linux] Installing $DEB runtime deps and unpacking..."
apt-get update -qq
# Install the .deb's declared Depends explicitly with --no-install-recommends.
# Letting apt install the .deb directly fails in this ubuntu:20.04 container
# for two reasons: Recommends pull in a full GNOME desktop, and the package's
# postinst calls `unshare` (blocked by Docker's default seccomp profile:
# "Operation not permitted"). Unpacking with dpkg-deb -x skips postinst —
# chrome-sandbox setup is irrelevant here since Electron runs --no-sandbox.
apt-get install -y --no-install-recommends \
  libnss3 libgtk-3-0 libgbm1 libasound2 libnotify4 ca-certificates xvfb
dpkg-deb -x "$DEB" /

# Locate the installed Electron binary (electron-builder deb layout:
# /opt/<productName>/<executableName>; executableName comes from
# console/package.json's name "qwenpaw-console", not productName "QwenPaw").
BIN="$(find /opt/QwenPaw -maxdepth 2 -type f \
  \( -name qwenpaw-console -o -name QwenPaw \) 2>/dev/null | head -1)"
if [ -z "$BIN" ] || [ ! -x "$BIN" ]; then
  echo "::error::Electron binary (qwenpaw-console) not found after .deb unpack"
  exit 1
fi
echo "[launch_electron_linux] Electron binary: $BIN"

# Electron on Linux requires a display driver even when the window is never
# inspected (the verifier drives its own headless Chromium over HTTP). Ozone
# headless reached app.whenReady() but never created the BrowserWindow/backend
# sidecar; Xvfb gives Electron a real X11 display as recommended for headless CI.
ELECTRON_LOG="/tmp/qwenpaw-electron-launch.log"
xvfb-run -a -s "-screen 0 1280x800x24" \
  env ELECTRON_ENABLE_LOGGING=1 \
  "$BIN" --no-sandbox --disable-gpu \
  2>&1 | tee "$ELECTRON_LOG" &
echo "[launch_electron_linux] launched pid=$! (log: $ELECTRON_LOG)"

# Wait for the sidecar to write the port file and respond.
PORT_FILE="$HOME/.qwenpaw/desktop_port"
PORT=""
for i in $(seq 1 90); do
  if [ -f "$PORT_FILE" ]; then
    PORT="$(cat "$PORT_FILE" | tr -d '[:space:]')"
    if [ -n "$PORT" ] && curl -sf "http://127.0.0.1:$PORT/api/version" >/dev/null; then
      echo "[launch_electron_linux] Electron backend ready on port $PORT after ~$((i*2))s"
      break
    fi
  fi
  if [ "$i" = "90" ]; then
    echo "::error::Electron backend did not start within 180s"
    echo "[debug] PORT_FILE=$PORT_FILE exists=$([ -f "$PORT_FILE" ] && echo yes || echo no)"
    echo "[debug] desktop.log tail (if exists):"
    tail -50 "$HOME/.qwenpaw/desktop.log" 2>/dev/null || echo "  (no desktop.log)"
    echo "[debug] backend executable:"
    ls -l /opt/QwenPaw/resources/binaries/qwenpaw-backend/qwenpaw-backend 2>&1 || true
    echo "[debug] .qwenpaw tree:"
    find "$HOME/.qwenpaw" -maxdepth 2 -ls 2>/dev/null | head -40 || true
    echo "[debug] qwenpaw-related processes:"
    ps -ef 2>/dev/null | grep -Ei 'qwenpaw|electron' | grep -v grep || true
    echo "[debug] electron log tail:"
    tail -80 "$ELECTRON_LOG" 2>/dev/null || true
    exit 1
  fi
  sleep 2
done

# Remove auto-init BOOTSTRAP.md so the verifier drives the agent in normal QA mode.
rm -f "$HOME/.qwenpaw/workspaces/default/BOOTSTRAP.md"

export BASE_URL="http://127.0.0.1:$PORT"
echo "BASE_URL=$BASE_URL" >> "$GITHUB_ENV"
echo "$BASE_URL"
