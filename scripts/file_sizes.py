"""Keep the largest source files from growing back (`make lint`).

A file under src/pcode or app/macos/Sources may have at most LIMIT lines. The ones that were
already longer have their own ceiling in scripts/file_sizes.json, rounded up so a small fix
still fits. When a change would cross a ceiling, move something out of the file instead.

Ceilings only go down: `--update` lowers them to match the sources and drops files that no
longer need one, but never raises or adds one. Once a file is SLACK lines under its ceiling
the check asks for that, so the gain is kept.

usage: python scripts/file_sizes.py [--update] [--root DIR] [--baseline FILE]
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SOURCES = [("src/pcode", "*.py"), ("app/macos/Sources", "*.swift"), ("app/shared", "*.swift")]
LIMIT = 1500
STEP = 100
SLACK = 300


def line_counts(root: Path) -> dict[str, int]:
    return {
        path.relative_to(root).as_posix(): len(path.read_bytes().splitlines())
        for directory, pattern in SOURCES
        for path in sorted((root / directory).rglob(pattern))
    }


def ceiling_for(lines: int) -> int:
    return -(-lines // STEP) * STEP


def tightened(counts: dict[str, int], ceilings: dict[str, int]) -> dict[str, int]:
    """The ceilings lowered to the sources; files gone or back under LIMIT drop out."""
    return {
        name: min(ceiling, ceiling_for(counts[name]))
        for name, ceiling in sorted(ceilings.items())
        if counts.get(name, 0) > LIMIT
    }


def problems(counts: dict[str, int], ceilings: dict[str, int]) -> list[str]:
    found = []
    for name, lines in counts.items():
        ceiling = ceilings.get(name, LIMIT)
        if lines > ceiling:
            found.append(
                f"{name} has {lines} lines, over its limit of {ceiling}: move something out of it"
            )
    for name, ceiling in ceilings.items():
        if name not in counts or counts[name] <= min(LIMIT, ceiling - SLACK):
            reason = "no longer needs its own limit"
        elif counts[name] <= ceiling - SLACK:
            reason = f"is down to {counts[name]} lines, well under its limit of {ceiling}"
        else:
            continue
        found.append(f"{name} {reason}: run `uv run python scripts/file_sizes.py --update`")
    return found


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--update", action="store_true", help="lower the ceilings to the sources")
    parser.add_argument("--root", type=Path, default=REPO)
    parser.add_argument("--baseline", type=Path, default=REPO / "scripts/file_sizes.json")
    args = parser.parse_args(argv)

    counts = line_counts(args.root)
    ceilings = json.loads(args.baseline.read_text(encoding="utf-8"))
    if args.update:
        ceilings = tightened(counts, ceilings)
        args.baseline.write_text(json.dumps(ceilings, indent=2) + "\n", encoding="utf-8")
        print(f"wrote {args.baseline}")
    found = problems(counts, ceilings)
    for line in found:
        print(f"file-sizes: {line}", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
