"""Folders macOS asks about before a program may read them.

The first read in one blocks until someone answers the prompt, for as long as
that takes; after a "Don't Allow" it fails at once. The answer belongs to
whatever launched the process (Pcode.app, a terminal, the `pcode mobile`
service's Python), so a folder that is fine in one session can hang another.

Trying to list the folder, with a time limit, tells the three cases apart with
no private API. Paths can be resolved and stat'ed without asking.
"""

import os
import re
import subprocess
import sys
from pathlib import Path

FOLDERS = ("Desktop", "Documents", "Downloads")
PROBE_SECONDS = 3.0
_MAC = sys.platform == "darwin"
_LIST = ("/bin/ls", "-f")

READABLE, DENIED, WAITING = "readable", "denied", "waiting"

# How much of a command is looked at: the search for a home folder slows with its square.
_COMMAND_CHARS = 4096
_SEARCHES = r"(?:find|fd|rg|grep|du|tree)"


def guarded(path: Path) -> str | None:
    """Which of `FOLDERS` `path` is in, if any."""
    if not _MAC:
        return None
    # The disk ignores case, so `~/documents` is guarded too.
    real = Path(os.path.realpath(path).casefold())
    home = Path(os.path.realpath(Path.home()).casefold())
    return next((name for name in FOLDERS if real.is_relative_to(home / name.casefold())), None)


def access(path: Path) -> str:
    """Whether this process, and what it starts, may read `path`. Blocks for up to `PROBE_SECONDS`.

    Undecided, this raises the prompt, which stays up after the probe is gone:
    answering it settles the next try. Only call it where that is wanted.
    """
    try:
        result = subprocess.run(
            [*_LIST, str(path)],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            timeout=PROBE_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return WAITING
    except OSError:
        return READABLE  # Nothing learned; let the real work report what is wrong.
    return DENIED if b"Operation not permitted" in result.stderr else READABLE


def _named(command: str) -> set[str]:
    """The guarded folders `command` names, or all of them if it searches the home folder."""
    # Single quotes keep the shell from expanding `~` and `$HOME`: that is text, not a path.
    command = re.sub(r"'(?!/)[^']*'", "''", command[:_COMMAND_CHARS])
    home = rf"(?:~|\$HOME|\$\{{HOME\}}|{re.escape(str(Path.home()))})"
    if re.search(rf"\b{_SEARCHES}\s[^|;&\n]*(?<![\w/]){home}/?(?=[\s\"';|&)]|$)", command):
        return set(FOLDERS)
    found = re.findall(rf"(?<![\w/]){home}\"?/({'|'.join(FOLDERS)})\b", command, re.IGNORECASE)
    return {name.capitalize() for name in found}


def waiting_on(command: str, cwd: Path) -> str | None:
    """A folder a command still running is likely held up on until a prompt is answered.

    Only one it runs in or names, which it has most likely asked about already.
    """
    if not _MAC:
        return None
    names = _named(command)
    if here := guarded(cwd):
        names.add(here)
    # One is enough to say so, and each that waits takes `PROBE_SECONDS`.
    return next((n for n in sorted(names) if access(Path.home() / n) == WAITING), None)
