"""Only its owner writes what decides whether a message runs: a guard over the source.

A second writer of `busy`, or a hold let go by someone who did not take it, has each
time meant a prompt that ran twice, never ran, or ran beside other work.
"""

import ast
from collections.abc import Iterator
from functools import cache
from pathlib import Path

import pcode

SOURCE = Path(pcode.__file__).parent
# Things of their own that are busy or not; nothing to do with a session's activity.
OTHER_BUSY = {"browser_workflows.py", "claude_sdk/session.py", "claude_sdk/session_pool.py"}

Place = tuple[str, str]  # The file, and the function in it ("Class.method").


@cache
def nodes() -> list[tuple[Place, ast.AST]]:
    """Every node of the source, and where it is."""

    def walk(node: ast.AST, inside: str) -> Iterator[tuple[str, ast.AST]]:
        for child in ast.iter_child_nodes(node):
            if isinstance(child, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
                yield from walk(child, f"{inside}.{child.name}".lstrip("."))
            else:
                yield inside, child
                yield from walk(child, inside)

    return [
        ((path.relative_to(SOURCE).as_posix(), function), node)
        for path in SOURCE.rglob("*.py")
        for function, node in walk(ast.parse(path.read_text()), "")
    ]


def places(matches) -> set[Place]:
    """Where in the source a node `matches`."""
    return {place for place, node in nodes() if matches(node)}


def assigns(name: str):
    """A node that stores to an attribute `name`, plainly or through `setattr`."""

    def matches(node: ast.AST) -> bool:
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
            named = [a.value for a in node.args if isinstance(a, ast.Constant)]
            return node.func.id == "setattr" and name in named
        return (
            isinstance(node, ast.Attribute)
            and isinstance(node.ctx, (ast.Store, ast.Del))
            and node.attr == name
        )

    return matches


def calls(name: str, mentions: str = ""):
    """A call of a method `name`, with `mentions` somewhere in its arguments."""

    def matches(node: ast.AST) -> bool:
        return (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and node.func.attr == name
            and mentions in " ".join(map(ast.unparse, node.args))
        )

    return matches


def reads(*names: str):
    return lambda node: isinstance(node, ast.Attribute) and node.attr in names


def test_busy_is_assigned_in_one_place():
    found = {place for place in places(assigns("busy")) if place[0] not in OTHER_BUSY}
    assert found == {("activity.py", "ActivityState.set_busy")}


def test_each_reason_to_be_busy_has_its_own_writer():
    """The session's is its controller's, or its host's; a terminal never overwrites it."""
    assert places(calls("set_busy", "BusySource.SESSION")) == {
        ("controller.py", "SessionController.refresh_busy"),
        ("remote.py", "RemoteController.apply_field"),
        ("session_connection.py", "SessionConnection.session_gone"),
    }
    assert places(calls("set_busy", "BusySource.TYPED")) == {
        ("session_connection.py", "SessionConnection._show_waiting")
    }
    assert {file for file, _ in places(calls("set_busy", "BusySource.SENT"))} == {
        "remote.py",
        "session_connection.py",
    }
    every = places(calls("set_busy"))
    assert {file for file, _ in every} == {"controller.py", "remote.py", "session_connection.py"}


def test_a_hold_is_let_go_only_by_who_took_it():
    """Nobody reaches into the holds, and no event stands in for one again."""
    assert {file for file, _ in places(reads("_taken"))} == {"queue_holds.py"}
    events = (
        "ready",
        "command_idle",
        "mcp_idle",
        "compact_idle",
        "handoff_idle",
    )
    controller = {place for place in places(reads(*events)) if place[0] == "controller.py"}
    assert controller == set()


def test_holds_are_taken_by_the_work_they_are_for():
    assert places(calls("take", "HoldKind")) == {
        ("message_queue.py", "MessageQueue.mcp_started"),
        ("message_queue.py", "MessageQueue.put_command"),
        ("controller.py", "SessionController.__init__"),  # Startup.
        ("controller.py", "SessionController.hold_for_move"),
        ("controller.py", "SessionController.set_browser_pane"),
        ("controller.py", "SessionController.set_live_browser"),
        ("controller.py", "SessionController.start_history_task"),
        ("controller.py", "SessionController.navigate_tree"),
        ("side_questions.py", "SideQuestions.merge_thread"),
    }


def test_the_panel_lists_only_what_the_queue_does():
    """The terminal of a host has its lists from `apply_field`, by name."""
    lists = ("activity.queued", "activity.queued_prompts", "activity.queued_modes")
    edits = ("append", "insert", "extend", "pop", "remove", "clear")

    def changes(node: ast.AST) -> bool:
        if isinstance(node, (ast.Attribute, ast.Subscript)) and isinstance(node.ctx, ast.Store):
            changed = node.value if isinstance(node, ast.Subscript) else node
        elif isinstance(node, ast.Attribute) and node.attr in edits:
            changed = node.value
        else:
            return False
        return ast.unparse(changed).endswith(lists)

    assert places(changes) == {("message_queue.py", "MessageQueue._show")}


def test_only_the_controller_drops_what_waits_and_moves_a_turn_on():
    for method in ("drop_messages", "drop_commands", "ask_to_stop", "put_back"):
        assert {file for file, _ in places(calls(method))} == {"controller.py"}
    for owner, methods in {
        "turns": ("take", "run", "end", "settle", "cancel", "compacting"),
        "queue": ("take", "take_steering", "next_command", "command_finished"),
    }.items():
        for method in methods:

            def on_owner(node, method=method, owner=owner):
                return calls(method)(node) and ast.unparse(node.func.value).endswith(f".{owner}")

            assert {file for file, _ in places(on_owner)} == {"controller.py"}
