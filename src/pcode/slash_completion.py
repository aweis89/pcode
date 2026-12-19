"""Terminal completion for the shared command registry."""

import asyncio
from collections.abc import AsyncGenerator, Callable, Sequence

from prompt_toolkit.completion import CompleteEvent, Completer, Completion
from prompt_toolkit.document import Document

from pcode.commands import Command, CommandRegistry


class SlashCompleter(Completer):
    """Complete slash commands and their arguments.

    `extra` lists (name, description) pairs that complete ahead of the
    registry's and hide its commands of the same name, e.g. the /btw thread's
    own commands while one is shown.
    """

    def __init__(
        self,
        registry: CommandRegistry,
        extra: Callable[[], Sequence[tuple[str, str]]] = tuple,
    ) -> None:
        self.registry = registry
        self.extra = extra

    async def get_completions_async(
        self, document: Document, complete_event: CompleteEvent
    ) -> AsyncGenerator[Completion, None]:
        # Argument completers can touch the filesystem (a path on a slow mount);
        # a thread keeps a stalled read from freezing the prompt on every key.
        completions = await asyncio.to_thread(
            lambda: list(self.get_completions(document, complete_event))
        )
        for completion in completions:
            yield completion

    def get_completions(self, document: Document, complete_event: CompleteEvent):
        text = document.text_before_cursor
        btw = self.registry.find("/btw")
        completer = (
            btw.argument_completer if btw is not None else None
        ) or self.registry.target_completer
        if completer is not None and _names_targets(btw, text):
            after = document.text_after_cursor
            if not after or after[0].isspace():
                # A `$MODEL` or `+EFFORT` word anywhere in a prompt or /btw
                # picks its model, so each completes from /btw's catalog,
                # which reads only the word being typed.
                yield from completer(text)
                return
        if "\n" in document.text or document.text_after_cursor:
            return
        if not text.startswith("/"):
            return
        if not any(char.isspace() for char in text):
            extra = self.extra()
            for name, description in extra:
                if name.startswith(text):
                    yield Completion(name, start_position=-len(text), display_meta=description)
            shadowed = {name for name, _ in extra}
            for command in self.registry.commands:
                if command.name in shadowed:
                    continue
                if any(name.startswith(text) for name in (command.name, *command.aliases)):
                    yield Completion(
                        command.name,
                        start_position=-len(text),
                        display_meta=command.description,
                    )
            return
        name, prefix = text.split(maxsplit=1) if len(text.split()) > 1 else (text.strip(), "")
        command = self.registry.find(name)
        if command and command.argument_completer:
            if command.arguments and " " not in prefix:
                described = command.argument_descriptions or {}
                for argument in command.arguments:
                    if argument.startswith(prefix):
                        yield Completion(
                            argument,
                            start_position=-len(prefix),
                            display_meta=described.get(argument, ""),
                        )
            yield from command.argument_completer(prefix)
        elif command:
            arguments = (
                command.argument_provider() if command.argument_provider else command.arguments
            )
            described = command.argument_descriptions or {}
            for argument in arguments:
                if argument.startswith(prefix):
                    yield Completion(
                        argument,
                        start_position=-len(prefix),
                        display_meta=described.get(argument, ""),
                    )


def _names_targets(btw: Command | None, text: str) -> bool:
    """Whether `text` ends in a `$`/`+` word that picks a model: in a prompt or /btw.

    Not in a `!command`, whose `$` is the shell's, or another slash command.
    """
    from pcode.aside import typed_word
    from pcode.shell_mode import SHELL_PREFIX

    if typed_word(text) is None or text.lstrip().startswith(SHELL_PREFIX):
        return False
    if not text.startswith("/"):
        return True
    return btw is not None and text.split(maxsplit=1)[0] in (btw.name, *btw.aliases)
