#!/usr/bin/env bash
# Builds, signs and installs the AI Usage widget app, then registers its extension.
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
DATA_DIR_REL_CLEAN="${DATA_DIR_REL#/}"
DATA_DIR_REL_CLEAN="${DATA_DIR_REL_CLEAN%/}"
BUILD_FINGERPRINT="$(
  cd "${SCRIPT_DIR}"
  {
    printf '%s\n' "${TARGET}" "${APP_NAME}" "${APP_BUNDLE_ID}" "${DATA_DIR_REL_CLEAN}"
    shasum -a 256 build.sh entitlements.plist.template App/AIUsageApp.swift \
      Shared/UsageModels.swift Shared/UsageViews.swift Extension/AIUsageWidget.swift
  } | shasum -a 256 | cut -d ' ' -f 1
)"

# Whether PlugInKit lists the extension at this install path.
widget_is_registered() {
  local ext_path
  ext_path="$(CDPATH='' cd -- "${INSTALL_DIR}" && pwd -P)/${APP_NAME}.app/Contents/PlugIns/${EXT_NAME}.appex"
  pluginkit -m -A -D -v -i "${EXT_BUNDLE_ID}" 2>/dev/null |
    awk -F '\t' -v path="${ext_path}" '$NF == path { found = 1 } END { exit !found }'
}

# Registers the app and its extension, then reloads the widget.
register_widget() {
  echo "Registering ${APP_NAME}.app..."
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f -R "${APP_BUNDLE}"
  pluginkit -a "${EXT_BUNDLE}"
  if ! widget_is_registered; then
    sleep 1
    pluginkit -a "${EXT_BUNDLE}"
  fi
  "${APP_BUNDLE}/Contents/MacOS/${APP_EXEC}" --reload-widget >/dev/null 2>&1 || true
}

# Escapes a value for a plist string element, so names and paths may contain &, < or >.
# Newlines become &#10; because command substitution would drop trailing ones.
xml_escape() {
  python3 -c 'import sys; from xml.sax.saxutils import escape; sys.stdout.write(escape(sys.argv[1], {"\n": "&#10;"}))' "$1"
}

# Whether an app bundle is complete, validly signed and built from the current inputs.
matches_build() {
  local bundle="$1" extension="$1/Contents/PlugIns/${EXT_NAME}.appex"
  [[ -x "${bundle}/Contents/MacOS/${APP_EXEC}" && -x "${extension}/Contents/MacOS/${EXT_NAME}" ]] &&
    [[ "$(/usr/libexec/PlistBuddy -c 'Print AIUsageBuildFingerprint' "${bundle}/Contents/Info.plist" 2>/dev/null)" == "${BUILD_FINGERPRINT}" ]] &&
    codesign --verify --deep --strict "${bundle}" 2>/dev/null
}

# Replaces the installed app with the staged build and registers it unless SKIP_REGISTER=1.
install_app() {
  local incoming="${APP_BUNDLE}.new" previous="${APP_BUNDLE}.old"
  mkdir -p "${INSTALL_DIR}"
  rm -rf "${incoming}" "${previous}"
  # Copy into the install folder before touching the current app, so a failed copy keeps it installed and registered.
  if ! mv "${STAGE_APP}" "${incoming}"; then
    rm -rf "${incoming}"
    exit 1
  fi

  if [[ "${SKIP_REGISTER}" != "1" && -d "${EXT_BUNDLE}" ]]; then
    pluginkit -r "${EXT_BUNDLE}" >/dev/null 2>&1 || true
  fi
  if [[ -e "${APP_BUNDLE}" ]]; then
    mv "${APP_BUNDLE}" "${previous}"
  fi
  mv "${incoming}" "${APP_BUNDLE}"
  rm -rf "${previous}"

  if [[ "${SKIP_REGISTER}" != "1" ]]; then
    register_widget
  fi

  echo "Installed: ${APP_BUNDLE} (bundle=${APP_BUNDLE_ID}, data=~/${DATA_DIR_REL_CLEAN})"
}

if matches_build "${APP_BUNDLE}"; then
  if [[ "${SKIP_REGISTER}" != "1" ]] && ! widget_is_registered; then
    register_widget
  fi
  exit 0
fi

TMP_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/ai-usage-widget-build.XXXXXX")"
trap 'rm -rf "${TMP_STAGE}"' EXIT

STAGE_APP="${TMP_STAGE}/${APP_NAME}.app"
if [[ -n "${AI_USAGE_WIDGET_ARCHIVE:-}" ]]; then
  ditto -x -k "${AI_USAGE_WIDGET_ARCHIVE}" "${TMP_STAGE}"
  if ! matches_build "${STAGE_APP}"; then
    printf 'error: the archive does not match this widget build: %s\n' "${AI_USAGE_WIDGET_ARCHIVE}" >&2
    exit 1
  fi
  install_app
  exit 0
fi

# chronod caches widget descriptors by CFBundleVersion; bump on every build so updates take effect.
BUILD_VERSION="$(date +%Y%m%d%H%M%S)"

STAGE_MACOS="${STAGE_APP}/Contents/MacOS"
STAGE_EXT="${STAGE_APP}/Contents/PlugIns/${EXT_NAME}.appex"
STAGE_EXT_MACOS="${STAGE_EXT}/Contents/MacOS"

mkdir -p "${STAGE_MACOS}" "${STAGE_EXT_MACOS}"

# Generate sandbox entitlements matching DATA_DIR_REL.
ENTITLEMENTS_PATH="${TMP_STAGE}/entitlements.plist"
export DATA_DIR_REL_CLEAN
python3 - "${SCRIPT_DIR}/entitlements.plist.template" "${ENTITLEMENTS_PATH}" <<'PY'
import os, sys
from xml.sax.saxutils import escape

with open(sys.argv[1], encoding="utf-8") as fh:
    content = fh.read()
content = content.replace("__DATA_DIR_REL__", escape(os.environ["DATA_DIR_REL_CLEAN"]))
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

APP_NAME_XML="$(xml_escape "${APP_NAME}")"
DATA_DIR_REL_XML="$(xml_escape "${DATA_DIR_REL_CLEAN}")"
cat > "${STAGE_APP}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>ja</string>
	<key>CFBundleDisplayName</key>
	<string>${APP_NAME_XML}</string>
	<key>CFBundleExecutable</key>
	<string>${APP_EXEC}</string>
	<key>CFBundleIdentifier</key>
	<string>${APP_BUNDLE_ID}</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${APP_NAME_XML}</string>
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
	<string>${DATA_DIR_REL_XML}</string>
	<key>AIUsageBuildFingerprint</key>
	<string>${BUILD_FINGERPRINT}</string>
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
	<string>${APP_NAME_XML}</string>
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
	<string>${DATA_DIR_REL_XML}</string>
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

install_app
