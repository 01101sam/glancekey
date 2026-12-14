import { DurableObject } from "cloudflare:workers";

// The relay. Computers (the Mac app, the Linux agent) keep a WebSocket open to
// /v1/agent/<machineId>; the iPhone POSTs to /v1/m/<machineId>/{pair,hello,command}. One Durable Object per
// machine passes each request down that WebSocket and returns the answer.
//
// The relay is not trusted: every command is signed by the iPhone's Secure Enclave key and checked on the
// computer, and pairing proves knowledge of the QR code without sending it. The relay only routes.
//
// It also sends the iPhone's notifications: when a computer waits for an approval, it sends
// {"notify": {"machineName", "pushTokens", "expiresIn"}} over its WebSocket and the relay pushes "<machineName> is
// waiting for you" through Apple's push service (APNs), signed with the app's APNs key. Neither is stored; a
// `Recipient` per iPhone only counts the last hour's notifications under the address's SHA-256, to limit them.
//
// And it keeps the iPhones' lock screen cards (Live Activities) up to date. Each card has its own Durable Object
// (`Card`): the iPhone POSTs /v1/card/<cardId> with where to push it and which computers it lists, and each computer
// sends {"card": {"cards", "locked", "approvals"}} over its WebSocket whenever that changes. The card stores the
// latest of each computer and pushes the whole card. What the card shows is what the relay already carries; its
// buttons open the app. For an iPhone with a card, the card also does the notifying: a new request lights up the
// iPhone through the card, and only comes as a notification when there's no card to do that.

// The app's name, as in Core/Sources/AppCore/Brand.swift, which explains how to rename the app. The relay's
// own name and address are in wrangler.jsonc.
const APP_NAME = "GlanceKey";

export interface Env {
  MACHINES: DurableObjectNamespace<Machine>;
  CARDS: DurableObjectNamespace<Card>;
  RECIPIENTS: DurableObjectNamespace<Recipient>;
  /// Worker 密钥，按机器 ID 存放一次性登记令牌的 SHA-256 十六进制摘要。
  ENROLLMENTS?: string;
  /// The APNs key (the .p8 file's contents), a secret: `npx wrangler secret put APNS_KEY < AuthKey_<id>.p8`.
  /// Without it the relay sends no notifications.
  APNS_KEY?: string;
  APNS_KEY_ID?: string;
  APNS_TEAM_ID?: string;
  APNS_TOPIC?: string;
  APNS_ENVIRONMENT?: string;
  /// What the App Store app allows without the subscription, on this relay (FreeLimits in
  /// Core/Sources/AppCore/FreeTier.swift): computers, and unlocks and approvals a day. In wrangler.jsonc, so the
  /// limits change with a deploy instead of an app update; null or left out is no limit. The iPhone counts its own use
  /// and asks Apple about the subscription, so the relay never sees either.
  FREE_LIMITS?: { computers?: number | null; perDay?: number | null };
}

interface Pending {
  socket: WebSocket;
  resolve: (answer: { status: number; body: string }) => void;
  timer: ReturnType<typeof setTimeout>;
}

const MACHINE_ID = /^[A-Za-z0-9-]{8,64}$/;
const MAX_BODY = 16 * 1024;
/// Requests a machine may have waiting for its computer at once. An iPhone has one or two; this keeps anyone who
/// knows a machine id from piling up more.
const MAX_PENDING = 32;
const ANSWER_TIMEOUT_MS = 25_000;
const PUSH_TOKEN = /^[0-9A-Fa-f]{64,200}$/;
const MAX_PUSH_TOKENS = 10;
/// Notifications a computer may send per minute. Each one is a password prompt, so a few are plenty.
const MAX_NOTIFICATIONS_PER_MINUTE = 6;
/// Notifications one iPhone gets from all computers together, per minute and per hour: a computer that once had its
/// address could otherwise send more from new machine ids.
const MAX_NOTIFICATIONS_PER_IPHONE = { minute: 10, hour: 60 };
/// How long Apple keeps trying to deliver a notification, if the computer doesn't say how long its request waits.
const DEFAULT_NOTIFICATION_SECONDS = 120;
/// A card's id: the SHA-256 (hex) of a secret only the iPhone knows (Core/Sources/AppCore/Protocol.swift, CardId).
const CARD_ID = /^[0-9a-f]{64}$/;
/// Card updates a computer may send per minute. They come when it locks, unlocks or a request comes or goes.
const MAX_CARD_UPDATES_PER_MINUTE = 30;

/// 任何一项无效都拒绝整份配置。Map 的查询不会命中原型属性。
function enrollments(env: Env): ReadonlyMap<string, string> {
  const machines = new Map<string, string>();
  if (typeof env.ENROLLMENTS !== "string" || !env.ENROLLMENTS) return machines;
  try {
    const data: unknown = JSON.parse(env.ENROLLMENTS);
    if (!data || typeof data !== "object" || Array.isArray(data)) return machines;
    for (const [id, digest] of Object.entries(data)) {
      if (!MACHINE_ID.test(id) || typeof digest !== "string" || !/^[0-9a-f]{64}$/i.test(digest)) return new Map();
      machines.set(id, digest.toLowerCase());
    }
  } catch {
    return new Map();
  }
  return machines;
}

function forbidden(): Response {
  return json(403, { error: "Access denied." });
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    if (url.pathname === "/health") {
      if (request.method !== "GET") return json(405, { error: "Use GET." });
      return health(env);
    }
    if (url.pathname === "/") return new Response(`${APP_NAME} relay\n`);
    if (url.pathname === "/v1/limits") return json(200, freeLimits(env.FREE_LIMITS));

    const card = url.pathname.match(/^\/v1\/card\/([^/]+)$/);
    if (card) {
      if (!CARD_ID.test(card[1])) return json(400, { error: "Invalid card id." });
      return registerCard(request, env, card[1]);
    }

    const agent = url.pathname.match(/^\/v1\/agent\/([^/]+)$/);
    const phone = url.pathname.match(/^\/v1\/m\/([^/]+)\/(pair|hello|command)$/);
    const machineId = agent?.[1] ?? phone?.[1];
    if (!machineId) return json(404, { error: "Not found." });
    if (!MACHINE_ID.test(machineId)) return json(400, { error: "Invalid machine id." });
    if (!enrollments(env).has(machineId)) return forbidden();

    const machine = env.MACHINES.get(env.MACHINES.idFromName(machineId));
    return machine.fetch(request);
  },
} satisfies ExportedHandler<Env>;

export class Machine extends DurableObject<Env> {
  private pending = new Map<string, Pending>();
  private notifiedAt: number[] = [];
  private cardUpdatedAt: number[] = [];

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    // Agents ping every 20 s to keep NAT mappings alive; answering here doesn't wake the object.
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
  }

  async fetch(request: Request): Promise<Response> {
    const url = new URL(request.url);
    const machineId = url.pathname.split("/")[3];
    const digest = enrollments(this.env).get(machineId);
    if (!digest) return forbidden();
    return url.pathname.startsWith("/v1/agent/") ? this.connectAgent(request, machineId, digest) : this.forward(request, url);
  }

  private async connectAgent(request: Request, machineId: string, digest: string): Promise<Response> {
    if (request.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      return json(426, { error: "Expected a WebSocket upgrade." });
    }
    const secret = request.headers.get("Authorization")?.match(/^Bearer (.{32,256})$/)?.[1];
    if (!secret) return json(401, { error: "Missing agent secret." });

    const hash = await sha256(secret);
    const token = request.headers.get("X-Enrollment");
    const canClaim = token && timingSafeEqual(await sha256(token), digest);
    // 首次绑定与后续重连共用同一事务。即使首次响应丢失，重试也只能使用原凭据。
    const accepted = await this.ctx.storage.transaction(async (txn) => {
      const claimed = await txn.get<string>("agentSecretHash");
      if (claimed !== undefined) return timingSafeEqual(claimed, hash);
      if (!canClaim) return false;
      await txn.put({ agentSecretHash: hash, machineId });
      return true;
    });
    if (!accepted) return forbidden();

    // A reconnect replaces the previous connection, which is usually already dead.
    for (const socket of this.ctx.getWebSockets()) {
      this.rejectPending(socket);
      try {
        socket.close(4000, "Replaced by a newer connection");
      } catch {}
    }
    const { 0: client, 1: server } = new WebSocketPair();
    this.ctx.acceptWebSocket(server, [String(Date.now())]);
    return new Response(null, { status: 101, webSocket: client });
  }

  private async forward(request: Request, url: URL): Promise<Response> {
    if (request.method !== "POST") return json(405, { error: "Use POST." });
    const body = await readText(request, MAX_BODY);
    if (body === undefined) return json(413, { error: "Request too large." });
    if (this.pending.size >= MAX_PENDING) return json(429, { error: "Too many requests are waiting for your computer. Try again." });

    const agent = this.currentAgent();
    if (!agent) {
      return json(503, { error: `Your computer isn't connected to ${APP_NAME} right now. It may be asleep, offline or not running the app.` });
    }

    const id = crypto.randomUUID();
    const path = "/v1/" + url.pathname.split("/").pop();
    const answer = await new Promise<{ status: number; body: string }>((resolve) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        resolve({ status: 504, body: JSON.stringify({ error: "Your computer didn't answer in time." }) });
      }, ANSWER_TIMEOUT_MS);
      this.pending.set(id, { socket: agent, resolve, timer });
      try {
        agent.send(JSON.stringify({ id, path, body }));
      } catch {
        clearTimeout(timer);
        this.pending.delete(id);
        resolve({ status: 503, body: JSON.stringify({ error: "Your computer just disconnected. Try again." }) });
      }
    });
    return new Response(answer.body, {
      status: answer.status,
      headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
    });
  }

  async webSocketMessage(socket: WebSocket, message: string | ArrayBuffer): Promise<void> {
    if (typeof message !== "string") return;
    const machineId = await this.ctx.storage.get<string>("machineId");
    if (!machineId || !enrollments(this.env).has(machineId)) {
      this.rejectPending(socket);
      socket.close(1008, "Access denied");
      return;
    }
    if (socket !== this.currentAgent()) return;
    let answer: { id?: unknown; status?: unknown; body?: unknown; notify?: unknown; card?: unknown };
    try {
      answer = JSON.parse(message);
    } catch {
      return;
    }
    if (answer.notify !== undefined) return this.notify(answer.notify);
    if (answer.card !== undefined) return this.updateCards(answer.card);
    if (typeof answer.id !== "string") return;
    const pending = this.pending.get(answer.id);
    if (!pending) return;
    this.pending.delete(answer.id);
    clearTimeout(pending.timer);
    const status = typeof answer.status === "number" && answer.status >= 200 && answer.status < 600 ? answer.status : 502;
    pending.resolve({ status, body: typeof answer.body === "string" ? answer.body : "" });
  }

  async webSocketClose(socket: WebSocket, code: number, reason: string): Promise<void> {
    this.rejectPending(socket);
    try {
      socket.close(code, reason);
    } catch {}
    // Gone for good, not replaced by a newer connection: its cards show it as offline.
    if (!this.ctx.getWebSockets().some((other) => other !== socket && other.readyState === WebSocket.OPEN)) {
      await this.sendToCards(await this.ctx.storage.get<string[]>("cards") ?? [], null);
    }
  }

  async webSocketError(socket: WebSocket): Promise<void> {
    await this.webSocketClose(socket, 1011, "WebSocket error");
  }

  private rejectPending(socket: WebSocket): void {
    for (const [id, pending] of this.pending) {
      if (pending.socket !== socket) continue;
      this.pending.delete(id);
      clearTimeout(pending.timer);
      pending.resolve({ status: 503, body: JSON.stringify({ error: "Your computer just disconnected. Try again." }) });
    }
  }

  /// Pushes "<machineName> is waiting for you" to the iPhones the computer named. Only the computer's own
  /// connection gets here, and the text is fixed apart from its name, so it can't push anything else.
  private async notify(request: unknown): Promise<void> {
    const { machineName, pushTokens, expiresIn } = (request ?? {}) as { machineName?: unknown; pushTokens?: unknown; expiresIn?: unknown };
    if (typeof machineName !== "string" || !machineName.trim() || !Array.isArray(pushTokens)) return;
    const tokens = [...new Set(pushTokens.filter((token): token is string => typeof token === "string" && PUSH_TOKEN.test(token)))];
    if (tokens.length === 0) return;
    if (tokens.length > MAX_PUSH_TOKENS) {
      console.log(`A computer named ${tokens.length} iPhones; notifying the first ${MAX_PUSH_TOKENS}.`);
      tokens.length = MAX_PUSH_TOKENS;
    }

    const now = Date.now();
    this.notifiedAt = this.notifiedAt.filter((time) => now - time < 60_000);
    if (this.notifiedAt.length >= MAX_NOTIFICATIONS_PER_MINUTE) return;
    this.notifiedAt.push(now);

    // Within what each iPhone may get from all computers together.
    const allowed: string[] = [];
    await Promise.all(tokens.map(async (token) => {
      if (await recipientAllows(this.env, token)) allowed.push(token);
    }));
    if (allowed.length === 0) return;
    // A newer notification for this computer replaces the previous one.
    await sendNotification(this.env, allowed, machineName, this.ctx.id.toString(), notificationSeconds(expiresIn));
  }

  /// The computer's part of its iPhones' lock screen cards: passed on to each card, and to cards it no longer lists
  /// (that iPhone turned its card off or was removed) as gone. Only the computer's own connection gets here.
  private async updateCards(request: unknown): Promise<void> {
    const update = cardUpdate(request);
    if (!update) return;
    const now = Date.now();
    this.cardUpdatedAt = this.cardUpdatedAt.filter((time) => now - time < 60_000);
    if (this.cardUpdatedAt.length >= MAX_CARD_UPDATES_PER_MINUTE) return;
    this.cardUpdatedAt.push(now);

    const previous = await this.ctx.storage.get<string[]>("cards") ?? [];
    await this.ctx.storage.put("cards", update.cards);
    await Promise.all([
      this.sendToCards(update.cards, update.entry, update.quietCards),
      this.sendToCards(previous.filter((card) => !update.cards.includes(card)), undefined),
    ]);
  }

  /// `entry` null: the computer is offline; undefined: it left the card.
  private async sendToCards(cards: string[], entry: CardEntry | null | undefined, quietCards: string[] = []): Promise<void> {
    const machineId = await this.ctx.storage.get<string>("machineId");
    if (!machineId || cards.length === 0 || !enrollments(this.env).has(machineId)) return;
    await Promise.all(cards.map(async (card) => {
      try {
        await this.env.CARDS.get(this.env.CARDS.idFromName(card)).update(machineId, entry, quietCards.includes(card));
      } catch {
        console.log("Couldn't update a card.");
      }
    }));
  }

  /// The newest open connection (tagged with its connect time).
  private currentAgent(): WebSocket | undefined {
    let newest: WebSocket | undefined;
    let newestTime = -1;
    for (const socket of this.ctx.getWebSockets()) {
      if (socket.readyState !== WebSocket.OPEN) continue;
      const time = Number(this.ctx.getTags(socket)[0] ?? 0);
      if (time > newestTime) {
        newest = socket;
        newestTime = time;
      }
    }
    return newest;
  }
}

/// Whether the iPhone with this notification address may get one more alert: a notification, or a card lighting it up.
async function recipientAllows(env: Env, pushToken: string): Promise<boolean> {
  // Lowercase: APNs takes either, so one address mustn't get two allowances.
  return env.RECIPIENTS.get(env.RECIPIENTS.idFromName(await sha256(pushToken.toLowerCase()))).allow();
}

/// One iPhone's notification address, by its SHA-256: counts the notifications and card alerts sent to it in the last
/// hour, so all computers and cards together stay within MAX_NOTIFICATIONS_PER_IPHONE. Keeps nothing else, and nothing
/// older than an hour.
export class Recipient extends DurableObject<Env> {
  async allow(): Promise<boolean> {
    const now = Date.now();
    const sent = (await this.ctx.storage.get<number[]>("sent") ?? []).filter((time) => now - time < 3600_000);
    const lastMinute = sent.filter((time) => now - time < 60_000).length;
    const allowed = lastMinute < MAX_NOTIFICATIONS_PER_IPHONE.minute && sent.length < MAX_NOTIFICATIONS_PER_IPHONE.hour;
    if (allowed) sent.push(now);
    await this.ctx.storage.put("sent", sent);
    await this.ctx.storage.setAlarm(now + 3600_000);
    return allowed;
  }

  /// An hour after the last notification: forget the address.
  async alarm(): Promise<void> {
    await this.ctx.storage.deleteAll();
  }
}

// MARK: - Lock screen cards

/// What the iPhone's card shows for each computer. Keep in sync with iOS/Shared/LiveCard.swift.
type ComputerState = "locked" | "unlocked" | "offline" | "unknown";
const COMPUTER_STATES: ComputerState[] = ["locked", "unlocked", "offline", "unknown"];

interface CardComputer {
  id: string;
  name: string;
  /// What the iPhone saw when it last asked, for a computer that hasn't sent its part yet (or runs an older version).
  state: ComputerState;
}

/// A request waiting for approval; `until` in seconds since 1970.
interface CardWaiting {
  id: string;
  title: string;
  detail: string;
  until: number;
}

/// A computer's part of a card, from its last {"card": …} message.
export interface CardEntry {
  locked: boolean | null;
  approvals: CardWaiting[];
}

interface StoredEntry extends CardEntry {
  online: boolean;
  at: number;
}

/// What the iPhone registered: where to push and what to list.
interface CardSettings {
  computers: CardComputer[];
  /// Notifications are on: a new request makes the card light up the iPhone with a sound, or, when there's no card
  /// to do that, comes as a notification to `pushToken`. The computers leave this iPhone out of their own `notify`.
  alerts: boolean;
  pushToken?: string;
  /// Goes into the card's links, so the app can tell they came from its own card and not from a web page.
  key: string;
  /// Starts a new card (push-to-start).
  startToken?: string;
  /// Updates the running card.
  updateToken?: string;
  /// When the running card started, in seconds since 1970.
  startedAt?: number;
}

/// iOS ends a Live Activity after eight hours; after that only a new one shows.
const CARD_LIFETIME_SECONDS = 8 * 3600 - 300;
/// Starting a card lights up the iPhone, and Apple limits how often apps may, so not more often than this.
const MIN_START_INTERVAL_MS = 10 * 60_000;
const MAX_CARD_COMPUTERS = 8;
/// The longest a request waits: "until answered" (ApprovalWait in Core/Sources/AppCore/Protocol.swift).
const MAX_APPROVAL_WAIT_SECONDS = 24 * 60 * 60;
const MAX_CARD_REQUESTS = 3;
const MAX_REGISTRATIONS_PER_MINUTE = 20;
/// A card its iPhone hasn't registered for this long is forgotten, as when the app was deleted without turning it
/// off. The app registers it again at least every six hours while it runs (also when iOS wakes it for a new card).
const CARD_RETENTION_MS = 90 * 24 * 3600_000;
const LIVE_ACTIVITY_TOKEN = /^[0-9A-Fa-f]{32,1024}$/;
const CARD_KEY = /^[A-Za-z0-9_-]{16,64}$/;

type CardRegistration = Omit<CardSettings, "startToken" | "updateToken"> & {
  startToken?: string | null;
  updateToken?: string | null;
};

/// 先在入口验证卡片密钥和整份机器列表，避免为无权登记的请求创建对象。
async function registerCard(request: Request, env: Env, cardId: string): Promise<Response> {
  if (request.method !== "POST") return json(405, { error: "Use POST." });
  const allowed = enrollments(env);
  if (!allowed.size) return forbidden();
  const text = await readText(request, MAX_BODY);
  if (text === undefined) return json(413, { error: "Request too large." });
  let body: Record<string, unknown>;
  try {
    body = JSON.parse(text) ?? {};
  } catch {
    return json(400, { error: "Bad request." });
  }
  if (typeof body.secret !== "string" || body.secret.length < 16 || body.secret.length > 256 ||
      !timingSafeEqual(await sha256(body.secret), cardId)) return forbidden();

  const card = () => env.CARDS.get(env.CARDS.idFromName(cardId));
  if (body.on === false) return card().register(null);
  if (typeof body.key !== "string" || !CARD_KEY.test(body.key) || !Array.isArray(body.computers) ||
      !body.computers.length || body.computers.length > MAX_CARD_COMPUTERS) {
    return json(400, { error: "Bad request." });
  }
  const computers: CardComputer[] = [];
  for (const computer of body.computers) {
    const { id, name, state } = computer ?? {};
    if (typeof id !== "string" || !allowed.has(id)) return forbidden();
    if (typeof name !== "string" || !name.trim()) return json(400, { error: "Bad request." });
    computers.push({ id, name: clip(name.trim(), 60), state: COMPUTER_STATES.includes(state) ? state : "unknown" });
  }
  // 省略令牌则保留旧值，显式传空值则清除。
  function token(value: unknown): string | null | undefined {
    if (value === undefined) return undefined;
    return typeof value === "string" && LIVE_ACTIVITY_TOKEN.test(value) ? value : null;
  }
  return card().register({
    computers, key: body.key, alerts: body.alerts === true,
    pushToken: typeof body.pushToken === "string" && PUSH_TOKEN.test(body.pushToken) ? body.pushToken : undefined,
    startToken: token(body.startToken), updateToken: token(body.updateToken),
    startedAt: typeof body.startedAt === "number" && Number.isFinite(body.startedAt) ? body.startedAt : undefined,
  });
}

export class Card extends DurableObject<Env> {
  private registeredAt: number[] = [];

  async register(registration: CardRegistration | null): Promise<Response> {
    const now = Date.now();
    this.registeredAt = this.registeredAt.filter((time) => now - time < 60_000);
    if (this.registeredAt.length >= MAX_REGISTRATIONS_PER_MINUTE) return json(429, { error: "Too many requests. Try again." });
    this.registeredAt.push(now);
    const previous = await this.ctx.storage.get<CardSettings>("settings");
    if (!registration) {
      if (previous?.updateToken) await this.pushCard(previous.updateToken, previous, "end");
      await this.ctx.storage.deleteAlarm();
      await this.ctx.storage.deleteAll();
      return json(200, { ok: true });
    }
    const { computers, startToken, updateToken } = registration;
    const settings: CardSettings = {
      ...registration,
      startToken: startToken === undefined ? previous?.startToken : startToken ?? undefined,
      updateToken: updateToken === undefined ? previous?.updateToken : updateToken ?? undefined,
      startedAt: previous?.startedAt,
    };
    if (settings.updateToken !== previous?.updateToken) {
      const startedAt = Math.min(registration.startedAt ?? now / 1000, now / 1000);
      settings.startedAt = settings.updateToken ? Math.floor(startedAt) : undefined;
    }
    await this.ctx.storage.put("settings", settings);
    await this.ctx.storage.put("registeredAt", now);
    await this.alarmBy(now + CARD_RETENTION_MS);

    // Computers the iPhone no longer lists leave the card.
    const entries = await this.entries();
    const listed = new Set(computers.map((computer) => computer.id));
    for (const id of Object.keys(entries)) if (!listed.has(id)) delete entries[id];
    await this.ctx.storage.put("entries", entries);
    // Something changed while the card had nowhere to go (it was just starting): push it now.
    if (settings.updateToken && settings.updateToken !== previous?.updateToken && await this.ctx.storage.get<boolean>("dirty")) {
      await this.schedulePush();
    }
    return json(200, { ok: true });
  }

  /// A computer's part, from its Machine. null: it went offline; undefined: it left the card. Only computers the
  /// iPhone lists count: after the card is turned off (nothing registered) nothing is kept, and others can't push it.
  async update(machineId: string, entry: CardEntry | null | undefined, quiet = false): Promise<void> {
    if (!enrollments(this.env).has(machineId)) return;
    const settings = await this.ctx.storage.get<CardSettings>("settings");
    if (!settings?.computers.some((computer) => computer.id === machineId)) return;
    const entries = await this.entries();
    const before = entries[machineId];
    const now = Math.floor(Date.now() / 1000);
    if (entry === undefined) {
      delete entries[machineId];
    } else if (entry === null) {
      if (!before) return;
      entries[machineId] = { ...before, online: false, approvals: [], at: now };
    } else {
      entries[machineId] = { ...entry, online: true, at: now };
    }
    if (sameEntry(before, entries[machineId])) return;
    await this.ctx.storage.put("entries", entries);

    // Worth lighting up the iPhone for (and starting a new card): a computer that's now locked, or a new request.
    const newlyLocked = entry?.locked === true && (!before || !before.online || before.locked !== true);
    const newRequest = entry?.approvals.some((waiting) => !before?.approvals.some((old) => old.id === waiting.id)) ?? false;
    // 已在本地提醒的请求只同步内容。启动新卡片也会弹出提醒。
    if (newRequest ? !quiet : newlyLocked) {
      await this.ctx.storage.put("news", newRequest ? { machineId, reason: "request" } : { machineId, reason: "locked" });
    }
    await this.schedulePush();
  }

  /// Pushes after a short wait, so changes that come together go out as one, at most one push a second.
  private async schedulePush(): Promise<void> {
    await this.ctx.storage.put("pushWanted", true);
    const last = await this.ctx.storage.get<number>("pushedAt") ?? 0;
    await this.alarmBy(Math.max(Date.now() + 300, last + 1000));
  }

  private async alarmBy(time: number): Promise<void> {
    const current = await this.ctx.storage.getAlarm();
    if (current === null || current > time) await this.ctx.storage.setAlarm(time);
  }

  /// Pushes what's wanted, and drops requests once they expire, so their commands aren't kept any longer.
  async alarm(): Promise<void> {
    const settings = await this.ctx.storage.get<CardSettings>("settings");
    // Turned off, or not registered for too long (cards registered before the relay kept the date count from now).
    const registeredAt = await this.ctx.storage.get<number>("registeredAt") ?? Date.now();
    if (!settings || Date.now() - registeredAt >= CARD_RETENTION_MS) return this.ctx.storage.deleteAll();
    await this.ctx.storage.put("registeredAt", registeredAt);
    const entries = await this.entries();
    const now = Math.floor(Date.now() / 1000);
    let expired = false;
    for (const entry of Object.values(entries)) {
      const left = entry.approvals.filter((waiting) => waiting.until > now);
      expired ||= left.length !== entry.approvals.length;
      entry.approvals = left;
    }
    if (expired) await this.ctx.storage.put("entries", entries);
    const wanted = expired || (await this.ctx.storage.get<boolean>("pushWanted") ?? false);
    await this.ctx.storage.delete("pushWanted");
    if (wanted && settings.computers.length > 0) await this.push(settings);
    // Turned off while it pushed: nothing left to keep.
    if (!await this.ctx.storage.get<CardSettings>("settings")) return;
    const next = Math.min(...Object.values(entries).flatMap((entry) => entry.approvals.map((waiting) => waiting.until)));
    if (Number.isFinite(next)) await this.alarmBy(next * 1000 + 500);
    await this.alarmBy(registeredAt + CARD_RETENTION_MS);
  }

  private async push(settings: CardSettings): Promise<void> {
    const now = Date.now();
    await this.ctx.storage.put("pushedAt", now);
    const news = await this.ctx.storage.get<{ machineId: string; reason: "locked" | "request" }>("news");
    await this.ctx.storage.delete("news");
    const allowed = enrollments(this.env);
    if (!settings.computers.some(({ id }) => allowed.has(id)) || (news && !allowed.has(news.machineId))) return;
    const name = settings.computers.find((computer) => computer.id === news?.machineId)?.name ?? "Your computer";
    // A new request alerts you, with notifications on: through the card when there is one, else as a notification.
    // Either counts toward what the iPhone may get from all computers together.
    const alerts = news?.reason === "request" && settings.alerts && settings.pushToken !== undefined &&
      await recipientAllows(this.env, settings.pushToken);
    const waiting = { title: `${name} is waiting for you`, body: "Approve it on the card.", sound: alerts };

    const running = settings.updateToken && settings.startedAt && now / 1000 - settings.startedAt < CARD_LIFETIME_SECONDS;
    if (running) {
      const result = await this.pushCard(settings.updateToken!, settings, "update", alerts ? waiting : undefined);
      // Turned off while the push was on its way: everything is gone, and stays gone.
      const current = await this.ctx.storage.get<CardSettings>("settings");
      if (!current) return;
      if (result.gone && current.updateToken === settings.updateToken) {
        // The card ended (swiped away, or iOS ended it): start a new one with the next change worth it.
        await this.ctx.storage.put("settings", { ...current, updateToken: undefined, startedAt: undefined });
      }
      if (alerts && !result.ok) await this.notifyInstead(current, name, news!.machineId);
      await this.ctx.storage.put("dirty", !result.ok);
      return;
    }
    const startedAt = await this.ctx.storage.get<number>("startedCardAt") ?? 0;
    if (news && settings.startToken && now - startedAt >= MIN_START_INTERVAL_MS) {
      const alert = news.reason === "request" ? waiting : { title: `${name} is locked`, body: "Unlock it from the card.", sound: false };
      const result = await this.pushCard(settings.startToken, settings, "start", alert);
      const current = await this.ctx.storage.get<CardSettings>("settings");
      if (!current) return;
      if (result.ok) {
        await this.ctx.storage.put("startedCardAt", now);
        // The iPhone sends the new card's update token; until then changes wait (see fetch).
        await this.ctx.storage.put("settings", { ...current, updateToken: undefined, startedAt: Math.floor(now / 1000) });
        await this.ctx.storage.put("dirty", false);
        return;
      }
    }
    if (alerts) await this.notifyInstead(settings, name, news!.machineId);
    await this.ctx.storage.put("dirty", true);
  }

  /// The notification a computer would have sent, for a new request when the card can't alert you itself (already
  /// counted for the iPhone, as `alerts`).
  private async notifyInstead(settings: CardSettings, machineName: string, machineId: string): Promise<void> {
    if (!settings.pushToken) return;
    const until = Math.max(0, ...((await this.entries())[machineId]?.approvals ?? []).map((waiting) => waiting.until));
    await sendNotification(this.env, [settings.pushToken], machineName, this.ctx.id.toString(),
      notificationSeconds(until - Math.floor(Date.now() / 1000)));
  }

  private async entries(): Promise<Record<string, StoredEntry>> {
    return await this.ctx.storage.get<Record<string, StoredEntry>>("entries") ?? {};
  }

  /// The card as the iPhone's LiveCardAttributes.ContentState decodes it.
  private async contentState(settings: CardSettings): Promise<object> {
    const entries = await this.entries();
    const now = Math.floor(Date.now() / 1000);
    const allowed = enrollments(this.env);
    const computers = settings.computers.filter(({ id }) => allowed.has(id))
      .map(({ id, name, state }) => ({ id, name, state: entries[id] ? entryState(entries[id]) : state }));
    const requests = computers.flatMap(({ id }) => (entries[id]?.online ? entries[id].approvals : [])
      .filter((waiting) => waiting.until > now)
      .map((waiting) => ({ computer: id, id: waiting.id, title: clip(waiting.title, 120), detail: clip(waiting.detail, 80), until: waiting.until })))
      .slice(0, MAX_CARD_REQUESTS);
    return { computers, requests, key: settings.key };
  }

  /// `alert` lights up the iPhone and shows the card (with a sound if it says so); a start always needs one.
  private async pushCard(token: string, settings: CardSettings, event: "start" | "update" | "end",
                         alert?: { title: string; body: string; sound: boolean }): Promise<{ ok: boolean; gone?: boolean }> {
    const config = apnsConfig(this.env);
    if (!config) return { ok: false };
    const now = Math.floor(Date.now() / 1000);
    const aps: Record<string, unknown> = { timestamp: now, event, "content-state": await this.contentState(settings) };
    if (event === "start") {
      aps["attributes-type"] = "LiveCardAttributes";
      aps.attributes = {};
    }
    if (alert) {
      aps.alert = { title: alert.title, body: alert.body };
      if (alert.sound) aps.sound = "default";
    }
    if (event === "end") aps["dismissal-date"] = now;
    try {
      return await push(config.host, token, JSON.stringify({ aps }), {
        authorization: `bearer ${await providerToken(config.key, config.keyId, config.teamId)}`,
        "apns-topic": `${config.topic}.push-type.liveactivity`,
        "apns-push-type": "liveactivity",
        "apns-priority": "10",
        "apns-expiration": String(now + 3600),
      });
    } catch {
      console.log("Couldn't update a card.");
      return { ok: false };
    }
  }
}

function entryState(entry: StoredEntry): ComputerState {
  if (!entry.online) return "offline";
  if (entry.locked === null) return "unknown";
  return entry.locked ? "locked" : "unlocked";
}

/// Whether two parts of a card show the same, allowing a deadline to move a little: the computer counts seconds left.
function sameEntry(a: StoredEntry | undefined, b: StoredEntry | undefined): boolean {
  if (!a || !b) return a === b;
  return a.online === b.online && a.locked === b.locked && a.approvals.length === b.approvals.length &&
    a.approvals.every((waiting, i) => {
      const other = b.approvals[i];
      return waiting.id === other.id && waiting.title === other.title && waiting.detail === other.detail &&
        Math.abs(waiting.until - other.until) <= 2;
    });
}

/// Checks a computer's {"card": …} message.
function cardUpdate(request: unknown): { cards: string[]; quietCards: string[]; entry: CardEntry } | undefined {
  if (!request || typeof request !== "object" || !("cards" in request)) return undefined;
  const { cards } = request;
  const locked = "locked" in request ? request.locked : undefined;
  const approvals = "approvals" in request ? request.approvals : undefined;
  const quiet = "quietCards" in request ? request.quietCards : undefined;
  if (!Array.isArray(cards)) return undefined;
  const ids = [...new Set(cards.filter((card): card is string => typeof card === "string" && CARD_ID.test(card)))].slice(0, MAX_PUSH_TOKENS);
  const now = Math.floor(Date.now() / 1000);
  const waiting = (Array.isArray(approvals) ? approvals : []).flatMap((value): CardWaiting[] => {
    const { id, title, detail, expiresIn } = (value ?? {}) as { id?: unknown; title?: unknown; detail?: unknown; expiresIn?: unknown };
    if (typeof id !== "string" || !id || id.length > 100 || typeof title !== "string" || typeof detail !== "string" ||
        typeof expiresIn !== "number" || !Number.isFinite(expiresIn)) return [];
    return [{ id, title: clip(title, 300), detail: clip(detail, 300), until: now + Math.min(Math.max(Math.round(expiresIn), 0), MAX_APPROVAL_WAIT_SECONDS) }];
  }).slice(0, 5);
  const quietCards = Array.isArray(quiet) ? ids.filter((id) => quiet.includes(id)) : [];
  return { cards: ids, quietCards, entry: { locked: typeof locked === "boolean" ? locked : null, approvals: waiting } };
}

/// How long Apple may keep trying to deliver a notification: as long as the request waits, within limits.
function notificationSeconds(expiresIn: unknown): number {
  if (typeof expiresIn !== "number" || !Number.isFinite(expiresIn) || expiresIn <= 0) return DEFAULT_NOTIFICATION_SECONDS;
  return Math.min(Math.max(Math.round(expiresIn), 60), MAX_APPROVAL_WAIT_SECONDS);
}

/// The free limits as the app reads them: a whole number of at least 0 each, or null for no limit.
function freeLimits(limits: Env["FREE_LIMITS"]): { computers: number | null; perDay: number | null } {
  const count = (value: unknown) => typeof value === "number" && Number.isInteger(value) && value >= 0 ? value : null;
  return { computers: count(limits?.computers), perDay: count(limits?.perDay) };
}

/// At most `limit` characters, counting emoji and other non-BMP characters as one.
function clip(text: string, limit: number): string {
  const characters = Array.from(text);
  return characters.length <= limit ? text : characters.slice(0, limit - 1).join("") + "…";
}

/// Pushes "<machineName> is waiting for you" to `tokens`. A newer one with the same `collapseId` (64 hex digits, APNs'
/// limit) replaces the previous one.
async function sendNotification(env: Env, tokens: string[], machineName: string, collapseId: string,
                                expiresIn = DEFAULT_NOTIFICATION_SECONDS): Promise<void> {
  const config = apnsConfig(env);
  if (!config) return;
  const name = Array.from(machineName.trim()).slice(0, 100).join("");
  const payload = JSON.stringify({
    aps: {
      alert: { title: `${name} is waiting for you`, body: `Tap to approve or deny with ${APP_NAME}.` },
      sound: "default",
      "interruption-level": "time-sensitive",
    },
  });
  const now = Math.floor(Date.now() / 1000);
  try {
    const authorization = `bearer ${await providerToken(config.key, config.keyId, config.teamId)}`;
    await Promise.all(tokens.map((token) => push(config.host, token, payload, {
      authorization,
      "apns-topic": config.topic,
      "apns-push-type": "alert",
      "apns-priority": "10",
      // Until the request stops waiting; a later notification would point at nothing.
      "apns-expiration": String(now + expiresIn),
      "apns-collapse-id": collapseId,
    })));
  } catch {
    console.log("Couldn't send a notification.");
  }
}

const APNS_HOSTS = {
  sandbox: "https://api.sandbox.push.apple.com",
  production: "https://api.push.apple.com",
};

function apnsConfig(env: Env) {
  const { APNS_ENVIRONMENT: environment, APNS_KEY: key, APNS_KEY_ID: keyId, APNS_TEAM_ID: teamId, APNS_TOPIC: topic } = env;
  if ((environment !== "sandbox" && environment !== "production") || !key || !keyId || !teamId || !topic ||
      !/^[A-Z0-9]{10}$/.test(keyId) || !/^[A-Z0-9]{10}$/.test(teamId) || !/^[a-zA-Z0-9.-]+$/.test(topic)) return;
  return { environment, host: APNS_HOSTS[environment], key, keyId, teamId, topic };
}

/// 只验证本地配置和签名能力，健康检查不联系 Apple。
async function health(env: Env): Promise<Response> {
  const config = apnsConfig(env);
  if (!config || !enrollments(env).size) return json(503, { ok: false });
  try {
    await providerToken(config.key, config.keyId, config.teamId);
    return json(200, { ok: true, environment: config.environment });
  } catch {
    return json(503, { ok: false });
  }
}

/// 令牌只发送到指定环境。即使被拒绝，也不向另一环境重试。
async function push(host: string, token: string, payload: string, headers: Record<string, string>): Promise<{ ok: boolean; gone?: boolean }> {
  const response = await fetch(`${host}/3/device/${token}`, { method: "POST", headers, body: payload, redirect: "manual" });
  if (response.ok) return { ok: true };
  const reason = await response.json<{ reason?: string }>().then((body) => body?.reason, () => undefined);
  console.log(`APNs refused a push: ${response.status}`);
  return { ok: false, gone: response.status === 410 || reason === "BadDeviceToken" || reason === "Unregistered" || reason === "ExpiredToken" };
}

/// APNs takes a JWT signed with the APNs key, renewed between 20 and 60 minutes after it was made.
let cachedProviderToken: { value: string; madeAt: number; identity: string } | undefined;

async function providerToken(pem: string, keyId: string, teamId: string): Promise<string> {
  const now = Math.floor(Date.now() / 1000);
  // Worker 实例在更新绑定后可能被复用，旧签名不能证明当前密钥有效。
  const identity = await sha256(`${teamId}:${keyId}:${pem}`);
  if (cachedProviderToken?.identity === identity && now - cachedProviderToken.madeAt < 45 * 60) return cachedProviderToken.value;
  const der = Uint8Array.from(atob(pem.replace(/-----[^-]+-----|\s/g, "")), (c) => c.charCodeAt(0));
  const key = await crypto.subtle.importKey("pkcs8", der, { name: "ECDSA", namedCurve: "P-256" }, false, ["sign"]);
  const encode = (value: object) => base64URL(new TextEncoder().encode(JSON.stringify(value)));
  const unsigned = `${encode({ alg: "ES256", kid: keyId })}.${encode({ iss: teamId, iat: now })}`;
  const signature = await crypto.subtle.sign({ name: "ECDSA", hash: "SHA-256" }, key, new TextEncoder().encode(unsigned));
  cachedProviderToken = { value: `${unsigned}.${base64URL(new Uint8Array(signature))}`, madeAt: now, identity };
  return cachedProviderToken.value;
}

function base64URL(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

/// The body as text, reading no more than `limit` bytes; undefined if it's larger.
async function readText(request: Request, limit: number): Promise<string | undefined> {
  if (Number(request.headers.get("Content-Length") ?? 0) > limit) return undefined;
  if (!request.body) return "";
  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > limit) {
      await reader.cancel();
      return undefined;
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    bytes.set(chunk, offset);
    offset += chunk.byteLength;
  }
  return new TextDecoder().decode(bytes);
}

function json(status: number, value: unknown): Response {
  return new Response(JSON.stringify(value), {
    status,
    headers: { "Content-Type": "application/json", "Cache-Control": "no-store" },
  });
}

async function sha256(text: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((byte) => byte.toString(16).padStart(2, "0")).join("");
}

function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let difference = 0;
  for (let i = 0; i < a.length; i++) difference |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return difference === 0;
}
