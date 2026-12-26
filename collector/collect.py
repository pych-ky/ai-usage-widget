#!/usr/bin/env python3
"""公式CLIから設定ファイルで指定したアカウントの利用枠を収集し、ai-usage.json へ保存する。"""

import argparse
import codecs
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
import fcntl
import json
import math
import os
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import sys
import termios
import threading
import time
import unicodedata
from datetime import datetime, timezone, timedelta
from decimal import Decimal, InvalidOperation

DEFAULT_DATA_DIR = os.path.expanduser("~/Library/Application Support/ai-usage-widget")
DEFAULT_WIDGET_APP_EXEC = "/Applications/AI Usage.app/Contents/MacOS/AIUsage"
DATA_DIR = DEFAULT_DATA_DIR
OUT_PATH = os.path.join(DATA_DIR, "ai-usage.json")
LOG_PATH = os.path.join(DATA_DIR, "collector.log")
LOCK_DIR = os.path.join(DATA_DIR, "locks")
WORKDIR = os.path.join(DATA_DIR, "workdir")
WIDGET_APP_EXEC = DEFAULT_WIDGET_APP_EXEC
COPILOT_WORKDIR = None

TIMEOUT = 90  # RPC読取り・PTY観察の上限秒数
AGY_TIMEOUT = 30  # Antigravity CLI から利用枠を取得する上限秒数
ORCA_TIMEOUT = 30  # Orca CLI からアカウント利用枠を取得する上限秒数
LOG_MAX_BYTES = 512 * 1024
LOG_KEEP_BYTES = 256 * 1024
PTY_ROWS, PTY_COLS = 120, 220
COPILOT_PTY_ROWS, COPILOT_PTY_COLS = 50, 140

DEFAULT_ACCOUNTS = [
    {
        "id": "claude-code",
        "provider": "claude",
        "label": "Claude Code",
        "short_label": "Claude Code",
        "enabled": True,
    },
    {
        "id": "codex",
        "provider": "codex",
        "label": "Codex",
        "short_label": "Codex",
        "command": "codex",
        "codex_home": None,
        "use_login_shell": False,
        "exclude_limit_ids": [],
        "enabled": True,
    },
    {
        "id": "copilot",
        "provider": "copilot",
        "label": "GitHub Copilot",
        "short_label": "Copilot",
        "enabled": True,
    },
    {
        "id": "antigravity",
        "provider": "antigravity",
        "label": "Antigravity CLI",
        "short_label": "Antigravity",
        "orca_account": None,
        "exclude_bucket_prefixes": [],
        "enabled": True,
    },
]

# launchd の PATH に CLI 配置先が含まれないため補う。
EXTRA_PATH_DIRS = [
    os.path.expanduser("~/.local/bin"),
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/Applications/Orca.app/Contents/Resources/bin",
]

# 収集側が強制終了されても PTY の切断で CLI へ SIGHUP が届くよう、PTY を制御端末にしてから CLI を起動する。
CTTY_EXEC = "import fcntl, os, sys, termios; fcntl.ioctl(0, termios.TIOCSCTTY, 0); os.execvp(sys.argv[1], sys.argv[1:])"

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07|\x1b[()][0-9A-B]|\r")
CSI_RE = re.compile(r"\x1b\[([0-?]*)([ -/]*)([@-~])")
OSC_END_RE = re.compile(r"\x07|\x1b\\")
STRING_END_RE = re.compile(r"\x1b\\")

# 対話 CLI の初期描画を止めないため、端末照会へ最小限の応答を返す。
QUERY_PATTERNS = [
    (re.compile(rb"\x1b\[\?(\d+)\$p"), lambda m: b"\x1b[?" + m.group(1) + b";2$y"),
    (re.compile(rb"\x1b\[(\d+)\$p"), lambda m: b"\x1b[" + m.group(1) + b";2$y"),
    (re.compile(rb"\x1b\[6n"), lambda m: b"\x1b[1;1R"),
    (re.compile(rb"\x1b\[>0?c"), lambda m: b"\x1b[>0;0;0c"),
    (re.compile(rb"\x1b\[0?c"), lambda m: b"\x1b[?62;22c"),
    (re.compile(rb"\x1b\[\?u"), lambda m: b"\x1b[?0u"),
    (re.compile(rb"\x1b\[>q"), lambda m: b"\x1bP>|xterm-256color\x1b\\"),
]


def augmented_path():
    """対話CLIの配置先を含むPATH文字列を返す。"""
    parts = [p for p in os.environ.get("PATH", "").split(":") if p]
    for d in EXTRA_PATH_DIRS:
        if d not in parts:
            parts.append(d)
    return ":".join(parts)


def resolve_cli(name):
    """補完したPATHでCLIの実行ファイルを探す。"""
    return shutil.which(name, path=augmented_path()) or name


def now_local():
    """ローカルタイムゾーンの現在時刻を返す。"""
    return datetime.now().astimezone()


def load_config(config_path=None):
    """設定ファイルを読み込んで保存先などを設定し、有効アカウント一覧を返す。"""
    global DATA_DIR, OUT_PATH, LOG_PATH, LOCK_DIR, WORKDIR, WIDGET_APP_EXEC, COPILOT_WORKDIR

    env_data_dir = os.environ.get("AI_USAGE_DATA_DIR")
    initial_data_dir = os.path.expanduser(env_data_dir) if env_data_dir else DEFAULT_DATA_DIR
    resolved_config = (
        os.path.expanduser(config_path)
        if config_path
        else os.path.expanduser(os.environ["AI_USAGE_CONFIG"])
        if os.environ.get("AI_USAGE_CONFIG")
        else os.path.join(initial_data_dir, "config.json")
    )

    raw = {}
    if os.path.isfile(resolved_config):
        with open(resolved_config, encoding="utf-8") as fh:
            loaded = json.load(fh)
        if not isinstance(loaded, dict):
            raise ValueError(f"config must be a JSON object: {resolved_config}")
        raw = loaded
    elif config_path:
        raise FileNotFoundError(f"config file not found: {resolved_config}")

    data_dir = env_data_dir or raw.get("data_dir") or DEFAULT_DATA_DIR
    DATA_DIR = os.path.expanduser(str(data_dir))
    OUT_PATH = os.path.join(DATA_DIR, "ai-usage.json")
    LOG_PATH = os.path.join(DATA_DIR, "collector.log")
    LOCK_DIR = os.path.join(DATA_DIR, "locks")
    WORKDIR = os.path.join(DATA_DIR, "workdir")
    WIDGET_APP_EXEC = os.path.expanduser(
        str(os.environ.get("AI_USAGE_APP_EXEC")
            or raw.get("widget_app_exec")
            or DEFAULT_WIDGET_APP_EXEC)
    )
    copilot_workdir = os.environ.get("COPILOT_USAGE_WORKDIR") or raw.get("copilot_workdir")
    COPILOT_WORKDIR = os.path.expanduser(str(copilot_workdir)) if copilot_workdir else None

    raw_accounts = raw.get("accounts", DEFAULT_ACCOUNTS)
    if not isinstance(raw_accounts, list):
        raise ValueError("config.accounts must be a list")

    valid_providers = {"claude", "codex", "copilot", "antigravity"}
    accounts = []
    seen_ids = set()
    for idx, entry in enumerate(raw_accounts):
        if not isinstance(entry, dict):
            raise ValueError(f"config.accounts[{idx}] must be an object")
        if entry.get("enabled", True) is False:
            continue
        account_id = entry.get("id")
        provider = entry.get("provider")
        if not isinstance(account_id, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", account_id):
            raise ValueError(f"invalid account id at index {idx}: {account_id!r}")
        if account_id in seen_ids:
            raise ValueError(f"duplicate account id: {account_id}")
        if provider not in valid_providers:
            raise ValueError(f"unsupported provider for {account_id}: {provider!r}")
        seen_ids.add(account_id)
        label = str(entry.get("label") or account_id)
        short_label = str(entry.get("short_label") or label)
        normalized = dict(entry)
        normalized.update(id=account_id, provider=provider, label=label, short_label=short_label)
        accounts.append(normalized)

    return accounts


def log(msg):
    """収集ログへ時刻付きで追記する。"""
    line = f"[{now_local().isoformat(timespec='seconds')}] {msg}"
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        with open(LOG_PATH, "a", encoding="utf-8") as fh:
            fh.write(line + "\n")
    except OSError:
        pass


def trim_log():
    """収集ログが上限を超えたら、末尾の履歴を行単位で残して切り詰める。"""
    try:
        size = os.path.getsize(LOG_PATH)
        if size <= LOG_MAX_BYTES:
            return
        with open(LOG_PATH, "rb") as fh:
            fh.seek(size - LOG_KEEP_BYTES)
            fh.readline()
            data = fh.read()
        tmp = f"{LOG_PATH}.{os.getpid()}.tmp"
        with open(tmp, "wb") as fh:
            fh.write(data)
        os.replace(tmp, LOG_PATH)
    except OSError:
        pass


def write_json(path, payload):
    """JSONを一時ファイルに書き終えてから保存先を置き換える。"""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(payload, fh, ensure_ascii=False, indent=2)
    os.replace(tmp, path)


def blank_account(account_id, label, provider, short_label=None):
    """取得失敗の状態で、出力するアカウント項目の雛形を作る。"""
    item = {
        "id": account_id,
        "provider": provider,
        "label": label,
        "short_label": short_label or label,
        "plan": None,
        "status": "failed",
        "fetched_at": None,
        "windows": [],
        "credits": [],
        "error": None,
    }
    return item


def screen_plan(text, provider):
    """明示されたプラン欄と既知の起動見出しからプラン名を取り出す。"""
    if provider == "claude":
        brand = "Claude"
        paid_tiers = r"Pro|Max(?:\s+(?:5x|20x))?|Team|Enterprise"
    else:
        brand = r"(?:GitHub\s+)?Copilot"
        paid_tiers = r"Pro\+?|Business|Enterprise"
    tiers = rf"(?:Free|{paid_tiers})"
    names = rf"(?:{brand}\s+)?{tiers}"
    branded = rf"{brand}\s+{tiers}"
    explicit = banner = None
    for line in str(text).splitlines():
        line = line.strip(" \t│┃")
        field = re.match(r"(?:Plan|Subscription|Account plan)\s*[:：]\s*(.*)$", line, re.I)
        if field:
            value = field.group(1).strip()
            if not re.search(r"\d(?:\.\d+)?\s*%\s*used\b", value, re.I):
                match = re.fullmatch(r"(" + names + r")(?:\s+(?:account|plan))?", value, re.I)
                explicit = match.group(1) if match else None
        if re.search(r"\b(?:upgrade|switch|choose|try|available)\b", line, re.I):
            continue
        match = re.search(r"(?:^|[·|])\s*(" + branded + r")(?:\s+account)?\s*$", line, re.I)
        if not match and provider == "claude":
            match = re.search(rf"(?:^|[·|])\s*({paid_tiers})\s+account\s*$", line, re.I)
        if match:
            banner = match.group(1)
    return explicit or banner


def screen_reset(text):
    """対象セクション内のリセット表示を位置制限なしで抽出する。"""
    matches = list(re.finditer(r"\bResets?\b[ \t]*(?:[:：][ \t]*)?[^\s:：·•][^\n·•]*", text, re.I))
    return matches[-1].group(0).strip() if matches else None


def credit_amounts(name, used, total, unit):
    """表示された数量を保持し、総枠0を欠落や枠なしに変換しない。"""
    try:
        used_dec = Decimal(used.replace(",", ""))
        total_dec = Decimal(total.replace(",", ""))
    except InvalidOperation:
        return None
    if not used_dec.is_finite() or not total_dec.is_finite() or used_dec < 0 or total_dec < 0:
        return None
    percent = None if total_dec == 0 else float(max(Decimal(0), (total_dec - used_dec) / total_dec * 100))
    return {
        "name": name,
        "used": format(used_dec, "f"),
        "total": format(total_dec, "f"),
        "unit": unit,
        "remaining_percent": percent,
        "state": "zero_total" if total_dec == 0 else "observed",
    }


# プロセス・PTY 制御

def drain_pty(fd):
    """PTY に溜まった出力を読み捨て、読めたかどうかを返す。"""
    if fd is None:
        return False
    drained = False
    for _ in range(8):
        try:
            if not os.read(fd, 8192):
                return drained
            drained = True
        except OSError:
            return drained
    return drained


def process_group_gone(pgid):
    """プロセスグループが消えたかを判定する。"""
    try:
        os.killpg(pgid, 0)
        return False
    except ProcessLookupError:
        return True
    except OSError:
        return False


def wait_process_group(proc, deadline, pty_fd=None):
    """期限まで PTY の出力を読み捨てながら、直子の終了とグループの消滅を待つ。"""
    while True:
        drained = drain_pty(pty_fd)
        if proc.poll() is not None and process_group_gone(proc.pid):
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        if not drained:
            time.sleep(min(0.05, remaining))


def stop_process(proc, pty_fd=None, grace=0.3, timeout=3.0):
    """専用プロセスグループを終了させ、子プロセスを回収する。"""
    now = time.monotonic()
    if wait_process_group(proc, now + grace, pty_fd):
        return
    for sig in (signal.SIGTERM, signal.SIGKILL):
        for current in (signal.SIGCONT, sig):
            try:
                os.killpg(proc.pid, current)
            except OSError:
                pass
        if wait_process_group(proc, time.monotonic() + timeout, pty_fd):
            return
    try:
        proc.kill()
        proc.wait(timeout=1.0)
    except (OSError, subprocess.SubprocessError):
        pass


def start_pty_process(argv, workdir, rows, cols, env=None):
    """スレッド安全な openpty + Popen で専用 PTY 上に CLI を起動する。"""
    os.makedirs(workdir, exist_ok=True)
    master_fd, slave_fd = pty.openpty()
    try:
        # CLI が入力を読まなくても書き込みで収集全体が止まらないよう、親側は非ブロッキングで扱う。
        os.set_blocking(master_fd, False)
        fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        proc = subprocess.Popen(
            [sys.executable, "-I", "-c", CTTY_EXEC, *argv],
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            cwd=workdir,
            env=env,
            start_new_session=True,
            close_fds=True,
        )
    except Exception:
        os.close(master_fd)
        raise
    finally:
        os.close(slave_fd)
    return proc, master_fd


def answer_queries(fd, output, answered):
    """端末照会に応答し、受信途中の照会だけを次回に持ち越す。"""
    for i, (pat, make) in enumerate(QUERY_PATTERNS):
        for m in pat.finditer(output, answered.get(i, 0)):
            try:
                os.write(fd, make(m))
            except OSError:
                return output
            answered[i] = m.end()
    answered.clear()
    partial = re.search(rb"\x1b(?:\[[0-?]*[ -/]*)?\Z", output)
    return partial[0] if partial else b""


class PtyError(RuntimeError):
    """PTY 取得の失敗理由を保持する。"""


class TerminalScreen:
    """消去・カーソル移動を反映し、最新の1画面を復元する。"""

    def __init__(self, rows=COPILOT_PTY_ROWS, cols=COPILOT_PTY_COLS):
        """空の画面と制御シーケンスの解析状態を用意する。"""
        self.rows, self.cols = rows, cols
        self.cells = [[" "] * cols for _ in range(rows)]
        self.row = self.col = 0
        self.saved = (0, 0)
        self.pending = ""
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.supported = True
        self.unsupported_controls = set()
        self.program_waiting = None
        self.wrap = True
        self.scroll_top, self.scroll_bottom = 0, rows - 1

    def clone_cursor_from(self, other):
        """別の画面からカーソル位置・保存位置・スクロール範囲を写す。"""
        self.row, self.col = other.row, other.col
        self.saved, self.wrap = other.saved, other.wrap
        self.scroll_top, self.scroll_bottom = other.scroll_top, other.scroll_bottom

    def _newline(self):
        """カーソルを次の行へ進め、スクロール範囲の末尾では内容を送る。"""
        if self.row == self.scroll_bottom:
            self.cells.pop(self.scroll_top)
            self.cells.insert(self.scroll_bottom, [" "] * self.cols)
        else:
            self.row = min(self.rows - 1, self.row + 1)

    def _csi(self, params, intermediate, final):
        """CSIシーケンスを画面へ反映し、未対応の制御を記録する。"""
        private = params.startswith(("?", ">", "=", "<"))
        if intermediate or private:
            if (intermediate == "$" and final == "p") or (not intermediate and final in "cnuq"):
                return
            if not intermediate and final == "m" and (
                params == "?4" or re.fullmatch(r">4(?:;[012])?", params)
            ):
                return
            if not intermediate and final in "hl" and params.startswith("?"):
                for mode in params[1:].split(";"):
                    if mode == "7":
                        self.wrap = final == "h"
                    elif mode == "6" and final == "l":
                        self.row = self.col = 0
                    elif mode in ("1", "1034", "25", "12", "2004", "1004",
                                  "1000", "1002", "1003", "1006", "1007", "2026", "2031"):
                        pass
                    elif mode in ("1049", "1047", "47"):
                        self.cells = [[" "] * self.cols for _ in range(self.rows)]
                        self.row = self.col = 0
                    else:
                        self.supported = False
                        self.unsupported_controls.add("CSI_?" + mode[:24] + final)
                return
            if intermediate == " " and final == "q":
                return
            self.supported = False
            self.unsupported_controls.add("CSI_" + (params + intermediate + final)[:32])
            return
        if final in "mcnq":
            return
        if any(value and not value.isdigit() for value in params.split(";")):
            self.supported = False
            self.unsupported_controls.add(final)
            return
        values = [int(v) if v else 0 for v in params.split(";")]
        n = values[0] or 1
        if final == "l" and params in ("4", "20"):
            return
        if final == "t" and values[0] in (11, 13, 14, 15, 16, 18, 19, 20, 21, 22, 23):
            return
        if final == "r":
            top = n - 1
            bottom = (values[1] or self.rows) - 1 if len(values) > 1 else self.rows - 1
            if 0 <= top < bottom < self.rows:
                self.scroll_top, self.scroll_bottom = top, bottom
                self.row = self.col = 0
        elif final in "ABEF":
            self.row = max(0, min(self.rows - 1, self.row + (n if final in "BE" else -n)))
            if final in "EF":
                self.col = 0
        elif final in "CD":
            self.col = max(0, min(self.cols - 1, self.col + (n if final == "C" else -n)))
        elif final in "Hf":
            self.row = min(self.rows - 1, n - 1)
            self.col = min(self.cols - 1, (values[1] or 1) - 1 if len(values) > 1 else 0)
        elif final == "G":
            self.col = min(self.cols - 1, n - 1)
        elif final == "d":
            self.row = min(self.rows - 1, n - 1)
        elif final == "J":
            mode = values[0]
            if mode in (2, 3):
                self.cells = [[" "] * self.cols for _ in range(self.rows)]
            elif mode == 0:
                self.cells[self.row][self.col:] = [" "] * (self.cols - self.col)
                for r in range(self.row + 1, self.rows):
                    self.cells[r] = [" "] * self.cols
            elif mode == 1:
                for r in range(self.row):
                    self.cells[r] = [" "] * self.cols
                end = min(self.cols, self.col + 1)
                self.cells[self.row][:end] = [" "] * end
        elif final == "K":
            start, end = (
                (0, self.cols) if values[0] == 2 else
                (0, min(self.cols, self.col + 1)) if values[0] == 1 else
                (self.col, self.cols)
            )
            self.cells[self.row][start:end] = [" "] * (end - start)
        elif final == "s":
            self.saved = self.row, self.col
        elif final == "u":
            self.row, self.col = self.saved
        else:
            self.supported = False
            self.unsupported_controls.add("CSI_" + (params + final)[:32])

    def _osc(self, payload):
        """表示文字を変えない既知OSCと、Copilotの入力待ち状態を扱う。"""
        selector = payload.split(";", 1)[0]
        if selector in ("0", "1", "2", "8") or payload == "7501;?":
            return
        if re.fullmatch(r"(?:10|11);(?:\?|#[0-9a-fA-F]{6})|4;(?:[0-9]|1[0-5]);\?|11[01];", payload):
            return
        status = re.fullmatch(
            r"7501;state=(idle|working|done|error):app=copilot"
            r"|7501;state=blocked:app=copilot:kind=(permission|question)",
            payload,
        )
        if status:
            state = status[2] or status[1]
            self.program_waiting = None if state in ("idle", "done") else "program_" + state
            return
        self.supported = False
        self.unsupported_controls.add(
            "OSC_" + selector if re.fullmatch(r"[0-9]{1,6}", selector) else "OSC_non_numeric"
        )

    def feed(self, data):
        """受信したバイト列を解読して画面へ反映する。"""
        text = self.pending + self.decoder.decode(data)
        i = 0
        while i < len(text):
            char = text[i]
            if char == "\x1b":
                if i + 1 == len(text):
                    break
                kind = text[i + 1]
                if kind == "[":
                    match = CSI_RE.match(text, i)
                    if not match:
                        break
                    self._csi(*match.groups())
                    i = match.end()
                    continue
                if kind in "]P_":
                    terminator = OSC_END_RE if kind == "]" else STRING_END_RE
                    end = terminator.search(text, i + 2)
                    if not end:
                        break
                    payload = text[i + 2:end.start()]
                    if kind == "]":
                        self._osc(payload)
                    elif not (kind == "P" and payload.startswith((">|", "$q"))):
                        self.supported = False
                        self.unsupported_controls.add("ESC_" + kind)
                    i = end.end()
                    continue
                if kind in "()":
                    if i + 2 == len(text):
                        break
                    i += 3
                    continue
                if kind == "7":
                    self.saved = self.row, self.col
                elif kind == "8":
                    self.row, self.col = self.saved
                elif kind == "c":
                    self.cells = [[" "] * self.cols for _ in range(self.rows)]
                    self.row = self.col = 0
                    self.supported = True
                    self.wrap = True
                    self.scroll_top, self.scroll_bottom = 0, self.rows - 1
                elif kind == "D":
                    self._newline()
                elif kind == "E":
                    self.col = 0
                    self._newline()
                elif kind == "M":
                    if self.row == self.scroll_top:
                        self.cells.pop(self.scroll_bottom)
                        self.cells.insert(self.scroll_top, [" "] * self.cols)
                    else:
                        self.row = max(0, self.row - 1)
                elif kind not in "=><\\":
                    self.supported = False
                    self.unsupported_controls.add("ESC_" + kind)
                i += 2
                continue
            if char == "\r":
                self.col = 0
            elif char == "\n":
                self._newline()
            elif char == "\b":
                self.col = max(0, self.col - 1)
            elif char == "\t":
                self.col = min(self.cols - 1, (self.col // 8 + 1) * 8)
            elif char >= " " and char != "\x7f" and not unicodedata.combining(char):
                width = 2 if unicodedata.east_asian_width(char) in ("W", "F") else 1
                if self.col + width > self.cols:
                    if self.wrap:
                        self.col = 0
                        self._newline()
                    else:
                        self.col = self.cols - width
                self.cells[self.row][self.col] = char
                if width == 2:
                    self.cells[self.row][self.col + 1] = ""
                self.col = min(self.cols if self.wrap else self.cols - 1, self.col + width)
            i += 1
        self.pending = text[i:]

    def text(self):
        """現在の画面を行末の空白を除いた文字列で返す。"""
        return "\n".join("".join(row).rstrip() for row in self.cells).rstrip()

    def decoded(self):
        """画面の文字や制御シーケンスをすべて解読できたか判定する。"""
        return not (self.pending or self.decoder.getstate()[0] or not self.supported)

    def copilot_text(self):
        """Copilot の入力待ち判定に使う画面の表記を揃える。"""
        return " ".join(self.text().casefold().split())

    def copilot_waiting(self, text=None):
        """Copilot が利用者の操作待ちで止まっている理由を返す。"""
        if text is None:
            text = self.copilot_text()
        blockers = (
            ("remember screen reader mode", "screen_reader_confirmation"),
            ("confirm folder trust", "folder_trust"),
            ("sign up for copilot free", "free_signup"),
            ("setting up your account...", "free_activation"),
            ("sign in to github", "authentication"),
            ("authentication required", "authentication"),
        )
        return next((reason for phrase, reason in blockers if phrase in text), self.program_waiting)

    def copilot_ready(self):
        """Copilot の画面が入力を受け付けられる状態か判定する。"""
        if not self.decoded():
            return False
        text = self.copilot_text()
        return "start of prompt indicator" in text and self.copilot_waiting(text) is None


# Codex RPC

def parse_codex_result(acct, result, exclude_limit_ids=()):
    """許可された利用枠だけをmapまたは単一snapshotから抽出する。"""
    if not isinstance(result, dict):
        return False
    limits = result.get("rateLimitsByLimitId")
    if isinstance(limits, dict) and limits:
        entries = list(limits.items())
    else:
        snapshot = result.get("rateLimits")
        if not isinstance(snapshot, dict):
            return False
        entries = [(snapshot.get("limitId"), snapshot)]

    excluded = [
        re.sub(r"[^a-z0-9]", "", str(item).lower())
        for item in (exclude_limit_ids or ())
        if item
    ]
    plan = None
    windows = []
    hidden = False
    for limit_id, entry in entries:
        if not isinstance(entry, dict):
            continue
        identifiers = (limit_id, entry.get("limitId"))
        if excluded and any(
            ex in re.sub(r"[^a-z0-9]", "", str(val).lower())
            for val in identifiers if val is not None
            for ex in excluded
        ):
            hidden = hidden or any(
                isinstance(entry.get(slot), dict) and entry[slot].get("usedPercent") is not None
                for slot in ("primary", "secondary")
            )
            continue
        if plan is None and isinstance(entry.get("planType"), str):
            plan = entry["planType"]
        identity = entry.get("limitName") or entry.get("limitId") or limit_id
        for slot in ("primary", "secondary"):
            w = entry.get(slot)
            if not isinstance(w, dict) or w.get("usedPercent") is None:
                continue
            used = w["usedPercent"]
            if isinstance(used, bool) or not isinstance(used, (int, float)) or not math.isfinite(used):
                return False
            window = {
                "name": f"{identity}/{slot}" if identity else slot,
                "remaining_percent": min(100, max(0, 100 - used)),
            }
            duration = w.get("windowDurationMins")
            if isinstance(duration, (int, float)) and not isinstance(duration, bool) and duration > 0:
                window["duration_mins"] = duration
            reset = w.get("resetsAt")
            if reset is not None:
                if isinstance(reset, bool) or not isinstance(reset, (int, float)):
                    return False
                try:
                    window["resets_at"] = datetime.fromtimestamp(reset).astimezone().isoformat(timespec="seconds")
                except (OverflowError, OSError, ValueError):
                    return False
            windows.append(window)
    # 設定で全枠を除外した場合は、取得失敗ではなく表示する枠のない成功として返す。
    if not windows and not hidden:
        return False
    acct["plan"] = plan
    acct["windows"] = windows
    return True


def fetch_codex(account_id, label, cli="codex", codex_home=None,
                use_login_shell=False, exclude_limit_ids=()):
    """Codex CLI の app-server へ読み取り専用 RPC を送り残量を取得する。"""
    acct = blank_account(account_id, label, provider="codex")
    if not isinstance(cli, str) or not re.fullmatch(r"[A-Za-z0-9._/@+-]+", cli):
        acct["error"] = "cli_missing"
        return acct
    # 親環境からの予期しない CODEX_HOME 継承を避け、設定された場合だけ明示指定する。
    env = {k: v for k, v in os.environ.items() if k != "CODEX_HOME"}
    if codex_home:
        env["CODEX_HOME"] = os.path.expanduser(str(codex_home))
    cmd = (
        ["zsh", "-ic", f"{cli} app-server --listen stdio://"]
        if use_login_shell
        else [resolve_cli(cli), "app-server", "--listen", "stdio://"]
    )
    try:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
            env=env,
        )
    except FileNotFoundError:
        acct["error"] = "cli_missing"
        return acct
    except OSError:
        acct["error"] = "io_error"
        return acct

    pending = b""

    def send(obj):
        """読み取り専用RPCのJSONを送る。"""
        proc.stdin.write((json.dumps(obj) + "\n").encode())
        proc.stdin.flush()

    def read_until(want_id, deadline):
        """部分行を保持し、期限内だけ指定IDのRPC応答を待つ。"""
        nonlocal pending
        while True:
            while b"\n" in pending:
                line, pending = pending.split(b"\n", 1)
                try:
                    msg = json.loads(line)
                except (ValueError, UnicodeError):
                    continue
                if isinstance(msg, dict) and msg.get("id") == want_id:
                    return msg
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError
            ready, _, _ = select.select([proc.stdout], [], [], remaining)
            if not ready:
                raise TimeoutError
            chunk = os.read(proc.stdout.fileno(), 65536)
            if not chunk:
                raise EOFError
            pending += chunk
            if len(pending) > 1048576:
                raise ValueError("rpc_response_too_large")

    try:
        deadline = time.monotonic() + TIMEOUT
        send({
            "id": 1,
            "method": "initialize",
            "params": {
                "clientInfo": {"name": "usage-check", "version": "1.0"},
                "capabilities": {"experimentalApi": False},
            },
        })
        initialized = read_until(1, deadline)
        if "error" in initialized or not isinstance(initialized.get("result"), dict):
            acct["error"] = "rpc_error"
        else:
            send({"method": "initialized", "params": {}})
            send({
                "id": 2,
                "method": "account/rateLimits/read",
                "params": {"supportsLunaReserve": False, "excludeResetCreditDetails": True},
            })
            resp = read_until(2, deadline)
            if "error" in resp:
                acct["error"] = "rpc_error"
            elif not parse_codex_result(acct, resp.get("result"), exclude_limit_ids=exclude_limit_ids):
                acct["error"] = "parse_failed"
            else:
                acct["status"] = "ok"
                acct["fetched_at"] = now_local().isoformat(timespec="seconds")
    except TimeoutError:
        acct["error"] = "timeout"
    except (EOFError, BrokenPipeError, OSError):
        acct["error"] = "io_error"
    except (ValueError, TypeError):
        acct["error"] = "parse_failed"
    finally:
        try:
            proc.stdin.close()
        except OSError:
            pass
        stop_process(proc, grace=0.3)
        try:
            proc.stdout.close()
        except OSError:
            pass
    if acct["status"] != "ok":
        acct.update(plan=None, windows=[], credits=[], fetched_at=None)
    return acct


# Claude Code PTY

def parse_claude_screen(text, account_id="claude-code", label="Claude Code", fallback_plan=None):
    """Claude の必須2枠と表示されたモデル別週次枠を仮想画面から抽出する。"""
    acct = blank_account(account_id, label, provider="claude")
    acct["error"] = "parse_failed"
    acct["plan"] = screen_plan(text, "claude") or fallback_plan
    if re.search(r"\bRefreshing\b", text):
        return acct
    markers = list(re.finditer(
        r"(?P<heading>Current (?:session|week(?: \([^\n)]*\))?))"
        r"|(?P<stop>^[ \t]*(?:Usage credits\b|What's contributing to your usage\?))",
        text,
        re.MULTILINE,
    ))
    latest = {}
    for i, marker in enumerate(markers):
        if marker.lastgroup != "heading":
            continue
        end = markers[i + 1].start() if i + 1 < len(markers) else len(text)
        part = text[marker.end():end]
        owner = marker.group("heading")
        if owner in latest:
            return acct
        values = list(re.finditer(r"(\d{1,3})\s*%\s*used", part))
        if len(values) != 1:
            return acct
        value = values[0]
        window = {"name": owner, "remaining_percent": max(0, 100 - int(value.group(1)))}
        reset = screen_reset(part[value.end():])
        if reset:
            window["reset_text"] = reset
        latest[owner] = window
    if any(name not in latest for name in ("Current session", "Current week (all models)")):
        return acct
    acct["windows"] = list(latest.values())
    acct["status"] = "ok"
    acct["fetched_at"] = now_local().isoformat(timespec="seconds")
    acct["error"] = None
    return acct


def run_claude_pty(argv, account_id, label):
    """Claude Code を PTY で起動し、/usage の画面から利用枠を読み取る。"""
    proc, fd = start_pty_process(argv, WORKDIR, PTY_ROWS, PTY_COLS)
    output = bytearray()
    pending = b""
    answered = {}
    sent = False
    sent_at = None
    sent_offset = 0
    trust_blocked = False
    screen = TerminalScreen(rows=PTY_ROWS, cols=PTY_COLS)
    response = None
    parsed = None
    exit_reason = "overall_timeout"
    clock = time.monotonic
    start = clock()
    last_change = start
    try:
        while clock() - start < TIMEOUT:
            r, _, _ = select.select([fd], [], [], 0.25)
            if r:
                try:
                    chunk = os.read(fd, 65536)
                except OSError:
                    exit_reason = "pty_read_error"
                    break
                if not chunk:
                    exit_reason = "pty_eof"
                    break
                output.extend(chunk)
                last_change = clock()
                if response is None:
                    screen.feed(chunk)
                else:
                    response.feed(chunk)
                if b"I trust this folder" in output:
                    trust_blocked = True
                    raise PtyError("claude_trust_confirmation_required")
                pending = answer_queries(fd, pending + chunk, answered)
            now = clock()
            if not sent:
                if now - last_change < 0.4:
                    continue
                startup = ANSI_RE.sub("", output.decode("utf-8", errors="replace"))
                if (
                    "[Screen Reader Mode: on " not in startup
                    or not re.search(r"^[ \t]*\$[ \t]*$", startup, re.MULTILINE)
                ):
                    continue
                sent_offset = len(output)
                try:
                    os.write(fd, b"/usage\r")
                except OSError:
                    exit_reason = "pty_write_error"
                    break
                response = TerminalScreen(rows=PTY_ROWS, cols=PTY_COLS)
                response.clone_cursor_from(screen)
                startup_plan = screen_plan(startup, "claude")
                sent = True
                sent_at = now
                continue
            if r:
                parsed = (
                    parse_claude_screen(response.text(), account_id, label, fallback_plan=startup_plan)
                    if response.decoded() else None
                )
            # モデル別枠の見出しは必須枠より遅れて描かれるため、送信後10秒は観察を続ける。
            if (
                parsed and parsed["status"] == "ok"
                and now - sent_at >= 10.0
                and now - last_change >= 1.0
            ):
                exit_reason = "success"
                break
            if now - sent_at >= 45:
                exit_reason = "usage_timeout"
                break
    finally:
        try:
            if not trust_blocked and sent:
                try:
                    os.write(fd, b"/exit\r")
                except OSError:
                    pass
            stop_process(proc, pty_fd=fd, grace=0.2)
        finally:
            os.close(fd)
    if not (parsed and parsed["status"] == "ok") or exit_reason == "overall_timeout":
        extra = (
            f" decoded={response.decoded()} unsupported={sorted(response.unsupported_controls)}"
            if response is not None else ""
        )
        log(f"{account_id}: exit_reason={exit_reason} usage_sent={sent}"
            f" text_len={len(output) - sent_offset}{extra}")
        raise PtyError("claude_usage_unconfirmed" if sent else "claude_not_ready")
    # モデル別枠の描画を待ち終えた時点を取得時刻とする。
    parsed["fetched_at"] = now_local().isoformat(timespec="seconds")
    return parsed


def fetch_claude(account_id="claude-code", label="Claude Code", cli="claude"):
    """Claude Code の利用枠を --safe-mode で取得する。"""
    argv = [resolve_cli(cli), "--ax-screen-reader", "--safe-mode"]
    try:
        try:
            return run_claude_pty(argv, account_id, label)
        except PtyError as exc:
            if str(exc) not in ("claude_not_ready", "claude_usage_unconfirmed"):
                raise
            log(f"{account_id}: retrying once")
            return run_claude_pty(argv, account_id, label)
    except (PtyError, OSError) as exc:
        acct = blank_account(account_id, label, provider="claude")
        acct["error"] = str(exc) if isinstance(exc, PtyError) else "io_error"
        log(f"{account_id}: error={acct['error']}")
        return acct


# GitHub Copilot PTY

def strip_jsonc(source):
    """文字列リテラルを保ったまま JSONC のコメントと末尾カンマを除去する。"""
    json_str = r'"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"'
    no_comments = re.sub(
        json_str + r"|//[^\r\n]*|/\*[\s\S]*?\*/",
        lambda m: m[0] if m[0].startswith('"') else " ",
        source,
    )
    return re.sub(
        json_str + r"|,(?=\s*[}\]])",
        lambda m: m[0] if m[0].startswith('"') else "",
        no_comments,
    )


def copilot_usage_workdir(configured_workdir=None):
    """Copilot CLI の trustedFolders に含まれる既存ディレクトリを返す。"""
    target = configured_workdir or COPILOT_WORKDIR
    if target is not None:
        target = os.path.realpath(os.path.expanduser(str(target)))
        if not os.path.isdir(target):
            raise PtyError("copilot_repo_unavailable")
    config_home = os.path.expanduser(os.environ.get("COPILOT_HOME") or "~/.copilot")
    if not os.path.isabs(config_home):
        raise PtyError("copilot_repo_trust_unconfirmed")
    try:
        with open(os.path.join(config_home, "config.json"), encoding="utf-8") as fh:
            data = json.loads(strip_jsonc(fh.read(65536)))
        folders = data.get("trustedFolders") if isinstance(data, dict) else None
        if not isinstance(folders, list) or not all(isinstance(p, str) for p in folders):
            raise ValueError
    except (OSError, ValueError, TypeError):
        raise PtyError("copilot_repo_trust_unconfirmed") from None

    if target is not None:
        trusted = any(
            os.path.isabs(p)
            and os.path.commonpath([os.path.realpath(p), target]) == os.path.realpath(p)
            for p in folders
        )
        if not trusted:
            raise PtyError("copilot_repo_trust_unconfirmed")
        return target
    for p in folders:
        if os.path.isabs(p):
            resolved = os.path.realpath(p)
            if os.path.isdir(resolved):
                return resolved
    raise PtyError("copilot_repo_unavailable")


def parse_copilot_screen(text, account_id="copilot", label="GitHub Copilot", fallback_plan=None):
    """Plan と明示された AI Credits をセクション単位で抽出し、Context を除外する。"""
    acct = blank_account(account_id, label, provider="copilot")
    acct["plan"] = screen_plan(text, "copilot") or fallback_plan
    body = "\n".join(line.strip(" \t│┃") for line in str(text).splitlines())
    windows = []
    plan_matches = list(re.finditer(
        r"^Plan[^\n%]{0,60}?(?<![\d.,])(\d{1,3}(?:\.\d+)?)\s*%\s*used\b", body, re.I | re.M
    ))
    headings = [(m.start(), "Plan") for m in plan_matches]
    for m in re.finditer(
        r"^(?:Plan(?:\s*\(AI\s+Credits\))?|AI\s+Credits|AIC)\s*:?\s*$"
        r"|^(?:AI\s+Credits|AIC)[ \t]*(?:used[ \t]*)?[:：][^\n]*"
        r"|^(?:AI\s+Credits|AIC)(?=[ \t]*(?:used[ \t]*)?\d)"
        r"|^(?:Context|Session|Weekly|Model)\b[^\n]*",
        body,
        re.I | re.M,
    ):
        raw = m.group(0)
        name = (
            "Plan" if raw.lower().startswith("plan")
            else "AI Credits" if re.match(r"AI\s+Credits|AIC", raw, re.I)
            else "other"
        )
        headings.append((m.start(), name))
    headings = sorted(set(headings))
    linked_plan = {
        p for p, name in headings
        if name == "Plan" and re.match(r"Plan\s*\(AI\s+Credits\)", body[p:], re.I)
    }

    def section(pos):
        """明示見出しの範囲だけを同じ枠の入力として扱う。"""
        preceding = [(p, n) for p, n in headings if p <= pos]
        start, owner = preceding[-1] if preceding else (0, "AI Credits")
        end = next((p for p, _ in headings if p > pos), len(body))
        return owner, start, end

    if plan_matches:
        match = plan_matches[-1]
        used = float(match.group(1))
        if 0 <= used <= 100:
            _, _, end = section(match.start())
            window = {"name": "Plan", "remaining_percent": 100 - used}
            reset = screen_reset(body[match.end():end])
            if reset:
                window["reset_text"] = reset
            windows.append(window)

    num = r"[\d,]+(?:\.\d+)?"
    unit_re = r"AI\s+Credits|AIC"
    patterns = (
        rf"(?P<used>{num})\s*(?:/|of)\s*(?P<total>{num})\s*(?:used\s*)?(?P<unit>{unit_re})\b",
        rf"(?P<unit>{unit_re})\s*(?:used)?\s*[:：]?\s*(?P<used>{num})\s*(?:/|of)\s*(?P<total>{num})",
    )
    matches = sorted(
        (m for pat in patterns for m in re.finditer(pat, body, re.I)),
        key=lambda m: (m.start(), m.end()),
    )
    if matches:
        match = matches[-1]
        owner, start, end = section(match.start())
        previous = [(p, name) for p, name in headings if p < start]
        if owner == "AI Credits" and previous and previous[-1][0] in linked_plan:
            owner = "Plan"
        if owner != "other":
            item = credit_amounts(
                "AI Credits",
                match.group("used"),
                match.group("total"),
                " ".join(match.group("unit").split()),
            )
            if item is not None:
                reset = screen_reset(body[start:end])
                if reset:
                    item["reset_text"] = reset
                item["applies_to"] = owner
                acct["credits"] = [item]
                if owner == "Plan" and windows:
                    if reset and not windows[0].get("reset_text"):
                        windows[0]["reset_text"] = reset
                elif item["remaining_percent"] is not None:
                    win = {"name": owner, "remaining_percent": item["remaining_percent"]}
                    if reset:
                        win["reset_text"] = reset
                    windows.append(win)
    if not windows and not acct["credits"]:
        acct["error"] = "parse_failed"
        return acct
    acct["windows"] = windows
    acct["status"] = "ok"
    acct["fetched_at"] = now_local().isoformat(timespec="seconds")
    return acct


def copilot_new_details(response, before, account_id, label, startup_plan):
    """送信前の画面と同じ行を除き、/usage の詳細が揃ったか判定する。"""
    if not response.decoded():
        return None
    def signature(line):
        """数字と空白の違いを無視して行を比較する鍵を作る。"""
        return re.sub(r"\d+(?:[.,]\d+)*", "#", " ".join(line.split()))

    old = Counter(signature(line) for line in before.splitlines())
    lines = []
    for line in reversed(response.text().splitlines()):
        key = signature(line)
        if old[key]:
            old[key] -= 1
        else:
            lines.append(line)
    parsed = parse_copilot_screen(
        "\n".join(reversed(lines)), account_id, label, fallback_plan=startup_plan
    )
    detailed = bool(parsed["credits"] or any(w.get("reset_text") for w in parsed["windows"]))
    return parsed if parsed["status"] == "ok" and detailed else None


def copilot_status_fallback(text, account_id, label):
    """/usage が取れない場合のみ、状態行「Plan: 使用量/総量 (N% used)」から補う。"""
    matches = re.findall(r"Plan:\s*([\d,]+)\s*/\s*([\d,]+)\s*\((\d+(?:\.\d+)?)%\s*used\)", text)
    if not matches:
        return None
    used_s, total_s, pct = matches[-1]
    try:
        used, total = int(used_s.replace(",", "")), int(total_s.replace(",", ""))
    except ValueError:
        return None
    # 表示の割合は端数を丸めるため、数量との差は1ポイントまで許す。
    if total <= 0 or used > total or float(pct) > 100 or abs(used / total * 100 - float(pct)) > 1:
        return None
    return parse_copilot_screen(f"Plan {pct}% used\n{used_s} / {total_s} AIC", account_id, label)


def run_copilot_pty(argv, workdir, account_id, label):
    """Copilot CLI を PTY で起動し、/usage の応答から利用枠を読み取る。"""
    env = dict(os.environ)
    env.update({
        "COPILOT_AUTO_UPDATE": "false",
        "COPILOT_DISABLE_DESKTOP_NOTIFICATIONS": "1",
        "COPILOT_DISABLE_LOGIN_SHELL_ENV": "true",
        "COPILOT_MASCOT_BLINK": "0",
        "COPILOT_PLUGIN_DIR_ONLY": "true",
        "COPILOT_TELEMETRY_DISABLED": "true",
        "USE_TGREP": "false",
    })
    proc, fd = start_pty_process(argv, workdir, COPILOT_PTY_ROWS, COPILOT_PTY_COLS, env=env)
    pending = b""
    answered = {}
    sent = False
    sent_at = None
    before = ""
    startup_plan = None
    screen = TerminalScreen(rows=COPILOT_PTY_ROWS, cols=COPILOT_PTY_COLS)
    response = None
    confirmed = None
    exit_reason = "overall_timeout"
    clock = time.monotonic
    start = clock()
    last_change = start
    try:
        while clock() - start < TIMEOUT:
            r, _, _ = select.select([fd], [], [], 0.25)
            if r:
                try:
                    chunk = os.read(fd, 65536)
                except OSError:
                    exit_reason = "pty_read_error"
                    break
                if not chunk:
                    exit_reason = "pty_eof"
                    break
                last_change = clock()
                screen.feed(chunk)
                if response is not None:
                    response.feed(chunk)
                pending = answer_queries(fd, pending + chunk, answered)
            now = clock()
            if not sent:
                if now - last_change >= 0.4 and screen.copilot_ready():
                    try:
                        os.write(fd, b"/usage\r")
                    except OSError:
                        exit_reason = "pty_write_error"
                        break
                    before = screen.text()
                    startup_plan = screen_plan(before, "copilot")
                    response = TerminalScreen(rows=COPILOT_PTY_ROWS, cols=COPILOT_PTY_COLS)
                    response.clone_cursor_from(screen)
                    sent = True
                    sent_at = now
                continue
            if r:
                parsed = copilot_new_details(response, before, account_id, label, startup_plan)
                confirmed = parsed if (parsed and screen.copilot_ready()) else None
            if confirmed and now - last_change >= 1.0:
                exit_reason = "success"
                break
            if now - sent_at >= 45:
                exit_reason = "usage_timeout"
                break
    finally:
        try:
            if sent and screen.copilot_ready():
                try:
                    os.write(fd, b"/exit\r")
                except OSError:
                    pass
            stop_process(proc, pty_fd=fd, grace=0.2)
        finally:
            os.close(fd)
    if sent and confirmed is None:
        latest = screen.text() if screen.decoded() else ""
        confirmed = (
            copilot_status_fallback(latest, account_id, label)
            or copilot_status_fallback(before, account_id, label)
        )
    if not sent:
        log(f"{account_id}: exit_reason={exit_reason} waiting={screen.copilot_waiting()}")
        raise PtyError("copilot_not_ready")
    if confirmed is None:
        log(f"{account_id}: exit_reason={exit_reason} usage_unconfirmed")
        raise PtyError("copilot_usage_unconfirmed")
    return confirmed


def fetch_copilot(account_id="copilot", label="GitHub Copilot", cli="copilot",
                  workdir=None, use_login_shell=False):
    """GitHub Copilot CLI の利用枠を不要な読み込みを抑えて取得する。"""
    if not isinstance(cli, str) or not re.fullmatch(r"[A-Za-z0-9._/@+-]+", cli):
        acct = blank_account(account_id, label, provider="copilot")
        acct["error"] = "cli_missing"
        return acct
    flags = [
        "--screen-reader",
        "--no-auto-update",
        "--disable-builtin-mcps",
        "--no-custom-instructions",
        "--log-level",
        "none",
    ]
    argv = (
        ["zsh", "-ic", f"exec {cli} {' '.join(flags)}"]
        if use_login_shell
        else [resolve_cli(cli), *flags]
    )
    try:
        resolved_workdir = copilot_usage_workdir(workdir)
        try:
            return run_copilot_pty(argv, resolved_workdir, account_id, label)
        except PtyError:
            log(f"{account_id}: retrying once")
            return run_copilot_pty(argv, resolved_workdir, account_id, label)
    except (PtyError, OSError) as exc:
        acct = blank_account(account_id, label, provider="copilot")
        acct["error"] = str(exc) if isinstance(exc, PtyError) else "io_error"
        log(f"{account_id}: error={acct['error']}")
        return acct


# Antigravity CLI

def parse_antigravity_timestamp(value):
    """タイムゾーン付きのリセット時刻をローカル時刻のdatetimeへ変換する。"""
    normalized = re.sub(
        r"\.(\d+)(?=Z|[+-]\d\d:\d\d$)",
        lambda m: "." + m[1][:6].ljust(6, "0"),
        value,
    )
    stamp = datetime.fromisoformat(normalized.replace("Z", "+00:00"))
    if stamp.tzinfo is None:
        raise ValueError("missing timezone")
    return stamp.astimezone()


def parse_antigravity_windows(payload, observed_at, exclude_bucket_prefixes=()):
    """agy usage --json の利用枠 JSON から表示用の枠一覧を作る。"""
    command = payload.get("command") if isinstance(payload, dict) else None
    data = command.get("data") if isinstance(command, dict) else None
    groups = data.get("groups") if isinstance(data, dict) else None
    if not isinstance(groups, list):
        return []
    excluded = tuple(str(p) for p in (exclude_bucket_prefixes or ()) if p)
    windows = []
    seen = set()
    for group in groups:
        buckets = group.get("buckets") if isinstance(group, dict) else None
        if not isinstance(buckets, list):
            continue
        for value in buckets:
            if not isinstance(value, dict):
                continue
            bucket_id = value.get("id")
            if (
                not isinstance(bucket_id, str)
                or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", bucket_id)
                or bucket_id in seen
            ):
                continue
            if excluded and bucket_id.startswith(excluded):
                continue
            disabled = value.get("disabled", False)
            if type(disabled) is not bool:
                continue
            if disabled:
                seen.add(bucket_id)
                windows.append({"name": bucket_id, "disabled": True})
                continue
            win = {"name": bucket_id}
            frac = value.get("remaining_fraction")
            amt = value.get("remaining_amount")
            if type(frac) in (int, float) and math.isfinite(frac) and 0 <= frac <= 1:
                win["remaining_percent"] = round(frac * 100.0, 2)
            elif type(amt) in (int, float) and math.isfinite(amt) and amt >= 0:
                win["remaining_amount"] = amt
            else:
                continue
            reset_time = value.get("reset_time")
            reset_secs = value.get("reset_in_seconds")
            try:
                if isinstance(reset_time, str) and reset_time:
                    win["resets_at"] = parse_antigravity_timestamp(reset_time).isoformat(timespec="seconds")
                elif type(reset_secs) in (int, float) and math.isfinite(reset_secs) and reset_secs >= 0:
                    win["resets_at"] = (observed_at + timedelta(seconds=reset_secs)).astimezone().isoformat(timespec="seconds")
            except (OverflowError, ValueError):
                pass
            seen.add(bucket_id)
            windows.append(win)
    return windows


def run_antigravity_usage(agy):
    """公式 agy usage --json で利用枠 JSON を取得する。"""
    try:
        proc = subprocess.Popen(
            [agy, "usage", "--json"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            start_new_session=True,
        )
    except OSError:
        return None, "io_error"
    with proc:
        try:
            output, _ = proc.communicate(timeout=AGY_TIMEOUT)
        except subprocess.TimeoutExpired:
            # agy が起動した MCP サーバーなどの子プロセスも残さない。
            stop_process(proc)
            return None, "timeout"
    if proc.returncode != 0:
        return None, "antigravity_quota_unconfirmed"
    try:
        payload = json.loads(output)
    except ValueError:
        return None, "parse_failed"
    if not isinstance(payload, dict) or payload.get("status") != "SUCCESS":
        return None, "antigravity_quota_unconfirmed"
    return payload, None


def fetch_antigravity(account_id="antigravity", label="Antigravity CLI", cli="agy",
                      exclude_bucket_prefixes=()):
    """公式 Antigravity CLI の usage サブコマンドで利用枠を収集する。"""
    acct = blank_account(account_id, label, provider="antigravity")
    agy = shutil.which(cli, path=augmented_path())
    if not agy:
        acct["error"] = "cli_missing"
        return acct
    payload, err = run_antigravity_usage(agy)
    if err in ("timeout", "antigravity_quota_unconfirmed"):
        log(f"{account_id}: retrying once")
        payload, err = run_antigravity_usage(agy)
    if err:
        acct["error"] = err
        log(f"{account_id}: error={err}")
        return acct
    observed_at = datetime.now(timezone.utc)
    windows = parse_antigravity_windows(payload, observed_at, exclude_bucket_prefixes=exclude_bucket_prefixes)
    # 設定で全枠を除外した場合は、取得失敗ではなく表示する枠のない成功として返す。
    if not windows and not parse_antigravity_windows(payload, observed_at):
        acct["error"] = "parse_failed"
        return acct
    acct["status"] = "ok"
    acct["fetched_at"] = observed_at.astimezone().isoformat(timespec="seconds")
    acct["windows"] = windows
    return acct


# Orca 管理の Antigravity アカウント

def orca_ms_to_iso(value):
    """Orca のミリ秒時刻をローカル時刻の ISO 8601 文字列へ変換する。"""
    if type(value) not in (int, float) or not math.isfinite(value) or value <= 0:
        return None
    try:
        return datetime.fromtimestamp(value / 1000.0).astimezone().isoformat(timespec="seconds")
    except (OverflowError, OSError, ValueError):
        return None


def orca_antigravity_bucket_id(bucket):
    """Orca の利用枠表記を agy 側のバケット名（gemini-5h 等）へ正規化する。"""
    raw_id = str(bucket.get("id") or "").strip()
    if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", raw_id):
        return raw_id
    group = str(bucket.get("group") or "").strip().lower()
    name = str(bucket.get("name") or "").strip().lower()
    window_name = str(bucket.get("windowName") or "").strip().lower()
    window_mins = bucket.get("windowMinutes")
    prefix = "gemini" if ("gemini" in group or (not group and "gemini" in name)) else "3p"
    if window_mins == 300 or "five hour" in name or "five hour" in window_name:
        suffix = "5h"
    elif window_mins == 10080 or "weekly" in name or "weekly" in window_name:
        suffix = "weekly"
    elif type(window_mins) in (int, float) and math.isfinite(window_mins) and window_mins > 0:
        suffix = f"{int(window_mins)}m"
    else:
        suffix = re.sub(r"[^a-z0-9]+", "-", (window_name or name)).strip("-") or "quota"
    return f"{prefix}-{suffix}"


def parse_orca_antigravity_windows(rate_limits, exclude_bucket_prefixes=()):
    """Orca の利用枠から表示用の枠一覧を作る。"""
    excluded = tuple(str(p) for p in (exclude_bucket_prefixes or ()) if p)
    raw_buckets = rate_limits.get("buckets")
    candidates = []
    if isinstance(raw_buckets, list) and raw_buckets:
        for bucket in raw_buckets:
            if isinstance(bucket, dict):
                candidates.append((orca_antigravity_bucket_id(bucket), bucket))
    else:
        for key, bucket_id in (("session", "gemini-5h"), ("weekly", "gemini-weekly")):
            slot = rate_limits.get(key)
            if isinstance(slot, dict):
                candidates.append((bucket_id, slot))

    windows = []
    seen = set()
    for bucket_id, entry in candidates:
        if bucket_id in seen:
            continue
        if excluded and bucket_id.startswith(excluded):
            continue
        used = entry.get("usedPercent")
        if type(used) not in (int, float) or not math.isfinite(used) or not (0 <= used <= 100):
            continue
        win = {
            "name": bucket_id,
            "remaining_percent": round(100.0 - used, 2),
        }
        resets_at = orca_ms_to_iso(entry.get("resetsAt"))
        if resets_at:
            win["resets_at"] = resets_at
        seen.add(bucket_id)
        windows.append(win)

    order = {"gemini-5h": 0, "gemini-weekly": 1, "3p-5h": 2, "3p-weekly": 3}
    windows.sort(key=lambda w: (order.get(w["name"], 99), w["name"]))
    return windows


def run_orca_account_list(cli="orca"):
    """起動中の Orca から管理アカウント一覧と利用枠 JSON を読み取る。"""
    orca_bin = shutil.which(cli, path=augmented_path())
    if not orca_bin:
        return None, "cli_missing"
    try:
        proc = subprocess.run(
            [orca_bin, "account", "list", "--json"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=ORCA_TIMEOUT,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return None, "timeout"
    except OSError:
        return None, "io_error"
    if proc.returncode != 0:
        combined = f"{proc.stderr}\n{proc.stdout}".lower()
        if "runtime_unavailable" in combined or "not running" in combined:
            return None, "orca_unavailable"
        if "runtime_access_denied" in combined:
            return None, "orca_access_denied"
        return None, "orca_error"
    try:
        data = json.loads(proc.stdout)
    except ValueError:
        return None, "parse_failed"
    if not isinstance(data, dict) or data.get("ok") is not True or not isinstance(data.get("result"), dict):
        return None, "parse_failed"
    return data["result"], None


def fetch_antigravity_orca(account_id, label, orca_account, cli="orca",
                           exclude_bucket_prefixes=(), orca_cache=None):
    """Orca の管理アカウント一覧から、指定アカウントの Antigravity 利用枠を取り出す。"""
    acct = blank_account(account_id, label, provider="antigravity")
    if orca_cache is not None:
        lock, cache = orca_cache
        with lock:
            if cli not in cache:
                cache[cli] = run_orca_account_list(cli)
            result, err = cache[cli]
    else:
        result, err = run_orca_account_list(cli)

    if err:
        acct["error"] = err
        log(f"{account_id}: error={err}")
        return acct

    target = str(orca_account).strip()
    target_lower = target.lower()
    rate_limits_root = result.get("rateLimits") if isinstance(result.get("rateLimits"), dict) else {}
    entries = rate_limits_root.get("antigravityAccounts")
    ag_root = result.get("antigravity") if isinstance(result.get("antigravity"), dict) else {}
    registered = ag_root.get("accounts") if isinstance(ag_root.get("accounts"), list) else None
    matched = None
    if isinstance(entries, list):
        entries = [entry for entry in entries if isinstance(entry, dict)]
        matched = next((e for e in entries if str(e.get("accountId") or "").strip() == target), None)
        if matched is None:
            # 利用枠一覧は登録一覧と別に取得されるため、メールは登録一覧で ID に解決してから利用枠を引く。
            if registered is not None:
                ids = [
                    str(item.get("id") or "").strip() for item in registered
                    if isinstance(item, dict) and target_lower
                    and str(item.get("email") or "").strip().lower() == target_lower
                ]
            else:
                ids = [
                    str(e.get("accountId") or "").strip() for e in entries
                    if target_lower and str(e.get("email") or "").strip().lower() == target_lower
                ]
            # 同じメールアドレスが複数の組織にある場合は、別アカウントの残量を表示しないよう ID の指定を求める。
            if len(ids) > 1:
                acct["error"] = "orca_account_ambiguous"
                log(f"{account_id}: error={acct['error']}")
                return acct
            if ids:
                matched = next((e for e in entries if str(e.get("accountId") or "").strip() == ids[0]), None)

    if matched is None:
        known = any(
            isinstance(item, dict) and (
                str(item.get("id") or "").strip() == target
                or str(item.get("email") or "").strip().lower() == target_lower
            )
            for item in registered or []
        )
        acct["error"] = "rate_limits_unavailable" if known else "account_not_found"
        log(f"{account_id}: error={acct['error']}")
        return acct

    rate_limits = matched.get("rateLimits")
    if not isinstance(rate_limits, dict) or rate_limits.get("status") != "ok":
        status = rate_limits.get("status") if isinstance(rate_limits, dict) else None
        acct["error"] = f"orca_status:{status}" if isinstance(status, str) and status else "rate_limits_unavailable"
        log(f"{account_id}: error={acct['error']}")
        return acct

    windows = parse_orca_antigravity_windows(rate_limits, exclude_bucket_prefixes=exclude_bucket_prefixes)
    # 設定で全枠を除外した場合は、取得失敗ではなく表示する枠のない成功として返す。
    if not windows and not parse_orca_antigravity_windows(rate_limits):
        acct["error"] = "parse_failed"
        return acct

    acct["status"] = "ok"
    acct["fetched_at"] = orca_ms_to_iso(rate_limits.get("updatedAt")) or now_local().isoformat(timespec="seconds")
    acct["windows"] = windows
    return acct


# 定期収集

def fetch_account(spec, orca_cache=None):
    """設定の provider に応じた取得処理を呼び、例外も失敗状態のアカウント項目にして返す。"""
    account_id = spec["id"]
    label = spec["label"]
    provider = spec["provider"]
    short_label = spec["short_label"]
    try:
        if provider == "codex":
            result = fetch_codex(
                account_id,
                label,
                cli=spec.get("command") or "codex",
                codex_home=spec.get("codex_home"),
                use_login_shell=bool(spec.get("use_login_shell", False)),
                exclude_limit_ids=spec.get("exclude_limit_ids") or (),
            )
        elif provider == "claude":
            result = fetch_claude(account_id, label, cli=spec.get("command") or "claude")
        elif provider == "copilot":
            result = fetch_copilot(
                account_id,
                label,
                cli=spec.get("command") or "copilot",
                workdir=spec.get("workdir"),
                use_login_shell=bool(spec.get("use_login_shell", False)),
            )
        elif provider == "antigravity":
            orca_account = spec.get("orca_account")
            if orca_account:
                result = fetch_antigravity_orca(
                    account_id,
                    label,
                    orca_account,
                    cli=spec.get("command") or "orca",
                    exclude_bucket_prefixes=spec.get("exclude_bucket_prefixes") or (),
                    orca_cache=orca_cache,
                )
            else:
                result = fetch_antigravity(
                    account_id,
                    label,
                    cli=spec.get("command") or "agy",
                    exclude_bucket_prefixes=spec.get("exclude_bucket_prefixes") or (),
                )
        else:
            raise ValueError(f"unsupported provider: {provider}")
    except Exception as exc:
        result = blank_account(account_id, label, provider=provider, short_label=short_label)
        result["error"] = f"exception:{type(exc).__name__}"
    result["provider"] = provider
    result["short_label"] = short_label
    return result


def notify_widget():
    """AI Usageアプリが存在すれば、ウィジェット表示をバックグラウンドで再読み込みする。"""
    if not os.path.isfile(WIDGET_APP_EXEC):
        return
    try:
        subprocess.run(
            [WIDGET_APP_EXEC, "--reload-widget"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired):
        pass


def main(argv=None):
    """設定ファイルで指定されたアカウントを並列収集して保存し、単独取得の結果は標準出力へ返す。"""
    pre_parser = argparse.ArgumentParser(add_help=False)
    pre_parser.add_argument("--config")
    pre_args, _ = pre_parser.parse_known_args(argv)
    configured_accounts = load_config(pre_args.config)
    all_ids = [spec["id"] for spec in configured_accounts]

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", help="設定ファイル（config.json）のパス")
    parser.add_argument("--account", choices=all_ids)
    parser.add_argument("--stdout", action="store_true")
    parser.add_argument(
        "--wait",
        action="store_true",
        help="進行中の収集があれば完了を待ち、直近の結果があれば再実行を省く",
    )
    args = parser.parse_args(argv)
    if bool(args.account) != args.stdout:
        parser.error("--account and --stdout must be used together")

    os.environ["PATH"] = augmented_path()
    os.makedirs(DATA_DIR, exist_ok=True)
    if args.stdout:
        spec = next(s for s in configured_accounts if s["id"] == args.account)
        acct = fetch_account(spec)
        print(json.dumps(acct, ensure_ascii=False))
        return 0 if acct["status"] == "ok" else 1

    os.makedirs(LOCK_DIR, exist_ok=True)
    with open(os.path.join(LOCK_DIR, "batch.lock"), "a+b") as batch_lock:
        waited = False
        try:
            fcntl.flock(batch_lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if not args.wait:
                log("batch: already_running")
                return 0
            waited = True
            fcntl.flock(batch_lock.fileno(), fcntl.LOCK_EX)
        if waited and os.path.isfile(OUT_PATH):
            try:
                if time.time() - os.path.getmtime(OUT_PATH) < 15:
                    notify_widget()
                    return 0
            except OSError:
                pass

        results = {}
        if configured_accounts:
            orca_cache = (threading.Lock(), {})
            with ThreadPoolExecutor(max_workers=len(configured_accounts)) as pool:
                futures = [pool.submit(fetch_account, spec, orca_cache) for spec in configured_accounts]
                for future in as_completed(futures):
                    acct = future.result()
                    results[acct["id"]] = acct
                    log(f"{acct['id']}: status={acct['status']} error={acct['error']}")

        accounts = [results[spec["id"]] for spec in configured_accounts]
        payload = {
            "generated_at": now_local().isoformat(timespec="seconds"),
            "accounts": accounts,
        }
        write_json(OUT_PATH, payload)
        log(f"wrote {OUT_PATH}")
        trim_log()
    notify_widget()
    return 0


if __name__ == "__main__":
    sys.exit(main())
