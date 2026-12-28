"""`pcode mobile status|on|off|link|remove|reset`, and the network a phone comes through."""

import asyncio
import json
import plistlib
import subprocess
import threading
from urllib.parse import parse_qs, urlsplit

import pytest
from mobile_phone import Phone, address

from pcode import mobile, mobile_access, mobile_network, mobile_setup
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
    signature = mobile_access.sign_check("another")
    ready, stop, ports = threading.Event(), None, []

    async def serve():
        nonlocal stop
        stop = asyncio.Event()
        async with mobile.listen(0) as server:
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
        # One with another key is some other Mac's, or a stranger's.
        mobile_access._key_path().unlink()
        monkeypatch.setattr(mobile_access, "sign_check", lambda challenge: signature)
        assert not mobile_network.answers(f"ws://127.0.0.1:{ports[0]}")
    finally:
        loop[0].call_soon_threadsafe(stop.set)
        thread.join(10)
    assert not mobile_network.answers(f"ws://127.0.0.1:{ports[0]}")


def test_the_service_from_before_an_update_counts_as_an_answer_too(monkeypatch):
    mobile_access.state_dir().mkdir(parents=True)
    mobile_access.old_token_path().write_text("secret")
    # It doesn't know the new question, and answers the old one.
    monkeypatch.setattr(mobile, "CHALLENGE", "X-Unknown")

    async def ask():
        async with mobile.listen(0) as server:
            return await asyncio.to_thread(mobile_network.answers, address(server))

    assert asyncio.run(ask())
    mobile_access.old_token_path().unlink()
    assert not asyncio.run(ask())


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

    shown = mobile_setup.link()
    link = urlsplit(shown["link"])
    assert (link.scheme, link.netloc) == ("pcode", "connect")
    values = parse_qs(link.query)
    [secret] = values.pop("code")
    assert values == {
        "name": ["Aaron's Mac & more"], "url": ["wss://relay.example"],
        "key": [mobile_access.public_key()],
    }  # fmt: skip
    assert mobile_setup.status()["codes"] == [shown["code"]] and shown["code"] not in secret

    off = mobile_setup.turn_off()
    assert (off["enabled"], off["running"]) == (False, False) and not plist.exists()
    assert mobile_setup.link()["link"] == ""
    # An address of its own needs no network, as for the simulator.
    assert "ws%3A%2F%2F127.0.0.1%3A1" in mobile_setup.link("ws://127.0.0.1:1")["link"]
    assert mobile_setup.reset()["codes"] == []


def test_on_says_so_when_one_already_runs_in_a_terminal(home, monkeypatch):
    done = subprocess.CompletedProcess((), 0, "", "")
    monkeypatch.setattr(mobile_setup, "_launchctl", lambda *arguments: done)
    monkeypatch.setattr(mobile_network, "answers", lambda url, timeout=3: True)
    monkeypatch.setattr(mobile_setup.time, "sleep", lambda seconds: None)
    monkeypatch.setattr(Tailscale, "check", lambda self, port: Reach())
    on = mobile_setup.turn_on()
    assert "already running" in on["error"] and not on["enabled"]


def test_status_lists_each_phone_and_when_it_was_last_connected(monkeypatch):
    monkeypatch.setattr(mobile, "list_models", lambda: [])
    monkeypatch.setattr(mobile, "SEEN_SECONDS", 0.0)
    monkeypatch.setattr(mobile, "ACCESS_SECONDS", 0.01)
    first, second = Phone(), Phone()

    def listed(running=True):
        return [
            (phone["name"], phone["connected"]) for phone in mobile_setup._state(running)["devices"]
        ]

    async def until(wanted):
        async with asyncio.timeout(10):
            while listed() != wanted:
                await asyncio.sleep(0.01)

    async def run():
        async with mobile.listen(0, noted=True) as server:
            for phone in (first, second):
                phone.scan(mobile_setup.link("ws://unused")["link"])
                async with phone.connected(address(server)):
                    pass
            await until([("iPhone", False), ("iPhone 2", False)])
            async with second.connected(address(server)):
                await until([("iPhone", False), ("iPhone 2", True)])
                before = mobile_setup._state(True)
                assert before["phones"] == 1
                # Noted again while it stays.
                async with asyncio.timeout(10):
                    while mobile_setup._state(True)["phone_last_seen"] <= before["phone_last_seen"]:
                        await asyncio.sleep(0.01)
                # A count left by a server that was killed.
                assert listed(running=False) == [("iPhone", False), ("iPhone 2", False)]
            await until([("iPhone", False), ("iPhone 2", False)])

    asyncio.run(run())
    assert all(phone["last_seen"] > 0 for phone in mobile_setup._state(True)["devices"])
    assert mobile_setup._state(True)["codes"] == []


def test_a_damaged_list_lets_nobody_in_and_a_reset_starts_a_new_one(monkeypatch):
    monkeypatch.setattr(mobile_network, "answers", lambda url, timeout=3: False)
    mobile_access.new_code()
    mobile_access._phones_path().write_text("{")
    assert "Reset Access" in mobile_setup.status()["error"]
    with pytest.raises(ValueError):
        mobile_access.allowed()
    assert mobile_setup.reset()["error"] == ""
