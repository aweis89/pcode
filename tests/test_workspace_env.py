"""A host spawned for a workspace gets that workspace's direnv, not its spawner's."""

import os
from pathlib import Path

from pcode.remote import workspace_env


def fake_direnv(bin_dir: Path, body: str) -> None:
    bin_dir.mkdir()
    script = bin_dir / "direnv"
    script.write_text("#!/bin/sh\n" + body)
    script.chmod(0o755)


def env_for(bin_dir: Path, **extra: str) -> dict[str, str]:
    return {"PATH": f"{bin_dir}{os.pathsep}/usr/bin:/bin", "SPAWNER_TOKEN": "theirs", **extra}


def test_a_workspace_envrc_is_loaded_through_direnv_exec(tmp_path):
    bin_dir = tmp_path / "bin"
    # `direnv exec DIR CMD...`: drop the spawner's variable, add the workspace's.
    fake_direnv(bin_dir, 'shift 2; unset SPAWNER_TOKEN; WORKSPACE_KEY=ours exec "$@"\n')
    workspace = tmp_path / "project" / "sub"
    workspace.mkdir(parents=True)
    (tmp_path / "project" / ".envrc").write_text("export WORKSPACE_KEY=ours\n")

    env = workspace_env(workspace, env_for(bin_dir))

    assert env is not None
    assert env["WORKSPACE_KEY"] == "ours"
    assert "SPAWNER_TOKEN" not in env


def test_inherit_when_no_envrc_applies_and_none_is_loaded(tmp_path):
    bin_dir = tmp_path / "bin"
    fake_direnv(bin_dir, "echo should not run >&2; exit 3\n")
    workspace = tmp_path / "plain"
    workspace.mkdir()

    assert workspace_env(workspace, env_for(bin_dir)) is None


def test_a_spawners_loaded_direnv_is_unloaded_even_without_an_envrc(tmp_path):
    bin_dir = tmp_path / "bin"
    fake_direnv(bin_dir, 'shift 2; unset SPAWNER_TOKEN DIRENV_DIR; exec "$@"\n')
    workspace = tmp_path / "plain"
    workspace.mkdir()

    env = workspace_env(workspace, env_for(bin_dir, DIRENV_DIR="-/elsewhere"))

    assert env is not None and "SPAWNER_TOKEN" not in env


def test_inherit_when_direnv_is_missing_or_fails(tmp_path):
    workspace = tmp_path / "project"
    workspace.mkdir()
    (workspace / ".envrc").write_text("export X=1\n")
    assert workspace_env(workspace, {"PATH": str(tmp_path / "empty")}) is None

    bin_dir = tmp_path / "bin"
    fake_direnv(bin_dir, "echo '.envrc is blocked' >&2; exit 1\n")
    assert workspace_env(workspace, env_for(bin_dir)) is None
