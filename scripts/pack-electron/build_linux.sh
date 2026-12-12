#!/usr/bin/env bash
# Build the QwenPaw Desktop ELECTRON package for Linux (arm64 / amd64).
#
# Counterpart of scripts/pack-tauri/build_linux_desktop.sh, but ships the
# Electron shell instead of Tauri 2. Electron bundles its own Chromium + Node
# and needs no system WebKitGTK 4.1 / libsoup3, so this artifact installs and
# runs on glibc 2.31 targets (Kylin V10 SP1 / Ubuntu 20.04).
#
# When invoked from CI the Linux arm64 job runs this INSIDE an ubuntu:20.04
# container so the backend onedir + helper link against glibc 2.31 (linking
# against a newer glibc would produce a package the target OS cannot load).
#
# Build order (must be this way):
#   1. console frontend        -> console/dist (bundled into the backend)
#   2. PyInstaller backend      -> dist/pyinstaller/qwenpaw-backend (SKIP_TAURI_STAGING)
#   3. stage backend + python + node runtimes into console/electron/binaries
#   4. electron-builder         -> dist/*.deb
#
# Usage:
#   ./scripts/pack-electron/build_linux.sh

set -e

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$REPO_ROOT"

VERSION=$(sed -n 's/^__version__[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' src/qwenpaw/__version__.py)
DIST="${DIST:-dist}"
STAGE="${REPO_ROOT}/console/electron/binaries"

case "$(uname -m)" in
  aarch64 | arm64) DEB_ARCH="arm64" ;;
  x86_64 | amd64) DEB_ARCH="amd64" ;;
  *) DEB_ARCH="$(uname -m)" ;;
esac

echo "========================================="
echo "QwenPaw Linux Build - Electron desktop"
echo "========================================="
echo "Version: ${VERSION}"
echo "Arch:    $(uname -m) (${DEB_ARCH})"
echo ""

echo "== Step 1: Building console frontend =="
cd console
npm ci
npm run build:prod
cd ..

echo "== Step 2: Building PyInstaller backend (Tauri staging skipped) =="
# The "channels" extra is requested even though those SDKs are excluded from the
# frozen host: the wheel pool built here is what the readable channel runtime
# resolves its site from (see step 3a), while scripts/pack-tauri/qwenpaw.spec
# keeps them out of the backend bundle.
QWENPAW_SKIP_TAURI_STAGING=1 \
  QWENPAW_EXTRAS="${QWENPAW_EXTRAS:-qwenpaw-data,hub,local,codex,qoder,channels}" \
  bash scripts/pack-tauri/build_pyinstaller.sh

echo "== Step 3: Staging backend + runtimes into console/electron/binaries =="
rm -rf "${STAGE}"
mkdir -p "${STAGE}/qwenpaw-backend" "${STAGE}/python-runtime" "${STAGE}/node-runtime"

BACKEND_DIR="${DIST}/pyinstaller/qwenpaw-backend"
if [ ! -x "${BACKEND_DIR}/qwenpaw-backend" ] && [ ! -x "${BACKEND_DIR}/qwenpaw-backend.exe" ]; then
  echo "ERROR: backend not found at ${BACKEND_DIR}"
  exit 1
fi
cp -R "${BACKEND_DIR}/." "${STAGE}/qwenpaw-backend/"

echo "Staging python runtime..."
python3 scripts/pack-tauri/stage_python_runtime.py --dest "${STAGE}/python-runtime"
echo "Staging node runtime..."
python3 scripts/pack-tauri/stage_node_runtime.py --dest "${STAGE}/node-runtime"
echo "Staged."
echo ""

echo "== Step 3a: Staging the readable channel runtime =="
# Channel plugins run against their own site directory and are launched through
# a manifest (qwenpaw.plugins.channel_bootstrap), which the Tauri build staged
# inside build_pyinstaller.sh — under console/src-tauri, which this build does
# not have. Stage it against the Electron resource root instead.
bash scripts/pack-electron/stage_channel_runtime.sh "${REPO_ROOT}/console/electron" "${DIST}"
echo ""

echo "== Step 4: Building Electron bundle =="
cd console
node ../scripts/pack-electron/sync-version.mjs
# The workflows attach the installers themselves (actions/upload-artifact, then
# desktop-publish.yml / upload-release via `gh release upload`). Without this
# flag electron-builder auto-selects `publish: onTag` as soon as CI exposes a
# tag, then fails uploading with the build jobs' read-only GITHUB_TOKEN.
npx electron-builder --publish never
cd ..

# Kylin V10 (UKUI) reads different hicolor sizes for panel/menu/taskbar.
# Refuse to ship a deb that only carries a scalable SVG or a single raster size.
echo "== Step 5: Verify deb hicolor icon set (Kylin V10) =="
deb_file="$(find "$DIST" -maxdepth 1 -type f -name '*.deb' -print -quit)"
if [ -z "$deb_file" ]; then
  echo "ERROR: no .deb produced by electron-builder" >&2
  exit 1
fi
deb_contents="$(dpkg-deb -c "$deb_file")"
missing_icons=()
for size in 16 24 32 48 64 128 256 512; do
  echo "$deb_contents" | grep -Fq "icons/hicolor/${size}x${size}/apps/" \
    || missing_icons+=("$size")
done
if [ "${#missing_icons[@]}" -gt 0 ]; then
  echo "ERROR: deb is missing Kylin hicolor icon sizes: ${missing_icons[*]}" >&2
  echo "$deb_contents" | grep -i 'hicolor' | head -20 >&2 || true
  exit 1
fi
echo "hicolor icon sizes complete: 16 24 32 48 64 128 256 512"

echo ""
echo "========================================="
echo "Build Complete!"
echo "========================================="
echo "Distribution:  ${REPO_ROOT}/${DIST}"
echo ""
echo "NOTE: requires libnss3/libgtk-3-0/libgbm1 on the target (see electron-builder.yml)."
echo "      Works on Kylin V10 SP1 (glibc 2.31) where Tauri 2 cannot."
