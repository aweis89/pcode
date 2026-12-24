"""The reasoning effort a session runs at: `/effort`, `/persistent`, and a task's own level.

`/effort` changes this session alone, and is recorded in it; `--save` also makes the
level the default for the model in new sessions.

`SessionEffort` is a collaborator of `SessionController`, which holds one as
`controller.effort`. It owns what this session alone asks for. The levels saved
per model are `pcode.preferences`; the model itself is `controller.session_model`.
"""

from __future__ import annotations

from contextlib import suppress
from dataclasses import dataclass, replace
from typing import TYPE_CHECKING

from pcode.aside import SideTarget
from pcode.preferences import (
    EFFORTS,
    SAVE_FLAG,
    apply_effort,
    apply_thinking,
    current_effort,
    effort_for,
    effort_setting,
    effort_unavailable,
    load_preferences,
    save_model_effort,
    save_preferences,
    supports_persistent,
)

if TYPE_CHECKING:
    from pcode.controller import SessionController
    from pcode.sessions import SessionInfo


@dataclass(frozen=True)
class OwnEffort:
    """What one session asks for in place of the effort saved for its model."""

    # A started task's level (`effort:`), one picked with /effort, or the one
    # `/persistent off` returned to.
    level: str | None = None
    # Picked with /effort: the session keeps it like its model, through /new and a resume.
    chosen: bool = False
    # Persistent reasoning, on top of `level`: what turning it off goes back to.
    persistent: bool = False


class SessionEffort:
    """Says at which effort the session's model runs, and changes it."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        # Dropped by /effort, by another model, and by another conversation.
        self._own = OwnEffort()
        # The saved levels as first read here: another session saving a new one
        # must not reach this session when its agent is rebuilt.
        self._saved: dict[str | None, str | None] = {}

    @property
    def view(self):
        return self.controller.view

    @property
    def model(self) -> str | None:
        return self.controller.session_model.model

    @property
    def _agent(self):
        return getattr(self.controller.runtime, "agent", None)

    # --- The session's own level ---

    @property
    def own(self) -> str | None:
        """What this session asks for in place of the saved level, or None."""
        return "persistent" if self._own.persistent else self._own.level

    @property
    def restart_level(self) -> str | None:
        """Carry a session's fixed effort across host restart, never the opt-in."""
        return self._own.level

    def start_at(self, level: str | None) -> None:
        """Run this session at `level`, whatever is saved for its model."""
        self._own = OwnEffort(level or None)

    def forget(self) -> OwnEffort:
        """Back to the saved level, from the next agent built. Returns what `restore` takes back."""
        own, self._own = self._own, OwnEffort()
        return own

    def restore(self, own: OwnEffort) -> None:
        """The model `own` was for is back, its agent still running at it."""
        self._own = own

    @property
    def recorded(self) -> str | None:
        """What the session's manifest keeps, so a resume runs at it again.

        None for a started task's level, which was for its conversation, and for a
        Conductor, which has one saved effort of its own.
        """
        if self._own.chosen:
            return self._own.level
        if self._own.level or self.controller.conductor_mode:
            return None
        level = self.current()
        return level if level in EFFORTS else None

    def adopt(self, info: SessionInfo) -> None:
        """Take back the level picked in a saved session; one set for this start wins."""
        level = info.effort if info.model == self.model else None
        if level in EFFORTS and self._own.level in (None, level):
            self._own = replace(self._own, level=level, chosen=True)

    def _record(self) -> None:
        """Write the picked level to the manifest now, so a restart before a turn keeps it."""
        session = getattr(self.controller.runtime, "session", None)
        info = getattr(session, "info", None)
        if info is None or getattr(info, "effort", None) == self.recorded:
            return
        info.effort = self.recorded
        with suppress(OSError):
            session.save_info(touch=False)

    def conversation_ended(self) -> None:
        """A started task's effort was for its conversation; a level picked here stays."""
        if self.own is None:
            return
        self._own = replace(self._own, persistent=False) if self._own.chosen else OwnEffort()
        if self._agent is not None and self.model:
            apply_effort(self._agent, self.model, self.for_model(self.model) or "default")
            apply_thinking(self._agent, self.model, self.controller.activity.thinking_mode)

    # --- What runs at which level ---

    def for_model(self, model: str | None) -> str | None:
        """The effort to build `model`'s agent with: this session's own, else the saved one."""
        if self.own and (self.model is None or model == self.model):
            return self.own
        return self.saved(model)

    def saved(self, model: str | None) -> str | None:
        if self.controller.conductor_mode:
            return load_preferences().get("conductor_effort") or "default"
        if model not in self._saved:
            self._saved[model] = effort_for(model)
        return self._saved[model]

    def save_default(self) -> None:
        """Start new sessions on this model at the level in use, if that isn't so already."""
        level = self.current()
        if self.controller.conductor_mode or level not in EFFORTS:
            return
        if level != (effort_for(self.model) or "default"):
            save_model_effort(self.model, level)

    def tune(self, agent, model: str | None) -> None:
        """Set a newly built agent for `model` to its effort and the session's thinking mode."""
        apply_effort(agent, model, self.for_model(model))
        apply_thinking(agent, model, self.controller.activity.thinking_mode)

    def current(self) -> str:
        if not self.model:
            return "n/a"
        if self.controller.session_model.adopting:
            if effort_setting(self.model, None) is None:
                return "n/a"
            return self.for_model(self.model) or "default"
        return current_effort(self._agent, self.model)

    def reasoning_deadline(self) -> str:
        if self.current() != "persistent" or not self.controller.turn_running():
            return ""
        from pcode.compaction import reasoning_deadline

        context = self.controller.runtime.context
        if self.model.partition(":")[0].partition("@")[0] == "openai-codex":
            return context.codex_deadline
        cutoff = reasoning_deadline(self.controller.runtime.context_history or ())
        if cutoff and cutoff["run_id"] == context.run_id:
            return cutoff["item"]["deadline"]
        return ""

    def check(self, target: SideTarget) -> None:
        """Refuse an effort the way /effort refuses it, before anything starts.

        Rather than asking at an effort the provider would reject. The
        conversation's own model is judged on the object /effort judges, so
        one command cannot accept what the other refuses; another model is
        judged on its name, which is all that is known before `side_model`
        resolves it.
        """
        if not target.effort:
            return
        name = target.model or self.model
        own_agent = name == self.model and not self.controller.session_model.adopting
        resolved = getattr(self._agent, "model", None) if own_agent else None
        if effort_setting(name, resolved) is None:
            raise ValueError(effort_unavailable(name))

    # --- Changing it ---

    def arguments(self) -> tuple[str, ...]:
        return (*EFFORTS, "persistent") if supports_persistent(self.model) else EFFORTS

    def set_persistent(self, argument: str) -> None:
        """`/persistent [on|off]`; bare toggles."""
        if not supports_persistent(self.model):
            self.view.flash("Persistent mode requires GPT-6.3 Astra on OpenAI or Codex.")
            return
        if self._agent is None or self.controller.session_model.adopting:
            self.view.flash("Persistent mode is unavailable until the agent has started.")
            return
        current = self.current()
        active = current == "persistent"
        enable = argument == "on" if argument else not active
        if enable != active:
            # Another session can change the saved effort while this one runs.
            level = current if enable else self._own.level
            self._own = replace(self._own, level=level, persistent=enable)
            apply_effort(self._agent, self.model, self.for_model(self.model) or "default")
        self.view.flash(f"Effort: {self.current()} (this session only).")

    def set(self, argument: str) -> None:
        """`/effort [LEVEL] [--save]`; bare says what it is, `--save` alone saves that."""
        words = argument.lower().split()
        save = SAVE_FLAG in words
        value = " ".join(word for word in words if word != SAVE_FLAG)
        if save and not value and self.current() in EFFORTS:
            value = self.current()
        if value == "persistent":
            self.set_persistent("on")
            return
        agent = self._agent
        adopting = self.controller.session_model.adopting
        gated = (
            effort_setting(self.model, None) is None
            if adopting
            else (agent is not None and effort_setting(self.model, agent.model) is None)
        )
        usage = f"Usage: /effort {'|'.join(self.arguments())} [{SAVE_FLAG}]"
        if not value:
            self.view.flash(
                effort_unavailable(self.model) if gated else f"Effort: {self.current()}. {usage}"
            )
            return
        if value not in EFFORTS:
            self.view.flash(usage)
            return
        if agent is None:
            self.view.flash("Effort is unavailable until the agent has started.")
            return
        # `default` clears a level saved before the model was known to be gated,
        # so it stays allowed where setting one does not.
        if gated and value != "default":
            self.view.flash(effort_unavailable(self.model))
            return
        # Replace rather than mutate: a request already sent keeps its settings,
        # and a running turn's next request reads the new ones. While failover
        # adoption is pending, `agent` still belongs to the previous model; the
        # saved effort is applied as soon as the adopted agent is built.
        if not adopting:
            apply_effort(agent, self.model, value)
            apply_thinking(agent, self.model, self.controller.activity.thinking_mode)
        conductor = self.controller.conductor_mode
        # A Conductor has one effort of its own, always saved. A level saved for a
        # model that takes none is only ever cleared.
        self._own = OwnEffort() if conductor or gated else OwnEffort(value, chosen=True)
        self._record()
        save = save or conductor or gated
        if save:
            try:
                if conductor:
                    save_preferences(conductor_effort=value)
                else:
                    # Per model: raising effort on one must not raise it on the next.
                    save_model_effort(self.model, value)
                    self._saved[self.model] = value
            except OSError, ValueError:
                self.view.warning("Could not save defaults; this selection applies only here.")
                save = False
        if gated:
            self.view.flash(f"Cleared the saved effort; {self.model} has no effort control.")
            return
        scope = "saved for new sessions" if save else "this session only"
        self.view.flash(f"Effort: {self.current()} (next request, {scope}).")

    def adjust(self, direction: int) -> None:
        """One level up or down, for the editor's shortcuts."""
        levels = ("low", "medium", "high", "xhigh")
        current = self.current()
        if current == "persistent":
            if direction < 0:
                self.set("xhigh")
            return
        # The provider default is unspecified; use medium as the starting point.
        index = levels.index(current) if current in levels else 1
        self.set(levels[max(0, min(len(levels) - 1, index + direction))])
