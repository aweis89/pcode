"""`relay/worker.js` in Python, for tests where there is no Cloudflare."""

import asyncio
import base64
import contextlib
import json
import re
import time
import uuid
from urllib.parse import parse_qs, urlsplit

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from pcode.mobile_network import CHALLENGE


class StandIn:
    def __init__(self) -> None:
        self.url = ""
        self.macs: dict[str, object] = {}  # Where each waits, by its key.
        self._waiting: dict[str, asyncio.Future] = {}
        self._phones: dict[str, asyncio.Future] = {}
        self.wait = 2.0

    @contextlib.asynccontextmanager
    async def running(self):
        options = {"process_request": self._screen, "compression": None, "max_size": None}
        async with serve(self._handle, "127.0.0.1", 0, **options) as server:
            self.url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"
            yield self

    def _signed(self, request, key: str, phone: str) -> bool:
        stamp = request.headers.get("X-Pcode-Time", "0")
        host = urlsplit(self.url).netloc
        statement = "\n".join(("pcode mobile relay 1", host, key, phone, stamp))
        try:
            public = Ed25519PublicKey.from_public_bytes(base64.urlsafe_b64decode(key + "="))
            signature = request.headers.get("X-Pcode-Signature", "")
            public.verify(base64.b64decode(signature), statement.encode())
        except InvalidSignature, ValueError:
            return False
        return abs(time.time() - int(stamp)) < 300

    async def _ask(self, key: str, message: dict):
        [identity] = [message.get("phone") or message["check"]]
        if key not in self.macs:
            return None
        self._waiting[identity] = asyncio.get_running_loop().create_future()
        try:
            await self.macs[key].send(json.dumps(message))
            return await asyncio.wait_for(self._waiting[identity], self.wait)
        except TimeoutError, ConnectionClosed:
            return None
        finally:
            del self._waiting[identity]

    async def _screen(self, connection, request):
        parts = urlsplit(request.path)
        side, key = re.fullmatch(r"/(mac|phone)/([\w-]{43})", parts.path).groups()
        phone = parse_qs(parts.query).get("phone", [""])[0]
        if side == "mac":
            if not self._signed(request, key, phone):
                return connection.respond(401, "Not that Mac.\n")
            if phone and phone not in self._waiting:
                return connection.respond(410, "That phone is gone.\n")
        elif "Upgrade" not in request.headers:
            question = {"check": str(uuid.uuid4()), "challenge": request.headers[CHALLENGE]}
            answer = await self._ask(key, question)
            return connection.respond(401 if answer else 503, f"{answer or 'Absent.'}\n")
        else:
            phone = str(uuid.uuid4())
            self._phones[phone] = asyncio.get_running_loop().create_future()
            mac = await self._ask(key, {"phone": phone})
            if mac is None:
                return connection.respond(503, "Absent.\n")
            connection.mac = mac
        connection.about = side, key, phone
        return None

    async def _handle(self, socket) -> None:
        side, key, phone = socket.about
        if side == "phone":
            self._phones[phone].set_result(socket)
            return await self._pass_on(socket, socket.mac)
        if phone:
            self._waiting[phone].set_result(socket)
            return await self._pass_on(socket, await self._phones[phone], is_mac=True)
        if old := self.macs.get(key):
            await old.close(4000)
        self.macs[key] = socket
        with contextlib.suppress(ConnectionClosed):
            async for frame in socket:
                answer = json.loads(frame)
                if answer["check"] in self._waiting:
                    self._waiting[answer["check"]].set_result(answer["answer"])
        if self.macs.get(key) is socket:
            del self.macs[key]

    async def _pass_on(self, source, target, *, is_mac: bool = False) -> None:
        with contextlib.suppress(ConnectionClosed):
            async for frame in source:
                if is_mac and isinstance(frame, str):
                    assert frame == "known"  # For the relay.
                else:
                    await target.send(frame)
        await target.close()
