"""Which phones may use `pcode mobile`, and how each one proves that it is one of them.

Every phone has an Ed25519 key of its own, which never leaves it, and this Mac has one too.
A phone is let in the first time by a code (the QR code): this Mac's public key, and a
secret that works once and for `CODE_SECONDS`. Both sides then remember the other's public
key, so nothing that is sent, or saved here about a phone, lets anyone else in.

It happens in the first messages of an encrypted channel (`pcode.mobile_channel`), and not in
HTTP headers, so it is the same through a relay, which can't read it:

    {"type": "mac", "signature"}                                # this Mac, which the phone
                                                                # checks before all else
    {"type": "auth", "key", "signature", "name",                # the phone
     "code": HMAC of what it signed with the code's secret}     # until it was let in once
    {"type": "welcome"}                                         # this Mac
    {"type": "refused", "reason": "code" | "phone"}             # or this, and it is closed

Both sign who they are and the name of the channel, which no other has. So an answer is of no
use to another computer or another time, and nobody in between can read or change what follows.
"""

from __future__ import annotations

import asyncio
import base64
import contextlib
import fcntl
import hashlib
import hmac
import json
import os
import secrets
import tempfile
import time
from collections.abc import Iterator
from dataclasses import asdict, dataclass
from pathlib import Path

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey

from pcode.mobile_channel import Broken, Channel, accept

CODE_SECONDS = 600.0
# The longest answer of a phone that is read. It has about 400 characters.
MAX_HANDSHAKE = 4096
# How long a connection may take to say who it is.
HANDSHAKE_SECONDS = 15.0
# Codes that work at once: Settings may show one while `make ios-device` uses another.
MAX_CODES = 5
MAX_NAME = 40
# The header by which `pcode.mobile_relay` says it is the one that connects, and what it passes
# on to the relay, before the welcome: from here on a phone that may come in is speaking. No
# phone gets to see that, as it would not be encrypted.
RELAYED, KNOWN = "X-Pcode-Relayed", "known"


def state_dir() -> Path:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local" / "state")
    return state / "pcode"


@dataclass(frozen=True)
class Phone:
    id: str
    name: str
    # Its public key, in base64.
    key: str
    added: float


@dataclass(frozen=True)
class Code:
    secret: str
    expires: float

    @property
    def id(self) -> str:
        """Names it without giving it away."""
        return hashlib.sha256(self.secret.encode()).hexdigest()[:12]


# MARK: This Mac's key


def _key_path() -> Path:
    return state_dir() / "mobile-key"


def _mac_key() -> Ed25519PrivateKey:
    """Made on first use, and readable by this user alone."""
    path = _key_path()
    try:
        saved = path.read_text()
    except FileNotFoundError:
        new = base64.b64encode(Ed25519PrivateKey.generate().private_bytes_raw()).decode()
        # Linked in place whole, so of two that make one at once both use the first.
        with _written(path, new) as temporary, contextlib.suppress(FileExistsError):
            os.link(temporary, path)
        saved = path.read_text()
    try:
        return Ed25519PrivateKey.from_private_bytes(base64.b64decode(saved, validate=True))
    except ValueError:
        message = f"{path} is damaged. Delete it, then connect your phones again."
        raise ValueError(message) from None


def public_key() -> str:
    return _encoded(_mac_key().public_key().public_bytes_raw())


def _encoded(data: bytes) -> str:
    return base64.b64encode(data).decode()


def sign_for_relay(statement: str) -> str:
    """Proof to a relay (`pcode.mobile_relay`), which nothing else signed can pass for."""
    return _encoded(_mac_key().sign(f"pcode mobile relay 1\n{statement}".encode()))


def sign_check(challenge: str) -> str:
    """Proof, to anyone who asks, that this is the Mac with `public_key`."""
    return _encoded(_mac_key().sign(_check(challenge)))


def is_signed_check(signature: str, challenge: str) -> bool:
    return _is_signed(public_key(), signature, _check(challenge))


def _check(challenge: str) -> bytes:
    # Begins unlike what a handshake signs, so neither can pass for the other.
    return f"pcode mobile check\n{challenge}".encode()


def _is_signed(key: str, signature: str, message: bytes) -> bool:
    try:
        public = Ed25519PublicKey.from_public_bytes(base64.b64decode(key, validate=True))
        public.verify(base64.b64decode(signature, validate=True), message)
    except InvalidSignature, ValueError:
        return False
    return True


# MARK: The phones


def _phones_path() -> Path:
    return state_dir() / "mobile-access.json"


@contextlib.contextmanager
def _written(path: Path, text: str) -> Iterator[Path]:
    """A private file beside `path` that holds `text`, to be put in its place."""
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    descriptor, name = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}-")
    temporary = Path(name)
    try:
        with os.fdopen(descriptor, "w") as file:
            file.write(text)
        yield temporary
    finally:
        temporary.unlink(missing_ok=True)


def write_private(path: Path, text: str) -> None:
    with _written(path, text) as temporary:
        temporary.replace(path)


def _read() -> tuple[list[Phone], list[Code]]:
    path = _phones_path()
    try:
        saved = json.loads(path.read_text())
        phones = [Phone(**phone) for phone in saved["phones"]]
        codes = [Code(**code) for code in saved["codes"]]
    except FileNotFoundError:
        return [], []
    except (ValueError, KeyError, TypeError) as error:
        raise ValueError(f"{path} is damaged. Reset Access starts a new one.") from error
    return phones, [code for code in codes if code.expires > time.time()]


def _write(phones: list[Phone], codes: list[Code]) -> None:
    path = _phones_path()
    saved = {"phones": [asdict(phone) for phone in phones], "codes": [asdict(c) for c in codes]}
    with _written(path, json.dumps(saved)) as temporary:
        temporary.replace(path)


@contextlib.contextmanager
def _locked() -> Iterator[None]:
    """The server and `pcode mobile link` both change the file."""
    path = _phones_path().with_suffix(".lock")
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with path.open("w") as file:
        fcntl.flock(file, fcntl.LOCK_EX)
        yield


def phones() -> list[Phone]:
    return _read()[0]


def codes() -> list[str]:
    """The IDs of the codes nobody has used yet."""
    return [code.id for code in _read()[1]]


def new_code() -> Code:
    code = Code(secrets.token_urlsafe(32), time.time() + CODE_SECONDS)
    with _locked():
        known, waiting = _read()
        _write(known, [*waiting, code][-MAX_CODES:])
    return code


def remove(identity: str) -> None:
    with _locked():
        known, waiting = _read()
        _write([phone for phone in known if phone.id != identity], waiting)


def remove_all() -> None:
    """No phone, and no code shown before, gets in again."""
    with _locked():
        _write([], [])


def allowed() -> set[str]:
    """The IDs of the phones that may be connected."""
    return {phone.id for phone in phones()}


def _add(known: list[Phone], key: str, name: str) -> Phone:
    # iOS says only "iPhone" to an app, so a second one is told apart by a number.
    base = " ".join("".join(c for c in name if c.isprintable()).split())[:MAX_NAME] or "iPhone"
    taken, unique, number = {phone.name for phone in known}, base, 1
    while unique in taken:
        number += 1
        unique = f"{base} {number}"
    phone = Phone(secrets.token_hex(8), unique, key, time.time())
    known.append(phone)
    return phone


# MARK: Getting in


def _statement(who: str, session: bytes, *keys: str) -> bytes:
    """What `who` signs: "mac" with its key, "phone" with the Mac's and its own."""
    return "\n".join((f"pcode mobile {who} 2", *keys, _encoded(session))).encode()


def _admit(answer: dict, session: bytes) -> Phone | None:
    """The phone that `answer` is from, if it may come in."""
    parts = [answer.get(part, "") for part in ("key", "signature", "name", "code")]
    if answer.get("type") != "auth" or not all(isinstance(part, str) for part in parts):
        return None
    key, signature, name, proof = parts
    if not (key + signature + proof).isascii():
        return None
    statement = _statement("phone", session, public_key(), key)
    if not _is_signed(key, signature, statement):
        return None
    with _locked():
        known, waiting = _read()
        used = next(
            (code for code in waiting if proof and hmac.compare_digest(
                hmac.new(code.secret.encode(), statement, hashlib.sha256).hexdigest().encode(),
                proof.encode(),
            )),
            None,
        )  # fmt: skip
        phone = next((phone for phone in known if phone.key == key), None)
        if phone is None and used:
            phone = _add(known, key, name)
        if used:
            _write(known, [code for code in waiting if code is not used])
    return phone


async def shake_hands(socket) -> tuple[Phone, Channel] | None:
    """The phone at the other end, once it proved who it is, and the channel to it. None when
    it may not come in."""
    try:
        async with asyncio.timeout(HANDSHAKE_SECONDS):
            channel = await accept(socket)
            signature = _mac_key().sign(_statement("mac", channel.session, public_key()))
            await channel.send(json.dumps({"type": "mac", "signature": _encoded(signature)}))
            message = await channel.recv()
        if len(message) > MAX_HANDSHAKE:
            return None
        answer = json.loads(message)
    except TimeoutError, Broken, ValueError, RecursionError:
        return None
    if not isinstance(answer, dict):
        return None
    phone = await asyncio.to_thread(_admit, answer, channel.session)
    if phone is None:
        reason = "code" if answer.get("code") else "phone"
        await channel.send(json.dumps({"type": "refused", "reason": reason}))
        return None
    if RELAYED in socket.request.headers:
        await socket.send(KNOWN)
    await channel.send(json.dumps({"type": "welcome"}))
    return phone, channel
