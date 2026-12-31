#!/usr/bin/env python3
"""Count which visuals answers in saved sessions use, by model.

Tells whether a change to `_FORMAT_INSTRUCTIONS` (`agent.py`) had any effect: compare the days
before and after it. Counts only, never what an answer says. To judge whether they help, look at
the answers, or run the prompts in dev/visual-prompts.md.
"""

import argparse
import json
import re
import sys
from collections import Counter, defaultdict
from collections.abc import Iterator
from datetime import datetime, timedelta
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))

from pcode.sessions import session_root  # noqa: E402

_FENCE = re.compile(r"^```(\w+)[^\n]*\n(.*?)^```", re.M | re.S)
_FILE = re.compile(r"!\[[^\]]*\]\(<?(?:/|~/|file:)[^)>]*\.(\w+)>?\)")
_BLOCKS = {"chart", "compare", "svg", "mermaid"}
_FILES = {"html": "page", "htm": "page", "mp4": "clip", "mov": "clip", "m4v": "clip", "pdf": "pdf"}
KINDS = ["chart", "compare", "pages", "svg", "mermaid", "page", "settings", "clip", "image", "pdf"]


def visuals(answer: str) -> set[str]:
    """The kinds of visuals `answer` has. `pages` compares pages; `settings` is a page whose
    settings can be sent back."""
    found = set()
    for language, body in _FENCE.findall(answer):
        if language in _BLOCKS:
            found.add(language)
        if language == "compare" and re.search(r"\.html?\b", body):
            found.add("pages")
    prose = _FENCE.sub("", answer)
    for suffix in _FILE.findall(prose):
        found.add(_FILES.get(suffix.lower(), "image"))
    for path in re.findall(r"(/[^)>\s|]+\.html?)\b", answer):
        if found & {"page", "pages"} and _has_settings(Path(path)):
            found.add("settings")
    return found


def _has_settings(page: Path) -> bool:
    try:
        return "pcodeState" in page.read_text(errors="replace")
    except OSError:
        return False


def answers(session: Path) -> Iterator[tuple[datetime, str]]:
    """The last text of each turn, and when it came."""
    last = None
    with (session / "transcript.jsonl").open(errors="replace") as lines:
        for line in lines:
            try:
                record = json.loads(line)
            except ValueError:
                continue
            if record.get("kind") == "turn_started" and last:
                yield last
                last = None
            elif record.get("kind") == "Message" and record.get("markdown"):
                last = datetime.fromisoformat(record["time"]), record["markdown"]
    if last:
        yield last


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--days", type=int, default=7, help="how far back to look (default 7)")
    parser.add_argument("--until", type=int, default=0, help="stop this many days ago")
    options = parser.parse_args()
    now = datetime.now().astimezone()
    since, until = now - timedelta(days=options.days), now - timedelta(days=options.until)
    total: Counter[str] = Counter()
    used: dict[str, Counter[str]] = defaultdict(Counter)
    for info in session_root().glob("*/session.json"):
        transcript = info.with_name("transcript.jsonl")
        if not transcript.exists() or transcript.stat().st_mtime < since.timestamp():
            continue
        try:
            model = json.loads(info.read_text()).get("model") or "unknown"
        except OSError, ValueError:
            continue
        for time, answer in answers(info.parent):
            if since <= time.astimezone() <= until:
                total[model] += 1
                used[model].update(visuals(answer))
    if not total:
        print("No answers in that time.")
        return
    print(f"Share of answers with each visual, {since:%b %d} to {until:%b %d}")
    width = max(map(len, total))
    print(f"{'':{width}}  {'answers':>7}  " + "  ".join(f"{kind:>8}" for kind in KINDS))
    for model, count in total.most_common():
        shares = (f"{used[model][kind] / count:>8.1%}" for kind in KINDS)
        print(f"{model:{width}}  {count:>7}  " + "  ".join(shares))


if __name__ == "__main__":
    main()
