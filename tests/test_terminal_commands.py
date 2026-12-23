"""The commands a terminal offers: their order, help, aliases and arguments, as written down.

A command added or reworded on purpose changes `data/terminal_commands.txt` with it:

    uv run python tests/test_terminal_commands.py
"""

from io import StringIO
from pathlib import Path
from types import SimpleNamespace

from prompt_toolkit.completion import CompleteEvent
from prompt_toolkit.document import Document
from rich.console import Console

from pcode.app import PreviewApp
from pcode.preferences import SYNTAX_THEMES

WRITTEN = Path(__file__).parent / "data" / "terminal_commands.txt"


def make_app() -> PreviewApp:
    runtime = SimpleNamespace(session=None)
    return PreviewApp(model="test:m", runtime=runtime, console=Console(file=StringIO()))


def described(command) -> str:
    names = " ".join((command.name, *command.aliases))
    # The styles are Pygments' to add to.
    arguments = [] if command.arguments == SYNTAX_THEMES else list(command.arguments)
    if command.free_arguments:
        arguments.append("...")
    for how in ("argument_provider", "argument_completer", "argument_descriptions"):
        if getattr(command, how) is not None:
            arguments.append(f"<{how.removeprefix('argument_')}>")
    line = f"{command.group}: {names}"
    if arguments:
        line += f" [{' | '.join(arguments)}]"
    return f"{line}\n    {command.description}\n"


def listed(app) -> str:
    # Skills are whatever this machine has.
    commands = [command for command in app.registry.commands if command.group != "Skills"]
    return "".join(map(described, commands))


def test_the_commands_are_those_written_down():
    assert listed(make_app()) == WRITTEN.read_text(encoding="utf-8")


def test_the_menu_lists_them_in_that_order():
    from pcode.slash_completion import SlashCompleter

    app = make_app()
    found = SlashCompleter(app.registry).get_completions(Document("/"), CompleteEvent())
    names = [completion.text.strip() for completion in found]
    assert names[:3] == ["/help", "/config", "/bind"]
    offered = [name for name in names if not name.startswith("/skill:")]
    assert offered == [c.name for c in app.registry.commands if c.group != "Skills"]


def test_the_terminals_own_commands_run_here_and_the_sessions_in_its_controller():
    app = make_app()
    owned = {command.name for command in app.controller.registry.commands}
    for command in [c for c in app.registry.commands if c.group != "Skills"]:
        here = getattr(command.handler, "__self__", app) in (app, app.connection)
        assert here == (command.name not in owned), command.name


if __name__ == "__main__":
    WRITTEN.write_text(listed(make_app()), encoding="utf-8")
