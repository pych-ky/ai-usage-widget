#!/usr/bin/env python3
"""公式CLIから設定ファイルで指定したアカウントの利用枠を収集し、JSONへ保存する。"""

import argparse
import codecs
from collections import Counter
from concurrent.futures import ThreadPoolExecutor, as_completed
import errno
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
import tempfile
import termios
import time
import unicodedata
from datetime import datetime, timezone, timedelta
from decimal import Decimal, InvalidOperation

COLLECTOR_VERSION = 41
DEFAULT_DATA_DIR = os.path.expanduser("~/Library/Application Support/ai-usage-widget")
DEFAULT_WIDGET_APP_EXEC = "/Applications/AI Usage.app/Contents/MacOS/AIUsage"
DATA_DIR = DEFAULT_DATA_DIR
OUT_PATH = os.path.join(DATA_DIR, "ai-usage.json")
ANTIGRAVITY_QUOTA_PATH = os.path.join(DATA_DIR, "antigravity-quota.json")
LOG_PATH = os.path.join(DATA_DIR, "collector.log")
HEARTBEAT_PATH = os.path.join(DATA_DIR, "heartbeat.json")
LOCK_DIR = os.path.join(DATA_DIR, "locks")
WORKDIR = os.path.join(DATA_DIR, "workdir")
WIDGET_APP_EXEC = DEFAULT_WIDGET_APP_EXEC
COPILOT_WORKDIR = None
TIMEOUT = 90  # RPC読取り・PTY観察の待機秒数
AGY_TIMEOUT = 30  # Antigravity CLI起動時のstatusline更新待機秒数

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
        "exclude_bucket_prefixes": [],
        "enabled": True,
    },
]

# launchdのPATHにCLIの配置先が含まれないため補う。
EXTRA_PATH_DIRS = [
    os.path.expanduser("~/.local/bin"),
    "/opt/homebrew/bin",
    "/usr/local/bin",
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
    """設定ファイルを読み込み、データ保存先と対象アカウント一覧を初期化する。"""
    global DATA_DIR, OUT_PATH, ANTIGRAVITY_QUOTA_PATH, LOG_PATH, HEARTBEAT_PATH
    global LOCK_DIR, WORKDIR, WIDGET_APP_EXEC, COPILOT_WORKDIR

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
    ANTIGRAVITY_QUOTA_PATH = os.path.join(DATA_DIR, "antigravity-quota.json")
    LOG_PATH = os.path.join(DATA_DIR, "collector.log")
    HEARTBEAT_PATH = os.path.join(DATA_DIR, "heartbeat.json")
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
        label = entry.get("label") or account_id
        short_label = entry.get("short_label") or label
        normalized = dict(entry)
        normalized["id"] = account_id
        normalized["provider"] = provider
        normalized["label"] = str(label)
        normalized["short_label"] = str(short_label)
        accounts.append(normalized)

    return resolved_config if os.path.isfile(resolved_config) else None, accounts


def log(msg):
    """収集ログへ時刻付きで追記する。"""
    line = f"[{now_local().isoformat(timespec='seconds')}] {msg}"
    try:
        os.makedirs(DATA_DIR, exist_ok=True)
        with open(LOG_PATH, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


def write_json(path, payload):
    """JSONを一時ファイルに書き終えてから保存先を置き換える。"""
    os.makedirs(os.path.dirname(path), exist_ok=True)
    tmp = f"{path}.{os.getpid()}.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False, indent=2)
    os.replace(tmp, path)


def write_heartbeat(started_at, done_ids, status, total=0):
    """結果JSONの更新と別に、収集の開始時刻・進捗・完了状態を記録する。"""
    hb = {
        "collector_version": COLLECTOR_VERSION,
        "started_at": started_at,
        "updated_at": now_local().isoformat(timespec="seconds"),
        "status": status,
        "total": total,
        "completed": list(done_ids),
    }
    try:
        write_json(HEARTBEAT_PATH, hb)
    except OSError:
        pass


def blank(account_id, label, provider=None, short_label=None):
    """アカウントの未取得結果を作る。"""
    item = {
        "id": account_id,
        "label": label,
        "plan": None,
        "status": "failed",
        "fetched_at": now_local().isoformat(timespec="seconds"),
        "windows": [],
        "credits": [],
        "metadata": {"plan": "not_observed", "credits": "not_observed",
                     "resets": "not_observed"},
        "details_complete": False,
        "error": None,
    }
    if provider:
        item["provider"] = provider
    if short_label:
        item["short_label"] = short_label
    return item


def metadata_status(acct, plan, credits, resets):
    """入力での確認状態を記録し、提供側の未表示とは区別する。"""
    acct["metadata"] = {"plan": plan, "credits": credits, "resets": resets}
    acct["details_complete"] = (acct["status"] == "ok"
                                and all(v == "observed" for v in acct["metadata"].values()))


def reset_status(windows, missing="not_observed"):
    """取得した枠のリセット情報が揃っているかを返す。"""
    found = sum(bool(w.get("resets_at") or w.get("reset_text")) for w in windows)
    return "observed" if windows and found == len(windows) else "partial" if found else missing


def screen_plan(text, account_id):
    """明示されたプラン欄と既知の起動見出しだけを受け付ける。"""
    if account_id == "claude-code":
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
            if re.search(r"\d(?:\.\d+)?\s*%\s*used\b", value, re.I):
                continue
            match = re.fullmatch(r"(" + names + r")(?:\s+(?:account|plan))?", value, re.I)
            explicit = (match.group(1), "observed") if match else (None, "unsupported_format")
        if re.search(r"\b(?:upgrade|switch|choose|try|available)\b", line, re.I):
            continue
        match = re.search(r"(?:^|[·|])\s*(" + branded + r")(?:\s+account)?\s*$", line, re.I)
        if not match and account_id == "claude-code":
            match = re.search(rf"(?:^|[·|])\s*({paid_tiers})\s+account\s*$", line, re.I)
        if match:
            banner = (match.group(1), "observed")
    return explicit or banner or getattr(text, "startup_plans", {}).get(
        account_id, (None, "not_observed"))


class UsageText(str):
    """本文と、起動画面から許可したプラン項目だけを渡す。"""

    def __new__(cls, body, startup_plans):
        """本文に起動画面のプラン項目を添えて生成する。"""
        value = super().__new__(cls, body)
        value.startup_plans = startup_plans
        return value


def credit_amounts(name, used, total, unit):
    """表示された数量を保持し、総枠0を欠落や枠なしに変換しない。"""
    try:
        used = Decimal(used.replace(",", ""))
        total = Decimal(total.replace(",", ""))
    except InvalidOperation:
        return None
    if not used.is_finite() or not total.is_finite() or used < 0 or total < 0:
        return None
    percent = None if total == 0 else float(max(Decimal(0), (total - used) / total * 100))
    return {"name": name, "used": format(used, "f"), "total": format(total, "f"),
            "unit": unit, "remaining_percent": percent,
            "state": "zero_total" if total == 0 else "observed"}


def screen_reset(text):
    """対象セクション内のリセット表示を位置制限なしで抽出する。"""
    matches = list(re.finditer(r"\bResets?\b[ \t]*(?:[:：][ \t]*)?[^\s:：][^\n]*", text, re.I))
    return matches[-1].group(0).strip() if matches else None


class CleanupError(RuntimeError):
    """取得専用プロセスの終了を確認できなかったことを示す。"""

    def __init__(self, code, **diagnostics):
        """既存のエラー値と、終了確認の限定した診断項目を保持する。"""
        super().__init__(code)
        self.diagnostics = diagnostics
        self.confirmation_diagnostics = None


def owned_group_gone(pid):
    """直子を回収した後に、元のプロセスグループが消滅したか確認する。"""
    try:
        os.killpg(pid, 0)
    except ProcessLookupError:
        return True
    except OSError as exc:
        raise CleanupError(
            "cleanup_unconfirmed", stage="probe_group", syscall="killpg",
            signal=0, errno=exc.errno, child_reaped=True) from exc
    return False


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
    credits = []
    credit_states = []
    for limit_id, entry in entries:
        if not isinstance(entry, dict):
            continue
        identifiers = (limit_id, entry.get("limitId"))
        if excluded and any(
                ex in re.sub(r"[^a-z0-9]", "", str(value).lower())
                for value in identifiers if value is not None
                for ex in excluded):
            continue
        if plan is None and isinstance(entry.get("planType"), str):
            plan = entry["planType"]
        identity = entry.get("limitName") or entry.get("limitId") or limit_id
        if "credits" not in entry:
            credit_states.append("not_returned")
        elif entry["credits"] is None:
            credit_states.append("null")
        else:
            value = entry["credits"]
            if (not isinstance(value, dict)
                    or not isinstance(value.get("hasCredits"), bool)
                    or not isinstance(value.get("unlimited"), bool)
                    or ("balance" in value and value["balance"] is not None
                        and not isinstance(value["balance"], str))):
                credit_states.append("unsupported_format")
            else:
                item = {"name": identity or "credits", "has_credits": value["hasCredits"],
                        "unlimited": value["unlimited"]}
                if "balance" in value:
                    item["balance"] = value["balance"]
                credits.append(item)
                credit_states.append("observed")
        for slot in ("primary", "secondary"):
            w = entry.get(slot)
            if not isinstance(w, dict) or w.get("usedPercent") is None:
                continue
            used = w["usedPercent"]
            if (isinstance(used, bool) or not isinstance(used, (int, float))
                    or not math.isfinite(used)):
                return False
            # 公式プロトコルは範囲を保証しないため、公式TUIと同じく0〜100に収める。
            window = {"name": f"{identity}/{slot}" if identity else slot,
                      "remaining_percent": min(100, max(0, 100 - used))}
            duration = w.get("windowDurationMins")
            if (isinstance(duration, (int, float))
                    and not isinstance(duration, bool) and duration > 0):
                window["duration_mins"] = duration
            reset = w.get("resetsAt")
            if reset is not None:
                if isinstance(reset, bool) or not isinstance(reset, (int, float)):
                    return False
                try:
                    window["resets_at"] = datetime.fromtimestamp(
                        reset).astimezone().isoformat(timespec="seconds")
                except (OverflowError, OSError, ValueError):
                    return False
            windows.append(window)
    if not windows and not credits:
        return False
    acct["plan"] = plan
    acct["windows"] = windows
    acct["credits"] = credits
    state = ("observed" if credit_states and all(s == "observed" for s in credit_states)
             else "unsupported_format" if "unsupported_format" in credit_states
             else "partial" if credits else credit_states[0] if credit_states else "not_returned")
    metadata_status(acct, "observed" if plan else "not_returned", state,
                    reset_status(windows, "not_returned"))
    return True


def wait_codex_group(proc, deadline):
    """Popenだけで直子を回収し、回収後に元グループの消滅を確認する。"""
    while True:
        try:
            reaped = proc.poll() is not None
        except OSError as exc:
            raise CleanupError(
                "cleanup_unconfirmed", stage="reap_child", syscall="waitpid",
                signal=None, errno=exc.errno, child_reaped=False) from exc
        if reaped and owned_group_gone(proc.pid):
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        time.sleep(min(0.1, remaining))


def stop_codex_process(proc, seconds=3):
    """専用CodexのEOF終了を待ち、未回収の自作グループだけを停止する。"""
    if proc.pid <= 1 or proc.pid == os.getpgrp():
        raise CleanupError("invalid_owned_group")
    try:
        proc.stdin.close()
    except (BrokenPipeError, OSError):
        pass
    started = time.monotonic()
    deadline = started + 2 * seconds
    if wait_codex_group(proc, min(deadline, started + 0.5)):
        return
    for phase, sig in enumerate((signal.SIGTERM, signal.SIGKILL), start=1):
        if proc.poll() is not None:
            if wait_codex_group(proc, deadline):
                return
            break
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            pass
        except OSError as exc:
            failure = CleanupError(
                "cleanup_unconfirmed", stage="signal_group", syscall="killpg",
                signal=int(sig), errno=exc.errno, child_reaped=False)
            if exc.errno == errno.EPERM and wait_codex_group(proc, deadline):
                return
            raise failure from exc
        if wait_codex_group(proc, min(deadline, started + phase * seconds)):
            return
    raise CleanupError(
        "cleanup_timeout", stage="wait_group", syscall=None, signal=None,
        errno=None, child_reaped=proc.returncode is not None)


def fetch_codex(account_id, label, cli="codex", codex_home=None,
                use_login_shell=False, exclude_limit_ids=()):
    """Codex CLI の app-server へ読み取り専用RPCを送り、残量を抽出する。"""
    acct = blank(account_id, label, provider="codex")
    acct["fetched_at"] = None
    if not isinstance(cli, str) or not re.fullmatch(r"[A-Za-z0-9._/@+-]+", cli):
        acct["error"] = "cli_missing"
        return acct
    # 親環境からの予期しない CODEX_HOME 継承を避け、設定された場合だけ明示指定する。
    env = {k: v for k, v in os.environ.items() if k != "CODEX_HOME"}
    if codex_home:
        env["CODEX_HOME"] = os.path.expanduser(str(codex_home))
    if use_login_shell:
        cmd = ["zsh", "-ic", f"{cli} app-server --listen stdio://"]
    else:
        cmd = [resolve_cli(cli), "app-server", "--listen", "stdio://"]
    try:
        proc = subprocess.Popen(
            cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, start_new_session=True, env=env)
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
            "id": 1, "method": "initialize",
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
                "id": 2, "method": "account/rateLimits/read",
                "params": {
                    "supportsLunaReserve": False,
                    "excludeResetCreditDetails": True,
                },
            })
            resp = read_until(2, deadline)
            received_at = now_local().isoformat(timespec="seconds")
            if "error" in resp:
                acct["error"] = "rpc_error"
            elif not parse_codex_result(acct, resp.get("result"), exclude_limit_ids=exclude_limit_ids):
                acct["error"] = "parse_failed"
            else:
                acct["fetched_at"] = received_at
    except TimeoutError:
        acct["error"] = "timeout"
    except (EOFError, BrokenPipeError, OSError):
        acct["error"] = "io_error"
    except (ValueError, TypeError):
        acct["error"] = "parse_failed"
    finally:
        try:
            stop_codex_process(proc)
        except CleanupError as exc:
            acct["error"] = str(exc)
        finally:
            try:
                proc.stdout.close()
            except OSError:
                pass
    if acct["error"] is None:
        acct["status"] = "ok"
        acct["details_complete"] = all(v == "observed" for v in acct["metadata"].values())
    else:
        acct.update(plan=None, windows=[], credits=[], fetched_at=None)
        metadata_status(acct, "unconfirmed", "unconfirmed", "unconfirmed")
    return acct


# Claude / Copilot PTY

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[A-Za-z]|\x1b\][^\x07]*\x07|\x1b[()][0-9A-B]|\r")


class CleanupState:
    """今回生成した直子のPIDと回収状態を終了処理全体で共有する。"""

    def __init__(self, pid):
        """forkで得た直子のPIDを、元の専用PGIDとして保持する。"""
        self.pid = pid
        self.reaped = False
        self.pty_fd = None


def drain_owned_pty(state):
    """自作PTYから有限量を読み捨て、排出が進んだかを返す。"""
    if state.pty_fd is None:
        return False
    drained = False
    for _ in range(8):
        try:
            if not os.read(state.pty_fd, 8192):
                return drained
            drained = True
        except OSError as exc:
            if exc.errno in (errno.EIO, errno.EAGAIN, errno.EWOULDBLOCK):
                return drained
            raise CleanupError(
                "cleanup_unconfirmed", stage="drain_pty", syscall="read",
                signal=None, errno=exc.errno, child_reaped=state.reaped) from exc
    return drained


def reap_owned_child(state):
    """今回の直子だけを回収し、停止状態やECHILDを終了と誤認しない。"""
    drained = drain_owned_pty(state)
    if state.reaped:
        return drained
    try:
        pid, status = os.waitpid(state.pid, os.WNOHANG)
    except OSError as exc:
        raise CleanupError(
            "cleanup_unconfirmed", stage="reap_child", syscall="waitpid",
            signal=None, errno=exc.errno, child_reaped=state.reaped) from exc
    if pid == state.pid and (os.WIFEXITED(status) or os.WIFSIGNALED(status)):
        state.reaped = True
    return drained


def wait_owned_group(state, deadline):
    """直子回収後にだけ元グループを照会し、両方の完了を確認する。"""
    while True:
        drained = reap_owned_child(state)
        if state.reaped and owned_group_gone(state.pid):
            return True
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return False
        if not drained:
            time.sleep(min(0.1, remaining))


def stop_owned_group(state, seconds=3):
    """今回起動した専用グループだけを終了し、残存・権限エラーを隠さない。"""
    if state.pid <= 1 or state.pid == os.getpgrp():
        raise CleanupError("invalid_owned_group")
    started = time.monotonic()
    deadline = started + 2 * seconds
    for phase, sig in enumerate((signal.SIGTERM, signal.SIGKILL), start=1):
        reap_owned_child(state)
        if state.reaped:
            if wait_owned_group(state, deadline):
                return
            break
        for current in (signal.SIGCONT, sig):
            reap_owned_child(state)
            if state.reaped or time.monotonic() >= deadline:
                break
            try:
                os.killpg(state.pid, current)
            except ProcessLookupError:
                pass
            except OSError as exc:
                failure = CleanupError(
                    "cleanup_unconfirmed", stage="signal_group",
                    syscall="killpg", signal=int(current), errno=exc.errno,
                    child_reaped=state.reaped)
                if exc.errno == errno.EPERM:
                    try:
                        if wait_owned_group(state, deadline):
                            return
                    except CleanupError as confirmation:
                        failure.confirmation_diagnostics = confirmation.diagnostics
                    else:
                        failure.confirmation_diagnostics = dict(
                            stage="wait_group", syscall=None, signal=None,
                            errno=None, child_reaped=state.reaped)
                raise failure from exc
        if wait_owned_group(state, min(deadline, started + phase * seconds)):
            return
    raise CleanupError("cleanup_timeout", stage="wait_group",
                       syscall=None, signal=None, errno=None,
                       child_reaped=state.reaped)


# CLIの初期描画を進めるため、端末照会へ最小限の応答を返す。
QUERY_PATTERNS = [
    # DECRQMの私的モード照会へリセット状態を返す。
    (re.compile(rb"\x1b\[\?(\d+)\$p"),
     lambda m: b"\x1b[?" + m.group(1) + b";2$y"),
    # DECRQMのモード照会へリセット状態を返す。
    (re.compile(rb"\x1b\[(\d+)\$p"),
     lambda m: b"\x1b[" + m.group(1) + b";2$y"),
    # DSRへカーソル位置を返す。
    (re.compile(rb"\x1b\[6n"), lambda m: b"\x1b[1;1R"),
    # 第2DAへ端末識別情報を返す。
    (re.compile(rb"\x1b\[>0?c"), lambda m: b"\x1b[>0;0;0c"),
    # 第1DAへ端末識別情報を返す。
    (re.compile(rb"\x1b\[0?c"), lambda m: b"\x1b[?62;22c"),
    # Kitty keyboard照会へ無効状態を返す。
    (re.compile(rb"\x1b\[\?u"), lambda m: b"\x1b[?0u"),
    # XTVERSIONへDCS形式で端末名を返す。
    (re.compile(rb"\x1b\[>q"),
     lambda m: b"\x1bP>|xterm-256color\x1b\\"),
]


def answer_queries(fd, output, answered):
    """output 中の未応答の端末照会に応答する。answered は (番号, 個数) 辞書。"""
    for i, (pat, make) in enumerate(QUERY_PATTERNS):
        matches = list(pat.finditer(output))
        done = answered.get(i, 0)
        for m in matches[done:]:
            try:
                os.write(fd, make(m))
            except OSError:
                return
        answered[i] = len(matches)


PTY_COLS = 220
PTY_ROWS = 60
COPILOT_PTY_ROWS = 50
COPILOT_PTY_COLS = 140


class PtyAcquisitionError(RuntimeError):
    """終了確認済みでも取得できなかった固定理由を返す。"""


class CopilotScreen:
    """消去・カーソル移動を反映し、古いpromptを現在画面と区別する。"""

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
            if (intermediate == "$" and final == "p") or (
                    not intermediate and final in "cnuq"):
                return
            if (not intermediate and final == "m" and
                    (params == "?4" or re.fullmatch(r">4(?:;[012])?", params))):
                return
            if not intermediate and final in "hl" and params.startswith("?"):
                for mode in params[1:].split(";"):
                    if mode == "7":
                        self.wrap = final == "h"
                    elif mode == "6" and final == "l":
                        self.row = self.col = 0
                    elif mode in ("1", "1034", "25", "12", "2004", "1004",
                                  "1000", "1002", "1003", "1006", "1007", "2026"):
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
            self.row = max(0, min(self.rows - 1,
                                self.row + (n if final in "BE" else -n)))
            if final in "EF":
                self.col = 0
        elif final in "CD":
            self.col = max(0, min(self.cols - 1,
                                self.col + (n if final == "C" else -n)))
        elif final in "Hf":
            self.row = min(self.rows - 1, n - 1)
            self.col = min(self.cols - 1, (values[1] or 1) - 1
                           if len(values) > 1 else 0)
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
            start, end = ((0, self.cols) if values[0] == 2 else
                          (0, min(self.cols, self.col + 1)) if values[0] == 1 else
                          (self.col, self.cols))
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
        if selector in ("0", "1", "2", "8"):
            return
        # CLIの色照会は応答なしでもタイムアウトする。色や残量を捏造しない。
        if re.fullmatch(r"(?:10|11);(?:\?|#[0-9a-fA-F]{6})"
                        r"|4;(?:[0-9]|1[0-5]);\?|11[01];", payload):
            return
        status = re.fullmatch(
            r"7501;state=(idle|working|done|error):app=copilot"
            r"|7501;state=blocked:app=copilot:kind=(permission|question)", payload)
        if status:
            state = status[2] or status[1]
            self.program_waiting = (None if state in ("idle", "done")
                                    else "program_" + state)
            return
        self.supported = False
        self.unsupported_controls.add("OSC_" + selector
                                      if re.fullmatch(r"[0-9]{1,6}", selector)
                                      else "OSC_non_numeric")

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
                    match = re.match(r"\x1b\[([0-?]*)([ -/]*)([@-~])", text[i:])
                    if not match:
                        break
                    self._csi(*match.groups())
                    i += match.end()
                    continue
                if kind in "]P_":
                    terminator = r"\x07|\x1b\\" if kind == "]" else r"\x1b\\"
                    end = re.search(terminator, text[i + 2:])
                    if not end:
                        break
                    payload = text[i + 2:i + 2 + end.start()]
                    if kind == "]":
                        self._osc(payload)
                    elif not (kind == "P" and payload.startswith((">|", "$q"))):
                        self.supported = False
                        self.unsupported_controls.add("ESC_" + kind)
                    i += 2 + end.end()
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
                self.col = min(self.cols if self.wrap else self.cols - 1,
                               self.col + width)
            i += 1
        self.pending = text[i:]

    def text(self):
        """現在の画面を行末の空白を除いた文字列で返す。"""
        return "\n".join("".join(row).rstrip() for row in self.cells).rstrip()

    def waiting(self):
        """認証・信頼確認など入力待ちの理由を返す。"""
        text = " ".join(self.text().casefold().split())
        blockers = (("remember screen reader mode", "screen_reader_confirmation"),
                    ("confirm folder trust", "folder_trust"),
                    ("sign up for copilot free", "free_signup"),
                    ("setting up your account...", "free_activation"),
                    ("sign in to github", "authentication"),
                    ("authentication required", "authentication"))
        return next((reason for value, reason in blockers if value in text),
                    self.program_waiting)

    def decoded(self):
        """画面の文字や制御シーケンスをすべて解読できたか判定する。"""
        return not (self.pending or self.decoder.getstate()[0] or not self.supported)

    def ready(self):
        """プロンプトが表示され、入力待ちの確認画面がないか判定する。"""
        if not self.decoded():
            return False
        return ("start of prompt indicator" in " ".join(self.text().casefold().split())
                and self.waiting() is None)


def copilot_new_details(screen, before, startup_plans):
    """送信前の再描画とPlan割合だけでは完了扱いにしない。"""
    if not screen.decoded():
        return UsageText("", startup_plans), False
    def signature(line):
        """数字と空白の違いを無視して行を比較する鍵を作る。"""
        return re.sub(r"\d+(?:[.,]\d+)*", "#", " ".join(line.split()))

    old = Counter(signature(line) for line in before.splitlines())
    lines = []
    for line in reversed(screen.text().splitlines()):
        key = signature(line)
        if old[key]:
            old[key] -= 1
        else:
            lines.append(line)
    text = UsageText("\n".join(reversed(lines)), startup_plans)
    parsed = parse_copilot_screen(text)
    detailed = bool(parsed["credits"] or any(
        w.get("reset_text") for w in parsed["windows"]))
    return text, parsed["status"] == "ok" and detailed


def copilot_status_fallback(text):
    """画面の状態行「Plan: 使用量/総量 (N% used)」から、/usageの詳細に代える本文を作る。"""
    matches = re.findall(
        r"Plan:\s*([\d,]+)\s*/\s*([\d,]+)\s*\((\d+(?:\.\d+)?)%\s*used\)",
        text)
    if not matches:
        return None
    used_s, total_s, pct = matches[-1]
    try:
        used = int(used_s.replace(",", ""))
        total = int(total_s.replace(",", ""))
    except ValueError:
        return None
    # 表示の割合は端数を丸めるため、数量との差は1ポイントまで許す。
    if (total <= 0 or used > total or float(pct) > 100
            or abs(used / total * 100 - float(pct)) > 1):
        return None
    return UsageText(f"Plan {pct}% used\n{used_s} / {total_s} AIC", {})


def exec_pty_child(argv, workdir, copilot):
    """子PTYの画面サイズと作業ディレクトリを設定してCLIへ置き換える。"""
    try:
        # CLIの描画を止めないよう、子PTYへ画面サイズを設定する。
        fcntl.ioctl(0, termios.TIOCSWINSZ,
                    struct.pack("HHHH", COPILOT_PTY_ROWS if copilot else PTY_ROWS,
                                COPILOT_PTY_COLS if copilot else PTY_COLS, 0, 0))
    except OSError:
        if copilot:
            os._exit(126)
    try:
        os.chdir(workdir)
        if copilot and os.getcwd() != workdir:
            os._exit(127)
    except OSError:
        os._exit(127)
    # execvpが失敗しても呼び出し元へ戻らないよう、子を必ず終了する。
    try:
        os.execvp(argv[0], argv)
    finally:
        os._exit(127)


def run_pty(argv, workdir, parser, claude=False, min_observe=0.0,
            copilot=False):
    """専用PTYで/usageを送り、画面テキストを返す。"""
    # 起動画面の使用率を誤認しないよう、送信後の本文で完了を判定する。
    if copilot:
        if not os.path.isdir(workdir):
            raise PtyAcquisitionError("copilot_repo_unavailable")
    else:
        os.makedirs(workdir, exist_ok=True)
    pid, fd = pty.fork()
    if pid == 0:  # child
        exec_pty_child(argv, workdir, copilot)
    cleanup_state = CleanupState(pid)
    output = b""
    sent = False
    sent_at = None
    sent_offset = None
    parse_status = "not_observed"
    answered = {}
    trust_blocked = False
    clock = time.monotonic
    start = clock()
    last_change = start
    screen = CopilotScreen() if copilot else None
    response = None
    before = ""
    startup_plans = {}
    confirmed_text = None
    last_details_text = None
    exit_reason = "overall_timeout"
    elapsed_bucket = None
    try:
        while clock() - start < TIMEOUT:
            r, _, _ = select.select([fd], [], [], 0.5)
            if r:
                try:
                    chunk = os.read(fd, 65536)
                except OSError:
                    exit_reason = "pty_read_error"
                    break
                if not chunk:
                    exit_reason = "pty_eof"
                    break
                output += chunk
                last_change = clock()
                if copilot:
                    screen.feed(chunk)
                    if response is not None:
                        response.feed(chunk)
                if claude and b"I trust this folder" in output:
                    trust_blocked = True
                    raise PtyAcquisitionError("claude_trust_confirmation_required")
                answer_queries(fd, output, answered)
            now = clock()
            if copilot:
                if not sent and screen.ready() and now - last_change >= 1.0:
                    dims = struct.unpack("HHHH", fcntl.ioctl(
                        fd, termios.TIOCGWINSZ, struct.pack("HHHH", 0, 0, 0, 0)))
                    if dims[:2] != (COPILOT_PTY_ROWS, COPILOT_PTY_COLS):
                        exit_reason = "tty_size_mismatch"
                        break
                    # 書き込めなかった回の記録に空の応答画面が混ざらないよう、応答画面を用意する前に送る。
                    try:
                        os.write(fd, b"/usage\r")
                    except OSError:
                        exit_reason = "pty_write_error"
                        break
                    before = screen.text()
                    startup_plans = {"copilot": screen_plan(before, "copilot")}
                    response = CopilotScreen()
                    response.row, response.col = screen.row, screen.col
                    response.saved, response.wrap = screen.saved, screen.wrap
                    response.scroll_top = screen.scroll_top
                    response.scroll_bottom = screen.scroll_bottom
                    sent = True
                    sent_at = now
                    log("copilot: stage=usage_sent ready=screen_reader_prompt")
                if sent:
                    elapsed = now - sent_at
                    elapsed_bucket = ("lt5" if elapsed < 5 else
                                      "5to15" if elapsed < 15 else
                                      "15to45" if elapsed < 45 else "gte45")
                    text, detailed = copilot_new_details(response, before, startup_plans)
                    last_details_text = text
                    parse_status = "ok" if detailed else "failed"
                    detailed = detailed and screen.ready()
                    confirmed_text = text if detailed else None
                    if (detailed and now - sent_at >= min_observe
                            and now - last_change >= 3.0):
                        exit_reason = "success"
                        break
                    if now - sent_at >= 45:
                        exit_reason = "usage_timeout"
                        break
                continue
            if not sent:
                if now - last_change < 1.0:
                    continue
                startup = ANSI_RE.sub("", output.decode("utf-8", errors="replace"))
                # 読み上げモードの起動通知と空の入力欄を確認してから送信する。
                if ("[Screen Reader Mode: on " not in startup
                        or not re.search(r"^[ \t]*\$[ \t]*$", startup, re.MULTILINE)):
                    continue
                sent_offset = len(output)
                try:
                    os.write(fd, b"/usage\r")
                except OSError:
                    exit_reason = "pty_write_error"
                    break
                sent = True
                sent_at = now
            tail = output[sent_offset:]
            stripped = ANSI_RE.sub(
                "", tail.decode("utf-8", errors="replace"))
            parse_status = parser(stripped)["status"]
            if (parse_status == "ok"
                    and now - sent_at >= min_observe
                    and now - last_change >= 3.0):
                exit_reason = "success"
                break
            if now - sent_at >= 45:
                exit_reason = "usage_timeout"
                break
    finally:
        try:
            try:
                os.set_blocking(fd, False)
            except OSError as exc:
                raise CleanupError(
                    "cleanup_unconfirmed", stage="prepare_drain",
                    syscall="set_blocking", signal=None, errno=exc.errno,
                    child_reaped=cleanup_state.reaped) from exc
            cleanup_state.pty_fd = fd
            # 信頼確認へ応答しないよう、表示中は/exitも送らない。
            if not trust_blocked and sent and (not copilot or screen.ready()):
                try:
                    os.write(fd, b"/exit\r")
                except OSError:
                    pass
            time.sleep(0.5)
            stop_owned_group(cleanup_state)
        except CleanupError as exc:
            exc.diagnostics.update(usage_sent=sent,
                                   usage_parse_status=parse_status)
            if exc.confirmation_diagnostics is not None:
                exc.confirmation_diagnostics.update(
                    usage_sent=sent, usage_parse_status=parse_status)
            raise
        finally:
            os.close(fd)
    if copilot and sent and confirmed_text is None:
        # 送信後に更新された状態行を優先するよう、解読できている終了時の画面を送信前の画面より先に使う。
        latest = screen.text() if screen.decoded() else ""
        fallback = (copilot_status_fallback(latest)
                    or copilot_status_fallback(before))
        if fallback is not None:
            confirmed_text = fallback
            parse_status = "fallback"
    if copilot:
        log("copilot: acquisition_diag=" + json.dumps({
            "exit_reason": exit_reason,
            "last_observed_elapsed_bucket": elapsed_bucket,
            "prompt_seen": "start of prompt indicator" in " ".join(
                screen.text().casefold().split()),
            "prompt_ready": screen.ready(),
            "blocked": screen.waiting() is not None,
            "screen_supported": screen.supported,
            "pending_control": bool(screen.pending or screen.decoder.getstate()[0]),
            "unsupported_control_seen": bool(screen.unsupported_controls),
            "response_supported": (
                None if response is None else response.supported),
            "response_pending": (
                None if response is None else
                bool(response.pending or response.decoder.getstate()[0])),
            "usage_sent": sent,
            "usage_parse_status": parse_status,
            "details_seen": confirmed_text is not None,
        }, sort_keys=True))
        try:
            parsed_diag = (parse_copilot_screen(UsageText(
                response.text(), startup_plans)) if response is not None else {})
            with open(os.path.join(DATA_DIR, "copilot-raw.txt"), "w",
                      encoding="utf-8") as fh:
                fh.write(f"exit_reason={exit_reason} parse_status={parse_status} "
                         f"sent={sent} detailed={confirmed_text is not None}\n")
                fh.write("unsupported_main="
                         + json.dumps(sorted(screen.unsupported_controls)) + "\n")
                if response is not None:
                    fh.write("unsupported_response="
                             + json.dumps(sorted(response.unsupported_controls)) + "\n")
                if not sent:
                    fh.write("waiting=" + json.dumps(screen.waiting()) + "\n")
                fh.write("=== before screen ===\n" + before + "\n")
                if not sent:
                    blocked_text = screen.text() if screen.decoded() else ""
                    fh.write("=== blocked screen ===\n" + blocked_text + "\n")
                fh.write("=== response screen ===\n"
                         + (response.text() if response is not None else "(none)") + "\n")
                fh.write("=== new details text ===\n"
                         + (last_details_text if last_details_text is not None
                            else "(none)") + "\n")
                fh.write("=== parsed response ===\n" + json.dumps(
                    {key: parsed_diag.get(key) for key in
                     ("status", "plan", "windows", "credits", "error")},
                    ensure_ascii=False) + "\n")
        except Exception:
            pass
        if not sent:
            raise PtyAcquisitionError("copilot_not_ready")
        if confirmed_text is None:
            raise PtyAcquisitionError("copilot_usage_unconfirmed")
        return confirmed_text
    if parse_status != "ok" or exit_reason == "overall_timeout":
        log(f"claude-code: exit_reason={exit_reason} usage_sent={sent}"
            f" text_len={len(output) - (sent_offset or 0)}")
        raise PtyAcquisitionError(
            "claude_usage_unconfirmed" if sent else "claude_not_ready")
    startup = ANSI_RE.sub("", output[:sent_offset].decode("utf-8", errors="replace"))
    startup_plans = {aid: screen_plan(startup, aid)
                     for aid in ("claude-code", "copilot")}
    text = output[sent_offset:].decode("utf-8", errors="replace")
    return UsageText(ANSI_RE.sub("", text), startup_plans)


def parse_copilot_screen(text, account_id="copilot", label="GitHub Copilot"):
    """Planと明示されたcreditsをセクション単位で取り、Contextを除外する。"""
    acct = blank(account_id, label, provider="copilot")
    acct["plan"], plan_state = screen_plan(text, "copilot")
    body = "\n".join(line.strip(" \t│┃") for line in str(text).splitlines())
    windows = []
    plan_matches = list(re.finditer(
        r"^Plan[^\n%]{0,60}?(?<![\d.,])(\d{1,3}(?:\.\d+)?)\s*%\s*used\b", body, re.I | re.M))
    headings = [(m.start(), "Plan") for m in plan_matches]
    for m in re.finditer(
            r"^(?:Plan(?:\s*\(AI\s+Credits\))?|AI\s+Credits|AIC)\s*:?\s*$"
            r"|^(?:AI\s+Credits|AIC)[ \t]*(?:used[ \t]*)?[:：][^\n]*"
            r"|^(?:AI\s+Credits|AIC)(?=[ \t]*(?:used[ \t]*)?\d)"
            r"|^(?:Context|Session|Model)\b[^\n]*", body, re.I | re.M):
        name = "Plan" if m.group(0).lower().startswith("plan") else "AI Credits" if re.match(r"AI\s+Credits|AIC", m.group(0), re.I) else "other"
        headings.append((m.start(), name))
    headings = sorted(set(headings))
    linked_plan_sections = {p for p, name in headings if name == "Plan"
                            and re.match(r"Plan\s*\(AI\s+Credits\)", body[p:], re.I)}

    def section(position):
        """明示見出しの範囲だけを同じ枠の入力として扱う。"""
        preceding = [(p, n) for p, n in headings if p <= position]
        start, owner = preceding[-1] if preceding else (0, "AI Credits")
        end = next((p for p, _ in headings if p > position), len(body))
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
    number = r"[\d,]+(?:\.\d+)?"
    label = r"AI\s+Credits|AIC"
    patterns = [
        r"(?P<used>" + number + r")\s*(?:/|of)\s*(?P<total>" + number + r")\s*(?:used\s*)?(?P<unit>" + label + r")\b",
        r"(?P<unit>" + label + r")\s*(?:used)?\s*[:：]?\s*(?P<used>" + number + r")\s*(?:/|of)\s*(?P<total>" + number + r")",
    ]
    matches = sorted(
        (m for pattern in patterns for m in re.finditer(pattern, body, re.I)),
        key=lambda m: (m.start(), m.end()),
    )
    credit_state = "unsupported_format" if re.search(label, body, re.I) else "not_observed"
    if matches:
        match = matches[-1]
        owner, start, end = section(match.start())
        previous = [(p, name) for p, name in headings if p < start]
        if (owner == "AI Credits" and previous
                and previous[-1][0] in linked_plan_sections):
            owner = "Plan"
        if owner != "other":
            item = credit_amounts("AI Credits", match.group("used"), match.group("total"),
                                  " ".join(match.group("unit").split()))
            if item is not None:
                reset = screen_reset(body[start:end])
                if reset:
                    item["reset_text"] = reset
                item["applies_to"] = owner
                acct["credits"] = [item]
                credit_state = "observed"
                if owner == "Plan" and windows:
                    if reset and not windows[0].get("reset_text"):
                        windows[0]["reset_text"] = reset
                elif item["remaining_percent"] is not None:
                    window = {"name": item["applies_to"],
                              "remaining_percent": item["remaining_percent"]}
                    if reset:
                        window["reset_text"] = reset
                    windows.append(window)
    if not windows and not acct["credits"]:
        acct["error"] = "parse_failed"
        metadata_status(acct, plan_state, credit_state, "not_observed")
        return acct
    acct["windows"] = windows
    acct["status"] = "ok"
    represented = {w["name"] for w in windows}
    reset_resources = windows + [c for c in acct["credits"]
                                 if c["applies_to"] not in represented]
    metadata_status(acct, plan_state, credit_state, reset_status(reset_resources))
    return acct


def parse_claude_screen(text, account_id="claude-code", label="Claude Code"):
    """Claudeの必須2枠と表示されたモデル別週次枠を最新の描画から抽出する。"""
    acct = blank(account_id, label, provider="claude")
    acct["error"] = "parse_failed"
    acct["plan"], plan_state = screen_plan(text, "claude-code")
    metadata_status(acct, plan_state, "not_observed", "not_observed")
    required = ("Current session", "Current week (all models)")
    # 差分描画は見出しを省くため、更新開始と別セクションも境界にする。
    markers = list(re.finditer(
        r"(?P<heading>Current (?:session|week(?: \([^\n)]*\))?))"
        r"|(?P<section>^[ \t]*Usage credits\b)|(?P<refresh>Refreshing)",
        text, re.MULTILINE))
    headings = [m for m in markers if m.lastgroup == "heading"]
    order = list(dict.fromkeys(m.group("heading") for m in headings))
    latest = {}
    redraw_position = None
    for i, marker in enumerate(markers):
        following = markers[i + 1] if i + 1 < len(markers) else None
        end = following.start() if following else len(text)
        part = text[marker.end():end]
        owner = marker.group("heading")
        if marker.lastgroup == "section":
            continue
        values = list(re.finditer(r"(\d{1,3})\s*%\s*used", part))
        if len(values) > 1:
            return acct
        if marker.lastgroup == "refresh":
            redraw_position = -1
            resets = list(re.finditer(r"Resets [^\n]+", part))
            if (following and following.lastgroup == "refresh") or len(resets) > 1:
                return acct
            if not values and not resets:
                continue
            nxt = following.group("heading") if following else None
            idx = order.index(nxt) if nxt in latest else 0
            if idx == 0:
                return acct
            owner = order[idx - 1]
        else:
            if redraw_position is not None:
                position = order.index(owner)
                if position <= redraw_position:
                    return acct
                redraw_position = position
            latest[owner] = None
        if values:
            value = values[0]
            latest[owner] = {
                "name": owner,
                "remaining_percent": max(0, 100 - int(value.group(1)))}
            reset_part = part[value.end():]
        elif latest.get(owner) is not None:
            reset_part = part
        else:
            continue
        reset = screen_reset(reset_part)
        if reset:
            latest[owner]["reset_text"] = reset
    if (any(name not in latest for name in required)
            or any(w is None for w in latest.values())):
        return acct
    # 最新のUsage credits本文を描画完了の目印にする。
    credits = [m for m in markers if m.lastgroup == "section"]
    if not credits or credits[-1].start() < headings[-1].start():
        return acct
    tail = text[credits[-1].end():]
    spent = re.search(
        r"\$\s*(\d[\d,]*(?:\.\d+)?)\s*/\s*\$\s*(\d[\d,]*(?:\.\d+)?)\s+spent",
        tail)
    reset = screen_reset(tail[spent.end():]) if spent else None
    if not spent or not reset:
        metadata_status(acct, plan_state, "unsupported_format", reset_status(list(latest.values())))
        return acct
    item = credit_amounts("Usage credits", spent.group(1), spent.group(2), "$")
    if item is not None:
        item["reset_text"] = reset
        acct["credits"] = [item]
    acct["windows"] = list(latest.values())
    acct["status"] = "ok"
    acct["error"] = None
    metadata_status(acct, plan_state, "observed" if item else "unsupported_format",
                    reset_status(acct["windows"]))
    return acct


def copilot_usage_workdir(configured_workdir=None):
    """Copilot CLI の trustedFolders に含まれる既存ディレクトリだけを返す。"""
    target = configured_workdir or COPILOT_WORKDIR
    if target is not None:
        target = os.path.realpath(os.path.expanduser(str(target)))
        if not os.path.isdir(target):
            raise PtyAcquisitionError("copilot_repo_unavailable")
    config_home = os.path.expanduser(os.environ.get("COPILOT_HOME") or "~/.copilot")
    if not os.path.isabs(config_home):
        raise PtyAcquisitionError("copilot_repo_trust_unconfirmed")
    try:
        with open(os.path.join(config_home, "config.json"), encoding="utf-8") as handle:
            source = handle.read(65537)
        if len(source) > 65536:
            raise ValueError
        # JSONCの文字列を保ちコメントだけを除去。値はtrustedFoldersだけを復号する。
        json_string = r'"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"'
        source = re.sub(json_string + r'|//[^\r\n]*|/\*[\s\S]*?\*/',
                        lambda m: m[0] if m[0].startswith('"') else " ", source)
        # 他の文字列値を復号せず、値を消したJSONで全体の構文だけ検証する。
        def invalid_constant(value):
            """NaN・Infinityを設定値として拒否する。"""
            raise ValueError
        json.loads(re.sub(json_string, '""', source), parse_int=lambda _: None,
                   parse_float=lambda _: None, parse_constant=invalid_constant)
        tokens = list(re.finditer(json_string + r'|\S', source))
        stack, positions, want_key = [], [], False
        for index, token in enumerate(tokens):
            value = token[0]
            if value in ("{", "["):
                stack.append(value)
                if len(stack) == 1:
                    if value != "{":
                        raise ValueError
                    want_key = True
            elif value in ("}", "]"):
                if not stack or stack.pop() != ("{" if value == "}" else "["):
                    raise ValueError
            elif len(stack) == 1:
                if value == ",":
                    want_key = True
                elif want_key:
                    if not value.startswith('"') or index + 1 >= len(tokens) or tokens[index + 1][0] != ":":
                        raise ValueError
                    if json.loads(value) == "trustedFolders":
                        positions.append(tokens[index + 1].end())
                    want_key = False
        if stack or len(positions) != 1:
            raise ValueError
        folders, _ = json.JSONDecoder().raw_decode(source[positions[0]:].lstrip())
        if not isinstance(folders, list) or not all(isinstance(p, str) for p in folders):
            raise ValueError
        if target is not None:
            trusted = any(
                os.path.isabs(p)
                and os.path.commonpath([os.path.realpath(p), target]) == os.path.realpath(p)
                for p in folders
            )
            if not trusted:
                raise PtyAcquisitionError("copilot_repo_trust_unconfirmed")
            return target
        for p in folders:
            if not os.path.isabs(p):
                continue
            resolved = os.path.realpath(p)
            if os.path.isdir(resolved):
                return resolved
    except PtyAcquisitionError:
        raise
    except (OSError, ValueError, TypeError, RecursionError):
        raise PtyAcquisitionError("copilot_repo_trust_unconfirmed") from None
    raise PtyAcquisitionError("copilot_repo_unavailable")


def fetch_via_pty(account_id, label, argv, parser, claude=False,
                  min_observe=0.0, copilot=False, copilot_workdir=None,
                  provider=None):
    """専用PTYの画面を解析し、利用枠の取得結果を返す。"""
    try:
        workdir = (copilot_usage_workdir(copilot_workdir) if copilot else WORKDIR)
        try:
            text = run_pty(argv, workdir, parser, claude=claude,
                           min_observe=min_observe, copilot=copilot)
        except PtyAcquisitionError as exc:
            if not copilot and str(exc) not in (
                    "claude_not_ready", "claude_usage_unconfirmed"):
                raise
            # 一時的な取得失敗は、終了確認後に新しいプロセスで1回だけ再試行する。
            log(f"{account_id}: route=pty retrying once")
            text = run_pty(argv, workdir, parser, claude=claude,
                           min_observe=min_observe, copilot=copilot)
    except PtyAcquisitionError as exc:
        acct = blank(account_id, label, provider=provider)
        acct["fetched_at"] = None
        acct["error"] = str(exc)
        log(f"{account_id}: route=pty error={acct['error']}")
        return acct
    except CleanupError as exc:
        acct = blank(account_id, label, provider=provider)
        if copilot:
            acct["fetched_at"] = None
        acct["error"] = str(exc)
        log(f"{account_id}: route=pty error={acct['error']}")
        fields = ("stage", "syscall", "signal", "errno", "child_reaped",
                  "usage_sent", "usage_parse_status")
        diagnostics = {key: exc.diagnostics.get(key) for key in fields}
        log(f"{account_id}: cleanup_diag="
            f"{json.dumps(diagnostics, sort_keys=True)}")
        if exc.confirmation_diagnostics is not None:
            confirmation = {key: exc.confirmation_diagnostics.get(key)
                            for key in fields}
            log(f"{account_id}: cleanup_confirmation_diag="
                f"{json.dumps(confirmation, sort_keys=True)}")
        return acct
    except Exception:
        text = None
    if text is None:
        log(f"{account_id}: route=pty no_text")
    else:
        acct = parser(text)
        log(f"{account_id}: route=pty parsed={acct['status']} "
            f"text_len={len(text)}")
        if acct["status"] == "ok":
            return acct
    if not text:
        acct = blank(account_id, label, provider=provider)
    acct["fetched_at"] = None
    acct["error"] = "parse_failed"
    return acct


def fetch_claude(account_id="claude-code", label="Claude Code", cli="claude"):
    """Claude Codeの利用枠を取得する。"""
    argv = [resolve_cli(cli), "--ax-screen-reader"]
    # モデル別枠の見出し自体が必須枠より遅れて描かれることがあるため、
    # 送信後10秒は観察を続けてから完了判定に入る。
    return fetch_via_pty(
        account_id, label, argv,
        lambda t: parse_claude_screen(t, account_id, label),
        claude=True, min_observe=10.0, provider="claude")


def fetch_copilot(account_id="copilot", label="GitHub Copilot", cli="copilot",
                  workdir=None, use_login_shell=True):
    """Copilotの利用枠を取得する。"""
    if not isinstance(cli, str) or not re.fullmatch(r"[A-Za-z0-9._/@+-]+", cli):
        acct = blank(account_id, label, provider="copilot")
        acct["fetched_at"] = None
        acct["error"] = "cli_missing"
        return acct
    # CLIが使う対話シェルの環境を読み込み、execで終了対象を限定する。
    # デタッチした子の残存を避けるため、Copilotは専用PTYだけで取得する。
    if use_login_shell:
        argv = ["zsh", "-ic", f"exec {cli} --screen-reader --no-auto-update"]
    else:
        argv = [resolve_cli(cli), "--screen-reader", "--no-auto-update"]
    return fetch_via_pty(
        account_id, label, argv,
        lambda t: parse_copilot_screen(t, account_id, label),
        copilot=True, copilot_workdir=workdir, provider="copilot")


def parse_antigravity_timestamp(value):
    """タイムゾーン付きのリセット時刻・観測時刻をUTCのdatetimeへ変換する。"""
    normalized = re.sub(
        r"\.(\d+)(?=Z|[+-]\d\d:\d\d$)",
        lambda m: "." + m[1][:6].ljust(6, "0"),
        value,
    )
    stamp = datetime.fromisoformat(normalized.replace("Z", "+00:00"))
    if stamp.tzinfo is None:
        raise ValueError("missing timezone")
    return stamp.astimezone(timezone.utc)


def read_antigravity_quota(path=None):
    """保存済みの Antigravity CLI 利用枠JSONを読み取る。"""
    target = path or ANTIGRAVITY_QUOTA_PATH
    try:
        with open(target, encoding="utf-8") as fh:
            data = json.load(fh)
        observed_raw = data.get("observed_at")
        quota = data.get("quota")
        if not isinstance(observed_raw, str) or not isinstance(quota, dict) or not quota:
            return None, None
        return parse_antigravity_timestamp(observed_raw), quota
    except (OSError, ValueError, TypeError, json.JSONDecodeError):
        return None, None


def parse_antigravity_quota(payload, observed_at, exclude_bucket_prefixes=()):
    """Antigravity CLI の statusLine 通知から保存対象の利用枠を検証・抽出する。"""
    raw_quota = payload.get("quota") if isinstance(payload, dict) else None
    if not isinstance(raw_quota, dict):
        return {}
    excluded_prefixes = tuple(str(p) for p in (exclude_bucket_prefixes or ()) if p)
    quota = {}
    for bucket_id, value in raw_quota.items():
        if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]{0,63}", bucket_id) or not isinstance(value, dict):
            continue
        if excluded_prefixes and bucket_id.startswith(excluded_prefixes):
            continue
        try:
            disabled = value.get("disabled", False)
            if type(disabled) is not bool:
                raise ValueError("invalid disabled flag")
            if disabled:
                quota[bucket_id] = {"disabled": True}
                continue
            bucket = {}
            for field in ("remaining_fraction", "remaining_amount"):
                number = value.get(field)
                if number is None:
                    continue
                if type(number) not in (int, float) or not math.isfinite(number) or number < 0:
                    raise ValueError("invalid remaining quota")
                if field == "remaining_fraction" and number > 1:
                    raise ValueError("invalid remaining fraction")
                bucket[field] = number
            if not bucket:
                raise ValueError("incomplete quota bucket")
            reset_time = value.get("reset_time")
            if reset_time not in (None, ""):
                bucket["reset_time"] = parse_antigravity_timestamp(reset_time).isoformat()
            elif value.get("reset_in_seconds") is not None:
                seconds = value["reset_in_seconds"]
                if type(seconds) not in (int, float) or not math.isfinite(seconds) or seconds < 0:
                    raise ValueError("invalid reset interval")
                bucket["reset_in_seconds"] = seconds
                bucket["reset_time"] = (observed_at + timedelta(seconds=seconds)).isoformat()
            quota[bucket_id] = bucket
        except (OverflowError, TypeError, ValueError):
            continue
    return quota


def save_antigravity_quota(quota, observed_at, path=None):
    """収集した Antigravity CLI の利用枠を原子的に保存する。"""
    target = path or ANTIGRAVITY_QUOTA_PATH
    _, previous_quota = read_antigravity_quota(target)
    previous_quota = previous_quota or {}
    for bucket_id, bucket in quota.items():
        seconds = bucket.get("reset_in_seconds")
        if seconds is None:
            continue
        try:
            previous_bucket = previous_quota[bucket_id]
            previous_reset = parse_antigravity_timestamp(previous_bucket["reset_time"])
            previous_seconds = previous_bucket.get("reset_in_seconds")
        except (AttributeError, KeyError, TypeError, ValueError):
            previous_reset, previous_seconds = None, None
        # 同じ表示では期限を延ばさず、期限後に残量が変われば新しい期限を使う。
        if previous_reset and (
            abs((previous_reset - parse_antigravity_timestamp(bucket["reset_time"])).total_seconds()) <= 1
            or previous_seconds == seconds and (
                observed_at < previous_reset
                or all(previous_bucket.get(key) == bucket.get(key)
                       for key in ("remaining_fraction", "remaining_amount"))
            )
        ):
            bucket["reset_time"] = previous_reset.isoformat()
    os.makedirs(os.path.dirname(target), exist_ok=True)
    write_json(target, {"observed_at": observed_at.isoformat(), "quota": quota})


def run_antigravity_pty(argv_base, workdir):
    """公式 agy を専用PTYと一時statusLine設定で起動し、プロンプトを送らず残量通知を受け取る。"""
    os.makedirs(workdir, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="agy-quota-") as tmpdir:
        out_path = os.path.join(tmpdir, "capture.json")
        hook_path = os.path.join(tmpdir, "capture-statusline.py")
        with open(hook_path, "w", encoding="utf-8") as fh:
            fh.write(
                f"#!{sys.executable}\n"
                "import json, os, sys\n"
                "try:\n"
                "    data = json.load(sys.stdin)\n"
                "except Exception:\n"
                "    sys.exit(0)\n"
                "if isinstance(data, dict) and isinstance(data.get('quota'), dict) and data['quota']:\n"
                f"    out = {out_path!r}\n"
                "    tmp = out + '.tmp'\n"
                "    with open(tmp, 'w', encoding='utf-8') as f:\n"
                "        json.dump(data, f)\n"
                "    os.replace(tmp, out)\n"
            )
        os.chmod(hook_path, 0o700)
        settings = json.dumps({"statusLine": {"type": "command", "command": hook_path}})
        argv = list(argv_base) + ["--settings", settings]
        pid, fd = pty.fork()
        if pid == 0:  # child
            exec_pty_child(argv, workdir, copilot=False)
        cleanup_state = CleanupState(pid)
        output = b""
        answered = {}
        payload = None
        clock = time.monotonic
        start = clock()
        try:
            while clock() - start < AGY_TIMEOUT:
                r, _, _ = select.select([fd], [], [], 0.25)
                if r:
                    try:
                        chunk = os.read(fd, 65536)
                    except OSError:
                        break
                    if not chunk:
                        break
                    output += chunk
                    answer_queries(fd, output, answered)
                if os.path.isfile(out_path):
                    try:
                        with open(out_path, encoding="utf-8") as fh:
                            payload = json.load(fh)
                        break
                    except (OSError, json.JSONDecodeError):
                        pass
        finally:
            try:
                try:
                    os.set_blocking(fd, False)
                except OSError as exc:
                    raise CleanupError(
                        "cleanup_unconfirmed", stage="prepare_drain",
                        syscall="set_blocking", signal=None, errno=exc.errno,
                        child_reaped=cleanup_state.reaped) from exc
                cleanup_state.pty_fd = fd
                try:
                    os.write(fd, b"/exit\r")
                except OSError:
                    pass
                time.sleep(0.3)
                stop_owned_group(cleanup_state)
            finally:
                os.close(fd)
        if not isinstance(payload, dict):
            raise PtyAcquisitionError("antigravity_quota_unconfirmed")
        return payload


def fetch_antigravity(account_id="antigravity", label="Antigravity CLI", cli="agy",
                      exclude_bucket_prefixes=()):
    """公式 Antigravity CLI の起動時 statusLine 経由で利用枠を収集・保存する。"""
    acct = blank(account_id, label, provider="antigravity")
    acct["fetched_at"] = None
    agy = shutil.which(cli, path=augmented_path())
    if not agy:
        acct["error"] = "cli_missing"
        return acct
    try:
        try:
            payload = run_antigravity_pty([agy], WORKDIR)
        except PtyAcquisitionError:
            log(f"{account_id}: route=pty retrying once")
            payload = run_antigravity_pty([agy], WORKDIR)
    except (PtyAcquisitionError, CleanupError) as exc:
        acct["error"] = str(exc)
        log(f"{account_id}: route=pty error={acct['error']}")
        return acct
    observed_at = datetime.now(timezone.utc)
    quota = parse_antigravity_quota(
        payload, observed_at, exclude_bucket_prefixes=exclude_bucket_prefixes
    )
    if not quota:
        acct["error"] = "parse_failed"
        return acct
    save_antigravity_quota(quota, observed_at)
    windows = []
    for bucket_id, item in quota.items():
        if not isinstance(item, dict) or item.get("disabled"):
            continue
        frac = item.get("remaining_fraction")
        if isinstance(frac, (int, float)) and not isinstance(frac, bool) and math.isfinite(frac):
            win = {"name": bucket_id, "remaining_percent": min(100.0, max(0.0, frac * 100.0))}
            reset_raw = item.get("reset_time")
            if isinstance(reset_raw, str) and reset_raw:
                try:
                    win["resets_at"] = datetime.fromisoformat(
                        reset_raw.replace("Z", "+00:00")
                    ).astimezone().isoformat(timespec="seconds")
                except ValueError:
                    pass
            windows.append(win)
    acct["status"] = "ok"
    acct["fetched_at"] = observed_at.astimezone().isoformat(timespec="seconds")
    acct["windows"] = windows
    metadata_status(acct, "not_observed", "not_observed", reset_status(windows))
    return acct


# 定期収集

def build_account_job(spec):
    """設定エントリから収集関数を構築する。"""
    account_id = spec["id"]
    label = spec["label"]
    provider = spec["provider"]
    if provider == "codex":
        return lambda: fetch_codex(
            account_id,
            label,
            cli=spec.get("command") or "codex",
            codex_home=spec.get("codex_home"),
            use_login_shell=bool(spec.get("use_login_shell", False)),
            exclude_limit_ids=spec.get("exclude_limit_ids") or (),
        )
    if provider == "claude":
        return lambda: fetch_claude(
            account_id,
            label,
            cli=spec.get("command") or "claude",
        )
    if provider == "copilot":
        return lambda: fetch_copilot(
            account_id,
            label,
            cli=spec.get("command") or "copilot",
            workdir=spec.get("workdir"),
            use_login_shell=bool(spec.get("use_login_shell", True)),
        )
    if provider == "antigravity":
        return lambda: fetch_antigravity(
            account_id,
            label,
            cli=spec.get("command") or "agy",
            exclude_bucket_prefixes=spec.get("exclude_bucket_prefixes") or (),
        )
    raise ValueError(f"unsupported provider: {provider}")


def run_account(spec, job):
    """同じアカウントの協調実行をロックし、失敗時も対象IDを維持する。"""
    account_id = spec["id"]
    label = spec["label"]
    provider = spec["provider"]
    short_label = spec.get("short_label") or label
    failed = blank(account_id, label, provider=provider, short_label=short_label)
    failed["fetched_at"] = None
    try:
        os.makedirs(LOCK_DIR, exist_ok=True)
        with open(os.path.join(LOCK_DIR, account_id + ".lock"), "a+b") as lock:
            try:
                fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                failed["error"] = "collection_busy"
                return failed
            started = b"\ncollection_started\n"
            finished = b"\ncollection_finished\n"
            lock.seek(0, os.SEEK_END)
            lock.seek(max(0, lock.tell() - 128))
            tail = lock.read(128)
            if (tail.endswith(b"\ncleanup_unconfirmed\n")
                    or tail.rfind(started) > tail.rfind(finished)):
                failed["error"] = "cleanup_unconfirmed"
                return failed
            # 終了後の書込みが拒否されても、未完了の開始記録を残す。
            lock.write(started)
            lock.flush()
            try:
                result = job()
            except Exception as exc:
                failed["error"] = f"exception:{type(exc).__name__}"
                return failed
            result["provider"] = provider
            result["short_label"] = short_label
            if result.get("error") in (
                    "cleanup_unconfirmed", "cleanup_timeout", "invalid_owned_group"):
                return result
            lock.write(finished)
            lock.flush()
            return result
    except OSError:
        failed["error"] = "lock_error"
        return failed


def run_worker(spec, config_path=None):
    """各アカウントを独立プロセスで実行し、forkとスレッドの競合を避ける。"""
    cmd = [sys.executable, "-B", os.path.abspath(__file__)]
    if config_path:
        cmd.extend(["--config", config_path])
    cmd.extend(["--worker", spec["id"]])
    proc = subprocess.Popen(
        cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    return spec, proc


def collect_worker_result(spec, proc):
    """ワーカープロセスの標準出力からアカウント結果を読み取る。"""
    account_id = spec["id"]
    label = spec["label"]
    failed = blank(
        account_id, label,
        provider=spec["provider"],
        short_label=spec.get("short_label") or label,
    )
    failed["fetched_at"] = None
    try:
        stdout, _ = proc.communicate(timeout=TIMEOUT + 60)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.communicate()
        failed["error"] = "worker_timeout"
        return failed
    if stdout:
        try:
            parsed = json.loads(stdout)
            if isinstance(parsed, dict) and parsed.get("id") == account_id:
                return parsed
        except json.JSONDecodeError:
            pass
    failed["error"] = "worker_failed"
    return failed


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
    resolved_config, configured_accounts = load_config(pre_args.config)

    all_jobs = [(spec, build_account_job(spec)) for spec in configured_accounts]
    core_specs = [spec for spec in configured_accounts if spec["provider"] != "antigravity"]
    core_ids = {spec["id"] for spec in core_specs}
    all_ids = [spec["id"] for spec in configured_accounts]

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", help="設定ファイル（config.json）のパス")
    parser.add_argument("--account", choices=all_ids)
    parser.add_argument("--stdout", action="store_true")
    parser.add_argument("--worker", choices=all_ids, help=argparse.SUPPRESS)
    parser.add_argument("--wait", action="store_true",
                        help="進行中の収集があれば完了を待ち、直近の結果があれば再実行を省く")
    args = parser.parse_args(argv)
    if args.worker and (args.account or args.stdout or args.wait):
        parser.error("--worker cannot be combined with other options")
    if bool(args.account) != args.stdout:
        parser.error("--account and --stdout must be used together")
    os.environ["PATH"] = augmented_path()
    os.makedirs(DATA_DIR, exist_ok=True)
    if args.worker:
        spec, job = next(item for item in all_jobs if item[0]["id"] == args.worker)
        acct = run_account(spec, job)
        print(json.dumps(acct, ensure_ascii=False))
        return 0 if acct["status"] == "ok" else 1
    if args.stdout:
        spec, job = next(item for item in all_jobs if item[0]["id"] == args.account)
        acct = run_account(spec, job)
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

        started_at = now_local().isoformat(timespec="seconds")
        write_heartbeat(started_at, [], "running", total=len(core_specs))
        # PTYのforkを親プロセス内でスレッドと併用しないよう、先に全ワーカーを起動する。
        procs = [run_worker(spec, resolved_config) for spec, _ in all_jobs]
        results = {}
        completed_ids = []
        if procs:
            with ThreadPoolExecutor(max_workers=len(procs)) as pool:
                futures = {
                    pool.submit(collect_worker_result, spec, proc): spec["id"]
                    for spec, proc in procs
                }
                for future in as_completed(futures):
                    acct = future.result()
                    results[acct["id"]] = acct
                    log(f"{acct['id']}: status={acct['status']} error={acct['error']}")
                    if acct["id"] in core_ids:
                        completed_ids.append(acct["id"])
                        write_heartbeat(started_at, completed_ids, "running", total=len(core_specs))

        accounts = [results[spec["id"]] for spec in core_specs]
        payload = {
            "schema_version": 2,
            "collector_version": COLLECTOR_VERSION,
            "generated_at": now_local().isoformat(timespec="seconds"),
            "accounts": accounts,
        }
        write_json(OUT_PATH, payload)
        log(f"wrote {OUT_PATH}")
        write_heartbeat(started_at, [a["id"] for a in accounts], "done", total=len(core_specs))
    notify_widget()
    return 0


if __name__ == "__main__":
    sys.exit(main())
