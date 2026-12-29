"""What the iPhone app tells about its own crashes and freezes, for finding out why.

iOS hands the app a report when it next starts (`app/ios/Sources/Reports.swift`), and the app
sends it here with what it was doing at the time. `dev/ios.md` says how to read one. None of
it has any text of a conversation.
"""

import re
from pathlib import Path

from pcode.mobile_access import state_dir

# Far more than one takes: a call stack for each thread.
MAX_REPORT_BYTES = 5_000_000
# The newest ones are kept.
MAX_REPORTS = 50


class ReportError(Exception):
    """Why a report was not kept, to tell the app."""


def folder() -> Path:
    return state_dir() / "phone-reports"


def save(phone: str, name: str, data: bytes) -> Path:
    """Keep a report. One sent again, as its answer was lost, replaces the first."""
    if not data or len(data) > MAX_REPORT_BYTES:
        raise ReportError("This report is empty or too long.")
    # A phone's name for it is not to be trusted as a path.
    parts = [re.sub(r"[^A-Za-z0-9-]+", "-", part).strip("-")[:80] for part in (name, phone[:8])]
    if not parts[0]:
        raise ReportError("This report has no name.")
    path = folder() / f"{'-'.join(filter(None, parts))}.json"
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.touch(mode=0o600)
    path.write_bytes(data)
    kept = sorted(path.parent.glob("*.json"), key=lambda each: each.stat().st_mtime, reverse=True)
    for old in kept[MAX_REPORTS:]:
        old.unlink(missing_ok=True)
    return path
