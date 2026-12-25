"""A turn that an update to pcode broke, tried again by a new process.

pcode imports lazily and its install is editable, so a module first loaded after
an update can want something the ones loaded before it lack. Only a restart gets
a session past that. A host does it by itself: the controller asks
(`retry_elsewhere`) and the host decides whether it may (`may_restart`).

Reached only once a turn has failed, so turns that work pay nothing for it.
"""

from pcode.message_queue import GuardedMessageOwner
from pcode.running_turn import Stop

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
        or controller.runtime.recovery_blocked
        or not mixed_code_error(failure)
        or not stale_install()  # Reads the whole source tree's times, so late.
        or not controller.view.restart_to_retry()
    ):
        return False
    # As a move: what is queued behind it stays, for the next process.
    controller.turns.ask_to_stop(Stop.MOVE)
    turn.retry = True
    return True


def may_restart(host) -> bool:
    """Whether a host may restart unasked: only where that costs nothing.

    Not under a terminal, which a restart leaves behind where Pcode.app (which
    says what `notifications` it wants) follows it, nor with a side question to
    lose. And once: a successor whose turn fails the same way says so.
    """
    return not (
        host.retrying
        or any(client.notifications is None for client in host.clients.values())
        or host.controller.side_questions.asides.running
        or host._host_asides
        or host.view.viewers
    )
