"""`ClaudeModel`: an `AnthropicModel` whose requests go through a CLI process."""

import json
import os
from collections.abc import AsyncIterator
from contextlib import asynccontextmanager
from functools import cached_property
from typing import Any

from anthropic import AsyncAnthropic
from anthropic._models import construct_type
from anthropic.types.beta import BetaRawMessageStreamEvent
from pydantic_ai import RunContext
from pydantic_ai._utils import PeekableAsyncStream
from pydantic_ai.messages import ModelResponse
from pydantic_ai.models import (
    ModelRequestParameters,
    StreamedResponse,
    check_allow_model_requests,
)
from pydantic_ai.models.anthropic import AnthropicModel
from pydantic_ai.providers.anthropic import AnthropicProvider

from pcode.cache_diagnostics import resolved_tools
from pcode.claude_sdk.errors import MISSING_SDK, ClaudeSDKMissing
from pcode.claude_sdk.messages import Lineage, _digest, normalize
from pcode.claude_sdk.session import SessionConfig
from pcode.claude_sdk.session_pool import current_keep_warm, current_run_id, current_warm_only, pool
from pcode.claude_sdk.web import cli_tool_names
from pcode.claude_sdk.workspace import CWD_SETTING, KEEP_WARM_SETTING

PREFIX = "claude:"
EFFORTS = frozenset({"low", "medium", "high", "xhigh", "max"})


class ClaudeProvider(AnthropicProvider):
    """Names responses `claude`. Its client is never called: the CLI makes every request."""

    @property
    def name(self) -> str:
        return "claude"

    @property
    def canonical_system(self) -> str:
        # Not Anthropic's, though the CLI's thinking signatures are: the
        # models that bind a thinking block to the prompt that produced it
        # (Fable 5.x, the 5.5 family) reject one made under the CLI's own
        # prompt, so after a `/model` switch to `anthropic:` every earlier
        # block failed the first request and was dropped. Under its own system
        # that thinking is replayed to the API as text instead, and the CLI's
        # stand-in web blocks (`web.py`) are no longer sent to it at all.
        return "claude"

    @property
    def compatible_systems(self) -> frozenset[str]:
        # The CLI still takes what it took before: histories saved while this
        # provider claimed Anthropic's system, and `anthropic:` responses.
        return frozenset({"anthropic"})

    def __init__(self) -> None:
        super().__init__(
            anthropic_client=AsyncAnthropic(
                api_key="unused", base_url="https://claude-code.invalid", max_retries=0
            )
        )


def restamp(messages) -> None:
    """Clear the system a response saved before `canonical_system` was ours claims, in place.

    Those responses say `anthropic`, which Pydantic AI trusts over the
    provider's name, so their thinking would still go to the API signed and
    fail once. Unstamped, the name decides; the CLI still accepts them.
    """
    for message in messages:
        if (
            isinstance(message, ModelResponse)
            and message.provider_name == "claude"
            and message.canonical_system == "anthropic"
        ):
            message.canonical_system = None


class _Events:
    """Stream events as the Anthropic SDK types `_process_streamed_response` reads."""

    def __init__(self, events: AsyncIterator[dict]) -> None:
        self._events = events

    def __aiter__(self):
        return self

    async def __anext__(self):
        event = await self._events.__anext__()
        return construct_type(type_=BetaRawMessageStreamEvent, value=event)

    async def close(self) -> None:
        await self._events.aclose()


# The CLI exposes pcode's tools as MCP tools prefixed with `mcp__pcode__`, while
# pcode's shared prompt text refers to tools by their bare names (`shell`,
# `write_plan`, `read_file`). Without this static note, Claude occasionally
# calls bare names, which the CLI refuses (`stray_call`) and forces a fresh
# process + replay instead of continuing the warm cached session.
TOOL_PREFIX_NOTE = (
    "All pcode tools are exposed under the `mcp__pcode__` prefix "
    "(for example `mcp__pcode__shell`, `mcp__pcode__write_plan`, `mcp__pcode__read_file`). "
    "Always invoke pcode tools using their exact declared `mcp__pcode__<name>` names, "
    "not the bare names mentioned in instructions."
)


class ClaudeModel(AnthropicModel):
    @cached_property
    def _lineage(self) -> Lineage:
        return Lineage()

    def reset(self) -> None:
        """Drop the last conversation's request content, not other models' sessions."""
        self.__dict__.pop("_lineage", None)
        self.__dict__.pop("_pcode_prepared_tools", None)

    @cached_property
    def profile(self):
        # No Anthropic server tool reaches the model through the CLI, but the
        # CLI's own WebSearch and WebFetch stand in for those two (`web.py`).
        # Wire tool deferral is off: hidden tools are withheld until found.
        from pydantic_ai.native_tools import WebFetchTool, WebSearchTool
        from pydantic_ai.profiles import merge_profile
        from pydantic_ai.profiles.anthropic import AnthropicModelProfile

        return merge_profile(
            super().profile,
            AnthropicModelProfile(
                supported_native_tools=frozenset({WebSearchTool, WebFetchTool}),
                tool_deferral_mode=None,
                tool_addition_mode=None,
                # The system prompt is fixed per process; mid-conversation
                # system text must travel as user text instead.
                supports_inline_system_prompts=False,
                # Pydantic AI explains that text at the top of the system prompt.
                # Adding it at the first such message, the default, rewrites the
                # whole cached conversation, so it is there from the start.
                default_framing_announcement="always",
            ),
        )

    def session_config(self, system, tools, settings, native_tools=()) -> SessionConfig:
        if isinstance(system, str):
            prompt = system
        else:
            prompt = "\n\n".join(block["text"] for block in system if block.get("text"))
        wire_tools = [
            {
                "name": tool["name"],
                "description": tool.get("description") or "",
                "input_schema": tool["input_schema"],
            }
            for tool in tools
            if "input_schema" in tool
        ]
        if wire_tools:
            prompt = f"{prompt}\n\n{TOOL_PREFIX_NOTE}" if prompt else TOOL_PREFIX_NOTE
        effort = settings.get("anthropic_effort")
        thinking = settings.get("anthropic_thinking")
        max_tokens = settings.get("max_tokens")
        return SessionConfig(
            model=self.model_name,
            cwd=str(settings.get(CWD_SETTING) or os.getcwd()),
            system_prompt=prompt,
            tools=json.dumps(wire_tools, sort_keys=True),
            effort=effort if effort in EFFORTS else None,
            thinking=json.dumps(thinking, sort_keys=True) if isinstance(thinking, dict) else None,
            max_tokens=max_tokens if isinstance(max_tokens, int) and max_tokens > 0 else None,
            web_tools=cli_tool_names(native_tools),
        )

    async def request(self, messages, model_settings, model_request_parameters):
        async with self.request_stream(
            messages, model_settings, model_request_parameters
        ) as stream:
            async for _ in stream:
                pass
        return stream.get()

    async def count_tokens(self, messages, model_settings, model_request_parameters):
        raise NotImplementedError("claude: models cannot count tokens ahead of a request")

    @asynccontextmanager
    async def request_stream(
        self,
        messages,
        model_settings,
        model_request_parameters: ModelRequestParameters,
        run_context: RunContext[Any] | None = None,
    ) -> AsyncIterator[StreamedResponse]:
        check_allow_model_requests()
        settings, parameters = self.prepare_request(model_settings, model_request_parameters)
        settings = dict(settings or {})
        # A reset while mapping or connecting detaches this request's cache.
        lineage = self._lineage
        system, mapped = await self._map_message(messages, parameters, settings)
        tools, _ = self._prepare_tools_and_tool_choice(settings, parameters)
        config = self.session_config(system, tools, settings, parameters.native_tools)
        mapped, chain = lineage.prepare(mapped)
        keep_warm = bool(settings.get(KEEP_WARM_SETTING, True)) and current_keep_warm()
        run_id = getattr(run_context, "run_id", None) or current_run_id()
        # Nothing continues from a throwaway request's answer.
        throwaway = current_warm_only()
        sessions = pool()
        checkout = await sessions.checkout(
            config, mapped, chain, run_id=run_id, keep_warm=keep_warm
        )
        session = checkout.session
        ok = False
        try:
            # `_process_streamed_response` peeks the first event before reading.
            events = PeekableAsyncStream(_Events(session.response()))
            stream = await self._process_streamed_response(events, parameters, settings)
            # Let cache diagnostics see the actual tool visibility without
            # running the provider's full prepare_request a second time.
            if self._lineage is lineage:
                self._pcode_prepared_tools = stream.timestamp, resolved_tools(parameters)
            yield stream
            # Anything short of the whole message leaves the process mid-turn.
            # A whole one is a fork point even if the process has since died.
            if session.complete and session.stray_call:
                # Resuming any of this history would show the model its own
                # refused calls again: the next request replays it instead. A
                # throwaway's calls are in its own fork, not in this history.
                if not throwaway:
                    sessions.index.drop(chain)
            elif session.complete:
                _, answer = await self._map_message([stream.get()], parameters, settings)
                answer = normalize(answer)
                if len(answer) == 1 and answer[0]["role"] == "assistant":
                    sessions.record(session, _digest(chain[-1], answer[0]))
                    # An unknown tool call is refused and answered by the CLI
                    # itself; retiring the live process now lets the next
                    # request fork with pcode's error result instead of diverging.
                    ok = not session.dead and not session.unknown_tool
        finally:
            sessions.release(session, ok=ok and not throwaway, keep_warm=keep_warm)


def claude_model(model: str) -> ClaudeModel:
    from pcode.models import claude_sdk_installed, unlisted_anthropic_profile

    name = model.removeprefix(PREFIX)
    if not name.strip():
        raise ValueError("Claude requires a model ID: claude:<model-id>")
    if not claude_sdk_installed():
        raise ClaudeSDKMissing(MISSING_SDK)
    return ClaudeModel(name, provider=ClaudeProvider(), profile=unlisted_anthropic_profile(name))
