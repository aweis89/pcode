"""Closing a live browser nobody has used for a while, and bringing it back as it was.

Only Chrome goes, with the memory it takes. Its profile stays until the session ends, and the
next use of the browser, by either side, starts it again on the same pages with the same logins.
"""

from dataclasses import dataclass, field

from pcode.live_browser_logins import COOKIE_FIELDS, ask

# Out of sight and untouched by the user and the agent for this long.
REST_SECONDS = 30 * 60.0
CHECK_SECONDS = 60.0

# Whether a frame holds something typed. Any filled field counts, saved or not, on screen or not:
# a framework's fields look the same either way, and leaving Chrome open loses nothing. Not a
# search box, which a page of results always fills.
_TYPED = """(() => {
  const search = '[type=search], [role=search], [role=searchbox], [name=q]';
  const other = ['hidden', 'button', 'submit', 'reset', 'image', 'checkbox', 'radio', 'range',
    'color'];
  const filled = (e) => {
    if (e.closest(search)) return false;
    if (e.localName === 'input' && other.includes(e.type)) return false;
    if (e.type === 'file') return e.files.length > 0;
    if (e.localName === 'input' || e.localName === 'textarea')
      return !!e.value.trim() && !e.readOnly && !e.disabled;
    return e.isContentEditable && !!e.innerText.trim();
  };
  const typed = (root) => [...root.querySelectorAll('*')].some(
    (e) => filled(e) || (e.shadowRoot && typed(e.shadowRoot)));
  return document.designMode === 'on' || typed(document);
})()"""


@dataclass
class Rested:
    """What to bring back."""

    pages: list[tuple[str, str]] = field(default_factory=list)  # Target id and address.
    cookies: list[dict] = field(default_factory=list)


async def look(chrome_url: str, ours: set[str]) -> Rested | None:
    """What `ours` has open, or None when closing Chrome would lose something.

    `ours` are the tabs the user or the agent has had in front of them. A managed Chrome's
    extensions open others, and will again.
    """
    listed, stored = await ask(chrome_url, ("Target.getTargets", {}), ("Storage.getCookies", {}))
    rested = Rested(cookies=stored["cookies"])
    for target in listed["targetInfos"]:
        url, kind = target["url"], target["type"]
        if kind not in ("page", "iframe") or url.startswith(("chrome", "edge")):
            continue
        if kind == "page" and target["targetId"] not in ours and not target.get("openerId"):
            continue
        if url.startswith("about:") and not target.get("openerId"):
            continue  # Blank. In a popup, whatever opened it may have filled it in.
        if not url.startswith(("http://", "https://", "file:")):
            return None  # Made by a script, so its address leads nowhere.
        if await _typed(chrome_url, target["targetId"]):
            return None
        if kind == "page":
            rested.pages.append((target["targetId"], url))
    return rested


async def _typed(chrome_url: str, target: str) -> bool:
    page = chrome_url.partition("/devtools/")[0] + f"/devtools/page/{target}"
    # Each frame by itself: a page can't look into those of another origin. One that can't
    # answer (a dialog holds it, say) can't be called safe either, and ends the look.
    (tree,) = await ask(page, ("Page.getFrameTree", {}), seconds=5)
    frames = [tree["frameTree"]]
    for frame in frames:
        frames.extend(frame.get("childFrames", ()))
        (world,) = await ask(
            page, ("Page.createIsolatedWorld", {"frameId": frame["frame"]["id"]}), seconds=5
        )
        params = {
            "expression": _TYPED,
            "returnByValue": True,
            "contextId": world["executionContextId"],
        }
        (reply,) = await ask(page, ("Runtime.evaluate", params), seconds=5)
        if reply["result"].get("value") is not False:
            return True
    return False


async def bring_back(chrome_url: str, rested: Rested) -> dict[str, str]:
    """Open its pages in a Chrome just started; the new id of each tab, by its old one."""
    # Chrome writes some cookies late, and those of the session never.
    cookies = [
        {f: c[f] for f in COOKIE_FIELDS if f in c and not (f == "expires" and c.get("session"))}
        for c in rested.cookies
    ]
    restored = [("Storage.setCookies", {"cookies": [cookie]}) for cookie in cookies]
    pages = [("Target.createTarget", {"url": url}) for _, url in rested.pages]
    blank = await ask(chrome_url, ("Target.getTargets", {}))
    replies = await ask(chrome_url, *restored, *pages, strict=False, seconds=60)
    opened = {
        old: reply["targetId"]
        for (old, _), reply in zip(rested.pages, replies[len(cookies) :], strict=True)
        if reply
    }
    if opened:
        close = [
            ("Target.closeTarget", {"targetId": target["targetId"]})
            for target in blank[0]["targetInfos"]
            if target["type"] == "page" and target["url"] == "about:blank"
        ]
        await ask(chrome_url, *close, strict=False)
    return opened
