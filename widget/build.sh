#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="${APP_NAME:-AI Usage}"
APP_EXEC="AIUsage"
APP_BUNDLE_ID="${APP_BUNDLE_ID:-local.ai-usage-widget}"
EXT_NAME="AIUsageWidget"
EXT_BUNDLE_ID="${APP_BUNDLE_ID}.widget"
DATA_DIR_REL="${DATA_DIR_REL:-Library/Application Support/ai-usage-widget}"
INSTALL_DIR="${1:-/Applications}"
APP_BUNDLE="${INSTALL_DIR}/${APP_NAME}.app"
EXT_BUNDLE="${APP_BUNDLE}/Contents/PlugIns/${EXT_NAME}.appex"
SKIP_REGISTER="${SKIP_REGISTER:-0}"

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macos14.0"
# chronod caches widget descriptors by CFBundleVersion; bump on every build so updates take effect.
BUILD_VERSION="$(date +%Y%m%d%H%M%S)"

if [[ "${SKIP_REGISTER}" != "1" && -d "${EXT_BUNDLE}" ]]; then
  pluginkit -r "${EXT_BUNDLE}" >/dev/null 2>&1 || true
fi

TMP_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/ai-usage-widget-build.XXXXXX")"
trap 'rm -rf "${TMP_STAGE}"' EXIT

STAGE_APP="${TMP_STAGE}/${APP_NAME}.app"
STAGE_MACOS="${STAGE_APP}/Contents/MacOS"
STAGE_EXT="${STAGE_APP}/Contents/PlugIns/${EXT_NAME}.appex"
STAGE_EXT_MACOS="${STAGE_EXT}/Contents/MacOS"

mkdir -p "${STAGE_MACOS}" "${STAGE_EXT_MACOS}"

# Generate sandbox entitlements matching DATA_DIR_REL.
DATA_DIR_REL_CLEAN="${DATA_DIR_REL#/}"
DATA_DIR_REL_CLEAN="${DATA_DIR_REL_CLEAN%/}"
ENTITLEMENTS_PATH="${TMP_STAGE}/entitlements.plist"
export DATA_DIR_REL_CLEAN
python3 - "${SCRIPT_DIR}/entitlements.plist.template" "${ENTITLEMENTS_PATH}" <<'PY'
import os, sys

with open(sys.argv[1], encoding="utf-8") as fh:
    content = fh.read()
content = content.replace("__DATA_DIR_REL__", os.environ["DATA_DIR_REL_CLEAN"])
with open(sys.argv[2], "w", encoding="utf-8") as fh:
    fh.write(content)
PY

echo "Building ${APP_NAME}.app (${TARGET}, build ${BUILD_VERSION})..."
swiftc -O -parse-as-library -target "${TARGET}" \
  "${SCRIPT_DIR}/App/AIUsageApp.swift" \
  -o "${STAGE_MACOS}/${APP_EXEC}"

echo "Building ${EXT_NAME}.appex (${TARGET}, build ${BUILD_VERSION})..."
swiftc -O -parse-as-library -application-extension -target "${TARGET}" \
  -Xlinker -e -Xlinker _NSExtensionMain \
  "${SCRIPT_DIR}/Shared/UsageModels.swift" \
  "${SCRIPT_DIR}/Shared/UsageViews.swift" \
  "${SCRIPT_DIR}/Extension/AIUsageWidget.swift" \
  -o "${STAGE_EXT_MACOS}/${EXT_NAME}"

cat > "${STAGE_APP}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>ja</string>
	<key>CFBundleDisplayName</key>
	<string>${APP_NAME}</string>
	<key>CFBundleExecutable</key>
	<string>${APP_EXEC}</string>
	<key>CFBundleIdentifier</key>
	<string>${APP_BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${APP_NAME}</string>
	<key>CFBundlePackageType</key>
	<string>APPL</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>MacOSX</string>
	</array>
	<key>CFBundleVersion</key>
	<string>${BUILD_VERSION}</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>LSUIElement</key>
	<true/>
	<key>NSHighResolutionCapable</key>
	<true/>
	<key>AIUsageDataDirectoryRelativePath</key>
	<string>${DATA_DIR_REL_CLEAN}</string>
</dict>
</plist>
EOF

cat > "${STAGE_EXT}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>ja</string>
	<key>CFBundleDisplayName</key>
	<string>${APP_NAME}</string>
	<key>CFBundleExecutable</key>
	<string>${EXT_NAME}</string>
	<key>CFBundleIdentifier</key>
	<string>${EXT_BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${EXT_NAME}</string>
	<key>CFBundlePackageType</key>
	<string>XPC!</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleSupportedPlatforms</key>
	<array>
		<string>MacOSX</string>
	</array>
	<key>CFBundleVersion</key>
	<string>${BUILD_VERSION}</string>
	<key>LSMinimumSystemVersion</key>
	<string>14.0</string>
	<key>AIUsageDataDirectoryRelativePath</key>
	<string>${DATA_DIR_REL_CLEAN}</string>
	<key>NSExtension</key>
	<dict>
		<key>NSExtensionPointIdentifier</key>
		<string>com.apple.widgetkit-extension</string>
	</dict>
</dict>
</plist>
EOF

# WidgetKit extensions require App Sandbox; the minimal host app stays unsandboxed.
codesign --force --sign - --entitlements "${ENTITLEMENTS_PATH}" "${STAGE_EXT}"
codesign --force --sign - "${STAGE_APP}"

mkdir -p "${INSTALL_DIR}"
rm -rf "${APP_BUNDLE}"
mv "${STAGE_APP}" "${APP_BUNDLE}"

if [[ "${SKIP_REGISTER}" != "1" ]]; then
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R "${APP_BUNDLE}"
  pluginkit -a "${EXT_BUNDLE}"
  if ! pluginkit -m -i "${EXT_BUNDLE_ID}" 2>/dev/null | grep -q "${EXT_BUNDLE_ID}"; then
    sleep 1
    pluginkit -a "${EXT_BUNDLE}"
  fi
  "${APP_BUNDLE}/Contents/MacOS/${APP_EXEC}" --reload-widget >/dev/null 2>&1 || true
fi

echo "Installed: ${APP_BUNDLE} (bundle=${APP_BUNDLE_ID}, data=~/${DATA_DIR_REL_CLEAN})"
