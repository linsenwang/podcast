#!/usr/bin/python3
"""Renew the signed Podcast app on the paired iPhone when the app is closed or its profile is nearly expired."""

import argparse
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
DEFAULT_XCODE = "/Applications/Xcode.app/Contents/Developer"
CACHE_DIRS = [
    Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles",
    Path.home() / "Library/MobileDevice/Provisioning Profiles",
]


def log(message):
    print(f"{dt.datetime.now().astimezone().isoformat(timespec='seconds')} {message}", flush=True)


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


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
        products = work / "products"
        with (BASE / "xcodebuild.log").open("w") as log_file:
            run("/usr/bin/xcodebuild", "-project", str(BASE / "source/ios/Podcast.xcodeproj"),
                "-target", "Podcast", "-sdk", "iphoneos", "-configuration", "Debug",
                f"SYMROOT={products}", f"OBJROOT={work / 'build'}",
                f'DEVELOPMENT_TEAM={config["team"]}', f'PRODUCT_BUNDLE_IDENTIFIER={config["bundle"]}',
                "-allowProvisioningUpdates", "build", stdout=log_file,
                stderr=subprocess.STDOUT, env=xcode_environment(config), timeout=600)
        app = products / "Debug-iphoneos/Podcast.app"
        run("/usr/bin/codesign", "--verify", "--strict", str(app), timeout=15)
        return app
    finally:
        for cached, backup in backups:
            if not cached.exists():
                backup.rename(cached)


def installed_app(config, work):
    apps = device_info(config, "apps", work, "--bundle-id", config["bundle"])["apps"]
    app = next((entry for entry in apps if entry["bundleIdentifier"] == config["bundle"]), None)
    if app is None or not app["builtByDeveloper"]:
        raise ValueError("Expected development build is missing on the iPhone")
    return app


def app_is_running(config, url, work):
    executable = unquote(urlsplit(url).path).rstrip("/") + "/Podcast"
    processes = device_info(config, "processes", work)["runningProcesses"]
    return any(unquote(urlsplit(process["executable"]).path) == executable
               for process in processes if process.get("executable"))


def main(prepare_only):
    config = json.loads((BASE / "config.json").read_text())
    installed_state = json.loads(STATE.read_text())
    old_expiry = dt.datetime.fromisoformat(installed_state["expires"])
    now = dt.datetime.now(dt.timezone.utc)
    remaining = old_expiry - now
    today = now.astimezone().date().isoformat()
    minimum_expiry = max(old_expiry, now + dt.timedelta(days=6))
    log(f"Installed profile expires {old_expiry.astimezone().isoformat(timespec='seconds')}.")
    if not prepare_only and installed_state.get("last_install_day") == today:
        log("Today's signed installation is already recorded.")
        return

    urgent = remaining <= dt.timedelta(hours=24)

    with tempfile.TemporaryDirectory(prefix="renew-", dir=BASE) as path:
        work = Path(path)
        if not prepare_only:
            installed = installed_app(config, work)
            if installed["url"] != installed_state["url"]:
                raise ValueError("The installed app was replaced outside this job. Update the local signing snapshot before resuming")
            if app_is_running(config, installed["url"], work) and not urgent:
                log("Podcast is running. Will try again at the next scheduled check.")
                return

        if not prepare_only and urgent:
            log("The profile has at most 24 hours left. Proceeding with an urgent renewal.")

        app = checked_build(config, work, minimum_expiry)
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
        app_url = installed_app(config, work)["url"]
        new_state = BASE / "installed.next"
        new_state.write_text(json.dumps({
            "expires": new_expiry.isoformat(),
            "url": app_url,
            "last_install_day": dt.datetime.now().astimezone().date().isoformat(),
        }) + "\n")
        new_state.replace(STATE)
        log("Renewed and installed Podcast on the paired iPhone.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--prepare-only", action="store_true", help="test signing without installing")
    args = parser.parse_args()
    with (BASE / "renew.lock").open("a") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            log("Another signing check is already running.")
            raise SystemExit(0)
        try:
            main(args.prepare_only)
        except (OSError, ValueError, KeyError, StopIteration, subprocess.SubprocessError) as error:
            log(f"Renewal deferred: {error}. See xcodebuild.log for signing details.")
            raise SystemExit(1)
