"""Opt-in GitHub.com machine-user identity, separate from native human approval.

A project pins `botLogin` in its review policy and supplies PCODE_BOT_GH_TOKEN
in its project environment. Never fall back to a saved `gh` account. This
sets defaults for managed agent jobs, not a sandbox: commands can replace
those defaults, and Git transport credentials are configured separately.
"""

import json
import os
import subprocess
from collections.abc import Mapping
from pathlib import Path

from pcode.review_policy import bot_login, project_policy

_TOKEN = "PCODE_BOT_GH_TOKEN"


def bot_token(env: Mapping[str, str]) -> str:
    token = env.get(_TOKEN, "")
    if not token or not token.isascii() or not token.isprintable() or " " in token:
        raise ValueError(f"Set {_TOKEN} for the project's GitHub bot")
    return token


def _verify(workspace: Path, env: dict[str, str], login: str) -> str:
    try:
        result = subprocess.run(
            ("gh", "api", "--hostname", "github.com", "user"),
            cwd=workspace,
            env=env,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=8,
            check=True,
        )
        user = json.loads(result.stdout)
        name, uid = user["login"], user["id"]
        if isinstance(name, str) and name.lower() == login.lower() and type(uid) is int and uid > 0:
            return f"{uid}+{name}@users.noreply.github.com"
    except OSError, subprocess.SubprocessError, ValueError, KeyError, TypeError, RecursionError:
        pass  # Never surface stderr, response bodies or credentials in a tool error.
    raise ValueError(f"Could not verify {_TOKEN} as @{login}; check the project credentials")


def _mentions_bot(workspace: Path) -> bool:
    from pcode.tasks import TaskStore

    try:
        text = (TaskStore(workspace).directory / ".review-policy.json").read_bytes()
    except FileNotFoundError:
        return False
    except OSError:
        return True  # Unreadable: can't rule out a pinned bot.
    return b"botLogin" in text


class BotShell:
    """Cache a successful /user lookup only for this run and exact credential."""

    def __init__(self) -> None:
        self._verified: tuple[str, str, str] | None = None

    def environment(self, workspace: Path, env: dict[str, str] | None) -> dict[str, str] | None:
        try:
            login = bot_login(project_policy(workspace))
        except ValueError:
            # Fail closed only where a bot may be pinned. A damaged policy that
            # never named one mustn't stop every command in unrelated projects.
            if _mentions_bot(workspace):
                raise
            return env
        if not login:
            return env
        # Honor Harness's filtered environment, including hidden profile secrets.
        source = os.environ if env is None else env
        token = bot_token(source)
        child = dict(
            source, GH_TOKEN=token, GITHUB_TOKEN=token, GH_HOST="github.com", GH_PROMPT_DISABLED="1"
        )
        for key in (_TOKEN, "GH_REPO", "GH_DEBUG"):
            child.pop(key, None)
        verified = self._verified
        if verified is None or verified[:2] != (login, token):
            verified = (login, token, _verify(workspace, child, login))
            self._verified = verified
        for role in ("AUTHOR", "COMMITTER"):
            child[f"GIT_{role}_NAME"] = login
            child[f"GIT_{role}_EMAIL"] = verified[2]
        return child
