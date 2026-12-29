"""What passes between a phone and `pcode mobile`, and what a relay in between can do."""

import asyncio
import contextlib
import json
from pathlib import Path

import pytest
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey
from mobile_phone import Phone, address, begin
from websockets.asyncio.client import connect
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from pcode import mobile, mobile_channel, mobile_setup
from pcode.mobile_channel import Broken, Channel, Cipher, Handshake


@pytest.fixture(autouse=True)
def state(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.setattr(mobile, "list_models", lambda: [])


# Published for this protocol by two other implementations: cacophony and snow, in that order.
# `SecureChannelTests` in app/ios/Tests reads them too. The prologue, both sides' keys, then what
# each message holds and how it is sent.
VECTORS = json.loads((Path(__file__).parent / "data" / "noise_vectors.json").read_text())


@pytest.mark.parametrize("vector", VECTORS)
def test_it_is_the_noise_protocol(vector):
    prologue, first, second = (bytes.fromhex(vector[k]) for k in ("prologue", "first", "second"))
    keys = [X25519PrivateKey.from_private_bytes(key) for key in (first, second)]
    public = [key.public_key().public_bytes_raw() for key in keys]
    phone, mac = Handshake(prologue), Handshake(prologue)
    messages = [tuple(map(bytes.fromhex, message)) for message in vector["messages"]]
    [(hello, hello_sent), (answer, answer_sent), *rest] = messages

    for side in (phone, mac):
        side.mix_hash(public[0])
    assert public[0] + phone.seal(hello) == hello_sent
    assert mac.open(hello_sent[32:]) == hello
    for side, own, other in ((phone, keys[0], public[1]), (mac, keys[1], public[0])):
        side.mix_hash(public[1])
        side.mix_key(own, other)
    assert public[1] + mac.seal(answer) == answer_sent
    assert phone.open(answer_sent[32:]) == answer
    assert phone.hash == mac.hash
    if "hash" in vector:
        assert phone.hash.hex() == vector["hash"]

    sending, receiving = phone.split(), mac.split()
    for number, (message, sent) in enumerate(rest):
        assert sending[number % 2].seal(message) == sent
        assert receiving[number % 2].open(sent) == message


def test_the_iphone_app_begins_the_same():
    """`SecureChannelTests` in app/ios/Tests has the same values."""
    phone, mac = (X25519PrivateKey.from_private_bytes(bytes([n]) * 32) for n in (1, 2))
    shake = Handshake()
    shake.mix_hash(phone.public_key().public_bytes_raw())
    shake.open(b"")
    shake.mix_hash(mac.public_key().public_bytes_raw())
    shake.mix_key(mac, phone.public_key().public_bytes_raw())
    shake.seal(b"")
    assert shake.hash.hex() == "b5e146c1214bcd17e97608421d78483001f833b98b618e60fa75fac2172361cf"
    _, writing = shake.split()
    assert writing.seal(b"hello").hex() == "135708d176996d82ac2851a629311a10ceb231885b"


def test_a_longer_message_is_made_smaller_and_a_phone_cannot_send_one_so():
    long = json.dumps({"type": "rows", "text": "the same again " * 500})
    assert mobile_channel.pack(b"{}") == b"{}"
    assert len(mobile_channel.pack(long.encode())) < len(long) / 10
    noise = bytes(range(256)) * 4  # Nothing to gain.
    assert len(mobile_channel.pack(noise)) <= len(noise)

    async def run():
        async with relayed() as (relay, url), scanned().connected(url) as channel:
            await channel._send(mobile_channel.pack(long.encode()))
            with pytest.raises(ConnectionClosed):
                while True:
                    await channel.recv()

    asyncio.run(run())


class Relay:
    """Passes on what both sides send, keeps it, and may change it."""

    def __init__(self, url: str) -> None:
        self._url = url
        self.seen: list[tuple[str, bytes]] = []
        # Given who sent a message and its number, what to pass on in its place.
        self.change = lambda who, number, frame: [frame]

    async def _pass(self, who: str, source, target) -> None:
        number = 0
        with contextlib.suppress(ConnectionClosed):
            async for frame in source:
                self.seen.append((who, frame))
                for changed in self.change(who, number, frame):
                    await target.send(changed)
                number += 1
        await target.close()

    async def handle(self, phone) -> None:
        async with connect(self._url) as mac:
            await asyncio.gather(self._pass("phone", phone, mac), self._pass("mac", mac, phone))


@contextlib.asynccontextmanager
async def relayed():
    async with mobile.listen(0) as server:
        relay = Relay(address(server))
        async with serve(relay.handle, "127.0.0.1", 0) as between:
            yield relay, address(between)


def scanned() -> Phone:
    phone = Phone("Secret name")
    phone.scan(mobile_setup.link("ws://unused")["link"])
    return phone


async def ask(channel, tag: str) -> dict:
    await channel.send(json.dumps({"type": "diff", "tag": tag, "file": "secret file"}))
    async with asyncio.timeout(10):
        while (reply := json.loads(await channel.recv())).get("tag") != tag:
            pass
    return reply


def test_a_relay_passes_on_what_it_cannot_read():
    async def run():
        async with relayed() as (relay, url):
            phone = scanned()
            code, key = phone.code, phone.key
            async with phone.connected(url) as channel:
                await ask(channel, "secret tag")
            assert len(relay.seen) > 6
            for _, frame in relay.seen:
                assert isinstance(frame, bytes)
                for secret in ("secret", "Secret name", code, key, phone.mac, "type"):
                    assert secret.encode() not in frame
            # The same again looks like nothing before.
            before = {frame for _, frame in relay.seen}
            relay.seen.clear()
            async with phone.connected(url) as channel:
                await ask(channel, "secret tag")
            assert not before & {frame for _, frame in relay.seen}

    asyncio.run(run())


def flipped(frame: bytes) -> bytes:
    return frame[:-1] + bytes([frame[-1] ^ 1])


@pytest.mark.parametrize("who", ["phone", "mac"])
@pytest.mark.parametrize("number", [0, 1, 2])
@pytest.mark.parametrize(
    "change", [lambda frame: [flipped(frame)], lambda frame: [], lambda frame: [frame, frame]]
)
def test_a_relay_that_changes_repeats_or_drops_a_message_is_found_out(
    who, number, change, monkeypatch
):
    monkeypatch.setattr("pcode.mobile_access.HANDSHAKE_SECONDS", 0.5)

    async def run():
        async with relayed() as (relay, url):
            relay.change = lambda side, n, frame: (
                change(frame) if (side, n) == (who, number) else [frame]
            )
            # The connection ends, whichever side notices.
            with pytest.raises((Broken, ConnectionClosed, TimeoutError)):
                async with asyncio.timeout(5), scanned().connected(url) as channel:
                    await ask(channel, "first")
                    await ask(channel, "second")

    asyncio.run(run())


def test_a_command_sent_again_by_a_relay_is_not_done_again(monkeypatch):
    done = []

    async def diff(self, message):
        done.append(message["tag"])
        await self.send(type="done", tag=message["tag"], error="")

    monkeypatch.setattr(mobile._Connection, "_send_diff", diff)

    async def run():
        async with relayed() as (relay, url):
            relay.change = lambda who, number, frame: (
                [frame, frame] if (who, number) == ("phone", 2) else [frame]
            )
            async with scanned().connected(url) as channel:
                await channel.send(json.dumps({"type": "diff", "tag": "a", "file": "x"}))
                async with asyncio.timeout(10):
                    with pytest.raises(ConnectionClosed):
                        while True:
                            await channel.recv()

    asyncio.run(run())
    assert done in ([], ["a"])


def test_a_relay_with_a_channel_to_each_side_is_not_believed():
    """It can read both, but neither signature is for the channel the other side has."""

    async def run():
        async with mobile.listen(0) as server:

            async def handle(socket) -> None:
                phone = await mobile_channel.accept(socket)
                async with connect(address(server)) as onward:
                    mac = await begin(onward)
                    await phone.send(await mac.recv())
                    await phone.recv()

            async with serve(handle, "127.0.0.1", 0) as between:
                with pytest.raises(Exception) as refused:
                    async with scanned().connected(address(between)):
                        pass
                assert type(refused.value).__name__ == "InvalidSignature"

    asyncio.run(run())


@pytest.mark.parametrize("first", [b"", b"x" * 31, b"x" * 33, b"x" * 100_000, "x" * 32, bytes(32)])
def test_what_does_not_begin_a_channel_ends_the_connection(first):
    async def run():
        async with mobile.listen(0) as server, connect(address(server)) as socket:
            await socket.send(first)
            async with asyncio.timeout(5):
                with pytest.raises(ConnectionClosed):
                    await socket.recv()

    asyncio.run(run())


def test_a_send_that_is_cancelled_keeps_the_messages_in_step(caplog):
    class Slow:
        """Takes its time with each message, as one does for a phone that reads slowly."""

        def __init__(self) -> None:
            self.sent: list[bytes] = []
            self.calls = 0

        async def send(self, frame: bytes) -> None:
            # The first the longest: without a queue the others would overtake it.
            self.calls += 1
            await asyncio.sleep(0.03 if self.calls == 1 else 0.01)
            if len(self.sent) == 5:
                raise OSError("gone")
            self.sent.append(frame)

    async def run():
        socket, key = Slow(), bytes(32)
        channel = Channel(socket, Cipher(key), Cipher(key), b"")
        tasks = [asyncio.create_task(channel.send(str(n))) for n in range(5)]
        await asyncio.sleep(0.015)
        tasks[1].cancel()
        tasks[3].cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        await asyncio.sleep(0.05)
        reading = Cipher(key)
        assert [reading.open(frame) for frame in socket.sent] == [b"0", b"1", b"2", b"3", b"4"]
        last = asyncio.create_task(channel.send("5"))
        await asyncio.sleep(0)
        last.cancel()
        await asyncio.sleep(0.05)

    asyncio.run(run())
    assert not caplog.records
