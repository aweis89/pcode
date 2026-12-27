"""Recognising a session worktree by its path alone, without git.

Asked before every tool call and by the error reporter, so it stays import-light.
"""

from pathlib import Path

WORKTREES_DIR = ".worktrees"
# Session worktrees pcode created itself; hand-made ones are never removed.
SESSION_WORKTREE_PREFIX = "pcode-"


def is_session_path(path: Path) -> bool:
    """Whether `path` is where pcode puts a session worktree: `<main>/.worktrees/pcode-*`."""
    return path.parent.name == WORKTREES_DIR and path.name.startswith(SESSION_WORKTREE_PREFIX)


def admin_dir(path: Path) -> Path | None:
    """The git directory a linked checkout's `.git` file names, read without git."""
    try:
        line = (path / ".git").read_text().strip()
    except OSError, UnicodeDecodeError:
        return None
    if not line.startswith("gitdir:"):
        return None
    # Relative to the checkout with `worktree.useRelativePaths`.
    return path / line.removeprefix("gitdir:").strip()


def workspace_present(path: Path) -> bool:
    """Whether a session can work in `path`: it exists and, for a worktree, is still one.

    A removal that stopped partway (something wrote there meanwhile, or a file
    could not be deleted) leaves a folder git no longer knows. It looks usable,
    but without its `.git` file every git command run in it acts on the main
    checkout around it, and with one naming nothing they all fail.
    """
    path = Path(path)
    if not path.is_dir():
        return False
    if not is_session_path(path) or not (path.parent.parent / ".git").exists():
        return True
    if (path / ".git").is_dir():
        return True  # A repository of its own that someone put there.
    admin = admin_dir(path)
    return admin is not None and admin.is_dir()
