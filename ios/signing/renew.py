#!/usr/bin/python3
"""Renew the signed Podcast app on the paired iPhone when the app is closed or its profile is nearly expired."""

import argparse
import signing_guard
import hashlib
import shutil
import uuid
import datetime as dt
import fcntl
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
from urllib.parse import unquote, urlsplit

BASE = Path(__file__).resolve().parent
STATE = BASE / "installed.json"
NOTIFICATION_GROUP = "com.yangqian.podcast-signing"
DEFAULT_XCODE = "/Applications/Xcode.app/Contents/Developer"
CACHE_DIRS = [
    Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
    Path.home() / "Library/MobileDevice/Provisioning Profiles",
]


def log(message):
    print(f"{dt.datetime.now().astimezone().isoformat(timespec='seconds')} {message}", flush=True)


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


class ManualAction(ValueError):
    def __init__(self, reason, message):
        super().__init__(message)
        self.reason = reason


def notify_once(action):
    marker = BASE / f"notified-{action.reason}"
    try:
        if marker.exists() and dt.date.fromtimestamp(marker.stat().st_mtime) == dt.date.today():
            return
        notifier = shutil.which("terminal-notifier", path="/opt/homebrew/bin:/usr/local/bin")
        if not notifier:
            raise FileNotFoundError("terminal-notifier is not installed")
        options = ["-activate", "com.apple.dt.Xcode"] if action.reason == "account" else []
        run(notifier, "-group", NOTIFICATION_GROUP, "-title", "Feed 自动续签",
            "-message", str(action), *options, timeout=15)
        marker.touch()
        log(f"Submitted macOS notification for {action.reason}.")
    except (OSError, subprocess.SubprocessError) as error:
        log(f"Could not send or record notification: {error}")


def clear_notice(*reasons):
    for reason in reasons:
        try:
            (BASE / f"notified-{reason}").unlink(missing_ok=True)
        except OSError as error:
            log(f"Could not reset notification: {error}")


def check_signing_errors(details):
    # Only use explicit diagnostics from the current failed Xcode invocation.
    for line in details.lower().splitlines():
        if "dvtdeveloperaccountmanager" in line and "failed to load credentials" in line:
            raise ManualAction("account", "Xcode 无法读取钥匙串凭据，请解锁 Mac 并检查 Apple Accounts。")
        if "error:" not in line:
            continue
        if any(text in line for text in ("no accounts:", "no account for team",
                                         "your session has expired", "please log in again",
                                         "please sign in again")):
            raise ManualAction("account", "请打开 Xcode → Settings → Apple Accounts，重新登录原签名账号。")
        if "agreement" in line and any(text in line for text in (
                "must accept", "has not been accepted", "needs to be updated")):
            raise ManualAction("agreement", "请登录 Apple Developer 网站，查看并处理待确认的开发者协议。")


def xcode_environment(config):
    return {**os.environ, "DEVELOPER_DIR": config.get("developer_dir", DEFAULT_XCODE)}


def profile(path):
    result = run("/usr/bin/security", "cms", "-D", "-i", str(path),
                 capture_output=True, timeout=15)
    return plistlib.loads(result.stdout)


def expiry(data):
    return data["ExpirationDate"].replace(tzinfo=dt.timezone.utc)


def validate(data, config):
    expected = f'{config["team"]}.{config["bundle"]}'
    if (data["Entitlements"]["application-identifier"] != expected
            or config["device_udid"] not in data.get("ProvisionedDevices", [])):
        raise ValueError("Provisioning profile does not match this app and iPhone")


def device_info(config, query, work, *args):
    output = work / f"{query}.json"
    run("/usr/bin/xcrun", "devicectl", "device", "info", query,
        "--device", config["device_udid"], "--json-output", str(output), "--timeout", "30",
        "--quiet", *args, env=xcode_environment(config), timeout=40)
    return json.loads(output.read_text())["result"]


def checked_build(config, work, minimum_expiry):
    app_id = f'{config["team"]}.{config["bundle"]}'
    backups = []
    # Move aside only cached profiles for this app that cannot extend the installed expiry.
    # Keep the copy on the iPhone and restore any locally moved profile after the attempt.
    try:
        for directory in CACHE_DIRS:
            for cached in directory.glob("*.mobileprovision"):
                try:
                    data = profile(cached)
                    matches = data["Entitlements"].get("application-identifier") == app_id
                    if matches and expiry(data) <= minimum_expiry:
                        backup = work / f"backup-{len(backups)}.mobileprovision"
                        cached.rename(backup)
                        backups.append((cached, backup))
                except (subprocess.CalledProcessError, plistlib.InvalidFileException):
                    continue
        # A Personal Team's device registration may expire along with the profile.
        derived = work / "derived"
        signing_guard.require_unlocked()
        with (BASE / "xcodebuild.log").open("w") as log_file:
            run("/usr/bin/xcodebuild", "-project", str(BASE / "source/ios/Podcast.xcodeproj"),
                "-scheme", "Podcast", "-configuration", "Debug",
                "-destination", f'id={config["device_udid"]}', "-derivedDataPath", str(derived),
                f'DEVELOPMENT_TEAM={config["team"]}', f'PRODUCT_BUNDLE_IDENTIFIER={config["bundle"]}',
                "-allowProvisioningUpdates", "-allowProvisioningDeviceRegistration", "build", stdout=log_file,
                stderr=subprocess.STDOUT, env=xcode_environment(config), timeout=600)
        clear_notice("account", "agreement")
        app = derived / "Build/Products/Debug-iphoneos/Podcast.app"
        run("/usr/bin/codesign", "--verify", "--strict", str(app), timeout=15)
        return app
    except subprocess.CalledProcessError as error:
        if error.cmd[0] == "/usr/bin/xcodebuild":
            details = (BASE / "xcodebuild.log").read_text(errors="replace")
            check_signing_errors(details)
        raise
    finally:
        for cached, backup in backups:
            if not cached.exists():
                backup.rename(cached)


def installed_app(config, work):
    apps = device_info(config, "apps", work, "--bundle-id", config["bundle"])["apps"]
    app = next((entry for entry in apps if entry["bundleIdentifier"] == config["bundle"]), None)
    if app is None or not app["builtByDeveloper"]:
        raise ManualAction("app", "iPhone 上找不到开发版「播客」。请确认设备和安装的 App 版本。")
    clear_notice("app")
    return app


def app_is_running(config, url, work):
    executable = unquote(urlsplit(url).path).rstrip("/") + "/Podcast"
    processes = device_info(config, "processes", work)["runningProcesses"]
    return any(unquote(urlsplit(process["executable"]).path) == executable
               for process in processes if process.get("executable"))


NAME = 'Podcast'


def components(app, config):
    if NAME == 'IslandWeather':
        yield app / 'PlugIns/Forecast.appex', dict(config, bundle=config['bundle'] + '.forecast')
    yield app, config


def verify_bundle(app, config):
    dates = []
    for part, cfg in components(app, config):
        data = profile(part / 'embedded.mobileprovision')
        validate(data, cfg)
        info = plistlib.loads((part / 'Info.plist').read_bytes())
        if info['CFBundleIdentifier'] != cfg['bundle']:
            raise ValueError('Unexpected bundle')
        certs = [hashlib.sha1(c).hexdigest() for c in data['DeveloperCertificates']]
        requirement = 'anchor apple generic and (' + ' or '.join('certificate leaf = H"' + c + '"' for c in certs) + ')'
        run('/usr/bin/codesign', '--verify', '--strict', '-R', '=' + requirement, str(part))
        dates.append(expiry(data))
    return min(dates)


def save(state):
    temp = BASE / 'installed.next'
    temp.write_text(json.dumps(state) + '\n')
    temp.replace(STATE)


def capture(config, work, installed, local=None):
    key = str(uuid.UUID(Path(urlsplit(installed['url']).path).parent.name)).upper()
    directory = work / 'capture'
    directory.mkdir()
    app = directory / (NAME + '.app')
    if local:
        shutil.copytree(local, app, symlinks=True)
    else:
        run('/usr/bin/xcrun', 'devicectl', 'device', 'copy', 'from',
            '--device', config['device_udid'], '--domain-type', 'appDataContainer',
            '--domain-identifier', config['bundle'], '--source',
            'Library/Caches/DevelopmentSigning/' + key + '/' + app.name,
            '--destination', str(app), '--timeout', '90', env=xcode_environment(config), timeout=100)
    nested = app / app.name
    if not local and nested.is_dir() and not nested.is_symlink() and not app.is_symlink():
        app = nested.rename(directory / 'received.app')
        shutil.rmtree(directory / (NAME + '.app'))
        app = app.rename(directory / (NAME + '.app'))
    for item in [app, *app.rglob('*')]:
        if item.is_symlink():
            raise ValueError('Unexpected symlink in development build')
    for part, _ in components(app, config):
        (part / part.stem).chmod(0o755)
    expires = verify_bundle(app, config)
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    if (installed['version'], installed['bundleVersion']) != (info['CFBundleShortVersionString'], info['CFBundleVersion']):
        raise ValueError('Build mismatch')
    if installed_app(config, work)['url'] != installed['url']:
        raise ValueError('App changed during capture')
    previous = json.loads(STATE.read_text())
    archive = 'build-' + uuid.uuid4().hex
    directory.rename(BASE / archive)
    state = dict(url=installed['url'], expires=expires.isoformat(), archive=archive,
                 last_install_day=previous.get('last_install_day'))
    save(state)
    old = previous.get('archive', '')
    if old.startswith('build-') and '/' not in old:
        shutil.rmtree(BASE / old, ignore_errors=True)
    log('Saved verified installed build for future renewals.')


def resign(config, work, state, donor):
    original = BASE / state['archive'] / (NAME + '.app')
    verify_bundle(original, config)
    app = work / original.name
    shutil.copytree(original, app)
    for part, cfg in components(app, config):
        fresh = donor / part.relative_to(app)
        provisioning = fresh / 'embedded.mobileprovision'
        data = profile(provisioning)
        validate(data, cfg)
        identities = run('/usr/bin/security', 'find-identity', '-v', '-p', 'codesigning', capture_output=True).stdout.decode()
        identity = next(h for h in (hashlib.sha1(c).hexdigest().upper() for c in data['DeveloperCertificates']) if h in identities)
        def entitlements(bundle):
            result = run('/usr/bin/codesign', '-d', '--entitlements', ':-', str(bundle), capture_output=True)
            return plistlib.loads(result.stdout)
        if entitlements(part) != entitlements(fresh):
            raise ManualAction("capabilities", "播客的签名权限已变更。请用当前版本重新配置续签项目。")
        clear_notice("capabilities")
        shutil.copyfile(provisioning, part / provisioning.name)
        run('/usr/bin/codesign', '--force', '--sign', identity,
            '--preserve-metadata=identifier,entitlements,flags', '--generate-entitlement-der', str(part), timeout=60)
    verify_bundle(app, config)
    return app


def main(prepare_only, record=None):
    config = json.loads((BASE / "config.json").read_text())
    installed_state = json.loads(STATE.read_text())
    if record or not prepare_only:
        with tempfile.TemporaryDirectory(dir=BASE) as path:
            work = Path(path)
            installed = installed_app(config, work)
            if record or installed['url'] != installed_state['url']:
                capture(config, work, installed, record)
                return
    old_expiry = dt.datetime.fromisoformat(installed_state["expires"])
    now = dt.datetime.now(dt.timezone.utc)
    remaining = old_expiry - now
    today = now.astimezone().date().isoformat()
    minimum_expiry = max(old_expiry, now + dt.timedelta(days=6))
    log(f"Installed profile expires {old_expiry.astimezone().isoformat(timespec='seconds')}.")
    if not prepare_only and installed_state.get("last_install_day") == today:
        log("Today's signed installation is already recorded.")
        return

    if not prepare_only and not signing_guard.due(remaining):
        log("签名有效期超过 72 小时，本次无需构建。")
        return
    urgent = remaining <= dt.timedelta(hours=24)

    with tempfile.TemporaryDirectory(prefix="renew-", dir=BASE) as path:
        work = Path(path)
        if not prepare_only and not urgent and app_is_running(config, installed_state["url"], work):
            log("Podcast is running. Will try again at the next scheduled check.")
            return

        if not prepare_only and urgent:
            log("The profile has at most 24 hours left. Proceeding with an urgent renewal.")

        with signing_guard.signing_session(BASE, log):
            donor = checked_build(config, work, minimum_expiry)
        app = resign(config, work, installed_state, donor)
        new_path = app / "embedded.mobileprovision"
        new_profile = profile(new_path)
        validate(new_profile, config)
        new_expiry = expiry(new_profile)
        log(f"Candidate profile expires {new_expiry.astimezone().isoformat(timespec='seconds')}.")
        if new_expiry <= minimum_expiry:
            raise ValueError("Xcode did not return a sufficiently newer profile; no installation performed")
        if prepare_only:
            log("Verified a newer signed candidate. Test mode did not change the iPhone.")
            return

        installed_url = installed_state["url"]
        if installed_app(config, work)["url"] != installed_url:
            raise ValueError("The installed app changed during signing. Installation skipped")
        if not urgent and app_is_running(config, installed_url, work):
            log("Podcast started during signing. Deferring installation.")
            return
        run("/usr/bin/xcrun", "devicectl", "device", "install", "app",
            "--device", config["device_udid"], "--timeout", "120", str(app),
            env=xcode_environment(config), timeout=135)
        refreshed = installed_app(config, work)
        app_url = refreshed["url"]
        info = plistlib.loads((app / "Info.plist").read_bytes())
        if (app_url == installed_url or refreshed["version"] != info["CFBundleShortVersionString"]
                or refreshed["bundleVersion"] != info["CFBundleVersion"]):
            raise ValueError("未能核实手机上新安装的版本，请检查安装记录。")
        new_state = BASE / "installed.next"
        new_state.write_text(json.dumps({
            "expires": new_expiry.isoformat(),
            "archive": installed_state["archive"],
            "url": app_url,
            "last_install_day": dt.datetime.now().astimezone().date().isoformat(),
        }) + "\n")
        new_state.replace(STATE)
        clear_notice("urgent")
        log("Renewed and installed Podcast on the paired iPhone.")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser()
    parser.add_argument("--wait-for-unlock", action="store_true", help="供定时任务使用，锁屏时等待解锁")
    parser.add_argument("--prepare-only", action="store_true", help="test signing without installing")
    parser.add_argument("--record", type=Path, help="record a known installed local build")
    args = parser.parse_args()
    with (BASE / "renew.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            log("Another signing check is already running.")
            raise SystemExit(0)
        try:
            with signing_guard.device_slot(args.wait_for_unlock, log):
                main(args.prepare_only, args.record)
        except (OSError, ValueError, KeyError, StopIteration, subprocess.SubprocessError) as error:
            log(f"Renewal deferred: {error}. See xcodebuild.log for signing details.")
            if isinstance(error, ManualAction) and not (args.prepare_only or args.record):
                notify_once(error)
            elif not (args.prepare_only or args.record):
                try:
                    expiry_time = dt.datetime.fromisoformat(json.loads(STATE.read_text())["expires"])
                    if expiry_time - dt.datetime.now(dt.timezone.utc) <= dt.timedelta(hours=24):
                        notify_once(ManualAction("urgent", "签名即将或已经过期。请解锁 Mac 并连接 iPhone，检查续签日志。"))
                except (OSError, KeyError, ValueError):
                    pass
            raise SystemExit(1)
