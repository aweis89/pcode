"""Drop the redundant `PCode` prefix from Pcode.app's Swift types and files.

One-off, kept only so branches started before the rename can be converted instead of
merged by hand. On such a branch, with a clean tree (<rename> is the commit titled
"refactor(app): drop the PCode prefix"):

    git merge <rename>^
    git show <rename>:scripts/drop_pcode_prefix.py > /tmp/drop.py
    uv run --no-sync python /tmp/drop.py
    git checkout <rename> -- scripts/drop_pcode_prefix.py
    git add -A && git commit -m "refactor(app): drop the PCode prefix"
    git merge -s ours <rename>
    git merge master

Text in Swift string literals stays as it is, because those are saved settings keys,
notification names and window names. Only source paths in them are rewritten. Names that
are both a type and such a string are listed at the end: check that comments and docs you
wrote about the setting still say `PCode...`.
"""

from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

# Names that would hide a system type or clash with another of ours without the prefix.
SPECIAL = {
    "PCodeCommand": "SlashCommand",
    "PCodeCompletion": "CompletionPopup",
    "PCodeCreatedPR": "CreatedPullRequest",
    "PCodeCreatedPRs": "CreatedPRStore",
    "PCodeMCPServer": "ProfileMCPServer",
    "PCodeMenu": "AppMenu",
    "PCodeNavigationTransition": "SwipeNavigationTransition",
    "PCodeObserved": "ObservedContent",
    "PCodePicker": "TerminalPicker",
    "PCodeProcess": "HostProcess",
    "PCodeQuickAction": "QuickKeyAction",
    "PCodeRGB": "ThemeRGB",
    "PCodeSurface": "WorkspaceSurface",
    "PCodeTask": "BoardTask",
    "PCodeTheme": "AppTheme",
    "PCodeTime": "TimeFormat",
}
TOKEN = re.compile(r"\bPCode[A-Z]\w*")
STRING_START = re.compile(r'(#*)("""|")')
PATHS = [
    (re.compile(r"\bmacos/PCode(?=/|\b)"), "macos/Sources"),
    (re.compile(r"\.\./PCode\b"), "../Sources"),
]
TEXT = {".md", ".py", ".json", ".sh", ".h", ".plist", ".pbxproj", ".xcscheme", ".swift", ".yml"}
SELF = "scripts/drop_pcode_prefix.py"


def rename(name: str) -> str:
    return SPECIAL.get(name, name.removeprefix("PCode"))


def moved(file: str) -> str:
    if not file.startswith("app/macos/"):
        return file
    file = file.replace("app/macos/PCode/", "app/macos/Sources/", 1)
    return "/".join(TOKEN.sub(lambda m: rename(m[0]), part) for part in file.split("/"))


def split(text: str) -> list[tuple[bool, str]]:
    """Swift source as (is string literal text, text) pieces, in order."""
    pieces: list[tuple[bool, str]] = []
    interpolations: list[tuple[int, str]] = []
    depth = i = start = 0
    n = len(text)

    def cut(literal: bool, end: int) -> None:
        nonlocal start
        pieces.append((literal, text[start:end]))
        start = end

    def skip_string(i: int, quote: str) -> int:
        nonlocal depth
        escape = "\\" + "#" * quote.count("#")
        while i < n:
            if text.startswith(quote, i):
                cut(True, i)
                return i + len(quote)
            if text.startswith(escape + "(", i):
                cut(True, i)
                interpolations.append((depth, quote))
                depth += 1
                return i + len(escape) + 1
            i += len(escape) + 1 if text.startswith(escape, i) else 1
        cut(True, n)
        return n

    while i < n:
        if text.startswith("//", i):
            i = text.find("\n", i)
            i = n if i < 0 else i
        elif text.startswith("/*", i):
            nesting, i = 1, i + 2
            while i < n and nesting:
                if text.startswith("/*", i):
                    nesting, i = nesting + 1, i + 2
                elif text.startswith("*/", i):
                    nesting, i = nesting - 1, i + 2
                else:
                    i += 1
        elif text.startswith("#/", i):  # a regex literal, which can hold a lone quote
            i = text.index("/#", i + 2) + 2
        elif opening := STRING_START.match(text, i):
            cut(False, opening.end())
            i = skip_string(opening.end(), opening[2] + opening[1])
        elif text[i] == ")" and interpolations and depth - 1 == interpolations[-1][0]:
            depth -= 1
            quote = interpolations.pop()[1]
            cut(False, i + 1)
            i = skip_string(i + 1, quote)
        else:
            depth += (text[i] == "(") - (text[i] == ")")
            i += 1
    cut(False, n)
    return pieces


def main() -> int:
    root = Path(subprocess.check_output(["git", "rev-parse", "--show-toplevel"], text=True).strip())
    tracked = subprocess.check_output(["git", "-C", root, "ls-files", "-z"], text=True).split("\0")
    files = [f for f in tracked if f and f != SELF and not (root / f).is_symlink()]
    files = [f for f in files if Path(f).suffix in TEXT or Path(f).name == "Makefile"]
    # The patches in app/ghostty describe upstream's files, not ours.
    files = [f for f in files if not f.startswith("app/ghostty/")]
    moves = {f: target for f in tracked if (target := moved(f)) != f}
    if len(set(moves.values()) | (set(tracked) - moves.keys())) != len(set(tracked)):
        raise SystemExit("error: two files would get the same name")
    texts = {f: (root / f).read_text(encoding="utf-8") for f in files}
    swift = {f: split(text) for f, text in texts.items() if f.endswith(".swift")}

    in_strings: set[str] = set()
    in_code: set[str] = set()
    for pieces in swift.values():
        for literal, piece in pieces:
            if literal:
                in_strings |= {
                    m[0] for m in TOKEN.finditer(piece) if not piece.startswith(".swift", m.end())
                }
            else:
                code = re.sub(r"//.*", "", piece)
                in_code |= set(TOKEN.findall(code))
    # Settings keys and the like: named in comments and docs, never declared.
    stems = {re.split(r"[+.]", Path(f).name)[0] for f in swift}
    keys = in_strings - in_code - stems

    def swap(match: re.Match[str]) -> str:
        return match[0] if match[0] in keys else rename(match[0])

    def paths(text: str) -> str:
        for pattern, new in PATHS:
            text = pattern.sub(new, text)
        return re.sub(r"\bPCode[A-Z]\w*(?=(\+\w+)?\.swift\b)", swap, text)

    for file, text in texts.items():
        if file in swift:
            new = "".join(paths(p) if lit else TOKEN.sub(swap, paths(p)) for lit, p in swift[file])
        else:
            # A `defaults("write", ...)` call names a saved settings key.
            new = "".join(
                line if "defaults(" in line else TOKEN.sub(swap, paths(line))
                for line in text.splitlines(keepends=True)
            )
        if file.endswith("project.pbxproj"):
            new = re.sub(r"/\* PCode \*/", "/* Sources */", new)
            new = new.replace("path = PCode;", "path = Sources;")
            new = new.replace("$(SRCROOT)/PCode", "$(SRCROOT)/Sources")
        if file == "app/macos/Deps/Package.swift":
            new = new.replace('"PCodeDeps"', '"Deps"')
        if new != text:
            (root / file).write_text(new, encoding="utf-8")

    for file, target in moves.items():
        (root / target).parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(["git", "-C", root, "mv", file, target], check=True)

    print("both a type and a string:", *sorted(in_strings & in_code), file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
