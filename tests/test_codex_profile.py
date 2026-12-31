import asyncio
import json
from unittest.mock import AsyncMock

import httpx2
import pytest
from pydantic_ai import CachePoint
from pydantic_ai.exceptions import ModelHTTPError
from pydantic_ai.toolsets import FunctionToolset

from pcode.agent import create_agent
from pcode.llm_proxy import ChatGPTProvider


@pytest.fixture(autouse=True)
def plan(monkeypatch):
    monkeypatch.setattr(
        "pcode.codex_login.access_token", AsyncMock(return_value="test-access"), raising=False
    )


def test_native_codex_wire_payload_omits_unsupported_cache_marker(monkeypatch, tmp_path):
    monkeypatch.delenv("PCODE_LLM_PROXY", raising=False)
    payloads = []

    def handle(request):
        assert str(request.url) == "https://api.openai.com/v1/responses"
        assert request.headers["authorization"] == "Bearer test-access"
        payloads.append(json.loads(request.content))
        return httpx2.Response(400, json={"error": {"message": "end of mock request"}})

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as client:
            monkeypatch.setattr(ChatGPTProvider, "_new_http_client", lambda self: client)
            agent = create_agent("openai-codex:gpt-5.6-sol", tmp_path)
            with pytest.raises(ModelHTTPError):
                await agent.run(["A durable user message", CachePoint()])
        assert len(payloads) == 1
        assert payloads[0]["model"] == "gpt-5.6-sol"
        assert payloads[0]["store"] is False
        assert payloads[0]["stream"] is True
        assert payloads[0]["reasoning"]["summary"] == "detailed"
        assert "prompt_cache_breakpoint" not in json.dumps(payloads[0])

    asyncio.run(run())


def test_deferred_mcp_uses_local_search_not_hosted_tool_search(monkeypatch, tmp_path):
    """ChatGPT does not support hosted tool search, even with client execution."""
    monkeypatch.delenv("PCODE_LLM_PROXY", raising=False)
    payloads = []

    def handle(request):
        assert str(request.url) == "https://api.openai.com/v1/responses"
        assert request.headers["authorization"] == "Bearer test-access"
        payloads.append(json.loads(request.content))
        return httpx2.Response(400, json={"error": {"message": "end of mock request"}})

    def deferred_toolset():
        toolset = FunctionToolset(id="fake")

        def search_drive(query: str) -> str:
            """Search Google Drive."""
            return query

        toolset.add_function(search_drive, name="search_drive")
        return toolset.defer_loading().prefixed("mcp_gdrive")

    async def run():
        async with httpx2.AsyncClient(transport=httpx2.MockTransport(handle)) as client:
            monkeypatch.setattr(ChatGPTProvider, "_new_http_client", lambda self: client)
            agent = create_agent("openai-codex:gpt-6-astra", tmp_path)
            with pytest.raises(ModelHTTPError):
                async with agent:
                    await agent.run("hello", toolsets=[deferred_toolset()])
        body = payloads[0]
        assert all(t["type"] == "web_search" for t in body.get("tools", []))
        assert all(item.get("role") != "system" for item in body["input"])
        tools = [
            t
            for item in body["input"]
            if item.get("type") == "additional_tools"
            for t in item["tools"]
        ]
        assert "search_tools" in [t["name"] for t in tools]
        assert all(not t.get("defer_loading") for t in tools)

    asyncio.run(run())


def test_codex_summary_request_is_independent_of_display_and_effort(monkeypatch, tmp_path):
    from pcode.preferences import apply_effort, save_preferences

    monkeypatch.setenv("XDG_CONFIG_HOME", str(tmp_path / "config"))
    for visibility in ("off", "activity-panel", "scrollback"):
        save_preferences(show_thinking=visibility)
        agent = create_agent("openai-codex:gpt-5.6-sol", tmp_path)
        assert agent.model_settings == {"openai_reasoning_summary": "detailed"}
        apply_effort(agent, "openai-codex:gpt-5.6-sol", "medium")
        assert agent.model_settings == {
            "openai_reasoning_summary": "detailed",
            "openai_reasoning_effort": "medium",
        }
        apply_effort(agent, "openai-codex:gpt-5.6-sol", "default")
        assert agent.model_settings == {"openai_reasoning_summary": "detailed"}


def test_non_codex_model_does_not_receive_codex_summary_setting(tmp_path):
    assert create_agent("test", tmp_path).model_settings is None


def test_picker_uses_visible_plan_models_only_for_current_login(monkeypatch, tmp_path):
    from pcode import account_models
    from pcode.models import model_catalog

    calls = []

    def handle(request):
        calls.append(request.method)
        if len(calls) == 1:
            import os

            os.utime(path, (1, 1))  # refreshed while fetching
        assert str(request.url) == "https://api.openai.com/v1/models"
        assert request.headers["Authorization"] == "Bearer test-access"
        return httpx2.Response(
            200,
            json={
                "models": [
                    {"slug": "eligible", "visibility": "list"},
                    {"slug": "hidden", "visibility": "hide"},
                ]
            },
        )

    path = tmp_path / "plan.json"
    path.touch()
    monkeypatch.setenv("PCODE_CODEX_CREDENTIALS_FILE", str(path))
    monkeypatch.setattr(account_models, "_plan_listing", None)
    monkeypatch.setattr(
        ChatGPTProvider,
        "_new_http_client",
        lambda self: httpx2.AsyncClient(transport=httpx2.MockTransport(handle)),
    )
    account_models.refresh({"openai-codex"})
    assert model_catalog({"openai-codex"}) == ["openai-codex:eligible"]
    path.unlink()
    assert not account_models.plan_models()


def test_plan_auth_never_attaches_to_other_routes(monkeypatch, tmp_path):
    from pcode.llm_proxy import PlanAuth

    token = AsyncMock(return_value="unused")
    monkeypatch.setattr("pcode.codex_login.access_token", token, raising=False)

    def handle(request):
        assert "authorization" not in request.headers
        return httpx2.Response(200)

    async def run():
        async with httpx2.AsyncClient(
            auth=PlanAuth(tmp_path / "plan.json"), transport=httpx2.MockTransport(handle)
        ) as client:
            for url in [
                "https://api.openai.com/v1/files",
                "http://api.openai.com/v1/models",
                "https://example.org/v1/responses",
            ]:
                await client.get(url)

    asyncio.run(run())
    token.assert_not_awaited()
