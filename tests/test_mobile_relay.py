"""Phones that come through a relay. With PCODE_TEST_RELAY=ws://127.0.0.1:8787 against the real
one, run by `wrangler dev --var 'MACS:*'` (dev/relay.md), else against a stand-in for it."""

import asyncio
import contextlib
import json
import os
import time
from types import SimpleNamespace
from urllib.parse import parse_qs, urlsplit

import pytest
from mobile_phone import Phone, Refused, address
from relay_stand_in import StandIn
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed, InvalidStatus

from pcode import mobile, mobile_access, mobile_network, mobile_relay, mobile_setup

REAL = os.environ.get("PCODE_TEST_RELAY", "")


@pytest.fixture(autouse=True)
def state(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.setattr(mobile, "list_models", lambda: [])
    monkeypatch.setattr(mobile, "ACCESS_SECONDS", 0.01)
    monkeypatch.setattr(mobile_relay, "CONFIG_SECONDS", 0.05)
    monkeypatch.setattr(mobile_relay, "MAX_WAIT_SECONDS", 0.2)


@contextlib.asynccontextmanager
async def relay():
    if REAL:
        yield REAL, None
    else:
        async with StandIn().running() as stand_in:
            yield stand_in.url, stand_in


async def until(condition) -> None:
    async with asyncio.timeout(15):
        while not await condition():
            await asyncio.sleep(0.05)


@contextlib.asynccontextmanager
async def reachable():
    """`pcode mobile` with its relay: where phones find it, and the stand-in."""
    async with relay() as (url, stand_in), mobile.listen(0) as server:
        mobile_relay.save(url)
        port = server.sockets[0].getsockname()[1]
        following = asyncio.create_task(mobile_relay.follow(port))
        found = mobile_relay.phone_url(url)
        try:
            await until(lambda: asyncio.to_thread(mobile_network.answers, found))
            yield found, stand_in, server
        finally:
            following.cancel()
            await asyncio.gather(following, return_exceptions=True)


def scanned(url: str) -> Phone:
    phone = Phone()
    phone.scan(mobile_setup.link(url)["link"])
    return phone


async def ask(channel, tag: str) -> None:
    await channel.send(json.dumps({"type": "ping", "tag": tag}))
    async with asyncio.timeout(10):
        while json.loads(await channel.recv()).get("tag") != tag:
            pass


async def cut_off(channel) -> None:
    async with asyncio.timeout(10):
        with pytest.raises(ConnectionClosed):
            while True:
                await channel.recv()


def test_phones_come_through_a_relay_as_they_would_directly():
    async def run():
        async with reachable() as (url, _, server):
            first, second = scanned(url), scanned(url)
            async with first.connected(url) as one, second.connected(url) as two:
                await ask(one, "a")
                await ask(two, "b")
                await ask(one, "c")
                # Too long for one buffer on the way.
                await one._send(json.dumps({"type": "nothing", "text": "x" * 900_000}).encode())
                await ask(one, "d")
                # The same phone, with the same key, on the network the Mac is in.
                async with first.connected(address(server)) as direct:
                    await ask(direct, "e")
            stranger = Phone()
            stranger.mac = first.mac
            with pytest.raises(Refused, match="phone"):
                async with stranger.connected(url):
                    pass
            async with first.connected(url) as again:
                await ask(again, "f")
            assert len(mobile_access.phones()) == 2

    asyncio.run(run())


def test_a_phone_that_is_removed_is_cut_off_through_a_relay_too():
    async def run():
        async with reachable() as (url, _, _), scanned(url).connected(url) as phone:
            mobile_access.remove_all()
            await cut_off(phone)

    asyncio.run(run())


def test_the_mac_sees_a_phone_leave_and_one_that_says_nothing_is_let_go(monkeypatch):
    async def run():
        async with reachable() as (url, _, server):

            async def nobody() -> bool:
                return not server.connections

            async with scanned(url).connected(url) as phone:
                await ask(phone, "a")
                assert server.connections
            await until(nobody)
            monkeypatch.setattr(mobile_relay, "QUIET_SECONDS", 0.3)
            async with scanned(url).connected(url) as phone:
                await cut_off(phone)

    asyncio.run(run())


def test_only_the_mac_itself_gets_its_place(monkeypatch):
    async def run():
        async with reachable() as (url, _, _):
            relay = mobile_relay.saved()
            for change in (
                {"sign_for_relay": lambda statement: mobile_access.sign_check(statement)},
                {"sign_for_relay": lambda statement: "AAAA"},
            ):
                with monkeypatch.context() as patch:
                    for name, value in change.items():
                        patch.setattr(mobile_access, name, value)
                    with pytest.raises(InvalidStatus) as refused:
                        await mobile_relay._dial(relay)
                    assert refused.value.response.status_code == 401
            with monkeypatch.context() as patch:
                patch.setattr(mobile_relay, "time", SimpleNamespace(time=lambda: 1_000_000_000))
                with pytest.raises(InvalidStatus):
                    await mobile_relay._dial(relay)
            # Nor can it take a phone that isn't there.
            with pytest.raises(InvalidStatus) as refused:
                await mobile_relay._dial(relay, "0-0")
            assert refused.value.response.status_code == 410
            async with scanned(url).connected(url) as phone:
                await ask(phone, "a")

    asyncio.run(run())


def test_a_mac_that_is_not_there_is_said_to_be_absent():
    async def run():
        async with relay() as (url, _):
            found = mobile_relay.phone_url(url)
            assert not await asyncio.to_thread(mobile_network.answers, found)
            with pytest.raises(InvalidStatus) as refused:
                await connect(found)
            assert refused.value.response.status_code == 503

    asyncio.run(run())


def test_it_comes_back_after_losing_the_relay_and_phones_stay():
    async def run():
        async with reachable() as (url, stand_in, _), scanned(url).connected(url) as phone:
            if stand_in is None:
                pytest.skip("Only the stand-in drops a Mac when told to.")
            [waiting] = stand_in.macs.values()
            waiting.transport.abort()

            async def is_back() -> bool:
                return [*stand_in.macs.values()] not in ([], [waiting])

            await until(is_back)
            await ask(phone, "a")
            async with scanned(url).connected(url) as other:
                await ask(other, "b")

    asyncio.run(run())


def test_turning_it_off_lets_go_of_the_relay():
    async def run():
        async with reachable() as (url, _, _), scanned(url).connected(url) as phone:
            mobile_relay.save("")
            await cut_off(phone)
            assert not await asyncio.to_thread(mobile_network.answers, url)

    asyncio.run(run())


def test_a_newer_one_takes_the_place_and_this_one_does_not_fight_for_it(monkeypatch, caplog):
    async def run():
        async with reachable():
            monkeypatch.setattr(mobile_relay, "MAX_WAIT_SECONDS", 60)
            async with mobile_relay._dial(mobile_relay.saved()) as newer:

                async def is_told() -> bool:
                    return "took this one's place" in caplog.text

                await until(is_told)
                await asyncio.sleep(0.3)
                assert newer.close_code is None

    asyncio.run(run())


@pytest.mark.parametrize(
    ("given", "kept"),
    [
        ("https://relay.example.com/", "wss://relay.example.com"),
        ("wss://relay.example.com", "wss://relay.example.com"),
        ("ws://127.0.0.1:8787", "ws://127.0.0.1:8787"),
        ("wss://Relay.Example.com:443", "wss://relay.example.com"),
        ("wss://relay.example.com:8443", "wss://relay.example.com:8443"),
        ("wss://relay.example.com:99999", None),
        ("wss://me:pass@relay.example.com", None),
        ("ws://relay.example.com", None),
        ("wss://relay.example.com/path", None),
        ("relay.example.com", None),
    ],
)
def test_only_a_relays_address_is_taken(given, kept):
    assert mobile_relay.saved() == ""
    if kept is None:
        with pytest.raises(ValueError):
            mobile_relay.save(given)
    else:
        mobile_relay.save(given)
    assert mobile_relay.saved() == (kept or "")


@pytest.fixture
def ways(monkeypatch):
    """`pcode mobile status` with the service running, and Tailscale as `ways` has it."""
    direct = {"ready": True, "url": "ws://mac.example.ts.net:8790", "detail": "Tailscale is off."}
    monkeypatch.setattr(mobile_network, "answers", lambda url, timeout=3: True)
    reach = SimpleNamespace(as_dict=lambda: direct)
    network = SimpleNamespace(name="Tailscale", check=lambda port: reach)
    monkeypatch.setattr(mobile_network, "current", lambda: network)
    monkeypatch.setattr(mobile_setup, "START_SECONDS", 0.0)
    return direct


def test_one_link_has_every_way_there_is(ways, capsys):
    def said(*arguments) -> dict:
        mobile.main([*arguments])
        return json.loads(capsys.readouterr().out)

    def linked() -> dict:
        values = parse_qs(urlsplit(said("link")["link"]).query)
        return {name: value for name, [value] in values.items() if name in ("url", "relay")}

    none = {"address": "", "ready": False, "detail": "", "account": "", "needs_sign_in": False}
    assert said("status")["relay"] == none
    assert linked() == {"url": ways["url"]}
    waiting = said("relay", "https://relay.example.com")["relay"]
    assert waiting["address"] == "wss://relay.example.com" and not waiting["ready"]
    assert linked() == {"url": ways["url"]}  # Not one that doesn't work yet.
    mobile_relay._note("wss://relay.example.com", "Fine.", ready=True)
    assert said("status")["relay"]["ready"]
    through = mobile_relay.phone_url("wss://relay.example.com")
    assert linked() == {"url": ways["url"], "relay": through}
    ways["ready"] = False
    assert linked() == {"url": through}
    assert "looks like" in said("relay", "http://relay.example.com")["error"]
    assert "Say which" in said("relay", "")["error"]
    assert said("relay", "off")["relay"]["address"] == "" and mobile_relay.saved() == ""
    assert said("link")["error"] == "Tailscale is off."


def test_what_was_noted_of_another_relay_or_before_it_stopped_does_not_count():
    mobile_relay.save("wss://relay.example.com")
    mobile_relay._note("wss://other.example.com", "Fine.", ready=True)
    assert not mobile_relay.state(running=True)["ready"]
    mobile_relay._note("wss://relay.example.com", "Fine.", ready=True)
    assert mobile_relay.state(running=True)["ready"]
    assert not mobile_relay.state(running=False)["ready"]


def test_settings_say_how_the_relay_is_and_what_to_do():
    async def run():
        async with reachable():
            assert mobile_relay.state(running=True)["ready"]
        async with relay() as (url, stand_in):
            for status, words in ((404, mobile_relay.room()), (401, "clock"), (503, "503")):
                error = InvalidStatus(SimpleNamespace(status_code=status, headers={}))
                assert words in mobile_relay._why(error)
            for reason, words in (("sign-in", "Sign in"), ("limit", "midnight"), ("?", "clock")):
                headers = {"X-Pcode-Relay": reason}
                error = InvalidStatus(SimpleNamespace(status_code=401, headers=headers))
                assert words in mobile_relay._why(error)
            assert "reached" in mobile_relay._why(OSError())

    asyncio.run(run())


def test_a_phone_is_told_every_way_to_this_mac():
    async def hello(server) -> dict:
        phone = scanned("ws://unused")
        async with phone.connected(address(server)) as channel:
            return json.loads(await channel.recv())

    async def run():
        mobile_network._remember_url("ws://mac.example.ts.net:8790")
        async with mobile.listen(0, noted=True) as server:
            assert (await hello(server))["addresses"] == ["ws://mac.example.ts.net:8790"]
            mobile_relay.save("wss://relay.example.com")
            through = mobile_relay.phone_url("wss://relay.example.com")
            assert (await hello(server))["addresses"] == ["ws://mac.example.ts.net:8790", through]
            mobile_relay._path().write_bytes(b"\xff")
            assert (await hello(server))["addresses"] == ["ws://mac.example.ts.net:8790"]
        async with mobile.listen(0) as server:
            assert (await hello(server))["addresses"] == []

    asyncio.run(run())


def test_a_relay_that_can_never_work_is_tried_ever_more_seldom(monkeypatch, caplog):
    tries = []

    def dial(relay, phone=""):
        tries.append(relay)
        raise ImportError("no SOCKS here")

    monkeypatch.setattr(mobile_relay, "_dial", dial)
    monkeypatch.setattr(mobile_relay, "MAX_WAIT_SECONDS", 60)
    mobile_relay.save("wss://relay.example.com")

    async def run():
        with pytest.raises(TimeoutError):
            async with asyncio.timeout(2.5):
                await mobile_relay.follow(1)

    asyncio.run(run())
    assert 2 <= len(tries) <= 3 and caplog.text.count("no SOCKS here") == 1


def test_a_relay_can_send_the_mac_nowhere_else():
    from websockets.asyncio.server import serve
    from websockets.datastructures import Headers
    from websockets.http11 import Response

    seen = []

    def screen(connection, request):
        seen.append(request.path)
        return Response(302, "Found", Headers({"Location": "/elsewhere"}), b"")

    async def run():
        async with serve(lambda socket: None, "127.0.0.1", 0, process_request=screen) as server:
            with pytest.raises(InvalidStatus):
                await mobile_relay._dial(address(server))

    asyncio.run(run())
    assert len(seen) == 1


def test_phones_that_will_not_leave_do_not_keep_others_out():
    """Only the real relay counts them."""
    if not REAL:
        pytest.skip("Needs the real relay.")

    async def run():
        async with reachable() as (url, _, _):
            strangers = []
            for _ in range(8):
                strangers.append(await connect(url))
            with pytest.raises(InvalidStatus) as refused:
                await connect(url)
            assert refused.value.response.status_code == 429
            for socket in strangers:
                socket.transport.pause_reading()  # They never agree to close.
                await socket.send("not a key")

            async def has_room() -> bool:
                try:
                    async with scanned(url).connected(url) as phone:
                        await ask(phone, "a")
                        return True
                except InvalidStatus:
                    return False

            await until(has_room)
            for socket in strangers:
                socket.transport.abort()

    asyncio.run(run())


def test_a_mac_that_sleeps_is_waited_for_only_once():
    if not REAL:
        pytest.skip("Needs the real relay.")

    async def refused(url) -> float:
        started = time.monotonic()
        with pytest.raises(InvalidStatus) as refusal:
            await connect(url, open_timeout=20)
        assert refusal.value.response.status_code == 503
        return time.monotonic() - started

    async def run():
        async with mobile_relay._dial(REAL) as mac:
            url = mobile_relay.phone_url(REAL)
            assert await refused(url) > 5
            assert await refused(url) < 2
            assert json.loads(await mac.recv())["phone"]
            await cut_off(mac)

    asyncio.run(run())
