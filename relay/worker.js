// Passes on what a phone and a Mac say to each other when neither can reach the other. All of
// it is encrypted between the two (`src/pcode/mobile_channel.py`), so this can't read it.
// `src/pcode/mobile_relay.py` is the Mac's side.
//
// A Mac is named by its public key, base64url without padding (`KEY`), and has a room:
//
//   wss /mac/KEY              the Mac waits here. It is told {"phone": ID} when one comes, and
//                             {"check": ID, "challenge": str}, which it answers with
//                             {"check": ID, "answer": str}.
//   wss /mac/KEY?phone=ID     and it takes that phone in here. From then on each gets what
//                             the other sends, as it is. Only the Mac's text "known" is for
//                             the relay: it has let that phone in.
//   wss /phone/KEY            a phone. It is not let in before the Mac took it.
//   GET /phone/KEY            whether the Mac is there, as `mobile_network.answers` asks.
//
// The Mac signs each request. A phone doesn't have to say who it is: the Mac finds out in the
// encrypted channel. A Mac has a room when its owner signed in (`accounts.js`), or when it is in
// the secret `MACS`, which knows no limits ("*" is any, for tests). One that is turned away reads
// why in `X-Pcode-Relay`: sign-in, blocked or limit.
//
// A room sleeps while nothing is said, and then costs nothing. So nothing here may keep it
// awake: no lasting timers, and no pings of its own. Cloudflare answers the WebSocket's pings.
import { DurableObject } from "cloudflare:workers";
import { admit, change, forgetOldUsage, text, use } from "./accounts.js";

const CLOCK_SECONDS = 300;
// How long the Mac has to take a phone in.
const WAIT_SECONDS = 10;
const MAX_PHONES = 8;
const MAX_CHECKS = 4;
const MAX_CHALLENGE = 128;
const ABSENT = "That Mac isn't connected.";
// What one side may send before it is noted, which takes a write to the database.
const NOTE_MESSAGES = 200;
const NOTE_BYTES = 1_000_000;
// What each side may send before the Mac says it knows the phone. It isn't noted: a stranger
// must not use up what the account has for the day.
const STRANGER_MESSAGES = 10;
const STRANGER_BYTES = 64_000;
// The longest thing the Mac says to the relay itself.
const MAX_CONTROL = 1024;

const bytes = (encoded) =>
  Uint8Array.from(atob(encoded.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));

async function isFromMac(request, url, key, about) {
  const time = request.headers.get("X-Pcode-Time") ?? "";
  if (!/^\d{1,12}$/.test(time) || Math.abs(Date.now() / 1000 - Number(time)) > CLOCK_SECONDS) return false;
  const signed = ["pcode mobile relay 1", url.host, key, about, time].join("\n");
  try {
    const mac = await crypto.subtle.importKey("raw", bytes(key), { name: "Ed25519" }, false, ["verify"]);
    const signature = bytes(request.headers.get("X-Pcode-Signature") ?? "");
    return await crypto.subtle.verify("Ed25519", mac, signature, new TextEncoder().encode(signed));
  } catch {
    return false;
  }
}

export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const [, side, key] = url.pathname.match(/^\/(mac|phone|account)\/([\w-]{43})$/) ?? [];
    if (!key) return text(404, "Not found.");
    // A browser always says where it is from, and no page has business here.
    if (request.headers.has("Origin")) return text(403, "Not for web pages.");
    const from = request.headers.get("CF-Connecting-IP") ?? "";
    const action = url.searchParams.get("do") ?? "";
    if (side !== "phone") {
      const about = side === "account" ? `account ${action}` : url.searchParams.get("phone") ?? "";
      if (!(await isFromMac(request, url, key, about))) return text(401, "Not that Mac.");
    }
    if (side === "account") {
      if (!env.GITHUB_CLIENT_ID) return text(404, "This relay has no accounts.");
      if (!(await env.SIGN_INS.limit({ key: from })).success) return text(429, "Too often. Wait a minute.");
      return change(request, env, key, action);
    }
    if (!(await env.PHONES.limit({ key: `${side} ${key} ${from}` })).success) {
      return text(429, "Too often.");
    }
    const macs = (env.MACS ?? "").split(/[\s,]+/);
    let account;
    if (!macs.includes(key) && !macs.includes("*")) {
      if (!env.GITHUB_CLIENT_ID) return text(404, "Not found.");
      const admitted = await admit(env, key);
      // Whoever comes as a phone only learns that it can't get through.
      if (admitted.refused) return side === "mac" ? admitted.refused : text(503, ABSENT);
      account = admitted.account;
    }
    const inside = new Request(request);
    inside.headers.set("X-Pcode-Account", account ?? "");
    return env.ROOMS.get(env.ROOMS.idFromName(key)).fetch(inside);
  },

  async scheduled(_, env) {
    if (env.GITHUB_CLIENT_ID) await forgetOldUsage(env);
  },
};

function close(socket, code, reason) {
  try {
    // Only some codes may be sent.
    if (code === 1000 || (code >= 3000 && code < 5000)) socket.close(code, reason);
    else socket.close(1000);
  } catch {
    // It is closed.
  }
}

export class Room extends DurableObject {
  // What requests wait for, by ID. They keep the room awake, so this lasts as long as they do.
  waiting = new Map();
  checks = 0;

  async fetch(request) {
    const url = new URL(request.url);
    const isSocket = request.headers.get("Upgrade")?.toLowerCase() === "websocket";
    const account = Number(request.headers.get("X-Pcode-Account"));
    if (url.pathname.startsWith("/phone/")) return isSocket ? this.phone(account) : this.check(request);
    if (!isSocket) return text(426, "Only for WebSockets.");
    const phone = url.searchParams.get("phone");
    if (!phone) {
      for (const old of this.ctx.getWebSockets("mac")) close(old, 4000, "Replaced by a newer one.");
      return this.accept("mac", account);
    }
    const take = this.waiting.get(phone);
    if (!take) return text(410, "That phone is gone.");
    const response = this.accept(`${phone} mac`, account);
    take(true);
    return response;
  }

  accept(tag, account) {
    const [theirs, ours] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(ours, [tag]);
    // What this side sent, kept with the socket as the room itself forgets when it sleeps.
    ours.serializeAttachment({ account, isKnown: false, messages: 0, bytes: 0 });
    return new Response(null, { status: 101, webSocket: theirs });
  }

  // Everyone out. The Mac comes back, and is told at the door why it can't stay.
  shut() {
    for (const socket of this.ctx.getWebSockets()) close(socket, 4003, "This Mac may not use the relay now.");
  }

  // Count a message of `size` from `socket`. False when it is one too many from a stranger.
  count(socket, size) {
    const sent = socket.deserializeAttachment();
    if (!sent.account) return true;
    sent.messages += 1;
    sent.bytes += size;
    socket.serializeAttachment(sent);
    return sent.isKnown || (sent.messages <= STRANGER_MESSAGES && sent.bytes <= STRANGER_BYTES);
  }

  // Note what `socket` sent, when it is enough or `isLast`.
  async note(socket, isLast = false) {
    const sent = socket.deserializeAttachment();
    if (!sent.account || !sent.isKnown || !sent.messages) return;
    if (!isLast && sent.messages < NOTE_MESSAGES && sent.bytes < NOTE_BYTES) return;
    socket.serializeAttachment({ ...sent, messages: 0, bytes: 0 });
    try {
      if (!(await use(this.env, sent.account, sent.messages, sent.bytes))) this.shut();
    } catch (error) {
      // Better a few that aren't counted than nobody gets through.
      console.error(error);
    }
  }

  open(tag) {
    return this.ctx.getWebSockets(tag).find((socket) => socket.readyState === WebSocket.OPEN);
  }

  // Tell the Mac something about `id`, and wait for what comes of it. Undefined if nothing does.
  async ask(id, message) {
    const mac = this.open("mac");
    let timer;
    try {
      return await new Promise((resolve) => {
        this.waiting.set(id, resolve);
        timer = setTimeout(() => {
          // Asleep, most likely, and its connection only looks open. Without it the next phone
          // is told at once, and doesn't keep the room awake. The Mac comes back by itself.
          close(mac, 4002, "No answer.");
          resolve();
        }, WAIT_SECONDS * 1000);
        mac.send(JSON.stringify(message));
      });
    } catch {
      return undefined;
    } finally {
      clearTimeout(timer);
      this.waiting.delete(id);
    }
  }

  isFull() {
    // Not those that were closed: they stay listed until the other end agrees, if it ever does.
    const phones = this.ctx.getWebSockets().filter(
      (socket) => socket.readyState === WebSocket.OPEN && this.ctx.getTags(socket)[0].endsWith(" phone"));
    return phones.length + this.waiting.size - this.checks >= MAX_PHONES;
  }

  async phone(account) {
    if (this.isFull()) return text(429, "Too many phones.");
    const id = crypto.randomUUID();
    // The Mac can have left again already.
    if (!(await this.ask(id, { phone: id })) || !this.open(`${id} mac`)) return text(503, ABSENT);
    return this.accept(`${id} phone`, account);
  }

  async check(request) {
    const challenge = request.headers.get("X-Pcode-Identity") ?? "";
    if (!challenge || challenge.length > MAX_CHALLENGE) return text(400, "What is the question?");
    if (this.checks >= MAX_CHECKS) return text(429, "Too many questions.");
    const id = crypto.randomUUID();
    this.checks += 1;
    const answer = await this.ask(id, { check: id, challenge });
    this.checks -= 1;
    return answer ? text(401, answer) : text(503, ABSENT);
  }

  // The socket at the other end of the one with this tag.
  other(tag) {
    const [id, side] = tag.split(" ");
    return this.open(`${id} ${side === "mac" ? "phone" : "mac"}`);
  }

  webSocketMessage(socket, message) {
    if (socket.readyState !== WebSocket.OPEN) return; // It was told to go.
    const [tag] = this.ctx.getTags(socket);
    if (tag === "mac") return this.hear(socket, message);
    if (tag.endsWith(" mac") && typeof message === "string") return this.know(socket, this.other(tag));
    if (!this.count(socket, message.byteLength ?? message.length)) {
      return this.webSocketClose(socket, 4004, "The Mac didn't let this phone in.");
    }
    try {
      this.other(tag).send(message);
    } catch {
      close(socket, 4001, "The other side is gone.");
      return;
    }
    return this.note(socket);
  }

  // The Mac let the phone in that it is joined to. It says so once.
  know(...sockets) {
    for (const socket of sockets) {
      const sent = socket?.deserializeAttachment();
      if (!sent || sent.isKnown) return this.webSocketClose(sockets[0], 1000, "");
      socket.serializeAttachment({ ...sent, isKnown: true });
    }
  }

  // What the Mac says to the relay: answers to what was asked, and nothing else.
  hear(socket, message) {
    try {
      if (message.length > MAX_CONTROL) throw new Error("Too long.");
      const { check, answer } = JSON.parse(message);
      this.waiting.get(check)(String(answer));
    } catch {
      close(socket, 1000);
    }
  }

  webSocketClose(socket, code, reason) {
    const [tag] = this.ctx.getTags(socket);
    close(socket, code, reason);
    const other = tag !== "mac" && this.other(tag);
    if (other) close(other, code, reason);
    return this.note(socket, true);
  }

  webSocketError(socket) {
    return this.webSocketClose(socket, 1000, "");
  }
}
