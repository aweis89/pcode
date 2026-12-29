"""Which model a session is on, how it got there, and which one its next request goes to.

`SessionModel` is a collaborator of `SessionController`, which holds one as
`controller.session_model`. The user's own choices (`/model`, `/team`), a rate
limit moving a turn to a backup, and another conversation being opened all meet
here, so it is the only place that assigns the model, what a limit moved it off,
the team and the model answering. At which effort a model runs is
`controller.effort` (`pcode.session_effort`); the pickers and the `/team` and
`/chain` commands are `pcode.model_commands`.

A failover happens in two steps. The running turn reaches a backup and says so
(`failed_over`): the session is on it at once, while the runtime's agent is still
the old model's, which is `adopting`. When the turn ends `adopt_failover` builds
the backup's agent, or gives the old choice back. Whatever the user picks, or
opens, in between wins: each such choice raises `generation`, and a failover
only counts for the generation its turn started in.
"""

from __future__ import annotations

import asyncio
import threading
from contextlib import suppress
from dataclasses import dataclass, replace
from typing import TYPE_CHECKING

from pcode.aside import SideTarget
from pcode.error_report import error_message
from pcode.preferences import (
    apply_thinking,
    default_session_model,
    load_preferences,
    record_recent_provider,
)

if TYPE_CHECKING:
    from pcode.auto_model import AutoPick
    from pcode.controller import SessionController
    from pcode.session_effort import OwnEffort
    from pcode.sessions import SessionInfo
    from pcode.teams import Team


@dataclass(frozen=True)
class Choice:
    """A model spec, and the one a rate limit moved the session off to get there."""

    model: str | None = None
    # Set only by a failover: a model the user picks stands on its own.
    fallback_from: str | None = None


@dataclass(frozen=True)
class Replaced:
    """What a failover gives back if the backup it moved to cannot be adopted."""

    choice: Choice
    effort: OwnEffort


def scope(saved: bool) -> str:
    """Which sessions a choice reaches, for the note about it."""
    return "Also saved for new sessions." if saved else "This session only."


class SessionModel:
    """Chooses the session's model, and keeps every record of the choice agreeing."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        self._choice = Choice()
        # The choice a failover replaced, while the runtime's agent is still that
        # one's; None when the agent is the choice's own.
        self._replaced: Replaced | None = None
        self._generation = 0
        # The model team in use, picked with /model team:NAME: the session then
        # runs on its lead. It stays through a failover; any other pick drops it.
        self._team: Team | None = None
        # What Auto chose and why, when the user left the choice to it. It stays
        # through a failover, so a new conversation picks again; any other pick drops it.
        self._auto: AutoPick | None = None
        # (session model, the other model answering for it); see `served`.
        self._served: tuple[str | None, str | None] = (None, None)
        # The `$MODEL`/`+EFFORT` target of the running turn, if it has one.
        self._turn_target: SideTarget | None = None

    @property
    def view(self):
        return self.controller.view

    @property
    def runtime(self):
        return self.controller.runtime

    # --- What is in use ---

    @property
    def model(self) -> str | None:
        """The session's model spec: what its next request goes to."""
        return self._choice.model

    @property
    def fallback_from(self) -> str | None:
        """The model a rate limit moved the session off, until the user picks one."""
        return self._choice.fallback_from

    @property
    def team(self) -> Team | None:
        return self._team

    @property
    def auto(self) -> AutoPick | None:
        """What Auto chose for this session, or None when the user picked the model."""
        return self._auto

    @property
    def adopting(self) -> bool:
        """Whether a failover moved the session while its agent is still the old model's."""
        return self._replaced is not None

    @property
    def generation(self) -> int:
        """Counts the user's choices, so a failover can tell whether one came after it."""
        return self._generation

    @property
    def served(self) -> str | None:
        """The model answering for this session when the provider swapped its own for it.

        Tied to the model it answered for, so choosing another clears it.
        """
        model, served = self._served
        return served if model == self.model else None

    @property
    def requested(self):
        """The model a request goes to now, as the agent holds it when the agent is current."""
        if self.adopting and self.model:
            return self.model
        return getattr(getattr(self.runtime, "agent", None), "model", None)

    # --- Starting a session, and opening another conversation ---

    def start_on(self, model: str | None, saved: SessionInfo | None = None) -> None:
        """Begin on `model`, with what `saved` recorded about it if it is that session's own."""
        own = saved is not None and saved.model == model
        self._replaced = None
        self._choice = Choice(model, saved.rate_limit_fallback_from if own else None)
        self._team = None
        self._auto = None
        if own and saved.auto:
            from pcode.auto_model import AutoPick

            self._auto = AutoPick.from_dict(saved.auto)
        if own and saved.team:
            from pcode.teams import Team  # Imports the agent framework.

            self._team = Team.from_dict(saved.team)
        if saved is not None:
            self._served = (saved.model, saved.served_model)

    async def expand_auto(self) -> None:
        """Choose the model of a session that starts on `auto`, before its agent is built.

        Without a subscription to choose from it starts on the saved plain model.
        """
        from pcode.auto_model import is_auto, pick

        if not is_auto(self.model):
            return
        generation = self._generation
        try:
            chosen = await asyncio.to_thread(pick)
        except ValueError as error:
            fallback = str(load_preferences().get("model") or "").strip()
            if not fallback:
                raise
            self._choice = Choice(fallback)
            self.view.warning(f"{error} Starting on {fallback}.")
            return
        if self._generation != generation:
            return
        self._auto = chosen
        self._choice = Choice(chosen.model)
        self.view.session_changed()
        self._tell(self._note(chosen.model))

    def expand_team(self) -> None:
        """Expand the team a session starts on, before its agent is built.

        A `team:NAME` model (`-m` or resolved from the saved `team` default by
        `default_startup_model`) runs on the team's lead. If a saved default
        team no longer exists on disk, it is dropped from defaults and falls
        back to the saved plain `model` with a warning. A resumed session on
        its saved model gets back the team snapshot it recorded; an explicit
        plain model (`-m <lead>` or task model) stays plain.
        """
        from pcode.teams import TEAM_PREFIX, Team, get_team, is_team_spec, parse_team_name

        controller = self.controller
        model = self.model or ""
        if controller.conductor_mode:
            if is_team_spec(model):
                raise ValueError(
                    "Conductor uses a single model; model teams are for project sessions."
                )
            self._team = None
            return
        if is_team_spec(model):
            name = parse_team_name(model) or ""
            team = get_team(name)
            if team is not None:
                self._choice, self._team = replace(self._choice, model=team.lead), team
                return
            preferences = load_preferences()
            saved_team = str(preferences.get("team") or "").strip().removeprefix(TEAM_PREFIX)
            fallback = str(preferences.get("model") or "").strip()
            if saved_team == name and fallback and not is_team_spec(fallback):
                self.view.warning(
                    f"The saved team {TEAM_PREFIX}{name} no longer exists; starting on {fallback}."
                )
                controller.persist_defaults(team=None)
                self._choice, self._team = replace(self._choice, model=fallback), None
                return
            if saved_team == name:
                controller.persist_defaults(team=None)
            raise ValueError(f"Unknown model team: {TEAM_PREFIX}{name}. List with /team.")
        saved = controller._saved_session
        if controller.resuming and saved is not None:
            self._team = Team.from_dict(saved.info.team) if saved.info.model == model else None

    def conversation_restored(self, info: SessionInfo) -> None:
        """The first runtime has restored its saved session: take back what that recorded."""
        if self.fallback_from is None and info.model == self.model:
            self._choice = replace(self._choice, fallback_from=info.rate_limit_fallback_from)
        self._served = (info.model, info.served_model)

    def conversation_opened(self, info: SessionInfo, *, retired: bool) -> None:
        """Another saved session is running here now, on the model `info` names.

        `retired` says its own model is gone and `info` names a substitute,
        which carries on without the team.
        """
        from pcode.teams import Team

        self._generation += 1
        self._replaced = None
        self._choice = Choice(info.model, None if retired else info.rate_limit_fallback_from)
        self._served = (info.model, info.served_model)
        self.set_team(None if retired else Team.from_dict(info.team))
        from pcode.auto_model import AutoPick

        self._set_auto(None if retired else AutoPick.from_dict(info.auto))

    def conversation_ended(self) -> None:
        """An empty conversation follows (/new, /delete): nothing has answered in it yet."""
        self._served = (None, None)

    async def repick(self) -> None:
        """Let Auto choose again for the empty conversation that follows, if it chose the last."""
        from pcode.auto_model import AUTO

        if self._auto is None:
            return
        try:
            await self.activate(AUTO)
        except Exception as error:  # noqa: BLE001 - the model in use still works.
            self.view.warning(
                f"Auto could not pick again, so this stays on {self.model}: {error_message(error)}"
            )

    # --- The user's choice ---

    async def switch(self, model: str, *, save: bool = False) -> None:
        """Adopt a model now, even mid-turn: the turn's next request goes to it.

        It is this session's alone unless `save` makes it the default for new ones.

        A running turn follows the runtime's agent between requests (see
        `live.FollowAgent`), so the switch lands where steering does. The
        request in flight keeps its model; a `$MODEL` or `+EFFORT` turn keeps
        its own to the end.
        """
        # Read before the agent is built: the turn can end, or another start,
        # while it is.
        previous, borrowed = self.model, self._turn_target
        running = self.controller.turns.running
        await self.activate(model, save=save)
        self.controller.model_commands.record_use()
        if running and self.controller.turns.running and self.model != previous:
            chosen = self.model if self._auto is not None else model
            self.view.note(
                f"This turn stays on {borrowed.model or previous}; the next one uses {chosen}."
                if borrowed is not None
                else f"The request in flight finishes on {previous}; the next one uses {chosen}."
            )

    async def activate(self, model: str, *, save: bool = False) -> None:
        """Run the conversation on `model` from its next request.

        A `team:NAME` runs it on the team's lead and makes the team the
        session's; any other model drops the team. `auto` runs it on the model
        Auto picks now.
        """
        from pcode.auto_model import is_auto, pick
        from pcode.live import AgentRuntime
        from pcode.teams import is_team_spec, resolve_team

        controller = self.controller
        auto = None
        if is_auto(model):
            if controller.conductor_mode:
                raise ValueError("Conductor uses a single model; Auto is for project sessions.")
            generation = self._generation
            auto = await asyncio.to_thread(pick)
            if self._generation != generation:
                return  # Another choice was made while the plans were read.
            model = auto.model
        if is_team_spec(model):
            if controller.conductor_mode:
                raise ValueError(
                    "Conductor uses a single model; model teams are for project sessions."
                )
            team = await asyncio.to_thread(resolve_team, model)
            model = team.lead
        else:
            team = None
        recovering = controller.startup_error is not None
        starting = recovering or (controller.starts_on_model and not self.model)
        # While adopting, the agent is still the old model's, so even the backup's
        # own name needs one built.
        if model == self.model and not recovering and not self.adopting:
            self._confirm(team, auto, save=save)
            return
        # Construct first: a missing provider/login must leave the old session intact.
        agent = await controller.build_agent(model, load_extensions=starting)
        factory = controller.session_factory_for(model)
        if recovering:
            await controller.start_runtime(AgentRuntime(agent, controller._saved_session))
        if isinstance(self.runtime, AgentRuntime):
            self._record(Choice(model))
            controller.use_agent(agent, factory)
        elif starting:
            await controller.start_runtime(AgentRuntime(agent, session_factory=factory))
        else:
            controller.runtime = AgentRuntime(agent, session_factory=factory)
        if self.model is not None and model != self.model:
            controller.effort.forget()
        self._generation += 1
        self._replaced = None
        self._choice = Choice(model)
        controller.auth_retry.clear()
        self.set_team(team)
        self._set_auto(auto)
        await self.runtime.refresh_context()
        controller._persist_session_context()
        # A first model has no default to differ from, so it becomes it. A
        # Conductor has one model of its own, always saved.
        save = save or controller.conductor_mode or not default_session_model()
        if save:
            self.save_default()
        else:
            # Best effort: it only orders the /model list, recently used first.
            with suppress(OSError, ValueError):
                record_recent_provider(model)
        controller.model_activated(
            saving=factory is not None, starting=starting, recovering=recovering
        )
        self.view.session_changed()
        self._tell(f"{self._note(model)} {self._scope(save)}")
        controller.show_startup_context()
        controller.warn_without_credentials()

    def _confirm(self, team: Team | None, auto: AutoPick | None, *, save: bool) -> None:
        """The model in use was picked again: a backup becomes the user's own choice."""
        from pcode.live import AgentRuntime

        self._generation += 1
        was_fallback = self.fallback_from is not None
        changed = team != self._team or auto != self._auto
        self._choice = Choice(self.model)
        if was_fallback and isinstance(self.runtime, AgentRuntime):
            saved = self.runtime.session
            if saved is not None and saved.info.rate_limit_fallback_from is not None:
                saved.info.rate_limit_fallback_from = None
                with suppress(OSError):
                    saved.save_info(touch=False)
        self.set_team(team)
        self._set_auto(auto)
        if save := save or self.controller.conductor_mode:
            self.save_default()
        if was_fallback or changed or save:
            self.view.session_changed()
            self._tell(f"{self._note(self.model)} {self._scope(save)}")
        elif auto is not None:
            self._tell(self._note(self.model))
        else:
            self.view.flash(f"Already using {team.spec if team else self.model}.")

    def _record(self, choice: Choice) -> None:
        """Write `choice` to the session's manifest, which is left as it was if that fails."""
        saved = self.runtime.session
        if saved is None:
            return
        info = saved.info
        before = info.model, info.rate_limit_fallback_from, info.served_model, info.effort
        if choice.model != info.model:
            info.effort = None  # It was the level for the model left.
        info.model, info.rate_limit_fallback_from = choice.model, choice.fallback_from
        info.served_model = None
        try:
            saved.save_info()
        except OSError:
            info.model, info.rate_limit_fallback_from, info.served_model, info.effort = before
            raise

    def save_default(self) -> None:
        """Start new sessions on this choice, with the team (or none) and effort beside it.

        Auto is saved beside `model`, which stays the user's own: it leads Auto's order.
        """
        updates: dict[str, str | None] = {"model": self.model}
        # Conductor keeps its own model; teams and Auto are for project sessions.
        if not self.controller.conductor_mode:
            saved = load_preferences()
            if self._team or saved.get("team"):
                updates["team"] = self._team.name if self._team else None
            if self._auto is not None:
                updates["auto_model"] = "on"
                if saved.get("model"):
                    del updates["model"]
            elif saved.get("auto_model") == "on":
                updates["auto_model"] = "off"
        self.controller.persist_defaults(**updates)
        with suppress(OSError, ValueError):
            self.controller.effort.save_default()

    def _tell(self, text: str) -> None:
        """Confirm the user's own pick in passing, but keep why Auto made one."""
        show = self.view.flash if self._auto is None else self.view.note
        show(text)

    def _note(self, model: str) -> str:
        if self._auto is not None:
            return f"Auto picked {model}. {self._auto.reason}."
        team = self._team
        if team is None:
            return f"Model: {model}."
        return f"Team {team.spec}: {team.lead} leads; workers run on {team.worker}."

    def _scope(self, saved: bool) -> str:
        """Which sessions the choice reaches, and what new ones start on when that is Auto."""
        if (
            not saved
            and not self.controller.conductor_mode
            and load_preferences().get("auto_model") == "on"
        ):
            if self._auto is not None:
                return "New sessions start on Auto too."
            return "This session only; new sessions still start on Auto."
        return scope(saved)

    # --- Auto and the team ---

    def _set_auto(self, auto: AutoPick | None) -> None:
        """Record in the session's manifest whether, and why, Auto chose its model."""
        self._auto = auto
        session = getattr(self.runtime, "session", None)
        info = getattr(session, "info", None)
        value = auto.as_dict() if auto else None
        if info is None or getattr(info, "auto", None) == value:
            return
        info.auto = value
        with suppress(OSError):
            session.save_info(touch=False)

    def leave_auto(self) -> None:
        """Keep the model Auto chose as the user's own, in this session."""
        # Not a new `generation`: a failover under way still has its agent to adopt.
        self._set_auto(None)

    def set_team(self, team: Team | None) -> None:
        """Make `team` the session's (None for none), recorded in its manifest at once."""
        self._team = team
        if hasattr(self.runtime, "team"):
            self.runtime.team = team
        session = getattr(self.runtime, "session", None)
        info = getattr(session, "info", None)
        value = team.as_dict() if team else None
        if info is None or getattr(info, "team", None) == value:
            return
        info.team = value
        with suppress(OSError):
            session.save_info(touch=False)

    def leave_team(self) -> None:
        """Drop the team and stay on its lead, in this session."""
        self.set_team(None)

    # --- A turn's own model, and a rate limit moving it ---

    def turn_started(self, target: SideTarget | None) -> None:
        """A turn runs, on `target` alone when it named a `$MODEL` or `+EFFORT`."""
        self._turn_target = target

    def turn_ended(self) -> None:
        self._turn_target = None

    def failed_over(self, generation: int, from_spec: str, to_spec: str) -> None:
        """The turn started in `generation` now runs on backup `to_spec`: show the session on it."""
        if self._generation != generation:
            return
        if not to_spec or to_spec == self.model:
            return
        from pcode.auto_model import forget_usage

        # Beside the loop: it takes a file lock.
        threading.Thread(target=forget_usage, args=(from_spec,), daemon=True).start()
        # A turn can move twice; what it gives back is where it started.
        effort = self.controller.effort.forget()
        self._replaced = self._replaced or Replaced(self._choice, effort)
        self._choice = Choice(to_spec, from_spec)
        self.view.session_changed()
        self.view.redraw()

    async def adopt_failover(self, generation: int) -> None:
        """Give the session's agent the backup its turn ended on, if it moved to one.

        Leaves the user's saved default preference (`preferences.json`) untouched while
        updating the live runtime, `session.json`, and UI so subsequent prompts go
        straight to the fallback model.
        """
        from pcode.live import AgentRuntime

        if not self.adopting or self._generation != generation:
            return
        controller = self.controller
        model = self.model
        try:
            agent = await controller.build_agent(model, load_extensions=True)
        except Exception as error:  # noqa: BLE001 - adoption failure must not break a completed turn.
            if self._generation != generation:
                return
            self._give_back()
            self.view.warning(
                f"Could not switch session to fallback model {model}: {error_message(error)}"
            )
            return
        except BaseException:
            if self._generation == generation:
                self._give_back()
            raise
        if self._generation != generation:
            retire = getattr(agent.model, "retire", None)
            if callable(retire):
                retire()
            return
        live = isinstance(self.runtime, AgentRuntime)
        if live:
            with suppress(OSError):
                self._record(self._choice)
            controller.use_agent(agent, controller.session_factory_for(model))
        self._replaced = None
        if live:
            await self.runtime.refresh_context()
            if self._generation != generation:
                return
        controller._persist_session_context()
        self.view.session_changed()

    def _give_back(self) -> None:
        """Return to the choice a failover replaced, whose agent the runtime still has."""
        replaced, self._replaced = self._replaced, None
        self._choice = replaced.choice
        self.controller.effort.restore(replaced.effort)
        # A thinking mode chosen meanwhile was not applied to it.
        if (agent := getattr(self.runtime, "agent", None)) is not None:
            apply_thinking(agent, self.model, self.controller.activity.thinking_mode)
        self.view.session_changed()

    # --- What answers ---

    def response_ended(self, event) -> None:
        """Show which model answered when it is not the session's, and when it is again."""
        from pcode.accounts import strip_profile
        from pcode.fallback_chains import is_chain_spec

        # A `$MODEL` turn runs on its own choice, which says nothing about the session's.
        if not self.model or not event.model or self._turn_target is not None:
            return
        if not is_chain_spec(self.model):
            # A swap of the model /model just switched away from, still in flight.
            asked = f"{event.provider}:{event.requested}"
            if event.requested and asked != strip_profile(self.model):
                return
        served = f"{event.provider}:{event.model}" if event.requested else None
        # Checked apart from what is shown: a new session's file starts without it.
        saved = getattr(self.runtime, "session", None)
        if (
            saved is not None
            and saved.info.model == self.model
            and saved.info.served_model != served
        ):
            saved.info.served_model = served
            with suppress(OSError):
                saved.save_info(touch=False)
        if served != self.served:
            self._served = (self.model, served)
            self.view.session_changed()

    # --- `$MODEL` targets, for a turn or a side question ---

    def qualified(self, target: SideTarget) -> SideTarget:
        """`target` with a bare model name put under this session's provider.

        Done before anything else reads the name (an `ask_host` model), so a bare name for the
        conversation's own model shares its cache and its effort is judged on
        the real provider. See `pcode.models.qualify_model`; `side_model`
        applies the same rule and its fallback to anything still bare.
        """
        from pcode.models import qualify_model

        if not target.model:
            return target
        return replace(target, model=qualify_model(target.model, self.model))

    async def target_options(self, target: SideTarget) -> dict:
        """How a run asks `target`: `AgentRuntime.aside`/`stream` keyword arguments.

        Another model is resolved now, so a bad name fails before anything is
        sent. The conversation's own model needs nothing, or, at another
        effort, its settings with that effort applied, taken now so a later
        /effort cannot reach a run already asked. While `adopting`, the agent
        is not the session's model yet, so that is resolved instead of reusing
        the stale agent.
        """
        from pcode.agent import side_model, with_effort

        if target.model not in ("", self.model):
            resolved = await asyncio.to_thread(side_model, target.model, target.effort, self.model)
            return {"model": resolved}
        if self.adopting and self.model:
            effort = target.effort or self.controller.effort.for_model(self.model) or ""
            resolved = await asyncio.to_thread(side_model, self.model, effort, self.model)
            return {"model": resolved}
        if not target.effort:
            return {}
        agent = self.runtime.agent
        return {
            "settings": with_effort(self.model, agent.model, agent.model_settings, target.effort)
        }

    # --- An account or chain changing under the model ---

    def _to_rebuild(
        self,
        changed_provider: str | None,
        changed_profile: str | None,
        failover_only: bool,
    ) -> tuple[object, str, bool] | None:
        """Return `(agent, model_spec, is_failover)` when `agent.model` should be rebuilt.

        While `adopting`, that is still the model a limit moved the session off: the
        backup gets an agent of its own, and if it cannot, this one carries on.
        """
        agent = getattr(self.runtime, "agent", None)
        choice = self._replaced.choice if self._replaced is not None else self._choice
        current = choice.model or ""
        if agent is None or not current:
            return None
        from pcode.accounts import account_provider, parse_model_spec
        from pcode.fallback_chains import FailoverModel, is_chain_spec

        parsed = parse_model_spec(current)
        is_failover = (
            is_chain_spec(current) or parsed.is_wildcard or isinstance(agent.model, FailoverModel)
        )
        matches_single = False
        if not failover_only and not is_failover and changed_provider is not None:
            same_provider = account_provider(parsed.provider) == account_provider(changed_provider)
            if same_provider:
                if changed_profile is None:
                    matches_single = parsed.profile is None
                else:
                    matches_single = parsed.profile == changed_profile
        if not is_failover and not matches_single:
            return None
        return agent, current, is_failover

    def _rebuilt(self, agent, model) -> None:
        previous = agent.model
        agent.model = model
        if previous is not model:
            retire = getattr(previous, "retire", None)
            if callable(retire):
                retire()

    def _rebuild_failed(self, model: str, is_failover: bool, error: Exception) -> None:
        if is_failover:
            self.view.warning(
                f"Active model {model} could not be refreshed ({error}); "
                "switch models with /model or add an account."
            )

    def refresh(
        self,
        *,
        changed_provider: str | None = None,
        changed_profile: str | None = None,
        failover_only: bool = False,
    ) -> None:
        """Rebuild the agent's model if it depends on the account or chain that changed."""
        target = self._to_rebuild(changed_provider, changed_profile, failover_only)
        if target is None:
            return
        agent, current, is_failover = target
        from pcode.agent import resolve_model

        try:
            rebuilt = resolve_model(current)
        except Exception as error:
            self._rebuild_failed(current, is_failover, error)
            return
        self._rebuilt(agent, rebuilt)

    async def refresh_async(
        self,
        *,
        changed_provider: str | None = None,
        changed_profile: str | None = None,
        failover_only: bool = False,
    ) -> None:
        """`refresh` off the event loop, for `/login` and `/logout`."""
        target = self._to_rebuild(changed_provider, changed_profile, failover_only)
        if target is None:
            return
        agent, current, is_failover = target
        from pcode.agent import resolve_model

        try:
            rebuilt = await asyncio.to_thread(resolve_model, current)
        except Exception as error:
            self._rebuild_failed(current, is_failover, error)
            return
        self._rebuilt(agent, rebuilt)
