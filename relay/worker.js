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
//                             the other sends, as it is.
//   wss /phone/KEY            a phone. It is not let in before the Mac took it.
//   GET /phone/KEY            whether the Mac is there, as `mobile_network.answers` asks.
//
// The Mac signs each request. A phone doesn't have to say who it is: the Mac finds out in the
// encrypted channel. Only the Macs in the secret `MACS` have a room ("*" is any, for tests).
//
// A room sleeps while nothing is said, and then costs nothing. So nothing here may keep it
// awake: no lasting timers, and no pings of its own. Cloudflare answers the WebSocket's pings.
import { DurableObject } from "cloudflare:workers";

const CLOCK_SECONDS = 300;
// How long the Mac has to take a phone in.
const WAIT_SECONDS = 10;
const MAX_PHONES = 8;
const MAX_CHECKS = 4;
const MAX_CHALLENGE = 128;
const ABSENT = "That Mac isn't connected.";

const text = (status, message) => new Response(`${message}\n`, { status });

const bytes = (encoded) =>
  Uint8Array.from(atob(encoded.replaceAll("-", "+").replaceAll("_", "/")), (c) => c.charCodeAt(0));

async function isFromMac(request, url, key) {
  const time = request.headers.get("X-Pcode-Time") ?? "";
  if (!/^\d{1,12}$/.test(time) || Math.abs(Date.now() / 1000 - Number(time)) > CLOCK_SECONDS) return false;
  const phone = url.searchParams.get("phone") ?? "";
  const signed = ["pcode mobile relay 1", url.host, key, phone, time].join("\n");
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
    const [, side, key] = url.pathname.match(/^\/(mac|phone)\/([\w-]{43})$/) ?? [];
    const macs = (env.MACS ?? "").split(/[\s,]+/);
    if (!key || !(macs.includes(key) || macs.includes("*"))) return text(404, "Not found.");
    // A browser always says where it is from, and no page has business here.
    if (request.headers.has("Origin")) return text(403, "Not for web pages.");
    if (side === "mac" && !(await isFromMac(request, url, key))) return text(401, "Not that Mac.");
    if (side === "phone") {
      const from = request.headers.get("CF-Connecting-IP") ?? "";
      const { success } = await env.PHONES.limit({ key: `${key} ${from}` });
      if (!success) return text(429, "Too often.");
    }
    return env.ROOMS.get(env.ROOMS.idFromName(key)).fetch(request);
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
    if (url.pathname.startsWith("/phone/")) return isSocket ? this.phone() : this.check(request);
    if (!isSocket) return text(426, "Only for WebSockets.");
    const phone = url.searchParams.get("phone");
    if (!phone) {
      for (const old of this.ctx.getWebSockets("mac")) close(old, 4000, "Replaced by a newer one.");
      return this.accept("mac");
    }
    const take = this.waiting.get(phone);
    if (!take) return text(410, "That phone is gone.");
    const response = this.accept(`${phone} mac`);
    take(true);
    return response;
  }

  accept(tag) {
    const [theirs, ours] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(ours, [tag]);
    return new Response(null, { status: 101, webSocket: theirs });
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

  async phone() {
    if (this.isFull()) return text(429, "Too many phones.");
    const id = crypto.randomUUID();
    // The Mac can have left again already.
    if (!(await this.ask(id, { phone: id })) || !this.open(`${id} mac`)) return text(503, ABSENT);
    return this.accept(`${id} phone`);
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
    if (tag !== "mac") {
      try {
        this.other(tag).send(message);
      } catch {
        close(socket, 4001, "The other side is gone.");
      }
      return;
    }
    try {
      const { check, answer } = JSON.parse(message);
      this.waiting.get(check)?.(String(answer));
    } catch {
      close(socket, 1000);
    }
  }

  webSocketClose(socket, code, reason) {
    const [tag] = this.ctx.getTags(socket);
    close(socket, code, reason);
    const other = tag !== "mac" && this.other(tag);
    if (other) close(other, code, reason);
  }

  webSocketError(socket) {
    this.webSocketClose(socket, 1000, "");
  }
}
