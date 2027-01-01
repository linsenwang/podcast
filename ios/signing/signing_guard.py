# coding: utf-8
"""仅在本机用户已解锁时允许 Xcode 签名。"""
from contextlib import contextmanager
import datetime as dt
import fcntl
import os
from pathlib import Path
import plistlib
import subprocess
import time


def unlocked():
    """检查当前用户是否正在使用已解锁的图形会话。状态未知时不签名。"""
    try:
        raw = subprocess.check_output(
            ["/usr/sbin/ioreg", "-n", "Root", "-d1", "-a"], timeout=5)
        root = plistlib.loads(raw)
        return root.get("IOConsoleLocked") is False and any(
            user.get("kCGSSessionOnConsoleKey") is True
            and user.get("kCGSSessionUserIDKey") == os.getuid()
            and not user.get("CGSSessionScreenIsLocked")
            for user in root.get("IOConsoleUsers", []))
    except (OSError, ValueError, TypeError, AttributeError, subprocess.SubprocessError):
        return False


def due(remaining):
    """仅在剩余有效期不超过 72 小时时自动申请新签名。"""
    return remaining <= dt.timedelta(hours=72)


def require_unlocked():
    """签名前再次核对锁屏状态。"""
    if not unlocked():
        raise ValueError("Mac 已锁屏或无法确认会话状态，暂缓签名。")


@contextmanager
def device_slot(wait, log):
    """串行访问同一台 iPhone，锁屏期间不占用设备锁。"""
    lock_path = Path.home() / "Library/Application Support/.ios-renew-device.lock"
    with lock_path.open("a") as lock:
        announced = False
        while True:
            if not unlocked():
                if not wait:
                    raise ValueError("请先解锁 Mac 再运行手动检查。")
                if not announced:
                    log("Mac 未解锁或状态未知，等待解锁后重试。")
                    announced = True
                time.sleep(30)
                continue
            fcntl.flock(lock, fcntl.LOCK_EX)
            if unlocked():
                break
            fcntl.flock(lock, fcntl.LOCK_UN)
        if announced:
            log("已确认 Mac 解锁，继续检查。")
        yield


@contextmanager
def signing_session(base, log):
    """仅在构建期间抑制自动休眠，保留最近 30 份历史构建日志。"""
    require_unlocked()
    with subprocess.Popen(["/usr/bin/caffeinate", "-di", "-w", str(os.getpid())]) as awake:
        try:
            latest = base / "xcodebuild.log"
            history = base / "build-logs"
            history.mkdir(mode=0o700, exist_ok=True)
            if latest.exists():
                prior = dt.datetime.fromtimestamp(latest.stat().st_mtime)
                archived = history / prior.strftime("%Y%m%d-%H%M%S-%f.log")
                latest.replace(archived)
                for old in sorted(history.glob("*.log"))[:-30]:
                    old.unlink()
            if awake.poll() is not None:
                raise ValueError("无法临时阻止自动休眠，已暂停构建。")
            require_unlocked()
            log("已确认本机用户解锁，开始 Xcode 签名。")
            try:
                yield
            finally:
                if latest.exists():
                    details = latest.read_text(errors="replace")
                    for marker in ("missing Xcode-Username", "missing Xcode-Token",
                                   "Failed to load credentials", "No Accounts:",
                                   "Your session has expired", "No account for team"):
                        if marker.lower() in details.lower():
                            log(f"Xcode 账号诊断：{marker}，当前解锁状态 {unlocked()}")
                            break
        finally:
            if awake.poll() is None:
                awake.terminate()
