"""What Pydantic AI's `openai_reasoning_deadline` doesn't cover of Astra's Persistent mode.

Upstream sends the deadline and hosted clock, and keeps and replays the timing
items. Left here: switching a conversation to Persistent after its first
request, carrying a deadline across compaction, readable errors, and Codex,
which has no hosted clock.

https://developers.openai.com/api/docs/guides/persistent-reasoning
"""

from contextvars import ContextVar
from dataclasses import replace
from datetime import UTC, datetime, timedelta

from openai import omit
from pydantic_ai.exceptions import ModelHTTPError
from pydantic_ai.messages import ModelResponse, UserPromptPart
from pydantic_ai.models.openai import OpenAIResponsesModel
from pydantic_ai.models.openai_codex import OpenAICodexModel

_TIMING = {"reasoning_deadline", "current_time_reminder", "clock_call", "clock_call_output"}
# Mapping a request doesn't receive the settings, and the model instance is
# shared with compaction and concurrent asides. The run whose first request
# gets the switch, and the input index its prompt starts at.
_opening = ContextVar("persistent_opening", default=None)
_CLOCK = {"type": "clock"}
_PERSISTENT = {"experimental": {"persistent": {"deadline": "24h"}}}
_SWITCH_ON = {
    "type": "configuration_update",
    "reasoning": _PERSISTENT,
    "tools": {"add": [{"definition": _CLOCK}]},
}


def _from_model(item):
    """Whether an input item replays model output, which ends a window's opening."""
    kind, role = item.get("type"), item.get("role")
    if kind in _TIMING or role in ("user", "system", "developer"):
        return False
    return role == "assistant" or not (
        kind == "configuration_update" or str(kind).endswith("_output")
    )


def _paired_clocks(items):
    """`items` without hosted clock calls whose output never came, or the reverse.

    A stream cut between the two leaves a half on the saved response.
    """
    ids = {
        kind: {x.get("call_id") for x in items if x.get("type") == kind}
        for kind in ("clock_call", "clock_call_output")
    }
    paired = ids["clock_call"] & ids["clock_call_output"]
    return [x for x in items if x.get("type") not in ids or x.get("call_id") in paired]


class PersistentError(RuntimeError):
    sanitized = True


class AstraResponsesModel(OpenAIResponsesModel):
    async def _responses_create(self, messages, stream, model_settings, model_request_parameters):
        try:
            return await super()._responses_create(
                messages, stream, model_settings, model_request_parameters
            )
        except ModelHTTPError as exc:
            if model_settings.get("pcode_persistent") and exc.status_code == 400:
                if "Unsupported tool type: clock" in str(exc.body):
                    raise PersistentError(
                        "This endpoint rejected the hosted clock required for Persistent mode. "
                        "Try openai:gpt-6.3-astra or /persistent off."
                    ) from exc
                if "reasoning_deadline_exceeded" in str(exc.body):
                    raise PersistentError(
                        "Persistent deadline expired. Start a new turn or use /persistent off."
                    ) from exc
            raise

    async def _build_responses_request_params(
        self, messages, model_settings, model_request_parameters, profile
    ):
        """Send Persistent mode the way the API reads the replayed window.

        The API treats a window as opening in Persistent mode when a
        `reasoning_deadline` comes before any replayed model output, and then
        expects request-level reasoning and the clock tool. Otherwise Persistent
        needs a `configuration_update` that adds the clock, ahead of every
        deadline it replays; request-level settings are a 400 ("Use a
        configuration_update to switch to persistent reasoning after the first
        request"). Normal turns replay no timing items, which the API accepts
        after either opening, so nothing ever has to switch back off.
        """
        build = super()._build_responses_request_params
        if not model_settings.get("pcode_persistent"):
            return await build(messages, model_settings, model_request_parameters, profile)
        settings = {**model_settings, "openai_reasoning_deadline": "24h"}
        for key in ("openai_reasoning_effort", "openai_truncation"):
            settings.pop(key, None)
        opening = {
            "run_id": messages[-1].run_id if messages else None,
            "index": None,
            "item": None,
        }
        opened = _opening.set(opening)
        try:
            params = await build(messages, settings, model_request_parameters, profile)
        finally:
            _opening.reset(opened)
        # The prompt's index is only a fallback, so find it before filtering moves it.
        items = list(params.input or [])
        if opening["item"] is None and opening["index"] is not None:
            opening["index"] = len(_paired_clocks(items[: opening["index"]]))
        items = params.input = _paired_clocks(items)
        start = next((i for i, x in enumerate(items) if _from_model(x)), len(items))
        if start == len(items) or any(x.get("type") == "reasoning_deadline" for x in items[:start]):
            return params
        # The switch carries the deadline and clock instead of the request.
        reasoning = {k: v for k, v in params.reasoning.items() if k != "experimental"}
        params.reasoning = reasoning or omit
        params.tools = [tool for tool in params.tools if tool != _CLOCK]
        if not params.tools:
            params.tools = params.tool_choice = omit
        # Earlier runs' deadlines would precede the switch, so they go. Every
        # request of a run puts the switch where its first request did.
        # Upstream can still add leading system items after mapping, so find
        # the prompt item itself where there is one.
        at = next((i for i, x in enumerate(items) if x is opening["item"]), opening["index"])
        at = len(items) if at is None else at
        kept = [x for x in items[:at] if x.get("type") not in _TIMING]
        params.input = [*kept, dict(_SWITCH_ON), *items[at:]]
        return params

    def _process_provider_details(self, response):
        if getattr(response.incomplete_details, "reason", None) == "reasoning_deadline_exceeded":
            raise PersistentError(
                "Persistent deadline expired. Start a new turn or use /persistent off."
            )
        return super()._process_provider_details(response)

    async def _map_model_request(self, message, context):
        opening = _opening.get()
        # The run's first request, or with no run id (Harness's in-context
        # compaction request) the last request.
        if (
            opening
            and message.run_id == opening["run_id"]
            and (opening["index"] is None or message.run_id is None)
        ):
            # After any tool results answering the previous run, before its prompt.
            parts = message.parts
            cut = next(
                (i for i, p in enumerate(parts) if isinstance(p, UserPromptPart)), len(parts)
            )
            await super()._map_model_request(replace(message, parts=parts[:cut]), context)
            index = opening["index"] = len(context.openai_messages)
            await super()._map_model_request(replace(message, parts=parts[cut:]), context)
            items = context.openai_messages
            opening["item"] = items[index] if index < len(items) else None
        else:
            await super()._map_model_request(message, context)
        # Harness replaces the dropped history with a summary request. Retain
        # the cutoff from that history only on its originating endpoint.
        if context.persistent and (cutoff := (message.metadata or {}).get("pcode_deadline")):
            origin = ModelResponse(
                parts=[], provider_name=cutoff["provider_name"], provider_url=cutoff["provider_url"]
            )
            if self.accepts_server_state(origin) and cutoff["item"]["type"] == "reasoning_deadline":
                context.openai_messages.append(cutoff["item"])


class AstraCodexModel(OpenAICodexModel):
    """Codex 0.177.3 uses a client clock, not the Responses beta clock tool.

    See codex-rs/protocol/src/openai_models/reasoning_effort.rs and
    codex-rs/core/src/context/world_state/persistent_mode.rs. The wire value
    'disabled' disables the fixed effort budget, not persistent reasoning.
    """

    async def _build_responses_request_params(
        self, messages, model_settings, model_request_parameters, profile
    ):
        build = super()._build_responses_request_params
        if not model_settings.get("pcode_persistent"):
            return await build(messages, model_settings, model_request_parameters, profile)
        now = datetime.now(UTC)
        deadline = model_settings.get("pcode_codex_deadline")
        if not deadline:
            # Direct Agent.run outside the session host has no TurnContext.
            run_id = messages[-1].run_id if messages else None
            start = next((m.timestamp for m in messages if m.run_id == run_id and m.timestamp), now)
            deadline = (start + timedelta(days=1)).isoformat()
        if now >= datetime.fromisoformat(deadline):
            raise PersistentError("Persistent deadline expired. Start a new turn to continue.")
        settings = {**model_settings, "openai_reasoning_effort": "disabled"}
        params = await build(messages, settings, model_request_parameters, profile)
        # This is request-local, never part of a saved transcript or later normal turns.
        params.input.append(
            {
                "role": "developer",
                "content": (
                    "<persistent_mode>Work persistently toward the user's goal. Check your "
                    "assumptions, test the result, and iterate while there is meaningful "
                    "work within scope. Respect user time limits and approvals. Finish early "
                    "when done. Check UTC with `date -u` if needed.</persistent_mode>\n"
                    f"The task deadline is {deadline}.\n"
                    f"<current_time_reminder>It is {now.isoformat()}.</current_time_reminder>"
                ),
            }
        )
        return params
