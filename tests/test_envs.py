"""Remote environments: providers, configuration, logins, and the bootstrap end to end."""

import asyncio
import base64
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import pytest

from pcode.envs import agent, auth, bootstrap, registry
from pcode.envs.base import EnvError, EnvStatus
from pcode.envs.gce import GceProvider, snapshot_name
from pcode.envs.local import LocalProvider
from pcode.envs.ssh import SshProvider

# Runs this checkout's pcode in a `local` environment without installing it there.
PCODE = [sys.executable, "-c", "import sys; from pcode.cli import main; main()"]


@pytest.fixture
def config_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("PCODE_CONFIG_DIR", str(tmp_path / "config"))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    return tmp_path / "config"


@pytest.fixture
def short_home():
    # A host's socket lives under the environment's home; macOS caps socket paths.
    directory = Path(tempfile.mkdtemp(prefix="pce-", dir="/tmp"))
    yield directory
    shutil.rmtree(directory, ignore_errors=True)


def git(directory: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(directory), *args], check=True, capture_output=True, text=True
    ).stdout.strip()


@pytest.fixture
def repo(tmp_path):
    path = tmp_path / "project"
    path.mkdir()
    git(path, "init", "-q", "-b", "main")
    git(path, "config", "user.email", "dev@example.com")
    git(path, "config", "user.name", "Dev")
    (path / "app.py").write_text("print('one')\n")
    git(path, "add", "app.py")
    git(path, "commit", "-qm", "one")
    return path


# Configuration


def test_environments_are_saved_privately_with_typed_settings(config_dir):
    port = registry.parse_setting(SshProvider, "port", "2222")
    env = registry.add("box", "ssh", {"host": "me@box", "port": port})
    assert registry.names() == ["box"]
    assert (config_dir / "envs.json").stat().st_mode & 0o777 == 0o600
    loaded = registry.load("box")
    assert isinstance(loaded, SshProvider) and loaded.config == env.config
    loaded.state["seen"] = True
    registry.save(loaded)
    assert registry.load("box").state == {"seen": True}
    assert registry.parse_setting(GceProvider, "spot", "yes") is True
    assert registry.parse_setting(GceProvider, "auth", "openai, anthropic") == [
        "openai",
        "anthropic",
    ]
    with pytest.raises(EnvError, match="no setting"):
        registry.parse_setting(SshProvider, "zone", "x")
    with pytest.raises(EnvError, match="needs: host"):
        registry.add("other", "ssh", {})
    with pytest.raises(EnvError, match="lowercase"):
        registry.add("Bad Name", "ssh", {"host": "x"})
    registry.remove("box")
    assert registry.names() == []


def test_an_unknown_kind_names_the_known_ones(config_dir):
    with pytest.raises(EnvError, match="gce, local, ssh"):
        registry.provider_class("nope")


# Transports


def test_ssh_runs_one_quoted_command_over_a_shared_connection():
    env = SshProvider("box", {"host": "me@box", "port": 2222, "ssh_options": ["ForwardAgent=yes"]})
    argv = env.command(["git", "-C", "a b", "status"])
    assert argv[:2] == ["ssh", "-T"] and "BatchMode=yes" in argv
    assert any(option.startswith("ControlPath=") for option in argv)
    assert argv[argv.index("-p") + 1] == "2222" and "ForwardAgent=yes" in argv
    assert argv[-3:] == ["me@box", "--", "git -C 'a b' status"]
    assert env.command(["sh"], tty=True)[1] == "-t"


def test_gce_connects_over_an_iap_tunnel_as_the_user_gcloud_set_up():
    env = GceProvider(
        "dev",
        {"project": "p1", "zone": "europe-west4-b"},
        {"ssh_user": "me_example_com", "instance_id": "123"},
    )
    argv = env.command(["true"])
    assert "me_example_com@pcode-dev" in argv
    proxy = next(option for option in argv if option.startswith("ProxyCommand="))
    assert "start-iap-tunnel pcode-dev 22" in proxy and "--project=p1" in proxy
    assert "--zone=europe-west4-b" in proxy and "HostKeyAlias=compute.123" in argv
    assert env.region == "europe-west4"


def test_gce_creates_a_vm_without_a_public_ip_and_optionally_spot(tmp_path):
    env = GceProvider("dev", {"project": "p1", "spot": True})
    args = env.create_args(tmp_path / "startup.sh")
    assert "--no-address" in args and "--tags=pcode-env" in args
    assert "--provisioning-model=SPOT" in args and "--instance-termination-action=STOP" in args
    assert "--image-family=debian-12" in args
    restored = GceProvider("dev", {"project": "p1", "source_snapshot": "snap", "iap": False})
    args = restored.create_args(tmp_path / "startup.sh")
    assert "--source-snapshot=snap" in args and "--no-address" not in args
    assert not any(arg.startswith("--image-family") for arg in args)


def test_gce_lifecycle_goes_through_gcloud(monkeypatch):
    calls = []

    async def fake(argv, **kwargs):
        calls.append(argv)
        if "describe" in argv:
            out = {"status": "TERMINATED", "id": "42"}
            return subprocess.CompletedProcess(argv, 0, json.dumps(out).encode(), b"")
        return subprocess.CompletedProcess(argv, 0, b"", b"")

    monkeypatch.setattr("pcode.envs.gce.run_local", fake)
    env = GceProvider("dev", {"project": "p1"})

    async def run():
        assert await env.status() == EnvStatus.STOPPED
        await env.start()
        name = await env.snapshot("before upgrade")
        await env.stop()
        await env.destroy()
        return name

    name = asyncio.run(run())
    assert name == "pcode-dev-before-upgrade"
    verbs = [argv[3] for argv in calls if argv[1] in ("compute",)]
    assert verbs == ["describe", "describe", "start", "describe", "snapshot", "stop", "delete"]
    assert all("--project=p1" in argv for argv in calls)
    assert env.state.get("instance_id") is None  # Forgotten with the VM.


def test_gce_reports_a_missing_vm(monkeypatch):
    async def fake(argv, **kwargs):
        error = b"ERROR: (gcloud.compute.instances.describe) Could not fetch: was not found"
        return subprocess.CompletedProcess(argv, 1, b"", error)

    monkeypatch.setattr("pcode.envs.gce.run_local", fake)
    assert asyncio.run(GceProvider("dev", {"project": "p"}).status()) == EnvStatus.MISSING


def test_snapshot_names_are_valid_for_compute_engine():
    assert snapshot_name("dev", "Before: Upgrade!") == "pcode-dev-before-upgrade"
    assert len(snapshot_name("dev", "x" * 100)) <= 63


# Logins


def test_only_the_asked_for_providers_logins_are_collected(tmp_path, monkeypatch):
    environ = {"ANTHROPIC_API_KEY": "sk-a", "OPENAI_API_KEY": "sk-o", "HOME": "/x"}
    monkeypatch.setenv("PCODE_CODEX_CREDENTIALS_FILE", str(tmp_path / "codex.json"))
    (tmp_path / "codex.json").write_text("{}")
    names = auth.wanted("anthropic:claude-opus", ["openai-codex", "anthropic", "claude"])
    assert names == ["anthropic", "openai-codex", "claude"]
    bundle = auth.collect(names, environ)
    assert bundle.env == {"ANTHROPIC_API_KEY": "sk-a"}  # Not OpenAI's: not asked for.
    assert not bundle.files
    assert bundle.sent == ["anthropic"]
    assert any("pcode env login ENV claude" in note for note in bundle.notes)
    assert auth.collect(["openai"], {}).notes[0].startswith("openai: none of")


def test_installed_logins_stay_private_and_inside_home(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    data = base64.b64encode(b"secret").decode()
    assert agent.install_auth({"env": {"K": "v"}, "files": {".codex/auth.json": data}}) == 0
    target = tmp_path / ".codex" / "auth.json"
    assert target.read_bytes() == b"secret" and target.stat().st_mode & 0o777 == 0o600
    assert agent.load_auth_env() == {"K": "v"}
    assert agent.install_auth({"files": {"../escape": data}}) == 1
    assert not (tmp_path.parent / "escape").exists()


# Idle stop


class Entry:
    def __init__(self, **fields):
        self.id = "h1"
        self.state, self.attached, self.waiting_for_user, self.held = "idle", 0, False, ""
        self.__dict__.update(fields)


def test_a_machine_is_idle_only_with_nothing_working_attached_or_logged_in():
    assert agent.busy_reason([Entry()], 0) == ""
    assert agent.busy_reason([], 0) == ""
    assert "working" in agent.busy_reason([Entry(state="working")], 0)
    assert "attached" in agent.busy_reason([Entry(attached=1)], 0)
    assert "waiting" in agent.busy_reason([Entry(waiting_for_user=True)], 0)
    assert "held" in agent.busy_reason([Entry(held="2 jobs running")], 0)
    assert "login" in agent.busy_reason([Entry()], 1)
    # A push or an install over ssh, or a job whose host is gone, counts as work.
    assert "ssh session" in agent.busy_reason([], 0, sessions=1)
    assert "job" in agent.busy_reason([], 0, jobs=2)


# Bootstrap


def test_the_installed_source_is_keyed_by_its_content_and_extras():
    root = bootstrap.source_root()
    names = [name for name, _ in bootstrap.source_files(root)]
    assert "uv.lock" in names and "src/pcode/cli.py" in names
    assert not any("__pycache__" in name or "/assets/" in name for name in names)
    first, archive = bootstrap.source_archive(root, ["claude"])
    assert bootstrap.source_archive(root, ["claude"])[0] == first
    assert bootstrap.source_archive(root, [])[0] != first
    assert archive[:2] == b"\x1f\x8b"


def test_a_push_carries_uncommitted_work_and_never_overwrites_work_done_there(
    repo, short_home, config_dir
):
    env = LocalProvider("t", {"path": str(short_home)})
    remote_home = short_home

    async def run():
        remote = await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        checkout = remote_home / remote
        assert (checkout / "app.py").read_text() == "print('one')\n"
        assert git(checkout, "rev-parse", "--abbrev-ref", "HEAD") == "main"
        # Uncommitted and untracked work goes too, and a second push of it is not refused.
        (repo / "app.py").write_text("print('two')\n")
        (repo / "notes.txt").write_text("todo\n")
        await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        assert (checkout / "app.py").read_text() == "print('two')\n"
        assert (checkout / "notes.txt").read_text() == "todo\n"
        await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        # An untracked file edited there, or made there under a name pushed now, blocks too.
        (checkout / "notes.txt").write_text("edited there\n")
        with pytest.raises(EnvError, match="overwrite files changed.*notes.txt"):
            await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        (checkout / "notes.txt").write_text("todo\n")
        (checkout / "draft.txt").write_text("theirs\n")
        (repo / "draft.txt").write_text("mine\n")
        with pytest.raises(EnvError, match="draft.txt"):
            await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        (repo / "draft.txt").unlink()
        await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        assert (checkout / "draft.txt").read_text() == "theirs\n"  # Never deleted.
        # A commit made there blocks a push until it is pulled back.
        git(checkout, "checkout", "-q", "--", "app.py")
        (checkout / "remote.py").write_text("x = 1\n")
        git(checkout, "add", "remote.py")
        git(checkout, "-c", "user.name=R", "-c", "user.email=r@x", "commit", "-qm", "there")
        with pytest.raises(EnvError, match="commits this one lacks"):
            await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        refs = await bootstrap.pull_workspace(env, repo, progress=lambda _: None)
        assert refs == ["pcode-env/t/main"]
        assert git(repo, "log", "-1", "--format=%s", "pcode-env/t/main") == "there"
        git(repo, "checkout", "-q", "--", "app.py")
        (repo / "notes.txt").unlink()
        git(repo, "merge", "-q", "--ff-only", "pcode-env/t/main")
        await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        # An edit made there to a tracked file blocks too.
        (checkout / "app.py").write_text("print('edited there')\n")
        with pytest.raises(EnvError, match="uncommitted changes"):
            await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        await bootstrap.push_workspace(env, repo, force=True, progress=lambda _: None)
        assert (checkout / "app.py").read_text() == "print('one')\n"

    asyncio.run(run())


@pytest.mark.parametrize("arrives", [True, False])
def test_a_chatgpt_login_made_here_ends_up_there(short_home, config_dir, monkeypatch, arrives):
    from pcode import codex_login
    from pcode.envs.cli import login_chatgpt

    login = codex_login.Credentials(
        client_id="client",
        subject="subject",
        access_token="access",
        refresh_token="refresh",
        id_token="id",
        scopes=["chatgpt.tokens.use.direct"],
        expires_at=9999999999,
        ext_agent_host_id="here",
    )

    async def signed_in(**_):
        return login

    revoked = []
    monkeypatch.setattr(codex_login, "login_for_transfer", signed_in)
    monkeypatch.setattr("pcode.chatgpt_oauth.revoke", lambda *args: revoked.append(args) or True)
    there = short_home / auth.REMOTE_CONFIG / "chatgpt-credentials.json"
    if not arrives:
        there.parent.mkdir(parents=True)
        (there.parent / "chatgpt-host.json").write_text("damaged")
    env = LocalProvider("t", {"path": str(short_home), "pcode_command": PCODE})
    if arrives:
        assert asyncio.run(login_chatgpt(env)) == 0
        saved = json.loads(there.read_text())
        assert saved["refresh_token"] == "refresh"
        assert saved["ext_agent_host_id"].startswith("urn:uuid:")
        assert there.stat().st_mode & 0o777 == 0o600
        assert not revoked
    else:
        with pytest.raises(EnvError) as raised:
            asyncio.run(login_chatgpt(env))
        assert "access" not in str(raised.value) and not there.exists()
        assert revoked == [("client", "refresh")]
    assert not codex_login.have_credentials()


def test_a_session_starts_in_an_environment_and_attaches_over_the_bridge(
    repo, short_home, config_dir, monkeypatch
):
    """The whole path on one machine: push, logins, spawn, bridge, attach, mirror."""
    from test_session_host import View

    from pcode.remote import HostLaunch
    from pcode.ui import Activity

    monkeypatch.setenv("ANTHROPIC_API_KEY", "sk-test")
    # A spare host would wait there for 12 hours to speed up the next session.
    monkeypatch.setenv("PCODE_SPARE_HOST", "0")
    env = LocalProvider("t", {"path": str(short_home), "pcode_command": PCODE})

    async def run():
        pcode = await bootstrap.ensure_pcode(env)
        assert pcode == PCODE
        remote = await bootstrap.push_workspace(env, repo, progress=lambda _: None)
        bundle = auth.collect(["anthropic"])
        await bootstrap.push_auth(env, pcode, bundle)
        assert json.loads((short_home / ".pcode-env" / "auth.json").read_text()) == {
            "ANTHROPIC_API_KEY": "sk-test"
        }
        host = await bootstrap.spawn_host(env, pcode, remote, worktree=False)
        assert host.socket.startswith(str(short_home))
        # It holds the code and logins, and a shared machine has other users.
        assert (short_home / ".pcode-env").stat().st_mode & 0o077 == 0

        async def opener():
            reader, writer, process = await bootstrap.open_channel(env, pcode, host.socket)
            processes.append(process)
            return reader, writer

        processes = []
        launch = HostLaunch(host.id, opener=opener, where="in t")
        terminal, welcome = await launch.connect(View(), Activity())
        try:
            await terminal.start(welcome)
            assert welcome["id"] == host.id
            assert terminal.mirror is not None and terminal.workspace.name == Path(remote).name
            assert terminal.workspace.is_relative_to(short_home.resolve())
        finally:
            terminal.runtime.stop()
            await terminal.detach()
        await asyncio.wait_for(processes[0].wait(), 30)
        # The host went away with its socket.
        for _ in range(300):
            if not Path(host.socket).exists():
                break
            await asyncio.sleep(0.1)
        assert not Path(host.socket).exists()

    asyncio.run(asyncio.wait_for(run(), 120))


def test_the_cli_configures_and_lists_environments(config_dir, short_home, capsys):
    from pcode.envs.cli import main

    assert main(["add", "t", "local", f"path={short_home}"]) == 0
    assert main(["list"]) == 0
    assert "t  local   running" in capsys.readouterr().out
    assert main(["set", "t", "auth=openai,anthropic"]) == 0
    assert registry.load("t").config["auth"] == ["openai", "anthropic"]
    assert main(["destroy", "t"]) == 1
    assert "--yes" in capsys.readouterr().err
    assert main(["kinds"]) == 0
    out = capsys.readouterr().out
    assert "gce:" in out and "idle_stop_minutes" in out and "ssh:" in out
    assert main(["remove", "t"]) == 0
    assert os.path.isdir(short_home)


def test_a_command_given_to_env_ssh_is_a_shell_line_as_with_ssh(config_dir, short_home, capfd):
    from pcode.envs.cli import main

    assert main(["add", "t", "local", f"path={short_home}"]) == 0
    capfd.readouterr()
    assert main(["ssh", "t", "echo one; echo two | tr a-z A-Z"]) == 0
    assert main(["ssh", "t", "echo", "three"]) == 0
    assert capfd.readouterr().out.split() == ["one", "TWO", "three"]


def test_a_message_cut_off_by_a_dropped_link_reads_as_the_peer_going():
    from pcode.host_protocol import read_message

    async def read(data: bytes):
        reader = asyncio.StreamReader()
        reader.feed_data(data)
        reader.feed_eof()
        return await read_message(reader)

    assert asyncio.run(read(b'{"method": "mirr')) is None
    assert asyncio.run(read(b'{"a": 1}\n')) == {"a": 1}
    with pytest.raises(ValueError):
        asyncio.run(read(b"nonsense\n"))


def test_saving_state_never_reverts_settings_changed_meanwhile(config_dir):
    registry.add("box", "ssh", {"host": "me@box"})
    long_running = registry.load("box")  # An attach, started before the change.
    changed = registry.load("box")
    changed.config["port"] = 2222
    registry.save(changed, config=True)
    long_running.state["seen"] = 1
    registry.save(long_running)
    assert registry.load("box").config == {"host": "me@box", "port": 2222}
    assert registry.load("box").state == {"seen": 1}


def test_commands_never_start_the_shared_connection_themselves():
    """A master a command started would hold that command's output pipe open for minutes."""
    argv = SshProvider("box", {"host": "me@box"}).command(["true"])
    assert "ControlMaster=no" in argv
    # Asking whether it is up must not be as a master: ssh then logs in instead of asking,
    # so every command took a connection of its own and left a session open there.
    check = SshProvider("box", {"host": "me@box"}).check_command()
    assert "ControlMaster=no" in check and check[-3:] == ["-O", "check", "me@box"]
    with pytest.raises(EnvError, match="not an ssh destination"):
        SshProvider("box", {"host": "-oProxyCommand=x"}).command(["true"])


def test_a_token_in_the_origin_url_stays_here():
    assert (
        bootstrap._without_credentials("https://me:ghp_x@github.com/o/r.git")
        == "https://github.com/o/r.git"
    )
    assert bootstrap._without_credentials("git@github.com:o/r.git") == "git@github.com:o/r.git"


def test_gce_names_its_network_resources_per_network():
    from pcode.envs.gce import network_names

    assert network_names("default") == (
        "pcode-iap-ssh-default",
        "pcode-router-default",
        "pcode-nat-default",
    )
    assert network_names("other")[0] != network_names("default")[0]


def test_gce_runs_every_gcloud_call_as_its_configuration(monkeypatch):
    """Without it a work account (gcloud's active one) would create or start the VM."""
    calls = []

    async def fake(argv, **kwargs):
        calls.append(argv)
        return subprocess.CompletedProcess(argv, 0, b"personal-project\n", b"")

    monkeypatch.setattr("pcode.envs.gce.run_local", fake)
    config = asyncio.run(GceProvider.complete_config({"configuration": "personal"}))
    assert config["project"] == "personal-project"
    env = GceProvider("dev", config, {"ssh_user": "me"})
    asyncio.run(env.stop())
    assert all("--configuration=personal" in argv for argv in calls)
    proxy = next(o for o in env.command(["true"]) if o.startswith("ProxyCommand="))
    assert proxy.endswith(" --configuration=personal")
    assert not GceProvider("dev", {"project": "p1"}).gcloud_flags
