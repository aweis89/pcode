"""A turn that an update to pcode broke, tried again by a new process.

pcode imports lazily and its install is editable, so a module first loaded after
an update can want something the ones loaded before it lack. Only a restart gets
a session past that. A host does it by itself: the controller asks
(`retry_elsewhere`) and the host decides whether it may (`may_restart`).

Reached only once a turn has failed, so turns that work pay nothing for it.
"""

import os

from pcode import schedules
from pcode.message_queue import GuardedMessageOwner
from pcode.running_turn import RESENT_MODES, Stop

NOTICE = (
    "pcode was updated while this session was running, which broke this turn. "
    "Restarting the session on the new version to try it again."
)


def retry_elsewhere(controller, failure: Exception) -> bool:
    """Have a new process try the failed turn again, if only old code broke it."""
    from pcode.diagnostics import mixed_code_error, stale_install

    turn = controller.turns.current
    if (
        turn is None
        or turn.stop is not None
        or isinstance(turn.message.owner, GuardedMessageOwner)
        # Not journaled and not to be sent again, as a job's wake-up is not:
        # `/continue` would find the turn before it.
        or (turn.message.mode not in RESENT_MODES and controller._active_node() == turn.node)
        or controller.runtime.recovery_blocked
        or not mixed_code_error(failure)
        or not stale_install()  # Reads the whole source tree's times, so late.
        or not controller.view.restart_to_retry()
    ):
        return False
    # As a move: what is queued behind it stays, for the next process.
    controller.turns.ask_to_stop(Stop.MOVE)
    turn.retry = True
    controller.runtime.last_turn_interrupted = True  # Listed so, not as cancelled.
    return True


def may_restart(host) -> bool:
    """Whether a host may restart unasked: only where that costs nothing.

    Pcode.app must be there, and alone: it follows a session to its next host and
    says so if that never starts. A terminal is left behind, as is whoever polls
    a host nobody shows (a schedule's runner takes it for a failed run). Not with
    a side question to lose either. And once: a successor whose turn fails the
    same way says so.
    """
    try:
        # `host.start_successor` needs it once this host is past turning back.
        import pcode.remote  # noqa: F401
    except ImportError:
        return False
    # Pcode.app alone says which `notifications` it wants.
    followed = [client.notifications is not None for client in host.clients.values()]
    return bool(followed and all(followed)) and not (
        host.retrying
        or host.successor is not None  # `/restart` is under way, and not for this turn.
        or os.environ.get(schedules.RUN_ENV)
        or host.controller.side_questions.asides.running
        or host._host_asides
        or host.view.viewers
    )


def restart(host) -> bool:
    """Restart `host` for a turn its old code broke; False if it may not."""
    host.push_state()  # A first turn that failed at once has yet to name its session.
    if not may_restart(host) or "id" not in host.restart(interrupt=True):
        return False
    host.retrying = True
    return True
