"""Tests for `app/scripts/ios.sh device` multi-device installation, with a fake Xcode."""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

SCRIPT = Path(__file__).parent.parent / "app/scripts/ios.sh"


def _device(
    udid: str,
    name: str,
    *,
    device_type: str = "iPhone",
    reality: str = "physical",
    pairing: str = "paired",
    tunnel: str = "connected",
    transport: str = "wired",
) -> dict:
    return {
        "hardwareProperties": {
            "udid": udid,
            "deviceType": device_type,
            "reality": reality,
        },
        "deviceProperties": {"name": name},
        "connectionProperties": {
            "pairingState": pairing,
            "tunnelState": tunnel,
            "transportType": transport,
        },
    }


def _run_ios_device(
    tmp_path: Path,
    devices: list[dict],
    *,
    extra_env: dict[str, str] | None = None,
    fail_install: set[str] | None = None,
    locked_launch: set[str] | None = None,
    fail_launch: set[str] | None = None,
) -> tuple[subprocess.CompletedProcess[str], list[str]]:
    fakes = tmp_path / "bin"
    fakes.mkdir()
    log = tmp_path / "calls.log"
    devices_json = tmp_path / "devices.json"
    devices_json.write_text(json.dumps({"result": {"devices": devices}}))
    counter = tmp_path / "link_counter"
    counter.write_text("0")

    python = sys.executable

    (fakes / "shasum").write_text("#!/bin/sh\necho 0123456789ab -\n")
    (fakes / "xcodebuild").write_text(
        f"""#!{python}
import os, sys
dest = next((sys.argv[i + 1] for i, a in enumerate(sys.argv) if a == "-destination"), "")
with open(os.environ["FAKE_LOG"], "a") as fh:
    fh.write(f"build {{dest}}\\n")
"""
    )
    (fakes / "pcode").write_text(
        f"""#!{python}
import json, os, sys
from pathlib import Path
counter = Path(os.environ["FAKE_COUNTER"])
n = int(counter.read_text()) + 1
counter.write_text(str(n))
print(json.dumps({{"link": f"pcode://connect?code=secret-{{n}}"}}))
"""
    )
    (fakes / "xcrun").write_text(
        f"""#!{python}
import os, shutil, sys
args = sys.argv[1:]
if args[:3] == ["devicectl", "list", "devices"]:
    out = args[args.index("--json-output") + 1]
    shutil.copy(os.environ["FAKE_DEVICES"], out)
    sys.exit(0)
if args[:4] == ["devicectl", "device", "install", "app"]:
    dev = args[args.index("--device") + 1]
    with open(os.environ["FAKE_LOG"], "a") as fh:
        fh.write(f"install {{dev}}\\n")
    if dev in os.environ.get("FAKE_FAIL_INSTALL", "").split(","):
        print(f"Cannot reach {{dev}}", file=sys.stderr)
        sys.exit(1)
    print(f"App installed on {{dev}}.")
    sys.exit(0)
if args[:4] == ["devicectl", "device", "process", "launch"]:
    dev = args[args.index("--device") + 1]
    link = os.environ.get("DEVICECTL_CHILD_PCODE_MOBILE_LINK", "")
    with open(os.environ["FAKE_LOG"], "a") as fh:
        fh.write(f"launch {{dev}} {{link}}\\n")
    if dev in os.environ.get("FAKE_LOCKED_LAUNCH", "").split(","):
        print("BSErrorCodeDescription = Locked", file=sys.stderr)
        sys.exit(1)
    if dev in os.environ.get("FAKE_FAIL_LAUNCH", "").split(","):
        print("App signature untrusted", file=sys.stderr)
        sys.exit(1)
    print(f"Launched on {{dev}}.")
    sys.exit(0)
sys.exit(f"unexpected xcrun args: {{args}}")
"""
    )
    for binary in fakes.iterdir():
        binary.chmod(0o755)

    env = {k: v for k, v in os.environ.items() if not k.startswith("PCODE_")}
    env.update(
        {
            "HOME": str(tmp_path / "home"),
            "PATH": f"{fakes}:{os.environ.get('PATH', '/usr/bin:/bin')}",
            "PCODE_IOS_TEAM": "TEAM123456",
            "FAKE_LOG": str(log),
            "FAKE_DEVICES": str(devices_json),
            "FAKE_COUNTER": str(counter),
            "FAKE_FAIL_INSTALL": ",".join(sorted(fail_install or ())),
            "FAKE_LOCKED_LAUNCH": ",".join(sorted(locked_launch or ())),
            "FAKE_FAIL_LAUNCH": ",".join(sorted(fail_launch or ())),
        }
    )
    if extra_env:
        env.update(extra_env)

    result = subprocess.run([str(SCRIPT), "device"], env=env, capture_output=True, text=True)
    calls = log.read_text().splitlines() if log.exists() else []
    return result, calls


def test_updates_all_reachable_devices_wired_first_with_unique_links(tmp_path):
    devices = [
        _device("UDID-PHONE", "Sam’s iPhone", tunnel="disconnected", transport="localNetwork"),
        _device(
            "UDID-IPAD", "Sam’s iPad", device_type="iPad", tunnel="connected", transport="wired"
        ),
        _device("UDID-OFFLINE", "Old iPhone", tunnel="unavailable", transport="localNetwork"),
        _device("UDID-UNPAIRED", "Guest iPad", device_type="iPad", pairing="unpaired"),
        _device("UDID-SIM", "Sim iPhone", reality="simulated"),
    ]
    result, calls = _run_ios_device(tmp_path, devices)

    assert result.returncode == 0, result.stderr
    assert calls == [
        "build platform=iOS,id=UDID-IPAD",
        "install UDID-IPAD",
        "launch UDID-IPAD pcode://connect?code=secret-1",
        "build platform=iOS,id=UDID-PHONE",
        "install UDID-PHONE",
        "launch UDID-PHONE pcode://connect?code=secret-2",
    ]
    assert "==> Sam’s iPad (UDID-IPAD)" in result.stdout
    assert "==> Sam’s iPhone (UDID-PHONE)" in result.stdout


def test_pcode_ios_device_narrows_to_single_device(tmp_path):
    devices = [
        _device("UDID-PHONE", "Sam’s iPhone", tunnel="disconnected", transport="localNetwork"),
        _device(
            "UDID-IPAD", "Sam’s iPad", device_type="iPad", tunnel="connected", transport="wired"
        ),
    ]
    result, calls = _run_ios_device(
        tmp_path, devices, extra_env={"PCODE_IOS_DEVICE": "Sam’s iPhone"}
    )

    assert result.returncode == 0, result.stderr
    assert calls == [
        "build platform=iOS,id=UDID-PHONE",
        "install UDID-PHONE",
        "launch UDID-PHONE pcode://connect?code=secret-1",
    ]
    assert "==>" not in result.stdout


def test_locked_device_installs_without_failing(tmp_path):
    devices = [
        _device(
            "UDID-IPAD", "Sam’s iPad", device_type="iPad", tunnel="connected", transport="wired"
        ),
        _device("UDID-PHONE", "Sam’s iPhone", tunnel="disconnected", transport="localNetwork"),
    ]
    result, calls = _run_ios_device(tmp_path, devices, locked_launch={"UDID-PHONE"})

    assert result.returncode == 0, result.stderr
    assert "Sam’s iPhone is locked; app installed, not launched." in result.stdout
    assert len(calls) == 6


def test_failure_on_one_device_still_updates_others_and_exits_nonzero(tmp_path):
    devices = [
        _device(
            "UDID-IPAD", "Sam’s iPad", device_type="iPad", tunnel="connected", transport="wired"
        ),
        _device("UDID-PHONE", "Sam’s iPhone", tunnel="disconnected", transport="localNetwork"),
    ]
    result, calls = _run_ios_device(tmp_path, devices, fail_install={"UDID-IPAD"})

    assert result.returncode == 1
    assert "Install failed for Sam’s iPad (UDID-IPAD)." in result.stderr
    assert calls == [
        "build platform=iOS,id=UDID-IPAD",
        "install UDID-IPAD",
        "build platform=iOS,id=UDID-PHONE",
        "install UDID-PHONE",
        "launch UDID-PHONE pcode://connect?code=secret-1",
    ]


def test_non_locked_launch_failure_still_fails(tmp_path):
    devices = [_device("UDID-IPAD", "Sam’s iPad", device_type="iPad")]
    result, _ = _run_ios_device(tmp_path, devices, fail_launch={"UDID-IPAD"})

    assert result.returncode == 1
    assert "App signature untrusted" in result.stderr
    assert "Launch failed for Sam’s iPad (UDID-IPAD)." in result.stderr


def test_no_reachable_devices_errors(tmp_path):
    devices = [_device("UDID-OFFLINE", "Old iPhone", tunnel="unavailable")]
    result, calls = _run_ios_device(tmp_path, devices)

    assert result.returncode == 1
    assert "No paired iPhone or iPad" in result.stderr
    assert calls == []
