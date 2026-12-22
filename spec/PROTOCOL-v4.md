# Duhcord Private Messaging — Wire Protocol v4 (MLS + Hybrid Post-Quantum)

**Status:** Authoritative target specification for Duhcord (macOS Swift app + `DuhcordCrypto.xpc`) and the **Duhcord Private Companion** (Rust + plugins). Both clients share one pure-Rust cryptographic core (`crypto-core/`) so wire encoding, MLS group transitions, and safety numbers are byte-identical by construction.

v4 is a clean break from v3 (`dhc3:`): no backwards compatibility is preserved, and v3 static-key envelopes are retired.

---

## 1. Threat Model & Design Goals

- **Primary adversary:** Discord (and any entity with access to Discord's servers, message history, role database, CDN, or future quantum decryption capability).
- **Strict Forward Secrecy (FS):** Per-message AEAD keys are derived from the MLS epoch Secret Tree and **deleted/zeroized immediately** upon encrypt or decrypt. Decrypted history is stored locally in an encrypted database (keyed by a 32-byte OS Keychain/Keyring master key); Discord ciphertext cannot be re-decrypted retroactively if a device is later compromised.
- **Post-Compromise Security (PCS):** TreeKEM `Update` Commits heal compromised leaf state in $O(\log N)$ operations, triggered lazily by human activity (never by idle background timers).
- **Post-Quantum Harvest-Now-Decrypt-Later Defense:** Hybrid `X25519 + ML-KEM-768` (FIPS 203) from Day 1. Regular chat messages incur **0 bytes** of PQ overhead.
- **Strong Sender Authentication & Anti-KCI:** Every message and control frame is signed with the sender device's Ed25519 identity key. Eliminates v3's co-recipient `mask` forgery, Key Compromise Impersonation (KCI), and non-key-committing AEAD equivocation.
- **Anti-Discord Equivocation:** Every group member derives an identical `epoch_authenticator` over the exact member list, cryptographic Admin set, and channel policy. Discord cannot inject ghost users or present divergent views to different members.
- **Minimal API & Anti-Spam Footprint:** Human-action-only control traffic, zero unbounded scrollback crawls, zero cross-channel broadcast bursts, no self-identifying client URL banners, and a global `RESTClient` bucket governor + captcha circuit-breaker.

---

## 2. Cryptographic Primitives & Ciphersuite

### 2.1 MLS Ciphersuite (RFC 9420 + Hybrid PQ)
- **Suite:** `MLS_256_MLKEM768X25519_CHACHA20POLY1305_SHA256_Ed25519` (custom ID `0xF401` until IANA-finalized X-Wing/ML-KEM-768 codepoint is assigned, using standard RFC 9180 HPKE hybrid combiner `X25519 || ML-KEM-768` / X-Wing KEM):
  - **KEM:** Hybrid `X25519` + `ML-KEM-768` (FIPS 203). Encapsulation output = `32 + 1088 = 1120` bytes; public key = `32 + 1184 = 1216` bytes.
  - **KDF:** `HKDF-SHA256`
  - **AEAD:** `ChaCha20-Poly1305` (with key commitment via MLS Secret Tree + transcript binding)
  - **Signature:** `Ed25519`
  - **Hash:** `SHA-256`

### 2.2 Device Identity & Credentials
Every install per Discord account generates:
- One long-term **Ed25519** signing key pair (`identity_sk`, `identity_pk`, stored inside `DuhcordCrypto.xpc` / Companion encrypted store; never exported to the main UI process).
- Device identifier: `device_id = SHA-256("duhcord-device-v4" || user_id_be64 || identity_pk)[0..8]` (64 bits; eliminates v3's 32-bit `keyID` collisions).

Each MLS leaf carries a `BasicCredential` with exact byte layout:

```
version(1 = 4) | user_id(8 BE) | device_id(8) | client(1: 0=Duhcord, 1=Companion)
               | host(1)       | features(2 BE)
```

Total credential length = `21` bytes. Because the credential is signed inside every `KeyPackage` and `LeafNode` by `identity_sk`, Discord can **never** forge `client`, `features`, or `user_id` (eliminating v3's Duhcord→Companion downgrade brick and self-key reflection attacks).

#### Feature Flags (`features: u16`)
| Bit | Flag | Meaning |
|---:|---|---|
| 0 | `TEXT` | Plain text messages |
| 1 | `OPEN_IMAGES` | Open encrypted JPEG/PNG |
| 2 | `OPEN_VIDEO_H264` | Open H.264 MP4 / Reel v2 |
| 3 | `OPEN_VIDEO_HEVC` | Open HEVC (`hvc1`) MP4 / Reel v2 |
| 4 | `OPEN_FILES` | Open arbitrary encrypted file manifests |
| 8 | `SEND_MEDIA` | Can send media/reels |

### 2.3 Safety Numbers & Key Codes (Stretched, UserID-Bound)
- `stretched_digits(label, input, groups)`:
  - `h0 = SHA-512(label || input)`
  - Repeat `h_{i+1} = SHA-512(h_i || input)` for **5,200 iterations** (matching Signal's brute-force resistance).
  - `bytes = h_5200 || SHA-512(h_5200)`; each 5-digit group reads 5 bytes BE `% 100_000`.
- **Device Key Code (30 digits, 6 groups):**
  `stretched_digits("duhcord-key-code-v4", user_id_be64 || identity_pk, 6)`.
- **Group / DM Safety Number (60 digits, 12 groups):**
  `stretched_digits("duhcord-safety-number-v4", group_id || epoch_authenticator || sorted_member_entries, 12)`
  where each member entry is `user_id_be64 || identity_pk(32) || client(1)` sorted ascending.

---

## 3. Wire Framing & Discord Carriers

### 3.1 No Self-Identifying Banner
v4 **removes** the hardcoded `-# encrypted messaging by C4BRA/duhcord 🤫` banner by default. Every message is purely its carrier prefix + encoded frame (keeping Discord's stored messages compact and avoiding third-party client URL fingerprinting).

### 3.2 Three Carriers
Readers inspect the message content (or attachment when `dhc4f:`):

| Prefix | Carrier | Max Payload per 2000 UTF-16 Chars | When Used |
|---|---|---:|---|
| `dhc4:` | DenseText (15 bits/UTF-16 char, canonical decoder rejecting nonzero leftover bits) | **3,740 bytes** | Default for text messages, 1:1 DM `KeyPackage` (~1.5 KB), 1:1 DM `Commit` (~1.4 KB) |
| `dhc4a:` | ASCII-safe RFC 1924 / Z85 Base85 (`0-9A-Za-z` + safe punctuation, no CJK) | **1,595 bytes** | Optional per-server/channel setting for servers whose AutoMod blocks CJK Unicode |
| `dhc4f:` | Attachment carrier: `dhc4f:<43-char base64url SHA-256 of attachment bytes>` + single `encrypted.bin` attachment | Up to **9.5 MiB** (Free) | Multi-member PQ `Commit`, `Welcome`, `ChannelCheckpoint`, or large manifests (>3,500 B) |

### 3.3 Frame Types (First Byte of Decoded Payload)

| Byte | Kind | Description |
|---:|---|---|
| `0x41` | `MlsPrivateMessage` | Standard MLS `PrivateMessage` (chat messages, edits, deletes, Reel v2 manifests, lazy self-Updates). Sender leaf, generation, content type, and padding are **encrypted under `sender_data_key`**. |
| `0x42` | `KeyPackage` | Signed MLS `KeyPackage` (for joining a DM, Group DM, Channel, or Server). Self-authenticated via `identity_sk`. |
| `0x43` | `Commit` | MLS `PublicMessage` or `PrivateMessage` Commit (`Add`, `Remove`, `Update`, `PolicyUpdate`, `PromoteAdmin`, `DemoteAdmin`). Always verified against `DuhcordPolicy.admin_keys` for structural operations. |
| `0x44` | `Welcome` | MLS `Welcome` (encrypted to admitted leaf's `KeyPackage` HPKE+ML-KEM key). Sent in-channel (often via `dhc4f:` attachment) or via 1:1 DM when joining a slowmode/read-only channel. |
| `0x45` | `ChannelCheckpoint` | Signed compact anchor pinned by an Admin (1 pin per channel/guild): `(group_id, epoch, epoch_authenticator, policy_hash, admin_sig, optional_public_tree_blob_ref)`. |
| `0x46` | `SyncRequest` | Compact signed request to catch up when no pin exists (rate-limited; answered by deterministic single-leader election). |
| `0x47` | `GuildChannelMessage` | Tier 4 Guild-Root derived-channel message: `0x47 | group_id(16) | epoch(8 BE) | sender_data_ct | aead_ct` encrypted with per-channel/per-sender ratchet derived from `MLS-Exporter("duhcord-channel-v4", channel_id || thread_id, 32)` + Ed25519 signature. |

---

## 4. Inner Application Payload (Inside Encrypted MLS Plaintext)

Everything below is **strictly inside the AEAD ciphertext** (never visible to Discord):

```
inner_version(1 = 1) | kind(1) | flags(1) | sent_at(4 BE) | thread_id(8 BE, 0 if none) | body...
```

- `kind`:
  - `1` = Chat message (`UTF-8 text`)
  - `2` = Edit (`target_message_id(8 BE) || UTF-8 new text`)
  - `3` = Delete (`target_message_id(8 BE)`)
  - `4` = Single encrypted media attachment (`FileRef` + caption)
  - `5` = **Reel v2 Manifest** (see `spec/REEL-v2.md`)
  - `6` = Reaction (`target_message_id(8 BE) || emoji UTF-8`)
- **Padding & Compression:**
  - Plaintext is padded to **256-byte bucket boundaries** (or Padmé for payloads > 2 KiB) inside MLS `PrivateMessage` padding.
  - Compression (`flags & 1`, raw DEFLATE) is **strictly inside ciphertext** (never in the cleartext header) and is **disabled** for payloads `< 256` bytes or messages containing quoted reply text (blocking CRIME/BREACH oracles).
- **Replay & Delay Checks:**
  - MLS Secret Tree enforces strict single-use per `(epoch, sender_leaf, generation)` — **exact duplicate replays fail decryption outright** (stronger than v3's warning-only `firstWithSalt`!).
  - Delay check compares `sent_at` against Discord Snowflake time (`|postedAt - sentAt| > 600s` displays a delay warning).

---

## 5. `DuhcordPolicy` MLS GroupContext Extension (`0xF401`)

Every MLS group includes an authenticated `GroupContext` extension (`0xF401`) covered by `confirmed_transcript_hash` and `epoch_authenticator`:

```
policy_version(1 = 1)
tier(1: 1=DM, 2=GroupDM, 3=Channel, 4=GuildRoot)
guild_id(8 BE, 0 for Tiers 1-2)
channel_id(8 BE, anchor channel for Tier 4)
private_mode(1: 0=off, 1=optional, 2=enforced)
carrier(1: 0=DenseText, 1=Ascii85, 2=Attachment)
flags(2 BE: bit 0=allow_companion, bit 1=allow_images, bit 2=allow_video, bit 3=prefer_hevc)
pcs_msg_cadence(4 BE, default 500)
pcs_day_cadence(2 BE, default 7)
admin_count(1: 0 for Tier 1, 1..16 for Tiers 2-4)
admin_entries[admin_count]: (user_id(8 BE) | ed25519_pub(32))
```

### Cryptographic Commit Authorization Rules
1. **Tier 1 (1:1 DM):** `admin_count == 0`. Either party may commit `Add` (for their own new approved device or after peer approval), `Remove` (for their own revoked device), or `Update` (lazy PCS). Adding a third `user_id` is rejected unconditionally.
2. **Tiers 2–4 (Group DM / Channel / GuildRoot):**
   - Structural Commits (`Add`, `Remove`, `GroupContextExtensions` policy updates, `PromoteAdmin`, `DemoteAdmin`) MUST be signed by an `identity_pk` present in `DuhcordPolicy.admin_keys` of the *prior* epoch.
   - Regular members may only commit self-`Update` (rotating their own leaf key for PCS) and send application messages.
   - A Commit that would leave `admin_count == 0` is rejected.

### Concurrent Commit Resolution (Snowflake Total Order)
Because Discord assigns strictly increasing 64-bit Snowflakes to every message in a channel:
- For any epoch transition $E \to E+1$, all clients deterministically adopt the **lowest-Snowflake valid authorized Commit** referencing epoch $E$.
- Any concurrent losing Commit for epoch $E$ is ignored; its sender automatically rebases pending proposals onto $E+1$ after a short randomized backoff (1–3s).

---

## 6. Storage, Process Isolation & Key Hygiene

- **macOS (`Duhcord`):**
  - `DuhcordCrypto.xpc` runs in its own App Sandbox with **no `com.apple.security.network.client` entitlement** and **no access to the Discord login token**.
  - macOS Login Keychain stores **only** a 32-byte `master_key` (never the growing message/MLS state).
  - `DuhcordCrypto.xpc` persists MLS group state, credentials, pinned policies, and decrypted message history in an AEAD-encrypted local database (`Application Support/Duhcord/vault-v4.enc`, atomic `0600` writes).
  - Corruption or Keychain lock **fails closed** (`Locked` state; plaintext sends blocked in all known Private channels/servers).
- **Companion (Rust):**
  - Links the exact same `crypto-core` crate natively; OS Keyring stores only the 32-byte `master_key`; encrypted local store holds MLS state + decrypted history.
  - All secret key material uses `zeroize::Zeroizing` and is wiped from RAM on session lock, logout, or account switch.

---

## 7. Rate-Limit & Anti-Spam Invariants (Normative)

1. **No idle background sends:** PCS `Update` Commits are **never** fired by background timers across idle channels. They run lazily only when the user actively sends a message in that channel after exceeding `pcs_msg_cadence` or `pcs_day_cadence` (with a global cooldown across channels).
2. **No global broadcast handshakes:** Changing a setting (e.g., Companion preference) never fires simultaneous `POST /messages` across all DMs/channels.
3. **No unbounded scrollback crawls:** Initial channel open reads the local encrypted DB; catch-up uses `GET /messages?after=<last_id>&limit=100` (capped at 6 pages unless user scrolls manually); bootstrapping uses `GET /pins` (1 request).
4. **Hard captcha circuit-breaker:** Any `captchaRequired` response immediately halts all queued/automated sends globally until the user explicitly retries.
5. **Zero typing leaks:** `POST /channels/{id}/typing` is never sent in Private mode.
