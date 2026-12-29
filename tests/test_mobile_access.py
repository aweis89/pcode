"""Which phones `pcode mobile` lets in."""

import asyncio
import base64
import hashlib
import hmac
import json
import stat

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from mobile_phone import Phone, Refused, address, begin, encoded
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed, InvalidStatus

from pcode import mobile, mobile_access, mobile_network, mobile_phones, mobile_setup


@pytest.fixture(autouse=True)
def state(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.setattr(mobile, "list_models", lambda: [])
    monkeypatch.setattr(mobile_phones, "ACCESS_SECONDS", 0.01)
    return tmp_path / "pcode"


def scanned(name: str = "iPhone") -> Phone:
    phone = Phone(name)
    phone.scan(mobile_setup.link("ws://unused")["link"])
    return phone


async def hello(socket) -> dict:
    message = json.loads(await socket.recv())
    assert message["type"] == "hello"
    return message


async def cut_off(socket) -> None:
    async with asyncio.timeout(10):
        with pytest.raises(ConnectionClosed):
            while True:
                await socket.recv()


def test_a_code_lets_in_one_phone_which_then_needs_none(state):
    async def run():
        async with mobile.listen(0) as server:
            url, phone = address(server), scanned()
            code = phone.code
            for _ in range(2):  # The second time by its key alone.
                async with phone.connected(url) as socket:
                    assert (await hello(socket))["version"] == mobile.VERSION
            other = Phone()
            other.mac, other.code = phone.mac, code
            with pytest.raises(Refused, match="code"):
                async with other.connected(url):
                    pass
            other.code = ""
            with pytest.raises(Refused, match="phone"):
                async with other.connected(url):
                    pass

    asyncio.run(run())
    assert [phone.name for phone in mobile_access.phones()] == ["iPhone"]
    private = [path for path in state.iterdir() if path.suffix != ".lock"]
    assert private and all(stat.S_IMODE(path.stat().st_mode) == 0o600 for path in private)


def test_a_code_expires(monkeypatch):
    monkeypatch.setattr(mobile_access, "CODE_SECONDS", -1)

    async def run():
        async with mobile.listen(0) as server:
            with pytest.raises(Refused, match="code"):
                async with scanned().connected(address(server)):
                    pass

    asyncio.run(run())


async def reply_to(url: str, answer) -> str:
    """What the Mac says to `answer`, which is given the name of the channel."""
    async with connect(url) as socket:
        channel = await begin(socket)
        await channel.recv()
        await channel.send(json.dumps(answer(channel.session)))
        return json.loads(await channel.recv())["type"]


def test_an_answer_is_good_for_one_connection_and_one_key():
    async def run():
        async with mobile.listen(0) as server:
            url, phone, thief = address(server), scanned(), Phone()
            thief.mac = phone.mac
            other = scanned()
            other.mac = thief.key
            for answer in (
                lambda session: phone.answer(b"another channel".ljust(32)),
                # A phone that thinks it talks to another computer, which passes it on.
                other.answer,
                # Someone who puts a key of their own in the place of the phone's.
                lambda session: phone.answer(session) | {"key": thief.key},
                lambda session: thief.answer(session) | {"code": phone.answer(session)["code"]},
                lambda session: {"type": "auth", "key": "\ud800", "code": "é"},
                lambda session: phone.answer(session) | {"name": None},
                lambda session: {"type": "open", "session": "a"},
            ):
                assert await reply_to(url, answer) == "refused"
            with pytest.raises(ConnectionClosed):
                await reply_to(url, lambda session: phone.answer(session) | {"name": "x" * 5000})
            assert mobile_access.phones() == []
            # Its code is still good.
            async with phone.connected(url):
                pass

    asyncio.run(run())


def test_of_many_phones_at_once_a_code_lets_in_one():
    async def run():
        async with mobile.listen(0) as server:
            url, first = address(server), scanned()

            async def enter() -> bool:
                phone = Phone()
                phone.mac, phone.code = first.mac, first.code
                try:
                    async with phone.connected(url):
                        return True
                except Refused:
                    return False

            assert sum(await asyncio.gather(*(enter() for _ in range(6)))) == 1

    asyncio.run(run())
    assert len(mobile_access.phones()) == 1


@pytest.mark.parametrize(
    "headers",
    [
        [("Upgrade", "websocket"), ("Upgrade", "websocket")],
        [("X-Pcode-Identity", "a"), ("X-Pcode-Identity", "b")],
        [("X-Pcode-Identity", "a" * 200)],
    ],
)
def test_a_question_of_another_form_is_refused_without_proof(headers):
    async def run():
        async with mobile.listen(0) as server:
            port = server.sockets[0].getsockname()[1]
            reader, writer = await asyncio.open_connection("127.0.0.1", port)
            lines = ["GET / HTTP/1.1", "Host: a", *(f"{name}: {value}" for name, value in headers)]
            writer.write("\r\n".join([*lines, "", ""]).encode())
            answer = (await reader.read()).decode()
            writer.close()
            assert " 401 " in answer.splitlines()[0]
            assert answer.strip().endswith(mobile_network.REFUSAL)

    asyncio.run(run())


def test_a_connection_that_never_says_who_it_is_ends(monkeypatch):
    monkeypatch.setattr(mobile_access, "HANDSHAKE_SECONDS", 0.05)

    async def run():
        async with mobile.listen(0) as server, connect(address(server)) as socket:
            await cut_off(socket)

    asyncio.run(run())


def test_a_web_page_is_refused():
    async def run():
        async with mobile.listen(0) as server:
            with pytest.raises(InvalidStatus) as refused:
                await connect(address(server), origin="https://example.com")
            assert refused.value.response.status_code == 403

    asyncio.run(run())


def test_removing_a_phone_cuts_off_that_one_alone():
    async def run():
        async with mobile.listen(0) as server:
            url, lost, kept = address(server), scanned(), scanned()
            async with lost.connected(url) as gone, kept.connected(url) as stays:
                mobile_access.remove(mobile_access.phones()[0].id)
                await cut_off(gone)
                await stays.send(json.dumps({"type": "diff", "tag": "t", "file": "x"}))
                async with asyncio.timeout(10):
                    while json.loads(await stays.recv()).get("tag") != "t":
                        pass
                with pytest.raises(Refused, match="phone"):
                    async with lost.connected(url):
                        pass
                mobile_access.remove_all()
                await cut_off(stays)

    asyncio.run(run())


def test_a_removed_phone_is_cut_off_without_its_consent():
    async def run():
        async with mobile.listen(0) as server:
            async with scanned().connected(address(server)) as phone:
                phone._socket.transport.pause_reading()  # It never sees that it should close.
                mobile_access.remove_all()
                async with asyncio.timeout(3):
                    while server.connections:
                        await asyncio.sleep(0.01)

    asyncio.run(run())


def test_strangers_do_not_keep_a_phone_out(monkeypatch):
    monkeypatch.setattr(mobile, "MAX_STRANGERS", 2)

    async def run():
        async with mobile.listen(0) as server:
            url = address(server)
            async with connect(url) as first, connect(url) as second, scanned().connected(url):
                await cut_off(first)
                channel = await begin(second)
                # Nested too deep to read.
                await channel.send("[" * 4000)
                await cut_off(channel)

    asyncio.run(run())


def test_the_token_phones_once_shared_opens_nothing(state):
    state.mkdir()
    (state / "mobile-token").write_text("secret")

    async def run():
        async with mobile.listen(0) as server:
            bearer = {"Authorization": "Bearer secret"}
            async with connect(address(server), additional_headers=bearer) as socket:
                await socket.send(json.dumps({"type": "open", "session": "s"}))
                await cut_off(socket)

    asyncio.run(run())


def test_the_iphone_app_signs_the_same():
    """`PhoneKeyTests` in app/ios/Tests has the same values."""
    mac, phone = (Ed25519PrivateKey.from_private_bytes(bytes([n]) * 32) for n in (1, 2))
    keys = [encoded(key.public_key().public_bytes_raw()) for key in (mac, phone)]
    signed = mobile_access._statement("phone", bytes([3]) * 32, *keys)
    assert encoded(phone.sign(signed)) == (
        "1MJ2PQHMkd4LmN1FXSjmNt9W2DLxNqJmJTrxCv43DuCdPqVbs1obDFArIgnrS8YKZOj0IjcdUa4IaLTCBpk3AQ=="
    )
    assert (
        hmac.new(b"secret", signed, hashlib.sha256).hexdigest()
        == "bb74b735255750643c8429ad6349f3e00b60e0fcc975924d4e3325bbd02c97e1"
    )
    signed = mobile_access._statement("mac", bytes([3]) * 32, keys[0])
    assert encoded(mac.sign(signed)) == (
        "WKHiGORmel9oqyrOQ9Ngsz2soZYzOAyH/owjkzKusfCaTu1yNBhGcJkGPx7I9+0Nsl/5X42p9hWH5AdBCAAJBw=="
    )
    assert encoded(mac.sign(mobile_access._check("abc"))) == (
        "6My4mZcYwHXHrpoHxoET9ebVBrdDTRyYvI/ny9qtIqi+PghhJNH4mF/GpqXJ+p4yyuXBH2hQUb1xDlZqgAHQDQ=="
    )
    assert base64.b64decode(keys[0]) == mac.public_key().public_bytes_raw()
