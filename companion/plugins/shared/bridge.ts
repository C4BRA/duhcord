// Bridge client shared by the Vencord, Replugged and BetterDiscord plugins (spec/BRIDGE.md).
//
// The plugin is a ciphertext pipe: it reports private messages (last line starts with `dhc3:`)
// to the companion and posts what the companion asks it to post. It has no key, does no crypto
// and never sees plaintext, so nothing here is secret (the pairing token only keeps other local
// apps off the bridge).

export type Host = "vencord" | "vesktop" | "replugged" | "betterdiscord" | "dorion";
export type State = "off" | "request" | "waiting" | "unconfirmed" | "ready" | "outdated" | "locked";
/** Which side to update when the bridge versions differ (spec/BRIDGE.md "Versions"). */
export type Outdated = "plugin" | "companion";

export interface WireAttachment {
  id: string;
  filename: string;
  size: number;
  url: string;
}

export interface WireMessage {
  id: string;
  authorId: string;
  content: string;
  editedAt: string | null;
  attachments: WireAttachment[];
}

export interface Person {
  id: string;
  username: string;
  globalName?: string | null;
  avatarUrl?: string | null;
}

export interface Dm {
  channelId: string;
  peer: Person;
  me: Person;
}

export type ChannelContextKind = "dm" | "group_dm" | "guild_text" | "thread";

export interface ChannelContext {
  channelId: string;
  kind: ChannelContextKind;
  guildId?: string | null;
  ownerId?: string | null;
  parentId?: string | null;
  isAdmin?: boolean;
  isServerOwner?: boolean;
  isRoleRestricted?: boolean;
  rateLimitPerUser?: number;
}

export interface Status {
  channelId: string;
  state: State;
  verified: boolean;
  newKey: boolean;
  peerClass: "duhcord" | "companion" | null;
}

export interface History {
  /** Every message of the page (the bridge filters), any order. */
  messages: WireMessage[];
  /** No older messages exist. */
  exhausted: boolean;
}

/** Minimal WebSocket surface, so tests and other transports can stand in. */
export interface SocketLike {
  readonly readyState: number;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  onopen: ((event: unknown) => void) | null;
  onclose: ((event: unknown) => void) | null;
  onerror: ((event: unknown) => void) | null;
  onmessage: ((event: { data: unknown }) => void) | null;
}

/** What each mod provides. Everything Discord-specific lives behind this. */
export interface Adapter {
  host: Host;
  pluginVersion: string;
  /** Ports to try, in order. Mods with file access read `bridge.json` first. */
  ports(): Promise<number[]> | number[];
  openSocket(url: string): SocketLike;
  loadToken(userId: string): Promise<string | null> | string | null;
  saveToken(userId: string, token: string | null): Promise<void> | void;
  /** Posts `content` verbatim in the channel and resolves with the new message ID. */
  sendMessage(channelId: string, content: string): Promise<string>;
  editMessage(channelId: string, messageId: string, content: string): Promise<void>;
  deleteMessage(channelId: string, messageId: string): Promise<void>;
  /** Returns false when `messageId` is known locally to be a non-private message (blocks edit/delete). */
  canModifyMessage?(channelId: string, messageId: string): boolean;
  /** Messages before `before` (or the newest when null), oldest → newest. */
  loadHistory(channelId: string, before: string | null): Promise<History>;
  /** Re-reports the open DM after (re)connecting. */
  onReady?(): void;
  onPairing?(code: string | null): void;
  onStatus?(status: Status): void;
  onConnection?(connected: boolean): void;
  /** The plugin and companion speak different bridge versions; nothing works until that side is updated. */
  onOutdated?(side: Outdated): void;
  log?(...args: unknown[]): void;
}

export const PROTOCOL_VERSION = 3;
export const DEFAULT_PORTS = [47823, 47824, 47825, 47826, 47827];
const NOTICE = "-# encrypted messaging by C4BRA/duhcord 🤫";
const PREFIX = "dhc3:";
const V4_PREFIX_DENSE = "dhc4:";
const V4_PREFIX_ASCII85 = "dhc4a:";
const V4_PREFIX_ATTACH = "dhc4f:";
const DENSE_TEXT = /^[\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uC03F]+[\uC040-\uC0BF]?$/;
const ASCII85_SAFE = /^[0-9A-Za-z!"#$%&'()+,\-./;=?@\[\]^{}]+$/;
const B64URL_SHA256 = /^[A-Za-z0-9_-]{43}$/;
const MIN_DENSE_SCALARS = 22; // smallest valid v3 frame is a 40-byte handshake = 22 DenseText scalars
const SNOWFLAKE = /^\d{1,20}$/;
const OPEN = 1;
const ED25519_SPKI_PREFIX = Uint8Array.from([0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x03, 0x21, 0x00]);

interface StoredPairing {
  token: string;
  companionKey: string;
}

export function encodeBase64Url(bytes: Uint8Array): string {
  let binary = "";
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function decodeBase64Url(text: string): Uint8Array<ArrayBuffer> | null {
  if (!/^[A-Za-z0-9_-]+$/.test(text)) return null;
  const padded = text.replace(/-/g, "+").replace(/_/g, "/") + "=".repeat((4 - (text.length % 4)) % 4);
  try {
    const binary = atob(padded);
    const out = new Uint8Array(new ArrayBuffer(binary.length));
    for (let i = 0; i < binary.length; i += 1) out[i] = binary.charCodeAt(i);
    return out;
  } catch {
    return null;
  }
}

/** Exact transcript signed by the companion's Ed25519 bridge-identity key (spec/BRIDGE.md). */
export function bridgeAuthTranscript(
  port: number,
  userId: string,
  host: string,
  clientNonce: Uint8Array,
  serverNonce: Uint8Array,
): Uint8Array<ArrayBuffer> {
  const enc = new TextEncoder();
  const prefix = enc.encode("duhcord-bridge-v3\0");
  const portBytes = new Uint8Array([(port >> 8) & 0xff, port & 0xff]);
  const userBytes = enc.encode(userId);
  const hostBytes = enc.encode(host);
  const zero = new Uint8Array([0]);
  const total = prefix.length + 2 + userBytes.length + 1 + hostBytes.length + 1 + clientNonce.length + 1 + serverNonce.length;
  const out = new Uint8Array(new ArrayBuffer(total));
  let offset = 0;
  for (const part of [prefix, portBytes, userBytes, zero, hostBytes, zero, clientNonce, zero, serverNonce]) {
    out.set(part, offset);
    offset += part.length;
  }
  return out;
}

export async function verifyCompanionChallenge(
  companionKeyB64: string,
  sigB64: string,
  transcript: Uint8Array<ArrayBuffer>,
): Promise<boolean> {
  const pub = decodeBase64Url(companionKeyB64);
  const sig = decodeBase64Url(sigB64);
  if (!pub || pub.length !== 32 || !sig || sig.length !== 64) return false;
  const subtle = globalThis.crypto?.subtle;
  if (!subtle) return false;
  const spki = new Uint8Array(new ArrayBuffer(ED25519_SPKI_PREFIX.length + pub.length));
  spki.set(ED25519_SPKI_PREFIX);
  spki.set(pub, ED25519_SPKI_PREFIX.length);
  try {
    const key = await subtle.importKey("spki", spki, { name: "Ed25519" }, false, ["verify"]);
    return await subtle.verify({ name: "Ed25519" }, key, sig, transcript);
  } catch {
    return false;
  }
}

export function parseStoredPairing(raw: string | null): StoredPairing | null {
  if (!raw || !raw.startsWith("{")) return null;
  try {
    const parsed = JSON.parse(raw);
    if (
      parsed &&
      typeof parsed.token === "string" &&
      parsed.token.length > 0 &&
      typeof parsed.companionKey === "string" &&
      decodeBase64Url(parsed.companionKey)?.length === 32
    ) {
      return { token: parsed.token, companionKey: parsed.companionKey };
    }
    return null;
  } catch {
    return null;
  }
}

export function serializeStoredPairing(pairing: StoredPairing): string {
  return JSON.stringify({ token: pairing.token, companionKey: pairing.companionKey });
}

/** True when content is a valid Protocol v4 carrier (`dhc4:`, `dhc4a:`, `dhc4f:`). */
export function isV4Carrier(content: unknown): content is string {
  if (typeof content !== "string" || content.length > 2000 || content.includes("\r") || content.includes("\n")) {
    return false;
  }
  if (content.startsWith(V4_PREFIX_DENSE)) {
    const body = content.slice(V4_PREFIX_DENSE.length);
    return body.length > 0 && DENSE_TEXT.test(body);
  }
  if (content.startsWith(V4_PREFIX_ASCII85)) {
    const body = content.slice(V4_PREFIX_ASCII85.length);
    return body.length >= 2 && body.length % 5 !== 1 && ASCII85_SAFE.test(body);
  }
  if (content.startsWith(V4_PREFIX_ATTACH)) {
    return B64URL_SHA256.test(content.slice(V4_PREFIX_ATTACH.length));
  }
  return false;
}

/** True when Duhcord would read this content as a private frame (v4 or v3). */
export function isPrivateContent(content: unknown): content is string {
  if (isV4Carrier(content)) return true;
  if (typeof content !== "string" || content.length > 2000 || content.includes("\r")) return false;
  const lastLine = content.slice(content.lastIndexOf("\n") + 1);
  if (!lastLine.startsWith(PREFIX)) return false;
  const payload = lastLine.slice(PREFIX.length);
  return payload.length > 0 && DENSE_TEXT.test(payload);
}

/** Strict outbound guard for send/edit: allows canonical v4 frames or exact v3 NOTICE+\ndhc3: / dhc3: frames. */
export function isStrictPrivateFrame(content: unknown): content is string {
  if (isV4Carrier(content)) return true;
  if (typeof content !== "string" || content.length > 2000 || content.includes("\r")) return false;
  const withNotice = `${NOTICE}\n${PREFIX}`;
  let payload: string;
  if (content.startsWith(withNotice)) {
    payload = content.slice(withNotice.length);
  } else if (content.startsWith(PREFIX)) {
    payload = content.slice(PREFIX.length);
  } else {
    return false;
  }
  if (payload.includes("\n")) return false;
  return payload.length >= MIN_DENSE_SCALARS && DENSE_TEXT.test(payload);
}

export function isSnowflake(value: unknown): value is string {
  return typeof value === "string" && SNOWFLAKE.test(value);
}

export function onlyPrivate(messages: WireMessage[]): WireMessage[] {
  return messages.filter((message) => isPrivateContent(message.content));
}

export class DuhcordBridge {
  private socket: SocketLike | null = null;
  private ready = false;
  private stopped = true;
  private userId: string | null = null;
  private retry = 0;
  private connectGen = 0;
  private activePort: number | null = null;
  private clientNonce: Uint8Array | null = null;
  private verifiedCompanionKey: string | null = null;
  private awaitingChallenge = false;
  private awaitingPairing = false;
  private retryTimer: ReturnType<typeof setTimeout> | null = null;
  private readonly statuses = new Map<string, Status>();
  private readonly dms = new Map<string, Dm>();
  private readonly channels = new Map<string, ChannelContext>();

  private readonly adapter: Adapter;

  constructor(adapter: Adapter) {
    this.adapter = adapter;
  }

  get isReady(): boolean {
    return this.ready;
  }

  status(channelId: string): Status | undefined {
    return this.statuses.get(channelId);
  }

  /** Starts (or restarts) for the logged-in Discord user. */
  start(userId: string): void {
    if (!isSnowflake(userId)) return;
    if (!this.stopped && this.userId === userId) return;
    this.stop();
    this.userId = userId;
    this.stopped = false;
    this.retry = 0;
    void this.connect();
  }

  stop(): void {
    const wasRunning = !this.stopped;
    this.stopped = true;
    this.connectGen += 1;
    if (this.retryTimer) clearTimeout(this.retryTimer);
    this.retryTimer = null;
    this.ready = false;
    this.activePort = null;
    this.clientNonce = null;
    this.verifiedCompanionKey = null;
    this.awaitingChallenge = false;
    this.awaitingPairing = false;
    this.statuses.clear();
    this.dms.clear();
    this.channels.clear();
    const socket = this.socket;
    this.socket = null;
    if (socket) {
      socket.onclose = socket.onerror = socket.onmessage = socket.onopen = null;
      try {
        socket.close(1000, "plugin stopped");
      } catch {
        /* already closed */
      }
    }
    if (wasRunning) {
      this.adapter.onPairing?.(null);
      this.adapter.onConnection?.(false);
    }
  }

  /** Reports a 1:1 DM. Group DMs must never be passed here. */
  reportDm(dm: Dm): void {
    if (!isSnowflake(dm.channelId) || !isSnowflake(dm.peer.id) || !isSnowflake(dm.me.id)) return;
    this.dms.set(dm.channelId, dm);
    this.send({
      t: "dm",
      channelId: dm.channelId,
      peer: {
        id: dm.peer.id,
        username: dm.peer.username,
        globalName: dm.peer.globalName ?? null,
        avatarUrl: dm.peer.avatarUrl ?? null,
      },
      me: { id: dm.me.id, username: dm.me.username },
    });
  }

  /** Reports a generalized channel context (DM, Group DM, Server Channel, Thread) for Protocol v4 Tiers 1-4. */
  reportChannel(ctx: ChannelContext): void {
    if (!isSnowflake(ctx.channelId)) return;
    this.channels.set(ctx.channelId, ctx);
    this.send({
      t: "channel",
      channelId: ctx.channelId,
      kind: ctx.kind,
      guildId: ctx.guildId ?? null,
      ownerId: ctx.ownerId ?? null,
      parentId: ctx.parentId ?? null,
      isAdmin: Boolean(ctx.isAdmin),
      isServerOwner: Boolean(ctx.isServerOwner),
      isRoleRestricted: Boolean(ctx.isRoleRestricted),
      rateLimitPerUser: ctx.rateLimitPerUser ?? 0,
    });
  }

  reportMessages(channelId: string, messages: WireMessage[], before: string | null, exhausted: boolean): void {
    if (!this.dms.has(channelId) && !this.channels.has(channelId)) return;
    const relevant = onlyPrivate(messages).sort((a, b) => compareSnowflakes(a.id, b.id));
    if (relevant.length === 0 && before === null && !exhausted) return;
    this.send({ t: "messages", channelId, messages: relevant, before, exhausted });
  }

  reportDeleted(channelId: string, ids: string[]): void {
    if ((!this.dms.has(channelId) && !this.channels.has(channelId)) || ids.length === 0) return;
    this.send({ t: "deleted", channelId, ids: ids.filter(isSnowflake) });
  }

  /** The user clicked the plugin's Private button: the companion brings that chat forward. */
  open(channelId: string): void {
    if (isSnowflake(channelId) && (this.dms.has(channelId) || this.channels.has(channelId))) {
      this.send({ t: "open", channelId });
    }
  }

  private send(frame: Record<string, unknown>): boolean {
    if (!this.ready || !this.socket || this.socket.readyState !== OPEN) return false;
    try {
      this.socket.send(JSON.stringify(frame));
      return true;
    } catch {
      return false;
    }
  }

  private raw(socket: SocketLike, frame: Record<string, unknown>): boolean {
    if (this.socket !== socket || socket.readyState !== OPEN) return false;
    try {
      socket.send(JSON.stringify(frame));
      return true;
    } catch {
      return false;
    }
  }

  private async connect(): Promise<void> {
    if (this.stopped || !this.userId) return;
    const gen = ++this.connectGen;
    const userId = this.userId;
    let ports: number[];
    try {
      ports = await this.adapter.ports();
    } catch {
      ports = DEFAULT_PORTS;
    }
    if (this.stopped || this.connectGen !== gen || this.userId !== userId) return;
    if (ports.length === 0) ports = DEFAULT_PORTS;
    const port = ports[this.retry % ports.length];
    let socket: SocketLike;
    try {
      socket = this.adapter.openSocket(`ws://127.0.0.1:${port}/bridge`);
    } catch (error) {
      this.adapter.log?.("bridge socket failed", error);
      this.scheduleReconnect();
      return;
    }
    this.socket = socket;
    this.activePort = port;
    this.verifiedCompanionKey = null;
    this.awaitingChallenge = false;
    this.awaitingPairing = false;
    socket.onopen = () => {
      if (this.socket !== socket || this.connectGen !== gen) return;
      const nonce = new Uint8Array(16);
      globalThis.crypto.getRandomValues(nonce);
      this.clientNonce = nonce;
      this.awaitingChallenge = true;
      this.raw(socket, {
        t: "hello",
        v: PROTOCOL_VERSION,
        host: this.adapter.host,
        plugin: this.adapter.pluginVersion,
        userId,
        clientNonce: encodeBase64Url(nonce),
      });
    };
    socket.onmessage = (event) => {
      if (this.socket !== socket || this.connectGen !== gen || typeof event.data !== "string") return;
      let frame: Record<string, unknown>;
      try {
        frame = JSON.parse(event.data);
      } catch {
        return;
      }
      void this.handle(socket, gen, frame).catch((error) => this.adapter.log?.("bridge frame failed", error));
    };
    socket.onerror = () => {};
    socket.onclose = () => {
      if (this.socket !== socket) return;
      this.socket = null;
      this.activePort = null;
      this.clientNonce = null;
      this.verifiedCompanionKey = null;
      this.awaitingChallenge = false;
      this.awaitingPairing = false;
      const wasReady = this.ready;
      this.ready = false;
      if (wasReady) this.adapter.onConnection?.(false);
      this.scheduleReconnect(wasReady);
    };
  }

  private scheduleReconnect(wasReady = false): void {
    if (this.stopped) return;
    if (wasReady) this.retry = 0;
    else this.retry += 1;
    // Cycle quickly through the port range, then back off up to 30 s.
    const round = Math.floor(this.retry / DEFAULT_PORTS.length);
    const delay = this.retry % DEFAULT_PORTS.length === 0 ? Math.min(30_000, 2_000 * 2 ** Math.min(round, 4)) : 150;
    this.retryTimer = setTimeout(() => {
      this.retryTimer = null;
      void this.connect();
    }, delay);
  }

  private async handle(socket: SocketLike, gen: number, frame: Record<string, unknown>): Promise<void> {
    if (this.socket !== socket || this.connectGen !== gen) return;
    switch (frame.t) {
      case "challenge":
        return this.onChallenge(socket, gen, frame);
      case "pairing":
        if (!this.verifiedCompanionKey || this.ready) return;
        if (typeof frame.code === "string" && /^\d{6}$/.test(frame.code)) {
          this.awaitingPairing = true;
          this.adapter.onPairing?.(frame.code);
        }
        return;
      case "paired":
        if (!this.awaitingPairing || !this.verifiedCompanionKey || this.ready) return;
        if (
          typeof frame.token === "string" &&
          frame.token.length > 0 &&
          frame.companionKey === this.verifiedCompanionKey &&
          this.userId
        ) {
          this.awaitingPairing = false;
          await this.adapter.saveToken(
            this.userId,
            serializeStoredPairing({ token: frame.token, companionKey: this.verifiedCompanionKey }),
          );
        }
        return;
      case "ready":
        // Refuse `ready` unless the companion proved its Ed25519 bridge identity via `challenge`.
        if (!this.verifiedCompanionKey || this.awaitingChallenge || this.awaitingPairing) {
          try {
            socket.close(1008, "unauthenticated server");
          } catch {
            /* already closed */
          }
          return;
        }
        this.ready = true;
        this.retry = 0;
        this.adapter.onPairing?.(null);
        this.adapter.onConnection?.(true);
        for (const dm of this.dms.values()) this.reportDm(dm);
        this.adapter.onReady?.();
        return;
      case "error":
        if (frame.code === "denied") {
          this.adapter.onPairing?.(null);
          // Only clear a stored token if the server actually proved our pinned companionKey (or we had none).
          if (this.userId && this.verifiedCompanionKey) {
            await this.adapter.saveToken(this.userId, null);
          }
          // Don't nag: wait for the next start() (Discord restart or plugin toggle).
          this.stop();
        } else if (frame.code === "plugin-outdated" || frame.code === "companion-outdated") {
          // Retrying can't help until one side is updated: stop until the plugin is restarted.
          this.stop();
          this.adapter.onOutdated?.(frame.code === "plugin-outdated" ? "plugin" : "companion");
        }
        return;
      case "status":
        if (!this.ready) return;
        return this.onStatus(frame);
      case "send":
        if (!this.ready) return;
        return this.onSend(frame);
      case "edit":
        if (!this.ready) return;
        return this.onEdit(frame);
      case "delete":
        if (!this.ready) return;
        return this.onDelete(frame);
      case "needHistory":
        if (!this.ready) return;
        return this.onNeedHistory(frame);
      default:
        return; // unknown frames are ignored
    }
  }

  private async onChallenge(socket: SocketLike, gen: number, frame: Record<string, unknown>): Promise<void> {
    if (!this.awaitingChallenge || !this.userId || this.activePort === null || !this.clientNonce) return;
    this.awaitingChallenge = false;
    const serverNonceStr = typeof frame.serverNonce === "string" ? frame.serverNonce : "";
    const companionKey = typeof frame.companionKey === "string" ? frame.companionKey : "";
    const sig = typeof frame.sig === "string" ? frame.sig : "";
    const serverNonce = decodeBase64Url(serverNonceStr);
    if (!serverNonce || serverNonce.length < 16 || serverNonce.length > 64) {
      socket.close(1008, "bad challenge");
      return;
    }
    const transcript = bridgeAuthTranscript(
      this.activePort,
      this.userId,
      this.adapter.host,
      this.clientNonce,
      serverNonce,
    );
    const valid = await verifyCompanionChallenge(companionKey, sig, transcript);
    if (this.socket !== socket || this.connectGen !== gen) return;
    if (!valid) {
      this.adapter.log?.("companion bridge challenge signature invalid; closing");
      socket.close(1008, "bad challenge signature");
      return;
    }
    let rawStored: string | null = null;
    try {
      rawStored = await this.adapter.loadToken(this.userId);
    } catch {
      rawStored = null;
    }
    if (this.socket !== socket || this.connectGen !== gen) return;
    const stored = parseStoredPairing(rawStored);
    if (stored && stored.companionKey !== companionKey) {
      // Never send our pairing token to a listener whose Ed25519 bridge key doesn't match our pinned companion.
      this.adapter.log?.("bridge companionKey mismatch; refusing to send token");
      socket.close(1008, "companion key mismatch");
      return;
    }
    this.verifiedCompanionKey = companionKey;
    this.raw(socket, { t: "auth", token: stored ? stored.token : null });
  }

  private onStatus(frame: Record<string, unknown>): void {
    const states: State[] = ["off", "request", "waiting", "unconfirmed", "ready", "outdated", "locked"];
    if (!isSnowflake(frame.channelId) || !states.includes(frame.state as State)) return;
    const status: Status = {
      channelId: frame.channelId,
      state: frame.state as State,
      verified: frame.verified === true,
      newKey: frame.newKey === true,
      peerClass: frame.peerClass === "duhcord" || frame.peerClass === "companion" ? frame.peerClass : null,
    };
    this.statuses.set(status.channelId, status);
    this.adapter.onStatus?.(status);
  }

  private async onSend(frame: Record<string, unknown>): Promise<void> {
    const nonce = typeof frame.nonce === "string" ? frame.nonce : "";
    if (!isSnowflake(frame.channelId) || !this.dms.has(frame.channelId)) {
      this.send({ t: "sendFailed", nonce, error: "unknown-channel" });
      return;
    }
    if (!isStrictPrivateFrame(frame.content)) {
      this.send({ t: "sendFailed", nonce, error: "not-private" });
      return;
    }
    try {
      const messageId = await this.adapter.sendMessage(frame.channelId, frame.content);
      this.send({ t: "sent", nonce, messageId });
    } catch (error) {
      this.send({ t: "sendFailed", nonce, error: errorText(error) });
    }
  }

  private async onEdit(frame: Record<string, unknown>): Promise<void> {
    const nonce = typeof frame.nonce === "string" ? frame.nonce : "";
    if (!isSnowflake(frame.channelId) || !isSnowflake(frame.messageId) || !this.dms.has(frame.channelId)) {
      this.send({ t: "sendFailed", nonce, error: "unknown-channel" });
      return;
    }
    if (!isStrictPrivateFrame(frame.content) || this.adapter.canModifyMessage?.(frame.channelId, frame.messageId) === false) {
      this.send({ t: "sendFailed", nonce, error: "not-private" });
      return;
    }
    try {
      await this.adapter.editMessage(frame.channelId, frame.messageId, frame.content);
      this.send({ t: "sent", nonce, messageId: frame.messageId });
    } catch (error) {
      this.send({ t: "sendFailed", nonce, error: errorText(error) });
    }
  }

  private async onDelete(frame: Record<string, unknown>): Promise<void> {
    const nonce = typeof frame.nonce === "string" ? frame.nonce : "";
    if (!isSnowflake(frame.channelId) || !isSnowflake(frame.messageId) || !this.dms.has(frame.channelId)) {
      this.send({ t: "sendFailed", nonce, error: "unknown-channel" });
      return;
    }
    if (this.adapter.canModifyMessage?.(frame.channelId, frame.messageId) === false) {
      this.send({ t: "sendFailed", nonce, error: "not-private" });
      return;
    }
    try {
      await this.adapter.deleteMessage(frame.channelId, frame.messageId);
      this.send({ t: "sent", nonce, messageId: frame.messageId });
    } catch (error) {
      this.send({ t: "sendFailed", nonce, error: errorText(error) });
    }
  }

  private async onNeedHistory(frame: Record<string, unknown>): Promise<void> {
    const channelId = frame.channelId;
    if (!isSnowflake(channelId) || !this.dms.has(channelId)) return;
    const before = isSnowflake(frame.before) ? frame.before : null;
    try {
      const history = await this.adapter.loadHistory(channelId, before);
      // Always answer, even with nothing private, so the companion knows where history ends.
      // `before` is the cursor for the next page: the oldest message of this one (any kind).
      const sorted = [...history.messages].sort((a, b) => compareSnowflakes(a.id, b.id));
      const cursor = sorted.length > 0 ? sorted[0].id : before;
      this.send({
        t: "messages",
        channelId,
        messages: onlyPrivate(sorted),
        before: cursor,
        exhausted: history.exhausted || sorted.length === 0,
      });
    } catch (error) {
      this.adapter.log?.("history failed", error);
    }
  }

  /** For tests: the raw socket (null when disconnected). */
  get _socket(): SocketLike | null {
    return this.socket;
  }

  /** For tests and diagnostics. */
  _rawSend(frame: Record<string, unknown>): void {
    if (this.socket) this.raw(this.socket, frame);
  }
}

export function compareSnowflakes(a: string, b: string): number {
  if (a.length !== b.length) return a.length - b.length;
  return a < b ? -1 : a > b ? 1 : 0;
}

function errorText(error: unknown): string {
  if (error && typeof error === "object") {
    const status = (error as { status?: unknown }).status;
    if (typeof status === "number") return `http-${status}`;
    const message = (error as { message?: unknown }).message;
    if (typeof message === "string") return message.slice(0, 200);
  }
  return "failed";
}
