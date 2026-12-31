"""Choosing models: the `/model` picker, `/team`, `/chain`, and the catalog they draw on.

`ModelCommands` is a collaborator of `SessionController`, which holds one as
`controller.model_commands`. Which model the session is on, and moving it to
another, is `controller.session_model`; chains and teams themselves are stored by
`pcode.fallback_chains` and `pcode.teams`. What the commands' arguments complete
to is `pcode.model_completions`, which an attached terminal runs too.
"""

from __future__ import annotations

import asyncio
from contextlib import suppress
from typing import TYPE_CHECKING

from filelock import Timeout

from pcode.preferences import SAVE_FLAG, SETTINGS

if TYPE_CHECKING:
    from pcode.controller import SessionController


class ModelCommands:
    """Lists models, and runs the commands that name them."""

    def __init__(self, controller: SessionController) -> None:
        self.controller = controller
        # The catalog as last read: (the session's model, when, the names).
        self._suggestions: tuple[str | None, float, list[str]] | None = None
        # What Auto would choose, as last worked out: (when, the choice).
        self._auto_choice: tuple[float, dict[str, str] | None] | None = None

    @property
    def view(self):
        return self.controller.view

    @property
    def session_model(self):
        return self.controller.session_model

    def forget_suggestions(self) -> None:
        """Read the catalog again next time: a chain, team or account changed."""
        self._suggestions = None
        self._auto_choice = None

    def record_use(self) -> None:
        """Count a use of the current choice, which the pickers list the most used of first."""
        from pcode import model_usage

        choice = self.choice
        # A Conductor has one model of its own, used however much it is.
        if not choice or self.controller.conductor_mode:
            return
        # Best effort: it only orders lists.
        with suppress(OSError, ValueError, Timeout):
            model_usage.record(choice)

    @property
    def choice(self) -> str | None:
        """The /model entry the session is on: `auto`, its team, or its model."""
        from pcode.auto_model import AUTO

        current = self.session_model
        if current.auto is not None:
            return AUTO
        return current.team.spec if current.team else current.model

    def auto_choice(self) -> dict[str, str] | None:
        """What Auto would choose by the usage last read, or None when it is not offered.

        Kept briefly: every push of the session's state asks.
        """
        from time import monotonic

        from pcode.auto_model import preview
        from pcode.models import active_providers

        cached = self._auto_choice
        if cached is None or monotonic() - cached[0] > 30:
            cached = self._auto_choice = (monotonic(), preview(active_providers(None)))
        return cached[1]

    async def select(self, argument: str) -> None:
        """Pick a model in the terminal, or switch directly when an argument is given.

        It is this session's alone; `--save` also starts new sessions on it, and
        by itself saves the model in use.
        """
        words = argument.split()
        save = SAVE_FLAG in words
        target = " ".join(word for word in words if word != SAVE_FLAG)
        if save and not target:
            if self.session_model.auto is not None:
                # Only the default changes: picking again could move this conversation.
                self.session_model.save_default()
                self.view.flash(
                    f"New sessions start on Auto. This one stays on {self.session_model.model}."
                )
                return
            target = self.choice or ""
        if target:
            await self.session_model.switch(target, save=save)
            return
        model = await self.pick(
            self.choice,
            teams=not self.controller.conductor_mode,
        )
        if model is not None:
            await self.session_model.switch(model)

    async def pick(self, current: str | None, *, teams: bool = False) -> str | None:
        """The /model picker over the reachable providers and configured chains.

        `teams` lists Auto and `team:NAME` entries first, for picking the session's model.
        """
        from pcode import auto_model
        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.models import active_providers, model_catalog
        from pcode.teams import TEAM_PREFIX, list_teams

        providers = await asyncio.to_thread(active_providers, self.session_model.model)
        await asyncio.to_thread(self.refresh_offered)
        chains = await asyncio.to_thread(list_chains)
        chain_entries = [f"{CHAIN_PREFIX}{name}" for name in chains]
        if teams:
            names = await asyncio.to_thread(list_teams)
            chain_entries = [*(f"{TEAM_PREFIX}{name}" for name in names), *chain_entries]
        auto = None
        if teams:
            self._auto_choice = None
            auto = await asyncio.to_thread(self.auto_choice)
        if auto:
            chain_entries.insert(0, auto_model.AUTO)
            # Not waited for: this list shows the last readings, a pick the new ones.
            await asyncio.to_thread(lambda: auto_model.refresh(auto_model.candidates()))
        if not providers and not chain_entries:
            self.view.note(
                "No active model providers. Use /login to sign in, "
                "set ANTHROPIC_API_KEY, run /login openai-codex, or export another "
                "provider's API key (see docs/providers.md). "
                "If model_providers is set, check that it allows an active provider."
            )
            return None
        from pcode.model_usage import frequent_first

        values = frequent_first([*chain_entries, *model_catalog(providers, current)], providers)
        picker_providers = set(providers) | {"chain"}
        if teams:
            picker_providers.add("team")
        return await self.view.choose_model(values, picker_providers, current)

    async def auto(self, argument: str) -> None:
        """`/auto`: what Auto prefers, what each plan has left, and what it would pick."""
        from pcode.auto_model import AUTO

        action, *rest = argument.split() or ["status"]
        action = action.lower()
        if action == "status" and not rest:
            await self._auto_status()
        elif action == "use" and rest in ([], [SAVE_FLAG]):
            await self.session_model.switch(AUTO, save=bool(rest))
        elif action == "off" and not rest:
            if self.session_model.auto is None:
                self.view.flash("Auto is not choosing this session's model.")
                return
            self.session_model.leave_auto()
            self.view.session_changed()
            self.view.flash(f"Staying on {self.session_model.model}. This session only.")
        elif action == "order" and rest:
            order = "" if rest == ["default"] else ",".join(rest)
            SETTINGS["auto_model_order"].validate("auto_model_order", order)
            if not self.controller.persist_defaults(auto_model_order=order):
                return
            self.forget_suggestions()
            self.view.session_changed()
            await self._auto_status()
        elif action == "order":
            await self._auto_status()
        else:
            raise ValueError(
                "Usage: /auto [status | use [--save] | off | order [MODEL ... | default]]"
            )

    async def _auto_status(self) -> None:
        from pcode import auto_model
        from pcode.preferences import default_startup_model

        found = await asyncio.to_thread(auto_model.survey)
        self._auto_choice = None
        chosen = auto_model.decide(found)
        current = self.session_model
        starts_on = await asyncio.to_thread(default_startup_model)
        if current.auto is not None:
            here = f"Auto picked {current.auto.model} ({current.auto.reason})"
            if current.model != current.auto.model:
                here += f", now on {current.model}"
        else:
            here = f"{current.model}, picked by you"
        lines = [
            f"This session: {here}",
            f"New sessions: {'Auto' if auto_model.is_auto(starts_on) else starts_on or 'not set'}",
            "",
            f"Auto takes the first model whose plan has {auto_model.RESERVE_PERCENT}% or more "
            "left, else the one with the most left:",
        ]
        for number, candidate in enumerate(found, 1):
            state = candidate.budget.text() if candidate.available else "not set up here"
            if candidate.available and candidate.budget.left is None and candidate.budget.error:
                state += f": {candidate.budget.error}"
            mark = "  <- picked next" if chosen and candidate.model == chosen.model else ""
            lines.append(f"  {number}. {candidate.model}: {state}{mark}")
        if not found:
            lines.append("  No subscriptions are set up. Sign in with /login.")
        lines += [
            "",
            "Change the order with /auto order MODEL ..., use it here with /auto use, or by "
            f"default with /auto use {SAVE_FLAG}. Any /model pick overrides it for this session.",
        ]
        self.view.note("\n".join(lines))

    async def teams(self, argument: str) -> None:
        """`/team`: list, add, show, remove, use, or leave model teams."""
        from pcode.teams import (
            TEAM_PREFIX,
            get_team,
            list_teams,
            remove_team,
            save_team,
            validate_team_name,
        )

        tokens = argument.split()
        action = tokens[0].lower() if tokens else "list"
        if action == "list":
            if len(tokens) > 1:
                raise ValueError("Usage: /team list")
            teams = list_teams()
            if not teams:
                self.view.note(
                    "No model teams configured. Add one with `/team add NAME LEAD WORKER`, "
                    "then pick it with `/model team:NAME` or `/team use NAME`."
                )
                return
            active = self.session_model.team.name if self.session_model.team else None
            lines = ["Model teams (lead -> worker; pick with /model team:NAME or /team use NAME):"]
            lines.extend(
                f"  {team.spec}: {team.lead} -> {team.worker}"
                + ("  (active)" if name == active else "")
                for name, team in teams.items()
            )
            self.view.note("\n".join(lines))
            return
        if action == "add":
            if len(tokens) != 4:
                raise ValueError("Usage: /team add NAME LEAD WORKER")
            name = tokens[1].removeprefix(TEAM_PREFIX)
            team = save_team(name, tokens[2], tokens[3])
            self.forget_suggestions()
            self.view.flash(f"Saved model team {team.spec}: {team.lead} -> {team.worker}.")
            # The session on this team takes the new definition now; others
            # take it when they pick the team again.
            if (
                self.session_model.team is not None
                and self.session_model.team.name == team.name
                and team != self.session_model.team
            ):
                await self.session_model.switch(team.spec)
            else:
                self.view.session_changed()
            return
        if action == "show":
            if len(tokens) != 2:
                raise ValueError("Usage: /team show NAME")
            name = tokens[1].removeprefix(TEAM_PREFIX)
            team = get_team(name)
            if team is None:
                raise ValueError(f"Unknown model team: {TEAM_PREFIX}{name}. List with /team.")
            self.view.note(f"{team.spec}\n  Lead: {team.lead}\n  Worker: {team.worker}")
            return
        if action in ("remove", "rm", "delete"):
            if len(tokens) != 2:
                raise ValueError("Usage: /team remove NAME")
            name = tokens[1].removeprefix(TEAM_PREFIX)
            removed = remove_team(name)
            self.forget_suggestions()
            if not removed:
                self.view.flash(f"No model team named {TEAM_PREFIX}{name}.")
                return
            note = f"Removed model team {TEAM_PREFIX}{name}."
            if self.session_model.team is not None and self.session_model.team.name == name:
                note += " This session keeps it until you pick another model."
            self.view.session_changed()
            self.view.flash(note)
            return
        if action == "use":
            if len(tokens) != 2:
                raise ValueError("Usage: /team use NAME")
            name = validate_team_name(tokens[1].removeprefix(TEAM_PREFIX))
            await self.session_model.switch(TEAM_PREFIX + name)
            return
        if action == "off":
            if len(tokens) != 1:
                raise ValueError("Usage: /team off")
            if self.session_model.team is None:
                self.view.flash("No model team is active.")
                return
            left = self.session_model.team
            self.session_model.leave_team()
            self.view.session_changed()
            self.view.flash(f"Left team {left.spec}; staying on {self.session_model.model}.")
            return
        raise ValueError(
            "Usage: /team [list | add NAME LEAD WORKER | show NAME | remove NAME | use NAME | off]"
        )

    def chains(self, argument: str) -> None:
        """`/chain`: list, add, show, or remove named model fallback chains."""
        from pcode.fallback_chains import (
            CHAIN_PREFIX,
            expand_failover_plan,
            get_chain,
            list_chains,
            remove_chain,
            save_chain,
        )
        from pcode.profiles import (
            DEFAULT_PROFILE_NAME,
            active_profile_fallback_models,
            active_profile_id,
            active_profile_name,
            set_profile_fallback_models,
        )

        tokens = argument.split()
        action = tokens[0].lower() if tokens else "list"
        if action == "list":
            if len(tokens) > 1:
                raise ValueError("Usage: /chain list")
            chains = list_chains()
            backups = active_profile_fallback_models()
            profile_label = active_profile_name() or DEFAULT_PROFILE_NAME
            if not chains and not backups:
                self.view.note(
                    "No fallback chains configured. "
                    "Add one with `/chain add NAME MODEL1 MODEL2 ...`, "
                    "then select it with `/model chain:NAME` or `$chain:NAME`, "
                    "or set rate-limit backups with `/chain backup set MODEL1 MODEL2 ...`."
                )
                return
            lines: list[str] = []
            if chains:
                lines.append(
                    "Fallback chains (use with /model chain:NAME, -m chain:NAME, or $chain:NAME):"
                )
                lines.extend(
                    f"  {CHAIN_PREFIX}{name}: {' -> '.join(members)}"
                    for name, members in chains.items()
                )
            if backups:
                if lines:
                    lines.append("")
                lines.append(f"Rate-limit backups ({profile_label}): {' -> '.join(backups)}")
            self.view.note("\n".join(lines))
            return
        if action in ("backup", "backups"):
            profile_id = active_profile_id()
            profile_label = active_profile_name() or DEFAULT_PROFILE_NAME
            if len(tokens) == 1:
                backups = active_profile_fallback_models()
                if not backups:
                    self.view.note(
                        f"No rate-limit backups configured for profile {profile_label}. "
                        "Set them with `/chain backup set MODEL1 [MODEL2 ...]` "
                        "or in Settings > Profiles."
                    )
                    return
                self.view.note(f"Rate-limit backups ({profile_label}): {' -> '.join(backups)}")
                return
            sub = tokens[1].lower()
            if sub == "clear":
                if len(tokens) != 2:
                    raise ValueError("Usage: /chain backup clear")
                set_profile_fallback_models(profile_id, [])
                self.view.flash(f"Cleared rate-limit backups for profile {profile_label}.")
                return
            models = tokens[2:] if sub == "set" else tokens[1:]
            if not models:
                raise ValueError("Usage: /chain backup [set MODEL1 [MODEL2 ...] | clear]")
            saved = set_profile_fallback_models(profile_id, models)
            self.view.flash(
                f"Saved rate-limit backups for profile {profile_label}: {' -> '.join(saved)}."
            )
            return
        if action == "add":
            if len(tokens) < 3:
                raise ValueError("Usage: /chain add NAME MODEL1 [MODEL2 ...]")
            name = tokens[1].removeprefix(CHAIN_PREFIX)
            models = tokens[2:]
            saved = save_chain(name, models)
            self.forget_suggestions()
            self.session_model.refresh()
            self.view.flash(f"Saved fallback chain {CHAIN_PREFIX}{name}: {' -> '.join(saved)}.")
            return
        if action == "show":
            if len(tokens) != 2:
                raise ValueError("Usage: /chain show NAME")
            name = tokens[1].removeprefix(CHAIN_PREFIX)
            members = get_chain(name)
            if members is None:
                raise ValueError(f"Unknown fallback chain: {CHAIN_PREFIX}{name}. List with /chain.")
            lines = [f"{CHAIN_PREFIX}{name}: {' -> '.join(members)}"]
            try:
                expanded = expand_failover_plan(f"{CHAIN_PREFIX}{name}")
            except ValueError as error:
                lines.append(f"Warning: {error}")
            else:
                specs = [c.spec for c in expanded]
                if specs != members:
                    lines.append(f"Expanded order: {' -> '.join(specs)}")
            self.view.note("\n".join(lines))
            return
        if action in ("remove", "rm", "delete"):
            if len(tokens) != 2:
                raise ValueError("Usage: /chain remove NAME")
            name = tokens[1].removeprefix(CHAIN_PREFIX)
            removed = remove_chain(name)
            self.forget_suggestions()
            if removed:
                self.view.flash(f"Removed fallback chain {CHAIN_PREFIX}{name}.")
            else:
                self.view.flash(f"No fallback chain named {CHAIN_PREFIX}{name}.")
            return
        raise ValueError(
            "Usage: /chain [list | add NAME MODEL1 MODEL2 ... | show NAME | remove NAME | "
            "backup [set MODEL1 ... | clear]]"
        )

    def suggestions(self) -> list[str]:
        """The /model picker's catalog plus configured teams and chains, kept briefly.

        The ones used most lead, then teams; a choice that needs one model
        (`$MODEL`, /advisor, chain members) leaves teams out with
        `teams.single_models`.
        """
        from time import monotonic

        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.model_usage import frequent_first
        from pcode.models import active_providers, model_catalog
        from pcode.teams import TEAM_PREFIX, list_teams

        cached = self._suggestions
        if cached is None or cached[0] != self.session_model.model or monotonic() - cached[1] > 30:
            teams = [f"{TEAM_PREFIX}{name}" for name in list_teams()]
            chains = [f"{CHAIN_PREFIX}{name}" for name in list_chains()]
            providers = active_providers(self.session_model.model)
            catalog = model_catalog(providers, self.session_model.model)
            models = frequent_first([*teams, *chains, *catalog], providers)
            cached = self._suggestions = (self.session_model.model, monotonic(), models)
        return cached[2]

    def refresh_offered(self) -> None:
        """Learn what the Antigravity and Grok Build accounts offer, unless known. Blocks."""
        from pcode import account_models
        from pcode.models import active_providers

        account_models.refresh(active_providers(self.session_model.model))
        self.forget_suggestions()
