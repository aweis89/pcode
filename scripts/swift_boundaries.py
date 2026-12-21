"""Keep Pcode.app's Swift from growing new couplings (`make lint`).

All of app/macos/PCode compiles into one module, so nothing stops a Browser file from
reaching into Core or the other way round. This checks three rules against a checked-in
baseline (app/macos/boundaries.json), which may shrink freely but grows only on purpose:

- Type references between areas (Core, Browser, LSP, GUISandbox, Speech; areas come from
  file names) must already be in the baseline.
- Only the baseline's files may observe `Ghostty.App` as an environment object; a view
  that only needs theme colours reads `\\.pcodeSurfaceColors` instead.
- No `.environmentObject(` outside PCodeSurfaceColors.swift: SwiftUI roots use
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
        r"^PCode(Browser|GlobalBrowser|InspectorBrowser|Credential|Bitwarden|DomainSuffix|OpenURLServer|SystemURLHandler)",
    ),
    ("LSP", r"^PCodeLSP"),
    ("GUISandbox", r"^PCode(GUISandbox|VirtualDisplay)"),
    ("Speech", r"^PCode(Dictation|Speech|Narration)"),
]
TYPE_DECL = re.compile(
    r"^(?:(?:@\w+(?:\([^)]*\))?|public|internal|final|indirect|open)\s+)*"
    r"(?:class|struct|enum|protocol|actor|typealias)\s+([A-Z]\w*)",
    re.M,
)
IDENT = re.compile(r"\b[A-Z]\w*\b")
GHOSTTY_OBSERVER = re.compile(r"@EnvironmentObject\s+(?:private\s+)?var\s+\w+\s*:\s*Ghostty\.App\b")
ENV_OBJECT = re.compile(r"\.environmentObject\(")
ENV_OBJECT_HOME = "PCodeSurfaceColors.swift"


def area_of(path: Path) -> str:
    for area, pattern in AREAS:
        if re.search(pattern, path.name):
            return area
    return "Core"


def strip(text: str) -> str:
    """Drops comments and string literals, which name types without using them."""
    text = re.sub(r"/\*.*?\*/", " ", text, flags=re.S)
    text = re.sub(r"//[^\n]*", " ", text)
    text = re.sub(r'"""(?:.|\n)*?"""', '""', text)
    return re.sub(r'"(?:\\.|[^"\\\n])*"', '""', text)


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
    for name in current["env_objects"]:
        found.append(
            f"{name} calls .environmentObject(); use .pcodeGhostty(ghostty) at SwiftUI roots"
        )
    return found


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument(
        "--update", action="store_true", help="rewrite the baseline from the sources"
    )
    parser.add_argument("--root", type=Path, default=REPO / "app/macos/PCode")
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
    for line in found:
        print(f"swift-boundaries: {line}", file=sys.stderr)
    if found:
        print(
            "If the new coupling is intended, run `python scripts/swift_boundaries.py --update` "
            "and commit the baseline.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
