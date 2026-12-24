"""Keep Pcode.app's Swift from growing new couplings (`make lint`).

All of app/macos/Sources compiles into one module, so nothing stops a Browser file from
reaching into Core or the other way round. This checks three rules against a checked-in
baseline (app/macos/boundaries.json), which may shrink freely but grows only on purpose:

- Type references between areas (Core, Browser, LSP, GUISandbox, Speech; areas come from
  file names) must already be in the baseline.
- Only the baseline's files may observe `Ghostty.App` as an environment object; a view
  that only needs theme colours reads `\\.pcodeSurfaceColors` instead.
- No `.environmentObject(` outside SurfaceColors.swift: SwiftUI roots use
  `.pcodeGhostty(ghostty)`, which also hands out those colours.

usage: python scripts/swift_boundaries.py [--update] [--root DIR]
`--update` rewrites the baseline from the current sources (review the diff).
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent

# First match wins; anything unmatched is Core.
AREAS = [
    (
        "Browser",
        r"^(Browser|GlobalBrowser|WindowBrowser|InspectorBrowser|Credential|Bitwarden|DomainSuffix|OpenURLServer|SystemURLHandler)",
    ),
    ("LSP", r"^LSP"),
    ("GUISandbox", r"^(GUISandbox|VirtualDisplay)"),
    ("Speech", r"^(Dictation|Speech|Narration)"),
]
# Top-level declarations only, on purpose: nested types are reached through their outer
# name, and private ones can't be used from another file.
TYPE_DECL = re.compile(
    r"^(?:(?:@\w+(?:\([^)]*\))?|public|internal|final|indirect|open)\s+)*"
    r"(?:class|struct|enum|protocol|actor|typealias)\s+([A-Z]\w*)",
    re.M,
)
STRING_START = re.compile(r'(#*)("""|")')
# Not after a dot: `ClientCapabilities.Workspace` isn't our Workspace.
IDENT = re.compile(r"(?<!\.)\b[A-Z]\w*\b")
# Environment objects only; an explicit @ObservedObject (SurfaceColors) is deliberate.
GHOSTTY_OBSERVER = re.compile(r"@EnvironmentObject\s+(?:private\s+)?var\s+\w+\s*:\s*Ghostty\.App\b")
ENV_OBJECT = re.compile(r"\.environmentObject\(")
ENV_OBJECT_HOME = "SurfaceColors.swift"


def area_of(path: Path) -> str:
    for area, pattern in AREAS:
        if re.search(pattern, path.name):
            return area
    return "Core"


def strip(text: str) -> str:
    """Drops comments and string literal text, which name types without using them, but
    keeps the code in string interpolations (`"\\(Foo.x)"`). One pass, so a `/*` in
    a string or a `"` in a comment can't swallow the code after it."""
    out: list[str] = []
    i, n = 0, len(text)
    # Each open string interpolation remembers its paren depth and its string's quote.
    interpolations: list[tuple[int, str]] = []
    depth = 0

    def skip_string(i: int, quote: str) -> int:
        """From inside a literal, returns the index after its end, or enters an interpolation."""
        nonlocal depth
        # In a raw string (#"..."#) an escape carries the same number of #s.
        escape = "\\" + "#" * quote.count("#")
        while i < n:
            if text.startswith(quote, i):
                return i + len(quote)
            if text.startswith(escape + "(", i):
                interpolations.append((depth, quote))
                depth += 1
                return i + len(escape) + 1
            i += len(escape) + 1 if text.startswith(escape, i) else 1
        return n

    while i < n:
        c = text[i]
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
            out.append(" ")
        elif text.startswith("#/", i):  # a regex literal, which can hold a lone quote
            i = text.index("/#", i + 2) + 2
        elif opening := STRING_START.match(text, i):
            hashes, quotes = opening.groups()
            out.append('""')
            i = skip_string(opening.end(), quotes + hashes)
        elif c == ")" and interpolations and depth - 1 == interpolations[-1][0]:
            # The interpolation closes: carry on through the rest of its string.
            depth -= 1
            _, quote = interpolations.pop()
            out.append(" ")
            i = skip_string(i + 1, quote)
        else:
            depth += c == "("
            depth -= c == ")"
            out.append(c)
            i += 1
    return "".join(out)


def scan(root: Path) -> dict:
    files = {p: strip(p.read_text(encoding="utf-8")) for p in sorted(root.rglob("*.swift"))}
    owner: dict[str, Path] = {}
    for path, text in files.items():
        for match in TYPE_DECL.finditer(text):
            owner.setdefault(match.group(1), path)
    edges: dict[str, set[str]] = {}
    observers, env_objects = [], []
    for path, text in files.items():
        area = area_of(path)
        for name in set(IDENT.findall(text)):
            home = owner.get(name)
            if home is not None and area_of(home) != area:
                edges.setdefault(f"{area} -> {area_of(home)}", set()).add(name)
        if GHOSTTY_OBSERVER.search(text):
            observers.append(path.name)
        if ENV_OBJECT.search(text) and path.name != ENV_OBJECT_HOME:
            env_objects.append(path.name)
    return {
        "edges": {k: sorted(v) for k, v in sorted(edges.items())},
        "ghostty_observers": sorted(set(observers)),
        "env_objects": sorted(set(env_objects)),
    }


def violations(current: dict, baseline: dict) -> list[str]:
    found = []
    allowed = baseline.get("edges", {})
    for edge, names in current["edges"].items():
        for name in sorted(set(names) - set(allowed.get(edge, []))):
            found.append(f"new {edge} reference: {name}")
    for name in sorted(
        set(current["ghostty_observers"]) - set(baseline.get("ghostty_observers", []))
    ):
        found.append(f"{name} observes Ghostty.App; read \\.pcodeSurfaceColors for theme colours")
    return found


def rule_violations(current: dict) -> list[str]:
    """Breaks of rules that have no baseline: `--update` can't allow them."""
    return [
        f"{name} calls .environmentObject(); hand out Ghostty.App with .pcodeGhostty(ghostty), "
        f"or add any other environment object in {ENV_OBJECT_HOME}"
        for name in current["env_objects"]
    ]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--update", action="store_true", help="rewrite the baseline from the sources"
    )
    parser.add_argument("--root", type=Path, default=REPO / "app/macos/Sources")
    parser.add_argument("--baseline", type=Path, default=REPO / "app/macos/boundaries.json")
    args = parser.parse_args(argv)

    current = scan(args.root)
    if args.update:
        saved = {k: v for k, v in current.items() if k != "env_objects"}
        args.baseline.write_text(json.dumps(saved, indent=2) + "\n", encoding="utf-8")
        print(f"wrote {args.baseline}")
        return 0
    baseline = json.loads(args.baseline.read_text(encoding="utf-8"))
    found = violations(current, baseline)
    broken = rule_violations(current)
    for line in found + broken:
        print(f"swift-boundaries: {line}", file=sys.stderr)
    if found:
        print(
            "If the new coupling is intended, run "
            "`uv run python scripts/swift_boundaries.py --update` and commit the baseline.",
            file=sys.stderr,
        )
    return 1 if found or broken else 0


if __name__ == "__main__":
    sys.exit(main())
