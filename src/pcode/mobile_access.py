"""Which phones may use `pcode mobile`, and how each one proves that it is one of them.

Every phone has an Ed25519 key of its own, which never leaves it, and this Mac has one too.
A phone is let in the first time by a code (the QR code): this Mac's public key, and a
secret that works once and for `CODE_SECONDS`. Both sides then remember the other's public
key, so nothing that is sent, or saved here about a phone, lets anyone else in.

It happens in the connection's first messages (`shake_hands`), and not in HTTP headers, so
it is the same through a relay:

    {"type": "challenge", "nonce": base64}                      # this Mac
    {"type": "auth", "key", "nonce", "signature", "name",       # the phone
     "code": HMAC of the same with the code's secret}           # until it was let in once
    {"type": "welcome", "signature"}                            # this Mac, which the phone
                                                                # checks before all else
    {"type": "refused", "reason": "code" | "phone"}             # or this, and it is closed

Both sign who they are, the public keys of both and both nonces, so an answer is of no use
to another computer or another time. That says who is there. It doesn't hide what follows:
the network does (Tailscale's encryption).

An app from before this sends the one token all phones shared (`old_token`), and no new one is
ever made. Once updated it hands in its key over that connection (`enroll`). Another phone may
not be updated yet, so the token goes only once nobody used it for `OLD_TOKEN_SECONDS`.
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

CODE_SECONDS = 600.0
# How long a connection may take to say who it is.
HANDSHAKE_SECONDS = 15.0
# Codes that work at once: Settings may show one while `make ios-device` uses another.
MAX_CODES = 5
MAX_NAME = 40
# How long after a phone got its key, and after the last use, the shared token still works.
OLD_TOKEN_SECONDS = 14 * 86400.0
# What stands for the phones that use the shared token.
OLD_PHONES = "old"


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
    # It had the shared token before.
    enrolled: bool = False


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
        if identity == OLD_PHONES:
            old_token_path().unlink(missing_ok=True)
            return
        known, waiting = _read()
        if any(phone.id == identity and phone.enrolled for phone in known):
            # It had the token, and would get back in with it.
            old_token_path().unlink(missing_ok=True)
        _write([phone for phone in known if phone.id != identity], waiting)


def remove_all() -> None:
    """No phone, and no code shown before, gets in again."""
    with _locked():
        old_token_path().unlink(missing_ok=True)
        _write([], [])


def allowed() -> set[str]:
    """The IDs of the phones that may be connected."""
    return {phone.id for phone in phones()} | ({OLD_PHONES} if old_token() else set())


def _add(known: list[Phone], key: str, name: str, *, enrolled: bool = False) -> Phone:
    # iOS says only "iPhone" to an app, so a second one is told apart by a number.
    base = " ".join("".join(c for c in name if c.isprintable()).split())[:MAX_NAME] or "iPhone"
    taken, unique, number = {phone.name for phone in known}, base, 1
    while unique in taken:
        number += 1
        unique = f"{base} {number}"
    phone = Phone(secrets.token_hex(8), unique, key, time.time(), enrolled)
    known.append(phone)
    return phone


def enroll(key: str, name: str) -> Phone:
    """Take the key of a phone that is connected with the shared token."""
    if len(base64.b64decode(key, validate=True)) != 32:
        raise ValueError("That is not a key.")
    with _locked():
        if not old_token():  # Removed, while the connection was still up.
            raise ValueError("The shared token no longer works.")
        known, waiting = _read()
        found = next((phone for phone in known if phone.key == key), None)
        if found is None:
            found = _add(known, key, name, enrolled=True)
            _write(known, waiting)
    return found


# MARK: Getting in


def _statement(who: str, mac: str, phone: str, mac_nonce: str, phone_nonce: str) -> bytes:
    """What `who` ("mac" or "phone") signs. No part can hold a line break."""
    return "\n".join((f"pcode mobile {who} 1", mac, phone, mac_nonce, phone_nonce)).encode()


def _admit(answer: dict, mac: str, nonce: str) -> tuple[Phone | None, bytes]:
    """The phone that `answer` is from, if it may come in, and what this Mac signs for it."""
    key, phone_nonce, signature, name, proof = (
        str(answer.get(part, "")) for part in ("key", "nonce", "signature", "name", "code")
    )
    if answer.get("type") != "auth" or not (key + phone_nonce + signature + proof).isascii():
        return None, b""
    statement = _statement("phone", mac, key, nonce, phone_nonce)
    if not _is_signed(key, signature, statement):
        return None, b""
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
    return phone, _statement("mac", mac, key, nonce, phone_nonce)


async def shake_hands(socket) -> Phone | None:
    """The phone at the other end, once it proved who it is. None when it may not come in."""
    mac, nonce = public_key(), _encoded(secrets.token_bytes(32))
    await socket.send(json.dumps({"type": "challenge", "nonce": nonce}))
    try:
        answer = json.loads(await asyncio.wait_for(socket.recv(), HANDSHAKE_SECONDS))
    except TimeoutError, ValueError, RecursionError:
        return None
    if not isinstance(answer, dict):
        return None
    phone, statement = await asyncio.to_thread(_admit, answer, mac, nonce)
    if phone is None:
        reason = "code" if answer.get("code") else "phone"
        await socket.send(json.dumps({"type": "refused", "reason": reason}))
        return None
    signature = _encoded(_mac_key().sign(statement))
    await socket.send(json.dumps({"type": "welcome", "signature": signature}))
    return phone


# MARK: The token phones shared


def old_token_path() -> Path:
    return state_dir() / "mobile-token"


def old_token() -> str:
    """ "" when there is none (any more)."""
    try:
        return old_token_path().read_text().strip()
    except FileNotFoundError:
        return ""


def retire_old_token(last_used: float) -> None:
    """Delete it once the phones that had it have keys, as far as anyone can tell."""
    if not old_token():
        return
    enrolled = [phone.added for phone in phones() if phone.enrolled]
    if enrolled and time.time() - max(*enrolled, last_used) > OLD_TOKEN_SECONDS:
        remove(OLD_PHONES)


def is_old_token(authorization: str) -> bool:
    token = old_token()
    return bool(token) and hmac.compare_digest(authorization.encode(), f"Bearer {token}".encode())


def old_proof(challenge: str) -> str:
    """What an app with the shared token expects of the Mac that has it too."""
    message = f"pcode mobile {challenge}".encode()
    return hmac.new(old_token().encode(), message, hashlib.sha256).hexdigest()
