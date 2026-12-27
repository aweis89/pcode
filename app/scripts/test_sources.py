#!/usr/bin/env python3
"""Name the test files that `make app-test ONLY=...` has to compile.

    test_sources.py -only-testing:PcodeTests/<Suite>[/<test>] ...

Every test file imports the whole app, so a changed declaration in the app
recompiles every one that is in the build. build.sh puts only these files in it:
those of the suites asked for, and the test files whose helpers those use.

Prints their names, or nothing when the build should have all of them (other
arguments, or most files wanted). A suite that doesn't exist is an error:
xcodebuild reports success after running none of it.
"""

from __future__ import annotations

import re
import sys
from collections import defaultdict
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
TESTS = ("app/macos/Tests", "app/shared/Tests")
sys.path.insert(0, str(REPO / "scripts"))

from swift_boundaries import TYPE_DECL, strip  # noqa: E402

ONLY = re.compile(r"-only-testing:PcodeTests/(\w+)(?:/.*)?")
EXTENSION = re.compile(r"^(?:@\w+(?:\([^)]*\))?\s+)*extension\s+(\w+)", re.M)
MEMBER = re.compile(r"^    (?:@?\w+ +)*?(?:func|var|let|struct|class|enum)\s+(\w+)", re.M)
GLOBAL = re.compile(r"^(?:@?\w+ +)*?(?:func|var|let)\s+(\w+)", re.M)
# The test bundle's principal class, which only the project file names.
ALWAYS = "TestBundle"


def needed(sources: dict[str, str], suites: set[str]) -> set[str]:
    """The files among `sources` (name to text) that `suites` need to compile."""
    code = {name: strip(text) for name, text in sources.items()}
    words = {name: set(re.findall(r"\w+", text)) for name, text in code.items()}
    declared = defaultdict(set)  # a type or global, and the files declaring it
    extended = defaultdict(set)  # a type, and the files extending it with which members
    for name, text in code.items():
        for symbol in TYPE_DECL.findall(text) + GLOBAL.findall(text):
            declared[symbol].add(name)
        for extension in EXTENSION.finditer(text):
            body = text[extension.end() :].split("\n}", 1)[0]
            extended[extension[1]].add((name, frozenset(MEMBER.findall(body))))

    missing = sorted(suite for suite in suites if suite not in declared)
    if missing:
        raise SystemExit(f"error: no test suite named {', '.join(missing)} in {' or '.join(TESTS)}")

    files: set[str] = set()
    queue = [name for root in suites | {ALWAYS} for name in declared[root]]
    queue += [name for suite in suites for name, _ in extended[suite]]
    while queue:
        name = queue.pop()
        if name in files:
            continue
        files.add(name)
        used = words[name]
        queue += [file for symbol in used & declared.keys() for file in declared[symbol]]
        for extended_type, extensions in extended.items():
            # A system type's extension can be used without naming the type.
            if extended_type in used or extended_type not in declared:
                queue += [file for file, members in extensions if members & used]
    return files


def main() -> None:
    wanted = [ONLY.fullmatch(argument) for argument in sys.argv[1:]]
    if not wanted or None in wanted:
        return
    tests = [path for folder in TESTS for path in (REPO / folder).rglob("*.swift")]
    sources = {path.name: path.read_text() for path in tests}
    files = needed(sources, {match[1] for match in wanted})
    if len(files) <= len(sources) / 2:
        print(" ".join(sorted(files)))


if __name__ == "__main__":
    main()
