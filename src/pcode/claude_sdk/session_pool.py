"""Live CLI processes for one event loop, matched to requests by history."""

import asyncio
import logging
import time
import weakref
from collections.abc import Iterator
from contextlib import contextmanager, suppress
from contextvars import ContextVar
from dataclasses import dataclass

from pcode.claude_sdk import idle_ledger
from pcode.claude_sdk.errors import ClaudeProcessError, ClaudeStartError, NoWarmTranscript
from pcode.claude_sdk.messages import _blocks, _result_ids, _tool_use_ids, replay
from pcode.claude_sdk.resume import ForkPoint, ResumeIndex
from pcode.claude_sdk.session import TOOL_PREFIX, ClaudeSession, SessionConfig, _Diverged
from pcode.claude_sdk.web import CLI_WEB_TOOLS
from pcode.memory_pressure import CHECK_SECONDS, memory_low

logger = logging.getLogger(__name__)

# Each process holds about 110-135 MB of its own beyond the ~200 MB binary the
# processes share (measured with vmmap), and forking a transcript is warm anyway,
# so keeping one only saves the ~0.8 s start. Finished ones are capped and expire
# soon; one is enough for the next turn to continue on. A parked one belongs to a
# run still executing its tools (often a parent waiting on delegations), so it is
# kept separate from the finished idle cap while its run is active, reaped as soon
# as its run ends or is superseded, bounded by `MAX_PARKED_SESSIONS`, and expired
# after `PARKED_SECONDS`. Under memory pressure none are kept.
# Every session has its own pool, so finished ones are also capped across the
# machine (`idle_ledger`), oldest first.
# The first three are defaults for `claude_idle_processes`, `claude_idle_total`
# and `claude_idle_minutes`.
MAX_IDLE_SESSIONS = 1
MAX_IDLE_TOTAL = 3
MAX_PARKED_SESSIONS = 4
IDLE_SECONDS = 10 * 60
PARKED_SECONDS = 10 * 60
# How often idle processes are checked against memory pressure.
PRESSURE_CHECK_SECONDS = CHECK_SECONDS


@dataclass
class Checkout:
    session: ClaudeSession
    route: str  # "live", "fork" or "fresh", for logs and tests


class SessionPool:
    """Live processes for one event loop, matched to requests by history."""

    def __init__(self, index: ResumeIndex, factory=None) -> None:
        self.index = index
        self.factory = factory
        self.sessions: list[ClaudeSession] = []
        self._lock = asyncio.Lock()
        self._closing: set[asyncio.Task] = set()
        self._expiry: asyncio.TimerHandle | None = None

    async def checkout(
        self,
        config: SessionConfig,
        messages: list[dict],
        chain: list[str],
        *,
        run_id: str | None = None,
        keep_warm: bool = True,
    ) -> Checkout:
        """A session that has been sent `messages` and is producing the next response."""
        for attempt in (1, 2):
            try:
                return await self._checkout(
                    config, messages, chain, run_id=run_id, keep_warm=keep_warm
                )
            except _Diverged as error:
                # A live process that had gone its own way is retired: fork now.
                if error.live and attempt == 1:
                    continue
                # Internal only: the runtime retries this name as transient.
                raise ClaudeProcessError(config.model, error.message) from error
        raise AssertionError("unreachable")

    async def _checkout(
        self,
        config,
        messages,
        chain,
        *,
        run_id: str | None = None,
        keep_warm: bool = True,
    ) -> Checkout:
        async with self._lock:
            for session in sorted(self.sessions, key=lambda s: s.last_used, reverse=True):
                if session.accepts(config, messages, chain):
                    session.busy = True
                    session.owner_run_id = run_id
                    session.keep_warm = keep_warm
                    idle_ledger.unmark(_key(session))
                    route, point, start = "live", None, len(session.chain)
                    break
            else:
                session = None
                point, start = self._fork_point(config, messages, chain)
                route = "fork" if point else "fresh"
        if session is None:
            warm_only = current_warm_only()
            # More than one new message would be replayed as text.
            if warm_only and (point is None or len(messages) - start != 1):
                raise NoWarmTranscript
            session = await self._open(config, point, run_id=run_id, keep_warm=keep_warm)
            if session is None and warm_only:
                raise NoWarmTranscript
            if session is None:  # the transcript to fork is gone
                route, point, start = "fresh", None, 0
                session = await self._open(config, None, run_id=run_id, keep_warm=keep_warm)
        delta = messages[start:]
        try:
            if route == "live":
                await session.send(delta[0])
            else:
                open_ids = _tool_use_ids(messages[start - 1]) if start else ()
                single = len(delta) == 1 and delta[0]["role"] == "user"
                if single and _result_ids(delta[0]) == set(open_ids):
                    await session.start(_blocks(delta[0]))
                else:
                    await session.start(
                        replay(
                            delta,
                            open_ids,
                            tool_prefix=TOOL_PREFIX if session._tool_names else "",
                            excluded_tools=CLI_WEB_TOOLS,
                        )
                    )
        except _Diverged as error:
            error.live = route == "live"
            self.release(session, ok=False)
            raise
        except BaseException:
            self.release(session, ok=False)
            raise
        session.chain = chain[: len(messages)]
        if route != "live":
            self._drop_superseded(session, chain, start, run_id=run_id, keep_warm=keep_warm)
        logger.debug("claude request via %s session (%d new messages)", route, len(delta))
        return Checkout(session, route)

    def _drop_superseded(
        self,
        active: ClaudeSession,
        chain: list[str],
        start: int,
        *,
        run_id: str | None,
        keep_warm: bool,
    ) -> None:
        """Drop parked sessions superseded by a fork or a replacement in the same run."""
        anchor = chain[start - 1] if start > 0 else None
        dropped = False
        for session in [
            s for s in self.sessions if s is not active and not s.busy and s.open_tool_ids
        ]:
            s_chain = getattr(session, "chain", ())
            s_owner = getattr(session, "owner_run_id", None)
            same_run = run_id is not None and s_owner == run_id
            at_tip = anchor is not None and len(s_chain) == start and s_chain[-1] == anchor
            rewound = (
                keep_warm
                and (s_owner is None or s_owner == run_id)
                and anchor is not None
                and anchor in s_chain
            )
            if same_run or at_tip or rewound:
                self._drop(session)
                dropped = True
        if dropped:
            self._schedule_expiry()

    def _fork_point(self, config, messages, chain) -> tuple[ForkPoint | None, int]:
        for position in range(len(messages) - 2, -1, -1):
            if messages[position]["role"] != "assistant":
                continue
            point = self.index.get(chain[position])
            if point is not None and point.cwd == config.cwd:
                return point, position + 1
        return None, 0

    async def _open(
        self,
        config: SessionConfig,
        point: ForkPoint | None,
        *,
        run_id: str | None = None,
        keep_warm: bool = True,
    ) -> ClaudeSession | None:
        session = ClaudeSession(config, point)
        session.busy = True
        session.owner_run_id = run_id
        session.keep_warm = keep_warm
        session.retire = lambda: self._drop(session)
        self.sessions.append(session)
        try:
            await session.connect(self.factory)
        except ClaudeStartError:
            self._drop(session)
            if point is not None:
                logger.debug("could not resume Claude session %s", point.session_id)
                self.index.forget(point.session_id)
                return None
            raise
        except BaseException:
            self._drop(session)
            raise
        return session

    def record(self, session: ClaudeSession, assistant_hash: str) -> None:
        """Note the response just produced, so the history can continue or fork from it."""
        session.chain.append(assistant_hash)
        if session.cli_session_id and session.response_uuid:
            point = ForkPoint(session.cli_session_id, session.response_uuid, session.config.cwd)
            self.index.add(assistant_hash, point)

    def release(self, session: ClaudeSession, *, ok: bool, keep_warm: bool = True) -> None:
        session.busy = False
        session.last_used = time.monotonic()
        session.keep_warm = keep_warm
        if not ok or (not keep_warm and not session.open_tool_ids):
            session.dead = True
        # Short of memory, even a parked one goes: the next request forks, and
        # the tool results then arrive structured at the fork point.
        low = memory_low()
        for stale in [s for s in self.sessions if not s.busy and (s.dead or low)]:
            self._drop(stale)
        parked = sorted(
            (s for s in self.sessions if not s.busy and s.open_tool_ids),
            key=lambda s: (getattr(s, "keep_warm", True), s.last_used),
        )
        for stale in parked[: max(0, len(parked) - MAX_PARKED_SESSIONS)]:
            self._drop(stale)
        finished = sorted(
            (s for s in self.sessions if not s.busy and not s.open_tool_ids),
            key=lambda s: s.last_used,
        )
        for stale in finished[: max(0, len(finished) - _idle_limit())]:
            self._drop(stale)
        self._share()
        self._schedule_expiry()

    def drop_parked(self, run_id: str) -> None:
        """Drop non-busy parked sessions owned by a run that has ended."""
        dropped = False
        for session in [
            s
            for s in self.sessions
            if not s.busy and s.open_tool_ids and getattr(s, "owner_run_id", None) == run_id
        ]:
            self._drop(session)
            dropped = True
        if dropped:
            self._schedule_expiry()

    def _share(self) -> None:
        """Mark finished idle sessions machine-wide and stop ours that are over budget."""
        finished = {_key(s): s for s in self.sessions if not (s.busy or s.dead or s.open_tool_ids)}
        if not finished:
            return
        offset = time.time() - time.monotonic()
        for key, session in finished.items():
            idle_ledger.mark(key, session.last_used + offset)
        for key in idle_ledger.over_budget(_total_limit()):
            if session := finished.get(key):
                self._drop(session)

    @staticmethod
    def _deadline(session: ClaudeSession) -> float:
        return session.last_used + (PARKED_SECONDS if session.open_tool_ids else _idle_seconds())

    def _schedule_expiry(self) -> None:
        if self._expiry is not None:
            self._expiry.cancel()
            self._expiry = None
        idle = [s for s in self.sessions if not s.busy]
        if idle:
            delay = max(0.0, min(map(self._deadline, idle)) - time.monotonic())
            delay = min(delay, PRESSURE_CHECK_SECONDS)
            self._expiry = asyncio.get_running_loop().call_later(delay, self._expire)

    def _expire(self) -> None:
        self._expiry = None
        now = time.monotonic()
        low = memory_low()
        for session in [
            s for s in self.sessions if not s.busy and (low or s.dead or self._deadline(s) <= now)
        ]:
            self._drop(session)
        self._share()
        self._schedule_expiry()

    def _drop(self, session: ClaudeSession) -> None:
        with suppress(ValueError):
            self.sessions.remove(session)
        idle_ledger.unmark(_key(session))
        task = asyncio.get_running_loop().create_task(session.close())
        self._closing.add(task)
        task.add_done_callback(self._closing.discard)

    async def aclose(self) -> None:
        if self._expiry is not None:
            self._expiry.cancel()
            self._expiry = None
        for session in list(self.sessions):
            self._drop(session)
        if self._closing:
            await asyncio.gather(*self._closing, return_exceptions=True)


def _preference(key: str) -> int | None:
    """A saved whole-number preference, read on use so `/config set` applies at once."""
    from pcode.preferences import load_preferences

    value = load_preferences().get(key, "")
    return int(value) if value.isdecimal() else None


def _idle_limit() -> int:
    value = _preference("claude_idle_processes")
    return MAX_IDLE_SESSIONS if value is None else value


def _total_limit() -> int:
    value = _preference("claude_idle_total")
    return MAX_IDLE_TOTAL if value is None else value


def _key(session: ClaudeSession) -> str:
    """The session's name in `idle_ledger`, unique within this process while it lives."""
    return f"{id(session):x}"


def _idle_seconds() -> float:
    return (_preference("claude_idle_minutes") or 0) * 60 or IDLE_SECONDS


_pools: "weakref.WeakKeyDictionary[asyncio.AbstractEventLoop, SessionPool]" = (
    weakref.WeakKeyDictionary()
)
_index: ResumeIndex | None = None
_current_run_id: ContextVar[str | None] = ContextVar("claude_sdk_run_id", default=None)
_keep_warm: ContextVar[bool] = ContextVar("claude_sdk_keep_warm", default=True)
_warm_only: ContextVar[bool] = ContextVar("claude_sdk_warm_only", default=False)


def current_run_id() -> str | None:
    """The active agent run id bound by `ClaudeWorkspace` / `AsideGuard`, if any."""
    return _current_run_id.get()


def bind_run(run_id: str | None):
    """Bind `run_id` for nested `ClaudeModel.request` calls that receive no `run_context`."""
    return _current_run_id.set(run_id)


def unbind_run(token) -> None:
    _current_run_id.reset(token)


def current_keep_warm() -> bool:
    """Whether `claude:` requests in this context may keep a finished CLI warm."""
    return _keep_warm.get()


def bind_keep_warm(keep_warm: bool):
    """Bind `keep_warm` for nested `ClaudeModel.request_stream` calls."""
    return _keep_warm.set(keep_warm)


def unbind_keep_warm(token) -> None:
    _keep_warm.reset(token)


def current_warm_only() -> bool:
    """Whether `claude:` requests in this context are throwaway ones that must read the cache."""
    return _warm_only.get()


@contextmanager
def one_shot(*, warm_only: bool = False) -> Iterator[None]:
    """Run nested `claude:` requests outside the current run, leaving no process warm.

    With `warm_only`, a request that can't continue or fork a transcript of its
    history raises `NoWarmTranscript` instead of replaying the history as text,
    and its process ends with it even if the model answered with a tool call.
    """
    run_token = _current_run_id.set(None)
    warm_token = _keep_warm.set(False)
    only_token = _warm_only.set(warm_only)
    try:
        yield
    finally:
        _warm_only.reset(only_token)
        _keep_warm.reset(warm_token)
        _current_run_id.reset(run_token)


def pool() -> SessionPool:
    """This event loop's pool; processes cannot be shared across loops."""
    global _index
    loop = asyncio.get_running_loop()
    current = _pools.get(loop)
    if current is None:
        _index = _index or ResumeIndex()
        current = _pools[loop] = SessionPool(_index)
    return current


def drop_parked_for_run(run_id: str) -> None:
    """Drop parked CLI processes owned by `run_id` in this event loop's pool, if any."""
    try:
        loop = asyncio.get_running_loop()
    except RuntimeError:
        return
    current = _pools.get(loop)
    if current is not None:
        current.drop_parked(run_id)


async def shutdown() -> None:
    """Stop this event loop's CLI processes, interrupting any mid-turn first.

    Called as pcode exits; the SDK's own atexit hook only sends SIGTERM.
    """
    current = _pools.pop(asyncio.get_running_loop(), None)
    if current is not None:
        await current.aclose()
