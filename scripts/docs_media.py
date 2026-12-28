"""Fail when a page of the built docs site points at a local media file that isn't there.

`zensical build --strict` checks links but not raw HTML media, and it rewrites a
`<source src>` relative to the page's .md file while leaving `<video poster>` as
written, so the same file can need a different prefix in each.
"""

import argparse
import sys
import tomllib
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit

REPO = Path(__file__).resolve().parent.parent


class MediaPaths(HTMLParser):
    """Collects every `src` and `poster` on a page, but an iframe's, which is a page."""

    def __init__(self) -> None:
        super().__init__()
        self.found: list[str] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag == "iframe":
            return
        self.found += [value for name, value in attrs if name in ("src", "poster") and value]


def missing(site: Path, base: str) -> list[str]:
    """`page: path` for each local path with no file. `base` is the site's URL path."""
    broken = []
    for page in sorted(site.rglob("*.html")):
        parser = MediaPaths()
        parser.feed(page.read_text(encoding="utf-8"))
        for value in dict.fromkeys(parser.found):
            url = urlsplit(value)
            if url.scheme or url.netloc or not url.path:
                continue
            path = unquote(url.path)
            if path.startswith("/"):
                target = (
                    site / path.removeprefix(base).lstrip("/") if path.startswith(base) else None
                )
            else:
                target = page.parent / path
            # Out of the site is missing too: `..` may land on a file in the repo.
            if (
                target is None
                or not target.is_file()
                or not target.resolve().is_relative_to(site.resolve())
            ):
                broken.append(f"{page.relative_to(site)}: {value}")
    return broken


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", type=Path, default=REPO / "zensical.toml")
    args = parser.parse_args(argv)
    project = tomllib.loads(args.config.read_text(encoding="utf-8"))["project"]
    site = args.config.parent / project["site_dir"]
    if not (site / "index.html").is_file():
        print(f"docs-media: no built site in {site}", file=sys.stderr)
        return 1
    broken = missing(site, urlsplit(project["site_url"]).path)
    for line in broken:
        print(f"docs-media: no such file: {line}", file=sys.stderr)
    return 1 if broken else 0


if __name__ == "__main__":
    sys.exit(main())
