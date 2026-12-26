"""Who has the GUI Sandbox's apps, and telling the model when the user has used them.

Pcode.app reports what the user does (`gui_control`); the `gui_*` tools wait for a user who
took over, and say here when a wait ended early. The model hears about it at its next
request, as it does of finished jobs. If it stopped because of the take-over, the hand-back
starts the turn that carries on.
"""

from pydantic_ai.capabilities import AbstractCapability
from pydantic_ai.messages import UserPromptPart

from pcode.steering import run_request

# The `source` the turn a hand-back started is journaled under: pcode wrote its prompt.
HANDBACK_SOURCE = "handback"

RETURNED = (
    "[pcode] The user handed the GUI Sandbox apps back. Take a fresh look (`gui_tree` or "
    "`gui_screenshot`), then carry on with what was waiting for them, if it is still wanted."
)
TAKEN = (
    "[pcode] The user has taken over the GUI Sandbox apps. Don't stop to wait for them: a "
    "`gui_*` call made now waits until they hand the apps back."
)
USED = (
    "[pcode] The user has used the GUI Sandbox apps themselves since you last did. Before you act "
    "there again, take a fresh look."
)


class AppControl:
    def __init__(self) -> None:
        self.held = False
        self._used = False  # Not yet told.
        self._told = False  # Once is enough until the agent acts there again.
        self._blocked = False  # The agent gave up waiting for a hand-back.
        self._returned = False  # It came.

    def report(self, event: str) -> None:
        """What the app saw: the user `used` the apps, they were `taken` or `released`, or
        they `closed` while taken."""
        if event == "closed":
            self.looked()
            return
        if event not in ("used", "taken", "released"):
            raise ValueError(f"Unknown GUI Sandbox event: {event}")
        self._used = True
        if event == "taken":
            self.held = True
        elif event == "released":
            self.held = self._told = False
            self._returned, self._blocked = self._blocked, False

    def gave_up_waiting(self) -> None:
        """The agent was told the user has the apps, and will hear when they don't."""
        self.held = self._blocked = True

    def acted(self) -> None:
        """The app let the agent do something, so nobody holds it."""
        self.held = self._told = False

    def looked(self) -> None:
        """The agent has seen the apps as they are now: there is nothing left to tell it."""
        self.__init__()

    def settle(self) -> None:
        """The user stopped the agent: a hand-back starts nothing."""
        self._blocked = self._returned = False

    def take_return(self) -> str | None:
        """The prompt for the turn a hand-back starts, once."""
        if not self._returned:
            return None
        self._returned = self._used = False
        self._told = True
        return RETURNED

    def take_note(self) -> str | None:
        """What the model should know at its next request, once."""
        if (note := self.take_return()) is not None:
            return note
        used, self._used = self._used, False
        if not used or self._told:
            return None
        self._told = True
        return TAKEN if self.held else USED


CONTROL = AppControl()


class AppControlNotes(AbstractCapability):
    async def before_model_request(self, ctx, request_context):
        if (note := CONTROL.take_note()) is not None:
            run_request(ctx, request_context).parts.append(UserPromptPart(note))
        return request_context
