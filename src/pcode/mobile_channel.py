"""What a phone and this Mac say, encrypted from one to the other, whoever passes it on.

This is the Noise Protocol (https://noiseprotocol.org/noise.html), as
Noise_NN_25519_ChaChaPoly_SHA256. Each side makes a key for this one connection, so what was
recorded can't be read later, even with the keys that are saved. NN says nothing about who is
there: `pcode.mobile_access` has both sign `Channel.session`, which names this exchange and no
other (section 11.2 of the specification), so someone in between can't hold one with each.

The phone begins. Each line is one binary WebSocket message:

    phone's key for this connection                                 # 32 bytes
    this Mac's, and an empty message that proves it has the secret  # 48 bytes
    one JSON object, encrypted                                      # and so on, both ways

Messages are numbered, so one that was changed, repeated, left out or moved ends the
connection. A relay still sees when they are sent, and how long they are. Noise limits a
message to 64 KB so that it fits a small buffer; ours can be longer, which the cipher allows.

A longer message from this Mac is made smaller first, as encrypted ones can't be: a zero byte,
then raw deflate. Each on its own, so its length says nothing about those before it. Only this
way round: the Mac must not unpack what someone sends before it knows who they are.
"""

from __future__ import annotations

import asyncio
import hashlib
import hmac
import zlib
from collections.abc import AsyncIterator

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

NAME = b"Noise_NN_25519_ChaChaPoly_SHA256"
# Both sides have to mean the same by what follows. Change it when that changes.
PROLOGUE = b"pcode mobile 1"
KEY_BYTES = 32
# From how many bytes a message is made smaller. The handshake's are all shorter.
PACK_BYTES = 1024
PACKED = b"\0"  # What no JSON begins with.


class Broken(Exception):
    """What came is not what the other side sent, or not in its turn."""


class Cipher:
    """One direction."""

    def __init__(self, key: bytes) -> None:
        self._cipher = ChaCha20Poly1305(key)
        self._count = 0

    def _nonce(self) -> bytes:
        nonce = bytes(4) + self._count.to_bytes(8, "little")
        self._count += 1
        return nonce

    def seal(self, message: bytes, context: bytes = b"") -> bytes:
        return self._cipher.encrypt(self._nonce(), message, context)

    def open(self, sealed: bytes, context: bytes = b"") -> bytes:
        try:
            return self._cipher.decrypt(self._nonce(), sealed, context)
        except InvalidTag:
            raise Broken("A message was changed, repeated or left out.") from None


class Handshake:
    """What both sides mix in step: Noise's SymmetricState."""

    def __init__(self, prologue: bytes = PROLOGUE) -> None:
        # The name is as long as a hash, so it stands for its own.
        self.hash = self._chain = NAME
        self._cipher: Cipher | None = None
        self.mix_hash(prologue)

    def mix_hash(self, data: bytes) -> None:
        self.hash = hashlib.sha256(self.hash + data).digest()

    def _derive(self, secret: bytes) -> tuple[bytes, bytes]:
        extracted = hmac.digest(self._chain, secret, "sha256")
        first = hmac.digest(extracted, b"\x01", "sha256")
        return first, hmac.digest(extracted, first + b"\x02", "sha256")

    def mix_key(self, own: X25519PrivateKey, other: bytes) -> None:
        try:
            secret = own.exchange(X25519PublicKey.from_public_bytes(other))
        except ValueError:  # One that would make the secret known to all.
            raise Broken("That is not a key.") from None
        self._chain, key = self._derive(secret)
        self._cipher = Cipher(key)

    def seal(self, message: bytes) -> bytes:
        sealed = self._cipher.seal(message, self.hash) if self._cipher else message
        self.mix_hash(sealed)
        return sealed

    def open(self, sealed: bytes) -> bytes:
        message = self._cipher.open(sealed, self.hash) if self._cipher else sealed
        self.mix_hash(sealed)
        return message

    def split(self) -> tuple[Cipher, Cipher]:
        """For what the side that began sends, and for what the other does."""
        first, second = self._derive(b"")
        return Cipher(first), Cipher(second)


def pack(message: bytes) -> bytes:
    if len(message) < PACK_BYTES:
        return message
    packed = PACKED + zlib.compress(message, wbits=-zlib.MAX_WBITS)
    return packed if len(packed) < len(message) else message


class Channel:
    """A WebSocket, which only the two ends can read. Used as one that carries text."""

    def __init__(self, socket, reading: Cipher, writing: Cipher, session: bytes) -> None:
        self._socket = socket
        self._reading = reading
        self._writing = writing
        self._turn = asyncio.Lock()
        self._sending: set[asyncio.Task] = set()
        # Names this exchange, and is the same at both ends only.
        self.session = session

    async def send(self, text: str) -> None:
        # A task that is cancelled in here must not leave out the number its message has.
        sending = asyncio.create_task(self._send(pack(text.encode())))
        self._sending.add(sending)
        sending.add_done_callback(self._sent)
        await asyncio.shield(sending)

    def _sent(self, sending: asyncio.Task) -> None:
        self._sending.discard(sending)
        if not sending.cancelled():
            sending.exception()  # Looked at, for when nobody waits for it any more.

    async def _send(self, message: bytes) -> None:
        async with self._turn:  # They have to go in the order they are numbered.
            await self._socket.send(self._writing.seal(message))

    def _open(self, frame: str | bytes) -> str:
        if isinstance(frame, str):
            raise Broken("A message was not encrypted.")
        return self._reading.open(frame).decode()

    async def recv(self) -> str:
        return self._open(await self._socket.recv())

    async def __aiter__(self) -> AsyncIterator[str]:
        async for frame in self._socket:
            yield self._open(frame)

    async def close(self, code: int = 1000) -> None:
        await self._socket.close(code)


async def accept(socket) -> Channel:
    """The channel a phone begins over `socket`. It says nothing about which phone."""
    theirs = await socket.recv()
    if isinstance(theirs, str) or len(theirs) != KEY_BYTES:
        raise Broken("That is not how a phone begins.")
    shake, own = Handshake(), X25519PrivateKey.generate()
    shake.mix_hash(theirs)
    shake.open(b"")
    public = own.public_key().public_bytes_raw()
    shake.mix_hash(public)
    shake.mix_key(own, theirs)
    await socket.send(public + shake.seal(b""))
    reading, writing = shake.split()
    return Channel(socket, reading, writing, shake.hash)
