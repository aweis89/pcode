"""Mark where each model response ends, so the journal can say when the model stopped.

The event stream reports parts and tool calls but not the end of a response.
`after_model_request` fires once per response on every provider, after any
settling the provider's adapter does, so that is where the boundary is read.
"""

from dataclasses import dataclass
from typing import Any

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.messages import CapabilityEvent, ModelResponse, ToolCallPart
from pydantic_ai.models import ModelRequestContext
from pydantic_ai.tools import RunContext

from pcode.fallback_chains import unwrap_failover
from pcode.models import is_swapped


@dataclass(kw_only=True)
class ResponseEnded(CapabilityEvent, namespace="pcode_response", name="ended"):
    finish_reason: str = ""
    tool_calls: int = 0
    state: str = "complete"
    provider: str = ""
    model: str = ""
    requested: str = ""


@dataclass
class ResponseBoundary(AbstractCapability):
    """Emit `ResponseEnded` for each response of the conversation's own run."""

    async def after_model_request(
        self,
        ctx: RunContext[Any],
        *,
        request_context: ModelRequestContext,
        response: ModelResponse,
    ) -> ModelResponse:
        provider, served = response.provider_name or "", response.model_name or ""
        requested = unwrap_failover(request_context.model).model_name
        await ctx.emit(
            ResponseEnded(
                finish_reason=response.finish_reason or "",
                # `isinstance`, not exact type: Pydantic AI narrows calls to
                # typed subclasses (`read_file`, `grep`, ...). A provider-run
                # `NativeToolCallPart` is a sibling class, so it stays uncounted:
                # it has already run by the time its response ends.
                tool_calls=sum(isinstance(part, ToolCallPart) for part in response.parts),
                state=response.state,
                provider=provider,
                model=served,
                requested=requested if is_swapped(provider, requested, served) else "",
            )
        )
        # A filter, not a listener: returning None would replace the response.
        return response
