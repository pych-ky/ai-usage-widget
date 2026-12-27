#!/usr/bin/env python3
"""公式CLIから設定ファイルで指定したアカウントの利用枠を収集し、ai-usage.json へ保存する。"""

import argparse
import codecs
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime
import fcntl
import functools
import json
import os
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import termios
import threading
import time
import unicodedata

DATA_DIR = os.path.expanduser(
    os.environ.get("AI_USAGE_DATA_DIR") or "~/Library/Application Support/ai-usage-widget"
)
OUT_PATH = os.path.join(DATA_DIR, "ai-usage.json")
LOG_PATH = os.path.join(DATA_DIR, "collector.log")
LOCK_DIR = os.path.join(DATA_DIR, "locks")
WORKDIR = os.path.join(DATA_DIR, "workdir")
WIDGET_APP_EXEC = "/Applications/AI Usage.app/Contents/MacOS/AIUsage"

TIMEOUT = 90       # RPC読取り・PTY観察の上限秒数
AGY_TIMEOUT = 30   # Antigravity CLI から利用枠を取得する上限秒数
ORCA_TIMEOUT = 30  # Orca CLI からアカウント利用枠を取得する上限秒数
LOG_MAX_BYTES = 512 * 1024
LOG_KEEP_BYTES = 256 * 1024
PTY_ROWS, PTY_COLS = 120, 220

# launchd の PATH に CLI 配置先が含まれないため補う。
EXTRA_PATH_DIRS = [
    os.path.expanduser("~/.local/bin"),
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/Applications/Orca.app/Contents/Resources/bin",
]

# 収集側が強制終了されても PTY の切断で CLI へ SIGHUP が届くよう、PTY を制御端末にしてから CLI を起動する。
CTTY_EXEC = "import fcntl, os, sys, termios; fcntl.ioctl(0, termios.TIOCSCTTY, 0); os.execvp(sys.argv[1], sys.argv[1:])"

ESCAPE_RE = re.compile(
    r"\x1b(?:\[(?P<params>[0-?]*)(?P<intermediate>[ -/]*)(?P<final>[@-~])"
    r"|\](?P<osc>.*?)(?:\x07|\x1b\\)|[P_].*?\x1b\\|[()].|(?P<kind>[^\[\]P_()]))",
    re.S,
)

# 対話 CLI の初期描画を止めないため、端末照会へ最小限の応答を返す。
QUERY_PATTERNS = [
    (re.compile(rb"\x1b\[\?(\d+)\$p"), b"\x1b[?\\1;2$y"),
    (re.compile(rb"\x1b\[6n"), b"\x1b[1;1R"),
    (re.compile(rb"\x1b\[0?c"), b"\x1b[?62;22c"),
    (re.compile(rb"\x1b\[\?u"), b"\x1b[?0u"),
    (re.compile(rb"\x1b\[>q"), b"\x1bP>|xterm-256color\x1b\\\\"),
]

CLAUDE_PLAN_RE = re.compile(
    r"·\s*((?:Claude\s+)?(?:Free|Pro|Max(?:\s+(?:5x|20x))?|Team|Enterprise))(?:\s+account)?\s*$", re.M
)
CLAUDE_HEADING_RE = re.compile(r"^[ \t]*Current (?:session|week)\b", re.M)
CLAUDE_WINDOW_RE = re.compile(
    r"^[ \t]*(Current (?:session|week(?: \([^\n)]*\))?))[^\n]*\n"
    r"\s*(\d{1,3})\s*%\s*used[^\n]*(?:\n\s*(Resets?\b[^\n·•]*))?",
    re.M,
)

COPILOT_PLAN_RE = re.compile(r"^[ \t│┃]*Plan\b[^\n%]{0,60}?(?<![\d.,])(\d{1,3}(?:\.\d+)?)\s*%\s*used\b", re.I | re.M)
# Plan と AI Credits 以外の枠は、見出しから次の見出しまでを読み飛ばす。
COPILOT_OTHER_RE = re.compile(
    r"^[ \t│┃]*(?:Context|Session|Weekly|Model)\b.*?(?=^[ \t│┃]*(?:Plan|AI Credits|AIC)\b|\Z)", re.I | re.M | re.S
)
COPILOT_CREDITS_RE = re.compile(r"([\d,]+(?:\.\d+)?)\s*/\s*([\d,]+(?:\.\d+)?)\s*(AI Credits|AIC)\b", re.I)
# Enter で同意や登録が進む画面には /usage を送らない。
COPILOT_BLOCKERS = (
    "remember screen reader mode",
    "sign up for copilot free",
    "setting up your account...",
    "sign in to github",
    "authentication required",
)


class FetchError(RuntimeError):
    """取得失敗の理由コードを保持する。"""


def iso_time(timestamp=None):
    """UNIX 時刻（省略時は現在）を、ローカルタイムゾーンの ISO 8601 文字列で返す。"""
    return datetime.fromtimestamp(time.time() if timestamp is None else timestamp).astimezone().isoformat(timespec="seconds")


def log(msg):
    """収集ログへ時刻付きで追記する。"""
    with open(LOG_PATH, "a", encoding="utf-8") as fh:
        fh.write(f"[{iso_time()}] {msg}\n")


def trim_log():
    """収集ログが上限を超えたら、末尾の履歴を行単位で残して切り詰める。"""
    if os.path.getsize(LOG_PATH) <= LOG_MAX_BYTES:
        return
    with open(LOG_PATH, "rb+") as fh:
        fh.seek(-LOG_KEEP_BYTES, os.SEEK_END)
        fh.readline()
        data = fh.read()
        fh.seek(0)
        fh.write(data)
        fh.truncate()


def load_config(path):
    """設定ファイルを読み込み、設定全体と有効なアカウント一覧を返す。"""
    with open(path, encoding="utf-8") as fh:
        config = json.load(fh)
    accounts = []
    for entry in config["accounts"]:
        if entry.get("enabled") is False:
            continue
        label = entry.get("label") or entry["id"]
        accounts.append({**entry, "label": label, "short_label": entry.get("short_label") or label})
        if entry["provider"] not in FETCHERS:
            raise ValueError(f"unsupported provider for {entry['id']}: {entry['provider']!r}")
    if len({spec["id"] for spec in accounts}) != len(accounts):
        raise ValueError("duplicate account id")
    return config, accounts


# プロセス・PTY 制御

def stop_process(proc):
    """専用プロセスグループへ SIGTERM、3秒後も残れば SIGKILL を送り、子プロセスを回収する。"""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            proc.poll()
            try:
                os.killpg(proc.pid, sig)
                sig = 0  # 2回目以降は残っているかだけを調べる
            except ProcessLookupError:
                return
            except PermissionError:
                pass  # macOS は回収前のプロセスだけのグループに EPERM を返す
            time.sleep(0.05)


def start_pty_process(argv, workdir, env):
    """スレッド安全な openpty + Popen で専用 PTY 上に CLI を起動する。"""
    master_fd, slave_fd = pty.openpty()
    try:
        # CLI が入力を読まなくても書き込みで収集全体が止まらないよう、親側は非ブロッキングで扱う。
        os.set_blocking(master_fd, False)
        fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, struct.pack("HHHH", PTY_ROWS, PTY_COLS, 0, 0))
        proc = subprocess.Popen(
            [sys.executable, "-I", "-c", CTTY_EXEC, *argv],
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            cwd=workdir,
            env={**os.environ, **env},
            start_new_session=True,
        )
    except Exception:
        os.close(master_fd)
        raise
    finally:
        os.close(slave_fd)
    return proc, master_fd


def answer_queries(fd, output):
    """端末照会に応答し、受信途中の照会だけを次回に持ち越す。"""
    for pattern, reply in QUERY_PATTERNS:
        for match in pattern.finditer(output):
            os.write(fd, match.expand(reply))
    partial = re.search(rb"\x1b(?:\[[0-?]*[ -/]*)?\Z", output)
    return partial[0] if partial else b""


class TerminalScreen:
    """消去・カーソル移動を反映し、最新の1画面を復元する。"""

    def __init__(self):
        """空の画面と制御シーケンスの解析状態を用意する。"""
        self.saved = (0, 0)
        self.pending = ""
        self.waiting = False
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.reset()

    def reset(self):
        """画面と表示の設定を初期状態へ戻す。"""
        self.clear()
        self.unsupported = set()
        self.wrap = True
        self.scroll_top, self.scroll_bottom = 0, PTY_ROWS - 1

    def clear(self):
        """画面を空にしてカーソルを左上へ戻す。"""
        self.cells = [[" "] * PTY_COLS for _ in range(PTY_ROWS)]
        self.row = self.col = 0

    def clone_cursor_from(self, other):
        """別の画面からカーソル位置・保存位置・スクロール範囲を写す。"""
        self.row, self.col = other.row, other.col
        self.saved, self.wrap = other.saved, other.wrap
        self.scroll_top, self.scroll_bottom = other.scroll_top, other.scroll_bottom

    def _newline(self):
        """カーソルを次の行へ進め、スクロール範囲の末尾では内容を送る。"""
        if self.row == self.scroll_bottom:
            self.cells.pop(self.scroll_top)
            self.cells.insert(self.scroll_bottom, [" "] * PTY_COLS)
        else:
            self.row = min(PTY_ROWS - 1, self.row + 1)

    def _csi(self, params, intermediate, final):
        """CSIシーケンスを画面へ反映し、文字の配置を変える未対応の制御を記録する。"""
        if intermediate or params[:1] in ("?", ">", "=", "<"):
            if params[:1] == "?" and final in "hl":
                for mode in params[1:].split(";"):
                    if mode == "7":
                        self.wrap = final == "h"
                    elif mode in ("47", "1047", "1049"):
                        self.clear()
            return
        if final in "clmnqt":
            return
        if not re.fullmatch(r"[\d;]*", params) or final not in "ABCDEFGHJKdfrsu":
            self.unsupported.add(f"CSI_{params}{final}")
            return
        first, second = ([int(value or 0) for value in params.split(";")] + [0])[:2]
        n = first or 1
        if final == "r":
            bottom = (second or PTY_ROWS) - 1
            if n - 1 < bottom < PTY_ROWS:
                self.scroll_top, self.scroll_bottom = n - 1, bottom
                self.row = self.col = 0
        elif final in "ABEF":
            self.row = max(0, min(PTY_ROWS - 1, self.row + (n if final in "BE" else -n)))
            if final in "EF":
                self.col = 0
        elif final in "CD":
            self.col = max(0, min(PTY_COLS - 1, self.col + (n if final == "C" else -n)))
        elif final in "Hf":
            self.row = min(PTY_ROWS - 1, n - 1)
            self.col = min(PTY_COLS, second or 1) - 1
        elif final == "G":
            self.col = min(PTY_COLS, n) - 1
        elif final == "d":
            self.row = min(PTY_ROWS, n) - 1
        elif final in "JK":
            # 0 はカーソル以降、1 はカーソルまで、それ以外は全体を消す。
            start = 0 if first else self.col
            end = min(PTY_COLS, self.col + 1) if first == 1 else PTY_COLS
            self.cells[self.row][start:end] = [" "] * (end - start)
            if final == "J":
                for row in range(0 if first else self.row + 1, self.row if first == 1 else PTY_ROWS):
                    self.cells[row] = [" "] * PTY_COLS
        elif final == "s":
            self.saved = self.row, self.col
        else:
            self.row, self.col = self.saved

    def _escape(self, kind):
        """カーソルの保存・復元、初期化、行送りの ESC シーケンスを反映する。"""
        if kind == "7":
            self.saved = self.row, self.col
        elif kind == "8":
            self.row, self.col = self.saved
        elif kind == "c":
            self.reset()
        elif kind in "DE":
            if kind == "E":
                self.col = 0
            self._newline()
        elif kind == "M":
            if self.row == self.scroll_top:
                self.cells.pop(self.scroll_bottom)
                self.cells.insert(self.scroll_top, [" "] * PTY_COLS)
            else:
                self.row = max(0, self.row - 1)

    def _put(self, char):
        """1文字をカーソル位置へ書き、改行などの制御文字は位置へ反映する。"""
        if char == "\r":
            self.col = 0
        elif char == "\n":
            self._newline()
        elif char == "\b":
            self.col = max(0, self.col - 1)
        elif char == "\t":
            self.col = min(PTY_COLS - 1, (self.col // 8 + 1) * 8)
        elif char >= " " and char != "\x7f" and not unicodedata.combining(char):
            width = 2 if unicodedata.east_asian_width(char) in "WF" else 1
            if self.col + width > PTY_COLS:
                if self.wrap:
                    self.col = 0
                    self._newline()
                else:
                    self.col = PTY_COLS - width
            self.cells[self.row][self.col] = char
            if width == 2:
                self.cells[self.row][self.col + 1] = ""
            self.col = min(PTY_COLS if self.wrap else PTY_COLS - 1, self.col + width)

    def feed(self, data):
        """受信したバイト列を解読して画面へ反映する。"""
        text = self.pending + self.decoder.decode(data)
        i = 0
        while i < len(text):
            if text[i] != "\x1b":
                self._put(text[i])
                i += 1
                continue
            match = ESCAPE_RE.match(text, i)
            if not match:
                break
            if match["final"]:
                self._csi(match["params"], match["intermediate"], match["final"])
            elif match["kind"]:
                self._escape(match["kind"])
            elif (match["osc"] or "").startswith("7501;state="):
                # Copilot が知らせる作業中・質問中の状態。
                self.waiting = not match["osc"].startswith(("7501;state=idle", "7501;state=done"))
            i = match.end()
        self.pending = text[i:]

    def text(self):
        """現在の画面を行末の空白を除いた文字列で返す。"""
        return "\n".join("".join(row).rstrip() for row in self.cells).rstrip()

    def decoded(self):
        """画面の文字や制御シーケンスをすべて解読できたか判定する。"""
        return not (self.pending or self.decoder.getstate()[0] or self.unsupported)


def run_usage_command(spec, argv, workdir, ready, parse, env=None, min_wait=0):
    """CLI を PTY で起動して /usage を送り、parse が返した利用枠を画面の更新が止まってから返す。"""
    proc, fd = start_pty_process(argv, workdir, env or {})
    screen = TerminalScreen()
    response = usage = sent_at = None
    startup = ""
    pending = b""
    reason = "timeout"
    started = changed = time.monotonic()
    try:
        while time.monotonic() - started < TIMEOUT:
            received = select.select([fd], [], [], 0.25)[0]
            if received:
                chunk = os.read(fd, 65536)
                if not chunk:
                    reason = "pty_closed"
                    break
                changed = time.monotonic()
                (response or screen).feed(chunk)
                pending = answer_queries(fd, pending + chunk)
            now = time.monotonic()
            if response is None:
                if now - changed >= 0.4 and screen.decoded() and not screen.waiting and ready(screen.text()):
                    startup = screen.text()
                    os.write(fd, b"/usage\r")
                    response = TerminalScreen()
                    response.clone_cursor_from(screen)
                    sent_at = now
                continue
            if received:
                usage = parse(response.text(), startup) if response.decoded() else None
            if usage and now - sent_at >= min_wait and now - changed >= 1:
                break
            if now - sent_at >= 45:
                break
    except OSError:
        reason = "pty_closed"
    finally:
        # 端末を先に閉じ、読まれない出力で CLI の終了が止まらないようにする。
        os.close(fd)
        stop_process(proc)
    if not usage:
        unsupported = sorted((response or screen).unsupported)
        log(f"{spec['id']}: {reason} usage_sent={response is not None} unsupported={unsupported}")
        raise FetchError(f"{spec['provider']}_{'usage_unconfirmed' if response else 'not_ready'}")
    return usage


# Codex RPC

def fetch_codex(spec, config):
    """Codex CLI の app-server へ読み取り専用 RPC を送り残量を取得する。"""
    # 親環境からの予期しない CODEX_HOME 継承を避け、設定された場合だけ明示指定する。
    env = {k: v for k, v in os.environ.items() if k != "CODEX_HOME"}
    if spec.get("codex_home"):
        env["CODEX_HOME"] = os.path.expanduser(spec["codex_home"])
    command = f"{spec.get('command') or 'codex'} app-server --listen stdio://"
    proc = subprocess.Popen(
        ["zsh", "-ic", command] if spec.get("use_login_shell") else command.split(),
        bufsize=0,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
        env=env,
    )
    deadline = time.monotonic() + TIMEOUT
    pending = b""

    def send(message):
        """読み取り専用RPCのJSONを送る。"""
        proc.stdin.write((json.dumps(message) + "\n").encode())

    def call(request_id, method, params):
        """RPC を送り、期限内に届いた同じ ID の応答から結果を返す。"""
        nonlocal pending
        send({"id": request_id, "method": method, "params": params})
        while True:
            # 改行のない出力のまま CLI が止まっても期限で終えるよう、届いた分だけを読む。
            while b"\n" not in pending:
                remaining = deadline - time.monotonic()
                if remaining <= 0 or not select.select([proc.stdout], [], [], remaining)[0]:
                    raise TimeoutError
                chunk = proc.stdout.read(65536)
                if not chunk:
                    raise EOFError
                pending += chunk
                if len(pending) > 1024 * 1024:
                    raise FetchError("parse_failed")
            line, pending = pending.split(b"\n", 1)
            try:
                message = json.loads(line)
            except ValueError:
                continue  # ログインシェルの起動時の出力
            if isinstance(message, dict) and message.get("id") == request_id:
                if "error" in message:
                    raise FetchError("rpc_error")
                return message["result"]

    try:
        call(1, "initialize", {
            "clientInfo": {"name": "usage-check", "version": "1.0"},
            "capabilities": {"experimentalApi": False},
        })
        send({"method": "initialized", "params": {}})
        result = call(2, "account/rateLimits/read", {"supportsLunaReserve": False, "excludeResetCreditDetails": True})
    finally:
        proc.stdin.close()
        stop_process(proc)
        proc.stdout.close()
    return parse_codex_limits(result["rateLimitsByLimitId"], spec.get("exclude_limit_ids") or [])


def parse_codex_limits(limits, excluded):
    """除外指定に当たらない利用枠から、プランと表示用の枠一覧を作る。"""
    plan = None
    windows = []
    hidden = False
    for limit_id, limit in limits.items():
        if any(item in limit_id for item in excluded):
            hidden = hidden or bool(limit.get("primary") or limit.get("secondary"))
            continue
        plan = plan or limit.get("planType")
        for slot in ("primary", "secondary"):
            observed = limit.get(slot)
            if not observed:
                continue
            window = {
                "name": f"{limit.get('limitName') or limit_id}/{slot}",
                "remaining_percent": min(100, max(0, 100 - observed["usedPercent"])),
            }
            if observed.get("windowDurationMins"):
                window["duration_mins"] = observed["windowDurationMins"]
            if observed.get("resetsAt"):
                window["resets_at"] = iso_time(observed["resetsAt"])
            windows.append(window)
    # 設定で全枠を除外した場合は、取得失敗ではなく表示する枠のない成功として返す。
    if not windows and not hidden:
        raise FetchError("parse_failed")
    return {"plan": plan, "windows": windows}


# Claude Code PTY

def claude_ready(text):
    """Claude Code の画面が入力を受け付けられる状態か判定する。"""
    if "I trust this folder" in text:
        raise FetchError("claude_trust_confirmation_required")
    return "[Screen Reader Mode: on " in text and re.search(r"^[ \t]*\$$", text, re.M)


def parse_claude_screen(text, startup):
    """必須2枠と表示されたモデル別週次枠を抽出し、必須枠が揃うまでは None を返す。"""
    windows = {}
    for name, used, reset in CLAUDE_WINDOW_RE.findall(text):
        windows[name] = {"name": name, "remaining_percent": max(0, 100 - int(used))}
        if reset:
            windows[name]["reset_text"] = reset.strip()
    if not {"Current session", "Current week (all models)"} <= windows.keys():
        return None
    # 更新中の表示と、割合がまだ描かれていない見出しがある間は待つ。
    if "Refreshing" in text or len(CLAUDE_HEADING_RE.findall(text)) != len(windows):
        return None
    plan = CLAUDE_PLAN_RE.search(startup)
    return {"plan": plan and plan[1], "windows": list(windows.values())}


def fetch_claude(spec, config):
    """Claude Code の利用枠を --safe-mode で取得する。"""
    os.makedirs(WORKDIR, exist_ok=True)
    # モデル別枠の見出しは必須枠より遅れて描かれるため、送信後10秒は観察を続ける。
    return run_usage_command(
        spec, ["claude", "--ax-screen-reader", "--safe-mode"], WORKDIR, claude_ready, parse_claude_screen, min_wait=10
    )


# GitHub Copilot PTY

def copilot_workdir(configured):
    """設定した作業フォルダか、Copilot CLI の trustedFolders にある最初の既存フォルダを返す。"""
    config_path = os.path.expanduser("~/.copilot/config.json")
    folders = []
    if configured:
        folders = [os.path.expanduser(configured)]
    elif os.path.exists(config_path):
        with open(config_path, encoding="utf-8") as fh:
            folders = json.loads(re.sub(r"^\s*//.*$", "", fh.read(), flags=re.M)).get("trustedFolders", [])
    for folder in folders:
        if os.path.isdir(folder):
            return folder
    raise FetchError("copilot_repo_unavailable")


def copilot_ready(text):
    """Copilot の画面が入力を受け付けられる状態か判定する。"""
    text = " ".join(text.casefold().split())
    if "confirm folder trust" in text:
        raise FetchError("copilot_repo_trust_unconfirmed")
    return "start of prompt indicator" in text and not any(phrase in text for phrase in COPILOT_BLOCKERS)


def parse_copilot_screen(text, startup):
    """/usage の Plan 欄の割合と AI Credits の数量を抽出し、詳細が揃うまでは None を返す。"""
    text = COPILOT_OTHER_RE.sub("", text)
    percents = COPILOT_PLAN_RE.findall(text)
    amounts = COPILOT_CREDITS_RE.findall(text)
    # 残り日数より、日時が分かる表示を優先する。
    resets = sorted(re.findall(r"\bresets? (?:in|on) [^\n·•]+", text, re.I), key=lambda item: " on " in item)
    if not amounts and not (percents and resets):
        return None
    reset = {"reset_text": resets[-1].strip()} if resets else {}
    credits = []
    remaining = None
    if amounts:
        used, total = (value.replace(",", "") for value in amounts[-1][:2])
        remaining = max(0.0, 100 - float(used) / float(total) * 100) if float(total) else None
        credits.append({
            "name": "AI Credits",
            "used": used,
            "total": total,
            "unit": amounts[-1][2],
            "remaining_percent": remaining,
            "state": "zero_total" if remaining is None else "observed",
            **reset,
            "applies_to": "Plan",
        })
    percent = max(0.0, 100 - float(percents[-1])) if percents else remaining
    windows = [{"name": "Plan", "remaining_percent": percent, **reset}] if percent is not None else []
    return {"windows": windows, "credits": credits}


def fetch_copilot(spec, config):
    """GitHub Copilot CLI の利用枠を不要な読み込みを抑えて取得する。"""
    argv = [
        "copilot",
        "--screen-reader",
        "--no-auto-update",
        "--disable-builtin-mcps",
        "--no-custom-instructions",
        "--log-level",
        "none",
    ]
    env = {
        "COPILOT_AUTO_UPDATE": "false",
        "COPILOT_DISABLE_DESKTOP_NOTIFICATIONS": "1",
        "COPILOT_DISABLE_LOGIN_SHELL_ENV": "true",
        "COPILOT_MASCOT_BLINK": "0",
        "COPILOT_PLUGIN_DIR_ONLY": "true",
        "COPILOT_TELEMETRY_DISABLED": "true",
        "USE_TGREP": "false",
    }
    workdir = copilot_workdir(config.get("copilot_workdir"))
    return run_usage_command(spec, argv, workdir, copilot_ready, parse_copilot_screen, env)


# Antigravity

def fetch_antigravity(spec, config):
    """公式 Antigravity CLI か、設定された Orca の管理アカウントから利用枠を取得する。"""
    excluded = tuple(spec.get("exclude_bucket_prefixes") or ())
    if spec.get("orca_account"):
        usage = fetch_orca_antigravity(spec["orca_account"], excluded)
    else:
        usage = fetch_agy(excluded)
    usage["windows"].sort(key=lambda window: (not window["name"].startswith("gemini-"), window["name"]))
    return usage


def fetch_agy(excluded):
    """agy usage --json から利用枠を取り出す。"""
    with subprocess.Popen(
        ["agy", "usage", "--json"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        start_new_session=True,
    ) as proc:
        try:
            output = proc.communicate(timeout=AGY_TIMEOUT)[0]
        finally:
            # agy が起動した MCP サーバーなどの子プロセスも残さない。
            stop_process(proc)
    if proc.returncode != 0:
        raise FetchError("antigravity_quota_unconfirmed")
    payload = json.loads(output)
    if payload["status"] != "SUCCESS":
        raise FetchError("antigravity_quota_unconfirmed")
    buckets = [bucket for group in payload["command"]["data"]["groups"] for bucket in group["buckets"]]
    windows = []
    for bucket in buckets:
        fraction, amount = bucket.get("remaining_fraction"), bucket.get("remaining_amount")
        window = {"name": bucket["id"]}
        if bucket.get("disabled"):
            window["disabled"] = True
        elif fraction is not None and 0 <= fraction <= 1:
            window["remaining_percent"] = round(fraction * 100, 2)
        elif amount is not None and amount >= 0:
            window["remaining_amount"] = amount
        else:
            continue
        if bucket.get("reset_time"):
            # /usr/bin/python3 の fromisoformat は Z と桁数の多い小数秒を読めない。
            reset = re.sub(r"\.\d+", "", bucket["reset_time"]).replace("Z", "+00:00")
            window["resets_at"] = iso_time(datetime.fromisoformat(reset).timestamp())
        windows.append(window)
    if not windows:
        raise FetchError("parse_failed")
    return {"windows": [window for window in windows if not window["name"].startswith(excluded)]}


@functools.lru_cache
def orca_accounts():
    """起動中の Orca から管理アカウント一覧と利用枠 JSON を読み取る。"""
    proc = subprocess.run(
        ["orca", "account", "list", "--json"],
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=ORCA_TIMEOUT,
    )
    if proc.returncode != 0:
        output = f"{proc.stderr}\n{proc.stdout}".lower()
        if "runtime_unavailable" in output or "not running" in output:
            raise FetchError("orca_unavailable")
        raise FetchError("orca_access_denied" if "runtime_access_denied" in output else "orca_error")
    return json.loads(proc.stdout)["result"]


ORCA_LOCK = threading.Lock()
ORCA_FAILURES = []


def fetch_orca_antigravity(orca_account, excluded):
    """Orca の管理アカウント一覧から、ID かメールアドレスで指定したアカウントの利用枠を取り出す。"""
    # 応答しない Orca をアカウントの数だけ待たないよう、一覧の取得は全アカウントで合わせて2回までにする。
    with ORCA_LOCK:
        if len(ORCA_FAILURES) == 2:
            raise ORCA_FAILURES[-1]
        try:
            result = orca_accounts()
        except Exception as exc:
            ORCA_FAILURES.append(exc)
            raise
    # 利用枠一覧は登録一覧と別に取得されるため、メールは登録一覧で ID に解決してから利用枠を引く。
    ids = [
        account["id"] for account in result["antigravity"]["accounts"]
        if orca_account.lower() in (account["id"].lower(), account["email"].lower())
    ]
    if not ids:
        raise FetchError("account_not_found")
    # 同じメールアドレスが複数の組織にある場合は、別アカウントの残量を表示しないよう ID の指定を求める。
    if len(ids) > 1:
        raise FetchError("orca_account_ambiguous")
    entries = {entry["accountId"]: entry["rateLimits"] for entry in result["rateLimits"]["antigravityAccounts"]}
    limits = entries.get(ids[0])
    if not limits:
        raise FetchError("rate_limits_unavailable")
    if limits["status"] != "ok":
        raise FetchError(f"orca_status:{limits['status']}")
    if not limits["buckets"]:
        raise FetchError("parse_failed")
    windows = []
    for bucket in limits["buckets"]:
        if bucket["id"].startswith(excluded):
            continue
        window = {"name": bucket["id"], "remaining_percent": round(100.0 - bucket["usedPercent"], 2)}
        if bucket["resetsAt"]:
            window["resets_at"] = iso_time(bucket["resetsAt"] / 1000)
        windows.append(window)
    return {"windows": windows, "fetched_at": iso_time(limits["updatedAt"] / 1000)}


# 定期収集

FETCHERS = {
    "claude": fetch_claude,
    "codex": fetch_codex,
    "copilot": fetch_copilot,
    "antigravity": fetch_antigravity,
}


def error_code(exc):
    """例外を、ウィジェットが説明文へ変換する失敗理由コードにする。"""
    if isinstance(exc, FetchError):
        return str(exc)
    if isinstance(exc, FileNotFoundError):
        return "cli_missing"
    if isinstance(exc, (TimeoutError, subprocess.TimeoutExpired)):
        return "timeout"
    return "io_error" if isinstance(exc, (OSError, EOFError)) else "parse_failed"


def fetch_account(spec, config):
    """1アカウントの利用枠を取得し、失敗したら1回だけやり直して、結果か失敗理由を返す。"""
    account = {
        "id": spec["id"],
        "provider": spec["provider"],
        "label": spec["label"],
        "short_label": spec["short_label"],
        "plan": None,
        "status": "failed",
        "fetched_at": None,
        "windows": [],
        "credits": [],
        "error": None,
    }
    for _ in range(2):
        try:
            usage = FETCHERS[spec["provider"]](spec, config)
        except Exception as exc:
            account["error"] = error_code(exc)
            log(f"{spec['id']}: {exc!r}")
        else:
            return {**account, "status": "ok", "fetched_at": iso_time(), "error": None, **usage}
    return account


def notify_widget(config):
    """AI Usageアプリが存在すれば、ウィジェット表示をバックグラウンドで再読み込みする。"""
    app_exec = os.path.expanduser(config.get("widget_app_exec") or WIDGET_APP_EXEC)
    try:
        subprocess.run([app_exec, "--reload-widget"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        pass


def main():
    """設定ファイルで指定されたアカウントを並列収集して保存し、単独取得の結果は標準出力へ返す。"""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", default=os.path.join(DATA_DIR, "config.json"), help="設定ファイル（config.json）のパス")
    parser.add_argument("--account", help="単独で取得するアカウントの ID（--stdout と併用）")
    parser.add_argument("--stdout", action="store_true")
    parser.add_argument(
        "--wait",
        action="store_true",
        help="進行中の収集があれば完了を待ち、直近の結果があれば再実行を省く",
    )
    args = parser.parse_args()
    if bool(args.account) != args.stdout:
        parser.error("--account and --stdout must be used together")

    config, accounts = load_config(args.config)
    os.environ["PATH"] = os.pathsep.join([os.environ.get("PATH", ""), *EXTRA_PATH_DIRS])
    os.makedirs(LOCK_DIR, exist_ok=True)
    if args.stdout:
        spec = next((spec for spec in accounts if spec["id"] == args.account), None)
        if spec is None:
            parser.error(f"unknown account: {args.account}")
        account = fetch_account(spec, config)
        print(json.dumps(account, ensure_ascii=False))
        return 0 if account["status"] == "ok" else 1

    with open(os.path.join(LOCK_DIR, "batch.lock"), "a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if not args.wait:
                log("batch: already_running")
                return 0
            fcntl.flock(lock, fcntl.LOCK_EX)
            if os.path.exists(OUT_PATH) and time.time() - os.path.getmtime(OUT_PATH) < 15:
                notify_widget(config)
                return 0

        with ThreadPoolExecutor(max_workers=max(1, len(accounts))) as pool:
            results = list(pool.map(lambda spec: fetch_account(spec, config), accounts))
        for account in results:
            log(f"{account['id']}: status={account['status']} error={account['error']}")
        # ウィジェットが書きかけのファイルを読まないよう、書き終えてから置き換える。
        with open(f"{OUT_PATH}.tmp", "w", encoding="utf-8") as fh:
            json.dump({"generated_at": iso_time(), "accounts": results}, fh, ensure_ascii=False, indent=2)
        os.replace(f"{OUT_PATH}.tmp", OUT_PATH)
        log(f"wrote {OUT_PATH}")
        trim_log()
    notify_widget(config)
    return 0


if __name__ == "__main__":
    sys.exit(main())
