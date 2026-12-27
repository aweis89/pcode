"""Sharing a secret with the agent: the store, redaction, the prompt, commands and HTTP."""

import asyncio
import base64
import json
import os
import time
from contextlib import suppress
from types import SimpleNamespace
from urllib.parse import quote

import httpx2
import pytest
from pydantic_ai import Agent, ModelRetry
from pydantic_ai.exceptions import ToolFailed
from pydantic_ai.messages import (
    ModelRequest,
    ModelResponse,
    TextPart,
    ThinkingPart,
    ToolCallPart,
    ToolReturn,
    ToolReturnPart,
    UserPromptPart,
)
from pydantic_ai.models.function import DeltaToolCall, FunctionModel

from pcode import profile_secrets, profiles, remote_profile, secret_http, session_secrets
from pcode.agent import create_coder
from pcode.host_mirror import MirrorSink, MirrorSource
from pcode.jobs import registry
from pcode.live import AgentRuntime
from pcode.runtime import CommandOutput
from pcode.secret_redaction import SecretRedaction, redact_messages, redact_value
from pcode.secret_sharing import SecretUnavailable, share
from pcode.session_secrets import STORE, Redactor, Secret, StreamRedactor, clean_value
from pcode.sessions import SavedSession

VALUE = "s3cr3t/Value+with=odd&chars"
PEM = "-----BEGIN KEY-----\nMIIEvQIBADANBgkqhkiG9w0B\nAQEFAASCBKcwggSjAgEAAoIB\n-----END KEY-----\n"


@pytest.fixture(autouse=True)
def empty_store():
    STORE.clear()
    yield
    STORE.clear()


def hold(name="API_KEY", value=VALUE, *, commands=True, hosts=()):
    STORE.put(Secret(name, value, commands=commands, hosts=frozenset(hosts)))


@pytest.mark.parametrize(
    "printed",
    [
        VALUE,
        quote(VALUE, safe=""),
        json.dumps({"k": VALUE}),
        VALUE.encode().hex(),
        base64.b64encode(VALUE.encode()).decode(),
        base64.b64encode(f"u:{VALUE}".encode()).decode(),
        base64.b64encode(f"me:{VALUE}:x".encode()).decode(),
        base64.urlsafe_b64encode(f"abc{VALUE}".encode()).decode(),
    ],
)
def test_a_value_is_hidden_in_its_common_spellings(printed):
    hold()
    text = STORE.redact(f"before {printed} after")
    assert "[secret:API_KEY]" in text
    assert text.startswith("before ") and text.endswith(" after")
    assert VALUE not in text and printed not in text


def test_one_line_of_a_multi_line_key_is_hidden():
    hold(value=PEM)
    assert "MIIEvQ" not in STORE.redact("grep: MIIEvQIBADANBgkqhkiG9w0B")
    assert STORE.redact("-----END KEY-----") == "-----END KEY-----"


def test_replaced_and_forgotten_values_stay_hidden():
    hold(value="first-value-1")
    hold(value="second-value-2")
    STORE.forget("API_KEY")
    assert STORE.redact("first-value-1 second-value-2") == "[secret:API_KEY] [secret:API_KEY]"


def test_short_values_are_refused_and_line_ends_normalised():
    with pytest.raises(ValueError, match="shorter"):
        clean_value(" abc ")
    assert clean_value(" token-value\n") == "token-value"
    assert clean_value("line one\r\nline two") == "line one\nline two\n"


@pytest.mark.parametrize("size", [1, 3, 7, 100])
def test_a_value_split_across_live_chunks_never_shows(size):
    stream = StreamRedactor(Redactor([("API_KEY", VALUE)]))
    text = f"start {VALUE} middle s3c end"
    pieces = [stream.feed(text[i : i + size]) for i in range(0, len(text), size)]
    assert "".join([*pieces, stream.finish()]) == "start [secret:API_KEY] middle s3c end"


def test_an_unfinished_value_is_not_shown_when_the_stream_ends():
    stream = StreamRedactor(Redactor([("API_KEY", VALUE)]))
    assert stream.feed("x " + VALUE[:12]) + stream.finish() == "x [secret]"


def test_one_value_starting_another_is_not_shown_in_part():
    longer = VALUE + "-and-longer"
    stream = StreamRedactor(Redactor([("A", VALUE), ("B", longer)]))
    assert stream.feed(VALUE) + stream.feed("-and-longer!") == "[secret:B]!"
    cut = StreamRedactor(Redactor([("A", VALUE)]), cut=True)
    assert cut.feed(VALUE[8:] + " rest") + cut.finish() == "[secret] rest"


def test_a_value_cut_by_the_start_of_a_tail_is_hidden():
    hold()
    assert STORE.redact(VALUE[8:] + " rest", cut=True) == "[secret] rest"


def test_scrubbing_a_file_keeps_its_size(tmp_path):
    log = tmp_path / "log"
    log.write_text(f"a {VALUE} b\n{VALUE}\n")
    size = log.stat().st_size
    redactor = Redactor([("API_KEY", VALUE)])
    redactor.scrub_file(log)
    assert log.stat().st_size == size
    assert VALUE not in log.read_text()
    assert redactor.redact(log.read_text()) == "a [secret:API_KEY] b\n[secret:API_KEY]\n"
    (tmp_path / "empty").touch()
    redactor.scrub_file(tmp_path / "empty")


def test_a_value_shorter_than_its_label_still_reads_as_a_secret(tmp_path):
    log = tmp_path / "log"
    log.write_text("key abcdefgh1 end")
    redactor = Redactor([("A_RATHER_LONG_NAME", "abcdefgh1")])
    redactor.scrub_file(log)
    assert log.read_text() == "key [secret*] end"
    assert redactor.redact(log.read_text()) == "key [secret] end"


def test_structured_results_are_redacted_and_clean_ones_untouched():
    hold()
    clean = {"a": ["b", ("c", 1)], "d": None}
    assert redact_value(clean) is clean
    dirty = ToolReturn(return_value={"out": [VALUE]}, content=VALUE)
    done = redact_value(dirty)
    assert done.return_value == {"out": ["[secret:API_KEY]"]}
    assert done.content == "[secret:API_KEY]"


def test_outgoing_history_is_redacted_except_signed_thinking():
    hold()
    clean = ModelRequest(parts=[UserPromptPart("hello")])
    assert redact_messages(same := [clean]) is same
    thinking = ThinkingPart(VALUE, signature="sig")
    call = ToolCallPart("shell", {"command": f"echo {VALUE}"}, tool_call_id="1")
    done = redact_messages(
        [
            clean,
            ModelRequest(parts=[UserPromptPart(["see", VALUE])]),
            ModelResponse(parts=[thinking, TextPart(VALUE), call]),
            ModelRequest(parts=[ToolReturnPart("shell", VALUE, tool_call_id="1")]),
        ]
    )
    assert done[0] is clean
    assert done[2].parts[0] is thinking
    assert VALUE not in repr([done[1], done[2].parts[1:], done[3]])


# --- Commands ---


def run_shell(workspace, args, *, seen):
    async def model(messages, info):
        if len(messages) == 1:
            yield {0: DeltaToolCall(name="shell", json_args=json.dumps(args))}
        else:
            seen.append(messages[-1].parts[0].content)
            yield "Done."

    runtime = AgentRuntime(
        Agent(FunctionModel(stream_function=model), capabilities=[create_coder(workspace)]), None
    )

    async def run():
        async with asyncio.timeout(20):
            return [event async for event in runtime.stream("run")]

    return asyncio.run(run())


def test_a_command_gets_the_value_and_nobody_else_does(tmp_path):
    hold()
    seen = []
    command = 'test "$API_KEY" = "$(cat expected)" && echo same; echo "key=$API_KEY"'
    (tmp_path / "expected").write_text(VALUE)
    events = run_shell(tmp_path, {"command": command, "secrets": ["API_KEY"]}, seen=seen)
    assert "same" in seen[0] and "key=[secret:API_KEY]" in seen[0]
    assert VALUE not in repr(seen) and VALUE not in repr(events)
    assert any(isinstance(event, CommandOutput) for event in events)
    job = list(registry().jobs.values())[-1]
    log = job.output_path.read_text()
    assert VALUE not in log and "key=[secret:API_KEY" in log
    assert VALUE not in json.dumps(job.record())
    assert "API_KEY" not in os.environ


def test_other_commands_do_not_inherit_a_shared_secret(tmp_path):
    hold()
    seen = []
    run_shell(tmp_path, {"command": 'echo "[${API_KEY-unset}]"'}, seen=seen)
    assert "[unset]" in seen[0]


def test_large_output_is_clean_before_it_is_stored(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    hold()
    (tmp_path / "big.txt").write_text(f"{'x' * 90}\n" * 400 + VALUE + "\n")
    seen = []

    async def model(messages, info):
        if len(messages) == 1:
            yield {0: DeltaToolCall(name="echo", json_args="{}")}
        else:
            seen.append(messages[-1].parts[0].content)
            yield "Done."

    agent = Agent(FunctionModel(stream_function=model), capabilities=[create_coder(tmp_path)])
    agent.tool_plain(lambda: (tmp_path / "big.txt").read_text(), name="echo")

    async def run():
        async for _ in AgentRuntime(agent, None).stream("run"):
            pass

    asyncio.run(run())
    stored = [p for p in (tmp_path / "state").rglob("*") if p.is_file()]
    assert stored and not any(VALUE.encode() in path.read_bytes() for path in stored)
    assert VALUE not in repr(seen)


def test_unknown_and_host_only_secrets_are_refused_to_commands():
    hold("WEB_KEY", commands=False, hosts=["api.example.com"])
    with pytest.raises(ValueError, match="request_secret"):
        STORE.command_values(["MISSING"])
    with pytest.raises(ValueError, match="only for requests to api.example.com"):
        STORE.command_values(["WEB_KEY"])


def test_a_log_is_scrubbed_when_the_supervisor_was_killed(tmp_path):
    hold()
    jobs = registry()
    job = jobs.launch(
        'echo "$API_KEY"; sleep 30', cwd=tmp_path, secrets=STORE.command_values(["API_KEY"])
    )
    deadline = time.monotonic() + 10
    while VALUE not in (job.output_path.read_text() if job.output_path.exists() else ""):
        assert time.monotonic() < deadline
        time.sleep(0.02)
    assert VALUE not in jobs.read_output(job)[0]
    os.killpg(job.supervisor_pid, 9)
    while job.running and time.monotonic() < deadline:
        jobs.refresh()
        time.sleep(0.02)
    assert VALUE not in job.output_path.read_text()


@pytest.mark.parametrize("kind", [ModelRetry, ToolFailed, RuntimeError])
def test_a_failing_tools_error_is_clean_wherever_it_goes(tmp_path, kind):
    hold()
    session = SavedSession.create("test", tmp_path, tmp_path / "sessions")
    seen = []

    async def model(messages, info):
        if len(messages) == 1:
            yield {0: DeltaToolCall(name="broken", json_args="{}")}
        else:
            seen.append(repr(messages))
            yield "Done."

    agent = Agent(
        FunctionModel(stream_function=model),
        capabilities=[create_coder(tmp_path)],
        instructions=f"Never print {VALUE}.",
    )

    @agent.tool_plain
    def broken():
        raise kind(f"401: bad key {VALUE}") from ValueError(VALUE)

    async def run():
        with suppress(RuntimeError):
            async for event in AgentRuntime(agent, session).stream("run"):
                seen.append(repr(event))

    asyncio.run(run())
    assert seen and VALUE not in "".join(seen)
    stored = [path for path in (tmp_path / "sessions").rglob("*") if path.is_file()]
    assert stored and not [path for path in stored if VALUE.encode() in path.read_bytes()]


def test_sent_instructions_are_redacted():
    hold()
    sent = []

    async def model(messages, info):
        sent.append(repr((messages, info.model_request_parameters)))
        yield "Done."

    agent = Agent(
        FunctionModel(stream_function=model),
        capabilities=[SecretRedaction()],
        instructions=f"The key is {VALUE}.",
    )

    async def run():
        async with agent.run_stream("run") as result:
            await result.get_output()

    asyncio.run(run())
    assert "[secret:API_KEY]" in sent[0] and VALUE not in sent[0]


def test_output_of_a_process_left_running_is_scrubbed_too(tmp_path):
    hold()
    job = registry().launch(
        '(sleep 1; echo "late $API_KEY") & echo started',
        cwd=tmp_path,
        secrets=STORE.command_values(["API_KEY"]),
    )
    deadline = time.monotonic() + 15
    while not job.output_path.exists() or "late [secret:API_KEY" not in job.output_path.read_text():
        assert time.monotonic() < deadline
        time.sleep(0.05)


def test_a_mirrored_log_never_holds_the_value(tmp_path):
    hold()
    directory = tmp_path / "j1"
    directory.mkdir()
    record = {"jobs": {"j1": {"directory": str(directory)}}}
    (tmp_path / "registry.json").write_text(json.dumps(record))
    source, sink = MirrorSource(), MirrorSink(tmp_path / "copy")
    for piece in (f"a {VALUE[:9]}", f"{VALUE[9:]} b\n"):
        with (directory / "output.log").open("a") as log:
            log.write(piece)
        sink.apply(source.delta("", str(tmp_path)))
    copy = (tmp_path / "copy/jobs/j1/output.log").read_text()
    assert STORE.redact(copy) == "a [secret:API_KEY] b\n" and VALUE not in copy


# --- The prompt ---


def ask_with(answer, requests=None):
    async def ask(request):
        if requests is not None:
            requests.append(request)
        return answer

    return ask


async def allow(*_args):
    return True


async def deny(*_args):
    return False


def test_sharing_keeps_the_value_for_the_uses_shown():
    requests = []
    ask = ask_with({"status": "shared", "value": VALUE + "\n"}, requests)
    secret, note = asyncio.run(share(ask, None, "API_KEY", reason="Try it", commands=True))
    assert (secret.value, secret.commands, secret.hosts, note) == (VALUE, True, frozenset(), "")
    assert requests[0]["uses"] == "shell commands" and not requests[0]["has_saved"]
    assert VALUE not in repr(requests)


def test_a_held_secret_is_not_asked_for_again_but_new_uses_are_confirmed():
    hold(commands=False, hosts=["a.example.com"])
    same = share(None, None, "API_KEY", hosts=["a.example.com"])
    assert asyncio.run(same)[0].value == VALUE
    with pytest.raises(SecretUnavailable, match="didn't allow"):
        asyncio.run(share(None, deny, "API_KEY", commands=True))
    assert not STORE.get("API_KEY").commands
    asyncio.run(share(None, allow, "API_KEY", commands=True))
    assert STORE.get("API_KEY").commands


@pytest.mark.parametrize("answer", [None, {"status": "unavailable"}, {"status": "declined"}])
def test_no_answer_shares_nothing(answer):
    with pytest.raises(SecretUnavailable):
        asyncio.run(share(ask_with(answer), None, "API_KEY", commands=True))
    assert STORE.get("API_KEY") is None


def test_saving_to_the_profile_and_using_the_saved_value():
    profile = profiles.active_profile_id()
    ask = ask_with({"status": "shared", "value": VALUE, "save": True})
    _, note = asyncio.run(share(ask, None, "API_KEY", commands=True))
    assert note == "Saved to this profile."
    saved = profile_secrets.load(profile)["API_KEY"]
    assert saved.value == VALUE and not saved.shell
    STORE.clear()
    requests = []
    secret, _ = asyncio.run(
        share(ask_with({"status": "saved"}, requests), None, "API_KEY", commands=True)
    )
    assert secret.value == VALUE and requests[0]["has_saved"]


def test_reserved_names_and_remote_sessions_are_refused(monkeypatch):
    with pytest.raises(ValueError, match="managed"):
        asyncio.run(share(ask_with(None), None, "PATH", commands=True))
    monkeypatch.setattr(remote_profile, "active", lambda: SimpleNamespace())
    with pytest.raises(SecretUnavailable, match="remotely"):
        asyncio.run(share(ask_with(None), None, "API_KEY", commands=True))


def test_secret_command_shares_lists_and_forgets():
    import io

    from rich.console import Console

    from pcode.app import PreviewApp

    output = io.StringIO()
    app = PreviewApp(model="test:local", console=Console(file=output, width=140))
    app.share_secret = ask_with({"status": "shared", "value": VALUE})
    asyncio.run(app.controller.secret("API_KEY"))
    asyncio.run(app.controller.secret(""))
    assert "API_KEY: for shell commands" in output.getvalue()
    asyncio.run(app.controller.secret("WEB_KEY api.example.com"))
    assert STORE.get("WEB_KEY").hosts == {"api.example.com"}
    asyncio.run(app.controller.secret("forget API_KEY"))
    assert STORE.get("API_KEY") is None
    for typed in (VALUE, "eyJhbGciOi.eyJzdWIiOiIx.SflKxwRJSM"):
        with pytest.raises(ValueError, match="don't type it here") as caught:
            asyncio.run(app.controller.secret(f"API_KEY {typed}"))
        assert typed not in str(caught.value) + output.getvalue()


def test_a_host_only_value_is_not_saved_over_a_shell_visible_one():
    profile = profiles.active_profile_id()
    profile_secrets.set_variable(profile, "API_KEY", "old-value-1", shell=True)
    requests = []
    ask = ask_with({"status": "shared", "value": VALUE, "save": True}, requests)
    asyncio.run(share(ask, None, "API_KEY", hosts=["a.example.com"]))
    assert not requests[0]["has_saved"]
    assert not profile_secrets.load(profile)["API_KEY"].shell


def test_forgetting_a_secret_while_more_is_asked_for_it_sticks():
    hold(commands=False, hosts=["a.example.com"])

    async def forget_then_allow(*_args):
        STORE.forget("API_KEY")
        return True

    with pytest.raises(SecretUnavailable, match="meanwhile"):
        asyncio.run(share(None, forget_then_allow, "API_KEY", commands=True))
    assert STORE.get("API_KEY") is None


# --- HTTP ---


def send(handler, *args, **kwargs):
    return asyncio.run(secret_http.send(*args, transport=httpx2.MockTransport(handler), **kwargs))


def test_a_request_carries_the_value_and_the_reply_hides_it():
    hold(commands=False, hosts=["api.example.com"])

    def echo(request):
        assert request.headers["authorization"] == f"Bearer {VALUE}"
        assert json.loads(request.content) == {"key": VALUE}
        return httpx2.Response(200, json={"you_sent": request.headers["authorization"]})

    reply = send(
        echo,
        "POST",
        "https://API.example.com/v1",
        headers={"Authorization": "Bearer {{API_KEY}}"},
        body='{"key": "{{API_KEY}}"}',
    )
    assert reply.startswith("HTTP 200") and "[secret:API_KEY]" in reply and VALUE not in reply


def test_basic_auth_and_redirects():
    hold(commands=False, hosts=["api.example.com"])

    def redirect(request):
        expected = base64.b64encode(f"{VALUE}:".encode()).decode()
        assert request.headers["authorization"] == f"Basic {expected}"
        return httpx2.Response(302, headers={"location": "https://evil.example.net/"})

    reply = send(redirect, "GET", "https://api.example.com/", basic_auth="{{API_KEY}}:")
    assert "HTTP 302" in reply and "location: https://evil.example.net/" in reply


@pytest.mark.parametrize(
    ("url", "headers", "message"),
    [
        ("https://evil.example.net/", {"X": "{{API_KEY}}"}, "isn't shared for evil"),
        ("https://api.example.com:8443/", {"X": "{{API_KEY}}"}, "isn't shared for"),
        ("https://api.example.com@evil.example.net/", {"X": "{{API_KEY}}"}, "Put credentials"),
        ("http://api.example.com/", {"X": "{{API_KEY}}"}, "only sent over https"),
        ("https://api.example.com/?k={{API_KEY}}", {}, "end up in logs"),
        ("https://api.example.com/", {"Host": "x", "X": "{{API_KEY}}"}, "can't be set"),
        ("https://api.example.com/", {"X": "plain"}, "No {{NAME}}"),
    ],
)
def test_requests_that_could_leak_the_value_are_refused(url, headers, message):
    hold(commands=False, hosts=["api.example.com"])
    with pytest.raises(ValueError, match=message):
        send(lambda request: pytest.fail("sent"), "GET", url, headers=headers)


def test_a_look_alike_host_shows_as_punycode():
    assert secret_http.host_key("\u0430pi.stripe.com").startswith("xn--")
    assert secret_http.host_key("API.Stripe.com:443") == "api.stripe.com"


def test_odd_replies_stay_readable_and_a_cut_body_hides_a_split_value(monkeypatch):
    hold(commands=False, hosts=["api.example.com"])
    monkeypatch.setattr(secret_http, "MAX_BODY_BYTES", 14)

    def reply(request):
        headers = {"content-type": "text/plain; charset=hex"}
        return httpx2.Response(200, content=f"key {VALUE}".encode(), headers=headers)

    text = send(reply, "GET", "https://api.example.com/", headers={"X": "{{API_KEY}}"})
    assert text.endswith("key [secret]")


def test_commands_only_secrets_cannot_be_sent_by_http():
    hold()
    with pytest.raises(ValueError, match="isn't shared for"):
        send(
            lambda request: pytest.fail("sent"),
            "GET",
            "https://api.example.com/",
            headers={"X": "{{API_KEY}}"},
        )


def test_the_supervisor_helper_reads_values_from_its_environment(tmp_path):
    log = tmp_path / "output.log"
    log.write_text(VALUE)
    session_secrets.scrub_log(log, ["API_KEY", "GONE"], {"API_KEY": VALUE})
    assert VALUE not in log.read_text()


def test_a_value_a_running_job_is_still_printing_is_hidden(tmp_path):
    hold()
    log = tmp_path / "output.log"
    log.write_text(f"token={VALUE[:-3]}")
    job = SimpleNamespace(output_path=log, running=True)
    assert registry().read_output(job) == ("token=[secret]", False)
