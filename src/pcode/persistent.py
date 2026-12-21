"""Responses beta support until Pydantic AI knows Astra's hosted clock.

https://developers.openai.com/api/docs/guides/persistent-reasoning
"""

from contextvars import ContextVar
from dataclasses import replace
from datetime import UTC, datetime, timedelta

from pydantic_ai.exceptions import ModelHTTPError
from pydantic_ai.messages import ModelRequest, ModelResponse, UserPromptPart
from pydantic_ai.models.openai import OpenAIResponsesModel
from pydantic_ai.models.openai_codex import OpenAICodexModel

_TIMING = {"reasoning_deadline", "current_time_reminder", "clock_call", "clock_call_output"}
# Mapping a response doesn't receive the settings. Scope replay to this request,
# not the model instance (shared with compaction and concurrent asides).
_replay = ContextVar("replay_clock", default=False)
# Per request too: the `configuration_update` that opens each run whose mode
# differs from the run before it, by run id.
_switches = ContextVar("persistent_switches", default=None)
_CLOCK = {"type": "clock"}
_PERSISTENT = {"experimental": {"persistent": {"deadline": "24h"}}}


def _run_modes(messages, current):
    """Whether each run in `messages` used Persistent mode, by run id in order.

    The server opens a persistent run's first response with a `reasoning_deadline`
    (`activated` or `turn_start`). A run with neither one nor a user prompt
    continues the one before it. The last run is the one being sent: `current`.
    """
    runs = {}
    for message in messages:
        runs.setdefault(message.run_id, []).append(message)
    last = messages[-1].run_id if messages else None
    modes, previous = {}, False
    for run_id, run in runs.items():
        if run_id == last:
            mode = current
        elif any(
            isinstance(m, ModelResponse) and (m.provider_details or {}).get("pcode_clock")
            for m in run
        ):
            mode = True
        elif any(
            isinstance(m, ModelRequest) and any(isinstance(p, UserPromptPart) for p in m.parts)
            for m in run
        ):
            mode = False
        else:
            mode = previous
        modes[run_id] = previous = mode
    return modes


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
        """Send Persistent mode the way the window's first request set it.

        The API fixes request-level reasoning and the clock tool at a window's
        first request: switching either way later is a 400 ("Use a
        configuration_update to switch to persistent reasoning after the first
        request", or "Include a hosted clock"). Every later switch, back to the
        opening of the run that made it, goes in as a `configuration_update`
        item that changes the reasoning and adds or removes the clock.
        """
        build = super()._build_responses_request_params
        current = bool(model_settings.get("pcode_persistent"))
        modes = _run_modes(messages, current)
        if not any(modes.values()):
            return await build(messages, model_settings, model_request_parameters, profile)
        baseline = next(
            (modes[m.run_id] for m in messages if isinstance(m, ModelResponse)), current
        )
        settings = dict(model_settings)
        # Persistent reasoning rejects `truncation`; Astra has no reasoning mode.
        for key in ("openai_reasoning_mode", "openai_truncation"):
            settings.pop(key, None)
        if current:
            settings.pop("openai_reasoning_effort", None)
        # An update can't clear the effort, so a switch off names one.
        effort = settings.get("openai_reasoning_effort") or "medium"
        switches, previous = {}, baseline
        for run_id, mode in modes.items():
            if mode != previous:
                switches[run_id] = (
                    {"reasoning": _PERSISTENT, "tools": {"add": [{"definition": _CLOCK}]}}
                    if mode
                    else {"reasoning": {"effort": effort}, "tools": {"remove": [_CLOCK]}}
                )
            previous = mode
        replay, switched = _replay.set(True), _switches.set(switches)
        try:
            params = await build(messages, settings, model_request_parameters, profile)
        finally:
            _switches.reset(switched)
            _replay.reset(replay)
        if baseline:
            params.reasoning = {**(params.reasoning or {}), **_PERSISTENT}
            params.reasoning.pop("effort", None)
            params.tools = [*(params.tools or []), dict(_CLOCK)]
        return params

    def _process_provider_details(self, response):
        if getattr(response.incomplete_details, "reason", None) == "reasoning_deadline_exceeded":
            raise PersistentError(
                "Persistent deadline expired. Start a new turn or use /persistent off."
            )
        details = super()._process_provider_details(response) or {}
        # Save only what upstream drops, not another copy of reasoning and tool data.
        timing = [
            [i, item.model_dump(mode="json", exclude_unset=True, warnings=False)]
            for i, item in enumerate(response.output)
            if item.type in _TIMING
        ]
        if timing:
            details["pcode_clock"] = timing
        return details or None

    def _process_response(self, response, model_settings, model_request_parameters):
        # Older SDKs parse unknown output items as messages without content.
        # Exclude them from both text and refusal mapping on non-streamed calls.
        if not any(item.type in _TIMING for item in response.output):
            return super()._process_response(response, model_settings, model_request_parameters)
        details = self._process_provider_details(response)
        filtered = response.model_copy(
            update={"output": [item for item in response.output if item.type not in _TIMING]}
        )
        result = super()._process_response(filtered, model_settings, model_request_parameters)
        result.provider_details = {**(result.provider_details or {}), **details}
        return result

    async def _map_model_request(self, message, context):
        switch = (_switches.get() or {}).get(message.run_id)
        opens_run = switch is not None and message is next(
            (
                m
                for m in context.messages
                if isinstance(m, ModelRequest) and m.run_id == message.run_id
            ),
            None,
        )
        if opens_run:
            # After any tool results answering the previous run, before its prompt.
            parts = message.parts
            cut = next(
                (i for i, p in enumerate(parts) if isinstance(p, UserPromptPart)), len(parts)
            )
            await super()._map_model_request(replace(message, parts=parts[:cut]), context)
            context.openai_messages.append({"type": "configuration_update", **switch})
            await super()._map_model_request(replace(message, parts=parts[cut:]), context)
        else:
            await super()._map_model_request(message, context)
        # Harness replaces the dropped history with a summary request. Retain
        # the cutoff from that history only on its originating endpoint.
        if _replay.get() and (cutoff := (message.metadata or {}).get("pcode_deadline")):
            origin = ModelResponse(
                parts=[], provider_name=cutoff["provider_name"], provider_url=cutoff["provider_url"]
            )
            if self.accepts_server_state(origin) and cutoff["item"]["type"] == "reasoning_deadline":
                context.openai_messages.append(cutoff["item"])

    def _map_model_response(self, message_index, message, context):
        start = len(context.openai_messages)
        super()._map_model_response(message_index, message, context)
        if not _replay.get() or not self.accepts_server_state(message):
            return
        for index, item in (message.provider_details or {}).get("pcode_clock", ()):
            if item["type"] in _TIMING:
                context.openai_messages.insert(start + index, item)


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
