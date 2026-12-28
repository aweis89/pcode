"""`pcode browser-check` passes a working browser and says what is wrong with others."""

import json
import os
import plistlib
import subprocess
import sys
import time

import pytest

from pcode import browser_check, live_browser, live_chrome
from pcode.browser import chrome_executable

pytestmark = pytest.mark.anyio

# A mock keychain, or a real browser asks the user about theirs (`conftest`). And CI's Linux
# gives programs outside Chrome's own path no sandbox to use.
FLAGS = ["--use-mock-keychain", *(["--no-sandbox"] if sys.platform == "linux" else [])]


@pytest.fixture
def browser(monkeypatch):
    if (found := chrome_executable()) is None:
        pytest.skip("no browser to check")

    def broken_by(*flags):
        monkeypatch.setenv("PCODE_LIVE_BROWSER_ARGS", " ".join([*FLAGS, *flags]))
        return found

    return broken_by


async def test_a_working_browser_passes(browser):
    steps = []
    assert await browser_check.check(browser(), report=lambda *step: steps.append(step)) == ""
    assert len(steps) == 7 and not any(problem for _, problem in steps)


@pytest.mark.parametrize(
    ("flag", "problem"),
    [
        ("--force-device-scale-factor=1", "wrong size"),
        ("--enable-automation", "automated"),
        ("--version", "exited at startup"),
    ],
)
async def test_a_browser_that_is_not_right_says_why(browser, flag, problem):
    assert problem in await browser_check.check(browser(flag), quick=True)


async def test_an_agent_that_is_not_held_off_is_caught(browser, monkeypatch):
    monkeypatch.setattr(live_browser, "_FENCED_METHODS", set())
    assert "while the user was driving" in await browser_check.check(browser())


def _running(pid: int) -> bool:
    """Not one that has ended and only waits for its parent, or a busy init, to notice."""
    state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True)
    return state.stdout.strip()[:1] not in ("", "Z")


def test_a_stopped_check_takes_its_browser_with_it(browser, tmp_path):
    environment = os.environ | {"TMPDIR": str(tmp_path), "PCODE_BROWSER_CHROME": browser()}
    command = "import sys; from pcode.browser_check import main; main(['--json'])"
    checking = subprocess.Popen([sys.executable, "-c", command], env=environment)
    deadline = time.monotonic() + 40  # It says its version first, slowly when cold.
    while not (owners := list(tmp_path.glob("**/owner.json"))) and time.monotonic() < deadline:
        time.sleep(0.05)
    chrome = json.loads(owners[0].read_text())["chrome"]
    checking.terminate()
    checking.wait(20)
    deadline = time.monotonic() + 10
    while (running := _running(chrome)) and time.monotonic() < deadline:
        time.sleep(0.05)
    assert not running
    assert not list(tmp_path.glob("pcode-check-*"))


def test_nothing_is_left_when_the_browser_writes_on(monkeypatch, tmp_path):
    monkeypatch.setattr(browser_check.tempfile, "tempdir", str(tmp_path))
    remove, tries = browser_check.shutil.rmtree, []

    def late(folder, **options):
        remove(folder, **options)
        tries.append(folder)
        if len(tries) in (1, 3):  # A helper puts its file back, even once it was gone.
            os.mkdir(folder)

    monkeypatch.setattr(browser_check.shutil, "rmtree", late)
    with browser_check._scratch():
        pass
    assert len(tries) > 3 and not list(tmp_path.iterdir())


def test_what_settings_reads(monkeypatch, tmp_path, capsys):
    contents = tmp_path / "Vivaldi.app" / "Contents"
    (contents / "MacOS").mkdir(parents=True)
    info = {"CFBundleExecutable": "Vivaldi", "CFBundleIdentifier": "com.vivaldi.Vivaldi"}
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    (contents / "MacOS" / "Vivaldi").write_text("#!/bin/sh\n")
    (contents / "MacOS" / "Vivaldi").chmod(0o755)
    assert browser_check.main(["--quick", "--json", str(tmp_path / "Vivaldi.app")]) == 1
    said = json.loads(capsys.readouterr().out)
    assert not said["ok"] and "wrong size" in said["problem"]

    monkeypatch.setattr(live_chrome, "browser_app", lambda: "")
    monkeypatch.setattr(live_chrome, "chrome_executable", lambda: None)
    assert browser_check.main(["--json"]) == 1
    assert "Install Google Chrome or Microsoft Edge" in capsys.readouterr().out
