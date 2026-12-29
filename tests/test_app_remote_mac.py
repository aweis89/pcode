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
    (repo / "app/a.swift").write_text("theirs\n")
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
    assert remote_mac.verdict(job("failure", Build="failure")) == 1
    for broken in (
        job("failure", Checkout="failure"),
        job("failure", Build="success", Pack="failure"),
        job("cancelled"),
        job("failure"),
    ):
        with pytest.raises(remote_mac.Unavailable):
            remote_mac.verdict(broken)


def test_the_log_shows_the_step_with_paths_of_this_checkout():
    slot = "/Users/runner/Library/Caches/pcode/build-slots/1/src/app/macos/A.swift:3: error: no"
    log = "\n".join(
        f"2026-12-27T00:00:00.0Z {line}"
        for line in [
            "##[group]Run actions/checkout@v7",
            "##[endgroup]",
            "fetching",
            "##[group]Run sh -fc '... app/scripts/build.sh --test -- \"$@\"' --",
            "shell: /bin/bash -e {0}",
            "env:",
            "  ONLY: FooTests",
            "##[endgroup]",
            slot,
            "/Users/runner/work/pcode/pcode/app/B.swift",
            "##[group]Run du -sh",
            "##[endgroup]",
            "4G",
        ]
    )
    shown = remote_mac.excerpt(log, Path("/here"))
    assert shown == "/here/app/macos/A.swift:3: error: no\n/here/app/B.swift"


def test_the_caller_builds_when_github_cannot(tmp_path):
    for name in ("gh", "git"):
        (tmp_path / name).write_text("#!/bin/sh\necho no network >&2\nexit 1\n")
        (tmp_path / name).chmod(0o755)
    environment = {key: value for key, value in os.environ.items() if key != "CI"}
    environment["PATH"] = f"{tmp_path}:{environment['PATH']}"

    def ask(where):
        done = subprocess.run(
            [sys.executable, SCRIPT, "test", "ATests"],
            env=environment | {"PCODE_BUILD_ON": where},
            capture_output=True,
            text=True,
        )
        return done.returncode, done.stderr

    status, said = ask("auto")
    assert status == 75 and "no network; building on this Mac" in said
    status, said = ask("github")
    assert status == 1 and "no network" in said
    assert ask("local") == (75, "")


@pytest.fixture
def github(monkeypatch):
    """GitHub, whose runs get the status `statuses` gives them; what was run is in `ran`."""
    ran, statuses, clock = [], {}, [0.0]

    def run(*command, **_):
        ran.append(command)
        if command[:3] == ("gh", "run", "view"):
            return "https://run"
        asked = sum("POST" in earlier for earlier in ran)
        if "/runs?branch=" in command[-3]:
            return "\n".join(str(number) for number in range(asked, 0, -1))
        if command[-1].endswith("/jobs"):
            status = statuses.get(asked, {"status": "queued", "conclusion": None})
            skipped = {"status": "completed", "conclusion": "skipped"}
            return remote_mac.json.dumps({"jobs": [skipped, {"id": 9, "steps": []} | status]})
        return (
            "2026Z ##[group]Run app/scripts/build.sh\n2026Z ##[endgroup]\n2026Z built"
            if "/logs" in command[2]
            else ""
        )

    monkeypatch.setattr(remote_mac, "run", run)
    monkeypatch.setattr(remote_mac, "snapshot", lambda: "c0ffee")
    monkeypatch.setattr(remote_mac.time, "monotonic", lambda: clock[0])
    monkeypatch.setattr(
        remote_mac.time, "sleep", lambda seconds: clock.__setitem__(0, clock[0] + seconds)
    )
    return ran, statuses


def cancelled(ran):
    return [command[3] for command in ran if command[:3] == ("gh", "run", "cancel")]


def deletes_branch(command):
    return command[:2] == ("git", "push") and command[-1].startswith(":refs/heads/remote-mac/")


def test_no_free_mac_cancels_every_run_and_deletes_the_branch(github):
    ran, _ = github
    with pytest.raises(remote_mac.Unavailable, match="no Mac was free"):
        remote_mac.on_github("test", "", 60)
    assert cancelled(ran) == ["1", "2", "3"]
    assert deletes_branch(ran[-1])


def test_a_mac_got_by_asking_again_runs_the_build(github, capsys):
    ran, statuses = github
    statuses[2] = {"status": "completed", "conclusion": "success"}
    assert remote_mac.on_github("build-debug", "", 60) == 0
    assert capsys.readouterr().out == "built\n"
    assert cancelled(ran) == ["1"] and deletes_branch(ran[-1])


def test_a_run_that_hangs_is_cancelled_so_the_caller_can_build(github):
    ran, statuses = github
    statuses[1] = {"status": "in_progress", "conclusion": None}
    with pytest.raises(remote_mac.Unavailable, match="15 minutes"):
        remote_mac.on_github("test", "", 60)
    assert cancelled(ran) == ["1"] and deletes_branch(ran[-1])


@pytest.mark.parametrize(
    ("arguments", "env", "limit"),
    [
        (["test"], {}, 900),
        (["ios-test"], {}, 300),
        (["ios-test"], {"PCODE_REMOTE_LIMIT": "60"}, 60),
        (["ios-test"], {"PCODE_BUILD_ON": "github"}, remote_mac.RUN_SECONDS),
    ],
)
def test_how_long_a_run_may_take(arguments, env, limit, monkeypatch):
    for name in ("CI", "PCODE_BUILD_ON", "PCODE_REMOTE_LIMIT"):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("PCODE_BUILD_ON", "auto")
    for name, value in env.items():
        monkeypatch.setenv(name, value)
    limits = []
    monkeypatch.setattr(remote_mac, "on_github", lambda *given: limits.append(given[-1]) or 0)
    monkeypatch.setattr(remote_mac.signal, "signal", lambda *_: None)
    assert remote_mac.main(arguments) == 0 and limits == [limit]


def test_immediately_cancelled_run_is_retried_within_wait(github):
    ran, statuses = github
    statuses[1] = {"status": "completed", "conclusion": "cancelled"}
    statuses[2] = {"status": "completed", "conclusion": "success"}
    assert remote_mac.on_github("test", "", 60) == 0
    assert cancelled(ran) == [] and deletes_branch(ran[-1])


def test_logs_retry_and_fallback_keep_finished_verdict(github, monkeypatch, capsys):
    _, statuses = github
    statuses[1] = {
        "status": "completed",
        "conclusion": "failure",
        "steps": [{"name": "Test", "conclusion": "failure"}],
    }
    orig_run = remote_mac.run
    log_calls = 0

    def flaky_logs(*command, **kw):
        nonlocal log_calls
        if "/logs" in command[2]:
            log_calls += 1
            if log_calls < 3:
                raise remote_mac.Unavailable("404 not archived yet")
        return orig_run(*command, **kw)

    monkeypatch.setattr(remote_mac, "run", flaky_logs)
    assert remote_mac.on_github("test", "", 60) == 1
    assert log_calls == 3 and capsys.readouterr().out == "built\n"


def test_fetch_replaces_existing_custom_bundle_without_clobbering_neighbor(tmp_path, monkeypatch):
    neighbor = tmp_path / "Pcode.app"
    neighbor.mkdir()
    (neighbor / "keep").write_text("mine")
    dest = tmp_path / "Other.app"
    dest.mkdir()
    (dest / "stale").write_text("old")

    def fake_run(*command, **_):
        if command[:3] == ("gh", "run", "download"):
            (Path(command[command.index("-D") + 1]) / "Pcode.zip").write_text("zip")
        elif command[0] == "ditto":
            out = Path(command[-1]) / "Pcode.app"
            out.mkdir()
            (out / "fresh").write_text("new")
        return ""

    monkeypatch.setattr(remote_mac, "run", fake_run)
    remote = remote_mac.Remote("build-debug", "")
    remote.done = "42"
    remote.fetch(dest)
    assert (neighbor / "keep").read_text() == "mine"
    assert (dest / "fresh").read_text() == "new" and not (dest / "stale").exists()


def test_invalid_build_config_shows_usage():
    with pytest.raises(SystemExit) as error:
        remote_mac.main(["build", "typo"])
    assert "remote_mac.py" in str(error.value)


@pytest.mark.parametrize(
    "args", [["test"], ["ios-test"], ["build", "debug"], ["build", "release", "out.app"]]
)
def test_default_never_contacts_github(args, monkeypatch):
    monkeypatch.delenv("CI", raising=False)
    monkeypatch.delenv("PCODE_BUILD_ON", raising=False)
    monkeypatch.setattr(remote_mac, "on_github", lambda *_: pytest.fail("unexpected remote build"))
    assert remote_mac.main(args) == remote_mac.BUILD_HERE
