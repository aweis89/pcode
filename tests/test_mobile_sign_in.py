"""Signing in to a relay with GitHub, against a stand-in for the relay. With PCODE_TEST_WRANGLER=1
also the relay itself (`relay/`, run by `wrangler dev`), with a stand-in for GitHub."""

import asyncio
import contextlib
import json
import os
import shutil
import sqlite3
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs

import pytest
from mobile_phone import Phone
from websockets.asyncio.client import connect
from websockets.exceptions import ConnectionClosed, InvalidStatus

from pcode import mobile, mobile_relay, mobile_setup, mobile_sign_in

RELAY = Path(__file__).parents[1] / "relay"
PORT = 8797


@pytest.fixture(autouse=True)
def state(tmp_path, monkeypatch):
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path))
    monkeypatch.setenv("PCODE_SESSION_DIR", str(tmp_path / "sessions"))
    monkeypatch.setattr(mobile, "list_models", lambda: [])


@contextlib.contextmanager
def serving(answer):
    """An HTTP server whose `answer(path, headers, body)` gives a status and what to say."""

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
            status, reply = answer(self.path, self.headers, body)
            data = (reply if isinstance(reply, str) else json.dumps(reply)).encode()
            self.send_response(status)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        do_GET = do_POST

        def log_message(self, *_):
            pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield f"127.0.0.1:{server.server_address[1]}"
    finally:
        server.shutdown()
        server.server_close()


CODE = {
    "code": "ABCD-1234",
    "url": "https://github.com/login/device",
    "device": "d",
    "interval": 0.05,
}


def test_a_mac_signs_in_and_out(monkeypatch):
    replies, asked = [], []

    def answer(path, headers, body):
        asked.append((path.partition("?")[2], body, headers["User-Agent"]))
        return replies.pop(0)

    monkeypatch.setattr(mobile_setup.mobile_network, "answers", lambda url: False)
    with serving(answer) as host:
        relay = f"ws://{host}"
        replies += [(200, CODE | {"expires": time.time() + 900}), (202, {"interval": 0.3})]
        replies.append((429, "Wait."))
        shown = mobile_setup.sign_in(relay)["sign_in"]
        assert shown["code"] == "ABCD-1234" and "device" not in shown
        assert mobile_setup.sign_in("check")["sign_in"] == shown and len(asked) == 1  # Too soon.
        time.sleep(0.05)
        assert mobile_setup.sign_in("check")["sign_in"] == shown and len(asked) == 2
        assert mobile_setup.sign_in("check")["sign_in"] == shown and len(asked) == 2
        time.sleep(0.3)
        with pytest.raises(ValueError, match="Wait."):
            mobile_setup.sign_in("check")
        assert mobile_setup.status()["sign_in"] == shown and not mobile_relay.saved()
        replies.append((200, {"login": "octo"}))
        now = mobile_setup.sign_in("check")
        assert now["sign_in"] is None
        assert (now["relay"]["address"], now["relay"]["account"]) == (relay, "octo")
        assert mobile_relay.account("wss://other") == ""
        replies += [(500, "Broken."), (200, {})]
        with pytest.raises(ValueError, match="Broken."):
            mobile_setup.sign_out("")
        assert mobile_relay.saved() == relay
        assert mobile_setup.sign_out("delete")["relay"]["address"] == ""
    asks = ["start", "finish", "finish", "finish", "leave", "delete"]
    assert [query for query, _, _ in asked] == [f"do={ask}" for ask in asks]
    assert asked[1][1:] == ("d", "pcode")


@pytest.mark.parametrize("url", ["https://github.com.evil.example/", "http://github.com/", "x"])
def test_a_relay_can_send_nobody_elsewhere_than_github(url):
    reply = CODE | {"url": url, "expires": time.time() + 900}
    with serving(lambda *_: (200, reply)) as host, pytest.raises(ValueError, match="GitHub"):
        mobile_sign_in.start(f"ws://{host}")
    assert mobile_sign_in.pending() is None


def test_a_code_that_was_refused_or_expired_or_canceled_is_gone():
    replies = []
    with serving(lambda *_: replies.pop(0)) as host:

        def start(seconds: float = 900) -> None:
            replies.append((200, CODE | {"expires": time.time() + seconds}))
            mobile_sign_in.start(f"ws://{host}")

        start()
        time.sleep(0.05)
        replies.append((403, "GitHub was told not to sign in."))
        with pytest.raises(ValueError, match="told not to"):
            mobile_sign_in.check()
        assert mobile_sign_in.pending() is None
        start(-1)
        with pytest.raises(ValueError, match="Sign in again"):
            mobile_sign_in.check()
        start()
        mobile_sign_in.cancel()
        assert mobile_sign_in.pending() is None
        for nonsense in ("<html>", "[]", json.dumps({"code": "A"})):
            replies.append((200, nonsense))
            with pytest.raises(ValueError, match="no sense"):
                mobile_sign_in.start(f"ws://{host}")


# MARK: The relay itself


class Worker:
    """The relay, with GitHub accounts named by the number that is the device code."""

    def __init__(self, folder: Path) -> None:
        self.url = f"ws://127.0.0.1:{PORT}"
        self.folder = folder

    def run(self, sql: str) -> list:
        for path in self.folder.glob(".wrangler/state/v3/d1/**/*.sqlite"):
            with contextlib.closing(sqlite3.connect(path, timeout=10)) as database:
                if database.execute("SELECT 1 FROM sqlite_master WHERE name = 'usage'").fetchone():
                    rows = database.execute(sql).fetchall()
                    database.commit()
                    return rows
        raise AssertionError("no database")


def github(path, headers, body):
    fields = parse_qs(body)
    if path == "/login/device/code":
        expires = {"expires_in": 900, "interval": 0.01}
        about = {"user_code": "ABCD-1234", "verification_uri": "https://github.com/login/device"}
        return 200, {"device_code": "none"} | about | expires
    if path == "/login/oauth/access_token":
        assert fields["client_id"] == ["test"]
        [device] = fields["device_code"]
        problems = {"none": "authorization_pending", "no": "access_denied", "old": "expired_token"}
        return 200, {"error": problems[device]} if device in problems else {"access_token": device}
    number = headers["Authorization"].removeprefix("Bearer ")
    return 200, {"id": int(number), "login": f"user{number}"}


@pytest.fixture(scope="module")
def worker(tmp_path_factory):
    if not os.environ.get("PCODE_TEST_WRANGLER"):
        pytest.skip("needs wrangler")
    folder = tmp_path_factory.mktemp("relay") / "relay"
    shutil.copytree(RELAY, folder)
    wrangler = ["npx", "--yes", "wrangler"]
    environment = os.environ | {"CI": "1", "WRANGLER_SEND_METRICS": "false"}
    apply = [*wrangler, "d1", "migrations", "apply", "pcode-relay", "--local"]
    subprocess.run(apply, cwd=folder, env=environment, check=True, capture_output=True)
    with serving(github) as host, (folder / "log").open("w") as log:
        given = {
            "GITHUB_CLIENT_ID": "test", "GITHUB": f"http://{host}", "GITHUB_API": f"http://{host}",
            "MAX_ACCOUNTS": 3, "MAX_MACS": 2, "DAY_MESSAGES": 400,
        }  # fmt: skip
        variables = [part for name in given for part in ("--var", f"{name}:{given[name]}")]
        process = subprocess.Popen(
            [*wrangler, "dev", "--port", str(PORT), *variables],
            cwd=folder, env=environment, stdout=log, stderr=log, start_new_session=True,
        )  # fmt: skip
        try:
            deadline = time.monotonic() + 60
            while "Ready on" not in (folder / "log").read_text():
                assert process.poll() is None and time.monotonic() < deadline
                time.sleep(0.2)
            yield Worker(folder)
        finally:
            with contextlib.suppress(ProcessLookupError):
                os.killpg(process.pid, 15)
            process.wait(10)


@pytest.fixture
def fresh(worker):
    for table in ("accounts", "macs", "usage"):
        worker.run(f"DELETE FROM {table}")
    return worker


def sign_in(relay: str, account: str) -> None:
    mobile_sign_in.start(relay)
    path = mobile_sign_in._pending_path()
    path.write_text(json.dumps(json.loads(path.read_text()) | {"device": account, "next": 0}))
    assert mobile_sign_in.check()


async def refusal(relay: str) -> str:
    try:
        async with mobile_relay._dial(relay):
            return ""
    except InvalidStatus as error:
        return mobile_relay._reason(error)


def as_mac(name: str, tmp_path, monkeypatch) -> None:
    monkeypatch.setenv("XDG_STATE_HOME", str(tmp_path / name))


def test_only_signed_in_macs_get_in(fresh, tmp_path, monkeypatch):
    refused = lambda: asyncio.run(refusal(fresh.url))  # noqa: E731
    assert refused() == "sign-in"
    mobile_sign_in.start(fresh.url)
    time.sleep(0.02)
    assert mobile_sign_in.check() is False
    for device, words in (("no", "told not to"), ("old", "Sign in again")):
        with pytest.raises(ValueError, match=words):
            sign_in(fresh.url, device)
    assert refused() == "sign-in"
    sign_in(fresh.url, "1")
    assert refused() == "" and mobile_relay.account(fresh.url) == "user1"
    # Signed for one thing it does for no other.
    with monkeypatch.context() as patch:
        signed = mobile_relay.signed(fresh.url, "account leave")
        patch.setattr(mobile_relay, "signed", lambda *_: signed)
        with pytest.raises(ValueError, match="Not that Mac"):
            mobile_sign_in.leave(delete=True)
    mobile_sign_in.leave()
    assert refused() == "sign-in"
    assert fresh.run("SELECT login FROM accounts") == [("user1",)]


def test_an_account_has_so_many_macs_and_the_relay_so_many_accounts(fresh, tmp_path, monkeypatch):
    for name in "abc":
        as_mac(name, tmp_path, monkeypatch)
        sign_in(fresh.url, "1")
        time.sleep(1.1)
    for name, reason in (("a", "sign-in"), ("b", ""), ("c", "")):
        as_mac(name, tmp_path, monkeypatch)
        assert asyncio.run(refusal(fresh.url)) == reason
    for name in "de":
        as_mac(name, tmp_path, monkeypatch)
        sign_in(fresh.url, {"d": "2", "e": "3"}[name])
    as_mac("f", tmp_path, monkeypatch)
    with pytest.raises(ValueError, match="no room"):
        sign_in(fresh.url, "4")
    sign_in(fresh.url, "1")  # Known, so it gets in though all places are taken.


def test_deleting_an_account_takes_its_macs_along_and_unblocks_nobody(fresh, tmp_path, monkeypatch):
    for name in "ab":
        as_mac(name, tmp_path, monkeypatch)
        sign_in(fresh.url, "1")

    async def run():
        async with mobile_relay._dial(fresh.url) as waiting:
            as_mac("a", tmp_path, monkeypatch)
            await asyncio.to_thread(mobile_sign_in.leave, delete=True)
            as_mac("b", tmp_path, monkeypatch)
            # `wrangler dev` says goodbye at once, and hangs up 10 seconds later.
            async with asyncio.timeout(20):
                await waiting.wait_closed()
            assert await refusal(fresh.url) == "sign-in"

    asyncio.run(run())
    assert not fresh.run("SELECT * FROM accounts") and not fresh.run("SELECT * FROM macs")
    sign_in(fresh.url, "1")
    fresh.run("UPDATE accounts SET blocked = 1")
    assert asyncio.run(refusal(fresh.url)) == "blocked"
    mobile_sign_in.leave(delete=True)
    assert fresh.run("SELECT id, login, blocked FROM accounts") == [(1, "", 1)]
    with pytest.raises(ValueError, match="blocked"):
        sign_in(fresh.url, "1")


def test_what_passes_is_counted_and_ends_at_the_days_limit(fresh, monkeypatch):
    monkeypatch.setattr(mobile_relay, "CONFIG_SECONDS", 0.05)

    async def run():
        async with mobile.listen(0) as server:
            port = server.sockets[0].getsockname()[1]
            following = asyncio.create_task(mobile_relay.follow(port))
            try:
                mobile_relay.save(fresh.url)
                await until(lambda: mobile_relay.state(True)["needs_sign_in"])
                # Signing in is noticed at once, not at the next try.
                await asyncio.to_thread(sign_in, fresh.url, "1")
                await until(lambda: mobile_relay.state(True)["ready"], seconds=5)
                url, phone = mobile_relay.phone_url(fresh.url), Phone()
                phone.scan(mobile_setup.link(url)["link"])
                async with phone.connected(url) as channel:
                    await exchange(channel, 5)
                await until(lambda: fresh.run("SELECT * FROM usage"))
                await asyncio.sleep(1)
                [(messages, size)] = fresh.run("SELECT messages, bytes FROM usage")
                assert 10 <= messages < 40 and size > 1000
                async with phone.connected(url) as channel:
                    with pytest.raises(ConnectionClosed):
                        await exchange(channel, 500)
                await until(lambda: "used up" in mobile_relay.state(True)["detail"])
                assert not mobile_relay.state(True)["ready"]
                assert await refusal(fresh.url) == "limit"
            finally:
                following.cancel()
                await asyncio.gather(following, return_exceptions=True)

    asyncio.run(run())


def test_a_stranger_uses_up_nothing_and_no_mac_gets_around_the_count(fresh):
    sign_in(fresh.url, "1")
    seen: list = []

    async def run():
        async def join(phone: str) -> None:
            async with mobile_relay._dial(fresh.url, phone) as joined:
                with contextlib.suppress(ConnectionClosed):
                    async for frame in joined:
                        seen.append(frame)

        async with mobile_relay._dial(fresh.url) as control:
            url = mobile_relay.phone_url(fresh.url)
            dialing = asyncio.create_task(connect(url).__aenter__())
            joining = asyncio.create_task(join(json.loads(await control.recv())["phone"]))
            stranger = await dialing
            with contextlib.suppress(ConnectionClosed):
                for _ in range(300):
                    await stranger.send(b"x" * 100)
            await joining
            assert len(seen) == 10
            # One message that is too long doesn't get through either.
            dialing = asyncio.create_task(connect(url).__aenter__())
            joining = asyncio.create_task(join(json.loads(await control.recv())["phone"]))
            await (await dialing).send(b"x" * 100_000)
            await joining
            assert len(seen) == 10
        for nonsense in ("{}", json.dumps({"check": "x" * 2000, "answer": ""})):
            async with mobile_relay._dial(fresh.url) as control:
                await control.send(nonsense)
                async with asyncio.timeout(20):
                    await control.wait_closed()
                assert control.protocol.close_rcvd.code == 1000

    asyncio.run(run())
    assert fresh.run("SELECT * FROM usage") == []


async def until(condition, seconds: float = 15) -> None:
    async with asyncio.timeout(seconds):
        while not condition():
            await asyncio.sleep(0.05)


async def exchange(channel, times: int) -> None:
    for tag in range(times):
        await channel.send(json.dumps({"type": "ping", "tag": str(tag)}))
        while json.loads(await channel.recv()).get("tag") != str(tag):
            pass
