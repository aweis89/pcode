"""Completions for the arguments of `/model`, `/chain`, `/team` and `/subagents`.

`ModelCompletions` runs in the session's process and in a terminal attached to a
host alike: it reads only the session's model and catalog, which the host sends
with its state, and the chains and teams on this machine's disk. A host names the
method that completes a command (`remote.COMPLETERS`), so those names stay.
"""

from __future__ import annotations

from typing import Protocol

from pcode.preferences import SAVE_FLAG


class CatalogSession(Protocol):
    """A `SessionController`, or the `RemoteController` standing in for one."""

    model: str | None

    def model_suggestions(self) -> list[str]: ...

    def auto_choice(self) -> dict[str, str] | None: ...


class ModelCompletions:
    """Completes model, chain and team names for one session's commands."""

    def __init__(self, session: CatalogSession) -> None:
        self.session = session

    @property
    def conductor_mode(self) -> bool:
        # An attached terminal does not know.
        return getattr(self.session, "conductor_mode", False)

    def model_command_completions(self, argument: str):
        """Complete `/model`: `team:NAME` and `chain:NAME` entries, the catalog, then `--save`."""
        from prompt_toolkit.completion import Completion

        from pcode.auto_model import AUTO
        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.teams import is_team_spec, list_teams

        if argument.count(" ") == 1:
            fragment = argument.partition(" ")[2]
            if SAVE_FLAG.startswith(fragment):
                yield Completion(
                    SAVE_FLAG, start_position=-len(fragment), display_meta="Also for new sessions"
                )
            return
        if " " in argument:
            return
        needle = argument.casefold()
        if needle in AUTO and (choice := self.session.auto_choice()):
            yield Completion(
                AUTO,
                start_position=-len(argument),
                display_meta=f"Now {choice['model']}. {choice['reason']}",
            )
        if not self.conductor_mode:
            for team in list_teams().values():
                if needle in team.spec.casefold():
                    yield Completion(
                        team.spec,
                        start_position=-len(argument),
                        display_meta=f"{team.lead} -> {team.worker}",
                    )
        for name, members in list_chains().items():
            entry = f"{CHAIN_PREFIX}{name}"
            if needle in entry.casefold():
                yield Completion(
                    entry,
                    start_position=-len(argument),
                    display_meta=" -> ".join(members),
                )
        for model in self.session.model_suggestions():
            if (
                not model.startswith(CHAIN_PREFIX)
                and not is_team_spec(model)
                and needle in model.casefold()
            ):
                yield Completion(model, start_position=-len(argument))

    def model_list_completions(self, argument: str):
        """Complete the word being typed in `/subagents` from the /model catalog.

        Names already typed are not offered again, and `off` only as the first word.
        Only the newest version of each family (and the session's model) is
        offered; older names still work.
        """
        from prompt_toolkit.completion import Completion

        from pcode.models import latest_models
        from pcode.teams import single_models

        words = argument.split()
        fragment = words.pop() if words and not argument[-1].isspace() else ""
        if words[:1] == ["off"]:
            return
        if not words and "off".startswith(fragment):
            yield Completion(
                "off", start_position=-len(fragment), display_meta="Only the session's model"
            )
        needle = fragment.casefold()
        for model in latest_models(
            single_models(self.session.model_suggestions()), keep=self.session.model
        ):
            if model not in words and needle in model.casefold():
                yield Completion(model, start_position=-len(fragment))

    def auto_completions(self, argument: str):
        """Tab completions for `/auto order`: the models it may choose from."""
        from prompt_toolkit.completion import Completion

        from pcode.fallback_chains import is_chain_spec
        from pcode.models import latest_models
        from pcode.teams import single_models

        words = argument.split()
        fragment = words.pop() if words and not argument[-1].isspace() else ""
        if words[:1] != ["order"] or words[1:] == ["default"]:
            return
        if len(words) == 1 and "default".startswith(fragment):
            yield Completion(
                "default",
                start_position=-len(fragment),
                display_meta="Your saved model, then your other subscriptions",
            )
        needle = fragment.casefold()
        for model in latest_models(
            single_models(self.session.model_suggestions()), keep=self.session.model
        ):
            if model not in words and not is_chain_spec(model) and needle in model.casefold():
                yield Completion(model, start_position=-len(fragment))

    def chain_completions(self, argument: str):
        """Tab completions for `/chain` subcommands, chain names, and model entries."""
        from prompt_toolkit.completion import Completion

        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.models import latest_models

        if not argument or " " not in argument:
            # Top-level subcommands come from Command.arguments in SlashCompleter.
            return
        trailing = argument[-1].isspace()
        words = argument.split()
        action = words[0].lower()
        fragment = "" if trailing else words[-1]
        completed = words[1:] if trailing else words[1:-1]

        if action in ("show", "remove", "rm", "delete"):
            if completed:
                return
            needle = fragment.removeprefix(CHAIN_PREFIX).casefold()
            for name, members in list_chains().items():
                if needle in name.casefold():
                    yield Completion(
                        name,
                        start_position=-len(fragment),
                        display_meta=" -> ".join(members),
                    )
            return
        if action in ("backup", "backups"):
            if not completed:
                needle = fragment.casefold()
                for sub, desc in (
                    ("set", "Set ordered rate-limit backup models or chains"),
                    ("clear", "Clear this profile's rate-limit backups"),
                ):
                    if needle in sub:
                        yield Completion(sub, start_position=-len(fragment), display_meta=desc)
            if completed and completed[0].lower() == "clear":
                return
            used = set(completed[1:] if completed and completed[0].lower() == "set" else completed)
            needle = fragment.casefold()
            for name, members in list_chains().items():
                entry = f"{CHAIN_PREFIX}{name}"
                if entry not in used and needle in entry.casefold():
                    yield Completion(
                        entry,
                        start_position=-len(fragment),
                        display_meta=" -> ".join(members),
                    )
            from pcode.teams import single_models

            for model in latest_models(
                single_models(self.session.model_suggestions()), keep=self.session.model
            ):
                if (
                    not model.startswith(CHAIN_PREFIX)
                    and model not in used
                    and needle in model.casefold()
                ):
                    yield Completion(model, start_position=-len(fragment))
            return
        if action == "add":
            if not completed:
                # Completing the new/existing chain name.
                needle = fragment.casefold()
                for name, members in list_chains().items():
                    if needle in name.casefold():
                        yield Completion(
                            name,
                            start_position=-len(fragment),
                            display_meta=" -> ".join(members),
                        )
                return
            # Completing model specs (after `add NAME`).
            used = set(completed[1:])
            needle = fragment.casefold()
            for name, members in list_chains().items():
                if name == completed[0]:
                    continue
                entry = f"{CHAIN_PREFIX}{name}"
                if entry not in used and needle in entry.casefold():
                    yield Completion(
                        entry,
                        start_position=-len(fragment),
                        display_meta=" -> ".join(members),
                    )
            from pcode.teams import single_models

            for model in latest_models(
                single_models(self.session.model_suggestions()), keep=self.session.model
            ):
                if (
                    not model.startswith(CHAIN_PREFIX)
                    and model not in used
                    and needle in model.casefold()
                ):
                    yield Completion(model, start_position=-len(fragment))

    def team_completions(self, argument: str):
        """Tab completions for `/team` team names and model specs."""
        from prompt_toolkit.completion import Completion

        from pcode.fallback_chains import CHAIN_PREFIX, list_chains
        from pcode.models import latest_models
        from pcode.teams import list_teams, single_models

        if not argument or " " not in argument:
            # Top-level subcommands come from Command.arguments in SlashCompleter.
            return
        trailing = argument[-1].isspace()
        words = argument.split()
        action = words[0].lower()
        fragment = "" if trailing else words[-1]
        completed = words[1:] if trailing else words[1:-1]
        if action in ("show", "remove", "rm", "delete", "use", "add") and not completed:
            needle = fragment.removeprefix("team:").casefold()
            for name, team in list_teams().items():
                if needle in name.casefold():
                    yield Completion(
                        name,
                        start_position=-len(fragment),
                        display_meta=f"{team.lead} -> {team.worker}",
                    )
            return
        if action != "add" or len(completed) > 2:
            return
        needle = fragment.casefold()
        for name, members in list_chains().items():
            entry = f"{CHAIN_PREFIX}{name}"
            if needle in entry.casefold():
                yield Completion(
                    entry, start_position=-len(fragment), display_meta=" -> ".join(members)
                )
        for model in latest_models(
            single_models(self.session.model_suggestions()), keep=self.session.model
        ):
            if not model.startswith(CHAIN_PREFIX) and needle in model.casefold():
                yield Completion(model, start_position=-len(fragment))
