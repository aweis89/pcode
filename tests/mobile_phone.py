"""An iPhone app's side of `pcode.mobile_access`, for tests."""

import base64
import contextlib
import hashlib
import hmac
import json
import zlib
from urllib.parse import parse_qs, urlsplit

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from websockets.asyncio.client import connect

from pcode import mobile_access
from pcode.mobile_channel import PACKED, Channel, Handshake


class Refused(Exception):
    """The Mac didn't let the phone in; its argument is the reason."""


def address(server) -> str:
    return f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"


def encoded(data: bytes) -> str:
    return base64.b64encode(data).decode()


class Phone:
    def __init__(self, name: str = "iPhone") -> None:
        self.name, self.private = name, Ed25519PrivateKey.generate()
        self.key = encoded(self.private.public_key().public_bytes_raw())
        self.mac, self.code = "", ""

    def scan(self, link: str) -> None:
        values = parse_qs(urlsplit(link).query)
        [self.mac], [self.code] = values["key"], values["code"]

    def answer(self, session: bytes) -> dict:
        """How it says who it is, in the channel that `session` names."""
        parts = "pcode mobile phone 2", self.mac, self.key, encoded(session)
        statement = "\n".join(parts).encode()
        answer = {
            "type": "auth", "key": self.key, "name": self.name,
            "signature": encoded(self.private.sign(statement)),
        }  # fmt: skip
        if self.code:
            answer["code"] = hmac.new(self.code.encode(), statement, hashlib.sha256).hexdigest()
        return answer

    @contextlib.asynccontextmanager
    async def connected(self, url: str):
        async with connect(url) as socket:
            channel = await begin(socket)
            signature = json.loads(await channel.recv())["signature"]
            mac = Ed25519PublicKey.from_public_bytes(base64.b64decode(self.mac))
            signed = "\n".join(("pcode mobile mac 2", self.mac, encoded(channel.session)))
            mac.verify(base64.b64decode(signature), signed.encode())
            await channel.send(json.dumps(self.answer(channel.session)))
            reply = json.loads(await channel.recv())
            if reply["type"] == "refused":
                raise Refused(reply["reason"])
            assert reply == {"type": "welcome"}
            self.code = ""
            yield channel


class PhoneChannel(Channel):
    """The phone's end, which gets the longer messages packed."""

    def _open(self, frame: str | bytes) -> str:
        assert isinstance(frame, bytes)
        message = self._reading.open(frame)
        if message.startswith(PACKED):
            message = zlib.decompress(message[1:], wbits=-zlib.MAX_WBITS)
        return message.decode()


async def begin(socket) -> Channel:
    """The channel, from the side that begins it."""
    shake, own = Handshake(), X25519PrivateKey.generate()
    public = own.public_key().public_bytes_raw()
    shake.mix_hash(public)
    await socket.send(public + shake.seal(b""))
    reply = await socket.recv()
    shake.mix_hash(reply[:32])
    shake.mix_key(own, reply[:32])
    assert shake.open(reply[32:]) == b""
    writing, reading = shake.split()
    return PhoneChannel(socket, reading, writing, shake.hash)


@contextlib.asynccontextmanager
async def phone_connected(server):
    """A connection of a phone this Mac has just been told to let in."""
    phone = Phone()
    phone.mac, phone.code = mobile_access.public_key(), mobile_access.new_code().secret
    async with phone.connected(address(server)) as socket:
        yield socket
