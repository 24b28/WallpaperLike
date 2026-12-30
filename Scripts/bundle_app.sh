#!/usr/bin/env bash
set -euo pipefail

CONFIG="${1:-release}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="WallpaperLike"
APP_BUNDLE="${ROOT_DIR}/build/${APP_NAME}.app"

cd "${ROOT_DIR}"
swift build -c "${CONFIG}"

BIN_DIR="$(swift build -c "${CONFIG}" --show-bin-path)"
BIN_PATH="${BIN_DIR}/${APP_NAME}"

rm -rf "${APP_BUNDLE}"
mkdir -p "${APP_BUNDLE}/Contents/MacOS"
mkdir -p "${APP_BUNDLE}/Contents/Resources"

cp "${BIN_PATH}" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/App/Resources/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"

# Ad-hoc sign locally so macOS LaunchServices / SMAppService accept the bundle cleanly.
codesign --force --deep --sign - "${APP_BUNDLE}" >/dev/null 2>&1 || true

echo "Built ${APP_BUNDLE}"
echo "Launch with: open \"${APP_BUNDLE}\""
