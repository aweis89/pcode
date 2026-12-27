"""Secrets nobody told pcode about: found in the environment, hidden, and optionally withheld."""

import asyncio
import base64
import json
import time
import zlib
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from pydantic_ai.exceptions import ModelRetry

from pcode import inherited_secrets, profile_secrets
from pcode.agent import _job_shell, withheld_notice
from pcode.filesystem import refuse_placeholders
from pcode.host_mirror import _masked
from pcode.jobs import registry
from pcode.preferences import update_preferences
from pcode.session_secrets import STORE, Redactor, Secret, StreamRedactor

TOKEN = "fake0token1value2here"
DIFF = base64.urlsafe_b64encode(
    zlib.compress(json.dumps({"p": {}, "n": {"A_TOKEN": TOKEN}}).encode())
).decode()


@pytest.fixture(autouse=True)
def empty_store():
    STORE.clear()
    yield
    STORE.clear()


@pytest.mark.parametrize(
    ("name", "value", "hidden"),
    [
        ("ACME_TOKEN", TOKEN, TOKEN),
        ("EXA_API_KEY", "3f1c9b0a-1111-2222-3333-444455556666", None),
        ("AWS_SECRET_ACCESS_KEY", "/abc+DEF/ghi9jklMNOpqrSTUvwx", None),
        ("DB_PASSWORD", "kqzvhwpdxnrtyl", None),
        # A telling value, whatever the name.
        ("THING", "ghp_abcdefghijklmnop1234", None),
        # Only the password, so the host stays readable.
        ("DATABASE_URL", "postgres://app:hunter2hunter@db.example/x", "hunter2hunter"),
        ("REMOTE", "https://ghp_abcdefghijklmnop1234@github.com/x", "ghp_abcdefghijklmnop1234"),
    ],
)
def test_secret_looking_variables_are_found(name, value, hidden):
    assert inherited_secrets.find({name: value}) == {name: hidden or value}


@pytest.mark.parametrize(
    ("name", "value"),
    [
        ("PWD", "/tmp"),
        ("SSH_AUTH_SOCK", "/tmp/agent.123"),
        ("DB_PASSWORD", "postgres"),
        ("API_TOKEN", "change-me"),
        ("MAX_TOKENS", "200000"),
        ("TOKEN_COUNT", "123456789"),
        ("AUTH_URL", "https://login.example.com/start"),
        ("PATH", "/usr/bin:/bin"),
        ("EDITOR", "nvim"),
        ("TLS_KEY_FILE", "certs/server.key"),
        ("SSH_KEY_NAME", "id_ed25519"),
        ("DB_AUTH_USER", "aaron123"),
        ("S3_KEY_PREFIX", "builds/release-v2"),
        ("GIT_AUTH_HOST", "git.example.com:8443"),
        ("AUTH_MODE", "oauth2-proxy"),
        ("DIRENV_DIFF", DIFF),
    ],
)
def test_ordinary_variables_are_left_alone(name, value):
    assert inherited_secrets.find({name: value}) == {}


def test_settings_correct_wrong_guesses():
    preferences = {"mask_env": "DB_PASSWORD, PIN", "unmask_env": "SORT_KEY"}
    env = {"DB_PASSWORD": "postgres", "PIN": "1234", "SORT_KEY": "created2at3x"}
    assert inherited_secrets.find(env, preferences) == {"DB_PASSWORD": "postgres", "PIN": "1234"}


def test_observed_values_are_hidden_but_not_shared():
    inherited_secrets.observe({"ACME_TOKEN": TOKEN, "DB_PASSWORD": "postgres"})
    assert STORE.active and STORE.all() == []
    assert STORE.redact(f"x={TOKEN} postgres") == "x=[secret:ACME_TOKEN] postgres"
    with pytest.raises(ValueError, match="No secret"):
        STORE.command_values(["ACME_TOKEN"])


@pytest.mark.parametrize(
    "printed",
    [
        f"DIRENV_DIFF={DIFF}",
        f'declare -x DIRENV_DIFF="{DIFF}"',
        f"set -gx DIRENV_DIFF {DIFF}",
        json.dumps({"DIRENV_DIFF": DIFF}),
        json.dumps(json.dumps({"DIRENV_DIFF": DIFF})),
    ],
)
def test_direnvs_record_is_hidden_however_it_is_printed(tmp_path, printed):
    redactor = Redactor(())
    assert DIFF not in redactor.redact(printed) and "[secret:DIRENV_DIFF]" in redactor.redact(
        printed
    )
    for size in (1, 7, 40):
        stream = StreamRedactor(redactor)
        text = f"before\n{printed}\nafter"
        shown = "".join(stream.feed(text[i : i + size]) for i in range(0, len(text), size))
        assert shown + stream.finish() == redactor.redact(text)
    log = tmp_path / "log"
    log.write_text(printed)
    redactor.scrub_file(log)
    assert DIFF[8:] not in log.read_text() and log.stat().st_size == len(printed)
    # A mirror sends a log in pieces: an unfinished record waits for its end.
    assert DIFF[:12] not in _masked(printed[: printed.index(DIFF) + 30].encode()).decode()
    assert DIFF[8:] not in _masked(printed.encode() + b"\n").decode()


def test_prose_about_direnv_stays():
    text = "Hide DIRENV_DIFF because everything_it_holds_is_secret"
    assert Redactor(()).redact(text) == text


def test_scrubbing_goes_on_where_it_left_off(tmp_path):
    log = tmp_path / "log"
    redactor = Redactor([("ACME_TOKEN", TOKEN)])
    log.write_text(f"{TOKEN} " + TOKEN[:9])
    done = redactor.scrub_file(log)
    with log.open("a") as file:
        file.write(TOKEN[9:] + f" {TOKEN}")
    assert redactor.scrub_file(log, done) == log.stat().st_size
    assert TOKEN not in log.read_text()


def test_a_direnv_record_caught_half_written_is_hidden_whole(tmp_path):
    log = tmp_path / "log"
    redactor = Redactor(())
    blob = DIFF.rstrip("=") + "x" * 30_000
    log.write_text(f"DIRENV_DIFF={blob[:20_000]}")
    done = redactor.scrub_file(log)
    with log.open("a") as file:
        file.write(blob[20_000:] + "\nafter")
    done = redactor.scrub_file(log, done)
    assert done == log.stat().st_size
    assert "xxx" not in log.read_text() and log.read_text().endswith("\nafter")


def test_a_placeholder_is_not_written_over_the_real_value():
    inherited_secrets.observe({"ACME_TOKEN": TOKEN})
    with pytest.raises(ModelRetry, match="hidden from you"):
        refuse_placeholders("KEY=[secret:ACME_TOKEN]", f"KEY={TOKEN}")
    refuse_placeholders("see [secret:ACME_TOKEN]", "docs: [secret:ACME_TOKEN]")
    refuse_placeholders("see [secret:OTHER]", "")


def run_shell(shell, command, **options):
    tool = shell._make_toolset()
    ctx = SimpleNamespace(emit=AsyncMock(), tool_call_id="call", capabilities={})
    return asyncio.run(tool.shell(ctx, command, **options)), ctx


def test_dumping_the_environment_shows_no_values(monkeypatch, tmp_path):
    monkeypatch.setenv("ACME_TOKEN", TOKEN)
    monkeypatch.setenv("DIRENV_DIFF", DIFF)
    result, ctx = run_shell(_job_shell(tmp_path), "env; bash -c declare")
    assert "ACME_TOKEN=[secret:ACME_TOKEN]" in result
    streamed = "".join(str(call.args[0]) for call in ctx.emit.await_args_list)
    log = max(registry().jobs.values(), key=lambda job: job.started_at).output_path.read_text()
    for text in (result, streamed, log):
        assert TOKEN not in text and "DIRENV" not in text


def test_a_running_commands_log_is_cleaned_when_it_ends(monkeypatch, tmp_path):
    monkeypatch.setenv("ACME_TOKEN", TOKEN)
    job = registry().launch('echo "$ACME_TOKEN"', cwd=tmp_path)
    deadline = time.monotonic() + 15
    while job.running and time.monotonic() < deadline:
        registry().refresh()
        time.sleep(0.02)
    assert job.exit_code == 0 and TOKEN not in job.output_path.read_text()


def test_withheld_variables_reach_only_commands_that_name_them(monkeypatch, tmp_path):
    from pcode.antigravity import child_env

    monkeypatch.setenv("ACME_TOKEN", TOKEN)
    show = 'echo "len=${#ACME_TOKEN}"'
    assert "len=21" in run_shell(_job_shell(tmp_path), show)[0]
    assert withheld_notice() == [] and "ACME_TOKEN" in child_env()

    update_preferences({"inherited_secrets": "withhold"})
    shell = _job_shell(tmp_path)
    assert "len=0" in run_shell(shell, show)[0]
    assert "len=21" in run_shell(shell, show, secrets=["ACME_TOKEN"])[0]
    assert "ACME_TOKEN" in str(withheld_notice()[0].get_instructions())
    assert "ACME_TOKEN" not in child_env()
    # The user's own `!command` runs with this one.
    assert shell.env["ACME_TOKEN"] == TOKEN


def test_a_secret_the_user_shared_wins_over_an_inherited_one(monkeypatch, tmp_path):
    monkeypatch.setenv("ACME_TOKEN", TOKEN)
    STORE.put(Secret("ACME_TOKEN", "shared-on-purpose", commands=True))
    result, _ = run_shell(_job_shell(tmp_path), 'echo "${#ACME_TOKEN}"', secrets=["ACME_TOKEN"])
    assert result.startswith("17\n")


def test_only_secrets_can_be_asked_for(monkeypatch, tmp_path):
    monkeypatch.setenv("PLAIN", "x")
    assert run_shell(_job_shell(tmp_path), 'echo "$PLAIN"', secrets=["PLAIN"])[0].startswith("x\n")
    tool = _job_shell(tmp_path)._make_toolset()
    assert asyncio.run(tool.environment(tmp_path, ["PLAIN"]))[1] == {}


def test_provider_keys_cannot_be_asked_for(monkeypatch, tmp_path):
    monkeypatch.setenv("OPENAI_API_KEY", TOKEN)
    with pytest.raises(ModelRetry, match="No secret"):
        run_shell(_job_shell(tmp_path), "true", secrets=["OPENAI_API_KEY"])
    assert "OPENAI_API_KEY" not in profile_secrets.command_env()


def test_commands_run_in_the_directory_asked_for(tmp_path):
    (tmp_path / "sub").mkdir()
    shell = _job_shell(tmp_path)
    assert run_shell(shell, "pwd", cwd="sub")[0].splitlines()[0].endswith("/sub")
    with pytest.raises(ModelRetry, match="does not exist"):
        run_shell(shell, "pwd", cwd="missing")
