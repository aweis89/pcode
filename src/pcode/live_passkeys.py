"""Keeping the hidden Chrome from asking for passkeys.

It would open its passkey prompt in a window nobody can see, and drop every click on the
page until that is answered. So pages are told there are no passkeys here, and one that asks
regardless is refused at once, as if the user had cancelled: it then offers another way in.

By a script in each page, since `WebAuthn.enable` ends for a tab whenever any debugging
connection to it closes, and `--disable-features=WebAuth` leaves the prompt working.
"""

import contextlib
import itertools
import json

_SCRIPT = """(() => {
  const refuse = (name) => {
    const real = CredentialsContainer.prototype[name];
    CredentialsContainer.prototype[name] = function (options) {
      return options?.publicKey
        ? Promise.reject(new DOMException('Passkeys are not available here.', 'NotAllowedError'))
        : real.apply(this, arguments);
    };
  };
  // Absent from a page that isn't secure, which can't ask either.
  if (!self.CredentialsContainer || !self.PublicKeyCredential) return;
  refuse('get');
  refuse('create');
  const no = async () => false;
  PublicKeyCredential.isUserVerifyingPlatformAuthenticatorAvailable = no;
  PublicKeyCredential.isConditionalMediationAvailable = no;
  PublicKeyCredential.getClientCapabilities = async () => ({});
})()"""


async def refuse(chrome_url: str, ready=lambda: None) -> None:
    """Take passkeys away from every page and frame, as each opens, until Chrome goes.

    `ready` is called once no page can open without that.
    """
    from websockets.asyncio.client import connect
    from websockets.exceptions import WebSocketException

    ids = itertools.count(1)
    with contextlib.suppress(OSError, WebSocketException):
        async with connect(chrome_url, max_size=None) as socket:

            async def call(method: str, session: str | None = None, **params) -> None:
                command = {"id": next(ids), "method": method, "params": params}
                await socket.send(json.dumps(command | ({"sessionId": session} if session else {})))

            async def watch(session: str | None = None) -> None:
                # Each waits to be let go, or its first page could ask before the script is in.
                await call(
                    "Target.setAutoAttach",
                    session,
                    autoAttach=True,
                    waitForDebuggerOnStart=True,
                    flatten=True,
                    filter=[{"type": "page"}, {"type": "iframe"}],
                )

            await watch()
            async for raw in socket:
                event = json.loads(raw)
                if event.get("id") == 1:
                    ready()
                if event.get("method") == "Target.attachedToTarget":
                    session = event["params"]["sessionId"]
                    await call("Page.enable", session)  # Or the script goes with its document.
                    await call(
                        "Page.addScriptToEvaluateOnNewDocument",
                        session,
                        source=_SCRIPT,
                        runImmediately=True,
                    )
                    await watch(session)  # Frames of other sites.
                    await call("Runtime.runIfWaitingForDebugger", session)
