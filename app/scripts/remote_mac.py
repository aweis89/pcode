#!/usr/bin/env python3
"""Run a Swift build or test on one of GitHub's Macs, or here when none is free.

    remote_mac.py app-test [ONLY] -- <command that does it on this Mac>
    remote_mac.py app-build       -- <command>
    remote_mac.py ios-test        -- <command>

Compiling the app loads a machine for minutes, and several sessions want it at once. So
the checkout's app sources, uncommitted edits included, go to a throwaway branch, and
the `app-tests` workflow runs on that. It prints the build's output and leaves with its
result. The command after `--` runs instead when GitHub has no Mac within a short wait,
can't be reached, or fails at anything but the build itself.

The repository is public, so the branch is too, until it is deleted at the end. It holds
only `PATHS`, on top of origin/master: nothing else of the checkout leaves this machine.

Env:
  PCODE_BUILD_ON        "local" to build here, "github" to never do so (default: either)
  PCODE_REMOTE_WAIT     seconds to try for a Mac before building here (default 90)
"""

from __future__ import annotations

import json
import os
import re
import secrets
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
# A job gets a Mac within seconds of being asked for, or else 5 or 10 minutes later, or
# never. So one that hasn't by now is cancelled and asked for again.
TRY_SECONDS = 25
# Longer than the workflow's own limit: only for a run GitHub lost track of.
RUN_SECONDS = 90 * 60
RUNNER_CHECKOUT = "/Users/runner/work/pcode/pcode/"
RUNNER_SLOT = re.compile(r"/Users/runner/Library/Caches/pcode/build-slots/\d+/src/")


class Unavailable(Exception):
    """GitHub can't say whether the code is good; the message says why."""


def say(text: str) -> None:
    print(f"[github mac] {text}", file=sys.stderr, flush=True)


def run(*command: str, env: dict[str, str] | None = None, stdin: str = "") -> str:
    try:
        done = subprocess.run(
            command,
            cwd=REPO,
            env=env,
            input=stdin,
            capture_output=True,
            text=True,
            timeout=120,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Unavailable(f"{command[0]} {command[1]}: {error}") from error
    if done.returncode:
        said = (done.stderr or done.stdout).strip().splitlines()
        raise Unavailable(f"{command[0]} {command[1]}: {said[-1] if said else 'failed'}")
    return done.stdout.strip()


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


def excerpt(log: str, step: str, repo: Path = REPO) -> str:
    """What one step printed, with paths that open in this checkout."""
    lines = []
    printing = False
    for line in log.splitlines():
        line = line.partition(" ")[2]  # Its time.
        # Each step's log starts with the command it ran.
        if line.startswith("##[group]Run "):
            printing = "app/scripts/" in line
        elif line.startswith("Post job cleanup") or line.startswith("##[group]Post "):
            printing = False
        elif printing:
            lines.append(line)
    text = "\n".join(lines) or f"(nothing in the log for {step})"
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
        if self.run_id:
            run("gh", "run", "cancel", self.run_id)
            self.run_id = ""

    def job(self) -> dict:
        """The one job this run doesn't skip."""
        jobs = json.loads(api(f"actions/runs/{self.run_id}/jobs"))["jobs"]
        return next((job for job in jobs if job["conclusion"] != "skipped"), {"status": "queued"})

    def get_mac(self, seconds: float) -> None:
        deadline = time.monotonic() + seconds
        while True:
            self.ask()
            next_try = time.monotonic() + TRY_SECONDS
            while time.monotonic() < next_try:
                if self.job()["status"] not in ("queued", "waiting", "pending"):
                    return
                time.sleep(5)
            if time.monotonic() > deadline:
                raise Unavailable(f"no Mac was free within {seconds:.0f}s")
            self.cancel()

    def finish(self) -> int:
        deadline = time.monotonic() + RUN_SECONDS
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
                self.run_id = ""
                status = verdict(job)
                step = VERDICTS[0] if self.target == "app-build" else VERDICTS[1]
                log = api(f"actions/jobs/{job['id']}/logs", "--allow-escape-sequences")
                print(excerpt(log, step), flush=True)
                return status
            steps = [s["name"] for s in job.get("steps", ()) if s["status"] == "in_progress"]
            if steps and steps[0] != doing:
                doing = steps[0]
                say(doing)
            time.sleep(POLL_SECONDS)
        raise Unavailable("the run took too long")

    def close(self) -> None:
        def drop_branch() -> None:
            if self.pushed:
                run("git", "push", "--quiet", "origin", f":refs/heads/{self.branch}")

        for clean in (self.cancel, drop_branch):
            try:
                clean()
            except Unavailable as error:
                say(f"not cleaned up: {error}")


def on_github(target: str, only: str, wait: float) -> int:
    remote = Remote(target, only)
    try:
        remote.push()
        say(f"trying up to {wait:.0f}s for a Mac")
        remote.get_mac(wait)
        url = run("gh", "run", "view", remote.run_id, "--json", "url", "--jq", ".url")
        say(f"running {target} {only}".rstrip() + f": {url}")
        return remote.finish()
    finally:
        remote.close()


def stop(signum, _frame) -> None:
    raise SystemExit(128 + signum)


def main() -> int:
    if "--" not in sys.argv:
        raise SystemExit(__doc__)
    split = sys.argv.index("--")
    target, only = (sys.argv[1:split] + [""])[:2]
    local = sys.argv[split + 1 :]
    where = os.environ.get("PCODE_BUILD_ON", "auto")
    if where not in ("auto", "local", "github"):
        raise SystemExit("error: PCODE_BUILD_ON must be auto, local or github")
    # What only this machine has: a Ghostty checkout being worked on, or its screen.
    here = [name for name in ("GHOSTTY_SRC", "PCODE_TESTS_VISIBLE") if os.environ.get(name)]
    if where != "local" and not here and not os.environ.get("CI"):
        # A signal must still cancel the run and delete the branch.
        signal.signal(signal.SIGTERM, stop)
        signal.signal(signal.SIGHUP, stop)
        try:
            return on_github(target, only, float(os.environ.get("PCODE_REMOTE_WAIT", "90")))
        except Unavailable as error:
            if where == "github":
                say(str(error))
                return 1
            say(f"{error}; building on this Mac")
        except KeyboardInterrupt:
            return 130
    os.chdir(REPO)
    os.execvp(local[0], local)


if __name__ == "__main__":
    sys.exit(main())
