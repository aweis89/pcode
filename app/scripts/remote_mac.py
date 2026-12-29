#!/usr/bin/env python3
"""Compile or test the Swift apps on one of GitHub's Macs, when one is free.

    remote_mac.py test [SUITE[/test()] ...]      Pcode.app's tests
    remote_mac.py build debug|release [DEST.app] Pcode.app, put at DEST, not yet signed
    remote_mac.py ios-test                       the iPhone app's tests

build.sh and ios.sh ask it first, since compiling loads a machine for minutes and several
sessions want it at once. The checkout's app sources, uncommitted edits included, go to a
throwaway branch, and the `app-tests` workflow runs on that. It prints the build's output
and exits with its result, or with 75 when the caller should build on this Mac: GitHub has
no Mac within a short wait, can't be reached, takes far longer than usual, or failed at
anything but the build itself.

The repository is public, so the branch is too, until it is deleted at the end. It holds
only `PATHS`, on top of origin/master: nothing else of the checkout leaves this machine.

Env:
  PCODE_BUILD_ON        "local" to build here, "github" to never do so (default: either)
  PCODE_REMOTE_WAIT     seconds to try for a Mac before building here (default 90)
  PCODE_REMOTE_LIMIT    seconds a run may then take before building here (default 900, or
                        300 for ios-test)
"""

from __future__ import annotations

import json
import os
import re
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
WORKFLOW = "app-tests.yml"
# What the builds read. test_sources.py imports the last one.
PATHS = ("app", "tests/data", "scripts/swift_boundaries.py")
# The workflow's steps whose failure is the code's, not the machine's.
VERDICTS = ("Build", "Test")
POLL_SECONDS = 10
BUILD_HERE = 75  # EX_TEMPFAIL, as build_slot.py has it.
# A job gets a Mac within seconds of being asked for, or else 5 or 10 minutes later, or
# never. So one that hasn't by now is cancelled and asked for again.
TRY_SECONDS = 25
# Most runs take 8 to 11 minutes, and one that hangs would take the workflow's whole hour.
LIMIT_SECONDS = 15 * 60
# These take a minute or two here, and often hang there as the simulator boots.
IOS_LIMIT_SECONDS = 5 * 60
# With nowhere else to build. Longer than the workflow's own limit: only for a run GitHub
# lost track of.
RUN_SECONDS = 90 * 60
RUNNER_CHECKOUT = "/Users/runner/work/pcode/pcode/"
RUNNER_SLOT = re.compile(r"/Users/runner/Library/Caches/pcode/build-slots/\d+/src/")


class Unavailable(Exception):
    """GitHub can't say whether the code is good; the message says why."""


def say(text: str) -> None:
    print(f"[github mac] {text}", file=sys.stderr, flush=True)


def run(
    *command: str, env: dict[str, str] | None = None, stdin: str = "", seconds: float = 120
) -> str:
    try:
        done = subprocess.run(
            command,
            cwd=REPO,
            env=env,
            input=stdin,
            capture_output=True,
            text=True,
            timeout=seconds,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Unavailable(f"{command[0]} {command[1]}: {error}") from error
    if done.returncode:
        said = (done.stderr or done.stdout).strip().splitlines()
        raise Unavailable(f"{command[0]} {command[1]}: {said[-1] if said else 'failed'}")
    return done.stdout.rstrip("\r\n")


def api(path: str, *arguments: str) -> str:
    return run("gh", "api", f"repos/{{owner}}/{{repo}}/{path}", *arguments)


def snapshot() -> str:
    """A commit of `PATHS` as they are in the checkout, on top of origin/master."""
    with tempfile.TemporaryDirectory() as folder:
        # An index of its own, so the checkout's staged changes stay as they are.
        env = os.environ | {"GIT_INDEX_FILE": str(Path(folder) / "index")}
        # From HEAD: `add` leaves out a file an ignore rule matches unless it is tracked.
        run("git", "read-tree", "HEAD", env=env)
        run("git", "add", "--all", "--", *PATHS, env=env)
        ours = run("git", "ls-files", "--stage", "--", *PATHS, env=env)
        run("git", "read-tree", "origin/master", env=env)
        # Forced, or git keeps a file that master has changed too. It touches the index only.
        run("git", "rm", "-rfq", "--cached", "--ignore-unmatch", "--", *PATHS, env=env)
        run("git", "update-index", "--index-info", env=env, stdin=ours + "\n")
        tree = run("git", "write-tree", env=env)
    # Not the environment's identity: under a work folder that can be another address,
    # and this gets published (.githooks/pre-push).
    email = run("git", "config", "user.email")
    identity = {
        f"GIT_{who}_{what}": value
        for who in ("AUTHOR", "COMMITTER")
        for what, value in (("NAME", "pcode"), ("EMAIL", email))
    }
    message = "Snapshot of the app's sources for one build"
    return run(
        *("git", "commit-tree", "--no-gpg-sign", tree, "-p", "origin/master", "-m", message),
        env=os.environ | identity,
    )


def excerpt(log: str, repo: Path = REPO) -> str:
    """What the build printed, with paths that open in this checkout."""
    lines = []
    state = "skip"  # skip -> header (inside ##[group]Run ...) -> body
    for line in log.splitlines():
        line = line.partition(" ")[2]  # Its time.
        # Each step's log starts with the command it ran, then its env until ##[endgroup].
        if line.startswith("##[group]Run "):
            state = "header" if "app/scripts/" in line else "skip"
        elif state == "header" and line == "##[endgroup]":
            state = "body"
        elif line.startswith("Post job cleanup") or line.startswith("##[group]Post "):
            state = "skip"
        elif state == "body":
            lines.append(line)
    text = "\n".join(lines) or "(the build left no log)"
    return RUNNER_SLOT.sub(f"{repo}/", text).replace(RUNNER_CHECKOUT, f"{repo}/")


def verdict(job: dict) -> int:
    """The exit status a finished job stands for."""
    if job["conclusion"] == "success":
        return 0
    failed = [step["name"] for step in job["steps"] if step["conclusion"] == "failure"]
    if job["conclusion"] == "failure" and failed and failed[0] in VERDICTS:
        return 1
    raise Unavailable(f"the job was {job['conclusion']} ({', '.join(failed) or 'no step failed'})")


class Remote:
    """One run on GitHub, and the branch it runs on."""

    def __init__(self, target: str, only: str) -> None:
        self.target, self.only = target, only
        self.branch = f"remote-mac/{target}-{secrets.token_hex(4)}"
        self.pushed = False
        self.run_id = ""  # The current run, while it needs cancelling.
        self.done = ""  # The one that finished.
        self.asked: set[str] = set()

    def push(self) -> None:
        commit = snapshot()
        run("git", "push", "--quiet", "origin", f"{commit}:refs/heads/{self.branch}")
        self.pushed = True

    def ask(self) -> None:
        """Start a run, and find out which it is."""
        fields = ["-f", f"ref={self.branch}", "-f", f"inputs[target]={self.target}"]
        api(
            f"actions/workflows/{WORKFLOW}/dispatches",
            *("-X", "POST", *fields, "-f", f"inputs[only]={self.only}"),
        )
        deadline = time.monotonic() + 60
        while not self.run_id:
            if time.monotonic() > deadline:
                raise Unavailable("the run never appeared")
            time.sleep(2)
            runs = api(f"actions/runs?branch={self.branch}", "--jq", ".workflow_runs[].id")
            self.run_id = next((run for run in runs.split() if run not in self.asked), "")
        self.asked.add(self.run_id)

    def cancel(self) -> None:
        if not self.run_id:
            return
        run_id, self.run_id = self.run_id, ""
        try:
            run("gh", "run", "cancel", run_id)
        except Unavailable as error:
            if "Cannot cancel a workflow run that is completed" not in str(error):
                raise

    def job(self) -> dict:
        """The one job this run doesn't skip."""
        jobs = json.loads(api(f"actions/runs/{self.run_id}/jobs"))["jobs"]
        return next((job for job in jobs if job["conclusion"] != "skipped"), {"status": "queued"})

    def get_mac(self, seconds: float) -> None:
        deadline = time.monotonic() + seconds
        while True:
            self.ask()
            next_try = min(deadline, time.monotonic() + TRY_SECONDS)
            while True:
                job = self.job()
                if job["status"] not in ("queued", "waiting", "pending"):
                    if job["status"] == "completed" and job.get("conclusion") == "cancelled":
                        self.run_id = ""
                        break
                    return
                remaining = next_try - time.monotonic()
                if remaining <= 0:
                    break
                time.sleep(min(5.0, remaining))
            if time.monotonic() >= deadline:
                raise Unavailable(f"no Mac was free within {seconds:.0f}s")
            self.cancel()

    def read_logs(self, job_id: int) -> str | None:
        for attempt in range(6):
            try:
                return api(f"actions/jobs/{job_id}/logs", "--allow-escape-sequences")
            except Unavailable:
                if attempt < 5:
                    time.sleep(2)
        return None

    def finish(self, limit: float) -> int:
        deadline = time.monotonic() + limit
        doing, missed = "", 0
        while time.monotonic() < deadline:
            try:
                job = self.job()
                missed = 0
            except Unavailable:  # A lost connection shouldn't throw away a long build.
                missed += 1
                if missed > 6:
                    raise
                job = {"status": "unknown"}
            if job["status"] == "completed":
                self.done, self.run_id = self.run_id, ""
                status = verdict(job)
                log = self.read_logs(job["id"])
                if log is not None:
                    print(excerpt(log), flush=True)
                else:
                    say("job finished, but its log could not be downloaded")
                return status
            steps = [s["name"] for s in job.get("steps", ()) if s["status"] == "in_progress"]
            if steps and steps[0] != doing:
                doing = steps[0]
                say(doing)
            time.sleep(POLL_SECONDS)
        raise Unavailable(f"the run wasn't done after {limit / 60:.0f} minutes")

    def fetch(self, app: Path) -> None:
        """Put the app that was built at `app`."""
        with tempfile.TemporaryDirectory() as folder:
            run("gh", "run", "download", self.done, "-n", "app", "-D", folder, seconds=600)
            extracted = Path(folder) / "extracted"
            extracted.mkdir()
            # A zip of the bundle alone: its links and permissions have to survive.
            run("ditto", "-x", "-k", f"{folder}/Pcode.zip", str(extracted), seconds=300)
            app.parent.mkdir(parents=True, exist_ok=True)
            if app.is_symlink() or app.is_file():
                app.unlink()
            elif app.exists():
                shutil.rmtree(app)
            shutil.move(str(extracted / "Pcode.app"), str(app))

    def close(self) -> None:
        def drop_branch() -> None:
            if self.pushed:
                run("git", "push", "--quiet", "origin", f":refs/heads/{self.branch}")

        # Defer a second signal while cancelling and deleting the public branch.
        sigs = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
        previous = {sig: signal.signal(sig, signal.SIG_IGN) for sig in sigs}
        try:
            for clean in (self.cancel, drop_branch):
                try:
                    clean()
                except Unavailable as error:
                    say(f"not cleaned up: {error}")
        finally:
            for sig, handler in previous.items():
                signal.signal(sig, handler)


def on_github(
    target: str, only: str, wait: float, app: Path | None = None, limit: float = LIMIT_SECONDS
) -> int:
    remote = Remote(target, only)
    try:
        remote.push()
        say(f"trying up to {wait:.0f}s for a Mac")
        remote.get_mac(wait)
        try:
            url = run("gh", "run", "view", remote.run_id, "--json", "url", "--jq", ".url")
        except Unavailable:
            url = ""
        label = f"running {target} {only}".rstrip()
        say(f"{label}: {url}" if url else label)
        status = remote.finish(limit)
        if status == 0 and app is not None:
            remote.fetch(app)
        return status
    finally:
        remote.close()


def stop(signum, _frame) -> None:
    raise SystemExit(128 + signum)


def main(arguments: list[str]) -> int:
    app = None
    if arguments[:1] == ["test"]:
        target, only = "test", " ".join(arguments[1:])
    elif (
        arguments[:1] == ["build"]
        and len(arguments) in (2, 3)
        and arguments[1] in ("debug", "release")
    ):
        app = Path(arguments[2]) if len(arguments) == 3 else None
        kind = "build" if app is not None else "check"
        target, only = f"{kind}-{arguments[1]}", ""
    elif arguments == ["ios-test"]:
        target, only = "ios-test", ""
    else:
        raise SystemExit(__doc__)
    where = os.environ.get("PCODE_BUILD_ON", "auto")
    if where not in ("auto", "local", "github"):
        raise SystemExit("error: PCODE_BUILD_ON must be auto, local or github")
    if where == "local" or os.environ.get("CI"):
        return BUILD_HERE
    # A signal must still cancel the run and delete the branch.
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)
    try:
        wait = float(os.environ.get("PCODE_REMOTE_WAIT", "90"))
        usual = IOS_LIMIT_SECONDS if target == "ios-test" else LIMIT_SECONDS
        limit = float(os.environ.get("PCODE_REMOTE_LIMIT", usual))
        return on_github(target, only, wait, app, RUN_SECONDS if where == "github" else limit)
    except KeyboardInterrupt:
        return 130
    except Unavailable as error:
        if where == "github":
            say(str(error))
            return 1
        say(f"{error}; building on this Mac")
        return BUILD_HERE


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
