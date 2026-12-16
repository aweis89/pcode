"""A data-residency OpenAI project must work without the user finding its host."""

import asyncio
import json
import weakref

import httpx2
import pytest
from pydantic_ai import Agent
from pydantic_ai.exceptions import ModelHTTPError
from pydantic_ai.models.openai import OpenAIChatModel, OpenAIResponsesModel
from pydantic_ai.providers.openai import OpenAIProvider

from pcode import openai_region
from pcode.live import AgentRuntime
from pcode.model_metadata import catalog_key
from pcode.openai_region import regional_host, track

REJECTION = {
    "error": {
        "message": "Attempted to access resource with incorrect regional hostname. "
        "Please make your request to us.api.openai.com",
        "type": "invalid_request_error",
        "code": "incorrect_hostname",
        "param": None,
    }
}
CHUNK = {
    "id": "c",
    "object": "chat.completion.chunk",
    "created": 0,
    "model": "test-model",
    "choices": [
        {"index": 0, "delta": {"role": "assistant", "content": "ok"}, "finish_reason": "stop"}
    ],
}


@pytest.fixture(autouse=True)
def fresh_region(monkeypatch):
    """Each test starts in a process that has not learned a region."""
    monkeypatch.delenv("OPENAI_BASE_URL", raising=False)
    fresh_process(monkeypatch)


def fresh_process(monkeypatch):
    """Forget what this process learned, as a restarted host would; the disk stays."""
    monkeypatch.setattr(openai_region, "_regional", {})
    monkeypatch.setattr(openai_region, "_checked", set())
    monkeypatch.setattr(openai_region, "_clients", weakref.WeakSet())


def rejection(message: str, code: str = "incorrect_hostname") -> ModelHTTPError:
    return ModelHTTPError(401, "m", body={"code": code, "message": message})


def test_only_a_named_openai_host_is_followed():
    assert regional_host(rejection(REJECTION["error"]["message"])) == "us.api.openai.com"
    assert regional_host(rejection("Use eu.api.openai.com.")) == "eu.api.openai.com"
    assert regional_host(rejection("Use https://US.API.OpenAI.com/v1")) == "us.api.openai.com"
    # Only the matched host is used to build the URL, so a suffix cannot redirect.
    assert regional_host(rejection("Use us.api.openai.com.evil.example")) == "us.api.openai.com"
    # The body is untrusted: a host elsewhere would receive the API key.
    assert regional_host(rejection("Use api.openai.com.evil.example")) is None
    assert regional_host(rejection("Use evil-api.openai.com")) is None
    assert regional_host(rejection("Use api.openai.com")) is None
    assert regional_host(rejection("Use us.api.openai.com", code="invalid_api_key")) is None
    assert regional_host(ModelHTTPError(401, "m", body="incorrect_hostname")) is None


def reply(request, accepts="us.api.openai.com"):
    if request.url.host != accepts:
        message = REJECTION["error"]["message"].replace("us.api.openai.com", accepts)
        return httpx2.Response(401, json={"error": {**REJECTION["error"], "message": message}})
    if request.url.path.endswith("/responses"):
        response = {
            "id": "r",
            "object": "response",
            "created_at": 0,
            "model": "test-model",
            "status": "in_progress",
            "output": [],
        }
        item = {
            "type": "message",
            "id": "m",
            "role": "assistant",
            "status": "completed",
            "content": [],
        }
        events = [
            {"type": "response.created", "response": response},
            {"type": "response.output_item.added", "output_index": 0, "item": item},
            {
                "type": "response.output_text.delta",
                "item_id": "m",
                "output_index": 0,
                "content_index": 0,
                "delta": "ok",
            },
            {
                "type": "response.completed",
                "response": {**response, "status": "completed", "output": [item]},
            },
        ]
        body = "".join(f"data: {json.dumps(event)}\n\n" for event in events)
    else:
        body = f"data: {json.dumps(CHUNK)}\n\ndata: [DONE]\n\n"
    return httpx2.Response(200, headers={"content-type": "text/event-stream"}, content=body)


def run_turns(
    handle, notices, *, kind=OpenAIChatModel, base_url=None, runtimes=1, api_key="synthetic"
):
    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as client:

            def build():
                return kind(
                    "test-model",
                    provider=OpenAIProvider(api_key=api_key, http_client=client, base_url=base_url),
                )

            # Built before the 401, as the sub-agent menu is at startup.
            earlier = track(build())
            # A later runtime is a rebuilt agent, as /model or resume makes.
            for _ in range(runtimes):
                runtime = AgentRuntime(Agent(build()))
                runtime.retry_attempts = 0
                runtime.retry_notice = notices.append
                try:
                    async for _ in runtime.stream("hello"):
                        pass
                    async for _ in runtime.stream("again"):
                        pass
                finally:
                    runtime.close()
            # And one built after it, as compaction or a side model would be.
            return earlier, track(build())

    return asyncio.run(run())


@pytest.mark.parametrize("kind", [OpenAIChatModel, OpenAIResponsesModel])
def test_the_first_request_follows_the_regional_host_and_later_ones_start_there(kind):
    hosts, notices = [], []

    def handle(request):
        hosts.append(request.url.host)
        return reply(request)

    earlier, later = run_turns(handle, notices, kind=kind)

    assert hosts == ["api.openai.com", "us.api.openai.com", "us.api.openai.com"]
    assert len(notices) == 1 and "us.api.openai.com" in notices[0]
    for model in (earlier, later):
        assert str(model.client.base_url) == "https://us.api.openai.com/v1/"
        # The public catalog still describes it: same models, another host.
        assert catalog_key(model) == "openai:test-model"


def test_a_rebuilt_agent_starts_on_the_learned_host():
    hosts, notices = [], []

    def handle(request):
        hosts.append(request.url.host)
        return reply(request)

    run_turns(handle, notices, runtimes=2)

    assert hosts == ["api.openai.com"] + ["us.api.openai.com"] * 4
    assert len(notices) == 1


def test_a_users_own_base_url_is_never_overridden(monkeypatch):
    monkeypatch.setenv("OPENAI_BASE_URL", "https://gateway.example/v1")
    hosts, notices = [], []

    def handle(request):
        hosts.append(request.url.host)
        return httpx2.Response(401, json=REJECTION)

    with pytest.raises(ModelHTTPError):
        run_turns(handle, notices)

    assert hosts == ["gateway.example"]
    assert notices == []


def test_a_proxy_passing_the_rejection_through_is_left_alone():
    hosts, notices = [], []

    def handle(request):
        hosts.append(request.url.host)
        return httpx2.Response(401, json=REJECTION)

    with pytest.raises(ModelHTTPError):
        run_turns(handle, notices, base_url="https://proxy.example/v1")

    assert hosts == ["proxy.example"]
    assert notices == []
    assert openai_region._regional == {}
    assert not openai_region._store_path().exists()


def test_a_regional_host_that_also_rejects_fails_instead_of_looping():
    hosts, notices = [], []

    def handle(request):
        hosts.append(request.url.host)
        return httpx2.Response(401, json=REJECTION)

    with pytest.raises(ModelHTTPError):
        run_turns(handle, notices)

    assert hosts == ["api.openai.com", "us.api.openai.com"]


def recorder(accepts="us.api.openai.com"):
    hosts = []

    def handle(request):
        hosts.append(request.url.host)
        return reply(request, accepts)

    return hosts, handle


def test_a_restarted_process_starts_on_the_saved_host(monkeypatch):
    hosts, handle = recorder()
    run_turns(handle, [])
    saved = openai_region._store_path().read_text()
    # Keyed by a hash: the key itself never lands on disk.
    assert "us.api.openai.com" in saved and "synthetic" not in saved

    # A session woken from hibernation is a new process with only the disk.
    fresh_process(monkeypatch)
    hosts.clear()
    notices = []
    earlier, later = run_turns(handle, notices)

    assert hosts == ["us.api.openai.com"] * 2
    assert notices == []
    assert str(earlier.client.base_url) == "https://us.api.openai.com/v1/"


def test_another_key_is_not_sent_to_a_saved_host(monkeypatch):
    _, handle = recorder()
    run_turns(handle, [])
    fresh_process(monkeypatch)

    hosts, handle = recorder(accepts="api.openai.com")
    notices = []
    run_turns(handle, notices, api_key="another")

    assert hosts == ["api.openai.com"] * 2
    assert notices == []


def test_a_stale_saved_host_is_dropped_when_the_default_is_named(monkeypatch):
    _, handle = recorder()
    run_turns(handle, [])
    fresh_process(monkeypatch)

    # The key's project lost data residency: its old region now sends it home.
    hosts, handle = recorder(accepts="api.openai.com")
    notices = []
    earlier, later = run_turns(handle, notices)

    assert hosts == ["us.api.openai.com", "api.openai.com", "api.openai.com"]
    assert len(notices) == 1 and "api.openai.com again" in notices[0]
    for model in (earlier, later):
        assert str(model.client.base_url) == "https://api.openai.com/v1/"
    assert json.loads(openai_region._store_path().read_text()) == {}

    # And the next process starts on the default host without a detour.
    fresh_process(monkeypatch)
    hosts.clear()
    run_turns(handle, notices)
    assert hosts == ["api.openai.com"] * 2


def test_a_stale_saved_host_follows_a_new_region(monkeypatch):
    _, handle = recorder()
    run_turns(handle, [])
    fresh_process(monkeypatch)

    hosts, handle = recorder(accepts="eu.api.openai.com")
    notices = []
    run_turns(handle, notices)

    assert hosts == ["us.api.openai.com", "eu.api.openai.com", "eu.api.openai.com"]
    assert len(notices) == 1 and "eu.api.openai.com" in notices[0]
    assert "eu.api.openai.com" in openai_region._store_path().read_text()


def test_a_saved_host_outside_openai_is_ignored(monkeypatch):
    path = openai_region._store_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    key_id = openai_region._key_id(type("C", (), {"api_key": "synthetic"})())
    path.write_text(json.dumps({key_id: "evil.example"}))

    hosts, handle = recorder(accepts="api.openai.com")
    run_turns(handle, [])

    assert hosts == ["api.openai.com"] * 2


def learn_then_restart(monkeypatch):
    _, handle = recorder()
    run_turns(handle, [])
    fresh_process(monkeypatch)


def test_any_refusal_from_a_saved_host_falls_back_to_the_default(monkeypatch):
    learn_then_restart(monkeypatch)
    hosts = []

    def handle(request):
        hosts.append(request.url.host)
        if request.url.host != "api.openai.com":
            body = {"error": {"message": "Incorrect API key", "code": "invalid_api_key"}}
            return httpx2.Response(401, json=body)
        return reply(request, "api.openai.com")

    notices = []
    run_turns(handle, notices)

    assert hosts == ["us.api.openai.com", "api.openai.com", "api.openai.com"]
    assert len(notices) == 1
    assert json.loads(openai_region._store_path().read_text()) == {}


def test_a_message_naming_the_refusing_host_first_is_not_followed_back_to_it(monkeypatch):
    learn_then_restart(monkeypatch)
    hosts = []
    message = "Requests to us.api.openai.com are not allowed; make your request to api.openai.com"

    def handle(request):
        hosts.append(request.url.host)
        if request.url.host != "api.openai.com":
            body = {"error": {"message": message, "code": "incorrect_hostname"}}
            return httpx2.Response(401, json=body)
        return reply(request, "api.openai.com")

    run_turns(handle, [])

    assert hosts == ["us.api.openai.com", "api.openai.com", "api.openai.com"]


def test_an_explicit_default_base_url_beats_a_saved_host(monkeypatch):
    learn_then_restart(monkeypatch)
    monkeypatch.setenv("OPENAI_BASE_URL", "https://api.openai.com/v1")
    hosts, handle = recorder(accepts="api.openai.com")

    run_turns(handle, [])

    assert hosts == ["api.openai.com"] * 2


def test_a_corrupt_store_is_ignored_and_replaced():
    path = openai_region._store_path()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("[not json")
    hosts, handle = recorder()

    run_turns(handle, [])

    assert hosts == ["api.openai.com", "us.api.openai.com", "us.api.openai.com"]
    assert "us.api.openai.com" in path.read_text()


def test_learning_one_keys_host_leaves_another_keys_clients_alone():
    other = track(OpenAIChatModel("m", provider=OpenAIProvider(api_key="another")))
    hosts, handle = recorder()

    run_turns(handle, [])

    assert str(other.client.base_url) == "https://api.openai.com/v1/"
