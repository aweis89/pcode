"""Deferred self-documentation capability (`PcodeDocs`) for pcode.

Exposes `search_pcode_docs` and `read_pcode_docs` behind Pydantic AI's deferred
capability loader (`defer_loading=True`), so the baseline prompt carries only a
one-line catalog entry and zero tool-schema bloat for these tools until the
model explicitly loads `pcode_docs`.
"""

from __future__ import annotations

import difflib
import functools
import importlib.util
import math
import os
import re
import subprocess
import sys
import tempfile
from collections import Counter
from dataclasses import KW_ONLY, dataclass, field
from pathlib import Path
from typing import Any

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.toolsets import AbstractToolset, FunctionToolset

from pcode.ext import EXTENSION_GUIDE

PCODE_DOCS_ID = "pcode_docs"
PCODE_DOCS_DESCRIPTION = (
    "Search and read pcode's own documentation (commands, CLI flags, configuration, "
    "keybindings, sessions, MCP, providers, extensions, and harness capabilities). Load when asked "
    "how pcode works, how to configure or extend it, or to look up pcode features."
)
PCODE_DOCS_INSTRUCTIONS = (
    "You have `search_pcode_docs` and `read_pcode_docs` to consult pcode's documentation.\n"
    "- Call `search_pcode_docs(query)` to find relevant sections by keyword or command name.\n"
    "- Call `read_pcode_docs()` with an empty path to list all available documents.\n"
    "- Call `read_pcode_docs(path)` with a doc path (e.g. `docs/mcp.md`, `extension_guide.md`, "
    "`README.md`, `reference/cli.md` for command-line flags) to read the whole document, or a "
    "heading outline if it exceeds 50,000 chars.\n"
    "- Call `read_pcode_docs('doc_path#anchor')` to read a specific section and its subsections."
)

# The wheel ships README.md and docs/**/*.md here (see pyproject.toml), laid out
# like a checkout, so an install without git still serves version-matched docs.
BUNDLED_DOCS_DIR = Path(__file__).resolve().with_name("_docs")
CLI_REFERENCE_PATH = "reference/cli.md"
# (heading, arguments): help captured from the installed `pcode` for the CLI reference.
CLI_HELP_COMMANDS: tuple[tuple[str, tuple[str, ...]], ...] = (
    ("pcode", ("--help",)),
    ("pcode task", ("task", "--help")),
    ("pcode schedules", ("schedules", "--help")),
    ("pcode app-ui", ("app-ui", "--help")),
    ("pcode browser-check", ("browser-check", "--help")),
)
_HELP_SCRIPT = "import sys; sys.argv[0] = 'pcode'; from pcode.cli import main; main()"
HELP_TIMEOUT = 30.0

MAX_DOC_CHARS = 50_000
DEFAULT_SEARCH_LIMIT = 10
MAX_SNIPPET_CHARS = 240
MAX_DESCRIPTION_CHARS = 140

_FENCE_RE = re.compile(r"^\s*(`{3,}|~{3,})")
_HEADING_RE = re.compile(r"^(#{1,6})\s+(.+?)\s*#*\s*$")
_MD_LINK_RE = re.compile(r"\[([^\]]+)\]\([^)]+\)")
_HTML_TAG_RE = re.compile(r"<[^>]+>")
_INLINE_STYLE_RE = re.compile(r"`+|~~|\*+|(?<!\w)_+|_+(?!\w)")
_NON_SLUG_RE = re.compile(r"[^\w\s-]", re.UNICODE)
_SLUG_SEP_RE = re.compile(r"[-\s]+")
_TOKEN_RE = re.compile(r"/?[a-z0-9]+(?:[-_][a-z0-9]+)*", re.IGNORECASE)
_SUBTOKEN_RE = re.compile(r"[a-z0-9]+", re.IGNORECASE)
_IMAGE_OR_BADGE_RE = re.compile(r"^!\[.*\]\(.*\)$|^\[!\[.*\]\(.*\)\]\(.*\)$")
_FRONTMATTER_RE = re.compile(r"\A---\s*\n.*?\n---\s*(?:\n|\Z)", re.DOTALL)

_STOPWORDS = frozenset(
    {
        "a",
        "an",
        "and",
        "are",
        "as",
        "at",
        "be",
        "by",
        "for",
        "from",
        "how",
        "in",
        "is",
        "it",
        "of",
        "on",
        "or",
        "that",
        "the",
        "this",
        "to",
        "with",
    }
)


@dataclass(frozen=True)
class DocSection:
    """A heading-delimited section (or preamble) within a markdown document."""

    doc_path: str
    doc_title: str
    category: str
    heading: str
    breadcrumb: str
    anchor: str
    level: int
    own_text: str
    full_text: str
    subsections: tuple[tuple[int, str, str, int], ...] = ()

    @property
    def ref(self) -> str:
        return f"{self.doc_path}#{self.anchor}" if self.anchor else self.doc_path


@dataclass(frozen=True)
class IndexedDoc:
    """One indexed markdown document and its parsed sections."""

    path: str
    title: str
    description: str
    category: str  # "pcode" or "harness"
    content: str
    sections: tuple[DocSection, ...]

    def heading_sections(self) -> list[DocSection]:
        return [section for section in self.sections if section.anchor]


def _clean_markdown_inline(text: str) -> str:
    """Strip inline markdown syntax for clean titles, slugs, and snippets."""
    text = _MD_LINK_RE.sub(r"\1", text)
    text = _HTML_TAG_RE.sub("", text)
    text = _INLINE_STYLE_RE.sub("", text)
    return " ".join(text.split())


def slugify(heading: str) -> str:
    """Convert a Markdown heading into a GitHub/Zensical-style URL anchor slug."""
    cleaned = _clean_markdown_inline(heading).lower()
    cleaned = _NON_SLUG_RE.sub("", cleaned)
    cleaned = _SLUG_SEP_RE.sub("-", cleaned).strip("-")
    return cleaned or "section"


def _tokenize(text: str) -> list[str]:
    """Extract lowercase search terms, keeping slash commands and splitting compounds."""
    tokens: list[str] = []
    for raw in _TOKEN_RE.findall(text.lower()):
        tokens.append(raw)
        if raw.startswith("/"):
            stripped = raw[1:]
            if stripped:
                tokens.append(stripped)
        if "-" in raw or "_" in raw:
            for part in _SUBTOKEN_RE.findall(raw):
                if part != raw:
                    tokens.append(part)
    return tokens


def _strip_frontmatter(text: str) -> str:
    return _FRONTMATTER_RE.sub("", text, count=1)


def _extract_description(text: str) -> str:
    """Pull a concise one-line description from the first prose paragraph."""
    body = _strip_frontmatter(text)
    in_fence = False
    fence_char = ""
    fence_len = 0
    paragraph: list[str] = []

    for line in body.splitlines():
        stripped = line.strip()
        fence = _FENCE_RE.match(line)
        if fence:
            marker = fence.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
            elif marker[0] == fence_char and len(marker) >= fence_len:
                in_fence = False
            if paragraph:
                break
            continue
        if in_fence:
            continue
        if not stripped:
            if paragraph:
                break
            continue
        if (
            stripped.startswith("#")
            or stripped.startswith("|")
            or stripped.startswith("<!--")
            or stripped in ("---", "***", "___")
            or _IMAGE_OR_BADGE_RE.match(stripped)
        ):
            if paragraph:
                break
            continue
        paragraph.append(stripped.lstrip("> ").strip())

    summary = _clean_markdown_inline(" ".join(paragraph))
    if len(summary) > MAX_DESCRIPTION_CHARS:
        summary = summary[: MAX_DESCRIPTION_CHARS - 1].rstrip() + "…"
    return summary


def _parse_markdown(doc_path: str, content: str, category: str) -> IndexedDoc:
    """Parse a markdown document into heading-anchored sections, ignoring code fences."""
    lines = content.splitlines()
    # Skip leading YAML frontmatter lines for heading detection.
    start_idx = 0
    if lines and lines[0].strip() == "---":
        for idx in range(1, len(lines)):
            if lines[idx].strip() == "---":
                start_idx = idx + 1
                break

    headings: list[tuple[int, int, str, str]] = []  # (line_idx, level, raw_title, unique_anchor)
    slug_counts: Counter[str] = Counter()
    in_fence = False
    fence_char = ""
    fence_len = 0

    for idx in range(start_idx, len(lines)):
        line = lines[idx]
        fence = _FENCE_RE.match(line)
        if fence:
            marker = fence.group(1)
            if not in_fence:
                in_fence = True
                fence_char = marker[0]
                fence_len = len(marker)
            elif marker[0] == fence_char and len(marker) >= fence_len:
                in_fence = False
            continue
        if in_fence:
            continue
        match = _HEADING_RE.match(line)
        if not match:
            continue
        level = len(match.group(1))
        title = _clean_markdown_inline(match.group(2))
        base = slugify(match.group(2))
        count = slug_counts[base]
        slug_counts[base] += 1
        anchor = base if count == 0 else f"{base}-{count}"
        headings.append((idx, level, title, anchor))

    doc_title = next((title for _, lvl, title, _ in headings if lvl == 1), None)
    if doc_title is None:
        doc_title = (
            headings[0][2]
            if headings
            else Path(doc_path).stem.replace("-", " ").replace("_", " ").title()
        )
    description = _extract_description(content)

    sections: list[DocSection] = []
    # Preamble (or entire document when there are no headings).
    first_heading_line = headings[0][0] if headings else len(lines)
    preamble = "\n".join(lines[start_idx:first_heading_line]).strip()
    if preamble or not headings:
        sections.append(
            DocSection(
                doc_path=doc_path,
                doc_title=doc_title,
                category=category,
                heading=doc_title,
                breadcrumb=doc_title,
                anchor="",
                level=0,
                own_text=preamble,
                full_text=content if not headings else preamble,
            )
        )

    # Track ancestor heading titles for clear search breadcrumbs.
    stack: list[tuple[int, str]] = []
    for i, (line_idx, level, title, anchor) in enumerate(headings):
        while stack and stack[-1][0] >= level:
            stack.pop()
        stack.append((level, title))
        breadcrumb = " > ".join(name for _, name in stack)

        # `own_text` stops at the next heading of any level (avoids duplicate hits).
        next_any_line = headings[i + 1][0] if i + 1 < len(headings) else len(lines)
        own_text = "\n".join(lines[line_idx:next_any_line]).strip()

        # `full_text` includes all nested subsections until a heading of level <= current.
        full_end_line = len(lines)
        sub_entries: list[tuple[int, str, str, int]] = []
        for j in range(i + 1, len(headings)):
            sub_line, sub_level, sub_title, sub_anchor = headings[j]
            if sub_level <= level:
                full_end_line = sub_line
                break
            # Compute this subsection's full span size for the outline.
            sub_end = len(lines)
            for k in range(j + 1, len(headings)):
                if headings[k][1] <= sub_level:
                    sub_end = headings[k][0]
                    break
            sub_chars = len("\n".join(lines[sub_line:sub_end]))
            sub_entries.append((sub_level, sub_title, sub_anchor, sub_chars))

        full_text = "\n".join(lines[line_idx:full_end_line]).strip()
        sections.append(
            DocSection(
                doc_path=doc_path,
                doc_title=doc_title,
                category=category,
                heading=title,
                breadcrumb=breadcrumb,
                anchor=anchor,
                level=level,
                own_text=own_text,
                full_text=full_text,
                subsections=tuple(sub_entries),
            )
        )

    return IndexedDoc(
        path=doc_path,
        title=doc_title,
        description=description,
        category=category,
        content=content,
        sections=tuple(sections),
    )


def detect_repo_root() -> Path | None:
    """Locate the pcode checkout root when running from an editable/source install."""
    parents = Path(__file__).resolve().parents
    if len(parents) < 3:
        return None
    candidate = parents[2]
    if (candidate / "src" / "pcode").is_dir() and (
        (candidate / "docs").is_dir() or (candidate / "README.md").is_file()
    ):
        return candidate
    return None


def bundled_docs_root() -> Path | None:
    """The docs packaged inside an installed wheel, or None when absent."""
    return BUNDLED_DOCS_DIR if BUNDLED_DOCS_DIR.is_dir() else None


def installed_version() -> str:
    """The installed pcode distribution version, or `unknown`."""
    from importlib.metadata import PackageNotFoundError, version

    try:
        return version("pcode")
    except PackageNotFoundError:
        return "unknown"


def _run_help(args: tuple[str, ...]) -> str:
    """Capture `pcode ARGS` output from this interpreter, so it matches the installed code."""
    env = {**os.environ, "COLUMNS": "100", "NO_COLOR": "1", "PYTHON_COLORS": "0"}
    try:
        # A private empty cwd: `pcode --help` reads the current project's
        # preferences, and `-P` keeps the cwd off sys.path so a shared temp
        # directory cannot plant modules.
        with tempfile.TemporaryDirectory(prefix="pcode-help-") as cwd:
            result = subprocess.run(
                [sys.executable, "-P", "-c", _HELP_SCRIPT, *args],
                capture_output=True,
                text=True,
                stdin=subprocess.DEVNULL,
                cwd=cwd,
                env=env,
                timeout=HELP_TIMEOUT,
                check=False,
            )
    except (OSError, subprocess.TimeoutExpired) as error:
        return f"(unavailable: {error})"
    output = result.stdout.strip()
    if result.returncode != 0 or not output:
        detail = (result.stderr.strip().splitlines() or [f"exit {result.returncode}"])[-1]
        return f"(unavailable: {detail})"
    return output


@functools.cache
def cli_reference() -> str:
    """Markdown of the installed `pcode` command-line help, generated once per process."""
    from pcode.config import PROJECT_USAGE
    from pcode.config import USAGE as CONFIG_USAGE

    parts = [
        "# Command-line reference",
        "",
        f"Help text of the installed pcode {installed_version()}, captured from its own "
        "`--help` output, so flags and subcommands match this version exactly.",
    ]
    for heading, args in CLI_HELP_COMMANDS:
        parts += ["", f"## {heading}", "", "```text", _run_help(args), "```"]
    parts += [
        "",
        "## pcode config",
        "",
        "Read and change global defaults without starting a session. Every settings key is "
        "listed in `docs/configuration.md#settings-reference`.",
        "",
        "```text",
        f"pcode {CONFIG_USAGE}",
        f"pcode {PROJECT_USAGE}",
        "```",
    ]
    return "\n".join(parts) + "\n"


def _harness_package_dir() -> Path | None:
    """Return the installed `pydantic_ai_harness` package directory, or None."""
    try:
        spec = importlib.util.find_spec("pydantic_ai_harness")
    except ImportError, ValueError:
        return None
    if spec is None or not spec.origin:
        return None
    return Path(spec.origin).resolve().parent


def _read_utf8(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None


def _format_outline(doc_path: str, entries: list[tuple[int, str, str, int]]) -> str:
    if not entries:
        return "(no headings)"
    min_level = min(level for level, _, _, _ in entries)
    lines: list[str] = []
    for level, title, anchor, chars in entries:
        indent = "  " * (level - min_level)
        lines.append(f"{indent}- `{doc_path}#{anchor}` — {title} ({chars:,} chars)")
    return "\n".join(lines)


def _extract_snippet(text: str, query: str, query_terms: set[str]) -> str:
    """Extract a short snippet centered on the best matching line of `text`."""
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    # Skip the leading markdown heading line when prose follows.
    body_lines = lines[1:] if len(lines) > 1 and lines[0].startswith("#") else lines
    if not body_lines:
        return ""

    query_lower = query.lower().strip()
    best_idx = 0
    best_score = -1
    for idx, line in enumerate(body_lines):
        lower = line.lower()
        score = 0
        if query_lower and query_lower in lower:
            score += 10
        line_tokens = set(_tokenize(lower))
        score += len(line_tokens & query_terms) * 2
        if score > best_score:
            best_score = score
            best_idx = idx

    # Combine the best matching line with a neighboring line for context.
    window = body_lines[best_idx : best_idx + 2]
    snippet = _clean_markdown_inline(" ".join(window))
    if len(snippet) <= MAX_SNIPPET_CHARS:
        return snippet

    # Center around the first matched term inside a long paragraph.
    lower_snippet = snippet.lower()
    pos = lower_snippet.find(query_lower) if query_lower else -1
    if pos < 0:
        positions = [lower_snippet.find(term) for term in query_terms if term in lower_snippet]
        pos = min(positions) if positions else 0

    start = max(0, pos - MAX_SNIPPET_CHARS // 3)
    end = start + MAX_SNIPPET_CHARS
    trimmed = snippet[start:end].strip()
    if start > 0:
        trimmed = "…" + trimmed
    if end < len(snippet):
        trimmed = trimmed + "…"
    return trimmed


class DocsIndex:
    """In-memory index of pcode and optional Harness markdown documentation."""

    def __init__(self, docs: list[IndexedDoc], *, max_chars: int = MAX_DOC_CHARS) -> None:
        self.docs: tuple[IndexedDoc, ...] = tuple(docs)
        self.max_chars = max_chars
        self._by_path: dict[str, IndexedDoc] = {doc.path: doc for doc in self.docs}
        self._by_lower: dict[str, IndexedDoc] = {doc.path.lower(): doc for doc in self.docs}

        # Precompute search data across every section.
        self._sections: tuple[DocSection, ...] = tuple(
            section for doc in self.docs for section in doc.sections
        )
        self._heading_tokens: list[set[str]] = []
        self._body_counts: list[Counter[str]] = []
        doc_freq: Counter[str] = Counter()

        for section in self._sections:
            h_tokens = set(_tokenize(f"{section.doc_path} {section.breadcrumb} {section.heading}"))
            b_counts = Counter(_tokenize(section.own_text))
            self._heading_tokens.append(h_tokens)
            self._body_counts.append(b_counts)
            for term in h_tokens | set(b_counts):
                doc_freq[term] += 1

        total = max(len(self._sections), 1)
        self._idf: dict[str, float] = {
            term: math.log((total + 1.0) / (freq + 0.5)) + 1.0 for term, freq in doc_freq.items()
        }

    def catalog(self) -> str:
        """List all indexed doc paths with brief titles and descriptions."""
        if not self.docs:
            return "No pcode documentation files are available in this installation."

        pcode_docs = [doc for doc in self.docs if doc.category == "pcode"]
        harness_docs = [doc for doc in self.docs if doc.category == "harness"]

        lines: list[str] = [
            f"Installed pcode version: {installed_version()}. Available pcode documentation "
            "(pass a path to `read_pcode_docs`, or search across all sections with "
            "`search_pcode_docs`):"
        ]

        if pcode_docs:
            lines.append("")
            lines.append("## pcode docs")
            for doc in pcode_docs:
                desc = f": {doc.description}" if doc.description else ""
                size = f" ({len(doc.content):,} chars)" if len(doc.content) > self.max_chars else ""
                lines.append(f"- `{doc.path}` — {doc.title}{size}{desc}")

        if harness_docs:
            lines.append("")
            lines.append(f"## Harness capability docs ({len(harness_docs)} installed)")
            for doc in harness_docs:
                lines.append(f"- `{doc.path}` — {doc.title}")

        return "\n".join(lines)

    @staticmethod
    def _normalize_doc_path(raw_path: str) -> str:
        normalized = raw_path.strip()
        while normalized.startswith("./"):
            normalized = normalized.removeprefix("./")
        return normalized.lstrip("/")

    def _resolve_doc(self, raw_path: str) -> IndexedDoc | None:
        normalized = self._normalize_doc_path(raw_path)
        if not normalized:
            return None
        if normalized in self._by_path:
            return self._by_path[normalized]
        lower = normalized.lower()
        if lower in self._by_lower:
            return self._by_lower[lower]

        candidates = [
            f"{lower}.md",
            f"docs/{lower}",
            f"docs/{lower}.md",
            f"harness/{lower}.md",
            f"reference/{lower}.md",
        ]
        if lower.endswith("/readme.md"):
            candidates.append(f"{lower.removesuffix('/readme.md')}.md")
        for candidate in candidates:
            if candidate in self._by_lower:
                return self._by_lower[candidate]
        return None

    def read(self, path: str = "") -> str:
        """Read the catalog (empty path), a whole doc (or outline if large), or a `#anchor`."""
        cleaned = path.strip()
        if not cleaned:
            return self.catalog()

        doc_part, sep, anchor_part = cleaned.partition("#")
        doc = self._resolve_doc(doc_part)
        if doc is None:
            suggestions = difflib.get_close_matches(
                self._normalize_doc_path(doc_part),
                list(self._by_path),
                n=5,
                cutoff=0.4,
            )
            hint = (
                " Did you mean: " + ", ".join(f"`{item}`" for item in suggestions) + "?"
                if suggestions
                else ""
            )
            return (
                f"Documentation path not found: `{doc_part}`.{hint} "
                "Call `read_pcode_docs('')` to list all available docs or use `search_pcode_docs`."
            )

        if not sep:
            return self._read_doc(doc)
        return self._read_section(doc, anchor_part.strip())

    def _read_doc(self, doc: IndexedDoc) -> str:
        if len(doc.content) <= self.max_chars:
            return doc.content

        entries = [
            (section.level, section.heading, section.anchor, len(section.full_text))
            for section in doc.heading_sections()
        ]
        outline = _format_outline(doc.path, entries)
        return (
            f"`{doc.path}` is {len(doc.content):,} chars (exceeds the {self.max_chars:,}-char "
            "limit). Read a specific section with `read_pcode_docs('doc_path#anchor')`:\n\n"
            f"{outline}"
        )

    def _read_section(self, doc: IndexedDoc, anchor: str) -> str:
        headings = doc.heading_sections()
        if not anchor:
            return self._read_doc(doc)

        anchor_lower = anchor.lower()
        anchor_slug = slugify(anchor)
        section = next(
            (s for s in headings if s.anchor.lower() == anchor_lower),
            None,
        ) or next(
            (s for s in headings if s.anchor.lower() == anchor_slug),
            None,
        )
        if section is None:
            available = _format_outline(
                doc.path,
                [(s.level, s.heading, s.anchor, len(s.full_text)) for s in headings],
            )
            return (
                f"Anchor `#{anchor}` not found in `{doc.path}`.\n\n"
                f"Available sections in `{doc.path}`:\n{available}"
            )

        if len(section.full_text) <= self.max_chars:
            return section.full_text

        outline = _format_outline(doc.path, list(section.subsections))
        footer = (
            f"\n\n---\n*(Section `{section.ref}` truncated at {self.max_chars:,} of "
            f"{len(section.full_text):,} chars. Read a subsection directly:)*\n\n{outline}"
            if section.subsections
            else f"\n\n---\n*(Section `{section.ref}` truncated at {self.max_chars:,} of "
            f"{len(section.full_text):,} chars.)*"
        )
        budget = max(200, self.max_chars - len(footer))
        truncated = section.full_text[:budget]
        if "\n" in truncated:
            truncated = truncated.rsplit("\n", 1)[0]
        return truncated + footer

    def search(self, query: str, *, limit: int = DEFAULT_SEARCH_LIMIT) -> str:
        """Search across all indexed sections, returning ranked `doc_path#anchor` hits."""
        cleaned = query.strip()
        if not cleaned:
            return (
                "Provide a non-empty search query, or call `read_pcode_docs('')` "
                "to list all available documentation."
            )

        raw_terms = _tokenize(cleaned)
        if not raw_terms:
            return f"No searchable terms in query: `{cleaned}`."

        # Drop pure stopwords only when other meaningful terms exist.
        meaningful = [term for term in raw_terms if term not in _STOPWORDS]
        query_terms = set(meaningful or raw_terms)
        query_lower = cleaned.lower()

        scored: list[tuple[float, int, DocSection]] = []
        for idx, section in enumerate(self._sections):
            h_tokens = self._heading_tokens[idx]
            b_counts = self._body_counts[idx]

            matched_terms: set[str] = set()
            score = 0.0

            for term in query_terms:
                idf = self._idf.get(term, 1.0)
                in_heading = term in h_tokens
                tf = b_counts.get(term, 0)
                if in_heading:
                    matched_terms.add(term)
                    score += 4.0 * idf
                if tf > 0:
                    matched_terms.add(term)
                    score += (1.0 + math.log(tf)) * idf

            if not matched_terms:
                # Fallback substring match for partial identifiers/flags when exact tokens miss.
                heading_lower = f"{section.doc_path} {section.breadcrumb}".lower()
                body_lower = section.own_text.lower()
                if query_lower in heading_lower:
                    score += 6.0
                elif query_lower in body_lower:
                    score += 2.5
                else:
                    continue
            else:
                heading_lower = f"{section.doc_path} {section.breadcrumb}".lower()
                body_lower = section.own_text.lower()
                if len(query_lower) >= 3:
                    if query_lower in heading_lower:
                        score += 8.0
                    elif query_lower in body_lower:
                        score += 3.0
                # Reward matching a higher fraction of distinct query terms.
                coverage = len(matched_terms) / len(query_terms)
                score *= 0.6 + 0.8 * coverage

            # Slight preference for pcode's own docs over bundled harness docs on ties.
            if section.category == "pcode":
                score *= 1.15

            scored.append((score, -idx, section))

        if not scored:
            return (
                f"No pcode documentation matched `{cleaned}`. "
                "Try fewer or broader terms, or call `read_pcode_docs('')` to browse the catalog."
            )

        scored.sort(key=lambda item: (item[0], item[1]), reverse=True)
        top = scored[: max(1, limit)]

        lines = [f"Top {len(top)} documentation matches for `{cleaned}`:"]
        for rank, (_, _, section) in enumerate(top, 1):
            snippet = _extract_snippet(section.own_text, cleaned, query_terms)
            lines.append(f"\n{rank}. `{section.ref}` — {section.breadcrumb}")
            if snippet:
                lines.append(f"   {snippet}")
        return "\n".join(lines)


def build_index(
    *,
    repo_root: Path | None = None,
    extension_guide_path: Path | None = None,
    include_harness_docs: bool = True,
    max_chars: int = MAX_DOC_CHARS,
    auto_detect_repo: bool = True,
    include_cli_reference: bool = True,
) -> DocsIndex:
    """Discover and index pcode's documentation and optional Harness capability READMEs.

    Docs come from the source checkout when running from one, else from the copy
    bundled in the installed wheel. `include_cli_reference` adds `reference/cli.md`,
    generated from the installed `pcode --help` output.
    """
    if repo_root is not None:
        root = repo_root
    elif auto_detect_repo:
        root = detect_repo_root() or bundled_docs_root()
    else:
        root = None
    guide = extension_guide_path if extension_guide_path is not None else EXTENSION_GUIDE

    docs: list[IndexedDoc] = []
    seen: set[str] = set()

    def add(doc_path: str, file_path: Path, category: str) -> None:
        if doc_path in seen or not file_path.is_file():
            return
        content = _read_utf8(file_path)
        if content is None:
            return
        seen.add(doc_path)
        docs.append(_parse_markdown(doc_path, content, category))

    # 1. README.md (when running from a checkout that includes it).
    if root is not None:
        add("README.md", root / "README.md", "pcode")

    # 2. extension_guide.md (shipped inside the pcode package).
    add("extension_guide.md", guide, "pcode")

    # 3. docs/*.md and docs/**/*.md (when present in the checkout).
    if root is not None:
        docs_dir = root / "docs"
        if docs_dir.is_dir():
            for md_file in sorted(docs_dir.rglob("*.md")):
                rel = md_file.relative_to(docs_dir).as_posix()
                add(f"docs/{rel}", md_file, "pcode")

    # 4. Generated command-line reference for the installed version.
    if include_cli_reference:
        seen.add(CLI_REFERENCE_PATH)
        docs.append(_parse_markdown(CLI_REFERENCE_PATH, cli_reference(), "pcode"))

    # 5. Installed pydantic_ai_harness capability READMEs (optional).
    if include_harness_docs:
        harness_dir = _harness_package_dir()
        if harness_dir is not None and harness_dir.is_dir():
            for readme in sorted(harness_dir.glob("*/README.md")):
                cap_name = readme.parent.name
                if cap_name.startswith("_"):
                    continue
                add(f"harness/{cap_name}.md", readme, "harness")

    return DocsIndex(docs, max_chars=max_chars)


@functools.cache
def default_index() -> DocsIndex:
    """The installation's docs index, built on first use and shared by Conductor's tools."""
    return build_index()


@dataclass
class PcodeDocs(AbstractCapability[Any]):
    """Deferred self-documentation capability exposing pcode's docs on demand.

    Uses Pydantic AI's native `defer_loading=True` mechanism so `search_pcode_docs`
    and `read_pcode_docs` add zero baseline tool-schema tokens until the model
    loads `pcode_docs` via `load_capability`. The index itself is built lazily on
    first tool use, keeping startup fast and the cached prompt prefix byte-stable.
    """

    repo_root: Path | None = None
    extension_guide_path: Path | None = None
    include_harness_docs: bool = True
    max_chars: int = MAX_DOC_CHARS
    auto_detect_repo: bool = True
    include_cli_reference: bool = True
    _: KW_ONLY
    id: str | None = PCODE_DOCS_ID
    description: str | None = PCODE_DOCS_DESCRIPTION
    defer_loading: bool = True
    _index: DocsIndex | None = field(default=None, init=False, repr=False, compare=False)

    @property
    def index(self) -> DocsIndex:
        if self._index is None:
            self._index = build_index(
                repo_root=self.repo_root,
                extension_guide_path=self.extension_guide_path,
                include_harness_docs=self.include_harness_docs,
                max_chars=self.max_chars,
                auto_detect_repo=self.auto_detect_repo,
                include_cli_reference=self.include_cli_reference,
            )
        return self._index

    def get_instructions(self) -> str:
        return PCODE_DOCS_INSTRUCTIONS

    def get_toolset(self) -> AbstractToolset[Any]:
        toolset: FunctionToolset[Any] = FunctionToolset()

        @toolset.tool_plain
        def search_pcode_docs(query: str) -> str:
            """Search pcode's documentation across all indexed headings and sections.

            Returns the best matching sections with their `doc_path#anchor` paths
            and short excerpts so you can read the exact section with `read_pcode_docs`.

            Args:
                query: Keywords, feature name, setting name, or slash command (e.g.
                    `worktree`, `/compact`, `keybindings`, `mcp`, `extension setup`).
            """
            return self.index.search(query)

        @toolset.tool_plain
        def read_pcode_docs(path: str = "") -> str:
            """Read pcode's documentation catalog, a whole document, or a `#anchor` section.

            Args:
                path: Empty string `""` to list all available documentation paths with
                    titles and descriptions; a doc path like `docs/mcp.md` or
                    `extension_guide.md` to read the document (or its heading outline
                    if over 50,000 chars); or `doc_path#anchor` to read just that
                    section and its subsections.
            """
            return self.index.read(path)

        return toolset
