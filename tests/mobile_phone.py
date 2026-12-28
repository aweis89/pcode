"""An iPhone app's side of `pcode.mobile_access`, for tests."""

import base64
import contextlib
import hashlib
import hmac
import json
from urllib.parse import parse_qs, urlsplit

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey, Ed25519PublicKey
from websockets.asyncio.client import connect

from pcode import mobile_access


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

    def answer(self, nonce: str) -> tuple[dict, bytes]:
        """What it answers a challenge, and what the Mac has to have signed then."""
        own = encoded(b"n" * 32)
        parts = self.mac, self.key, nonce, own
        statement = "\n".join(("pcode mobile phone 1", *parts)).encode()
        answer = {
            "type": "auth", "key": self.key, "nonce": own, "name": self.name,
            "signature": encoded(self.private.sign(statement)),
        }  # fmt: skip
        if self.code:
            answer["code"] = hmac.new(self.code.encode(), statement, hashlib.sha256).hexdigest()
        return answer, "\n".join(("pcode mobile mac 1", *parts)).encode()

    @contextlib.asynccontextmanager
    async def connected(self, url: str):
        async with connect(url) as socket:
            challenge = json.loads(await socket.recv())
            assert challenge["type"] == "challenge"
            answer, expected = self.answer(challenge["nonce"])
            await socket.send(json.dumps(answer))
            reply = json.loads(await socket.recv())
            if reply["type"] == "refused":
                raise Refused(reply["reason"])
            mac = Ed25519PublicKey.from_public_bytes(base64.b64decode(self.mac))
            mac.verify(base64.b64decode(reply["signature"]), expected)
            self.code = ""
            yield socket


@contextlib.asynccontextmanager
async def phone_connected(server):
    """A connection of a phone this Mac has just been told to let in."""
    phone = Phone()
    phone.mac, phone.code = mobile_access.public_key(), mobile_access.new_code().secret
    async with phone.connected(address(server)) as socket:
        yield socket
