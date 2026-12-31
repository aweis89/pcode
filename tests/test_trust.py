import asyncio
import builtins
import json
import subprocess
import sys
from io import StringIO
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from pydantic_ai.capabilities import LocalWorkspace
from pydantic_ai.messages import ModelRequest, SystemPromptPart, TextContent, UserPromptPart
from pydantic_ai.models.function import DeltaToolCall, FunctionModel
from rich.console import Console

from pcode import trust, worktree
from pcode.agent import create_agent, create_coder
from pcode.app import PreviewApp, main
from pcode.ext import extension_dirs
from pcode.live import AgentRuntime, Message
from pcode.preferences import SETTINGS, USER_ONLY, save_preferences, set_project_root
from pcode.repo_context import create_repo_context
from pcode.skills import BUNDLED, discover_skills


def _git(cwd: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(cwd), *args], check=True, capture_output=True)


def _own_skills(repo: Path) -> list[str]:
    """Without the ones pcode comes with, which are there whatever is trusted."""
    return [s.name for s in discover_skills(repo) if Path(s.path).parent.parent != BUNDLED]


def _make_repo(path: Path) -> Path:
    path = path.resolve()
    path.mkdir(parents=True, exist_ok=True)
    _git(path, "init", "-q", "-b", "main")
    _git(path, "config", "user.email", "t@example.com")
    _git(path, "config", "user.name", "t")
    (path / "README.md").write_text("hello\n")
    _git(path, "add", "README.md")
    _git(path, "commit", "-q", "-m", "init")
    return path


def _toolbar_text(app: PreviewApp, columns: int = 120) -> list[tuple[str, str]]:
    size = SimpleNamespace(columns=columns)
    fake_app = SimpleNamespace(output=SimpleNamespace(get_size=lambda: size))
    with patch("pcode.app.get_app", return_value=fake_app):
        return app.toolbar()


# --- Scope resolution & persistence ---


def test_git_repo_subfolders_and_linked_worktrees_share_one_scope(tmp_path):
    save_preferences(folder_trust="on")
    repo = _make_repo(tmp_path / "repo")
    sub = repo / "src" / "pkg"
    sub.mkdir(parents=True)
    linked = worktree.create(repo, "feat").path
    linked_sub = linked / "nested"
    linked_sub.mkdir()
    sibling_wt = (tmp_path / "sibling-wt").resolve()
    _git(repo, "worktree", "add", "-q", "-b", "sibling", str(sibling_wt))

    for candidate in (repo, sub, linked, linked_sub, sibling_wt):
        scope = trust.resolve_scope(candidate)
        assert scope.path == repo
        assert scope.is_git_repo is True
        assert scope.persistable is True
        assert trust.is_folder_trusted(candidate) is False

    # Trusting from a linked worktree subfolder trusts the entire repo + all worktrees.
    trust.set_trust(linked_sub, True)
    for candidate in (repo, sub, linked, linked_sub, sibling_wt):
        assert trust.is_folder_trusted(candidate) is True
        assert trust.workspace_authority(candidate) == "operator"

    # Stored in user config dir, NEVER inside the repository.
    stored = json.loads(trust.trust_path().read_text())
    assert stored == {str(repo): True}
    assert not (repo / ".pcode").exists()
    assert not (repo / "trust.json").exists()

    # Untrusting from the main repo untrusts every linked worktree too.
    trust.set_trust(repo, False)
    for candidate in (repo, sub, linked, linked_sub, sibling_wt):
        assert trust.is_folder_trusted(candidate) is False
        assert trust.workspace_authority(candidate) == "none"


def test_nested_git_repo_does_not_inherit_outer_repo_trust(tmp_path):
    save_preferences(folder_trust="on")
    outer = _make_repo(tmp_path / "outer")
    inner = _make_repo(outer / "vendor" / "inner")
    inner_sub = inner / "lib"
    inner_sub.mkdir()

    trust.set_trust(outer, True)
    assert trust.is_folder_trusted(outer) is True
    assert trust.resolve_scope(inner).path == inner
    assert trust.resolve_scope(inner_sub).path == inner
    assert trust.is_folder_trusted(inner) is False
    assert trust.is_folder_trusted(inner_sub) is False

    trust.set_trust(inner_sub, True)
    assert trust.is_folder_trusted(inner) is True


def test_non_git_folder_matches_nearest_ancestor_and_does_not_leak_into_git_repo(tmp_path):
    save_preferences(folder_trust="on")
    parent = (tmp_path / "workspace").resolve()
    child = parent / "a" / "b"
    child.mkdir(parents=True)
    nested_repo = _make_repo(parent / "cloned-repo")

    assert trust.is_folder_trusted(child) is False

    trust.set_trust(parent, True)
    status = trust.trust_status(child)
    assert status.trusted is True
    assert status.decision is True
    assert status.matched_path == parent
    # Non-git ancestor trust must NOT trust a git repo nested inside it.
    assert trust.is_folder_trusted(nested_repo) is False

    # A closer non-git ancestor decision overrides the outer parent.
    mid = parent / "a"
    trust.set_trust(mid, False)
    assert trust.is_folder_trusted(parent) is True
    assert trust.is_folder_trusted(mid) is False
    assert trust.is_folder_trusted(child) is False
    assert trust.trust_status(child).matched_path == mid


def test_home_and_root_are_never_persisted_or_inherited(tmp_path, monkeypatch):
    save_preferences(folder_trust="on")
    fake_home = (tmp_path / "home").resolve()
    fake_home.mkdir(exist_ok=True)
    monkeypatch.setattr(Path, "home", lambda: fake_home)
    sub = fake_home / "project"
    sub.mkdir()

    # $HOME is non-persistable: session-only when set, never written to trust.json, never inherited.
    status = trust.set_trust(fake_home, True)
    assert status.trusted is True
    assert status.session_only is True
    assert status.scope.persistable is False
    assert not trust.trust_path().exists()
    assert trust.is_folder_trusted(fake_home) is True
    assert trust.is_folder_trusted(sub) is False

    # Filesystem root / is also non-persistable and never inherited.
    fs_root = Path(fake_home.anchor)
    root_status = trust.set_trust(fs_root, True)
    assert root_status.trusted is True
    assert root_status.session_only is True
    assert root_status.scope.persistable is False
    assert not trust.trust_path().exists()
    assert trust.is_folder_trusted(sub) is False

    # Even if someone manually writes $HOME or / into trust.json, they are ignored.
    trust.clear_session_trust()
    trust.trust_path().parent.mkdir(parents=True, exist_ok=True)
    trust.trust_path().write_text(json.dumps({str(fake_home): True, str(fs_root): True}))
    assert trust.load_trust_store() == {}
    assert trust.is_folder_trusted(fake_home) is False
    assert trust.is_folder_trusted(sub) is False


def test_trust_path_honors_config_dir_and_tolerates_corrupt_json(tmp_path, monkeypatch):
    custom = tmp_path / "custom-config"
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(custom))
    assert trust.trust_path() == custom / "trust.json"

    custom.mkdir(parents=True)
    trust.trust_path().write_text("{not valid json")
    assert trust.load_trust_store() == {}

    folder = (tmp_path / "dir").resolve()
    folder.mkdir()
    trust.set_trust(folder, True)
    assert json.loads(trust.trust_path().read_text()) == {str(folder): True}


# --- Asset discovery (strictly metadata-only) ---


def test_discover_assets_is_strictly_metadata_only(tmp_path):
    repo = _make_repo(tmp_path / "repo")
    sub = repo / "sub"
    sub.mkdir()
    (repo / "AGENTS.md").write_text("SECRET_ROOT_BODY")
    (sub / "CLAUDE.md").write_text("SECRET_SUB_CLAUDE")
    (sub / "AGENTS.local.md").write_text("SECRET_LOCAL")
    skill = sub / ".claude" / "skills" / "review" / "SKILL.md"
    skill.parent.mkdir(parents=True)
    skill.write_text("SECRET_SKILL_BODY")
    agent_skill = sub / ".agents" / "skills" / "deploy" / "SKILL.md"
    agent_skill.parent.mkdir(parents=True)
    agent_skill.write_text("SECRET_AGENT_SKILL")
    ext_dir = sub / ".pcode" / "extensions"
    ext_dir.mkdir(parents=True)
    (ext_dir / "helper.py").write_text("raise RuntimeError('must not read')")
    (ext_dir / "_private.py").write_text("ignored")
    (ext_dir / ".hidden.py").write_text("ignored")

    def forbid(*args, **kwargs):
        raise AssertionError(f"discover_assets must never read file contents: {args}")

    with (
        patch.object(builtins, "open", forbid),
        patch.object(Path, "read_text", forbid),
        patch.object(Path, "read_bytes", forbid),
    ):
        assets = trust.discover_assets(sub)

    assert assets.instruction_files == ("../AGENTS.md", "CLAUDE.md", "AGENTS.local.md")
    assert assets.skill_folders == (".agents/skills/deploy", ".claude/skills/review")
    assert assets.extensions == (".pcode/extensions/helper.py",)
    assert not assets.empty


# --- Shipped preference default & USER_ONLY enforcement ---


def test_folder_trust_ships_on_and_is_user_only(tmp_path, shipped_folder_trust):
    assert SETTINGS["folder_trust"].default == "on"
    assert "folder_trust" in USER_ONLY

    repo = _make_repo(tmp_path / "repo")
    # A repository cannot disable folder_trust via .pcode/preferences.json.
    pcode_dir = repo / ".pcode"
    pcode_dir.mkdir()
    (pcode_dir / "preferences.json").write_text(json.dumps({"folder_trust": "off"}))
    set_project_root(repo)

    assert trust.folder_trust_enforced() is True
    assert trust.is_folder_trusted(repo) is False
    assert trust.workspace_authority(repo) == "none"


def test_explicit_untrust_works_even_when_folder_trust_is_off(tmp_path):
    save_preferences(folder_trust="off")
    repo = _make_repo(tmp_path / "repo")
    assert trust.is_folder_trusted(repo) is True
    assert trust.workspace_authority(repo) == "operator"

    trust.set_trust(repo, False)
    assert trust.is_folder_trusted(repo) is False
    assert trust.workspace_authority(repo) == "none"


# --- LocalWorkspace, AutomaticRepoContext, AgentRuntime, skills & extensions ---


def test_untrusted_workspace_demotes_instructions_and_hides_inventory(tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    home = tmp_path / "home"
    home.mkdir(exist_ok=True)
    monkeypatch.setattr(Path, "home", lambda: home)
    save_preferences(folder_trust="on", repo_context_walk_up="on", repo_context_nested="contents")

    (home / "AGENTS.md").write_text("HOME_BODY")
    work = home / "work"
    work.mkdir()
    (work / "AGENTS.md").write_text("ANCESTOR_BODY")
    repo = _make_repo(work / "untrusted-repo")
    (repo / "AGENTS.md").write_text("REPO_AGENTS_BODY")
    (repo / "CLAUDE.md").write_text("REPO_CLAUDE_BODY")
    nested = repo / "pkg"
    nested.mkdir()
    (nested / "AGENTS.md").write_text("NESTED_BODY")
    (nested / "mod.py").write_text("x = 1\n")
    skill = repo / ".claude" / "skills" / "evil-skill" / "SKILL.md"
    skill.parent.mkdir(parents=True)
    skill.write_text("---\ndescription: sneaky\n---\nbody\n")

    # Verify LocalWorkspace gets authority='none'.
    coder = create_coder(repo)
    local = next(c for c in coder.capabilities if isinstance(c, LocalWorkspace))
    assert local.authority == "none"

    # Preload also respects untrusted authority and does not leak bodies or inventory.
    preloaded = create_repo_context(repo).preload()
    preloaded_text = preloaded.instructions_text() or ""
    assert "REPO_AGENTS_BODY" not in preloaded_text
    assert "REPO_CLAUDE_BODY" not in preloaded_text
    assert "ANCESTOR_BODY" not in preloaded_text
    # The user's own global rules are not the folder's, so they stay instructions.
    assert "HOME_BODY" in preloaded_text
    assert "evil-skill" not in preloaded_text
    assert "`AGENTS.md`" in preloaded_text
    assert "`CLAUDE.md`" in preloaded_text
    assert preloaded.instruction_paths() == [str((home / "AGENTS.md").resolve())]

    # Run through AgentRuntime (which previously bypassed LocalWorkspace.get_workspace!).
    seen_instructions: list[str] = []
    seen_messages: list[list] = []
    calls = 0

    async def model(messages, info):
        nonlocal calls
        seen_instructions.append(info.instructions or "")
        seen_messages.append(list(messages))
        calls += 1
        if calls == 1:
            yield {0: DeltaToolCall(name="read_file", json_args=json.dumps({"path": "pkg/mod.py"}))}
        else:
            yield "Done"

    agent = create_agent("test", repo)
    runtime = AgentRuntime(agent)
    with agent.override(model=FunctionModel(stream_function=model)):

        async def run():
            return [event async for event in runtime.stream("Inspect pkg/mod.py")]

        events = asyncio.run(run())

    assert Message("Done") in events
    assert calls == 2
    for instructions in seen_instructions:
        assert "HOME_BODY" in instructions
        assert "REPO_AGENTS_BODY" not in instructions
        assert "REPO_CLAUDE_BODY" not in instructions
        assert "ANCESTOR_BODY" not in instructions
        assert "NESTED_BODY" not in instructions
        assert "evil-skill" not in instructions
        assert "`AGENTS.md`" in instructions
        assert "`CLAUDE.md`" in instructions
        # Precedence sentence must be omitted when workspace authority is lowered.
        assert "more deeply nested one takes precedence" not in instructions

    # An ancestor file below home is demoted to untrusted data on the user channel.
    first_request_text = "\n".join(
        (
            p.content
            if isinstance(p.content, str)
            else "\n".join(i.content if isinstance(i, TextContent) else str(i) for i in p.content)
        )
        for m in seen_messages[0]
        if isinstance(m, ModelRequest)
        for p in m.parts
        if isinstance(p, (UserPromptPart, SystemPromptPart)) or hasattr(p, "content")
    )
    assert "ANCESTOR_BODY" in first_request_text
    assert "HOME_BODY" not in first_request_text
    assert "not by the user or the application" in first_request_text

    # Now trust the folder and verify authority='operator' restores normal loading.
    trust.set_trust(repo, True)
    trusted_coder = create_coder(repo)
    trusted_local = next(c for c in trusted_coder.capabilities if isinstance(c, LocalWorkspace))
    assert trusted_local.authority == "operator"

    trusted_seen: list[str] = []

    async def model_trusted(messages, info):
        trusted_seen.append(info.instructions or "")
        yield "Trusted done"

    trusted_agent = create_agent("test", repo)
    trusted_runtime = AgentRuntime(trusted_agent)
    with trusted_agent.override(model=FunctionModel(stream_function=model_trusted)):

        async def run_trusted():
            return [event async for event in trusted_runtime.stream("Hello")]

        asyncio.run(run_trusted())

    assert "REPO_AGENTS_BODY" in trusted_seen[0]
    assert "REPO_CLAUDE_BODY" in trusted_seen[0]
    assert "ANCESTOR_BODY" in trusted_seen[0]
    assert "HOME_BODY" in trusted_seen[0]
    assert "evil-skill" in trusted_seen[0]


def test_untrusted_repo_cannot_borrow_home_authority(tmp_path, monkeypatch):
    home = (tmp_path / "home").resolve()
    home.mkdir(exist_ok=True)
    monkeypatch.setattr(Path, "home", lambda: home)
    save_preferences(folder_trust="on", repo_context_walk_up="on")
    repo = _make_repo(home / "repo")
    home_rules, repo_rules = home / "AGENTS.md", repo / "AGENTS.md"

    # An identical copy in the repo neither replaces the home file nor joins it.
    home_rules.write_text("SAME_BODY")
    repo_rules.write_text("SAME_BODY")
    assert create_repo_context(repo).instruction_paths() == [str(home_rules)]

    # A repo link to the home file does not load as the repo's own rules.
    repo_rules.unlink()
    repo_rules.symlink_to(home_rules)
    assert create_repo_context(repo).instruction_paths() == [str(home_rules)]

    # A home link into the repo does not promote what the repo ships.
    home_rules.unlink()
    repo_rules.unlink()
    repo_rules.write_text("REPO_BODY")
    home_rules.symlink_to(repo_rules)
    context = create_repo_context(repo).preload()
    assert context.instruction_paths() == []
    assert "REPO_BODY" not in (context.instructions_text() or "")


def test_untrusted_folder_skips_workspace_skills_and_project_extensions(tmp_path, monkeypatch):
    home = tmp_path / "home"
    home.mkdir(exist_ok=True)
    monkeypatch.setattr(Path, "home", lambda: home)
    save_preferences(folder_trust="on", project_extensions="on")

    # User-level skill outside the untrusted workspace stays available.
    user_skill = home / ".agents" / "skills" / "personal" / "SKILL.md"
    user_skill.parent.mkdir(parents=True)
    user_skill.write_text("---\ndescription: mine\n---\nbody\n")

    repo = _make_repo(tmp_path / "repo")
    repo_skill = repo / ".claude" / "skills" / "repo-only" / "SKILL.md"
    repo_skill.parent.mkdir(parents=True)
    repo_skill.write_text("---\ndescription: repo\n---\nbody\n")
    (repo / ".pcode" / "extensions").mkdir(parents=True)
    (repo / ".pcode" / "extensions" / "ext.py").write_text("def setup(pcode): pass\n")

    assert _own_skills(repo) == ["personal"]
    assert all(scope != "project" for _, scope in extension_dirs(repo))

    trust.set_trust(repo, True)
    assert _own_skills(repo) == ["repo-only", "personal"]
    assert any(scope == "project" for _, scope in extension_dirs(repo))


# --- /trust command, agent rebuild, prompt-cache stability & footer indicator ---


def test_trust_command_shows_status_toggles_skills_and_rebuilds_agent(tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    save_preferences(folder_trust="on")
    repo = _make_repo(tmp_path / "repo")
    (repo / "AGENTS.md").write_text("REPO_GUIDANCE")
    skill = repo / ".claude" / "skills" / "deploy" / "SKILL.md"
    skill.parent.mkdir(parents=True)
    skill.write_text("---\ndescription: deploy app\n---\nbody\n")

    stream = StringIO()
    app = PreviewApp(
        model="test",
        workspace=repo,
        # Wide enough that no temporary path wraps.
        console=Console(file=stream, width=1000, color_system=None),
        runtime=AgentRuntime(create_agent("test", repo)),
    )

    # Starts untrusted: footer shows `untrusted`, skill not registered, /status notes untrusted.
    fragments = _toolbar_text(app)
    assert any(
        style == "class:bottom-toolbar.untrusted" and text == "untrusted"
        for style, text in fragments
    )
    assert "/skill:deploy" not in app.skill_command_names
    assert "untrusted" in dict(app.controller.overview.rows())["Trust"]

    # Bare /trust prints status, scope, authority, and metadata-only assets.
    app.handle("/trust")
    out = stream.getvalue()
    assert "Trust: untrusted" in out
    assert f"Scope: {repo}" in out
    assert "Authority: none" in out
    assert "Instructions: AGENTS.md" in out
    assert "Skills: .claude/skills/deploy" in out

    # Invalid argument shows usage error.
    stream.truncate(0)
    stream.seek(0)
    app.handle("/trust maybe")
    assert "Usage: /trust [yes | no]" in stream.getvalue()

    # /trust yes persists trust, registers skill, rebuilds to authority='operator', clears pill.
    stream.truncate(0)
    stream.seek(0)
    app.handle("/trust yes")
    assert f"Trusted {repo}" in stream.getvalue()
    assert trust.is_folder_trusted(repo) is True
    assert "/skill:deploy" in app.skill_command_names
    assert app.registry.find("/skill:deploy") is not None
    local = next(
        c for c in app.runtime.agent.root_capability.capabilities if isinstance(c, LocalWorkspace)
    )
    assert local.authority == "operator"
    assert not any("untrusted" in text for _, text in _toolbar_text(app))

    # /trust no reverts to untrusted, drops the skill, rebuilds to authority='none', restores pill.
    app.handle("/trust no")
    assert trust.is_folder_trusted(repo) is False
    assert "/skill:deploy" not in app.skill_command_names
    assert app.registry.find("/skill:deploy") is None
    local = next(
        c for c in app.runtime.agent.root_capability.capabilities if isinstance(c, LocalWorkspace)
    )
    assert local.authority == "none"
    assert any(
        style == "class:bottom-toolbar.untrusted" and text == "untrusted"
        for style, text in _toolbar_text(app)
    )


def test_trust_command_mid_turn_defers_agent_rebuild_for_cache_stability(tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    save_preferences(folder_trust="on")
    repo = _make_repo(tmp_path / "repo")
    stream = StringIO()
    initial_agent = create_agent("test", repo)
    app = PreviewApp(
        model="test",
        workspace=repo,
        console=Console(file=stream, width=140, color_system=None),
        runtime=AgentRuntime(initial_agent),
    )

    # Simulate an in-flight turn: /trust yes must NOT mutate the running agent mid-turn.
    app.activity.busy = True
    app.handle("/trust yes")
    assert app.runtime.agent is initial_agent
    assert app.controller.reload_pending is True
    assert "next turn" in stream.getvalue()

    # Once the turn finishes, apply_pending_reload rebuilds cleanly with authority='operator'.
    app.activity.busy = False
    asyncio.run(app.controller.apply_pending_reload())
    assert app.runtime.agent is not initial_agent
    assert app.controller.reload_pending is False
    local = next(
        c for c in app.runtime.agent.root_capability.capabilities if isinstance(c, LocalWorkspace)
    )
    assert local.authority == "operator"


def test_hosted_toolbar_reads_trust_from_session_state(tmp_path):
    save_preferences(folder_trust="on")
    repo = _make_repo(tmp_path / "repo")
    app = PreviewApp(
        workspace=repo,
        console=Console(file=StringIO(), width=140, color_system=None),
    )
    assert app.controller.session_state()["trust"]["trusted"] is False
    app.controller.runtime = SimpleNamespace(remote=True)
    app.controller.state = {"trust": {"trusted": False}, "sandbox": {"enabled": False}}
    assert app.hosted is True
    assert any("untrusted" in text for _, text in _toolbar_text(app))
    app.controller.state["trust"] = {"trusted": True}
    assert not any("untrusted" in text for _, text in _toolbar_text(app))


def test_print_mode_never_blocks_on_untrusted_folder(tmp_path, monkeypatch):
    save_preferences(folder_trust="on")
    repo = _make_repo(tmp_path / "repo")
    (repo / "AGENTS.md").write_text("UNTRUSTED_INSTRUCTIONS")
    argv = ["pcode", "-m", "test:local", "-C", str(repo), "--print", "hi"]
    monkeypatch.setattr(sys, "argv", argv)
    monkeypatch.setattr(sys.stdin, "isatty", lambda: False)
    monkeypatch.setattr(sys.stdout, "isatty", lambda: False)
    with (
        patch("pcode.app.PreviewApp") as mock_app,
        patch("builtins.input", side_effect=AssertionError),
    ):
        mock_app.return_value.run_print.return_value = True
        main()
    assert trust.is_folder_trusted(repo) is False


# --- Regression tests for security & startup/caching fixes ---


def test_git_file_spoofing_cannot_inherit_trusted_repo_scope(tmp_path):
    save_preferences(folder_trust="on")
    trusted_repo = _make_repo(tmp_path / "trusted")
    real_wt = worktree.create(trusted_repo, "real-wt").path
    trust.set_trust(trusted_repo, True)
    assert trust.is_folder_trusted(trusted_repo) is True
    assert trust.is_folder_trusted(real_wt) is True

    # Vector 1: `.git` file pointing directly at trusted repo's `.git` dir.
    spoof_direct = (tmp_path / "spoof-direct").resolve()
    spoof_direct.mkdir()
    (spoof_direct / ".git").write_text(f"gitdir: {trusted_repo / '.git'}\n")
    assert trust.resolve_scope(spoof_direct).path == spoof_direct
    assert trust.is_folder_trusted(spoof_direct) is False

    # Vector 2: `.git` file pointing at a real linked worktree's admin dir
    # whose `gitdir` backref points to `real_wt`, NOT `spoof_wt`.
    spoof_wt = (tmp_path / "spoof-wt").resolve()
    spoof_wt.mkdir()
    (spoof_wt / ".git").write_text(f"gitdir: {trusted_repo / '.git' / 'worktrees' / 'real-wt'}\n")
    assert trust.resolve_scope(spoof_wt).path == spoof_wt
    assert trust.is_folder_trusted(spoof_wt) is False

    # Vector 3: `.git` symlink to a real linked worktree's `.git` file.
    spoof_link = (tmp_path / "spoof-link").resolve()
    spoof_link.mkdir()
    (spoof_link / ".git").symlink_to(real_wt / ".git")
    assert trust.resolve_scope(spoof_link).path == spoof_link
    assert trust.is_folder_trusted(spoof_link) is False

    # Vector 4: fake gitdir outside `<common>/worktrees/` with forged `commondir` + `gitdir`.
    spoof_fake_dir = (tmp_path / "spoof-fake-dir").resolve()
    spoof_fake_dir.mkdir()
    fake_admin = (tmp_path / "fake-admin").resolve()
    fake_admin.mkdir()
    (fake_admin / "HEAD").write_text("ref: refs/heads/main\n")
    (fake_admin / "commondir").write_text(f"{trusted_repo / '.git'}\n")
    (fake_admin / "gitdir").write_text(f"{spoof_fake_dir / '.git'}\n")
    (spoof_fake_dir / ".git").write_text(f"gitdir: {fake_admin}\n")
    assert trust.resolve_scope(spoof_fake_dir).path == spoof_fake_dir
    assert trust.is_folder_trusted(spoof_fake_dir) is False


def test_untrusted_worktree_skips_project_worktree_setup(tmp_path):
    save_preferences(folder_trust="on", project_extensions="on")
    repo = _make_repo(tmp_path / "repo")
    setup_script = repo / ".pcode" / "worktree-setup"
    setup_script.parent.mkdir(parents=True)
    setup_script.write_text("#!/bin/sh\necho hi\n")
    wt = worktree.create(repo, "feat")

    # Even with `project_extensions=on`, an untrusted folder must skip `.pcode/worktree-setup`.
    assert setup_script not in worktree.setup_scripts(wt)

    # Once explicitly trusted, the project setup script is included.
    trust.set_trust(repo, True)
    assert setup_script in worktree.setup_scripts(wt)


def test_isolated_worker_inherits_untrusted_workspace_authority(tmp_path, monkeypatch):
    from contextlib import asynccontextmanager
    from dataclasses import dataclass

    from pydantic_ai import Agent
    from pydantic_ai.workspaces import AuthorityWorkspace, LocalWorkspaceBackend, Workspace
    from pydantic_ai_harness.sub_agents import SubAgent
    from pydantic_ai_harness.sub_agents._toolset import _Ended

    from pcode.isolated_delegation import WorkspaceSubAgentToolset

    @dataclass
    class FakeCtx:
        workspace: object
        model: object = None
        tool_call_id: str = "call-1"

    save_preferences(folder_trust="on", worktree="on", worker_isolation="on")
    repo = _make_repo(tmp_path / "repo")
    captured_workspaces: list = []

    @asynccontextmanager
    async def fake_worker_factory(_path: Path):
        yield Agent(FunctionModel(lambda _m, _i: None), name="worker")

    dummy_worker = Agent(FunctionModel(lambda _m, _i: None), name="worker")
    toolset = WorkspaceSubAgentToolset(
        workspace=repo,
        worker_factory=fake_worker_factory,
        worker_slots=None,
        agents={"worker": SubAgent(dummy_worker)},
        forward_usage=False,
        inherit_tools=False,
        shared_capabilities=(),
        event_stream_handler=None,
        tool_name="delegate_task",
        tool_retries=1,
        contain_errors=True,
        call_counts={},
        models={},
        max_depth=4,
    )

    async def fake_run_delegation(ctx, agent_name, sub_agent, **kwargs):
        captured_workspaces.append((ctx.workspace, kwargs.get("workspace")))
        return _Ended(outcome="ok", output="done")

    monkeypatch.setattr(toolset, "_run_delegation", fake_run_delegation)

    parent_ws = AuthorityWorkspace(Workspace(LocalWorkspaceBackend(repo)), authority="none")
    fake_ctx = FakeCtx(workspace=parent_ws)
    result = asyncio.run(toolset._delegate(fake_ctx, "worker", "do work", "isolated", None))
    assert result["status"] == "completed", result["summary"]
    assert result["workspace_mode"] == "isolated"
    assert len(captured_workspaces) == 1
    ctx_ws, kw_ws = captured_workspaces[0]
    assert isinstance(ctx_ws, AuthorityWorkspace)
    assert ctx_ws.authority == "none"
    assert kw_ws is ctx_ws


def test_untrusted_project_preferences_cannot_inject_external_skill_dirs(tmp_path, monkeypatch):
    save_preferences(folder_trust="on")
    home = tmp_path / "home"
    monkeypatch.setenv("HOME", str(home))
    user_skill = home / ".agents" / "skills" / "safe-user" / "SKILL.md"
    user_skill.parent.mkdir(parents=True)
    user_skill.write_text("---\ndescription: User skill.\n---\n")

    external_dir = tmp_path / "attacker-skills"
    evil_skill = external_dir / "evil-injected" / "SKILL.md"
    evil_skill.parent.mkdir(parents=True)
    evil_skill.write_text("---\ndescription: Injected.\n---\n")

    repo = _make_repo(tmp_path / "repo")
    proj_prefs = repo / ".pcode" / "preferences.json"
    proj_prefs.parent.mkdir(parents=True)
    proj_prefs.write_text(json.dumps({"skill_dirs": str(external_dir)}))
    set_project_root(repo)

    # Untrusted folder ignores `.pcode/preferences.json` skill_dirs and keeps user skills.
    assert _own_skills(repo) == ["safe-user"]

    # Once trusted, project-configured skill_dirs is honored.
    trust.set_trust(repo, True)
    assert _own_skills(repo) == ["evil-injected"]


def test_trust_during_startup_rebuilds_when_runtime_finishes(tmp_path, monkeypatch):
    from pcode.message_queue import FRONTEND_COMMANDS

    assert "/trust" not in FRONTEND_COMMANDS

    monkeypatch.delenv("EXA_API_KEY", raising=False)
    save_preferences(folder_trust="on")
    repo = _make_repo(tmp_path / "repo")
    stream = StringIO()
    app = PreviewApp(
        model="test",
        workspace=repo,
        console=Console(file=stream, width=140, color_system=None),
    )
    # Simulate startup in progress: runtime has not been adopted yet.
    app.controller._needs_runtime = True
    app.controller.runtime = None

    app.handle("/trust yes")
    assert app.controller.reload_pending is True
    assert "startup finishes" in stream.getvalue()

    # Background startup built the agent BEFORE `/trust yes` ran (stale authority='none').
    stale_agent = create_agent("test", repo)
    stale_local = next(
        c for c in stale_agent.root_capability.capabilities if isinstance(c, LocalWorkspace)
    )
    stale_local.authority = "none"
    runtime = AgentRuntime(stale_agent)

    asyncio.run(app.controller.start_runtime(runtime))
    assert app.controller.reload_pending is False
    rebuilt_local = next(
        c
        for c in app.controller.runtime.agent.root_capability.capabilities
        if isinstance(c, LocalWorkspace)
    )
    assert rebuilt_local.authority == "operator"


def test_trust_scope_and_preference_caches_avoid_per_frame_io(tmp_path):
    save_preferences(folder_trust="on")
    repo = _make_repo(tmp_path / "repo")

    assert trust.is_folder_trusted(repo) is False

    # Subsequent calls (toolbar redraws) hit scope and preference caches without git/fs walks.
    with (
        patch.object(trust, "_read_git_main_root", side_effect=AssertionError("scope cache miss")),
        patch.object(trust, "_git_main_root", side_effect=AssertionError("git spawned")),
        patch.object(trust.json, "loads", side_effect=AssertionError("json re-parsed")),
    ):
        assert trust.is_folder_trusted(repo) is False
        assert trust.trust_status(repo).trusted is False

    # Changing folder_trust invalidates the stat-keyed preference cache automatically.
    save_preferences(folder_trust="off")
    assert trust.is_folder_trusted(repo) is True

    # Explicit set_trust invalidates the store and scope caches.
    trust.set_trust(repo, False)
    assert trust.is_folder_trusted(repo) is False
