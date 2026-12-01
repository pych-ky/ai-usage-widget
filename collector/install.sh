#!/usr/bin/env bash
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
cp "${SCRIPT_DIR}/collect.py" "${DATA_DIR}/collect.py"
chmod +x "${DATA_DIR}/collect.py"

CONFIG_DEST="${DATA_DIR}/config.json"
if [[ -n "${EXPLICIT_CONFIG}" || ! -f "${CONFIG_DEST}" ]]; then
  cp "${CONFIG_SRC}" "${CONFIG_DEST}"
  echo "Installed ${CONFIG_DEST} from ${CONFIG_SRC}"
else
  echo "Kept existing ${CONFIG_DEST}"
fi

PLIST_PATH="${HOME}/Library/LaunchAgents/${LABEL}.plist"
export LABEL PYTHON_BIN DATA_DIR CONFIG_DEST
python3 - "${SCRIPT_DIR}/collector.plist.template" "${PLIST_PATH}" <<'PY'
import os, sys
from xml.sax.saxutils import escape

template_path, out_path = sys.argv[1], sys.argv[2]
with open(template_path, encoding="utf-8") as fh:
    text = fh.read()

replacements = {
    "__LABEL__": os.environ["LABEL"],
    "__PYTHON__": os.environ["PYTHON_BIN"],
    "__COLLECTOR_PATH__": os.path.join(os.environ["DATA_DIR"], "collect.py"),
    "__CONFIG_PATH__": os.environ["CONFIG_DEST"],
    "__DATA_DIR__": os.environ["DATA_DIR"],
}
for key, value in replacements.items():
    text = text.replace(key, escape(value))

with open(out_path, "w", encoding="utf-8") as fh:
    fh.write(text)
PY

UID_NUM="$(id -u)"
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
launchctl bootstrap "gui/${UID_NUM}" "${PLIST_PATH}"

echo "Installed collector to ${DATA_DIR}"
echo "Loaded LaunchAgent: ${LABEL} (${PLIST_PATH})"
