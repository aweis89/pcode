"""`ClaudeWorkspace`: the directory a `claude:` request's CLI runs in."""

from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager
from dataclasses import replace
from pathlib import Path
from typing import Any

from pydantic_ai import RunContext
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.models import Model, ModelRequestContext, ModelRequestParameters, StreamedResponse
from pydantic_ai.models.wrapper import WrapperModel

from pcode.models import OWN_LOOP_PROVIDERS

# Model setting carrying the workspace the CLI runs in (see `ClaudeWorkspace`).
CWD_SETTING = "pcode_claude_cwd"
# Model setting: False for runs whose finished process should stop on release
# instead of lingering idle or evicting the conversation's warm process (session
# titles, local advisors, `/btw` asides, delegated workers). Defined here rather
# than in `model.py` so lightweight capabilities never import the Anthropic SDK.
KEEP_WARM_SETTING = "pcode_claude_keep_warm"
# Systems whose agent CLI runs in a directory.
CLI_SYSTEMS = OWN_LOOP_PROVIDERS | {"claude"}


class _KeepWarmModel(WrapperModel):
    """Bind `keep_warm=False` around `request` and `request_stream` in the calling task.

    Streamed runs open `request_stream` lazily in the consumer task rather than
    the `wrap_model_request` task, so wrapping the serving model ensures any
    nested `ClaudeModel` candidate (inside `FailoverModel` or `WrapperModel`)
    sees `current_keep_warm() == False` without leaking Claude settings to
    non-Claude providers.
    """

    async def request(
        self,
        messages,
        model_settings,
        model_request_parameters: ModelRequestParameters,
    ):
        from pcode.claude_sdk import session_pool

        token = session_pool.bind_keep_warm(False)
        try:
            return await self.wrapped.request(messages, model_settings, model_request_parameters)
        finally:
            session_pool.unbind_keep_warm(token)

    @asynccontextmanager
    async def request_stream(
        self,
        messages,
        model_settings,
        model_request_parameters: ModelRequestParameters,
        run_context: RunContext[Any] | None = None,
    ) -> AsyncGenerator[StreamedResponse]:
        from pcode.claude_sdk import session_pool

        token = session_pool.bind_keep_warm(False)
        try:
            async with self.wrapped.request_stream(
                messages, model_settings, model_request_parameters, run_context
            ) as response_stream:
                # Reset before `yield`: `ClaudeModel.request_stream` captures
                # `keep_warm` before yielding, and resetting here prevents a
                # cross-context `ValueError` if the generator is finalized in
                # another `Context` on interruption.
                session_pool.unbind_keep_warm(token)
                token = None
                yield response_stream
        finally:
            if token is not None:
                session_pool.unbind_keep_warm(token)


def disable_keep_warm_wrapper(model: Model) -> Model | None:
    """Wrap `model` so nested `ClaudeModel` calls see `current_keep_warm() == False`."""
    cur: object = model
    seen: set[int] = set()
    while cur is not None and id(cur) not in seen:
        if isinstance(cur, _KeepWarmModel):
            return None
        seen.add(id(cur))
        cur = getattr(cur, "wrapped", None)
    return _KeepWarmModel(model)


class ClaudeWorkspace(AbstractCapability):
    """Run `claude:` requests' CLI in the agent's workspace.

    The CLI tells the model its working directory, and keeps transcripts per
    directory; pcode's process directory is not the workspace in worktree mode.
    A `fallback` one yields to any other: sub-agents get the parent's as a
    fallback, and an isolated worker's own checkout must win whatever the order.
    Setting `keep_warm=False` opts `claude:` runs out of staying warm after
    their final answer (while still reusing their live process across tool
    rounds within the run), and `wrap_run` reaps any parked process left behind
    if the run ends or cancels mid-tool.
    """

    def __init__(self, workspace: Path, *, fallback: bool = False, keep_warm: bool = True) -> None:
        self.workspace = Path(workspace)
        self.fallback = fallback
        self.keep_warm = keep_warm

    async def before_model_request(
        self, ctx: RunContext, request_context: ModelRequestContext
    ) -> ModelRequestContext:
        if request_context.model.system not in CLI_SYSTEMS:
            return request_context
        settings = request_context.model_settings or {}
        if self.fallback and CWD_SETTING in settings:
            return request_context
        return replace(
            request_context, model_settings={**settings, CWD_SETTING: str(self.workspace)}
        )

    def get_wrapper_model(self, model: Model) -> Model | None:
        if self.keep_warm:
            return None
        return disable_keep_warm_wrapper(model)

    async def wrap_model_request(
        self, ctx: RunContext, *, request_context: ModelRequestContext, handler
    ):
        from pcode.claude_sdk import session_pool

        run_id = getattr(ctx, "run_id", None)
        run_token = session_pool.bind_run(run_id) if run_id else None
        warm_token = session_pool.bind_keep_warm(False) if not self.keep_warm else None
        try:
            return await handler(request_context)
        finally:
            if warm_token is not None:
                session_pool.unbind_keep_warm(warm_token)
            if run_token is not None:
                session_pool.unbind_run(run_token)

    async def wrap_run(self, ctx: RunContext, *, handler):
        run_id = getattr(ctx, "run_id", None)
        if not run_id:
            return await handler()
        try:
            return await handler()
        finally:
            from pcode.claude_sdk import session_pool

            session_pool.drop_parked_for_run(run_id)
