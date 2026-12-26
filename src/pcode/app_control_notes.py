"""Tells the model, at its next request, what the user did with the GUI Sandbox's apps."""

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.messages import UserPromptPart

from pcode import app_control
from pcode.steering import run_request


class AppControlNotes(AbstractCapability):
    async def before_model_request(self, ctx, request_context):
        if (note := app_control.CONTROL.take_note()) is not None:
            run_request(ctx, request_context).parts.append(UserPromptPart(note))
        return request_context
