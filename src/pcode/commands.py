"""One registry drives dispatch, help, and slash completion."""

from collections.abc import Callable, Iterable, Mapping
from dataclasses import dataclass
from functools import cached_property
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from prompt_toolkit.completion import Completion

    from pcode.slash_completion import SlashCompleter as SlashCompleter


@dataclass(frozen=True)
class Command:
    name: str
    description: str
    handler: Callable[[str], None]
    arguments: tuple[str, ...] = ()
    aliases: tuple[str, ...] = ()
    free_arguments: bool = False
    argument_provider: Callable[[], tuple[str, ...]] | None = None
    # /help groups commands under this heading, in first-seen order.
    group: str = "Other"
    # Shown beside each argument in the completion menu, like the command's own
    # description; arguments without an entry complete bare.
    argument_descriptions: Mapping[str, str] | None = None
    # Completes free-form arguments the fixed list cannot describe. Given the
    # argument text before the cursor, it yields completions for its end.
    argument_completer: Callable[[str], Iterable[Completion]] | None = None


class DeferredDescriptions(Mapping[str, str]):
    """Argument descriptions built on first use, for a list too costly to build
    at every start for a menu that may never open."""

    def __init__(self, build: Callable[[], dict[str, str]]) -> None:
        self._build = build

    @cached_property
    def _descriptions(self) -> dict[str, str]:
        return self._build()

    def __getitem__(self, key: str) -> str:
        return self._descriptions[key]

    def __iter__(self):
        return iter(self._descriptions)

    def __len__(self) -> int:
        return len(self._descriptions)


class CommandRegistry:
    def __init__(self) -> None:
        self.commands: list[Command] = []
        self._lookup: dict[str, Command] = {}
        # Fallback completer for inline `$MODEL` / `+EFFORT` prompt targets when
        # `/btw` is omitted from the registry (e.g. Conductor).
        self.target_completer: Callable[[str], Iterable[Completion]] | None = None

    def register(self, command: Command) -> None:
        names = (command.name, *command.aliases)
        if len(set(names)) != len(names) or any(name in self._lookup for name in names):
            raise ValueError(f"Duplicate command: {command.name}")
        self.commands.append(command)
        self._lookup.update((name, command) for name in names)

    def replace(self, command: Command) -> None:
        """Swap in `command` for the one registered under its name, keeping its place."""
        current = self._lookup.get(command.name)
        if current is None:
            self.register(command)
            return
        self.commands[self.commands.index(current)] = command
        for alias in (current.name, *current.aliases):
            self._lookup.pop(alias, None)
        self._lookup.update((name, command) for name in (command.name, *command.aliases))

    def unregister(self, name: str) -> None:
        """Remove a command and its aliases; unknown names are ignored."""
        command = self._lookup.get(name)
        if command is None:
            return
        self.commands.remove(command)
        for alias in (command.name, *command.aliases):
            self._lookup.pop(alias, None)

    def find(self, name: str) -> Command | None:
        return self._lookup.get(name)

    def grouped(self) -> list[tuple[str, list[Command]]]:
        """Commands by group, groups and members both in registration order."""
        groups: dict[str, list[Command]] = {}
        for command in self.commands:
            groups.setdefault(command.group, []).append(command)
        return list(groups.items())

    def resolve(self, text: str) -> tuple[Command, str] | None:
        """Validate a command's declared arguments without executing its handler."""
        parts = text.strip().split(maxsplit=1)
        command = self.find(parts[0]) if parts else None
        if command is None:
            return None
        argument = parts[1].strip() if len(parts) > 1 else ""
        if argument and not command.free_arguments and argument not in command.arguments:
            usage = "|".join(command.arguments)
            raise ValueError(f"Usage: {command.name}" + (f" [{usage}]" if usage else ""))
        return command, argument

    def dispatch(self, text: str) -> bool:
        resolved = self.resolve(text)
        if resolved is None:
            return False
        command, argument = resolved
        command.handler(argument)
        return True


def __getattr__(name: str):
    # Keep the terminal API without importing the editor in headless hosts.
    if name == "SlashCompleter":
        from pcode.slash_completion import SlashCompleter

        return SlashCompleter
    raise AttributeError(name)
