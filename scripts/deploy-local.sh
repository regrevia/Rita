#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="Rita"
BUNDLE_ID="app.rita.desktop"
INSTALL_DIR="${HOME}/Applications"
TARGET_APP="${INSTALL_DIR}/${APP_NAME}.app"
SIGN_IDENTITY="${RITA_CODESIGN_IDENTITY:--}"
LAUNCH_AFTER_INSTALL=false

PACKAGE_DIR=""
BUILD_NUMBER="${RITA_BUILD_NUMBER:-0}"
[[ "$BUILD_NUMBER" =~ ^[0-9]+$ ]] || exit 2
VERSION="0.3.$BUILD_NUMBER"
for arg in "$@"; do
  case "$arg" in
    --launch) LAUNCH_AFTER_INSTALL=true ;;
    --package=*) PACKAGE_DIR="${arg#*=}"; [[ -n "$PACKAGE_DIR" ]] || exit 2 ;;
    *) exit 2 ;;
  esac
done
[[ -z "$PACKAGE_DIR" || "$LAUNCH_AFTER_INSTALL" == false ]] || exit 2

# Local installs may pin a signing identity across rebuilds. Never use it for CI archives.
identity_file="$HOME/.config/rita/codesign-identity"
if [[ -z "$PACKAGE_DIR" && -z "${RITA_CODESIGN_IDENTITY:-}" && -f "$identity_file" ]]; then
  SIGN_IDENTITY="$(cat "$identity_file")"
  [[ "$SIGN_IDENTITY" =~ ^[a-fA-F0-9]{40}$ ]] || { echo "Invalid local signing identity" >&2; exit 1; }
fi

echo "==> [0/5] Running UI-Guard & RitaTokens lint..."
"${REPO_ROOT}/scripts/ui-guard-lint.sh"

echo "==> [1/5] Building ${APP_NAME} & rita CLI (release)..."
cd "${REPO_ROOT}"
swift build -c release --product RitaApp
swift build -c release --product rita
BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="${BIN_DIR}/RitaApp"
CLI_BIN_PATH="${BIN_DIR}/rita"

if [[ ! -x "${BIN_PATH}" ]]; then
  echo "Error: compiled binary not found at ${BIN_PATH}" >&2
  exit 1
fi

STAGING_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/rita-stage.XXXXXX")"
trap 'rm -rf "${STAGING_ROOT}"' EXIT

STAGE_APP="${STAGING_ROOT}/${APP_NAME}.app"
mkdir -p "${STAGE_APP}/Contents/MacOS" "${STAGE_APP}/Contents/Resources"

echo "==> [2/5] Generating AppIcon.icns..."
ICON_SRC="${REPO_ROOT}/brand/rita-icon-clean.png"
if [[ ! -f "${ICON_SRC}" ]]; then
  ICON_SRC="${REPO_ROOT}/brand/rita-icon.png"
fi
if [[ -f "${ICON_SRC}" ]]; then
  ICONSET="${STAGING_ROOT}/AppIcon.iconset"
  mkdir -p "${ICONSET}"
  for size in 16 32 128 256 512; do
    sips -s format png -z "${size}" "${size}" "${ICON_SRC}" --out "${ICONSET}/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -s format png -z "${double}" "${double}" "${ICON_SRC}" --out "${ICONSET}/icon_${size}x${size}@2x.png" >/dev/null
  done
  iconutil -c icns "${ICONSET}" -o "${STAGE_APP}/Contents/Resources/AppIcon.icns"
fi

echo "==> [3/5] Assembling bundle (${BUNDLE_ID})..."
cp "${BIN_PATH}" "${STAGE_APP}/Contents/MacOS/${APP_NAME}"
chmod +x "${STAGE_APP}/Contents/MacOS/${APP_NAME}"
if [[ -d "${REPO_ROOT}/app/Sources/RitaApp/Resources" ]]; then
  cp -R "${REPO_ROOT}/app/Sources/RitaApp/Resources/"*.lproj "${STAGE_APP}/Contents/Resources/" 2>/dev/null || true
fi
if [[ -d "${BIN_DIR}/Rita_RitaApp.bundle" ]]; then
  cp -R "${BIN_DIR}/Rita_RitaApp.bundle" "${STAGE_APP}/Contents/Resources/"
fi

resources="${STAGE_APP}/Contents/Resources"
mkdir -p "$resources/web" "$resources/brand"
cp "${REPO_ROOT}/web/"{index.html,app.js,styles.css} "$resources/web/"
cp "${REPO_ROOT}/brand/rita-icon-clean.png" "$resources/brand/"

cat > "${STAGE_APP}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>${APP_NAME}</string>
    <key>CFBundleDisplayName</key>
    <string>${APP_NAME}</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>$((BUILD_NUMBER + 4))</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

echo "==> [4/5] Signing ${APP_NAME}.app..."
codesign --force --deep --sign "${SIGN_IDENTITY}" "${STAGE_APP}" >/dev/null 2>&1
codesign --verify --deep --strict "${STAGE_APP}"

if [[ -n "$PACKAGE_DIR" ]]; then
  mkdir -p "$PACKAGE_DIR"
  cd "$PACKAGE_DIR"
  zip="Rita-$VERSION-macos-arm64.zip"
  cli="rita-cli-$VERSION-macos-arm64.tar.gz"
  ditto -c -k --norsrc --keepParent "$STAGE_APP" "$zip"
  COPYFILE_DISABLE=1 tar -czf "$cli" -C "$BIN_DIR" rita -C "$resources" web brand
  shasum -a 256 "$zip" "$cli" > SHA256SUMS.txt
  shasum -a 256 -c SHA256SUMS.txt
  check="$STAGING_ROOT/check"
  ditto -x -k "$zip" "$check"
  tar -xzf "$cli" -C "$check"
  test -s "$check/web/app.js"
  test -s "$check/brand/rita-icon-clean.png"
  codesign --verify --deep --strict "$check/Rita.app"
  test -s "$check/Rita.app/Contents/Resources/AppIcon.icns"
  test -s "$check/Rita.app/Contents/Resources/web/app.js"
  lipo "$check/Rita.app/Contents/MacOS/Rita" -verify_arch arm64
  lipo "$check/rita" -verify_arch arm64
  "$check/rita" chat --help >/dev/null
  exit 0
fi

echo "==> [5/5] Atomically replacing ${TARGET_APP}..."
mkdir -p "${INSTALL_DIR}"
for pid in $(pgrep -x "${APP_NAME}" || true); do
  if [[ "$(ps -p "$pid" -o comm=)" == "${TARGET_APP}/Contents/MacOS/${APP_NAME}" ]]; then
    kill "$pid"
  fi
done
sleep 0.2

NEW_TEMP_TARGET="${INSTALL_DIR}/.${APP_NAME}.app.new.$$"
OLD_TEMP_TARGET="${INSTALL_DIR}/.${APP_NAME}.app.old.$$"
rm -rf "${NEW_TEMP_TARGET}" "${OLD_TEMP_TARGET}"

cp -R "${STAGE_APP}" "${NEW_TEMP_TARGET}"
if [[ -e "${TARGET_APP}" ]]; then
  mv "${TARGET_APP}" "${OLD_TEMP_TARGET}"
fi
mv "${NEW_TEMP_TARGET}" "${TARGET_APP}"
rm -rf "${OLD_TEMP_TARGET}"

echo "✅ Installed unique latest build: ${TARGET_APP}"

if [[ -x "${CLI_BIN_PATH}" ]]; then
  mkdir -p "${HOME}/.local/bin"
  CLI_TMP="${HOME}/.local/bin/.rita.new.$$"
  cp "${CLI_BIN_PATH}" "${CLI_TMP}"
  chmod +x "${CLI_TMP}"
  mv -f "${CLI_TMP}" "${HOME}/.local/bin/rita"
  echo "✅ Installed CLI: ${HOME}/.local/bin/rita"
fi

if [[ "${LAUNCH_AFTER_INSTALL}" == "true" ]]; then
  open "${TARGET_APP}"
fi
