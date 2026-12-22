// Run with `npm test` (node:test, no browser). The last test drives the client against the real
// Rust bridge (crates/bridge/examples/plugin_test_server.rs).

import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { createInterface } from "node:readline";
import { test } from "node:test";
import { WebSocket } from "ws";

import {
  type Adapter,
  bridgeAuthTranscript,
  decodeBase64Url,
  DuhcordBridge,
  encodeBase64Url,
  isPrivateContent,
  isStrictPrivateFrame,
  isV4Carrier,
  parseStoredPairing,
  PROTOCOL_VERSION,
  serializeStoredPairing,
  type SocketLike,
  type Status,
  type WireMessage,
} from "./bridge.ts";
import { bridgeFilePath, parseBridgeFile } from "./bridgeFile.ts";
import { toWire } from "./plugin.ts";

const DENSE_FRAME = "㐀㐁㐂㐃㐄㐅㐆㐇㐈㐉㐊㐋㐌㐍㐎㐏㐐㐑㐒㐓㐔㐕";
const PRIVATE = `-# encrypted messaging by C4BRA/duhcord 🤫\ndhc3:${DENSE_FRAME}`;
const ME = "111111111111111111";
const PEER = "222222222222222222";
const CHANNEL = "333333333333333333";

async function makeCompanionIdentity() {
  const pair = (await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"])) as CryptoKeyPair;
  const rawPub = new Uint8Array(await crypto.subtle.exportKey("raw", pair.publicKey));
  return {
    companionKey: encodeBase64Url(rawPub),
    async signChallenge(port: number, helloFrame: any) {
      const serverNonce = new Uint8Array(16).fill(0x55);
      const clientNonce = decodeBase64Url(helloFrame.clientNonce)!;
      const transcript = bridgeAuthTranscript(port, helloFrame.userId, helloFrame.host, clientNonce, serverNonce);
      const sig = new Uint8Array(await crypto.subtle.sign({ name: "Ed25519" }, pair.privateKey, transcript));
      return {
        t: "challenge",
        serverNonce: encodeBase64Url(serverNonce),
        companionKey: encodeBase64Url(rawPub),
        sig: encodeBase64Url(sig),
      };
    },
  };
}

class FakeSocket implements SocketLike {
  readyState = 0;
  sent: any[] = [];
  onopen: ((event: unknown) => void) | null = null;
  onclose: ((event: unknown) => void) | null = null;
  onerror: ((event: unknown) => void) | null = null;
  onmessage: ((event: { data: unknown }) => void) | null = null;
  readonly url: string;
  constructor(url: string) {
    this.url = url;
  }
  send(data: string) {
    this.sent.push(JSON.parse(data));
  }
  close() {
    this.readyState = 3;
  }
  open() {
    this.readyState = 1;
    this.onopen?.({});
  }
  receive(frame: unknown) {
    this.onmessage?.({ data: JSON.stringify(frame) });
  }
}

const tick = () => new Promise((resolve) => setTimeout(resolve, 5));

function message(id: string, content: string, author = PEER): WireMessage {
  return { id, authorId: author, content, editedAt: null, attachments: [] };
}

function fakeAdapter(overrides: Partial<Adapter> = {}) {
  const sockets: FakeSocket[] = [];
  const posted: Array<[string, string]> = [];
  const tokens = new Map<string, string | null>();
  const pairing: Array<string | null> = [];
  const statuses: Status[] = [];
  const adapter: Adapter = {
    host: "betterdiscord",
    pluginVersion: "test",
    ports: () => [47825],
    openSocket: (url) => {
      const socket = new FakeSocket(url);
      sockets.push(socket);
      return socket;
    },
    loadToken: (userId) => tokens.get(userId) ?? null,
    saveToken: (userId, token) => void tokens.set(userId, token),
    sendMessage: async (channelId, content) => {
      posted.push([channelId, content]);
      return "444444444444444444";
    },
    editMessage: async () => {},
    deleteMessage: async () => {},
    loadHistory: async () => ({ messages: [], exhausted: true }),
    onPairing: (code) => void pairing.push(code),
    onStatus: (status) => void statuses.push(status),
    ...overrides,
  };
  return { adapter, sockets, posted, tokens, pairing, statuses };
}

async function readyBridge(overrides: Partial<Adapter> = {}) {
  const id = await makeCompanionIdentity();
  const fake = fakeAdapter(overrides);
  const bridge = new DuhcordBridge(fake.adapter);
  bridge.start(ME);
  await tick();
  const socket = fake.sockets[0];
  socket.open();
  await tick();
  const hello = socket.sent[0];
  socket.receive(await id.signChallenge(47825, hello));
  await tick();
  socket.receive({ t: "ready", userId: ME, companion: "1.0.0" });
  bridge.reportDm({ channelId: CHANNEL, peer: { id: PEER, username: "peer" }, me: { id: ME, username: "me" } });
  socket.sent.length = 0;
  return { ...fake, bridge, socket, id };
}

test("private content and strict outbound framing reject plaintext smuggling", () => {
  assert.ok(isPrivateContent(PRIVATE));
  assert.ok(isPrivateContent("dhc3:㐀"));
  assert.ok(!isPrivateContent("dhc3:"));
  assert.ok(!isPrivateContent("dhc3:secret-plaintext"));
  assert.ok(!isPrivateContent(`dhc3:${DENSE_FRAME}\r`));
  assert.ok(!isPrivateContent("dhc3:㐀\nhello"));
  assert.ok(!isPrivateContent("hello dhc3:㐀"));
  assert.ok(!isPrivateContent("x".repeat(1995) + "\ndhc3:㐀"));
  assert.ok(!isPrivateContent(42));

  assert.ok(isStrictPrivateFrame(PRIVATE));
  assert.ok(isStrictPrivateFrame(`dhc3:${DENSE_FRAME}`));
  assert.ok(!isStrictPrivateFrame(`leaked plaintext\ndhc3:${DENSE_FRAME}`));
  assert.ok(!isStrictPrivateFrame("dhc3:㐀")); // too short for a valid v3 frame
  assert.ok(!isStrictPrivateFrame("dhc3:not-dense-text-at-all-123456"));
  assert.ok(!isStrictPrivateFrame(`${PRIVATE}\r`));
});

test("hello uses bridge v3 without leaking token; verified challenge gates auth and pairing pins companionKey", async () => {
  const id = await makeCompanionIdentity();
  const fake = fakeAdapter();
  fake.tokens.set(ME, serializeStoredPairing({ token: "stored-token", companionKey: id.companionKey }));
  const bridge = new DuhcordBridge(fake.adapter);
  bridge.start(ME);
  await tick();
  const socket = fake.sockets[0];
  assert.equal(socket.url, "ws://127.0.0.1:47825/bridge");
  socket.open();
  await tick();
  assert.equal(socket.sent[0].t, "hello");
  assert.equal(socket.sent[0].v, PROTOCOL_VERSION);
  assert.equal(socket.sent[0].userId, ME);
  assert.equal("token" in socket.sent[0], false, "token must never be sent in hello before challenge verification");

  socket.receive(await id.signChallenge(47825, socket.sent[0]));
  await tick();
  assert.deepEqual(socket.sent[1], { t: "auth", token: "stored-token" });

  socket.receive({ t: "pairing", code: "123456" });
  socket.receive({ t: "paired", token: "new-token", companionKey: id.companionKey });
  await tick();
  assert.deepEqual(parseStoredPairing(fake.tokens.get(ME) ?? null), {
    token: "new-token",
    companionKey: id.companionKey,
  });
  socket.receive({ t: "ready", userId: ME, companion: "1.0.0" });
  await tick();
  assert.deepEqual(fake.pairing, ["123456", null]);
  assert.ok(bridge.isReady);
  bridge.stop();
});

test("rogue localhost listener with wrong key or bad sig never receives stored token or injects commands", async () => {
  const realId = await makeCompanionIdentity();
  const rogueId = await makeCompanionIdentity();
  const fake = fakeAdapter();
  fake.tokens.set(ME, serializeStoredPairing({ token: "secret-pairing-token", companionKey: realId.companionKey }));
  const bridge = new DuhcordBridge(fake.adapter);
  bridge.start(ME);
  await tick();
  const socket = fake.sockets[0];
  socket.open();
  await tick();

  // Rogue cannot bypass ready or inject send/paired before authenticating.
  socket.receive({ t: "paired", token: "evil-token", companionKey: rogueId.companionKey });
  socket.receive({ t: "ready", userId: ME, companion: "1.0.0" });
  socket.receive({ t: "send", nonce: "evil", channelId: CHANNEL, content: PRIVATE });
  await tick();
  assert.equal(bridge.isReady, false);
  assert.equal(fake.posted.length, 0);
  assert.equal(parseStoredPairing(fake.tokens.get(ME) ?? null)?.token, "secret-pairing-token");

  // Even with a valid self-signed challenge, mismatched companionKey causes plugin to close without sending token.
  const bridge2 = new DuhcordBridge(fake.adapter);
  bridge2.start(ME);
  await tick();
  const socket2 = fake.sockets[1];
  socket2.open();
  await tick();
  socket2.receive(await rogueId.signChallenge(47825, socket2.sent[0]));
  await tick();
  assert.equal(socket2.sent.length, 1, "must not send auth frame with token on companionKey mismatch");
  assert.equal(socket2.readyState, 3, "socket must close on companionKey mismatch");
  bridge.stop();
  bridge2.stop();
});

test("only strict ciphertext is posted; plaintext smuggling and non-private edit/delete are refused", async () => {
  const { socket, posted, bridge } = await readyBridge({
    canModifyMessage: (_channel, msgId) => msgId !== "666666666666666666",
  });
  socket.receive({ t: "send", nonce: "a", channelId: CHANNEL, content: "hello in plain text" });
  socket.receive({ t: "send", nonce: "smuggle", channelId: CHANNEL, content: `leaked secret\ndhc3:${DENSE_FRAME}` });
  socket.receive({ t: "send", nonce: "b", channelId: CHANNEL, content: PRIVATE });
  socket.receive({ t: "send", nonce: "c", channelId: "999999999999999999", content: PRIVATE });
  socket.receive({ t: "edit", nonce: "d", channelId: CHANNEL, messageId: "555555555555555555", content: "plain" });
  socket.receive({ t: "delete", nonce: "e", channelId: CHANNEL, messageId: "666666666666666666" });
  await tick();
  assert.deepEqual(posted, [[CHANNEL, PRIVATE]]);
  assert.deepEqual(socket.sent, [
    { t: "sendFailed", nonce: "a", error: "not-private" },
    { t: "sendFailed", nonce: "smuggle", error: "not-private" },
    { t: "sendFailed", nonce: "c", error: "unknown-channel" },
    { t: "sendFailed", nonce: "d", error: "not-private" },
    { t: "sendFailed", nonce: "e", error: "not-private" },
    { t: "sent", nonce: "b", messageId: "444444444444444444" },
  ]);
  bridge.stop();
});

test("a failed post is reported with the HTTP status", async () => {
  const { socket, bridge } = await readyBridge({
    sendMessage: async () => {
      throw Object.assign(new Error("nope"), { status: 403 });
    },
  });
  socket.receive({ t: "send", nonce: "x", channelId: CHANNEL, content: PRIVATE });
  await tick();
  assert.deepEqual(socket.sent, [{ t: "sendFailed", nonce: "x", error: "http-403" }]);
  bridge.stop();
});

test("reported messages are filtered to private ones and sorted oldest first", async () => {
  const { socket, bridge } = await readyBridge();
  bridge.reportMessages(CHANNEL, [message("30", PRIVATE), message("100", "plain"), message("9", PRIVATE)], "9", false);
  bridge.reportMessages("777777777777777777", [message("1", PRIVATE)], null, false); // unknown DM
  assert.equal(socket.sent.length, 1);
  assert.deepEqual(
    socket.sent[0].messages.map((m: WireMessage) => m.id),
    ["9", "30"],
  );
  assert.equal(socket.sent[0].before, "9");
  bridge.stop();
});

test("needHistory answers with private messages and the oldest id as the next cursor", async () => {
  const { socket, bridge } = await readyBridge({
    loadHistory: async (_channel, before) => {
      assert.equal(before, "500");
      return { messages: [message("450", PRIVATE), message("420", "plain"), message("480", "plain")], exhausted: false };
    },
  });
  socket.receive({ t: "needHistory", channelId: CHANNEL, before: "500" });
  await tick();
  assert.equal(socket.sent.length, 1);
  assert.equal(socket.sent[0].t, "messages");
  assert.deepEqual(socket.sent[0].messages.map((m: WireMessage) => m.id), ["450"]);
  assert.equal(socket.sent[0].before, "420");
  assert.equal(socket.sent[0].exhausted, false);
  bridge.stop();
});

test("status frames are validated and kept per channel", async () => {
  const { socket, statuses, bridge } = await readyBridge();
  socket.receive({ t: "status", channelId: CHANNEL, state: "ready", verified: true, newKey: false, peerClass: "duhcord" });
  socket.receive({ t: "status", channelId: CHANNEL, state: "pwned", verified: true });
  await tick();
  assert.equal(statuses.length, 1);
  assert.equal(bridge.status(CHANNEL)?.state, "ready");
  assert.equal(bridge.status(CHANNEL)?.verified, true);
  bridge.stop();
});

test("denied pairing forgets the token and stops", async () => {
  const id = await makeCompanionIdentity();
  const fake = fakeAdapter();
  fake.tokens.set(ME, serializeStoredPairing({ token: "old", companionKey: id.companionKey }));
  const bridge = new DuhcordBridge(fake.adapter);
  bridge.start(ME);
  await tick();
  fake.sockets[0].open();
  await tick();
  fake.sockets[0].receive(await id.signChallenge(47825, fake.sockets[0].sent[0]));
  await tick();
  fake.sockets[0].receive({ t: "error", code: "denied" });
  await tick();
  assert.equal(fake.tokens.get(ME), null);
  assert.equal(bridge._socket, null);
});

test("a bridge version mismatch says which side to update and stops retrying", async () => {
  for (const [code, side] of [["plugin-outdated", "plugin"], ["companion-outdated", "companion"]] as const) {
    const outdated: string[] = [];
    const fake = fakeAdapter({ onOutdated: (which) => void outdated.push(which) });
    const bridge = new DuhcordBridge(fake.adapter);
    bridge.start(ME);
    await tick();
    fake.sockets[0].open();
    await tick();
    fake.sockets[0].receive({ t: "error", code });
    await tick();
    assert.deepEqual(outdated, [side]);
    assert.equal(bridge._socket, null);
    await new Promise((resolve) => setTimeout(resolve, 300));
    assert.equal(fake.sockets.length, 1, "no reconnect attempts");
  }
});

test("toWire accepts raw API messages and store records", () => {
  assert.deepEqual(
    toWire({
      id: "1",
      author: { id: "2" },
      content: PRIVATE,
      edited_timestamp: "2026-11-02T10:00:00.000+00:00",
      attachments: [{ id: "9", filename: "encrypted.bin", size: 145, url: "https://cdn.discordapp.com/x" }],
    }),
    {
      id: "1",
      authorId: "2",
      content: PRIVATE,
      editedAt: "2026-11-02T10:00:00.000Z",
      attachments: [{ id: "9", filename: "encrypted.bin", size: 145, url: "https://cdn.discordapp.com/x" }],
    },
  );
  assert.equal(toWire({ id: "1", author: { id: "2" }, content: "x", editedTimestamp: { toDate: () => new Date(0) } })?.editedAt, "1970-01-01T00:00:00.000Z");
  assert.equal(toWire({ id: "nope", author: { id: "2" }, content: "x" }), null);
});

test("bridge.json location and parsing follow spec/BRIDGE.md", () => {
  const join = (...parts: string[]) => parts.join("/");
  assert.equal(bridgeFilePath({ platform: "win32", env: { APPDATA: "C:/Users/a/AppData/Roaming" }, home: "C:/Users/a", join }), "C:/Users/a/AppData/Roaming/DuhcordCompanion/bridge.json");
  assert.equal(bridgeFilePath({ platform: "darwin", env: {}, home: "/Users/a", join }), "/Users/a/Library/Application Support/DuhcordCompanion/bridge.json");
  assert.equal(bridgeFilePath({ platform: "linux", env: {}, home: "/home/a", join }), "/home/a/.config/DuhcordCompanion/bridge.json");
  assert.equal(bridgeFilePath({ platform: "linux", env: { XDG_CONFIG_HOME: "/x" }, home: "/home/a", join }), "/x/DuhcordCompanion/bridge.json");
  assert.equal(parseBridgeFile('{"port":47824,"version":3}'), 47824);
  assert.equal(parseBridgeFile('{"port":47824,"version":2}'), null);
  assert.equal(parseBridgeFile('{"port":80,"version":3}'), null);
  assert.equal(parseBridgeFile("garbage"), null);
});

test("interop with the real Rust bridge", { timeout: 600_000 }, async (t) => {
  const root = join(import.meta.dirname, "..", "..");
  const built = spawnSync("cargo", ["build", "-q", "-p", "duhcord-companion-bridge", "--example", "plugin_test_server"], {
    cwd: root,
    stdio: "inherit",
  });
  if (built.error || built.status !== 0) {
    if (process.env.CI) assert.fail("could not build the bridge test server");
    t.skip("cargo isn't available");
    return;
  }
  const dir = mkdtempSync(join(tmpdir(), "duhcord-plugin-interop-"));
  const server = spawn(join(root, "target", "debug", "examples", "plugin_test_server"), [dir], { stdio: ["ignore", "pipe", "inherit"] });
  t.after(() => {
    server.kill();
    rmSync(dir, { recursive: true, force: true });
  });
  const lines = createInterface({ input: server.stdout! });
  const events: any[] = [];
  const waiters: Array<() => void> = [];
  lines.on("line", (line) => {
    events.push(JSON.parse(line));
    waiters.splice(0).forEach((wake) => wake());
  });
  const next = async (name: string) => {
    for (;;) {
      const index = events.findIndex((event) => event.event === name);
      if (index >= 0) return events.splice(index, 1)[0];
      await new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error(`timed out waiting for ${name}`)), 10_000);
        waiters.push(() => {
          clearTimeout(timer);
          resolve();
        });
      });
    }
  };

  const listening = await next("listening");
  const fake = fakeAdapter({
    ports: () => [listening.port],
    // Node's WebSocket client sends no Origin, like Vencord's main process.
    openSocket: (url) => new WebSocket(url) as unknown as SocketLike,
    loadHistory: async () => ({ messages: [message("950", PRIVATE), message("900", "plain")], exhausted: true }),
  });
  const bridge = new DuhcordBridge(fake.adapter);
  t.after(() => bridge.stop());
  bridge.start(ME);

  const pairing = await next("pairing");
  assert.equal(pairing.host, "betterdiscord");
  assert.equal(pairing.userId, ME);
  await next("ready");
  while (!bridge.isReady) await tick(); // the server logs "ready" before the plugin reads it
  assert.deepEqual(fake.pairing, [pairing.code, null]);
  const stored = parseStoredPairing(fake.tokens.get(ME) ?? null);
  assert.equal(stored?.token.length, 43);
  assert.equal(stored?.companionKey.length, 43);

  bridge.reportDm({ channelId: CHANNEL, peer: { id: PEER, username: "peer" }, me: { id: ME, username: "me" } });
  assert.equal((await next("dm")).peer, "peer");
  const sent = await next("sent");
  assert.deepEqual(sent, { event: "sent", nonce: "n1", messageId: "444444444444444444" });
  assert.equal(fake.posted.length, 1);
  assert.ok(isPrivateContent(fake.posted[0][1]));
  assert.equal(fake.statuses[0]?.state, "waiting");

  bridge.reportMessages(CHANNEL, [message("1000", PRIVATE, ME)], null, false);
  assert.deepEqual((await next("messages")).ids, ["1000"]);
  const history = await next("messages");
  assert.deepEqual(history.ids, ["950"]);
  assert.equal(history.before, "900");
  assert.equal(history.exhausted, true);

  // Reconnecting reuses the stored token: no second pairing.
  bridge.stop();
  await next("disconnected");
  bridge.start(ME);
  await next("ready");
  while (!bridge.isReady) await tick();
  assert.equal(events.filter((event) => event.event === "pairing").length, 0);
});

test("Protocol v4 carriers (dhc4:, dhc4a:, dhc4f:) pass strict validation and reportChannel accepts server channels", async () => {
  const v4Dense = "dhc4:" + "\u3400".repeat(30);
  const v4Ascii = "dhc4a:0123456789ABCDE";
  const v4Attach = "dhc4f:" + "A".repeat(43);

  assert.equal(isV4Carrier(v4Dense), true);
  assert.equal(isV4Carrier(v4Ascii), true);
  assert.equal(isV4Carrier(v4Attach), true);
  assert.equal(isPrivateContent(v4Dense), true);
  assert.equal(isStrictPrivateFrame(v4Dense), true);
  assert.equal(isStrictPrivateFrame(v4Ascii), true);
  assert.equal(isStrictPrivateFrame(v4Attach), true);

  // Reject multiline / banner-prepended / invalid-charset v4 frames
  assert.equal(isV4Carrier("hello\n" + v4Dense), false);
  assert.equal(isStrictPrivateFrame("hello\n" + v4Dense), false);
  assert.equal(isV4Carrier("dhc4a:bad*markdown"), false);
  assert.equal(isV4Carrier("dhc4f:short"), false);

  const { socket, bridge } = await readyBridge();
  const guildCh = "888888888888888888";
  bridge.reportChannel({
    channelId: guildCh,
    kind: "guild_text",
    guildId: "999999999999999999",
    isAdmin: true,
    rateLimitPerUser: 5,
  });
  bridge.reportMessages(guildCh, [message("2001", v4Dense, ME), message("2002", "plain", ME)], null, false);
  assert.equal(socket.sent.length, 2);
  assert.equal(socket.sent[0].t, "channel");
  assert.equal(socket.sent[0].kind, "guild_text");
  assert.equal(socket.sent[1].t, "messages");
  assert.deepEqual(socket.sent[1].messages.map((m: WireMessage) => m.id), ["2001"]);
  bridge.stop();
});
