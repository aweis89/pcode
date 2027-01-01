"""CLI entry point and long-running service loop for `pcode mobile`."""

from __future__ import annotations

import argparse
import asyncio
import contextlib
import logging
import platform
import subprocess
import sys

from pcode import mobile_access, mobile_relay
from pcode.host_protocol import code_fingerprint

logger = logging.getLogger(__name__)


def computer_name() -> str:
    """What the user calls this Mac."""
    try:
        name = subprocess.run(
            ["/usr/sbin/scutil", "--get", "ComputerName"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        ).stdout.strip()
    except OSError, subprocess.TimeoutExpired:
        name = ""
    return name or platform.node().split(".")[0]


async def _serve(port: int, service: bool = False) -> None:
    from pcode.mobile import DEFAULT_PORT, UPDATE_SECONDS, _Keeper, listen

    keeper = _Keeper()
    mobile_access.public_key()  # Made here, so a problem with it is told at once.
    # Settings shows the service's phones, not those of one run beside it on another port.
    async with listen(port, keeper, noted=port == DEFAULT_PORT) as server:
        logger.info("Serving pcode sessions on ws://127.0.0.1:%d", port)
        if not service:
            print("`pcode mobile link` prints what connects a phone.", flush=True)
        if port == DEFAULT_PORT:  # A relay has one place for this Mac.
            relaying = asyncio.create_task(mobile_relay.follow(port))  # noqa: F841 (kept alive)
        if not service:
            await server.serve_forever()
        # launchd starts it again, on the pcode that is installed now.
        started_on = now = await asyncio.to_thread(code_fingerprint)
        while started_on == now or keeper.busy:
            await asyncio.sleep(UPDATE_SECONDS)
            with contextlib.suppress(OSError):  # A file replaced as it was read.
                now = await asyncio.to_thread(code_fingerprint)
        logger.info("pcode was updated; restarting")


def main(argv: list[str]) -> int:
    from pcode.mobile import DEFAULT_PORT

    parser = argparse.ArgumentParser(
        prog="pcode mobile", description="Let the iPhone app follow and drive the running sessions."
    )
    parser.add_argument(
        "action",
        nargs="?",
        choices=("status", "on", "off", "link", "remove", "reset", "relay"),
        help="on keeps it running in the background, also after a restart; off stops that; "
        "link prints what connects one phone, once and within 10 minutes; remove disconnects "
        "the PHONE that status lists, and reset every phone; relay URL also lets phones in "
        "that can't reach this Mac, through a relay you run, and relay off stops that. "
        "Without one it serves until you stop it.",
    )
    parser.add_argument(
        "target", nargs="?", help="the id of the phone to remove; the relay's address, or off"
    )
    parser.add_argument("--url", help="for link: the address to put in it, unchecked")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT)
    parser.add_argument("--service", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args(argv)
    if args.action in ("remove", "relay") and args.target is None:
        parser.error("remove takes the id of a phone, and relay an address or off")
    if args.target and args.action not in ("remove", "relay"):
        parser.error(f"{args.action} takes nothing more")
    if args.action:
        from pcode.mobile_setup import run

        return run(args.action, target=args.target, url=args.url)
    # Other libraries only when something is wrong: a line for each socket is no use here.
    logging.basicConfig(format="%(asctime)s %(levelname)s %(message)s")
    logging.getLogger("pcode").setLevel(logging.INFO)
    try:
        asyncio.run(_serve(args.port, args.service))
    except KeyboardInterrupt:
        pass
    except (OSError, ValueError) as error:
        print(f"pcode mobile: {error}", file=sys.stderr)
        return 1
    return 0
