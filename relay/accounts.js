// Who may use the relay: Macs whose owner signed in with GitHub, within limits (`vars` in
// wrangler.jsonc). The Mac asks for each of these, and signs it as it does its room:
//
//   POST /account/KEY?do=start    {code, url, device, interval, expires}: the user enters
//                                 `code` at `url`.
//   POST /account/KEY?do=finish   with `device` as the body. Until the user did 202 and
//                                 {interval}, the seconds to wait, then {login}.
//   POST /account/KEY?do=leave    signs this Mac out.
//   POST /account/KEY?do=delete   deletes the account, with all its Macs.
//
// The relay asks GitHub itself, so nobody can come with a token that was meant for another app.
// It asks for no rights, reads who the user is, and forgets the token.

const KEEP_USAGE_DAYS = 35;

export const text = (status, message, reason = "") =>
  new Response(`${message}\n`, { status, headers: reason ? { "X-Pcode-Relay": reason } : {} });

const today = () => new Date().toISOString().slice(0, 10);
const now = () => Math.floor(Date.now() / 1000);

// Why the account in `row` can't use the relay now, or undefined.
function refusal(row, env) {
  if (!row) return text(403, "Sign in to use this relay.", "sign-in");
  if (row.blocked) return text(403, "This account is blocked.", "blocked");
  if (row.messages >= Number(env.DAY_MESSAGES) || row.bytes >= Number(env.DAY_BYTES)) {
    return text(429, "This account used up what it has for today. It starts again at midnight UTC.", "limit");
  }
}

const STANDING = `SELECT accounts.id, blocked, coalesce(messages, 0) AS messages, coalesce(bytes, 0) AS bytes
  FROM accounts LEFT JOIN usage ON usage.account = accounts.id AND day = ?1`;

// The account of the Mac with `key`, or why it has no room.
export async function admit(env, key) {
  const row = await env.DB.prepare(`${STANDING} JOIN macs ON macs.account = accounts.id WHERE key = ?2`)
    .bind(today(), key).first();
  return { account: row?.id, refused: refusal(row, env) };
}

// Note what passed through. False when the account has to stop.
export async function use(env, account, messages, bytes) {
  const [, { results }] = await env.DB.batch([
    env.DB.prepare(`INSERT INTO usage VALUES (?1, ?2, ?3, ?4) ON CONFLICT DO UPDATE
      SET messages = messages + excluded.messages, bytes = bytes + excluded.bytes`)
      .bind(account, today(), messages, bytes),
    env.DB.prepare(`${STANDING} WHERE accounts.id = ?2`).bind(today(), account),
  ]);
  return !refusal(results[0], env);
}

export async function forgetOldUsage(env) {
  await env.DB.prepare("DELETE FROM usage WHERE day < date('now', ?)").bind(`-${KEEP_USAGE_DAYS} days`).run();
}

async function askGitHub(url, options) {
  const headers = { Accept: "application/json", "User-Agent": "pcode-relay", ...options.headers };
  const response = await fetch(url, { ...options, headers });
  if (!response.ok) throw new Error(`GitHub answered ${response.status}`);
  return response.json();
}

const post = (env, path, fields) =>
  askGitHub(`${env.GITHUB}${path}`, {
    method: "POST",
    body: new URLSearchParams({ client_id: env.GITHUB_CLIENT_ID, ...fields }),
  });

async function start(env) {
  const reply = await post(env, "/login/device/code", {});
  if (!reply.device_code) throw new Error(`GitHub: ${reply.error}`);
  return Response.json({
    code: reply.user_code,
    url: reply.verification_uri,
    device: reply.device_code,
    interval: reply.interval,
    expires: now() + reply.expires_in,
  });
}

async function finish(env, key, device) {
  const reply = await post(env, "/login/oauth/access_token", {
    device_code: device,
    grant_type: "urn:ietf:params:oauth:grant-type:device_code",
  });
  if (reply.error === "authorization_pending" || reply.error === "slow_down") {
    return Response.json({ interval: reply.interval }, { status: 202 });
  }
  if (reply.error === "access_denied") return text(403, "GitHub was told not to sign in.");
  if (!reply.access_token) return text(410, "That code doesn't work any more. Sign in again.");
  const { id, login } = await askGitHub(`${env.GITHUB_API}/user`, {
    headers: { Authorization: `Bearer ${reply.access_token}` },
  });
  if (!Number.isSafeInteger(id)) throw new Error("GitHub did not say who it is");

  await env.DB.prepare(`INSERT INTO accounts (id, login, created) SELECT ?1, ?2, ?3
    WHERE (SELECT count(*) FROM accounts) < ?4 OR EXISTS (SELECT 1 FROM accounts WHERE id = ?1)
    ON CONFLICT (id) DO UPDATE SET login = excluded.login`)
    .bind(id, login, now(), Number(env.MAX_ACCOUNTS)).run();
  const account = await env.DB.prepare("SELECT blocked FROM accounts WHERE id = ?").bind(id).first();
  if (!account) return text(403, "This relay has no room for new accounts right now.");
  if (account.blocked) return refusal(account, env);

  // The Macs that signed in longest ago make room: one that is lost can't sign itself out.
  const [, { results: old }] = await env.DB.batch([
    env.DB.prepare(`INSERT INTO macs VALUES (?1, ?2, ?3) ON CONFLICT DO UPDATE
      SET account = excluded.account, added = excluded.added`).bind(key, id, now()),
    env.DB.prepare(`DELETE FROM macs WHERE key IN
      (SELECT key FROM macs WHERE account = ?1 ORDER BY key = ?2 DESC, added DESC LIMIT -1 OFFSET ?3)
      RETURNING key`).bind(id, key, Number(env.MAX_MACS)),
  ]);
  // This one as well: its room may be from another account.
  await shut(env, [key, ...old.map((mac) => mac.key)]);
  return Response.json({ login });
}

async function leave(env, key) {
  await env.DB.prepare("DELETE FROM macs WHERE key = ?").bind(key).run();
  await shut(env, [key]);
  return Response.json({});
}

async function remove(env, key) {
  const mac = await env.DB.prepare("SELECT account FROM macs WHERE key = ?").bind(key).first();
  if (!mac) return text(403, "Sign in to delete the account.", "sign-in");
  // Of one that is blocked the number stays, or signing in again would undo it. Today's usage
  // stays until `forgetOldUsage`, or it would start again from nothing.
  const [{ results: macs }] = await env.DB.batch([
    env.DB.prepare("DELETE FROM macs WHERE account = ? RETURNING key").bind(mac.account),
    env.DB.prepare("DELETE FROM usage WHERE account = ? AND day < ?").bind(mac.account, today()),
    env.DB.prepare("DELETE FROM accounts WHERE id = ? AND NOT blocked").bind(mac.account),
    env.DB.prepare("UPDATE accounts SET login = '' WHERE id = ?").bind(mac.account),
  ]);
  await shut(env, macs.map((other) => other.key));
  return Response.json({});
}

const shut = (env, keys) =>
  Promise.all(keys.map((key) => env.ROOMS.get(env.ROOMS.idFromName(key)).shut()));

export async function change(request, env, key, action) {
  if (request.method !== "POST") return text(405, "Only POST.");
  try {
    if (action === "start") return await start(env);
    if (action === "finish") return await finish(env, key, (await request.text()).slice(0, 200));
    if (action === "leave") return await leave(env, key);
    if (action === "delete") return await remove(env, key);
  } catch (error) {
    console.error(error);
    return text(502, "Signing in doesn't work right now. Try again in a moment.");
  }
  return text(404, "Not found.");
}
