# iPhone app

Status: first step (2026-12-26). It lists the running sessions and follows one
live, sends it messages and stops it, in the simulator or on an iPhone.

```
app/ios (SwiftUI) ── WebSocket, bearer token ── pcode mobile (src/pcode/mobile.py) ── session hosts
```

## Run it

```sh
xcodebuild -downloadPlatform iOS     # once: the simulator, about 9 GB
pcode mobile                         # leave running
make ios-run                         # build, install, launch, already connected
make ios-test
```

`PCODE_MOBILE_OPEN=<host id> make ios-run` opens a session with no tap, and
`xcrun simctl io booted screenshot out.png` takes the picture. The first boot of
a new simulator is slow for a few minutes: a launched app may not be on screen
yet, which is not a crash.

`app/scripts/ios.sh ui-test` taps and types its way through the app: it connects,
sends a message, and stops a long reply. It uses the first session listed on
`PCODE_MOBILE_URL` (with `PCODE_MOBILE_TOKEN`), so point it at a `pcode mobile
--port N` with its own `PCODE_HOST_DIR`, `PCODE_SESSION_DIR` and `XDG_STATE_HOME`,
and a new session on a cheap model. Record it with `xcrun simctl io <device>
recordVideo`. `make ios-test` leaves these tests out.

## On an iPhone

Once: sign in to Xcode with an Apple account (a free one will do), connect the
phone by cable and tap Trust, turn on Settings > Privacy & Security > Developer
Mode, and put the phone and the Mac on the same tailnet. Then:

```sh
pcode mobile                                             # leave running
tailscale serve --bg --tcp 8790 tcp://127.0.0.1:8790     # `tailscale serve --tcp=8790 off` undoes it
make ios-device
```

It hands the app the address and token, which the app keeps, so it opens from the
Home Screen afterwards. The first launch may need approving in Settings > General >
VPN & Device Management. An app signed with a free account stops opening after 7
days: run it again.

Keep Tailscale on while using the app. Traffic is `ws://` inside Tailscale's
encryption: with the VPN off, a hostile network could answer for the Mac's name and
be sent the token (using it still takes access to the tailnet).

If the phone stays `unsupported` in `xcrun devicectl list devices` after Trust, the
CoreDeviceService process is stale: kill it by PID and it comes back on its own.

## Decisions and why

- **Rows are reduced on the Mac.** The app gets `prompt`, `answer`, `tool` and
  `note` rows, not pcode's events. Host protocol versions must match exactly, and
  a phone's app will often be older than the Mac's pcode. Unknown message types
  and fields are ignored; only a changed `VERSION` refuses to connect.
- **It observes, it does not attach.** An attached terminal marks the session
  seen, and approvals go to the terminal attached last, falling back only when
  that connection drops. A suspended phone would hold one up.
- **A message joins the running turn** (`steering`), and the app shows it as
  waiting until the model has it. Slash commands are not run (they need a
  terminal): the model gets them as plain text.
- **The token can run commands on the Mac,** since a message can ask for one.
- **Loopback only.** Reaching it from a phone is Tailscale's job (`tailscale
  serve` in front of it), not a port opened here. The token is required anyway,
  and requests from web pages are refused.

## Next

1. Approvals and questions, asked of every device at once with the first answer
   winning.
2. Pairing a real iPhone with a QR code and one token per device in place of the
   shared one, and `wss://` (`tailscale serve --tls-terminated-tcp`), which needs
   HTTPS certificates turned on for the tailnet. Before then: send a streaming
   answer's new text only (each flush now repeats the whole row, which is fine on
   loopback but not on cellular), and notice a dead connection with pings.
3. Push notifications (needs a paid developer account).
4. A stop that does nothing once the turn is over: tapped just too late, it now
   cancels a side question running beside it, as Ctrl+C does.
5. Sessions whose host has stopped (one with nothing attached stops when idle, even
   while the phone shows it), starting one, earlier history, tables, diffs.
