"""Measure how fast real Chrome can stream a page and answer input over CDP.

    uv run --no-sync python scripts/live_browser_bench.py [--headed] [--quality 80]

Reports, per viewport: input-to-frame latency on a still page (the next frame
can only be the input's doing) and the frame rate of a page that repaints
constantly. Uses a throwaway profile.
"""

from __future__ import annotations

import argparse
import asyncio
import base64
import itertools
import json
import shutil
import statistics
import subprocess
import tempfile
import time
from pathlib import Path
from urllib.parse import quote

from websockets.asyncio.client import connect

from pcode.browser import chrome_executable

LINES = "".join(f"<p>Line {i} of ordinary page text, long enough to encode</p>" for i in range(400))
PAGE = f"""<body style="font:16px system-ui;margin:20px">
<input id=i autofocus style="font-size:20px;width:400px;caret-color:transparent">
<div id=b style="width:200px;height:60px;background:#ccc"
 onmousedown="this.style.background='#'+Math.random().toString(16).slice(2,8)"></div>{LINES}"""


def _jpeg_width(data: bytes) -> int:
    """Read from the frame itself: Chrome quietly streams at 1x when only the page is set to 2x."""
    at = 2
    while data[at + 1] not in (0xC0, 0xC2):
        at += 2 + int.from_bytes(data[at + 2 : at + 4])
    return int.from_bytes(data[at + 7 : at + 9])


class Page:
    def __init__(self, socket) -> None:
        self.socket = socket
        self.ids = itertools.count(1)
        self.replies: dict[int, asyncio.Future] = {}
        self.frames: list[tuple[float, int]] = []
        self.fresh = asyncio.Event()
        self.width = 0
        self.reader = asyncio.create_task(self.read())

    async def read(self) -> None:
        async for raw in self.socket:
            message = json.loads(raw)
            if message.get("method") == "Page.screencastFrame":
                params = message["params"]
                frame = base64.b64decode(params["data"])
                self.frames.append((time.perf_counter(), len(frame)))
                self.width = _jpeg_width(frame)
                self.fresh.set()
                await self.post("Page.screencastFrameAck", sessionId=params["sessionId"])
            elif future := self.replies.pop(message.get("id"), None):
                future.set_result(message)

    async def post(self, method: str, **params) -> int:
        number = next(self.ids)
        await self.socket.send(json.dumps({"id": number, "method": method, "params": params}))
        return number

    async def call(self, method: str, **params) -> dict:
        number = next(self.ids)
        future = self.replies[number] = asyncio.get_running_loop().create_future()
        await self.socket.send(json.dumps({"id": number, "method": method, "params": params}))
        reply = await asyncio.wait_for(future, 15)
        if "error" in reply:
            raise RuntimeError(f"{method}: {reply['error']}")
        return reply["result"]


async def latency(page: Page, send) -> str:
    samples, missed = [], 0
    for _ in range(40):
        await asyncio.sleep(0.12)
        page.fresh.clear()
        start = time.perf_counter()
        await send()
        try:
            await asyncio.wait_for(page.fresh.wait(), 1)
            samples.append((time.perf_counter() - start) * 1000)
        except TimeoutError:
            missed += 1
    if not samples:
        return "no frames"
    samples.sort()
    return (
        f"median {statistics.median(samples):.0f} ms, "
        f"p95 {samples[int(len(samples) * 0.95) - 1]:.0f} ms, missed {missed}"
    )


async def rate(page: Page, seconds: float = 4) -> str:
    page.frames.clear()
    await asyncio.sleep(seconds)
    if len(page.frames) < 2:
        return f"{len(page.frames)} frames"
    times = [t for t, _ in page.frames]
    gaps = sorted((b - a) * 1000 for a, b in itertools.pairwise(times))
    size = statistics.mean(s for _, s in page.frames) / 1024
    return (
        f"{(len(times) - 1) / (times[-1] - times[0]):.0f} fps, "
        f"p95 gap {gaps[int(len(gaps) * 0.95) - 1]:.0f} ms, {size:.0f} KB/frame"
    )


async def measure(target: str, args: argparse.Namespace) -> None:
    async with connect(target, max_size=None, compression=None) as socket:
        page = Page(socket)
        await page.call("Page.enable")
        for width, height in ((400, 700), (800, 900), (1440, 900)):
            await page.call(
                "Emulation.setDeviceMetricsOverride",
                width=width, height=height, deviceScaleFactor=args.scale, mobile=False,
            )  # fmt: skip
            await page.call("Page.navigate", url="data:text/html," + quote(PAGE))
            await asyncio.sleep(0.5)
            await page.call(
                "Page.startScreencast", format="jpeg", quality=args.quality,
                maxWidth=8192, maxHeight=8192, everyNthFrame=1,
            )  # fmt: skip
            await asyncio.sleep(0.5)
            print(f"\n{width}x{height} page, {page.width}px wide frames")

            async def click() -> None:
                spot = {"x": 60, "y": 80, "button": "left", "clickCount": 1}
                await page.post("Input.dispatchMouseEvent", type="mousePressed", **spot)
                await page.post("Input.dispatchMouseEvent", type="mouseReleased", **spot)

            async def key() -> None:
                await page.post("Input.dispatchKeyEvent", type="keyDown", text="a", key="a")
                await page.post("Input.dispatchKeyEvent", type="keyUp", key="a")

            async def wheel() -> None:
                await page.post(
                    "Input.dispatchMouseEvent",
                    type="mouseWheel", x=200, y=400, deltaX=0, deltaY=40,
                )  # fmt: skip

            print("  click ", await latency(page, click))
            await page.call("Runtime.evaluate", expression="document.getElementById('i').focus()")
            print("  key   ", await latency(page, key))
            print("  wheel ", await latency(page, wheel))
            await page.call(
                "Runtime.evaluate",
                expression="(function f(){scrollTo(0,(performance.now()/2)%8000);"
                "requestAnimationFrame(f)})()",
            )
            print("  scroll", await rate(page))
            await page.call("Page.stopScreencast")
        page.reader.cancel()


async def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--headed", action="store_true")
    parser.add_argument("--quality", type=int, default=80)
    parser.add_argument("--scale", type=int, default=2)
    args = parser.parse_args()
    executable = chrome_executable()
    if executable is None:
        raise SystemExit("No Chrome found")
    profile = Path(tempfile.mkdtemp(prefix="pcode-bench-"))
    command = [
        executable, "--remote-debugging-port=0", f"--user-data-dir={profile}",
        "--no-first-run", "--no-default-browser-check",
        f"--force-device-scale-factor={args.scale}",
        # Offline: extensions a managed Chrome installs can open tabs over the page.
        "--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1",
    ]  # fmt: skip
    if not args.headed:
        command.append("--headless=new")
    chrome = subprocess.Popen(
        [*command, "about:blank"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )
    try:
        port_file = profile / "DevToolsActivePort"
        for _ in range(200):
            if port_file.exists() and len(port_file.read_text().split()) == 2:
                break
            await asyncio.sleep(0.1)
        port, path = port_file.read_text().split()
        async with connect(f"ws://127.0.0.1:{port}{path}", max_size=None) as socket:
            browser = Page(socket)
            targets = (await browser.call("Target.getTargets"))["targetInfos"]
            target = next(t["targetId"] for t in targets if t["type"] == "page")
            await measure(f"ws://127.0.0.1:{port}/devtools/page/{target}", args)
            browser.reader.cancel()
    finally:
        chrome.terminate()
        chrome.wait(10)
        shutil.rmtree(profile, ignore_errors=True)


if __name__ == "__main__":
    asyncio.run(main())
