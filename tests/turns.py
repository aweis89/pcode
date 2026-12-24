"""A stand-in for the session's running turn, for tests of what goes on beside one."""

import asyncio

from pcode.message_queue import Message


def begin_turn(controller, work=None) -> asyncio.Task:
    """Have `controller` busy with a turn doing `work`, or nothing until it is cancelled."""
    controller.turns.take(Message("a turn", "queue"))
    return controller.turns.run(asyncio.Event().wait() if work is None else work)
