"""Session search for Pcode.app's sidebar: `pcode --history-search-serve`.

A long-lived helper the app starts on its first search, so the import cost is
paid once and no session host has to be running. It reads one JSON request per
line on stdin and writes one JSON reply per line on stdout, in order:

    {"id": 3, "query": "ghostty lock", "scope": "project", "workspace": "/repo"}
    {"id": 3, "sessions": [...], "pending": 0}

Searching runs on every keystroke, so the expensive parts are rationed: session
metadata is reread only when its file changes, and the index is brought up to
date at most every `REFRESH_INTERVAL` (each time for `REFRESH_SECONDS` at most).
`pending` counts sessions a refresh did not get to; the app asks again until it
is 0, so a cold index fills in over a few replies instead of one long wait.
"""

import json
import os
import sys
import time
import traceback
from pathlib import Path

from pcode.diagnostics import redact
from pcode.history import Chunk, History, session_title
from pcode.sessions import SessionError, SessionInfo, read_info, session_root

REFRESH_SECONDS = 2.0
REFRESH_INTERVAL = 5.0
SESSION_LIMIT = 40
TURNS_PER_SESSION = 3
# Characters of context before and after the match a snippet shows.
SNIPPET_BEFORE = 60
SNIPPET_AFTER = 240


class SessionListing:
    """`list_sessions`, rereading a session's metadata only when its file changes."""

    def __init__(self):
        self.cache: dict[Path, tuple[tuple[int, int], SessionInfo]] = {}

    def __call__(self, root: Path) -> list[SessionInfo]:
        if not root.is_dir():
            return []
        with os.scandir(root) as listing:
            entries = list(listing)
        result, seen = [], set()
        for entry in entries:
            if not entry.is_dir(follow_symlinks=False):
                continue
            path = Path(entry.path)
            try:
                stat = (path / "session.json").stat()
            except OSError:
                continue
            key = (stat.st_mtime_ns, stat.st_size)
            cached = self.cache.get(path)
            if cached is None or cached[0] != key:
                try:
                    cached = self.cache[path] = (key, read_info(path))
                except SessionError:
                    continue
            seen.add(path)
            if not cached[1].archived_at:  # Hidden, as `list_sessions` hides them.
                result.append(cached[1])
        for gone in self.cache.keys() - seen:
            del self.cache[gone]
        return sorted(result, key=lambda info: info.updated, reverse=True)


def snippet(chunk: Chunk, query: str) -> str:
    """One line around the best match, starting at a word."""
    position = chunk.match_position(query)
    start = max(0, position - SNIPPET_BEFORE)
    if start:
        space = chunk.text.find(" ", start, position)
        start = space + 1 if space != -1 else start
    # Tool summary lines ("Tool: write_plan 4 steps…") crowd out the prose after a
    # match, so they are skipped (unless the match is on one) and the prose after
    # them fills the snippet instead.
    budget = position - start + SNIPPET_AFTER
    parts: list[str] = []
    offset = start
    # Bounded so a huge turn isn't split whole for one line of context.
    for line in chunk.text[start : position + SNIPPET_AFTER * 8].split("\n"):
        holds_match = offset <= position <= offset + len(line)
        offset += len(line) + 1
        if not holds_match and line.lstrip().startswith("Tool: "):
            continue
        parts.append(line[:budget])
        budget -= len(parts[-1]) + 1
        if budget <= 0:
            break
    text = " ".join(" ".join(parts).split())
    return redact(("…" if start else "") + text)


class Searcher:
    def __init__(self, root: Path):
        self.root = root
        self.listing = SessionListing()
        # Changing Space membership changes which sessions need refreshing.
        self.refreshes: dict[tuple[str, Path, frozenset[Path] | None], tuple[float, int]] = {}
        # Reused so each keeps the projects it has worked out.
        self.histories: dict[Path, History] = {}

    def search(self, request: dict) -> dict:
        query = str(request.get("query") or "").strip()
        scope = "all" if request.get("scope") == "all" else "project"
        workspace = Path(str(request.get("workspace") or Path.home()))
        if not query:
            return {"sessions": [], "pending": 0}
        now = time.monotonic()
        # The app sends canonical project roots. An empty Space matches nothing;
        # omission searches without a Space restriction. Apply before ranking/caps.
        projects = frozenset(map(Path, request["projects"])) if "projects" in request else None
        key = (scope, workspace, projects)
        last = self.refreshes.get(key)
        refresh = last is None or last[1] > 0 or now - last[0] >= REFRESH_INTERVAL
        history = self.histories.get(workspace)
        if history is None:
            history = self.histories[workspace] = History(
                workspace, self.root, refresh_seconds=REFRESH_SECONDS, lister=self.listing
            )
        chunks, coverage = history.search(
            scope, [query], prefix=True, refresh=refresh, projects=projects
        )
        if refresh:
            # Without a refresh every changed session counts as pending, but that
            # is only news once a refresh has tried them.
            self.refreshes[key] = (now, coverage.sessions_pending)
        return {"sessions": self.group(chunks, query), "pending": self.refreshes[key][1]}

    @staticmethod
    def group(chunks: list[Chunk], query: str) -> list[dict]:
        """Sessions in order of their best hit, each with its best few turns."""
        sessions: dict[str, dict] = {}
        seen: set[tuple[str, str]] = set()
        for chunk in chunks:
            info, turn = chunk.session, chunk.turn
            if (info.id, turn.id) in seen:
                continue
            seen.add((info.id, turn.id))
            group = sessions.get(info.id)
            if group is None:
                if len(sessions) == SESSION_LIMIT:
                    continue
                group = sessions[info.id] = {
                    "session_id": info.id,
                    "title": session_title(info),
                    "workspace": info.workspace,
                    "updated": info.updated,
                    "turns": [],
                }
            if len(group["turns"]) < TURNS_PER_SESSION:
                group["turns"].append(
                    {"turn_id": turn.id, "time": turn.time, "snippet": snippet(chunk, query)}
                )
        return list(sessions.values())


def serve(stdin=sys.stdin, stdout=sys.stdout, root: Path | None = None) -> int:
    searcher = Searcher(root or session_root())
    for line in stdin:
        if not line.strip():
            continue
        identity = None
        try:
            request = json.loads(line)
            identity = request.get("id")
            reply = searcher.search(request)
        except Exception as error:
            # Any failure answers this request and keeps serving; the app logs stderr.
            traceback.print_exc()
            reply = {"error": f"{type(error).__name__}: {error}"}
        stdout.write(json.dumps({"id": identity, **reply}) + "\n")
        stdout.flush()
    return 0
