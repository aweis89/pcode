# Relay for the iPhone app

It lets a phone reach a Mac with no VPN on either: both connect out to a small
Cloudflare Worker (`relay/worker.js`), which passes on what each says. All of it is encrypted
between phone and Mac ([ios.md](ios.md#connecting-a-phone)), so the relay can't read or change it. It
sees when messages are sent, how long they are, and the addresses they come from.

```
iPhone ── wss /phone/KEY ──▶ room (a Durable Object) ◀── wss /mac/KEY ── pcode mobile
                                                      (src/pcode/mobile_relay.py)
```

A Mac waits in its room on one connection, and opens another for each phone that comes, which it
joins to `pcode mobile` on loopback. The same phone key works through it and through Tailscale.

The app has one entry for each Mac (its public key), with every address of it. `Dialer.swift` tries
the direct one first, and the relay as well after 1.5 seconds, or at once when the direct one fails.
On the relay it looks for the direct way after each ping and when the network changes. The Mac says
where it is in its encrypted `hello` (`addresses`), so a phone that is already connected learns of a
relay, or that there is none any more, without a new code.

## Use it

In Pcode.app, Settings > Phone > Relay, or:

```sh
pcode mobile sign-in          # a code to enter at GitHub, for the public relay
pcode mobile sign-in check    # after that
pcode mobile sign-out         # or `sign-out delete`, for the account with all its Macs
pcode mobile relay wss://pcode-relay.NAME.workers.dev   # another relay; the service picks it up
pcode mobile relay off
```

`pcode mobile status` says how it is, from what the service notes in `mobile-relay-state.json`. The
QR code holds both ways to the Mac (`url` and `relay`), or the relay as `url` when it is the only one.

## Accounts

A Mac gets a room when its owner signed in with GitHub (`relay/accounts.js`), or when it is in the
secret `MACS`, which has no limits. The phone has no account: the Mac decides which phones it takes.

The Mac asks the relay for a code, the user enters it at GitHub, and the Mac asks again until that is
done (GitHub's device flow, `src/pcode/mobile_sign_in.py`). Each request is signed with the Mac's key,
which is what the account is tied to. The relay talks to GitHub, so it takes no token that was made
for another app; it asks for no rights and forgets the token once it knows who the user is. It needs
the app's client ID, and no secret.

As with every device flow, someone can talk another person into entering a code, and then their own
Mac is on that person's account. That uses up the person's limits and opens nothing else.

A D1 database keeps the account (GitHub's number and login), the public keys of its Macs, and how many
messages and bytes passed on each of the last 35 days. Deleting the account removes that, but for the
usage of the same day, which goes with the old ones, and the number of an account that is blocked.

| Limit (`vars` in `wrangler.jsonc`) | | |
| --- | --- | --- |
| `MAX_ACCOUNTS` | 25 | More can't sign up. This bounds what the relay can cost. |
| `MAX_MACS` | 5 | For each account. One more signs out the one that signed in longest ago. |
| `DAY_MESSAGES`, `DAY_BYTES` | 50,000 and 2 GB | For each account and day (UTC). Then its Macs are cut off until midnight. |

A room notes what passed after every 200 messages or 1 MB from one side, and when that side leaves. So
an account usually goes over by a few hundred messages; with 5 Macs that have 8 phones each, all busy,
it could be 16,000 messages or 80 MB. If the database can't be written, messages still pass.

Nothing is counted until the Mac tells the relay that it knows the phone, just before it welcomes it.
Until then each side may send 10 messages or 64 KB, so whoever has a Mac's public key can't use up what
its account has. `MACS` have no such bound.

A Mac that is refused tries again only every 15 to 30 minutes, or at once after a new sign-in.

```sh
npx wrangler d1 execute pcode-relay --remote --command "SELECT * FROM accounts"
npx wrangler d1 execute pcode-relay --remote --command "UPDATE accounts SET blocked = 1 WHERE login = 'NAME'"
```

A Mac that is blocked can't connect again, and is cut off when its usage is noted next.

## Deploy it

The Workers Free plan is enough. Wrangler takes the account from `CLOUDFLARE_ACCOUNT_ID` when its
login sees several. Deploy from a copy: `wrangler dev` and `deploy` leave a `.wrangler` folder.

```sh
cp -R relay /tmp/pcode-relay && cd /tmp/pcode-relay
npx wrangler deploy               # makes the database too
npx wrangler d1 migrations apply pcode-relay --remote
npx wrangler secret put MACS      # the Macs that may use it without an account, with commas between
```

For accounts register an [OAuth app](https://github.com/settings/applications/new) with Device Flow
enabled, and put its client ID into `GITHUB_CLIENT_ID`. A relay without one needs no database: only
`MACS` get in, and without those nobody. Settings and `pcode mobile status` name a Mac that the relay doesn't
know. `*` lets in any Mac, which is for tests: on a public address it makes
the relay free for anyone.

## Test it

`tests/test_mobile_relay.py` runs against a stand-in in Python. After a change to the Worker run it
against that too, as CI doesn't:

```sh
npx wrangler dev --port 8787 --var 'MACS:*'     # in the copy
PCODE_TEST_RELAY=ws://127.0.0.1:8787 uv run pytest -n0 tests/test_mobile_relay.py
PCODE_TEST_WRANGLER=1 uv run pytest -n0 tests/test_mobile_sign_in.py   # accounts; starts its own
```

Neither is Cloudflare's network, which also turns away requests that call themselves
`Python-urllib` (error 1010).

## What it costs

Measured on Cloudflare on 2026-12-28, from its own numbers, with the app in the simulator:

| | The room was awake for |
| --- | --- |
| A minute with an answer streaming (about 200 messages) | 44 ms |
| A minute with the app open and nothing said | 7 ms |
| Mac connected, app closed | nothing |
| One try to reach a Mac that sleeps | up to 10 s, then none until the Mac is back |

That is about 0.2 ms a message. With 100,000 messages a month each (half an hour a day of use, an
estimate), one user takes about 3 GB-s and 5,000 requests. The free plan has 13,000 GB-s and 100,000
requests a day. 10,000 such users would cost about $12.50 a month on the paid plan, which has 400,000
GB-s and a million requests included. All of it rests on the room sleeping between messages: check
`activeTime` in the GraphQL API (`durableObjectsPeriodicGroups`) after changing the Worker.

A round trip took about 120 ms, against 1.4 ms on the Mac itself, and connecting 0.6 s.

## Before anyone else uses it

- A domain of its own, and a privacy policy.
- Places kept for phones the Mac knows. Whoever has a Mac's public key, which is in its QR code, can
  still hold all 8 places by connecting again every 15 seconds. They get no further than that.
- Two Macs with the same key (a copied home folder) keep taking the place from each other.
