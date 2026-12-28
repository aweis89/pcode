"""Which phones `pcode mobile` lets in."""

import asyncio
import base64
import hashlib
import hmac
import json
import stat
import urllib.error
import urllib.request

import pytest
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from mobile_phone import Phone, Refused, address, encoded
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed, InvalidStatus

from pcode import mobile, mobile_access, mobile_setup


@pytest.fixture(autouse=True)
def state(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.setattr(mobile, "list_models", lambda: [])
    monkeypatch.setattr(mobile, "ACCESS_SECONDS", 0.01)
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


def test_an_answer_is_good_for_one_connection_and_one_key():
    async def refused(url, change) -> None:
        async with connect(url) as socket:
            nonce = json.loads(await socket.recv())["nonce"]
            await socket.send(json.dumps(change(nonce)))
            assert json.loads(await socket.recv())["type"] == "refused"

    async def run():
        async with mobile.listen(0) as server:
            url, phone, thief = address(server), scanned(), Phone()
            old = phone.answer("another nonce")[0]
            await refused(url, lambda nonce: old)
            # Someone in between, who puts a key of their own in the place of the phone's.
            await refused(url, lambda nonce: phone.answer(nonce)[0] | {"key": thief.key})
            thief.mac = phone.mac
            await refused(
                url, lambda nonce: thief.answer(nonce)[0] | {"code": phone.answer(nonce)[0]["code"]}
            )
            await refused(url, lambda nonce: {"type": "auth", "key": "\ud800", "code": "é"})
            await refused(url, lambda nonce: {"type": "open", "session": "a"})
            # Its code is still good.
            async with phone.connected(url):
                pass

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


def share_token(token: str = "secret") -> dict:
    """A Mac from before phones had keys. What its phones send."""
    mobile_access.state_dir().mkdir(exist_ok=True)
    mobile_access.old_token_path().write_text(token)
    return {"Authorization": f"Bearer {token}"}


async def enroll(socket, phone: Phone, **change) -> str:
    """Hand in the phone's key over a connection with the shared token. What went wrong."""
    message = {"type": "enroll", "tag": "t", "key": phone.key, "name": "iPhone"} | change
    await socket.send(json.dumps(message))
    async with asyncio.timeout(10):
        while (reply := json.loads(await socket.recv())).get("tag") != "t":
            pass
    return reply["error"]


def test_a_phone_with_the_shared_token_swaps_it_for_a_key_and_others_keep_theirs():
    async def run():
        async with mobile.listen(0) as server:
            url = address(server)
            for token, sent in (
                ("", "Bearer "),
                ("", "Bearer secret"),
                ("another", "Bearer secret"),
            ):
                share_token(token)
                with pytest.raises(InvalidStatus) as refused:
                    await connect(url, additional_headers={"Authorization": sent})
                assert refused.value.response.status_code == 401
            bearer = share_token()
            assert mobile_setup._phones(running=True)[0]["id"] == mobile_access.OLD_PHONES
            phone = Phone()
            async with (
                connect(url, additional_headers=bearer) as old,
                connect(url, additional_headers=bearer) as other,
            ):
                phone.mac = (await hello(old))["key"]
                assert await enroll(old, phone, key="x")
                assert await enroll(old, phone) == ""
                async with phone.connected(url):
                    pass
                assert (await hello(other))["key"]
                # It goes by its key now, though it came with the token.
                mobile_access.remove(mobile_access.phones()[0].id)
                await cut_off(old)
                # Which it may still have, so that goes too.
                await cut_off(other)
            with pytest.raises(InvalidStatus):
                await connect(url, additional_headers=bearer)

    asyncio.run(run())


def test_no_key_is_taken_once_the_shared_token_is_gone(monkeypatch):
    monkeypatch.setattr(mobile, "ACCESS_SECONDS", 60)  # The connection outlives it.

    async def run():
        async with mobile.listen(0) as server:
            async with connect(address(server), additional_headers=share_token()) as old:
                mobile_access.remove_all()
                assert await enroll(old, Phone())

    asyncio.run(run())
    assert mobile_access.phones() == []


def test_the_shared_token_goes_once_nobody_uses_it(monkeypatch):
    share_token()
    mobile_access.retire_old_token(0.0)
    assert mobile_access.old_token()  # No phone was updated yet.
    phone = mobile_access.enroll(Phone().key, "iPhone")
    mobile_access.retire_old_token(0.0)
    assert mobile_access.old_token()
    later = phone.added + mobile_access.OLD_TOKEN_SECONDS + 60
    monkeypatch.setattr(mobile_access.time, "time", lambda: later)
    mobile_access.retire_old_token(later - 3600)
    assert mobile_access.old_token()
    mobile_access.retire_old_token(phone.added)
    assert not mobile_access.old_token()


def test_a_removed_phone_is_cut_off_without_its_consent():
    async def run():
        async with mobile.listen(0) as server:
            async with scanned().connected(address(server)) as phone:
                phone.transport.pause_reading()  # It never sees that it should close.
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
                assert json.loads(await second.recv())["type"] == "challenge"
                # Nested too deep to read.
                await second.send("[" * 100_000)
                await cut_off(second)

    asyncio.run(run())


def test_an_older_app_still_gets_its_proof(state):
    state.mkdir()
    mobile_access.old_token_path().write_text("secret")

    def ask(url: str) -> str:
        request = urllib.request.Request(url, headers={"X-Pcode-Challenge": "abc"})
        with pytest.raises(urllib.error.HTTPError) as refused:
            urllib.request.urlopen(request, timeout=5)
        return refused.value.read().decode().strip()

    async def run():
        async with mobile.listen(0) as server:
            return await asyncio.to_thread(ask, address(server).replace("ws", "http", 1))

    proof = hmac.new(b"secret", b"pcode mobile abc", hashlib.sha256).hexdigest()
    assert asyncio.run(run()) == f"Wrong or missing token. {proof}"


def test_the_iphone_app_signs_the_same():
    """`PhoneKeyTests` in app/ios/Tests has the same values."""
    mac, phone = (Ed25519PrivateKey.from_private_bytes(bytes([n]) * 32) for n in (1, 2))
    keys = [encoded(key.public_key().public_bytes_raw()) for key in (mac, phone)]
    nonces = [encoded(bytes([n]) * 32) for n in (3, 4)]
    signed = mobile_access._statement("phone", *keys, *nonces)
    assert encoded(phone.sign(signed)) == (
        "yKVa/N/TeoG0mGCFYbm/pt56RNTA35VcfsXnP6+tssUGMvWt9YjJXkHpWg1zTDVLvvvm87Dcs54JmGSrHIQIBA=="
    )
    code = hmac.new(b"secret", signed, hashlib.sha256).hexdigest()
    assert code == "50a93b66603503c1b98a4656039ee5d0dcf9283c8217c709b5752c418caa1a17"
    assert encoded(mac.sign(mobile_access._statement("mac", *keys, *nonces))) == (
        "hdr66g1f63x7ACmnHad/TSYjD0bvSKcflcLb28WbSQhtjpyTl3+IL/YhQ47WDt6Hei5VRT91fCDu4aSPw3r0Dg=="
    )
    assert encoded(mac.sign(mobile_access._check("abc"))) == (
        "6My4mZcYwHXHrpoHxoET9ebVBrdDTRyYvI/ny9qtIqi+PghhJNH4mF/GpqXJ+p4yyuXBH2hQUb1xDlZqgAHQDQ=="
    )
    assert base64.b64decode(keys[0]) == mac.public_key().public_bytes_raw()
