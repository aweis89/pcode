"""Who has the GUI Sandbox's apps, and telling the model when the user has used them.

Pcode.app reports what the user does (`gui_control`); the `gui_*` tools wait for a user who
took over, and say here when a wait ended early. The model hears about it at its next
request, as it does of finished jobs. If it stopped because of the take-over, the hand-back
starts the turn that carries on.

Imported at startup, so without the agent stack: see `app_control_notes` for its other half.
"""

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
RECORDING_ENDED = (
    " Your recording has ended, as taking over ends one. What it had is saved: `gui_record` with "
    "`stop` collects it. Once the apps are yours again, record again if the video still needs it."
)


class AppControl:
    def __init__(self) -> None:
        self.recorded(False)
        self._clear()

    def recorded(self, on: bool) -> None:
        """The agent started a recording, or has collected it."""
        self._recording = on
        self._recording_ended = False  # By a take-over, and not yet told.

    def _clear(self) -> None:
        self.held = False
        self._used = False  # Not yet told.
        self._told = False  # Once is enough until the agent acts there again.
        self._blocked = False  # The agent gave up waiting for a hand-back.
        self._blocked_run: str | None = None  # The run that did.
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
            self._recording_ended |= self._recording
            self._recording = False
        elif event == "released":
            self.held = self._told = False
            self._returned, self._blocked = self._blocked, False

    def gave_up_waiting(self, run_id: str | None = None) -> None:
        """The agent was told the user has the apps, and will hear when they don't."""
        self.held = self._blocked = True
        self._blocked_run = run_id

    def told_to_stop(self, run_id: str | None) -> bool:
        """Whether this very run gave up waiting, and the user still has the apps.

        A side question shares this state, and must not cost the main turn its own wait.
        """
        return self._blocked and run_id is not None and run_id == self._blocked_run

    def acted(self) -> None:
        """The app let the agent do something, so nobody holds it."""
        self.held = self._told = False

    def looked(self) -> None:
        """The agent has seen the apps as they are now: there is nothing left to tell it."""
        self._clear()

    def settle(self) -> None:
        """The user stopped the agent: a hand-back starts nothing."""
        self._blocked = self._returned = False

    def take_return(self) -> str | None:
        """The prompt for the turn a hand-back starts, once."""
        if not self._returned:
            return None
        self._returned = self._used = False
        self._told = True
        return self.with_recording(RETURNED)

    def take_note(self) -> str | None:
        """What the model should know at its next request, once."""
        if (note := self.take_return()) is not None:
            return note
        used, self._used = self._used, False
        if not used or self._told:
            note = self.with_recording("[pcode]")
            return None if note == "[pcode]" else note
        self._told = True
        return self.with_recording(TAKEN if self.held else USED)

    def told(self) -> None:
        """A tool's reply says what `take_note` would have."""
        if self._used or self._returned:
            self._told = True
        self._used = self._returned = False

    def with_recording(self, note: str) -> str:
        """`note`, plus that the agent's recording ended when they took over, said once."""
        ended, self._recording_ended = self._recording_ended, False
        return note + RECORDING_ENDED if ended else note


CONTROL = AppControl()
