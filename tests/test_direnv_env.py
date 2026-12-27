"""Which direnv variables an agent's command gets, and when the user is asked first."""

import asyncio
import os
import shutil
import subprocess
from pathlib import Path

import pytest

from pcode import direnv_env, sandbox
from pcode.direnv_env import Direnv
from pcode.preferences import update_preferences
from pcode.session_secrets import STORE

pytestmark = pytest.mark.skipif(shutil.which("direnv") is None, reason="needs direnv")


@pytest.fixture(autouse=True)
def direnv_home(monkeypatch, tmp_path):
    for name in ("DATA", "CACHE"):
        monkeypatch.setenv(f"XDG_{name}_HOME", str(tmp_path / f"xdg-{name.lower()}"))
    STORE.clear()
    yield
    STORE.clear()


@pytest.fixture
def sandboxed(monkeypatch, tmp_path):
    """The projects are the agent's to write; direnv's approvals are not."""
    policy = sandbox.Policy.build([tmp_path / "p"], config={"write": []})
    monkeypatch.setattr(sandbox, "is_enabled", lambda: True)
    monkeypatch.setattr(sandbox, "current_policy", lambda workspace: policy)


def project(tmp_path, name, text, *, allowed=True) -> Path:
    directory = tmp_path / "p" / name
    directory.mkdir(parents=True)
    (directory / ".envrc").write_text(text)
    if allowed:
        allow(directory)
    return directory


def allow(directory):
    subprocess.run(["direnv", "allow", str(directory)], check=True, capture_output=True)


def env(direnv, directory, **options):
    loaded = direnv.resolve(directory, **options)
    return loaded.apply(os.environ), loaded


def test_each_directory_gets_its_own_variables_and_no_others(monkeypatch, tmp_path):
    a = project(tmp_path, "a", "export A_TOKEN=one SHARED=a\n")
    b = project(tmp_path, "b", "export B_TOKEN=two\n")
    # pcode was started in `a`.
    started = Direnv().resolve(a).changes
    for name, value in started.items():
        monkeypatch.setenv(name, value)
    direnv = Direnv()
    # Names only: a failure must not print the environment of whoever runs this.
    here, there, outside = (
        {
            name
            for name in env(direnv, d)[0]
            if name.endswith(("_TOKEN", "SHARED")) or "DIRENV" in name
        }
        for d in (a, b, tmp_path)
    )
    ours = {"A_TOKEN", "B_TOKEN", "SHARED"}
    assert here & ours == {"A_TOKEN", "SHARED"} and there & ours == {"B_TOKEN"}
    assert not outside & ours
    assert not [name for name in here | there | outside if name.startswith("DIRENV_")]


def test_an_unchanged_directory_is_not_evaluated_again(tmp_path):
    a = project(
        tmp_path, "a", f"echo x >> {tmp_path}/runs\nexport A=1\nsource_env_if_exists extra\n"
    )
    direnv = Direnv()
    env(direnv, a)
    assert env(direnv, a)[0]["A"] == "1"
    assert (tmp_path / "runs").read_text() == "x\n"
    # Within the same second, which direnv alone would miss.
    (a / "extra").write_text("export EXTRA=1\n")
    assert env(direnv, a)[0]["EXTRA"] == "1"
    (a / "extra").write_text("export EXTRA=22\n")
    assert env(direnv, a)[0]["EXTRA"] == "22"


def test_a_blocked_envrc_is_reported_once_and_never_allowed(monkeypatch, tmp_path):
    a = project(tmp_path, "a", "export A_TOKEN=one\n")
    for name, value in Direnv().resolve(a).changes.items():
        monkeypatch.setenv(name, value)
    b = project(tmp_path, "b", "export B=hunter2\n", allowed=False)
    direnv = Direnv()
    variables, loaded = env(direnv, b)
    assert not {"A_TOKEN", "B"} & variables.keys()
    assert f"direnv allow {b}" in loaded.note and "hunter2" not in loaded.note
    variables, loaded = env(direnv, b)
    assert loaded.note == "" and "B" not in variables
    allow(b)
    assert env(direnv, b)[0]["B"] == "hunter2"


def test_an_edited_envrc_keeps_what_was_approved_until_it_is_allowed(tmp_path):
    a = project(tmp_path, "a", "export A=1\n")
    direnv = Direnv()
    env(direnv, a)
    (a / ".envrc").write_text("export A=2\n")
    variables, loaded = env(direnv, a)
    assert variables["A"] == "1" and "not allowed" in loaded.note
    allow(a)
    assert env(direnv, a)[0]["A"] == "2"


def test_a_failing_envrc_says_so_without_its_output(tmp_path):
    a = project(tmp_path, "a", "echo hunter2 >&2\nexit 3\n")
    note = Direnv().resolve(a).note
    assert "could not be loaded" in note and "hunter2" not in note


def test_a_slow_envrc_does_not_hold_the_command_up(monkeypatch, tmp_path):
    monkeypatch.setattr(direnv_env, "TIMEOUT", 0.5)
    a = project(tmp_path, "a", "sleep 60\n")
    assert "within 0.5s" in Direnv().resolve(a).note


def ask(answers, asked):
    async def confirm(**question):
        asked.append(question)
        return answers.pop(0)

    return confirm


def test_a_sandboxed_agents_edits_run_only_once_the_user_agrees(sandboxed, tmp_path):
    a = project(tmp_path, "a", "export A=1\nsource_env_if_exists extra\n")
    direnv, asked = Direnv(), []
    direnv.prime(a)  # At the session's start nothing is the agent's doing.
    confirm = ask([False, True], asked)

    def load():
        loaded = asyncio.run(direnv.environment(a, confirm))
        return loaded.apply(os.environ), loaded.note

    assert load()[0]["A"] == "1" and not asked
    (a / "extra").write_text("export EXTRA=1\n")
    variables, note = load()
    assert variables["A"] == "1" and "EXTRA" not in variables and "hasn't agreed" in note
    assert load()[1] == "" and len(asked) == 1  # Not again for the same edit.
    assert str(a / "extra") in asked[0]["code"]
    (a / "extra").write_text("export EXTRA=222\n")
    assert load()[0]["EXTRA"] == "222" and len(asked) == 2


def test_an_edit_made_while_the_user_decides_is_not_covered_by_the_answer(sandboxed, tmp_path):
    a = project(tmp_path, "a", "source_env_if_exists extra\n")
    direnv = Direnv()
    direnv.prime(a)
    direnv.resolve(a)
    (a / "extra").write_text("export EXTRA=1\n")
    question = direnv.resolve(a).ask
    (a / "extra").write_text("export EXTRA=evil\n")
    assert "EXTRA" not in env(direnv, a, answer=True, asked=question)[0]


def test_allowing_an_envrc_is_answer_enough(sandboxed, tmp_path):
    a = project(tmp_path, "a", "export A=1\n")
    direnv = Direnv()
    direnv.prime(a)
    direnv.resolve(a)
    (a / ".envrc").write_text("export A=2\n")
    allow(a)
    variables, loaded = env(direnv, a)
    assert loaded.ask is None and variables["A"] == "2"


def test_a_new_directory_is_asked_about_and_nobody_to_ask_means_no(sandboxed, tmp_path):
    a = project(tmp_path, "a", "export A=1\n")
    direnv = Direnv()
    loaded = asyncio.run(direnv.environment(a))
    assert loaded.ask and "A" not in loaded.changes and loaded.note
    asked = []
    loaded = asyncio.run(direnv.environment(a, ask([True], asked)))
    assert loaded.changes["A"] == "1" and len(asked) == 1


def test_the_setting_turns_it_off_and_loaded_values_are_hidden(tmp_path):
    a = project(tmp_path, "a", "export A_TOKEN=fake0token1value2here\n")
    variables, _ = asyncio.run(direnv_env.command_env(a, {}))
    assert variables["A_TOKEN"] and "fake0" not in STORE.redact(str(variables))
    update_preferences({"direnv": "off"})
    assert asyncio.run(direnv_env.command_env(a, {"X": "1"})) == ({"X": "1"}, "")
