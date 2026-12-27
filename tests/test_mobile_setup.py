"""`pcode mobile status|on|off|link|reset`, and the network a phone comes through."""

import asyncio
import json
import plistlib
import subprocess
import threading
from urllib.parse import parse_qs, urlsplit

import pytest

from pcode import mobile, mobile_network, mobile_setup
from pcode.mobile_network import Reach, Tailscale


@pytest.fixture(autouse=True)
def home(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / "state"))
    return tmp_path


@pytest.fixture
def tailscale(monkeypatch):
    """Tailscale with its command line answered by `replies`, and `open_urls` reachable."""
    network, network.replies, network.open_urls = Tailscale(), {}, set()
    network.calls = []

    def run(*arguments):
        network.calls.append(arguments)
        reply = network.replies.get(arguments[0], (0, ""))
        if arguments[0] == "serve" and reply[0] == 0:
            network.open_urls.add("ws://mac.net.ts.net:8790")
        return reply

    monkeypatch.setattr(network, "_run", run)
    monkeypatch.setattr(network, "_command", lambda: "tailscale")
    monkeypatch.setattr(mobile_network, "answers", lambda url, timeout=3: url in network.open_urls)
    return network


RUNNING = json.dumps(
    {
        "BackendState": "Running",
        "Self": {"DNSName": "mac.net.ts.net."},
        "CurrentTailnet": {"Name": "me@example.com"},
    }
)


def test_tailscale_is_opened_to_the_phone_once_and_then_only_asked(tailscale):
    tailscale.replies["status"] = 0, RUNNING
    before = tailscale.check(8790)
    assert not before.ready and "me@example.com" in before.detail
    assert tailscale.connect(8790).ready
    serve = [call for call in tailscale.calls if call[0] == "serve"]
    assert serve == [("serve", "--bg", "--tcp=8790", "tcp://127.0.0.1:8790")]
    # Its command line wants an administrator, who is gone, and all of it still works.
    tailscale.replies["status"] = 1, 'only available to users in the "admin" group.'
    again = tailscale.connect(8790)
    assert again.ready and again.url == "ws://mac.net.ts.net:8790"


def test_what_is_wrong_with_tailscale_is_said(tailscale, monkeypatch):
    tailscale.replies["status"] = 1, 'only available to users in the "admin" group.'
    assert "administrator" in tailscale.check(8790).detail
    tailscale.replies["status"] = 0, json.dumps({"BackendState": "Stopped"})
    off = tailscale.check(8790)
    assert "is off" in off.detail and off.fix_target.endswith("Tailscale.app")
    monkeypatch.setattr(tailscale, "_command", lambda: None)
    assert tailscale.check(8790).fix_target.startswith("https://")


def test_only_pcode_mobile_counts_as_an_answer(monkeypatch, tmp_path):
    ready, stop, ports = threading.Event(), None, []

    async def serve():
        nonlocal stop
        stop = asyncio.Event()
        async with mobile.listen(mobile.load_token, 0) as server:
            ports.append(server.sockets[0].getsockname()[1])
            loop.append(asyncio.get_running_loop())
            ready.set()
            await stop.wait()

    loop = []
    thread = threading.Thread(target=lambda: asyncio.run(serve()))
    thread.start()
    ready.wait(10)
    try:
        assert mobile_network.answers(f"ws://127.0.0.1:{ports[0]}")
        # One with another token is some other Mac's, or a stranger's.
        monkeypatch.setattr(mobile, "load_token", lambda: "another")
        assert not mobile_network.answers(f"ws://127.0.0.1:{ports[0]}")
    finally:
        loop[0].call_soon_threadsafe(stop.set)
        thread.join(10)
    assert not mobile_network.answers(f"ws://127.0.0.1:{ports[0]}")


def test_on_hands_it_to_launchd_and_off_takes_it_back(home, monkeypatch):
    calls, up = [], []

    def launchctl(*arguments):
        calls.append(arguments[0])
        up[:] = ["up"] if arguments[0] == "bootstrap" else []
        return subprocess.CompletedProcess(arguments, 0, "", "")

    class Network:
        name = "Relay"

        def check(self, port):
            return Reach(True, "wss://relay.example", "Connected.")

        connect = check

    monkeypatch.setattr(mobile_setup, "_launchctl", launchctl)
    monkeypatch.setattr(mobile_network, "answers", lambda url, timeout=3: bool(up))
    monkeypatch.setattr(mobile_network, "current", Network)
    monkeypatch.setattr(mobile_setup, "computer_name", lambda: "Aaron's Mac & more")
    monkeypatch.setattr(mobile_setup.time, "sleep", lambda seconds: None)

    assert mobile_setup.status()["reach"]["ready"] is False
    on = mobile_setup.turn_on()
    assert (on["enabled"], on["running"], on["network"]) == (True, True, "Relay")
    assert on["reach"]["ready"] and calls == ["bootout", "bootstrap"]
    [plist] = (home / "Library" / "LaunchAgents").glob("*.plist")
    service = plistlib.loads(plist.read_bytes())
    assert service["KeepAlive"] and service["ProgramArguments"][-1].endswith("mobile --service")
    # Again leaves the one that runs alone.
    assert mobile_setup.turn_on()["running"] and calls == ["bootout", "bootstrap"]
    # Nothing that anyone can read holds the token.
    token = mobile.load_token()
    assert token not in plist.read_text()

    link = urlsplit(mobile_setup.link()["link"])
    assert (link.scheme, link.netloc) == ("pcode", "connect")
    assert parse_qs(link.query) == {
        "name": ["Aaron's Mac & more"], "url": ["wss://relay.example"], "token": [token],
    }  # fmt: skip

    off = mobile_setup.turn_off()
    assert (off["enabled"], off["running"]) == (False, False) and not plist.exists()
    assert mobile_setup.link()["link"] == ""
    mobile_setup.reset()
    assert mobile.load_token() != token


def test_on_says_so_when_one_already_runs_in_a_terminal(home, monkeypatch):
    done = subprocess.CompletedProcess((), 0, "", "")
    monkeypatch.setattr(mobile_setup, "_launchctl", lambda *arguments: done)
    monkeypatch.setattr(mobile_network, "answers", lambda url, timeout=3: True)
    monkeypatch.setattr(mobile_setup.time, "sleep", lambda seconds: None)
    monkeypatch.setattr(Tailscale, "check", lambda self, port: Reach())
    on = mobile_setup.turn_on()
    assert "already running" in on["error"] and not on["enabled"]


def test_status_says_whether_a_phone_is_connected_and_when_one_last_was(monkeypatch):
    from websockets.asyncio.client import connect

    monkeypatch.setattr(mobile, "list_models", lambda: [])
    monkeypatch.setattr(mobile, "SEEN_SECONDS", 0.01)
    assert mobile.phones() == {"connected": 0, "last_seen": 0.0}

    async def until(connected):
        async with asyncio.timeout(10):
            while mobile.phones()["connected"] != connected:
                await asyncio.sleep(0.01)

    async def run():
        async with mobile.listen(mobile.load_token, 0, on_phones=mobile.record_phones) as server:
            url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"
            headers = {"Authorization": f"Bearer {mobile.load_token()}"}
            async with connect(url, additional_headers=headers):
                await until(1)
                mobile.record_phones(0)
                noting = asyncio.create_task(mobile._note_phones(server))
                await until(1)  # Noted again while it stays.
                noting.cancel()
                assert mobile_setup._state(running=True)["phones"] == 1
                # A count left by a server that was killed.
                assert mobile_setup._state(running=False)["phones"] == 0
            await until(0)

    asyncio.run(run())
    seen = mobile.phones()["last_seen"]
    assert seen > 0
    mobile.record_phones(0, seen=False)
    assert mobile_setup._state(running=True)["phone_last_seen"] == seen


def test_a_reset_cuts_off_a_connected_phone(monkeypatch):
    from websockets.asyncio.client import connect
    from websockets.exceptions import ConnectionClosed, InvalidStatus

    monkeypatch.setattr(mobile, "TOKEN_SECONDS", 0.01)
    monkeypatch.setattr(mobile, "list_models", lambda: [])

    async def run():
        old = {"Authorization": f"Bearer {mobile.load_token()}"}
        async with mobile.listen(mobile.load_token, 0) as server:
            url = f"ws://127.0.0.1:{server.sockets[0].getsockname()[1]}"
            async with connect(url, additional_headers=old) as phone:
                await phone.recv()
                mobile.token_path().unlink()
                async with asyncio.timeout(10):
                    with pytest.raises(ConnectionClosed):
                        while True:
                            await phone.recv()
            with pytest.raises(InvalidStatus):
                await connect(url, additional_headers=old)
            new = {"Authorization": f"Bearer {mobile.load_token()}"}
            async with connect(url, additional_headers=new):
                pass

    asyncio.run(run())
