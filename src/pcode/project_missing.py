"""A saved session with no directory left to continue in."""

from pathlib import Path

from pcode.sessions import SessionError


class ProjectMissing(SessionError):
    """Neither a session's workspace nor its project folder (`project`) exists any more."""

    def __init__(self, message: str, project: Path) -> None:
        super().__init__(message)
        self.project = project
