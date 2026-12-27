"""Recognising a session worktree by its path alone, without git.

Asked before every tool call and by the error reporter, so it stays import-light.
"""

import os
from pathlib import Path

WORKTREES_DIR = ".worktrees"
# Session worktrees pcode created itself; hand-made ones are never removed.
SESSION_WORKTREE_PREFIX = "pcode-"


def is_session_path(path: Path) -> bool:
    """Whether `path` is where pcode puts a session worktree: `<main>/.worktrees/pcode-*`."""
    return path.parent.name == WORKTREES_DIR and path.name.startswith(SESSION_WORKTREE_PREFIX)


def workspace_present(path: Path) -> bool:
    """Whether a session can work in `path`: it exists and, for a worktree, is still one.

    A removal that stopped partway (something wrote there meanwhile) leaves a
    folder without its `.git` file. It looks usable, but every git command run
    in it acts on the main checkout around it.
    """
    path = Path(path)
    if not path.is_dir():
        return False
    if not is_session_path(path) or not (path.parent.parent / ".git").exists():
        return True
    return os.path.lexists(path / ".git")
