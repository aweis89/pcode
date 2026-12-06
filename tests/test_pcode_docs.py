"""Tests for the deferred `PcodeDocs` self-documentation capability."""

from __future__ import annotations

import asyncio
from pathlib import Path

from pydantic_ai import Agent
from pydantic_ai.messages import ModelResponse, TextPart, ToolCallPart, ToolReturnPart
from pydantic_ai.models.function import FunctionModel

from pcode.agent import create_coder
from pcode.context_breakdown import ANONYMOUS_LABEL, instruction_rows, source_id
from pcode.pcode_docs import (
    MAX_DOC_CHARS,
    PCODE_DOCS_ID,
    PcodeDocs,
    build_index,
    slugify,
)
from pcode.tool_display import label, target


def _write_fixture_repo(tmp_path: Path) -> tuple[Path, Path]:
    """Create a minimal synthetic pcode checkout + extension guide for deterministic tests."""
    repo = tmp_path / "repo"
    (repo / "docs" / "guide").mkdir(parents=True)

    (repo / "README.md").write_text(
        "# pcode\n\n"
        "A terminal-native AI coding agent with parallel worktrees and sessions.\n\n"
        "## Quick Start\n\n"
        "Run `pcode` in any repository to begin.\n",
        encoding="utf-8",
    )

    (repo / "docs" / "mcp.md").write_text(
        "# MCP servers\n\n"
        "MCP is **off by default** and configured in `~/.config/pcode/mcp.json`.\n\n"
        "## Enabling a server\n\n"
        "Run `/mcp on NAME` to enable a server for the active session.\n\n"
        "### OAuth login\n\n"
        "Use `/mcp login NAME` when a remote server requires OAuth.\n\n"
        "```python\n"
        "# Not a markdown heading inside a code block\n"
        "def configure_mcp():\n"
        "    return {'env': '$XDG_CONFIG_HOME'}\n"
        "```\n\n"
        "## Troubleshooting\n\n"
        "Check `pcode.is_worker` or inspect logs in `~/.local/state/pcode/`.\n",
        encoding="utf-8",
    )

    (repo / "docs" / "guide" / "parallel.md").write_text(
        "---\ntitle: Parallel\n---\n"
        "# Parallel agents\n\n"
        "Use isolated git worktrees via `task_worktree` to run workers in parallel.\n\n"
        "## Setup\n\n"
        "Enable `worktree` and `worker_isolation` preferences.\n\n"
        "## Setup\n\n"
        "Second setup section to verify duplicate anchor numbering.\n",
        encoding="utf-8",
    )

    guide = tmp_path / "extension_guide.md"
    guide.write_text(
        "# Writing a pcode extension\n\n"
        "Define `setup(pcode)` in `~/.config/pcode/extensions/my_ext.py`.\n\n"
        "## Registering slash commands\n\n"
        "Call `pcode.register_command('/standup', 'Summarize commits', handler)`.\n",
        encoding="utf-8",
    )
    return repo, guide


def test_slugify_matches_github_and_zensical_anchors():
    assert slugify("Running a command yourself: `!command`") == "running-a-command-yourself-command"
    assert slugify("Side questions (`/btw`)") == "side-questions-btw"
    assert slugify("Keys and layout") == "keys-and-layout"
    assert slugify("File references with `@`") == "file-references-with"


def test_catalog_lists_indexed_docs_with_titles_and_descriptions(tmp_path):
    repo, guide = _write_fixture_repo(tmp_path)
    index = build_index(
        repo_root=repo,
        extension_guide_path=guide,
        include_harness_docs=False,
    )

    catalog = index.read("")
    assert index.read("   ") == catalog
    assert "`README.md` — pcode:" in catalog
    assert "`extension_guide.md` — Writing a pcode extension:" in catalog
    assert "`docs/mcp.md` — MCP servers:" in catalog
    assert "`docs/guide/parallel.md` — Parallel agents:" in catalog
    # Preserves paths and identifiers rather than stripping `_` or `~`.
    assert "~/.config/pcode/mcp.json" in catalog
    # Harness section omitted when include_harness_docs=False.
    assert "Harness capability docs" not in catalog


def test_catalog_includes_installed_harness_docs_when_enabled(tmp_path):
    repo, guide = _write_fixture_repo(tmp_path)
    index = build_index(
        repo_root=repo,
        extension_guide_path=guide,
        include_harness_docs=True,
    )
    catalog = index.read("")
    assert "## pcode docs" in catalog
    assert "## Harness capability docs" in catalog
    assert "`harness/shell.md`" in catalog
    # pcode docs come before harness docs.
    assert catalog.index("## pcode docs") < catalog.index("## Harness capability docs")

    # Reading a harness doc works both by canonical path and `/README.md` alias.
    shell_doc = index.read("harness/shell.md")
    assert "# " in shell_doc
    assert index.read("harness/shell/README.md") == shell_doc


def test_section_anchor_lookup_includes_subsections_and_ignores_code_fences(tmp_path):
    repo, guide = _write_fixture_repo(tmp_path)
    index = build_index(
        repo_root=repo,
        extension_guide_path=guide,
        include_harness_docs=False,
    )

    section = index.read("docs/mcp.md#enabling-a-server")
    assert "## Enabling a server" in section
    assert "### OAuth login" in section
    assert "# Not a markdown heading inside a code block" in section
    # Stops before the next sibling ## heading.
    assert "## Troubleshooting" not in section

    # Code-block comment was NOT indexed as a heading anchor.
    missing = index.read("docs/mcp.md#not-a-markdown-heading-inside-a-code-block")
    assert "not found" in missing.lower()
    assert "docs/mcp.md#enabling-a-server" in missing

    # Subsection anchor reads just the subsection.
    sub = index.read("docs/mcp.md#oauth-login")
    assert "### OAuth login" in sub
    assert "## Enabling a server" not in sub
    assert "## Troubleshooting" not in sub

    # Duplicate heading names get GitHub-style `-1` suffix.
    first_setup = index.read("docs/guide/parallel.md#setup")
    second_setup = index.read("docs/guide/parallel.md#setup-1")
    assert "worker_isolation" in first_setup
    assert "Second setup section" not in first_setup
    assert "Second setup section" in second_setup


def test_path_resolution_aliases_and_unknown_path_hints(tmp_path):
    repo, guide = _write_fixture_repo(tmp_path)
    index = build_index(
        repo_root=repo,
        extension_guide_path=guide,
        include_harness_docs=False,
    )

    full = index.read("docs/mcp.md")
    assert index.read("./docs/mcp.md") == full
    assert index.read("mcp.md") == full
    assert index.read("docs/mcp") == full
    assert index.read("extension_guide") == index.read("extension_guide.md")

    unknown = index.read("docs/mcpp.md")
    assert "not found" in unknown.lower()
    assert "`docs/mcp.md`" in unknown


def test_large_doc_returns_heading_outline_instead_of_full_text(tmp_path):
    repo, guide = _write_fixture_repo(tmp_path)
    big_doc = repo / "docs" / "huge.md"
    big_doc.write_text(
        "# Huge reference\n\n"
        "## Part One\n\n"
        + ("Alpha details.\n" * 60)
        + "\n### Part One Sub A\n\n"
        + ("Sub A content.\n" * 40)
        + "\n## Part Two\n\n"
        + ("Beta details.\n" * 60),
        encoding="utf-8",
    )

    index = build_index(
        repo_root=repo,
        extension_guide_path=guide,
        include_harness_docs=False,
        max_chars=1_200,
    )

    outline = index.read("docs/huge.md")
    assert "exceeds the 1,200-char limit" in outline
    assert "`docs/huge.md#part-one`" in outline
    assert "`docs/huge.md#part-one-sub-a`" in outline
    assert "`docs/huge.md#part-two`" in outline
    # Full repeated body is not dumped.
    assert "Alpha details." not in outline

    # Reading a section that is STILL > max_chars returns a truncated prefix + subsection outline.
    truncated = index.read("docs/huge.md#part-one")
    assert "## Part One" in truncated
    assert "truncated" in truncated.lower()
    assert "`docs/huge.md#part-one-sub-a`" in truncated
    assert len(truncated) <= 1_200

    # Reading the smaller subsection directly returns it in full.
    sub = index.read("docs/huge.md#part-one-sub-a")
    assert "### Part One Sub A" in sub
    assert "truncated" not in sub.lower()


def test_real_repo_docs_exceeding_50k_chars_return_outline():
    """Real checkout docs (like docs/commands.md > 50k chars) use the outline fallback."""
    docs = PcodeDocs(include_harness_docs=False)
    commands_doc = docs.index.read("docs/commands.md")
    assert f"exceeds the {MAX_DOC_CHARS:,}-char limit" in commands_doc
    assert "`docs/commands.md#slash-commands`" in commands_doc

    # Reading a real section by anchor returns its content.
    section = docs.index.read("docs/commands.md#running-a-command-yourself-command")
    assert "## Running a command yourself:" in section
    assert len(section) <= MAX_DOC_CHARS


def test_search_ranking_and_snippets(tmp_path):
    repo, guide = _write_fixture_repo(tmp_path)
    index = build_index(
        repo_root=repo,
        extension_guide_path=guide,
        include_harness_docs=False,
    )

    # Slash command query finds the exact section first.
    mcp_hits = index.search("/mcp login")
    assert "`docs/mcp.md#oauth-login`" in mcp_hits
    assert "OAuth" in mcp_hits

    # Compound identifier splitting (`worktree` matches `task_worktree`).
    worktree_hits = index.search("worktree")
    assert "`docs/guide/parallel.md#" in worktree_hits

    # Preserves snake_case identifiers in snippets.
    worker_hits = index.search("pcode.is_worker")
    assert "`docs/mcp.md#troubleshooting`" in worker_hits
    assert "pcode.is_worker" in worker_hits

    # Empty and unmatched queries fail gracefully.
    assert "non-empty" in index.search("   ").lower()
    assert "no pcode documentation matched" in index.search("xyzzy_nonexistent_token_999").lower()


def test_missing_docs_directory_degrades_gracefully(tmp_path):
    """Installed package without docs/ or README.md still serves extension_guide.md."""
    guide = tmp_path / "extension_guide.md"
    guide.write_text("# Writing a pcode extension\n\nDefine `setup(pcode)`.\n", encoding="utf-8")
    empty_root = tmp_path / "no_docs_here"
    empty_root.mkdir()

    index = build_index(
        repo_root=empty_root,
        extension_guide_path=guide,
        include_harness_docs=False,
    )
    catalog = index.read("")
    assert "`extension_guide.md`" in catalog
    assert "docs/" not in catalog
    assert "README.md" not in catalog
    assert "Define `setup(pcode)`." in index.read("extension_guide.md")

    # Even if nothing at all exists on disk, tools never raise.
    empty = build_index(
        repo_root=empty_root,
        extension_guide_path=tmp_path / "missing_guide.md",
        include_harness_docs=False,
        auto_detect_repo=False,
        include_cli_reference=False,
    )
    assert "No pcode documentation files" in empty.read("")
    assert "not found" in empty.read("docs/mcp.md").lower()
    assert "no pcode documentation matched" in empty.search("mcp").lower()


def test_deferred_capability_lifecycle_and_stable_prompt_prefix(tmp_path):
    """PcodeDocs is hidden until loaded and keeps the cached prompt prefix stable."""
    repo, guide = _write_fixture_repo(tmp_path)
    docs_cap = PcodeDocs(
        repo_root=repo,
        extension_guide_path=guide,
        include_harness_docs=False,
    )
    assert docs_cap.id == PCODE_DOCS_ID
    assert docs_cap.defer_loading is True
    # Index is built lazily, not at capability construction time.
    assert docs_cap._index is None

    observed_tools: list[list[str]] = []
    observed_instructions: list[str | None] = []
    tool_returns: dict[str, str] = {}

    async def model(messages, info):
        observed_tools.append([tool.name for tool in info.function_tools])
        observed_instructions.append(info.instructions)
        for message in messages:
            for part in message.parts:
                if isinstance(part, ToolReturnPart):
                    tool_returns[part.tool_name] = str(part.content)

        step = len(observed_tools)
        if step == 1:
            return ModelResponse(
                parts=[
                    ToolCallPart("load_capability", {"id": PCODE_DOCS_ID}, tool_call_id="load-1")
                ]
            )
        if step == 2:
            return ModelResponse(
                parts=[
                    ToolCallPart("search_pcode_docs", {"query": "/mcp login"}, tool_call_id="s-1")
                ]
            )
        if step == 3:
            return ModelResponse(
                parts=[
                    ToolCallPart(
                        "read_pcode_docs", {"path": "docs/mcp.md#oauth-login"}, tool_call_id="r-1"
                    )
                ]
            )
        return ModelResponse(parts=[TextPart("All set.")])

    agent = Agent(FunctionModel(model), instructions="Base prompt.", capabilities=[docs_cap])
    result = asyncio.run(agent.run("How do I authenticate an MCP server?"))
    assert result.output == "All set."

    # Step 1: zero schema bloat — docs tools are NOT exposed before load_capability.
    assert "load_capability" in observed_tools[0]
    assert "search_pcode_docs" not in observed_tools[0]
    assert "read_pcode_docs" not in observed_tools[0]
    # Catalog mentions pcode_docs.
    assert PCODE_DOCS_ID in (observed_instructions[0] or "")

    # Step 2+: docs tools are revealed after loading.
    assert "search_pcode_docs" in observed_tools[1]
    assert "read_pcode_docs" in observed_tools[1]

    # Cached prompt prefix stays byte-identical across all requests even after loading.
    assert observed_instructions[0] == observed_instructions[1] == observed_instructions[2]

    # Real tool results flowed back to the model.
    assert "docs/mcp.md#oauth-login" in tool_returns["search_pcode_docs"]
    assert "### OAuth login" in tool_returns["read_pcode_docs"]


def test_create_coder_wires_deferred_pcode_docs_with_clean_status_attribution(tmp_path):
    coder = create_coder(tmp_path, delegation=False)
    docs_caps = [cap for cap in coder.capabilities if isinstance(cap, PcodeDocs)]
    assert len(docs_caps) == 1
    assert docs_caps[0].id == PCODE_DOCS_ID
    assert docs_caps[0].defer_loading is True

    captured: dict = {}

    async def stream_model(messages, info):
        captured["tools"] = [tool.name for tool in info.function_tools]
        captured["instruction_parts"] = list(info.model_request_parameters.instruction_parts or [])
        yield "ok"

    agent = Agent(
        FunctionModel(stream_function=stream_model),
        instructions="Terminal notes.",
        capabilities=[coder],
    )
    asyncio.run(agent.run("hi"))

    # Baseline request hides the docs tool schemas behind load_capability.
    assert "load_capability" in captured["tools"]
    assert "search_pcode_docs" not in captured["tools"]
    assert "read_pcode_docs" not in captured["tools"]

    # /status attribution names deferred capabilities cleanly with no unnamed bucket.
    parts = captured["instruction_parts"]
    assert "deferred_capabilities" in {source_id(part) for part in parts}
    labels = {row.label for row in instruction_rows(parts)}
    assert "Deferred capabilities" in labels
    assert ANONYMOUS_LABEL not in labels


def test_tool_display_labels_and_targets_for_docs_tools():
    assert label("load_capability") == "Load capability"
    assert label("search_pcode_docs") == "Search pcode docs"
    assert label("read_pcode_docs") == "Read pcode docs"
    assert target("load_capability", {"id": "pcode_docs"}) == "pcode_docs"
    assert target("search_pcode_docs", {"query": "/compact"}) == "/compact"
    assert (
        target("read_pcode_docs", {"path": "docs/mcp.md#oauth-login"}) == "docs/mcp.md#oauth-login"
    )
    assert target("read_pcode_docs", {"path": ""}) == "catalog"
    assert target("read_pcode_docs", {}) == "catalog"


def test_pcode_docs_normalize_path_preserves_leading_dot_and_strips_dot_slash():
    from pcode.pcode_docs import DocsIndex, IndexedDoc

    docs = [
        IndexedDoc(
            path="docs/configuration.md",
            title="Configuration",
            description="",
            category="pcode",
            content="# Configuration\nbody",
            sections=(),
        ),
        IndexedDoc(
            path="hidden.md",
            title="Hidden",
            description="",
            category="pcode",
            content="# Hidden\nbody",
            sections=(),
        ),
    ]
    index = DocsIndex(docs)
    assert index._resolve_doc("./docs/configuration.md") is docs[0]
    assert index._resolve_doc("././docs/configuration.md") is docs[0]
    assert index._resolve_doc("/docs/configuration.md") is docs[0]
    # Must not strip a bare leading `.` from `.hidden.md` into `hidden.md`.
    assert index._resolve_doc(".hidden.md") is None


def test_installed_wheel_falls_back_to_bundled_docs(tmp_path, monkeypatch):
    """Without a checkout, docs come from the copy packaged at `pcode/_docs`."""
    from pcode import pcode_docs

    bundled = tmp_path / "_docs"
    (bundled / "docs" / "guide").mkdir(parents=True)
    (bundled / "README.md").write_text("# pcode\n\nBundled readme.\n", encoding="utf-8")
    (bundled / "docs" / "mcp.md").write_text("# MCP\n\nBundled MCP page.\n", encoding="utf-8")
    (bundled / "docs" / "guide" / "shell.md").write_text("# Shell\n\nBody.\n", encoding="utf-8")
    monkeypatch.setattr(pcode_docs, "detect_repo_root", lambda: None)
    monkeypatch.setattr(pcode_docs, "BUNDLED_DOCS_DIR", bundled)

    index = build_index(include_harness_docs=False, include_cli_reference=False)
    catalog = index.read("")
    assert "`README.md`" in catalog
    assert "`docs/mcp.md`" in catalog
    assert "`docs/guide/shell.md`" in catalog
    assert "Bundled MCP page." in index.read("docs/mcp.md")

    # A source checkout still wins over the bundled copy.
    repo, guide = _write_fixture_repo(tmp_path)
    monkeypatch.setattr(pcode_docs, "detect_repo_root", lambda: repo)
    checkout = build_index(
        extension_guide_path=guide, include_harness_docs=False, include_cli_reference=False
    )
    assert "`docs/guide/parallel.md`" in checkout.read("")
    assert "Bundled MCP page." not in checkout.read("docs/mcp.md")


def test_cli_reference_is_indexed_searchable_and_versioned(tmp_path, monkeypatch):
    from pcode import pcode_docs

    def fake_help(args):
        return f"usage: pcode {' '.join(args[:-1])} [--attach [HOST]]".replace("  ", " ")

    monkeypatch.setattr(pcode_docs, "_run_help", fake_help)
    monkeypatch.setattr(pcode_docs, "installed_version", lambda: "9.9.9")
    pcode_docs.cli_reference.cache_clear()
    try:
        repo, guide = _write_fixture_repo(tmp_path)
        index = build_index(repo_root=repo, extension_guide_path=guide, include_harness_docs=False)
        catalog = index.read("")
        assert "Installed pcode version: 9.9.9" in catalog
        assert "`reference/cli.md` — Command-line reference" in catalog
        reference = index.read("reference/cli.md")
        assert "pcode 9.9.9" in reference
        for heading in ("## pcode\n", "## pcode task", "## pcode app-ui", "## pcode config"):
            assert heading in reference
        assert index.read("cli") == reference
        assert "`reference/cli.md#pcode-config`" in index.search("pcode config set")
        assert "`reference/cli.md#" in index.search("--attach")
    finally:
        pcode_docs.cli_reference.cache_clear()


def test_run_help_captures_the_installed_cli_help():
    from pcode.pcode_docs import _run_help

    output = _run_help(("--help",))
    assert output.startswith("usage: pcode")
    assert "--worktree" in output
    assert _run_help(("task", "--help")).startswith("usage:")


def test_wheel_bundles_docs_where_pcode_docs_looks():
    """pyproject's wheel mapping and BUNDLED_DOCS_DIR must agree."""
    import tomllib

    from pcode.pcode_docs import BUNDLED_DOCS_DIR

    root = Path(__file__).resolve().parents[1]
    wheel = tomllib.loads((root / "pyproject.toml").read_text())["tool"]["hatch"]["build"][
        "targets"
    ]["wheel"]
    bundled = f"pcode/{BUNDLED_DOCS_DIR.name}"
    assert wheel["sources"]["docs"] == f"{bundled}/docs"
    assert "docs" in wheel["only-include"]
    assert wheel["force-include"]["README.md"] == f"{bundled}/README.md"
