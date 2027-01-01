#!/usr/bin/python3
"""Configure the macOS user agent for a development build already on an iPhone."""

import argparse
import uuid
from pathlib import Path
import json
import os
import plistlib
import shutil
import subprocess
import tempfile

from renew import verify_bundle, DEFAULT_XCODE, expiry, installed_app, profile, run, validate

REPO = Path(__file__).resolve().parents[2]
BASE = Path.home() / "Library/Application Support/PodcastSigning"
LABEL = "com.yangqian.podcast-signing"


def setup(args):
    app = args.installed_build.resolve(strict=True)
    run("/usr/bin/codesign", "--verify", "--strict", str(app))
    signing_profile = profile(app / "embedded.mobileprovision")
    info = plistlib.loads((app / "Info.plist").read_bytes())
    config = {
        "bundle": info["CFBundleIdentifier"],
        "team": signing_profile["TeamIdentifier"][0],
        "device_udid": args.device_udid,
        "developer_dir": str(args.developer_dir.resolve(strict=True)),
    }
    validate(signing_profile, config)

    os.umask(0o077)
    BASE.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="setup-", dir=BASE) as directory:
        work = Path(directory)
        installed = installed_app(config, work)
        if (installed["version"], installed["bundleVersion"]) != (
                info["CFBundleShortVersionString"], info["CFBundleVersion"]):
            raise ValueError("The supplied build version does not match the installed app")

        snapshot = work / "source"
        snapshot.mkdir()
        archive = run("/usr/bin/git", "-C", str(REPO), "archive", args.revision,
                      "ios", "www/index.html", "www/style.css", "www/app.js",
                      capture_output=True)
        run("/usr/bin/tar", "-x", "-C", str(snapshot), input=archive.stdout)

        bundle_archive = "build-" + uuid.uuid4().hex
        packaged = work / bundle_archive / app.name
        shutil.copytree(app, packaged)
        valid_until = verify_bundle(packaged, config)
        packaged.parent.rename(BASE / bundle_archive)
        agents = Path.home() / "Library/LaunchAgents"
        agents.mkdir(parents=True, exist_ok=True)
        agent = agents / f"{LABEL}.plist"
        domain = f"gui/{os.getuid()}"
        service = f"{domain}/{LABEL}"
        status = subprocess.run(["/bin/launchctl", "print", service], capture_output=True)
        if status.returncode == 0:
            run("/bin/launchctl", "bootout", service)

        previous_source = BASE / "source"
        if previous_source.exists():
            previous_source.rename(work / "previous-source")
        snapshot.rename(previous_source)
        for script in ("signing_guard.py", "renew.py"):
            shutil.copyfile(Path(__file__).with_name(script), BASE / script)
        (BASE / "config.json").write_text(json.dumps(config) + "\n")
        provisioned_at = signing_profile["CreationDate"]
        installed_day = provisioned_at.replace(tzinfo=expiry(signing_profile).tzinfo).astimezone().date()
        (BASE / "installed.json").write_text(json.dumps({
            "expires": valid_until.isoformat(),
            "archive": bundle_archive,
            "url": installed["url"],
            "last_install_day": installed_day.isoformat(),
        }) + "\n")
        log_path = str(BASE / "renewal.log")
        agent.write_bytes(plistlib.dumps({
            "Label": LABEL,
            "ProgramArguments": ["/usr/bin/python3", str(BASE / "renew.py"), "--wait-for-unlock"],
            "RunAtLoad": True,
            "StartCalendarInterval": [{"Hour": hour, "Minute": 0} for hour in range(6, 23, 2)],
            "StandardOutPath": log_path,
            "StandardErrorPath": log_path,
            "WorkingDirectory": str(BASE),
        }))
        run("/bin/launchctl", "enable", service)
        run("/bin/launchctl", "bootstrap", domain, str(agent))
    print(f"Enabled {LABEL}. See {log_path}.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device-udid", required=True, help="iPhone hardware UDID from Xcode")
    parser.add_argument("--installed-build", required=True, type=Path,
                        help="path to the signed .app already installed on the iPhone")
    parser.add_argument("--revision", default="HEAD",
                        help="Git revision corresponding to the installed build (default: HEAD)")
    parser.add_argument("--developer-dir", default=Path(DEFAULT_XCODE), type=Path)
    try:
        setup(parser.parse_args())
    except (OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        parser.exit(1, f"Setup failed: {error}\n")
