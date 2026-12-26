"""`pcode browser-check` passes a working browser and says what is wrong with others."""

import json
import plistlib
import sys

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
    assert len(steps) == 6 and not any(problem for _, problem in steps)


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
