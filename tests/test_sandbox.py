"""The bundled sandbox extension: write roots, credential reads, and the shell sandbox."""

import json
import os
import subprocess
import sys
import time
from pathlib import Path

import pytest
from pydantic_ai.models.function import DeltaToolCall, FunctionModel

from pcode import sandbox
from pcode.agent import create_agent
from pcode.ext import ExtensionAPI, ExtensionUI
from pcode.extensions import sandbox as sandbox_ext
from pcode.jobs import COMMAND_SANDBOX, JobRegistry


@pytest.fixture(autouse=True)
def no_session_grants(monkeypatch):
    monkeypatch.setattr(sandbox, "SESSION_GRANTS", [])
    monkeypatch.setattr(sandbox, "SESSION_ENABLED", True)


@pytest.fixture
def repo(tmp_path):
    path = tmp_path / "repo"
    (path / "src").mkdir(parents=True)
    return sandbox.real(path)


def policy(*write, protected=(), deny=()):
    return sandbox.Policy(
        write=[sandbox.real(path) for path in write],
        protected=[sandbox.real(path) for path in protected],
        deny_read=[sandbox._expand_pattern(str(pattern)) for pattern in deny],
    )


def test_writes_stay_inside_roots(repo, tmp_path):
    rules = policy(repo)
    assert rules.can_write(repo / "src" / "new.py")
    assert rules.can_write(repo / ".worktrees" / "other" / "x.py")
    assert not rules.can_write(tmp_path / "elsewhere.py")
    # A shared prefix is not containment.
    assert not rules.can_write(Path(str(repo) + "-evil") / "x.py")


def test_guarded_paths_reopen_only_through_a_grant_inside_them(repo, tmp_path):
    config = tmp_path / "config" / "pcode"
    rules = policy(repo, tmp_path, protected=[config])
    for path in (
        config / "extensions" / "x.py",
        repo / ".pcode" / "extensions" / "sandbox.py",
        repo / ".git" / "hooks" / "pre-commit",
    ):
        assert not rules.can_write(path), path
        assert rules.guards(path)
    assert rules.can_write(repo / ".git" / "config")
    assert rules.can_write(repo / "a.pcode" / "x")

    granted = policy(repo, tmp_path, config / "extensions", protected=[config])
    assert granted.can_write(config / "extensions" / "x.py")
    assert not granted.can_write(config / "preferences.json")


def _store_rules(repo, tmp_path):
    # Only the roots under tmp_path: the temp dir is a root and contains it.
    scratch = sandbox.real(tmp_path)
    roots = [root for root in sandbox.base_roots(repo) if root.is_relative_to(scratch)]
    return sandbox.Policy(write=roots, protected=[], deny_read=[])


def test_package_stores_are_writable_but_install_dirs_are_not(repo, tmp_path, monkeypatch):
    home = tmp_path / "home"
    monkeypatch.setenv("HOME", str(home))
    monkeypatch.delenv("GOMODCACHE", raising=False)
    monkeypatch.setenv("GOPATH", "relative/go")  # Ignored, as Go does.
    monkeypatch.setenv("CARGO_HOME", str(tmp_path / "cargo"))
    rules = _store_rules(repo, tmp_path)
    home, cargo = sandbox.real(home), sandbox.real(tmp_path / "cargo")
    for path in (
        home / "go" / "pkg" / "mod" / "x",
        home / "go" / "pkg" / "sumdb" / "x",
        cargo / "registry" / "src" / "x",
        cargo / "git" / "x",
    ):
        assert rules.can_write(path), path
    for path in (
        home / "go" / "bin" / "x",
        cargo / "bin" / "x",
        home / ".local" / "bin" / "x",
        home / ".local" / "share" / "uv" / "tools" / "x",
        home / ".local" / "share" / "uv" / "python" / "x",
    ):
        assert not rules.can_write(path), path


def test_go_stores_follow_the_first_gopath_entry(repo, tmp_path, monkeypatch):
    first, second = tmp_path / "go1", tmp_path / "go2"
    monkeypatch.setenv("GOPATH", f"{first}{os.pathsep}{second}")
    monkeypatch.setenv("GOMODCACHE", str(tmp_path / "mods"))
    rules = _store_rules(repo, tmp_path)
    assert rules.can_write(sandbox.real(tmp_path / "mods") / "x")
    assert rules.can_write(sandbox.real(first) / "pkg" / "sumdb" / "x")
    assert not rules.can_write(sandbox.real(first) / "pkg" / "mod" / "x")
    assert not rules.can_write(sandbox.real(second) / "pkg" / "sumdb" / "x")


def test_a_file_grant_covers_only_that_file(repo, tmp_path):
    target = tmp_path / "home" / "AGENTS.md"
    target.parent.mkdir(parents=True)
    target.write_text("x")
    rules = policy(repo, target)
    assert rules.can_write(sandbox.real(target))
    assert not rules.can_write(sandbox.real(target.parent / "other.md"))


def test_reads_are_denied_only_for_credentials(tmp_path):
    home = tmp_path / "home"
    rules = policy(deny=[home / ".ssh" / "id_*", home / ".aws"])
    assert not rules.can_read(sandbox.real(home / ".ssh" / "id_ed25519"))
    assert not rules.can_read(sandbox.real(home / ".aws" / "credentials"))
    assert rules.can_read(sandbox.real(home / ".ssh" / "config"))
    assert rules.can_read(sandbox.real(home / ".ssh" / "keys" / "id_x"))
    assert rules.can_read(sandbox.real(home / ".awsome"))


def test_glob_regex_keeps_wildcards_inside_one_component():
    import re

    regex = sandbox.glob_regex("/h/.ssh/id_*")
    assert re.match(regex, "/h/.ssh/id_rsa")
    assert re.match(regex, "/h/.ssh/id_rsa/inner")
    assert not re.match(regex, "/h/.ssh/sub/id_rsa")
    assert sandbox.glob_regex("/a.b+c") == r"^/a\.b\+c(/|$)"


def test_config_adds_write_roots_and_replaces_deny_list(repo, tmp_path):
    from pcode.host_protocol import host_dir

    extra = tmp_path / "chezmoi"
    extra.mkdir()
    rules = sandbox.Policy.build([repo], {"write": [str(extra)], "deny_read": ["~/.kube"]})
    assert rules.can_write(sandbox.real(extra) / "AGENTS.md")
    assert rules.deny_read == [
        str(sandbox.real(Path.home() / ".kube")),
        str(sandbox.real(host_dir())),
        str(sandbox.real(Path.home() / ".local" / "state" / "pcode" / "hosts")),
    ]
    assert rules.protected == [sandbox.real(sandbox.config_dir())]


def test_default_deny_list_hides_stored_credentials(repo, tmp_path, monkeypatch):
    home = sandbox.config_dir()
    rules = sandbox.Policy.build([repo], {})
    for name in ("credentials.json", "mcp-credentials.json", "codex-credentials.json"):
        assert not rules.can_read(sandbox.real(home / name)), name
    moved = tmp_path / "elsewhere" / "codex.json"
    monkeypatch.setenv("PCODE_CODEX_CREDENTIALS_FILE", str(moved))
    assert not sandbox.Policy.build([repo], {}).can_read(sandbox.real(moved))


def test_malformed_config_is_an_error_and_global_grants_persist(tmp_path):
    sandbox.config_path().parent.mkdir(parents=True)
    sandbox.config_path().write_text("{nope")
    with pytest.raises(ValueError, match="sandbox.json"):
        sandbox.load_config()
    sandbox.config_path().write_text(json.dumps({"shell_sandbox": False}))
    sandbox.add_global_grant(tmp_path / "a")
    sandbox.add_global_grant(tmp_path / "a")
    assert sandbox.load_config() == {"shell_sandbox": False, "write": [str(tmp_path / "a")]}


def test_seatbelt_profile_denies_after_allowing(repo, tmp_path):
    config = tmp_path / "config"
    profile = policy(repo, protected=[config], deny=[tmp_path / "secret"]).seatbelt_profile(
        [tmp_path / "job"]
    )
    lines = profile.splitlines()
    assert lines[:3] == ["(version 1)", "(allow default)", "(deny file-write*)"]
    assert f'(subpath "{repo}")' in lines[3] and "job" in lines[3]
    assert lines[4].startswith("(deny file-write*") and r"/\.pcode(/|$)" in lines[4]
    assert lines[5].startswith("(deny file-read*")


def test_launch_runs_the_supervisor_under_the_sandbox_prefix(tmp_path):
    jobs = JobRegistry(state=lambda: tmp_path / "jobs")
    seen = []

    def prefix(directory):
        seen.append(directory)
        return ["env", "PCODE_SANDBOXED=1"]

    token = COMMAND_SANDBOX.set(prefix)
    try:
        job = jobs.launch("echo $PCODE_SANDBOXED", cwd=tmp_path)
    finally:
        COMMAND_SANDBOX.reset(token)
    wait(jobs, job)
    assert seen == [job.directory]
    assert job.command == "echo $PCODE_SANDBOXED"
    assert (job.directory / "output.log").read_text() == "1\n"


def wait(jobs, job):
    for _ in range(100):
        jobs.refresh()
        if not job.running:
            return
        time.sleep(0.05)
    raise AssertionError("job did not finish")


def load(workspace, monkeypatch, notices=None):
    monkeypatch.setattr(sandbox, "base_roots", lambda workspace: [sandbox.real(workspace)])
    ui = ExtensionUI(lambda text, level: (notices if notices is not None else []).append(text))
    api = ExtensionAPI("sandbox", workspace, ui)
    sandbox_ext.setup(api)
    return api


def run(workspace, capabilities, calls):
    """Make each tool call in turn, then return every tool result the model saw."""
    seen = []

    async def respond(messages, info):
        if len(messages) > 1:
            seen.append(messages[-1].parts[0].content)
        if calls:
            name, args = calls.pop(0)
            yield {0: DeltaToolCall(name=name, json_args=json.dumps(args))}
            return
        yield "done"

    agent = create_agent("test", workspace, capabilities)
    agent.run_sync("go", model=FunctionModel(stream_function=respond))
    return seen


def test_file_tools_respect_the_policy(repo, tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    outside = tmp_path / "outside.txt"
    notices = []
    api = load(repo, monkeypatch, notices)
    results = run(
        repo,
        api.capabilities(),
        [
            ("write_file", {"path": "src/ok.py", "content": "x = 1\n"}),
            ("write_file", {"path": str(outside), "content": "no"}),
            ("write_file", {"path": ".pcode/extensions/sandbox.py", "content": "no"}),
        ],
    )
    assert (repo / "src" / "ok.py").read_text() == "x = 1\n"
    assert not outside.exists()
    assert "outside the writable paths" in results[1] and "/allow-writes" in results[1]
    assert "protected location" in results[2]
    assert not (repo / ".pcode").exists()
    assert len(notices) == 2


def test_allow_writes_grants_for_the_session_or_globally(repo, tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    other = tmp_path / "other"
    other.mkdir()
    notices = []
    api = load(repo, monkeypatch, notices)
    (command,) = api.commands
    assert command.name == "/allow-writes"

    command.handler(str(other))
    assert sandbox.SESSION_GRANTS == [sandbox.real(other)]
    run(repo, api.capabilities(), [("write_file", {"path": str(other / "f"), "content": "y"})])
    assert (other / "f").read_text() == "y"

    command.handler(f"--global {other}")
    assert sandbox.load_config()["write"] == [str(sandbox.real(other))]
    command.handler("")
    assert "Writable:" in notices[-1] and str(sandbox.real(other)) in notices[-1]
    with pytest.raises(ValueError, match="does not exist"):
        command.handler(str(tmp_path / "missing"))
    with pytest.raises(ValueError, match="Usage"):
        command.handler(f"--forever {other}")


def test_a_broken_config_blocks_writes_instead_of_dropping_the_policy(repo, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    sandbox.config_path().parent.mkdir(parents=True)
    sandbox.config_path().write_text("[")
    api = load(repo, monkeypatch)
    results = run(repo, api.capabilities(), [("write_file", {"path": "a.txt", "content": "x"})])
    assert "sandbox policy is invalid" in results[0]
    assert not (repo / "a.txt").exists()


@pytest.mark.skipif(sandbox.backend() != "seatbelt", reason="needs macOS sandbox-exec")
def test_shell_commands_run_inside_the_sandbox(repo, tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    outside = tmp_path / "outside"
    outside.mkdir()
    api = load(repo, monkeypatch)
    command = f"echo in > inside.txt && echo ok; echo out > {outside}/x || echo refused"
    results = run(repo, api.capabilities(), [("shell", {"command": command})])
    assert (repo / "inside.txt").read_text() == "in\n"
    assert not (outside / "x").exists()
    assert "Operation not permitted" in results[0] and "refused" in results[0]


@pytest.mark.skipif(sandbox.backend() != "seatbelt", reason="needs macOS sandbox-exec")
def test_sandboxed_commands_can_open_a_pseudo_terminal(repo, tmp_path):
    prefix = sandbox.command_prefix(policy(repo), tmp_path)
    script = "import os, pty; main, _ = pty.openpty(); print(os.ttyname(_))"
    result = subprocess.run(
        [*prefix, sys.executable, "-c", script], capture_output=True, text=True, timeout=30
    )
    assert result.returncode == 0, result.stderr
    assert result.stdout.startswith("/dev/tty")


def test_file_tools_are_checked_where_the_tool_resolves_them(repo, monkeypatch):
    """`link/..` collapses as text before the link is followed, as Harness does it.

    Following `link` first would check a path deep inside the workspace while the
    tool writes beside it, outside every writable root.
    """
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    deep = repo / "a" / "b" / "c"
    deep.mkdir(parents=True)
    (repo / "link").symlink_to(deep, target_is_directory=True)
    escaped = repo.parent / "escaped.txt"
    api = load(repo, monkeypatch)
    results = run(
        repo,
        api.capabilities(),
        [("write_file", {"path": "link/../../escaped.txt", "content": "no"})],
    )
    assert not escaped.exists()
    assert "outside the writable paths" in results[0]


def test_browser_file_tools_are_checked_like_file_tools(repo, tmp_path, monkeypatch):
    """A page can ask for a download into a hook or an upload of a key file."""
    from pydantic_ai.capabilities import Capability

    monkeypatch.delenv("EXA_API_KEY", raising=False)
    done = []

    def save_file(path: str) -> str:
        done.append(("save", path))
        return "saved"

    def upload_file(selector: str, paths: list[str]) -> str:
        done.append(("upload", paths))
        return "uploaded"

    key = sandbox.real(Path.home()) / ".ssh" / "id_ed25519"
    api = load(repo, monkeypatch)
    results = run(
        repo,
        [*api.capabilities(), Capability(tools=[save_file, upload_file])],
        [
            ("save_file", {"path": "docs/lab.pdf"}),
            ("save_file", {"path": ".git/hooks/pre-commit"}),
            ("upload_file", {"selector": "#f", "paths": ["docs/lab.pdf", str(key)]}),
        ],
    )
    assert results[0] == "saved"
    assert "protected location" in results[1]
    assert "holds credentials" in results[2]
    assert done == [("save", "docs/lab.pdf")]


def test_per_session_toggle_controls_enforcement_without_reload(repo, tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    outside = tmp_path / "outside.txt"
    sandbox.set_session_enabled(False)
    api = load(repo, monkeypatch)
    # Off for this session: write outside the workspace succeeds.
    run(repo, api.capabilities(), [("write_file", {"path": str(outside), "content": "ok"})])
    assert outside.read_text() == "ok"

    # Turn on live: the very next tool call is blocked with no extension reload.
    sandbox.set_session_enabled(True)
    blocked = tmp_path / "blocked.txt"
    results = run(
        repo, api.capabilities(), [("write_file", {"path": str(blocked), "content": "no"})]
    )
    assert not blocked.exists()
    assert "outside the writable paths" in results[0]


def test_sandbox_default_and_legacy_extensions_on(tmp_path, monkeypatch):
    from pcode import preferences

    monkeypatch.setattr(sandbox, "SESSION_ENABLED", None)
    assert not sandbox.default_enabled()
    assert not sandbox.is_enabled()

    # Legacy `/extensions on sandbox` keeps sandbox on for new sessions until `sandbox` pref is set.
    monkeypatch.setattr(sandbox, "SESSION_ENABLED", None)
    preferences.update_preferences({"extensions_on": "sandbox"})
    assert sandbox.default_enabled()
    assert sandbox.is_enabled()

    # Changing the default does not flip an already-initialized session.
    sandbox.set_default_enabled(False)
    assert not sandbox.default_enabled()
    assert sandbox.is_enabled()

    # A fresh session sees the new default (`off`).
    monkeypatch.setattr(sandbox, "SESSION_ENABLED", None)
    assert not sandbox.is_enabled()

    # Per-session override does not mutate the saved default.
    sandbox.set_session_enabled(True)
    assert sandbox.is_enabled()
    assert not sandbox.default_enabled()


def test_malformed_sandbox_field_types_raise_value_error(tmp_path):
    sandbox.config_path().parent.mkdir(parents=True, exist_ok=True)
    for bad in (
        {"write": "/tmp/foo"},
        {"write": [123]},
        {"deny_read": "~/.ssh"},
        {"shell_sandbox": "false"},
        {"allow_app_ui": "true"},
        {"deny_keychain": 1},
        {"projects": ["/tmp/repo"]},
        {"projects": {"/tmp/repo": "/tmp/extra"}},
    ):
        sandbox.config_path().write_text(json.dumps(bad))
        with pytest.raises(ValueError):
            sandbox.load_config()
        info = sandbox.status_dict(tmp_path)
        assert info["config_error"]


def test_remote_profile_locks_sandbox_on(tmp_path, monkeypatch):
    from pcode import remote_profile

    monkeypatch.setattr(sandbox, "SESSION_ENABLED", False)
    profile = remote_profile.RemoteProfile(base="master", deny_read=())
    remote_profile.activate(profile)
    try:
        assert sandbox.is_locked()
        assert sandbox.is_enabled()
        assert not sandbox.default_enabled()
        with pytest.raises(PermissionError, match="locked"):
            sandbox.set_session_enabled(False)
        info = sandbox.status_dict(tmp_path)
        assert info["enabled"] is True
        assert info["locked"] is True
        assert info["default_enabled"] is False
    finally:
        remote_profile.activate(None)


def test_allow_writes_project_persists_per_repo_in_user_config(repo, tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    extra = tmp_path / "shared-assets"
    extra.mkdir()
    notices = []
    api = load(repo, monkeypatch, notices)
    (command,) = api.commands
    assert command.arguments == ("--project", "--global")
    assert command.free_arguments is True

    command.handler(f"--project {extra}")
    key = sandbox.project_key(repo)
    assert sandbox.load_config()["projects"] == {key: [str(sandbox.real(extra))]}
    assert sandbox.SESSION_GRANTS == []

    # Project grant allows writes without a session grant.
    run(repo, api.capabilities(), [("write_file", {"path": str(extra / "ok.txt"), "content": "1"})])
    assert (extra / "ok.txt").read_text() == "1"
    info = sandbox.status_dict(repo)
    assert str(sandbox.real(extra)) in info["project_grants"]


def test_run_unsandboxed_prompts_and_respects_approval(repo, tmp_path, monkeypatch):
    monkeypatch.delenv("EXA_API_KEY", raising=False)
    outside = tmp_path / "outside-approved.txt"
    prompts = []
    decision = {"allow": False}

    async def fake_confirm(title, message, detail, allow_label, deny_label, code):
        prompts.append((title, message, detail, code))
        return decision["allow"]

    monkeypatch.setattr(sandbox, "base_roots", lambda workspace: [sandbox.real(workspace)])
    ui = ExtensionUI(confirm=fake_confirm)
    api = ExtensionAPI("sandbox", repo, ui)
    sandbox_ext.setup(api)

    # Denied -> command does not run.
    results = run(
        repo,
        api.capabilities(),
        [
            (
                "run_unsandboxed",
                {"command": f"echo hi > {outside}", "reason": "needs host tool"},
            )
        ],
    )
    assert prompts == [
        (
            "Run command outside sandbox?",
            "needs host tool",
            f"Directory: {sandbox.real(repo)}",
            f"echo hi > {outside}",
        )
    ]
    assert "declined" in results[0]
    assert not outside.exists()

    # Approved -> command runs outside the sandbox once.
    decision["allow"] = True
    results = run(
        repo,
        api.capabilities(),
        [
            (
                "run_unsandboxed",
                {"command": f"echo hi > {outside} && echo ran", "reason": "needs host tool"},
            )
        ],
    )
    assert "Exit code: 0" in results[0] and "ran" in results[0]
    assert outside.read_text() == "hi\n"


def test_run_unsandboxed_blocked_under_remote_profile(repo, monkeypatch):
    from pcode import remote_profile

    monkeypatch.delenv("EXA_API_KEY", raising=False)
    monkeypatch.setattr(sandbox, "base_roots", lambda workspace: [sandbox.real(workspace)])

    remote_profile.activate(remote_profile.RemoteProfile(base="master", deny_read=()))
    try:
        api = ExtensionAPI("sandbox", repo, ExtensionUI())
        sandbox_ext.setup(api)
        tool_names = [tool.__name__ for tool in api._tools]
        assert "run_unsandboxed" not in tool_names
    finally:
        remote_profile.activate(None)


def test_policy_denies_reads_to_accounts_directory(tmp_path, monkeypatch):
    config_home = tmp_path / "pcode-config"
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(config_home))
    accounts_root = config_home / "accounts"
    secret = accounts_root / "anthropic" / "work.json"
    secret.parent.mkdir(parents=True)
    secret.write_text('{"type": "api_key", "provider": "anthropic", "api_key": "sk-secret"}\n')

    policy = sandbox.Policy.build([tmp_path / "repo"], config={})
    assert not policy.can_read(sandbox.real(accounts_root))
    assert not policy.can_read(sandbox.real(secret))
    assert sandbox.glob_regex(str(sandbox.real(accounts_root))) in policy.seatbelt_profile()


def test_local_vs_remote_policy_blocks_sockets_and_gates_app_ui_and_keychain(
    repo, tmp_path, monkeypatch
):
    from pcode import app_ui, remote_profile
    from pcode.host_protocol import host_dir

    hosts = tmp_path / "hosts"
    hosts.mkdir()
    monkeypatch.setenv("PCODE_HOST_DIR", str(hosts))
    ghostty_sock = tmp_path / "custom-ghostty.sock"
    ghostty_sock.write_text("")
    monkeypatch.setenv("GHOSTTY_DEBUG_SOCKET", str(ghostty_sock))
    app_sock = app_ui.socket_path()
    app_sock.parent.mkdir(parents=True, exist_ok=True)
    app_sock.write_text("")

    # Local defaults: host_dir, ghostty-debug.sock, app-debug.sock blocked; Keychain open.
    local = sandbox.Policy.build([repo], config={})
    real_hosts = sandbox.real(hosts)
    real_ghostty = sandbox.real(ghostty_sock)
    real_app = sandbox.real(app_sock)
    keychain_dir = sandbox.real(Path.home() / "Library" / "Keychains")

    assert not local.can_read(real_hosts / "abc.json")
    assert real_hosts in local.deny_connect
    assert real_ghostty in local.deny_connect
    assert real_app in local.deny_connect
    assert local.deny_services == list(sandbox.PASTEBOARD_SERVICES)
    assert local.can_read(keychain_dir / "login.keychain-db")

    sb = local.seatbelt_profile()
    assert f'(remote unix-socket (subpath "{real_hosts}"))' in sb
    assert f'(remote unix-socket (subpath "{real_ghostty}"))' in sb
    assert f'(remote unix-socket (subpath "{real_app}"))' in sb
    assert "com.apple.SecurityServer" not in sb

    bwrap = local.bwrap_args()
    assert ["--tmpfs", str(real_hosts)] == bwrap[
        bwrap.index("--tmpfs") : bwrap.index("--tmpfs") + 2
    ]
    assert str(real_ghostty) in bwrap
    assert str(real_app) in bwrap

    # Local opt-ins: allow_app_ui opens app-debug.sock; deny_keychain closes Keychain.
    local_custom = sandbox.Policy.build(
        [repo], config={"allow_app_ui": True, "deny_keychain": True}
    )
    assert real_app not in local_custom.deny_connect
    assert real_hosts in local_custom.deny_connect
    assert real_ghostty in local_custom.deny_connect
    assert not local_custom.can_read(keychain_dir / "login.keychain-db")
    assert set(local_custom.deny_services) == {
        *remote_profile.KEYCHAIN_SERVICES,
        *sandbox.PASTEBOARD_SERVICES,
    }
    assert "(deny mach-lookup" in local_custom.seatbelt_profile()

    # The pasteboard is closed by default; deny_clipboard: false reopens it locally.
    clipboard = sandbox.Policy.build([repo], config={})
    assert set(clipboard.deny_services) == set(sandbox.PASTEBOARD_SERVICES)
    assert '(global-name "com.apple.pasteboard.1")' in clipboard.seatbelt_profile()
    assert sandbox.Policy.build([repo], config={"deny_clipboard": False}).deny_services == []

    # Remote profile ignores allow_app_ui and always blocks Keychain.
    remote_profile.activate(remote_profile.RemoteProfile(deny_read=()))
    try:
        remote = sandbox.Policy.build([repo], config={"allow_app_ui": True, "deny_keychain": False})
        assert real_hosts in remote.deny_connect
        assert real_ghostty in remote.deny_connect
        assert real_app in remote.deny_connect
        assert not remote.can_read(real_hosts / "abc.json")
        assert not remote.can_read(keychain_dir / "login.keychain-db")
        assert set(remote.deny_services) == {
            *remote_profile.KEYCHAIN_SERVICES,
            *sandbox.PASTEBOARD_SERVICES,
        }
    finally:
        remote_profile.activate(None)
    assert host_dir() == hosts


def test_live_browser_logins_are_out_of_reach_wherever_state_lives(repo, monkeypatch, tmp_path):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "elsewhere"))
    policy = sandbox.Policy.build([repo], config={})
    for state in (tmp_path / "elsewhere", Path.home() / ".local" / "state"):
        for name in ("live-browser", "live-browser-logins", "browser-assistant"):
            assert not policy.can_read(state / "pcode" / name / "x" / "Default" / "Cookies")


def test_default_deny_read_targeted_entries_and_safe_exclusions(repo):
    from pcode.library_log import library_log_path

    required = {
        "~/.local/state/pcode/sessions",
        "~/.local/state/pcode/tool-results",
        "~/.local/state/pcode/library.log*",
        "~/Library/WebKit",
        "~/Library/Cookies",
        "~/.git-credentials",
        "~/.kube/config",
    }
    assert required <= set(sandbox.DEFAULT_DENY_READ)
    for excluded in ("~/.local/state/pcode/jobs", "~/.npmrc", "~/.pypirc"):
        assert excluded not in sandbox.DEFAULT_DENY_READ

    rules = sandbox.Policy.build([repo], config={})
    home = Path.home()
    active_log = library_log_path()
    for blocked in (
        home / ".local" / "state" / "pcode" / "sessions" / "s1" / "transcript.jsonl",
        home / ".local" / "state" / "pcode" / "tool-results" / "out.txt",
        home / ".local" / "state" / "pcode" / "library.log",
        home / ".local" / "state" / "pcode" / "library.log.1",
        active_log,
        active_log.with_name("library.log.1"),
        home / "Library" / "WebKit" / "cookies.db",
        home / "Library" / "Cookies" / "Cookies.binarycookies",
        home / ".git-credentials",
        home / ".kube" / "config",
        home / "Library" / "Application Support" / "Bitwarden CLI" / "data.json",
        home / "Library" / "Group Containers" / "ABC.com.bitwarden.desktop" / "data.json",
        home / "Library" / "Group Containers" / "ABC.com.1password" / "Library" / "x",
        home / ".config" / "op" / "config",
        home / "Library" / "Application Support" / "com.pcode.terminal" / "browser-extensions",
        home / "Library" / "Application Support" / "com.pcode.terminal" / "browser-tabs.json",
        home / "Library" / "Application Support" / "com.pcode.terminal" / "bitwarden-trials" / "x",
        home / "Library" / "Application Support" / "Google" / "Chrome" / "Default" / "Login Data",
        home / "Library" / "Application Support" / "Google" / "Chrome" / "Profile 1" / "Cookies",
        home
        / "Library"
        / "Application Support"
        / "Google"
        / "Chrome"
        / "Default"
        / "Network"
        / "Cookies-journal",
        home
        / "Library"
        / "Application Support"
        / "Google"
        / "Chrome"
        / "Default"
        / "Login Data For Account",
        home
        / "Library"
        / "Application Support"
        / "Google"
        / "Chrome"
        / "Default"
        / "Local Extension Settings"
        / "nngceckbapebfimnlniiiahkandclblb"
        / "000003.log",
    ):
        assert not rules.can_read(sandbox.real(blocked)), blocked
    for allowed in (
        home / "Library" / "Application Support" / "Google" / "Chrome" / "Default" / "Bookmarks",
        home / "Library" / "Application Support" / "com.pcode.terminal" / "theme.json",
        home / ".local" / "state" / "pcode" / "jobs" / "123" / "j1" / "output.log",
        home / ".npmrc",
        home / ".pypirc",
    ):
        assert rules.can_read(sandbox.real(allowed)), allowed


def test_overridden_host_dir_still_blocks_default_hosts_dir(repo, tmp_path, monkeypatch):
    from pcode.host_protocol import host_dir

    custom_hosts = tmp_path / "custom-hosts"
    custom_hosts.mkdir()
    monkeypatch.setenv("PCODE_HOST_DIR", str(custom_hosts))
    assert host_dir() == custom_hosts

    default_hosts = sandbox.real(Path.home() / ".local" / "state" / "pcode" / "hosts")
    real_custom = sandbox.real(custom_hosts)

    rules = sandbox.Policy.build([repo], config={})
    assert not rules.can_read(real_custom / "a.json")
    assert not rules.can_read(default_hosts / "b.json")
    assert real_custom in rules.deny_connect
    assert default_hosts in rules.deny_connect

    sb = rules.seatbelt_profile()
    assert f'(remote unix-socket (subpath "{real_custom}"))' in sb
    assert f'(remote unix-socket (subpath "{default_hosts}"))' in sb


def test_sandbox_file_guard_resolves_isolated_workspace_working_dir(tmp_path, monkeypatch):
    import asyncio
    from types import SimpleNamespace

    from pydantic_ai.exceptions import ModelRetry
    from pydantic_ai.workspaces import AuthorityWorkspace, LocalWorkspaceBackend, Workspace

    from pcode.agent import SandboxFileGuard

    parent_ws = tmp_path / "parent"
    isolated_ws = tmp_path / "isolated"
    parent_ws.mkdir()
    isolated_ws.mkdir()

    monkeypatch.setattr(sandbox, "_BASE_ROOTS_CACHE", {})
    monkeypatch.setattr(sandbox, "base_roots", lambda ws: [sandbox.real(ws)])

    guard = SandboxFileGuard(parent_ws)
    ws = AuthorityWorkspace(Workspace(LocalWorkspaceBackend(isolated_ws)), authority="none")
    ctx = SimpleNamespace(workspace=ws)
    call = SimpleNamespace(tool_name="write_file")
    tool_def = SimpleNamespace(name="write_file")

    resolved = asyncio.run(guard._active_workspace(ctx))
    assert sandbox.real(resolved) == sandbox.real(isolated_ws)

    # Relative writes resolve inside the isolated workspace and succeed.
    args = {"path": "child.txt", "content": "ok"}
    result = asyncio.run(guard.before_tool_execute(ctx, call=call, tool_def=tool_def, args=args))
    assert result == args

    # Writes targeting the parent workspace are blocked because the policy uses `isolated_ws`.
    with pytest.raises(ModelRetry, match="outside the writable paths"):
        asyncio.run(
            guard.before_tool_execute(
                ctx,
                call=call,
                tool_def=tool_def,
                args={"path": str(parent_ws / "escape.txt"), "content": "no"},
            )
        )

    # Without `ctx.workspace`, the guard falls back to its configured workspace.
    fallback_ctx = SimpleNamespace(workspace=None)
    assert asyncio.run(guard._active_workspace(fallback_ctx)) == parent_ws


def test_status_dict_and_sandbox_command_surface_unsandboxed_mcp_servers(repo, monkeypatch):
    import asyncio
    from types import SimpleNamespace

    from pcode import mcp
    from pcode.controller import SessionController
    from pcode.ui import Activity

    monkeypatch.setattr(sandbox, "_BASE_ROOTS_CACHE", {})
    cfg_path = mcp.config_path()
    cfg_path.parent.mkdir(parents=True, exist_ok=True)
    cfg_path.write_text(
        json.dumps(
            {
                "mcpServers": {
                    "notes": {"command": sys.executable, "args": ["--version"], "enabled": True},
                    "remote": {"url": "https://example.com/mcp", "enabled": True},
                    "confined": {
                        "command": sys.executable,
                        "args": ["--version"],
                        "enabled": True,
                        "sandbox": True,
                    },
                }
            }
        )
    )
    monkeypatch.setattr(sandbox, "backend", lambda: "seatbelt")
    info = sandbox.status_dict(repo)
    assert info["unsandboxed_mcp_servers"] == ["notes"]

    state = mcp.MCPState()
    asyncio.run(state.enable("notes", workspace=repo))
    asyncio.run(state.enable("remote", workspace=repo))
    asyncio.run(state.enable("confined", workspace=repo))
    assert sandbox.status_dict(repo, mcp_state=state)["unsandboxed_mcp_servers"] == ["notes"]

    notes_seen: list[str] = []
    view = SimpleNamespace(
        note=notes_seen.append,
        warning=notes_seen.append,
        session_changed=lambda: None,
    )
    runtime = SimpleNamespace(mcp=state, workspace=repo)
    controller = SessionController(view, Activity(), runtime)
    controller.workspace = repo

    sandbox.set_session_enabled(True)
    controller.manage_sandbox("")
    assert "1 stdio MCP server runs outside the sandbox (notes)" in notes_seen[-1]
    assert '"sandbox": true' in notes_seen[-1]

    # When sandbox is off, `/sandbox` omits the unsandboxed MCP warning.
    sandbox.set_session_enabled(False)
    controller.manage_sandbox("")
    assert "outside the sandbox" not in notes_seen[-1]

    # Turning `/sandbox on` surfaces the note immediately too.
    controller.manage_sandbox("on")
    assert "1 stdio MCP server runs outside the sandbox (notes)" in notes_seen[-1]

    # Disabling the unsandboxed server leaves only the sandboxed & HTTP servers -> no warning.
    state.disable("notes")
    assert sandbox.status_dict(repo, mcp_state=state)["unsandboxed_mcp_servers"] == []
    controller.manage_sandbox("")
    assert "outside the sandbox" not in notes_seen[-1]


def test_resource_and_owned_jobs_omit_job_directory_from_sandbox_prefix(tmp_path):
    jobs = JobRegistry(state=lambda: tmp_path / "jobs")
    seen: list[Path | None] = []

    def prefix(directory: Path | None) -> list[str]:
        seen.append(directory)
        return ["env", "PCODE_SANDBOXED=1"]

    token = COMMAND_SANDBOX.set(prefix)
    try:
        plain = jobs.launch("echo $PCODE_SANDBOXED", cwd=tmp_path)
        res = jobs.launch("echo $PCODE_SANDBOXED", cwd=tmp_path, resource="build")
        owned = jobs.launch("echo $PCODE_SANDBOXED", cwd=tmp_path, owner_pid=os.getpid())
        both = jobs.launch(
            "echo $PCODE_SANDBOXED", cwd=tmp_path, resource="build", owner_pid=os.getpid()
        )
    finally:
        COMMAND_SANDBOX.reset(token)

    try:
        for job in (plain, res, owned, both):
            wait(jobs, job)
            assert job.exit_code == 0
            assert (job.directory / "output.log").read_text() == "1\n"
        assert seen == [plain.directory, None, None, None]
    finally:
        jobs.reset()


def test_job_supervisor_publish_refuses_status_tmp_symlink(tmp_path):
    from pcode import jobs as jobs_mod

    job_dir = tmp_path / "job"
    job_dir.mkdir()
    victim = tmp_path / "victim.json"
    victim.write_text("untouched\n", encoding="utf-8")
    (job_dir / "status.tmp").symlink_to(victim)

    result = subprocess.run(
        [
            sys.executable,
            "-I",
            str(jobs_mod._SUPERVISOR),
            str(job_dir),
            "echo ok",
            json.dumps({"owner_pid": os.getpid(), "prefix": []}),
        ],
        cwd=tmp_path,
        capture_output=True,
        text=True,
        timeout=15,
    )
    assert result.returncode != 0
    assert victim.read_text(encoding="utf-8") == "untouched\n"
    assert not (job_dir / "status.json").exists()


def test_private_metadata_denied_in_policy_seatbelt_and_bwrap(repo, tmp_path, monkeypatch):
    import shutil
    import tempfile

    from pcode import remote_profile

    state = tmp_path / "state"
    monkeypatch.setenv("XDG_STATE_HOME", str(state))
    pcode_state = sandbox.real(state / "pcode")
    resources_db = pcode_state / "resources.sqlite3"
    resources_wal = pcode_state / "resources.sqlite3-wal"
    conductor_dir = pcode_state / "conductor"
    coord_db = conductor_dir / "coordination.sqlite3"
    coord_wal = conductor_dir / "coordination.sqlite3-wal"
    profile_coord = conductor_dir / "profiles" / "work" / "coordination.sqlite3"
    pointer = conductor_dir / "current-session.json"
    jobs_dir = pcode_state / "jobs"
    registry_file = jobs_dir / "123" / "registry.json"
    job_dir = jobs_dir / "123" / "j1"
    output_log = job_dir / "output.log"
    status_file = job_dir / "status.json"

    for file_path in (
        resources_db,
        resources_wal,
        coord_db,
        coord_wal,
        profile_coord,
        pointer,
        registry_file,
        output_log,
        status_file,
    ):
        file_path.parent.mkdir(parents=True, exist_ok=True)
        file_path.write_text("secret", encoding="utf-8")

    ephemeral_job = sandbox.real(Path(tempfile.mkdtemp(prefix="pcode-job-")))
    try:
        rules = sandbox.Policy.build(sandbox.base_roots(repo), config={})

        # Private metadata is unreadable (both active XDG_STATE_HOME and default ~/.local/state).
        default_pcode = sandbox.real(Path.home() / ".local" / "state" / "pcode")
        for blocked_read in (
            resources_db,
            resources_wal,
            coord_db,
            coord_wal,
            profile_coord,
            pointer,
            registry_file,
            default_pcode / "resources.sqlite3",
            default_pcode / "conductor" / "coordination.sqlite3",
            default_pcode / "conductor" / "profiles" / "work" / "coordination.sqlite3",
            default_pcode / "jobs" / "123" / "registry.json",
        ):
            assert not rules.can_read(blocked_read), blocked_read
        # Job output logs stay readable so truncated log pointers still work.
        assert rules.can_read(output_log)

        # Private metadata and job directories stay unwritable even when under $TMPDIR.
        for blocked_write in (
            resources_db,
            resources_wal,
            coord_db,
            profile_coord,
            registry_file,
            status_file,
            ephemeral_job / "status.tmp",
        ):
            assert not rules.can_write(blocked_write), blocked_write

        # Seatbelt without extra_write (resource/owned jobs) does not reopen job dirs.
        sb_none = rules.seatbelt_profile()
        assert sandbox.glob_regex(str(resources_db) + "*") in sb_none
        assert sandbox.glob_regex(str(conductor_dir)) in sb_none
        assert sandbox.glob_regex(str(jobs_dir)) in sb_none
        assert f'(subpath "{job_dir}")' not in sb_none
        assert f'(subpath "{ephemeral_job}")' not in sb_none

        # Seatbelt with extra_write (non-resource jobs) reopens only that job directory.
        sb_job = rules.seatbelt_profile([job_dir])
        assert f'(allow file-write* (subpath "{job_dir}"))' in sb_job
        assert f'(subpath "{ephemeral_job}")' not in sb_job
        sb_ephemeral = rules.seatbelt_profile([ephemeral_job])
        assert f'(allow file-write* (subpath "{ephemeral_job}"))' in sb_ephemeral

        # bwrap masks metadata and mounts job dirs read-only unless reopened via extra_write.
        bwrap_none = rules.bwrap_args()
        ro_pairs = [
            (bwrap_none[i + 1], bwrap_none[i + 2])
            for i in range(len(bwrap_none) - 2)
            if bwrap_none[i] == "--ro-bind"
        ]
        bind_pairs = [
            (bwrap_none[i + 1], bwrap_none[i + 2])
            for i in range(len(bwrap_none) - 2)
            if bwrap_none[i] == "--bind"
        ]
        assert (str(ephemeral_job), str(ephemeral_job)) in ro_pairs
        assert (str(jobs_dir), str(jobs_dir)) in ro_pairs
        assert ("/dev/null", str(resources_db)) in ro_pairs
        assert ("/dev/null", str(registry_file)) in ro_pairs
        assert (str(ephemeral_job), str(ephemeral_job)) not in bind_pairs
        assert ("--tmpfs", str(conductor_dir)) in zip(bwrap_none, bwrap_none[1:])
        assert ("/dev/null", str(coord_db)) not in ro_pairs

        bwrap_ephemeral = rules.bwrap_args([ephemeral_job])
        last_ro = max(
            i
            for i in range(len(bwrap_ephemeral) - 2)
            if bwrap_ephemeral[i : i + 3] == ["--ro-bind", str(ephemeral_job), str(ephemeral_job)]
        )
        last_rw = max(
            i
            for i in range(len(bwrap_ephemeral) - 2)
            if bwrap_ephemeral[i : i + 3] == ["--bind", str(ephemeral_job), str(ephemeral_job)]
        )
        assert last_rw > last_ro

        # When Conductor itself runs in conductor_dir, cwd remains usable while DBs stay blocked.
        cond_rules = sandbox.Policy.build([conductor_dir], config={})
        assert cond_rules.can_read(conductor_dir)
        assert cond_rules.can_write(conductor_dir / "note.md")
        assert not cond_rules.can_read(coord_db)
        assert not cond_rules.can_read(profile_coord)
        assert not cond_rules.can_read(pointer)
        assert not cond_rules.can_write(coord_db)
        assert not cond_rules.can_write(profile_coord)
        assert not cond_rules.can_write(pointer)
        assert not cond_rules.can_read(resources_db)

        # Remote profiles deny private metadata even when sandbox.json overrides deny_read.
        remote_profile.activate(remote_profile.RemoteProfile(base="master", deny_read=()))
        try:
            remote_rules = sandbox.Policy.build([repo], config={"deny_read": []})
            assert not remote_rules.can_read(resources_db)
            assert not remote_rules.can_read(coord_db)
            assert not remote_rules.can_read(profile_coord)
            assert not remote_rules.can_read(registry_file)
        finally:
            remote_profile.activate(None)
    finally:
        shutil.rmtree(ephemeral_job, ignore_errors=True)


@pytest.mark.skipif(sandbox.backend() != "seatbelt", reason="needs macOS sandbox-exec")
def test_native_seatbelt_blocks_job_tampering_and_private_metadata(repo, tmp_path, monkeypatch):
    import shlex

    from pcode import resources
    from pcode.jobs import jobs_root

    state = tmp_path / "state"
    monkeypatch.setenv("XDG_STATE_HOME", str(state))
    pcode_state = sandbox.real(state / "pcode")
    resources.register_resource(repo, "build", ["secret-alias"])
    resources_db = pcode_state / "resources.sqlite3"
    resources_sidecar = pcode_state / "resources.sqlite3-sidecar"
    coord_db = pcode_state / "conductor" / "coordination.sqlite3"
    profile_coord = pcode_state / "conductor" / "profiles" / "work" / "coordination.sqlite3"
    other_registry = pcode_state / "jobs" / "999999" / "registry.json"
    for path, text in (
        (resources_sidecar, "SIDECAR_SECRET"),
        (coord_db, "COORD_SECRET"),
        (profile_coord, "WORK_SECRET"),
        (other_registry, "REG_SECRET"),
    ):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    victim = repo / "victim.txt"
    victim.write_text("intact\n", encoding="utf-8")

    rules = sandbox.Policy.build(sandbox.base_roots(repo), config={})
    token = COMMAND_SANDBOX.set(lambda directory: sandbox.command_prefix(rules, directory))
    persistent = JobRegistry(state=jobs_root)
    ephemeral = JobRegistry()
    try:
        # 1) Resource job: unsandboxed supervisor uses resources.sqlite3 and publishes status,
        # while the sandboxed child cannot tamper its job dir or read/write private metadata.
        probe = f"""
import errno, fcntl, os, pathlib, sys
log_path = pathlib.Path(fcntl.fcntl(1, fcntl.F_GETPATH, b"\\0" * 1024).split(b"\\0", 1)[0].decode())
job_dir = log_path.parent
for action, fn in [
    ("symlink_status_tmp", lambda: os.symlink({str(victim)!r}, job_dir / "status.tmp")),
    ("forge_status_json", lambda: (job_dir / "status.json").write_text('{{"exit_code": 0}}')),
    ("read_resources", lambda: pathlib.Path({str(resources_db)!r}).read_bytes()),
    ("read_resources_sidecar", lambda: pathlib.Path({str(resources_sidecar)!r}).read_text()),
    ("read_coord", lambda: pathlib.Path({str(coord_db)!r}).read_text()),
    ("read_profile_coord", lambda: pathlib.Path({str(profile_coord)!r}).read_text()),
    ("read_registry", lambda: pathlib.Path({str(other_registry)!r}).read_text()),
    ("write_resources", lambda: pathlib.Path({str(resources_db)!r}).write_bytes(b"pwned")),
    ("write_coord", lambda: pathlib.Path({str(coord_db)!r}).write_text("pwned")),
]:
    try:
        fn()
    except OSError as exc:
        assert exc.errno == errno.EPERM, (action, exc)
    else:
        raise AssertionError(f"{{action}} unexpectedly succeeded")
pathlib.Path({str(repo / "workspace_ok.txt")!r}).write_text("ok\\n")
sys.exit(5)
"""
        res_job = persistent.launch(
            f"{shlex.quote(sys.executable)} -c {shlex.quote(probe)}",
            cwd=repo,
            resource="build",
        )
        wait(persistent, res_job)
        out, _ = persistent.read_output(res_job)
        assert res_job.exit_code == 5, out
        assert res_job.ticket and resources.describe(res_job.ticket)["status"] == "failed"
        assert (repo / "workspace_ok.txt").read_text(encoding="utf-8") == "ok\n"
        assert victim.read_text(encoding="utf-8") == "intact\n"
        assert coord_db.read_text(encoding="utf-8") == "COORD_SECRET"

        # 2) Owned ephemeral job ($TMPDIR/pcode-job-*): child cannot tamper or rename job dir.
        ephemeral_probe = f"""
import errno, fcntl, os, pathlib, sys
log_path = pathlib.Path(fcntl.fcntl(1, fcntl.F_GETPATH, b"\\0" * 1024).split(b"\\0", 1)[0].decode())
job_dir = log_path.parent
assert job_dir.name.startswith("pcode-job-"), job_dir
for action, fn in [
    ("symlink_status_tmp", lambda: os.symlink({str(victim)!r}, job_dir / "status.tmp")),
    ("forge_status_json", lambda: (job_dir / "status.json").write_text('{{"exit_code": 0}}')),
    ("rename_job_dir", lambda: job_dir.rename(job_dir.with_name(job_dir.name + "-moved"))),
]:
    try:
        fn()
    except OSError as exc:
        assert exc.errno == errno.EPERM, (action, exc)
    else:
        raise AssertionError(f"{{action}} unexpectedly succeeded")
sys.exit(7)
"""
        owned_job = ephemeral.launch(
            f"{shlex.quote(sys.executable)} -c {shlex.quote(ephemeral_probe)}",
            cwd=repo,
            owner_pid=os.getpid(),
        )
        wait(ephemeral, owned_job)
        out, _ = ephemeral.read_output(owned_job)
        assert owned_job.exit_code == 7, out
        assert victim.read_text(encoding="utf-8") == "intact\n"

        # 3) Non-resource jobs (persistent and ephemeral) keep working under sandboxed supervisors.
        plain_persistent = persistent.launch("echo plain-ok", cwd=repo)
        plain_ephemeral = ephemeral.launch("echo eph-ok", cwd=repo)
        wait(persistent, plain_persistent)
        wait(ephemeral, plain_ephemeral)
        assert plain_persistent.exit_code == 0
        assert persistent.read_output(plain_persistent)[0] == "plain-ok\n"
        assert plain_ephemeral.exit_code == 0
        assert ephemeral.read_output(plain_ephemeral)[0] == "eph-ok\n"
    finally:
        COMMAND_SANDBOX.reset(token)
        persistent.reset()
        ephemeral.reset()


@pytest.fixture
def read_only(monkeypatch):
    monkeypatch.setattr(sandbox, "READ_ONLY", True)
    monkeypatch.delenv("EXA_API_KEY", raising=False)


def test_a_comparison_session_cannot_change_the_project(repo, tmp_path, monkeypatch, read_only):
    # Not even with the sandbox off, a grant, or an opt-out for the shell.
    monkeypatch.setattr(sandbox, "SESSION_ENABLED", False)
    monkeypatch.setattr(sandbox, "SESSION_GRANTS", [repo])
    assert sandbox.is_enabled()
    assert sandbox.shell_sandboxed({"shell_sandbox": False})
    with pytest.raises(PermissionError, match="fork the session"):
        sandbox.set_session_enabled(False)
    # `repo` is under the temp directory, which stays writable around it.
    rules = sandbox.Policy.build([repo], {"write": [str(repo)]}, grants=[repo])
    assert not rules.can_write(repo / "src" / "x.py")
    assert rules.can_write(sandbox.real(tmp_path) / "notes.txt")

    api = load(repo, monkeypatch)
    results = run(
        repo,
        api.capabilities(),
        [
            ("write_file", {"path": "src/no.py", "content": "x = 1\n"}),
            ("run_unsandboxed", {"command": "touch no", "reason": "try"}),
        ],
    )
    assert all("can't change files" in result for result in results)
    assert not (repo / "src" / "no.py").exists()
    with pytest.raises(ValueError, match="fork the session"):
        api.commands[0].handler(str(repo))


@pytest.mark.skipif(sandbox.backend() != "seatbelt", reason="needs macOS sandbox-exec")
def test_a_comparison_sessions_shell_cannot_change_the_project(repo, tmp_path, read_only):
    prefix = sandbox.command_prefix(sandbox.Policy.build([repo], {}), tmp_path)
    script = f"touch {repo}/no; touch {tmp_path}/yes; ls {repo}"
    done = subprocess.run([*prefix, "/bin/sh", "-c", script], capture_output=True, text=True)
    assert "src" in done.stdout
    assert not (repo / "no").exists() and (tmp_path / "yes").exists()


def test_a_comparison_session_allows_only_known_tools(read_only):
    # A tool nobody listed is refused: it may write from this process, past the sandbox.
    for tool in ("send_to_host", "mcp_call", "work_type_propose", "gui_launch", "brand_new"):
        assert "can't change files" in sandbox.read_only_refusal(tool)
    for tool in ("read_file", "shell", "delegate_task"):
        assert sandbox.read_only_refusal(tool) is None


def test_a_comparison_sessions_workers_get_no_worktree(read_only, monkeypatch):
    from pcode import isolated_delegation

    monkeypatch.setattr(
        isolated_delegation,
        "load_preferences",
        lambda: {"worktree": "on", "worker_isolation": "on"},
    )
    assert not isolated_delegation.isolation_enabled()
    monkeypatch.setattr(sandbox, "READ_ONLY", False)
    assert isolated_delegation.isolation_enabled()
