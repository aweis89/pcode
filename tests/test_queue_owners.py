"""Only its owner writes what decides whether a message runs: a guard over the source.

A second writer of `busy`, or a hold let go by someone who did not take it, has each
time meant a prompt that ran twice, never ran, or ran beside other work.
"""

import ast
from collections.abc import Iterator
from pathlib import Path

import pcode

SOURCE = Path(pcode.__file__).parent
# Things of their own that are busy or not; nothing to do with a session's activity.
OTHER_BUSY = {"browser_workflows.py", "claude_sdk/session.py", "claude_sdk/session_pool.py"}

Place = tuple[str, str]  # The file, and the function in it ("Class.method").


def places(matches) -> set[Place]:
    """Where in the source a node `matches`."""

    def walk(node: ast.AST, inside: str) -> Iterator[str]:
        for child in ast.iter_child_nodes(node):
            if isinstance(child, (ast.ClassDef, ast.FunctionDef, ast.AsyncFunctionDef)):
                yield from walk(child, f"{inside}.{child.name}".lstrip("."))
            else:
                if matches(child):
                    yield inside
                yield from walk(child, inside)

    return {
        (path.relative_to(SOURCE).as_posix(), function)
        for path in SOURCE.rglob("*.py")
        for function in walk(ast.parse(path.read_text()), "")
    }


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
