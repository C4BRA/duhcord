# Companion ↔ plugin bridge (v3)

The plugin is a ciphertext pipe. **No plaintext and no private key ever crosses the bridge.** The companion only seals
text typed into its own window.

## Transport
- WebSocket on `127.0.0.1` only (never `0.0.0.0`/`::`), text frames of JSON, max 1 MiB per frame.
- Port: default `47823`; if busy, the next free one up to `47827`. The chosen port is written atomically (`0600` on
  Unix) to `<config>/bridge.json` as `{"port": 47823, "version": 3}`, where `<config>` is `%APPDATA%\DuhcordCompanion`
  (Windows), `~/Library/Application Support/DuhcordCompanion` (macOS), `$XDG_CONFIG_HOME/DuhcordCompanion` or
  `~/.config/DuhcordCompanion` (Linux). Page-only plugins can't read files, so they try 47823…47827 in order.
- Accepted `Origin`: `https://discord.com`, `https://ptb.discord.com`, `https://canary.discord.com`, or absent
  (Vencord `native.ts` in Electron main). Duplicate `Origin` or `Host` headers are rejected; invalid `Origin` → close
  1008. `Host` must be `127.0.0.1:<port>` or `localhost:<port>` (case-insensitive).
- Rate & connection limits: 200 frames/s per connection (including `Ping`); at most 8 total connections and at most 4
  concurrent unauthenticated connections; 5 s WebSocket upgrade timeout, 10 s authentication timeout, 120 s pairing
  approval timeout, and at most 10 `unpaired` errors before closing.

## Mutual authentication & pairing
The companion holds a persistent Ed25519 bridge-identity keypair in the OS key store. Plugins verify the companion's
signed challenge **before** ever transmitting a pairing token, so a rogue local process on `47823…47827` cannot steal
tokens or impersonate the companion.

1. Plugin → `{"t":"hello","v":3,"host":"vencord|vesktop|replugged|betterdiscord|dorion","plugin":"1.0.0","userId":"<snowflake>","clientNonce":"<16-64 random bytes, base64url>"}`
   (no token is sent in `hello`).
2. Companion → signs transcript `b"duhcord-bridge-v3\0" ‖ port(u16 BE) ‖ userId ‖ "\0" ‖ host ‖ "\0" ‖ clientNonceBytes ‖ "\0" ‖ serverNonceBytes`
   with its Ed25519 bridge key and replies:
   `{"t":"challenge","serverNonce":"<16 random bytes, base64url>","companionKey":"<32-byte Ed25519 pubkey, base64url>","sig":"<64-byte Ed25519 sig, base64url>"}`.
3. Plugin verifies `sig` under `companionKey` for the exact port it connected to. If invalid, it closes immediately.
   - If the plugin already has a pinned `(token, companionKey)` for `userId` and `challenge.companionKey != pinned.companionKey`,
     it refuses to send `token` and closes (trying the next port).
   - Otherwise it sends `{"t":"auth","token":"<base64url>|null"}`.
4. Companion checks `auth`:
   - Known token for `(host, userId)` (constant-time SHA-256 comparison) → `{"t":"ready","userId":"…","companion":"1.0.0"}`.
   - Otherwise the companion shows a pairing prompt with a 6-digit code and replies `{"t":"pairing","code":"123456"}`
     (the plugin shows the same code). When the user clicks Allow in the companion:
     `{"t":"paired","token":"<32 random bytes, base64url>","companionKey":"<32-byte Ed25519 pubkey, base64url>"}` then
     `ready`. Deny → `{"t":"error","code":"denied"}`, close.
   - The companion stores only SHA-256(token). Plugins pin `(token, companionKey)` in their settings only when pairing is
     pending and `paired.companionKey` matches the verified `challenge.companionKey`.
5. Before `ready`, every frame outside the handshake (`hello` / `auth`) → `{"t":"error","code":"unpaired"}` (closing
   after 10). Plugins likewise ignore `status`, `send`, `edit`, `delete`, and `needHistory` until `ready`.
6. Versions: `v` in `hello` is the bridge version: **3** (mutual Ed25519 challenge-response + private messaging v3,
   `dhc3:`). Version 1 and 2 plugins are turned away with `{"t":"error","code":"plugin-outdated"}` and the companion
   shows that the plugin needs updating; if `v` is higher, the companion answers `{"t":"error","code":"companion-outdated"}`
   and closes. The plugin shows which side to update and doesn't retry until it's restarted. `plugin` (the plugin's
   version) never blocks a connection; when it's older than the plugin bundled with the companion, the companion offers
   to update it (UPDATES.md §4).

## Plugin → companion
- `dm`: `{"t":"dm","channelId","peer":{"id","username","globalName","avatarUrl"},"me":{"id","username"}}` — a 1:1
  DM the user has open or has private traffic in. Group DMs are never sent.
- `messages`: `{"t":"messages","channelId","messages":[Msg],"before":"<id>|null","exhausted":bool}` — loaded messages
  oldest→newest. Plugins send only messages whose last line starts with `dhc3:` (others are irrelevant).
  `Msg = {"id","authorId","content","editedAt":"ISO-8601|null","attachments":[{"id","filename","size","url"}]}`.
- `deleted`: `{"t":"deleted","channelId","ids":["…"]}`.
- `open`: `{"t":"open","channelId"}` — user clicked the plugin's "Private" button; companion focuses that chat.
- `sent` / `sendFailed`: `{"t":"sent","nonce","messageId"}` / `{"t":"sendFailed","nonce","error"}`.

## Companion → plugin
- `send`: `{"t":"send","nonce","channelId","content"}` — the plugin posts `content` verbatim as a normal message.
  Both the bridge and the plugins must refuse (`sendFailed`, `"error":"not-private"`) unless `content` is ≤ 2000 UTF-16
  code units and matches exact `spec/PROTOCOL.md` §1 framing (`dhc3:<DenseText>` or
  `-# encrypted messaging by C4BRA/duhcord 🤫\ndhc3:<DenseText>` with valid DenseText characters and no extra lines or
  `\r`).
- `edit`: `{"t":"edit","nonce","channelId","messageId","content"}`, same rule (and plugins refuse editing non-private
  messages when loaded). `delete`: `{"t":"delete","nonce","channelId","messageId"}` (plugins refuse deleting non-private
  messages when loaded).
- `needHistory`: `{"t":"needHistory","channelId","before":"<id>|null"}` — plugin loads older messages and replies with
  `messages`.
- `status`: `{"t":"status","channelId","state":"off|request|waiting|unconfirmed|ready|outdated|locked","verified":bool,"newKey":bool,"peerClass":"duhcord|companion|null"}`
  — drives the plugin's button badge. Carries no message content. The states are those of PROTOCOL.md §6;
  `unconfirmed` = their key is accepted but they haven't accepted ours yet, `outdated` = they use a newer protocol.

Unknown `t` → ignored. Malformed frames → `{"t":"error","code":"bad-frame"}`; 10 of them → close.

## Attachments
The companion downloads `encrypted.bin` itself over HTTPS, only from `cdn.discordapp.com` or `media.discordapp.net`,
only when `size == sealedLength` of the matching `PrivateFile`, at most 50 MiB + 16, no redirects to other hosts.
