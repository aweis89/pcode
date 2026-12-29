"""A way in for phones that can't reach this Mac: both connect out to a relay, which passes on
what each says. It can't read it, as `pcode.mobile_channel` encrypts it between the two.

`relay/worker.js` is the relay, and says how it is spoken to. This Mac waits in its room there,
and joins each phone that comes to `pcode mobile` on loopback, which can't tell the difference.
Off unless `pcode mobile relay URL` turned it on.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import json
import logging
import random
import time
from http import HTTPStatus
from pathlib import Path
from urllib.parse import urlsplit

from websockets.asyncio.client import ClientConnection, connect
from websockets.exceptions import ConnectionClosed, InvalidStatus

from pcode import mobile_access, mobile_network
from pcode.mobile_network import MAX_CHALLENGE, REFUSAL

logger = logging.getLogger(__name__)

# The one for everyone, which people sign in to.
PUBLIC = "wss://pcode-relay.aaronweisberg.workers.dev"

# How soon a change of the relay is noticed.
CONFIG_SECONDS = 2.0
# How soon a relay that is gone is noticed, after the Mac slept for one: a ping, and its answer.
PING_SECONDS = 20.0
MAX_WAIT_SECONDS = 30.0
# And after the relay refused this Mac for a reason that stays: each try costs it a request.
# A new sign-in is tried at once.
REFUSED_SECONDS = 1800.0
# The app asks for a sign of life every 10 seconds, and waits a minute for one behind a long
# conversation. A phone that is gone doesn't always say so, and the relay can't tell.
QUIET_SECONDS = 90.0
# The most the relay passes on in one message.
MAX_MESSAGE = 32 * 1024 * 1024
# How many phones and questions at once.
MAX_TASKS = 16
# How the relay closes the connection when a newer one comes.
REPLACED = 4000


class _Dial(connect):
    def process_redirect(self, exc: Exception) -> Exception:
        """The relay is the one that was chosen, and sends this Mac nowhere else."""
        return exc


def _path() -> Path:
    return mobile_access.state_dir() / "mobile-relay"


def saved() -> str:
    """The relay's address (`wss://HOST`), or "" without one."""
    try:
        return _path().read_text().strip()
    except FileNotFoundError:
        return ""


def checked(relay: str) -> str:
    """The address as the relay sees its own, which this Mac signs. ValueError if it is none."""
    parts = urlsplit(relay.strip().replace("https://", "wss://", 1).rstrip("/"))
    try:
        host, port = parts.hostname or "", parts.port
    except ValueError:
        host, port = "", None
    is_local = parts.scheme == "ws" and host in ("127.0.0.1", "localhost")
    extra = parts.path or parts.query or parts.fragment or "@" in parts.netloc
    if not host or extra or not (parts.scheme == "wss" or is_local):
        raise ValueError("A relay's address looks like wss://relay.example.com.")
    if port and port != (443 if parts.scheme == "wss" else 80):
        host = f"{host}:{port}"
    return f"{parts.scheme}://{host}"


def save(relay: str) -> None:
    """Use `relay` from now on, or none for "". Whoever serves sees the change."""
    if not relay:
        _path().unlink(missing_ok=True)
        return
    relay = checked(relay)
    _path().parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    _path().write_text(f"{relay}\n")


def _account_path() -> Path:
    return mobile_access.state_dir() / "mobile-relay-account"


def save_account(relay: str, login: str) -> None:
    """This Mac is signed in to `relay` as `login`, or to none."""
    if relay:
        account = {"relay": relay, "login": login, "since": time.time()}
        mobile_access.write_private(_account_path(), json.dumps(account))
    else:
        _account_path().unlink(missing_ok=True)


def account(relay: str) -> str:
    """Who this Mac is signed in to `relay` as, or ""."""
    try:
        saved = json.loads(_account_path().read_text())
        return str(saved["login"]) if relay and saved["relay"] == relay else ""
    except OSError, ValueError, KeyError, TypeError:
        return ""


def _chosen() -> tuple[str, str]:
    """The relay, and what changes with each sign-in to it, so it is tried again at once."""
    try:
        return saved(), _account_path().read_text()
    except FileNotFoundError:
        return saved(), ""


def _state_path() -> Path:
    return mobile_access.state_dir() / "mobile-relay-state.json"


def _note(relay: str, detail: str = "", *, ready: bool = False, sign_in: bool = False) -> None:
    """Keep how it goes for Settings, which must not ask the relay every few seconds."""
    path = _state_path()
    new = path.with_name(f"{path.name}.new")
    try:
        note = {"address": relay, "ready": ready, "detail": detail, "needs_sign_in": sign_in}
        new.write_text(json.dumps(note))
        new.replace(path)
    except OSError:
        logger.exception("Could not note how the relay is")


def state(running: bool) -> dict:
    """The chosen relay ("" without one), whether phones can come through it now, and why not.
    `running` is whether `pcode mobile` is, which alone knows."""
    address = saved()
    now = {"address": address, "ready": False, "detail": "", "needs_sign_in": False}
    now["account"] = account(address)
    if not now["address"] or not running:
        return now
    try:
        noted = json.loads(_state_path().read_text())
        if noted["address"] == now["address"]:
            now["needs_sign_in"] = noted.get("needs_sign_in") is True
            return {**now, "ready": noted["ready"] is True, "detail": str(noted["detail"])}
    except OSError, ValueError, KeyError, TypeError:
        pass
    return {**now, "detail": "Connecting to the relay."}


# What the relay's `X-Pcode-Relay` says.
SIGN_IN = "sign-in"
REASONS = {
    SIGN_IN: "Sign in so the relay lets this Mac in.",
    "blocked": "The relay has blocked this account.",
    "limit": "This account used up what it has for today. It starts again after midnight UTC.",
}


def _reason(error: Exception) -> str:
    return (
        error.response.headers.get("X-Pcode-Relay", "") if isinstance(error, InvalidStatus) else ""
    )


def _why(error: Exception) -> str:
    if (reason := _reason(error)) in REASONS:
        return REASONS[reason]
    status = error.response.status_code if isinstance(error, InvalidStatus) else 0
    if status == HTTPStatus.NOT_FOUND:
        return f"The relay doesn't know this Mac. Whoever runs it has to add {room()}"
    if status == HTTPStatus.UNAUTHORIZED:
        return "The relay doesn't believe this Mac. Is its clock right?"
    return f"The relay can't be reached: {str(error) or type(error).__name__}"


def addresses() -> list[str]:
    """Where phones find this Mac, the direct way first."""
    found = []
    # A phone must get in though one of the files can't be read.
    with contextlib.suppress(OSError, ValueError):
        found.append(mobile_network.known_url())
    with contextlib.suppress(OSError, ValueError):
        found.append(phone_url(relay) if (relay := saved()) else "")
    return [url for url in found if url]


def room() -> str:
    key = base64.b64decode(mobile_access.public_key())
    return base64.urlsafe_b64encode(key).decode().rstrip("=")


def phone_url(relay: str) -> str:
    """Where phones find this Mac."""
    return f"{relay}/phone/{room()}"


def signed(relay: str, about: str) -> dict[str, str]:
    """The headers that show `relay` that this Mac asks, and what for."""
    now = str(int(time.time()))
    signature = mobile_access.sign_for_relay(
        "\n".join((urlsplit(relay).netloc, room(), about, now))
    )
    return {"X-Pcode-Time": now, "X-Pcode-Signature": signature}


def _dial(relay: str, phone: str = "") -> _Dial:
    """This Mac's place in its room, or the one beside `phone`."""
    return _Dial(
        f"{relay}/mac/{room()}" + (f"?phone={phone}" if phone else ""),
        additional_headers=signed(relay, phone),
        compression=None,
        ping_interval=PING_SECONDS,
        ping_timeout=PING_SECONDS,
    )


async def _pass_on(source: ClientConnection, target: ClientConnection, quiet: float | None) -> None:
    while True:
        await target.send(await asyncio.wait_for(source.recv(), quiet))


async def _join(relay: str, port: int, phone: str) -> None:
    """Pass on what `phone` and `pcode mobile` say, until either is gone."""
    try:
        local = connect(
            f"ws://127.0.0.1:{port}",
            additional_headers={mobile_access.RELAYED: "1"},
            compression=None,
            max_size=MAX_MESSAGE,
            proxy=None,
        )
        # The relay first: only for a phone that it has does this take a place there.
        async with _dial(relay, phone) as there, local as here:
            ways = [
                asyncio.create_task(_pass_on(there, here, QUIET_SECONDS)),
                asyncio.create_task(_pass_on(here, there, None)),
            ]
            try:
                await asyncio.wait(ways, return_when=asyncio.FIRST_COMPLETED)
            finally:
                for way in ways:
                    way.cancel()
                await asyncio.gather(*ways, return_exceptions=True)
    except Exception as error:  # One phone's, which tries again.
        logger.info("A phone from the relay did not get through: %s", type(error).__name__)


async def _answer(control: ClientConnection, check: str, challenge: str) -> None:
    if 0 < len(challenge) <= MAX_CHALLENGE and challenge.isascii():
        answer = f"{REFUSAL} {mobile_access.sign_check(challenge)}"
        with contextlib.suppress(ConnectionClosed):
            await control.send(json.dumps({"check": check, "answer": answer}))


async def _wait_for_phones(
    control: ClientConnection, relay: str, port: int, tasks: set[asyncio.Task]
) -> None:
    async for frame in control:
        try:
            message = json.loads(frame)
            phone, check = message.get("phone"), message.get("check")
        except ValueError, AttributeError, RecursionError:
            continue
        if len(tasks) >= MAX_TASKS:
            continue
        if isinstance(phone, str) and phone.replace("-", "").isalnum():
            task = asyncio.create_task(_join(relay, port, phone))
        elif isinstance(check, str):
            challenge = str(message.get("challenge", ""))
            task = asyncio.create_task(_answer(control, check, challenge))
        else:
            continue
        tasks.add(task)
        task.add_done_callback(tasks.discard)


async def _stay(relay: str, port: int) -> None:
    """Wait in the relay's room, and come back whenever that ends. Phones that came in
    stay meanwhile."""
    wait, said = 1.0, ""
    tasks: set[asyncio.Task] = set()
    try:
        while True:
            started, control, problem = time.monotonic(), None, "The relay closed the connection."
            reason = ""
            try:
                async with _dial(relay) as control:
                    print(f"Phones can come through {relay}", flush=True)
                    _note(relay, "Your phone can reach this Mac from anywhere.", ready=True)
                    said = ""
                    await _wait_for_phones(control, relay, port, tasks)
            except Exception as error:  # A proxy or a key can fail in many ways.
                problem, reason = _why(error), _reason(error)
            if time.monotonic() - started > MAX_WAIT_SECONDS:
                wait = 1.0
            if control is not None and control.close_code == REPLACED:
                # Coming back at once would only drive that one out in turn.
                problem = "Another Mac or `pcode mobile` with the same key took this one's place."
                wait = MAX_WAIT_SECONDS
            _note(relay, problem, sign_in=reason == SIGN_IN)
            if problem != said:  # Once, and not at every try.
                logger.warning("Lost the relay %s: %s", relay, problem)
                said = problem
            pause = REFUSED_SECONDS if reason in REASONS else wait
            await asyncio.sleep(pause * random.uniform(0.5, 1))
            wait = min(wait * 2, MAX_WAIT_SECONDS)
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


async def follow(port: int) -> None:
    """Keep to whichever relay is chosen, for `pcode mobile` on `port`."""
    chosen, staying = ("", ""), None
    _state_path().unlink(missing_ok=True)  # One that was killed left its own behind.
    try:
        while True:
            try:
                wanted = _chosen()
            except OSError, ValueError:
                wanted = chosen
            if wanted != chosen or (staying is not None and staying.done()):
                if staying is not None:
                    staying.cancel()
                    [ended] = await asyncio.gather(staying, return_exceptions=True)
                    if isinstance(ended, Exception):
                        logger.error("The relay's connection failed", exc_info=ended)
                chosen, relay = wanted, wanted[0]
                _state_path().unlink(missing_ok=True)
                staying = asyncio.create_task(_stay(relay, port)) if relay else None
            await asyncio.sleep(CONFIG_SECONDS)
    finally:
        if staying is not None:
            staying.cancel()
            await asyncio.gather(staying, return_exceptions=True)
