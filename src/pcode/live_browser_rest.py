"""Closing a live browser nobody has used for a while, and bringing it back as it was.

Only Chrome goes, with the memory it takes. Its profile stays until the session ends, and the
next use of the browser, by either side, starts it again on the same pages with the same logins.
"""

from dataclasses import dataclass, field

from pcode.live_browser_logins import COOKIE_FIELDS, ask

# Out of sight and untouched by the user and the agent for this long.
REST_SECONDS = 30 * 60.0
CHECK_SECONDS = 60.0

# Whether a page holds something typed. Any filled field counts, saved or not: a framework's
# fields look the same either way, and leaving Chrome open loses nothing. Not a search box,
# which a page of results always fills.
_TYPED = """(() => {
  const search = '[type=search], [role=search], [role=searchbox], [role=combobox], [name=q]';
  const text = ':is(input:not([type]), input[type=text], input[type=email], input[type=url],'
    + ' input[type=tel], input[type=number], input[type=password], textarea)';
  const typed = (doc) =>
    [...doc.querySelectorAll(text)].some((e) =>
      e.value.trim() && !e.readOnly && !e.disabled && e.checkVisibility() && !e.closest(search)) ||
    [...doc.querySelectorAll('[contenteditable]:not([contenteditable=false])')].some((e) =>
      e.innerText.trim() && e.checkVisibility() && !e.closest(search)) ||
    [...doc.querySelectorAll('input[type=file]')].some((e) => e.files.length) ||
    [...doc.querySelectorAll('iframe')].some((e) => e.contentDocument && typed(e.contentDocument));
  return typed(document);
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
        if kind not in ("page", "iframe") or url.startswith(("chrome", "about:", "edge")):
            continue  # Blank, or an extension's own.
        if kind == "page" and target["targetId"] not in ours and not target.get("openerId"):
            continue
        if not url.startswith(("http://", "https://", "file:")):
            return None  # Made by a script, so its address leads nowhere.
        if await _typed(chrome_url, target["targetId"]):
            return None
        if kind == "page":
            rested.pages.append((target["targetId"], url))
    return rested


async def _typed(chrome_url: str, target: str) -> bool:
    page = chrome_url.partition("/devtools/")[0] + f"/devtools/page/{target}"
    params = {"expression": _TYPED, "returnByValue": True}
    # One that can't answer (a dialog holds it, say) can't be called safe either.
    (reply,) = await ask(page, ("Runtime.evaluate", params), seconds=5)
    return reply["result"].get("value") is not False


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
    replies = await ask(chrome_url, *restored, *pages, strict=False)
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
