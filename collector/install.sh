#!/usr/bin/env bash
# 収集スクリプトと設定を配置し、定期収集の LaunchAgent を登録する
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DATA_DIR="${AI_USAGE_DATA_DIR:-${HOME}/Library/Application Support/ai-usage-widget}"
LABEL="${LAUNCHAGENT_LABEL:-local.ai-usage-collector}"
PYTHON_BIN="${PYTHON_BIN:-$(command -v python3)}"
EXPLICIT_CONFIG="${1:-}"
if [[ -n "${EXPLICIT_CONFIG}" ]]; then
  if [[ ! -f "${EXPLICIT_CONFIG}" ]]; then
    echo "Config file not found: ${EXPLICIT_CONFIG}" >&2
    exit 1
  fi
  CONFIG_SRC="${EXPLICIT_CONFIG}"
elif [[ -f "${REPO_DIR}/config.json" ]]; then
  CONFIG_SRC="${REPO_DIR}/config.json"
else
  CONFIG_SRC="${REPO_DIR}/config.example.json"
fi

mkdir -p "${DATA_DIR}" "${HOME}/Library/LaunchAgents"

CONFIG_DEST="${DATA_DIR}/config.json"
INSTALL_CONFIG=0
SCHEDULE_CONFIG="${CONFIG_DEST}"
if [[ -n "${EXPLICIT_CONFIG}" || ! -f "${CONFIG_DEST}" ]]; then
  INSTALL_CONFIG=1
  SCHEDULE_CONFIG="${CONFIG_SRC}"
fi

# 検証や配置で失敗したときに既存の定義を残すよう、定義は同じフォルダの一時ファイルに作り最後に差し替える
PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
PLIST_TMP="${PLIST_PATH}.tmp"
PLIST_PREVIOUS="${PLIST_PATH}.previous"
trap 'rm -f "${PLIST_TMP}" "${PLIST_PREVIOUS}"' EXIT
export LABEL PYTHON_BIN DATA_DIR CONFIG_DEST SCHEDULE_CONFIG
python3 - "${SCRIPT_DIR}/collector.plist.template" "${PLIST_TMP}" <<'PY'
import json, os, sys
from xml.sax.saxutils import escape

template_path, out_path = sys.argv[1], sys.argv[2]
with open(template_path, encoding="utf-8") as fh:
    text = fh.read()

quiet_hours = set()
config_path = os.environ["CONFIG_DEST"]
schedule_config = os.environ["SCHEDULE_CONFIG"]
with open(schedule_config, encoding="utf-8") as fh:
    cfg = json.load(fh)
qh = cfg.get("quiet_hours") if isinstance(cfg, dict) else None
if qh is not None:
    if not isinstance(qh, dict):
        raise SystemExit("config.quiet_hours must be an object or null")
    start, end = qh.get("start"), qh.get("end")
    if (
        type(start) is not int or type(end) is not int
        or not (0 <= start <= 23 and 0 <= end <= 24)
    ):
        raise SystemExit("config.quiet_hours start must be 0..23 and end must be 0..24")
    if start == 0 and end == 24:
        raise SystemExit("config.quiet_hours cannot pause all 24 hours")
    end_hour = 0 if end == 24 else end
    if start < end_hour:
        quiet_hours = set(range(start, end_hour))
    elif start > end_hour:
        quiet_hours = set(range(start, 24)) | set(range(0, end_hour))

minutes = (0, 10, 20, 30, 40, 50)
if quiet_hours:
    entries = [
        f"    <dict><key>Hour</key><integer>{h}</integer><key>Minute</key><integer>{m}</integer></dict>"
        for h in range(24) if h not in quiet_hours
        for m in minutes
    ]
else:
    entries = [
        f"    <dict><key>Minute</key><integer>{m}</integer></dict>"
        for m in minutes
    ]

replacements = {
    "__LABEL__": escape(os.environ["LABEL"]),
    "__PYTHON__": escape(os.environ["PYTHON_BIN"]),
    "__COLLECTOR_PATH__": escape(os.path.join(os.environ["DATA_DIR"], "collect.py")),
    "__CONFIG_PATH__": escape(config_path),
    "__DATA_DIR__": escape(os.environ["DATA_DIR"]),
    "    <!-- __START_CALENDAR_INTERVAL__ -->": "\n".join(entries),
}
for key, value in replacements.items():
    text = text.replace(key, value)

with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(text)
PY

cp "${SCRIPT_DIR}/collect.py" "${DATA_DIR}/collect.py"
chmod +x "${DATA_DIR}/collect.py"
if [[ "${INSTALL_CONFIG}" == 1 ]]; then
  cp "${CONFIG_SRC}" "${CONFIG_DEST}"
  echo "Installed ${CONFIG_DEST} from ${CONFIG_SRC}"
else
  echo "Kept existing ${CONFIG_DEST}"
fi
if [[ -f "${PLIST_PATH}" ]]; then
  cp -p "${PLIST_PATH}" "${PLIST_PREVIOUS}"
fi
mv "${PLIST_TMP}" "${PLIST_PATH}"

UID_NUM="$(id -u)"
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
# 新しい定義を登録できなければ、定期収集が止まったままにならないよう前の定義に戻して登録し直す
if ! launchctl bootstrap "gui/${UID_NUM}" "${PLIST_PATH}"; then
  if [[ -f "${PLIST_PREVIOUS}" ]]; then
    mv "${PLIST_PREVIOUS}" "${PLIST_PATH}"
    if launchctl bootstrap "gui/${UID_NUM}" "${PLIST_PATH}"; then
      echo "Failed to load the new LaunchAgent; reloaded the previous definition: ${PLIST_PATH}" >&2
    else
      echo "Failed to load the new LaunchAgent and to reload the previous definition: ${PLIST_PATH}" >&2
    fi
  fi
  exit 1
fi

echo "Installed collector to ${DATA_DIR}"
echo "Loaded LaunchAgent: ${LABEL} (${PLIST_PATH})"
