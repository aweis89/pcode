import os
import subprocess
from importlib.resources import files
from pathlib import Path

import pytest

from pcode.work_types import MAX_BYTES, discover, load, parse_type, type_root, validate_slug


@pytest.fixture
def workspace(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    project = tmp_path / "project"
    project.mkdir()
    return project.resolve()


def write(root: Path, slug: str, text: str) -> Path:
    path = root / slug / "WORK.md"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    return path


def test_packaged_briefs(workspace: Path) -> None:
    types = discover(workspace)
    assert set(types) == {
        "implementation",
        "investigation",
        "pull-request",
        "code-review",
        "deployment",
    }
    for slug, brief in types.items():
        resource = files("pcode").joinpath("work_type_defaults", slug, "WORK.md")
        assert resource.read_text(encoding="utf-8") == brief.markdown
        assert brief.scope == "builtin" and brief.slug == slug
        assert brief.description and brief.name and brief.icon and brief.body
        assert brief.board and brief.inbox
    assert not (workspace / ".agents").exists()
    with pytest.raises(ValueError):
        type_root(workspace, "builtin")


def test_fresh_overrides_and_invalid_fallback(workspace: Path) -> None:
    personal = write(type_root(workspace, "user"), "deployment", "Personal")
    assert personal == Path.home() / ".agents/work-types/deployment/WORK.md"
    assert load(workspace, "deployment").scope == "user"
    local = write(type_root(workspace, "project"), "deployment", "Local")
    assert load(workspace, "deployment").path == local
    local.write_text("Updated")
    assert load(workspace, "deployment").body == "Updated"
    local.write_bytes(b"\xff")
    assert load(workspace, "deployment").path == personal
    local.write_bytes(b"a" * (MAX_BYTES + 1))
    assert load(workspace, "deployment").path == personal
    personal.unlink()
    assert load(workspace, "deployment").scope == "builtin"


def test_linked_checkout_reads_shared_but_edits_locally(workspace: Path) -> None:
    linked = workspace.parent / "linked"
    for args in (
        ["init", "-q"],
        [
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.org",
            "commit",
            "-qm",
            "init",
            "--allow-empty",
            "--no-gpg-sign",
        ],
        ["worktree", "add", "-q", "--detach", str(linked)],
    ):
        subprocess.run(["git", *args], cwd=workspace, check=True)
    shared = write(type_root(workspace, "project"), "rfc", "Shared")
    assert load(linked, "rfc").path == shared
    local = write(type_root(linked, "project"), "rfc", "Local")
    assert load(linked, "rfc").path == local
    assert load(workspace, "rfc").body == "Shared"


def test_plain_markdown_and_metadata(workspace: Path) -> None:
    path = write(type_root(workspace, "project"), "rfc-signoff", "# Review\n\n---\nAsk.")
    brief = load(workspace, "rfc-signoff")
    assert brief.name == "Rfc Signoff" and brief.body == path.read_text()
    assert brief.board and brief.inbox
    raw = (
        "---\r\nname: RFC\r\ndescription: Review: docs\r\nicon: 🔍\r\n"
        "board: false\r\ninbox: false\r\n---\r\n\r\nAsk.\r\n"
    )
    path.write_bytes(raw.encode())
    brief = load(workspace, "rfc-signoff")
    assert brief.name == "RFC" and brief.description == "Review: docs" and brief.icon == "🔍"
    assert not brief.board and not brief.inbox
    assert brief.body == "Ask." and brief.markdown == raw


@pytest.mark.parametrize("slug", ["", ".", "..", "../x", "/x", "x/y", "a--b", "-a", "A", "x" * 65])
def test_invalid_slug(workspace: Path, slug: str) -> None:
    with pytest.raises(ValueError):
        validate_slug(slug)
    with pytest.raises(ValueError):
        load(workspace, slug)


@pytest.mark.parametrize(
    "text",
    [
        " ",
        "\x00",
        "é" * (MAX_BYTES // 2 + 1),
        "---\nname: Unclosed",
        "---\nbad\n---\nBody",
        "---\nboard: maybe\n---\nBody",
        "---\nrun: script\n---\nBody",
        "---\nname: First\nName: Last\n---\nBody",
        "---\nicon: hammer\n---\n",
    ],
    ids=["blank", "binary", "oversize", "unclosed", "bad", "bool", "unknown", "duplicate", "empty"],
)
def test_editor_validation(workspace: Path, text: str) -> None:
    with pytest.raises(ValueError):
        parse_type("review", text, workspace / "WORK.md", "project")


@pytest.mark.parametrize("level", range(4))
def test_no_symlinks_below_workspace(workspace: Path, level: int) -> None:
    relative = Path(".agents/work-types/external/WORK.md")
    outside = workspace.parent / "outside"
    write(outside / ".agents/work-types", "external", "External")
    link = Path(*relative.parts[: level + 1])
    (workspace / link).parent.mkdir(parents=True, exist_ok=True)
    (workspace / link).symlink_to(outside / link)
    with pytest.raises(ValueError, match="Unknown work type"):
        load(workspace, "external")


def test_ignore_non_regular_files(workspace: Path) -> None:
    root = type_root(workspace, "project")
    (root / "pipe").mkdir(parents=True)
    os.mkfifo(root / "pipe/WORK.md")
    (root / "directory/WORK.md").mkdir(parents=True)
    write(root, "normal", "Usable")
    assert {slug for slug, t in discover(workspace).items() if t.scope == "project"} == {"normal"}
