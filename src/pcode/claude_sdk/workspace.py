"""`ClaudeWorkspace`: the directory a `claude:` request's CLI runs in."""

from dataclasses import replace
from pathlib import Path

from pydantic_ai import RunContext
from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.models import ModelRequestContext

# Model setting carrying the workspace the CLI runs in (see `ClaudeWorkspace`).
CWD_SETTING = "pcode_claude_cwd"
# Model setting: False for runs whose finished process should stop on release
# instead of lingering idle or evicting the conversation's warm process (session
# titles, local advisors, `/btw` asides, delegated workers). Defined here rather
# than in `model.py` so lightweight capabilities never import the Anthropic SDK.
KEEP_WARM_SETTING = "pcode_claude_keep_warm"
# Systems whose agent CLI runs in a directory: `claude:` and `antigravity:`.
CLI_SYSTEMS = frozenset({"claude", "antigravity"})


def is_claude_model(model) -> bool:
    """Whether `model` (or a `FailoverModel`'s active candidate) is a `claude:` model."""
    system = getattr(model, "system", None)
    if system == "claude":
        return True
    if isinstance(system, str) and system.startswith("fallback:"):
        from pcode.fallback_chains import unwrap_failover

        return getattr(unwrap_failover(model), "system", None) == "claude"
    return False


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
        settings = request_context.model_settings or {}
        updates: dict[str, object] = {}
        if request_context.model.system in CLI_SYSTEMS and not (
            self.fallback and CWD_SETTING in settings
        ):
            updates[CWD_SETTING] = str(self.workspace)
        if not self.keep_warm and is_claude_model(request_context.model):
            updates[KEEP_WARM_SETTING] = False
        if not updates:
            return request_context
        return replace(request_context, model_settings={**settings, **updates})

    async def wrap_run(self, ctx: RunContext, *, handler):
        run_id = getattr(ctx, "run_id", None)
        if not run_id:
            return await handler()
        from pcode.claude_sdk import session_pool

        token = session_pool.bind_run(run_id)
        try:
            return await handler()
        finally:
            session_pool.unbind_run(token)
            session_pool.drop_parked_for_run(run_id)
