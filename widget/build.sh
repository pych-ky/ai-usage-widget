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
MIN_MACOS="14.0"
TARGET="${ARCH}-apple-macos${MIN_MACOS}"
SHARED_SOURCES=(Shared/UsageModels.swift Shared/UsageViews.swift)
DATA_DIR_REL_CLEAN="${DATA_DIR_REL#/}"
DATA_DIR_REL_CLEAN="${DATA_DIR_REL_CLEAN%/}"
BUILD_FINGERPRINT="$(
  cd "${SCRIPT_DIR}"
  {
    printf '%s\n' "${TARGET}" "${APP_NAME}" "${APP_BUNDLE_ID}" "${DATA_DIR_REL_CLEAN}"
    shasum -a 256 build.sh App/AIUsageApp.swift \
      "${SHARED_SOURCES[@]}" Extension/AIUsageWidget.swift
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
  local previous_exec="${previous}/Contents/PlugIns/${EXT_NAME}.appex/Contents/MacOS/${EXT_NAME}" pid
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
  # PlugInKit can keep a suspended extension alive after unregistering it.
  if [[ "${SKIP_REGISTER}" != "1" && -x "${previous_exec}" ]]; then
    while read -r pid; do
      kill -TERM "${pid}" || true
    done < <(lsof -nP -t -a -u "$(id -u)" -c "${EXT_NAME}" -d txt "${previous_exec}")
  fi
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

swift_args=(-O -parse-as-library -target "${TARGET}")
for source in "${SHARED_SOURCES[@]}"; do
  swift_args+=("${SCRIPT_DIR}/${source}")
done

echo "Building ${APP_NAME}.app (${TARGET}, build ${BUILD_VERSION})..."
swiftc "${swift_args[@]}" "${SCRIPT_DIR}/App/AIUsageApp.swift" \
  -o "${STAGE_MACOS}/${APP_EXEC}"

echo "Building ${EXT_NAME}.appex (${TARGET}, build ${BUILD_VERSION})..."
swiftc "${swift_args[@]}" -application-extension \
  -Xlinker -e -Xlinker _NSExtensionMain \
  "${SCRIPT_DIR}/Extension/AIUsageWidget.swift" \
  -o "${STAGE_EXT_MACOS}/${EXT_NAME}"

ENTITLEMENTS_PATH="${TMP_STAGE}/entitlements.plist"
python3 - "${STAGE_APP}" "${STAGE_EXT}" "${ENTITLEMENTS_PATH}" \
  "${APP_NAME}" "${APP_EXEC}" "${APP_BUNDLE_ID}" "${EXT_NAME}" "${EXT_BUNDLE_ID}" \
  "${BUILD_VERSION}" "${BUILD_FINGERPRINT}" "${MIN_MACOS}" "${DATA_DIR_REL_CLEAN}" <<'PY'
import plistlib, sys
from pathlib import Path

app, extension, entitlements = map(Path, sys.argv[1:4])
app_name, app_exec, app_id, ext_name, ext_id, version, fingerprint, min_os, data_dir = sys.argv[4:]
common = {
    "AIUsageDataDirectoryRelativePath": data_dir,
    "CFBundleDevelopmentRegion": "ja",
    "CFBundleDisplayName": app_name,
    "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleShortVersionString": "1.0",
    "CFBundleSupportedPlatforms": ["MacOSX"],
    "CFBundleVersion": version,
    "LSMinimumSystemVersion": min_os,
}
with (app / "Contents/Info.plist").open("wb") as fh:
    plistlib.dump({
        **common,
        "AIUsageBuildFingerprint": fingerprint,
        "CFBundleExecutable": app_exec,
        "CFBundleIdentifier": app_id,
        "CFBundleName": app_name,
        "CFBundlePackageType": "APPL",
        "LSUIElement": True,
        "NSHighResolutionCapable": True,
    }, fh)
with (extension / "Contents/Info.plist").open("wb") as fh:
    plistlib.dump({
        **common,
        "CFBundleExecutable": ext_name,
        "CFBundleIdentifier": ext_id,
        "CFBundleName": ext_name,
        "CFBundlePackageType": "XPC!",
        "NSExtension": {"NSExtensionPointIdentifier": "com.apple.widgetkit-extension"},
    }, fh)
with entitlements.open("wb") as fh:
    plistlib.dump({
        "com.apple.security.app-sandbox": True,
        "com.apple.security.temporary-exception.files.home-relative-path.read-only": [f"/{data_dir}/"],
    }, fh)
PY

# WidgetKit extensions require App Sandbox; the host app runs the installed collector on request.
codesign --force --sign - --entitlements "${ENTITLEMENTS_PATH}" "${STAGE_EXT}"
codesign --force --sign - "${STAGE_APP}"

install_app
