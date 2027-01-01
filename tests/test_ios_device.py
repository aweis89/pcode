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
    name: str | None,
    *,
    device_type: str = "iPhone",
    reality: str = "physical",
    pairing: str = "paired",
    tunnel: str = "connected",
    transport: str = "wired",
) -> dict:
    props = {} if name is None else {"name": name}
    return {
        "hardwareProperties": {
            "udid": udid,
            "deviceType": device_type,
            "reality": reality,
        },
        "deviceProperties": props,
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
    fail_build: set[str] | None = None,
    fail_install: set[str] | None = None,
    fail_link: bool = False,
    locked_launch: dict[str, str] | None = None,
    fail_launch: set[str] | None = None,
    drain_stdin: bool = False,
) -> tuple[subprocess.CompletedProcess[str], list[str]]:
    fakes = tmp_path / "bin"
    fakes.mkdir()
    log = tmp_path / "calls.log"
    devices_json = tmp_path / "devices.json"
    devices_json.write_text(json.dumps({"result": {"devices": devices}}))
    counter = tmp_path / "link_counter"
    counter.write_text("0")
    locked_json = tmp_path / "locked.json"
    locked_json.write_text(json.dumps(locked_launch or {}))

    python = sys.executable

    def write_py_tool(name: str, body: str) -> None:
        script = fakes / f"_{name}.py"
        script.write_text(body)
        wrapper = fakes / name
        wrapper.write_text(f'#!/bin/sh\nexec "{python}" "{script}" "$@"\n')
        wrapper.chmod(0o755)

    (fakes / "shasum").write_text("#!/bin/sh\necho 0123456789ab -\n")
    (fakes / "shasum").chmod(0o755)
    write_py_tool(
        "xcodebuild",
        """import os, sys
if os.environ.get("FAKE_DRAIN_STDIN") == "1":
    sys.stdin.read()
dest = next((sys.argv[i + 1] for i, a in enumerate(sys.argv) if a == "-destination"), "")
udid = dest.split("id=", 1)[-1]
with open(os.environ["FAKE_LOG"], "a") as fh:
    fh.write(f"build {dest}\\n")
if udid in os.environ.get("FAKE_FAIL_BUILD", "").split(","):
    print(f"Signing failed for {udid}", file=sys.stderr)
    sys.exit(1)
""",
    )
    write_py_tool(
        "pcode",
        """import json, os, sys
from pathlib import Path
if os.environ.get("FAKE_FAIL_LINK") == "1":
    print(json.dumps({"error": "pcode mobile is not running"}))
    sys.exit(1)
counter = Path(os.environ["FAKE_COUNTER"])
n = int(counter.read_text()) + 1
counter.write_text(str(n))
url = ""
if "--url" in sys.argv:
    url = "&url=" + sys.argv[sys.argv.index("--url") + 1]
print(json.dumps({"link": f"pcode://connect?code=secret-{n}{url}"}))
""",
    )
    write_py_tool(
        "xcrun",
        """import json, os, shutil, sys
args = sys.argv[1:]
if args[:3] == ["devicectl", "list", "devices"]:
    out = args[args.index("--json-output") + 1]
    shutil.copy(os.environ["FAKE_DEVICES"], out)
    sys.exit(0)
if args[:4] == ["devicectl", "device", "install", "app"]:
    dev = args[args.index("--device") + 1]
    with open(os.environ["FAKE_LOG"], "a") as fh:
        fh.write(f"install {dev}\\n")
    if dev in os.environ.get("FAKE_FAIL_INSTALL", "").split(","):
        print(f"Cannot reach {dev}", file=sys.stderr)
        sys.exit(1)
    print(f"App installed on {dev}.")
    sys.exit(0)
if args[:4] == ["devicectl", "device", "process", "launch"]:
    dev = args[args.index("--device") + 1]
    link = os.environ.get("DEVICECTL_CHILD_PCODE_MOBILE_LINK", "")
    opened = os.environ.get("DEVICECTL_CHILD_PCODE_MOBILE_OPEN", "")
    suffix = f" open={opened}" if opened else ""
    with open(os.environ["FAKE_LOG"], "a") as fh:
        fh.write(f"launch {dev} {link}{suffix}\\n")
    locked = json.load(open(os.environ["FAKE_LOCKED_JSON"]))
    if dev in locked:
        print(locked[dev], file=sys.stderr)
        sys.exit(1)
    if dev in os.environ.get("FAKE_FAIL_LAUNCH", "").split(","):
        print("App signature untrusted", file=sys.stderr)
        sys.exit(1)
    print(f"Launched on {dev}.")
    sys.exit(0)
sys.exit(f"unexpected xcrun args: {args}")
""",
    )

    env = {k: v for k, v in os.environ.items() if not k.startswith("PCODE_")}
    env.update(
        {
            "HOME": str(tmp_path / "home"),
            "PATH": f"{fakes}:{os.environ.get('PATH', '/usr/bin:/bin')}",
            "PCODE_IOS_TEAM": "TEAM123456",
            "FAKE_LOG": str(log),
            "FAKE_DEVICES": str(devices_json),
            "FAKE_COUNTER": str(counter),
            "FAKE_LOCKED_JSON": str(locked_json),
            "FAKE_FAIL_BUILD": ",".join(sorted(fail_build or ())),
            "FAKE_FAIL_INSTALL": ",".join(sorted(fail_install or ())),
            "FAKE_FAIL_LINK": "1" if fail_link else "0",
            "FAKE_FAIL_LAUNCH": ",".join(sorted(fail_launch or ())),
            "FAKE_DRAIN_STDIN": "1" if drain_stdin else "0",
        }
    )
    if extra_env:
        env.update(extra_env)

    result = subprocess.run(
        [str(SCRIPT), "device"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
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
        # Unrelated entry missing hardwareProperties.udid and deviceProperties.name.
        {"hardwareProperties": {"deviceType": "appleWatch"}, "connectionProperties": {}},
    ]
    result, calls = _run_ios_device(tmp_path, devices, drain_stdin=True)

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


def test_deduplicates_udid_and_falls_back_from_blank_name(tmp_path):
    devices = [
        _device("UDID-IPAD", "   ", device_type="iPad", tunnel="disconnected", transport="wifi"),
        _device("UDID-IPAD", "   ", device_type="iPad", tunnel="connected", transport="wired"),
        _device("UDID-PHONE", None, tunnel="disconnected", transport="localNetwork"),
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
    assert "==> UDID-IPAD (UDID-IPAD)" in result.stdout
    assert "==> UDID-PHONE (UDID-PHONE)" in result.stdout


def test_pcode_ios_device_narrows_by_name_or_udid_and_forwards_mobile_env(tmp_path):
    devices = [
        _device("UDID-PHONE", "Sam’s iPhone", tunnel="disconnected", transport="localNetwork"),
        _device(
            "UDID-IPAD", "Sam’s iPad", device_type="iPad", tunnel="connected", transport="wired"
        ),
    ]
    result, calls = _run_ios_device(
        tmp_path,
        devices,
        extra_env={
            "PCODE_IOS_DEVICE": "UDID-PHONE",
            "PCODE_MOBILE_URL": "ws://host:8790",
            "PCODE_MOBILE_OPEN": "sess-42",
        },
    )

    assert result.returncode == 0, result.stderr
    assert calls == [
        "build platform=iOS,id=UDID-PHONE",
        "install UDID-PHONE",
        "launch UDID-PHONE pcode://connect?code=secret-1&url=ws://host:8790 open=sess-42",
    ]
    assert "==>" not in result.stdout


def test_pcode_ios_device_rejects_ambiguous_name(tmp_path):
    devices = [
        _device("UDID-1", "iPhone"),
        _device("UDID-2", "iPhone"),
    ]
    result, calls = _run_ios_device(tmp_path, devices, extra_env={"PCODE_IOS_DEVICE": "iPhone"})

    assert result.returncode == 1
    assert "Several devices match iPhone" in result.stderr
    assert "UDID-1" in result.stderr and "UDID-2" in result.stderr
    assert calls == []


def test_locked_device_installs_without_failing(tmp_path):
    devices = [
        _device(
            "UDID-IPAD", "Sam’s iPad", device_type="iPad", tunnel="connected", transport="wired"
        ),
        _device("UDID-PHONE", "Sam’s iPhone", tunnel="disconnected", transport="localNetwork"),
    ]
    result, calls = _run_ios_device(
        tmp_path,
        devices,
        locked_launch={
            "UDID-IPAD": "BSErrorCodeDescription = Locked",
            "UDID-PHONE": "because the device was not, or could not be, unlocked.",
        },
    )

    assert result.returncode == 0, result.stderr
    assert "Sam’s iPad is locked; app installed, not launched." in result.stdout
    assert "Sam’s iPhone is locked; app installed, not launched." in result.stdout
    assert len(calls) == 6


def test_build_failure_still_updates_other_devices(tmp_path):
    devices = [
        _device(
            "UDID-IPAD", "Sam’s iPad", device_type="iPad", tunnel="connected", transport="wired"
        ),
        _device("UDID-PHONE", "Sam’s iPhone", tunnel="disconnected", transport="localNetwork"),
    ]
    result, calls = _run_ios_device(tmp_path, devices, fail_build={"UDID-IPAD"})

    assert result.returncode == 1
    assert "Build failed for Sam’s iPad (UDID-IPAD)." in result.stderr
    assert calls == [
        "build platform=iOS,id=UDID-IPAD",
        "build platform=iOS,id=UDID-PHONE",
        "install UDID-PHONE",
        "launch UDID-PHONE pcode://connect?code=secret-1",
    ]


def test_install_failure_still_updates_other_devices(tmp_path):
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


def test_mobile_link_failure_still_installs_all_devices(tmp_path):
    devices = [
        _device(
            "UDID-IPAD", "Sam’s iPad", device_type="iPad", tunnel="connected", transport="wired"
        ),
        _device("UDID-PHONE", "Sam’s iPhone", tunnel="disconnected", transport="localNetwork"),
    ]
    result, calls = _run_ios_device(tmp_path, devices, fail_link=True)

    assert result.returncode == 1
    assert "Installed on Sam’s iPad (UDID-IPAD), but could not get a mobile link." in result.stderr
    assert (
        "Installed on Sam’s iPhone (UDID-PHONE), but could not get a mobile link." in result.stderr
    )
    assert calls == [
        "build platform=iOS,id=UDID-IPAD",
        "install UDID-IPAD",
        "build platform=iOS,id=UDID-PHONE",
        "install UDID-PHONE",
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
