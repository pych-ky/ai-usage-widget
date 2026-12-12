#!/usr/bin/env bash
# 収集スクリプトと設定を配置し、定期収集の LaunchAgent を登録する
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

DATA_DIR="${AI_USAGE_DATA_DIR:-${HOME}/Library/Application Support/ai-usage-widget}"
LABEL="${LAUNCHAGENT_LABEL:-local.ai-usage-collector}"
PYTHON_BIN="${PYTHON_BIN:-$(command -v python3)}"
CONFIG_DEST="${DATA_DIR}/config.json"
if [[ -n "${1:-}" ]]; then
  CONFIG_SRC="$1"
  if [[ ! -f "${CONFIG_SRC}" ]]; then
    echo "Config file not found: ${CONFIG_SRC}" >&2
    exit 1
  fi
elif [[ -f "${CONFIG_DEST}" ]]; then
  CONFIG_SRC="${CONFIG_DEST}"
elif [[ -f "${REPO_DIR}/config.json" ]]; then
  CONFIG_SRC="${REPO_DIR}/config.json"
else
  CONFIG_SRC="${REPO_DIR}/config.example.json"
fi

mkdir -p "${DATA_DIR}" "${HOME}/Library/LaunchAgents"

# 検証や配置で失敗したときに既存の定義を残すよう、定義は同じフォルダの一時ファイルに作り最後に差し替える
PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
PLIST_TMP="${PLIST_PATH}.tmp"
PLIST_PREVIOUS="${PLIST_PATH}.previous"
trap 'rm -f "${PLIST_TMP}" "${PLIST_PREVIOUS}"' EXIT
python3 - "${CONFIG_SRC}" "${PLIST_TMP}" "${LABEL}" "${PYTHON_BIN}" "${DATA_DIR}" <<'PY'
import json, os, plistlib, sys

config_src, out_path, label, python_bin, data_dir = sys.argv[1:]

quiet_hours = set()
with open(config_src, encoding="utf-8") as fh:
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
    if start <= end:
        quiet_hours = set(range(start, end))
    else:
        quiet_hours = set(range(start, 24)) | set(range(end))

minutes = range(0, 60, 10)
if quiet_hours:
    entries = [
        {"Hour": h, "Minute": m}
        for h in range(24) if h not in quiet_hours
        for m in minutes
    ]
else:
    entries = [{"Minute": m} for m in minutes]

agent = {
    "Label": label,
    "ProgramArguments": [
        python_bin, os.path.join(data_dir, "collect.py"),
        "--config", os.path.join(data_dir, "config.json"),
    ],
    "EnvironmentVariables": {"AI_USAGE_DATA_DIR": data_dir},
    "StartCalendarInterval": entries,
    "StandardOutPath": os.path.join(data_dir, "launchd-out.log"),
    "StandardErrorPath": os.path.join(data_dir, "launchd-err.log"),
    "WorkingDirectory": data_dir,
}
with open(out_path, "wb") as fh:
    plistlib.dump(agent, fh)
PY

cp "${SCRIPT_DIR}/collect.py" "${DATA_DIR}/collect.py"
chmod +x "${DATA_DIR}/collect.py"
if [[ ! "${CONFIG_SRC}" -ef "${CONFIG_DEST}" ]]; then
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
