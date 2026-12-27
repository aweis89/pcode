"""Swift builds on GitHub's Macs, and falling back to this one (app/scripts/remote_mac.py)."""

import importlib.util
import os
import subprocess
import sys
from pathlib import Path

import pytest

SCRIPT = Path(__file__).parent.parent / "app/scripts/remote_mac.py"
spec = importlib.util.spec_from_file_location("remote_mac", SCRIPT)
remote_mac = importlib.util.module_from_spec(spec)
spec.loader.exec_module(remote_mac)


def git(repo, *arguments):
    return subprocess.run(
        ["git", *arguments], cwd=repo, check=True, capture_output=True, text=True
    ).stdout.strip()


@pytest.fixture
def checkout(tmp_path, monkeypatch):
    """A checkout one commit behind origin/master, with work of its own."""
    repo = tmp_path / "repo"
    repo.mkdir()
    git(repo, "init", "-q", "-b", "work")
    git(repo, "config", "user.email", "me@example.com")
    git(repo, "config", "user.name", "me")
    others = ["tests/data/x.json", "scripts/swift_boundaries.py", "notes.md"]
    for name in ["app/a.swift", "app/gone.swift", "app/build-kept.patch", *others]:
        (repo / name).parent.mkdir(parents=True, exist_ok=True)
        (repo / name).write_text("old\n")
    git(repo, "add", ".")
    git(repo, "commit", "-qm", "base")
    (repo / "notes.md").write_text("new on master\n")
    git(repo, "commit", "-qam", "master moves on")
    git(repo, "update-ref", "refs/remotes/origin/master", "HEAD")
    git(repo, "reset", "-q", "--hard", "HEAD~1")
    monkeypatch.setattr(remote_mac, "REPO", repo)
    return repo


def test_a_snapshot_has_the_app_as_it_is_and_nothing_else(checkout, monkeypatch):
    monkeypatch.setenv("GIT_AUTHOR_EMAIL", "work@example.com")
    (checkout / ".git/info/exclude").write_text("build-*\n*.log\n")
    (checkout / "app/a.swift").write_text("edited\n")
    (checkout / "app/gone.swift").unlink()
    (checkout / "app/new.swift").write_text("untracked\n")
    (checkout / "app/ignored.log").write_text("mine\n")
    (checkout / "private.md").write_text("mine\n")
    git(checkout, "add", "private.md")
    commit = remote_mac.snapshot()
    files = git(checkout, "ls-tree", "-r", "--name-only", commit).splitlines()
    # A tracked file stays even though an ignore rule matches its name.
    others = ["notes.md", "scripts/swift_boundaries.py", "tests/data/x.json"]
    assert files == ["app/a.swift", "app/build-kept.patch", "app/new.swift", *others]
    assert git(checkout, "show", f"{commit}:app/a.swift") == "edited"
    assert git(checkout, "show", f"{commit}:notes.md") == "new on master"
    who = git(checkout, "show", "-s", "--format=%ae %ce", commit)
    assert who == "me@example.com me@example.com"
    assert git(checkout, "diff", "--cached", "--name-only") == "private.md"  # As it was.


def job(conclusion, **steps):
    named = [{"name": name, "conclusion": result} for name, result in steps.items()]
    return {"conclusion": conclusion, "steps": named}


def test_only_the_build_itself_can_fail():
    assert remote_mac.verdict(job("success", Test="success")) == 0
    assert remote_mac.verdict(job("failure", Test="failure")) == 1
    for broken in (job("failure", Checkout="failure"), job("cancelled"), job("failure")):
        with pytest.raises(remote_mac.Unavailable):
            remote_mac.verdict(broken)


def test_the_log_shows_the_step_with_paths_of_this_checkout():
    slot = "/Users/runner/Library/Caches/pcode/build-slots/1/src/app/macos/A.swift:3: error: no"
    log = "\n".join(
        f"2026-12-27T00:00:00.0Z {line}"
        for line in [
            "##[group]Run actions/checkout@v7",
            "fetching",
            "##[group]Run app/scripts/build.sh --test --",
            slot,
            "/Users/runner/work/pcode/pcode/app/B.swift",
            "##[group]Run du -sh",
            "4G",
        ]
    )
    shown = remote_mac.excerpt(log, "Test", Path("/here"))
    assert shown == "/here/app/macos/A.swift:3: error: no\n/here/app/B.swift"


def started(tmp_path, **env):
    """Run the script with a `gh` and `git` that can't reach GitHub."""
    for name in ("gh", "git"):
        (tmp_path / name).write_text("#!/bin/sh\necho no network >&2\nexit 1\n")
        (tmp_path / name).chmod(0o755)
    environment = {key: value for key, value in os.environ.items() if key != "CI"}
    environment |= {"PATH": f"{tmp_path}:{environment['PATH']}"} | env
    return subprocess.run(
        [sys.executable, SCRIPT, "app-test", "ATests", "--", "/bin/sh", "-c", "echo here; exit 3"],
        env=environment,
        capture_output=True,
        text=True,
    )


def test_it_builds_here_when_github_cannot(tmp_path):
    done = started(tmp_path)
    assert (done.returncode, done.stdout) == (3, "here\n")
    assert "no network; building on this Mac" in done.stderr
    done = started(tmp_path, PCODE_BUILD_ON="github")
    assert (done.returncode, done.stdout) == (1, "")
    done = started(tmp_path, PCODE_BUILD_ON="local")
    assert (done.returncode, done.stdout, done.stderr) == (3, "here\n", "")


def test_no_free_mac_cancels_the_run_and_deletes_its_branch(monkeypatch):
    ran = []
    monkeypatch.setattr(remote_mac, "run", lambda *command, **_: ran.append(command) or "")

    def start(remote):
        remote.pushed, remote.run_id = True, "7"

    monkeypatch.setattr(remote_mac.Remote, "start", start)
    monkeypatch.setattr(remote_mac.Remote, "job", lambda self: {"status": "queued"})
    monkeypatch.setattr(remote_mac.time, "sleep", lambda seconds: None)
    with pytest.raises(remote_mac.Unavailable, match="no Mac was free"):
        remote_mac.on_github("app-test", "", 0)
    assert ran[0] == ("gh", "run", "cancel", "7")
    assert ran[1][:4] == ("git", "push", "--quiet", "origin") and ran[1][4].startswith(":refs/")
