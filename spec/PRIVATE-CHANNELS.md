# Duhcord Private Mode — Four-Tier Architecture (DMs, Group DMs, Server Channels & Private Servers)

**Status:** Authoritative product, governance, Discord-integration, and UI specification across all four Private Mode tiers. All tiers share the single MLS + Hybrid PQ engine (`spec/PROTOCOL-v4.md`) and Reel v2 media pipeline (`spec/REEL-v2.md`).

---

## 1. The Four Clean Tiers

| Tier | Discord Channel Scope | MLS Group Scope | Founding Cryptographic Admin | Membership & Governance |
|---|---|---|---|---|
| **Tier 1** | 1:1 DM (`type == 1`) | 1 MLS group per DM | Bilateral equal (`admin_count = 0`) | Mutual approval of devices; either side revokes own devices; safety number over both accounts |
| **Tier 2** | Group DM (`type == 3`, ≤10 users) | 1 MLS group per Group DM | Group DM `owner_id` (or initiating member) | Founding Admin admits/removes members & promotes co-admins; `CHANNEL_RECIPIENT_REMOVE` prompts instant Remove Commit |
| **Tier 3** | Server Channel (`type 0, 5` + child Threads `10, 11, 12`) | 1 MLS group per private channel (threads inherit parent group + `thread_id` AAD) | Any Discord **`Administrator`** (or Server Owner) who initializes Private Mode (verified by joiners on first join) | Only cryptographic Admins (`DuhcordPolicy.admin_keys`) can sign `Add`, `Remove`, `PolicyUpdate`, `PromoteAdmin`, `DemoteAdmin` |
| **Tier 4** | Entire Server Private by Default (Guild-wide) | **1 Guild Root MLS Group** for standard channels (`MLS-Exporter` per-channel keys) + automatic **Tier 3 isolated groups** for role-restricted channels | Strictly Discord **Server Owner** (`guild.ownerId`) | Server Owner initializes `GuildAnchor` and promotes trusted Discord `Administrator`s; fail-closed local pinning of `default_private = enforced` |

---

## 2. Cryptographic Governance vs. Discord `Administrator` Permissions

Because **Discord is the primary adversary** and controls the server's role database:
1. **Discord `Administrator` (`permissions & (1 << 3) != 0` or `guild.ownerId == userId`) is UI Eligibility ONLY:**
   - Controls who sees Admin setup/management controls and who is eligible to be promoted.
2. **Signed `DuhcordPolicy.admin_keys` is Cryptographic Authority:**
   - Stored inside the MLS `GroupContext` extension and authenticated by every member's `epoch_authenticator`.
   - Every `Add`, `Remove`, `PolicyUpdate`, `PromoteAdmin`, and `DemoteAdmin` Commit MUST be signed by an Ed25519 key already in `admin_keys`.
   - If Discord secretly flips `Administrator` onto a rogue account, every client **rejects** unauthorized commits from that account and displays a warning banner (`"Discord modified Administrator roles — cryptographic admins unchanged"`).
   - If a real admin loses their Discord `Administrator` role or is kicked/banned, remaining cryptographic Admins see an action banner to issue a signed `DemoteAdmin + Remove` Commit (rotating the epoch key immediately).
3. **Anti-Lockout Recovery:**
   - UI encourages promoting ≥2 cryptographic Admins in multi-admin servers.
   - If the sole cryptographic Admin permanently loses all devices, a Discord `Administrator` (or Owner for Tier 4) may start a fresh Epoch 0 reset — displayed to every existing member as a loud, non-dismissible **Group Reset / Re-Verify** warning (so Discord cannot spoof resets silently).

---

## 3. Tier-by-Tier Lifecycle & Discord Constraints

### Tier 1 — 1:1 DM Private Mode
1. **Start:** Alice clicks Private → posts her signed `KeyPackage` (`0x42`).
2. **Accept:** Bob sees the request banner, clicks Accept → posts his signed `KeyPackage` + initial MLS `Commit`/`Welcome` (or initiator Alice finishes the 2-leaf group).
3. **Multi-Device:** Approving your own second Mac/Companion in Settings admits its `KeyPackage` leaf into every active DM lazily (or on next open) and updates the safety number; revoking a stolen device emits a `Remove` Commit immediately.
4. **Privacy:** No `/typing` POSTs; local encrypted DB; Companion shows a composer guard warning over Discord's native DM input box.

### Tier 2 — Group DM Private Mode
1. **Start:** Group DM owner (or initiating member) enables Private Mode → creates Epoch 0 MLS group with themselves as founding cryptographic Admin and pins 1 `ChannelCheckpoint` (`0x45`).
2. **Join & Admit:** Other Group DM members click **Join Private** → post 1 signed `KeyPackage` (`0x42`). Admin clicks **Admit** (single or batch) → posts 1 `Commit` + `Welcome` (`dhc4f:` attachment if >3.5 KiB) and updates the single pinned `ChannelCheckpoint`.
3. **Member Leaves / Kicked:** `Gateway` decodes `CHANNEL_RECIPIENT_ADD` / `CHANNEL_RECIPIENT_REMOVE`; Admin is prompted to issue 1 `Remove` Commit rotating the epoch key.

### Tier 3 — Server Channel Private Mode
1. **Permissions Plumbing (`Permissions.swift` & `Gateway.swift`):**
   - Full permission computation: `administrator`, `manageChannels`, `viewChannel`, `sendMessages`, `manageMessages`, `attachFiles`, `readMessageHistory`, `manageRoles`, `manageThreads`, `createPublicThreads`, `createPrivateThreads`, `sendMessagesInThreads`.
   - Live Gateway handling: `GUILD_MEMBER_UPDATE`, `GUILD_ROLE_CREATE/UPDATE/DELETE`, `CHANNEL_PINS_UPDATE`, `MESSAGE_DELETE_BULK`, `THREAD_CREATE/UPDATE/DELETE/LIST_SYNC`.
   - Respect `Channel.rateLimitPerUser` (slowmode) with live composer countdown and upload pacing.
2. **Explicit Roster (Never Trusting Discord's Incomplete Member List):**
   - Discord never exposes full guild member lists to user accounts. Every private channel maintains its exact cryptographic roster inside MLS leaf credentials and exposes a **Private Members Sidebar** showing:
     - Active verified/unverified members + device badges (`Mac` / `Companion`),
     - Cryptographic Admins badge,
     - Pending Join Requests (with 1-click Admit / Reject for Admins),
     - 1-click **Remove & Rotate Keys** for Admins.
3. **3-Tier State Bootstrap (Zero Scrollback Crawling):**
   - **Tier A:** Local encrypted DB (instant reopen, 0 REST calls).
   - **Tier B:** `GET /channels/{id}/pins` (1 REST call) → reads the single pinned signed `ChannelCheckpoint` (maintained by Admins; unpins previous checkpoint so it uses ≤ 1 of Discord's 50 pins).
   - **Tier C:** If unpinned or `READ_MESSAGE_HISTORY` restricted, joining member posts 1 `SyncRequest` (or sends `KeyPackage` via 1:1 DM to an Admin) and receives a `Welcome` directly.
4. **Threads:** Child threads (`10, 11, 12`) automatically reuse the parent channel's MLS group with `thread_id` bound inside the encrypted inner envelope + AEAD AAD — zero extra commits when creating a thread.
5. **Local Mentions & AutoMod:**
   - Parse `<@myID>`, `@everyone`, and role mentions locally *after* decryption so notifications & badges work under `mentionsOnly`.
   - Admins can switch `DuhcordPolicy.carrier` to `Ascii85` (`dhc4a:`) or `Attachment` (`dhc4f:`) per channel if server AutoMod blocks CJK characters.

### Tier 4 — Entire Server Private Mode by Default
1. **Initialization (Server Owner Only):**
   - Server Owner selects an Anchor Channel (e.g., system/welcome/rules channel) and enables **Private Server by Default**.
   - Creates the **Guild Root MLS Group** (`tier = 4`, `private_mode = enforced`) and pins 1 signed `GuildAnchor` (`0x45`) in the Anchor Channel.
   - Owner promotes trusted Discord `Administrator`s into `DuhcordPolicy.admin_keys` via signed `PromoteAdmin` Commits.
2. **Standard Channels (Zero Per-Channel Handshake Overhead):**
   - Every non-role-restricted text/announcement channel and thread in the server derives its isolated per-channel symmetric key chain from the Guild Root MLS epoch via `MLS-Exporter("duhcord-channel-v4", channel_id || thread_id, 32)` and sends `0x47` (`GuildChannelMessage`) signed by the sender's Ed25519 leaf key.
   - Admitting a new member into the Guild Root Group grants instant private access to all standard channels in **1 Commit**; removing/banning a member revokes their access across **every** standard channel in **1 single $O(\log N)$ Commit**!
3. **Role-Restricted Channels (Automatic Isolation):**
   - Any channel with `permissionOverwrites` restricting `VIEW_CHANNEL` (e.g., `#mods-only`, `#staff`) **never** uses the Guild Root exporter key (so regular server members cannot decrypt restricted channels).
   - Instead, it automatically initializes an isolated **Tier 3 Channel MLS Group** scoped exclusively to members admitted to that restricted channel, inheriting the server's `private_mode = enforced`, `carrier`, and `admin_keys` defaults!
4. **Fail-Closed Policy Pinning:**
   - Once a client validates a server's signed `GuildAnchor` with `private_mode = enforced`, it pins that policy in its local encrypted DB.
   - Newly created channels (`CHANNEL_CREATE`) automatically open in Private mode.
   - Even if Discord deletes the pinned `GuildAnchor` or tampers with channel metadata, the client **refuses to send plaintext** in that server unless a cryptographic Admin signs an explicit downgrade Commit.

---

## 4. Background Gateway Delivery & Companion Parity

- **Background Private Tap (`Store.swift`):** Every incoming `MESSAGE_CREATE`, `MESSAGE_UPDATE`, `MESSAGE_DELETE`, and `MESSAGE_DELETE_BULK` for private channels/anchor channels routes into `DuhcordCrypto` **independent of the 8-channel UI cache**, and Duhcord proactively subscribes to guilds that have active Tier 3/4 private channels.
- **Companion Upgrades:**
  - Generalize `bridge.ts` and `crates/bridge` from `dm` to `channel` (`kind: dm | group_dm | guild_text | thread`, `guildId`, `ownerId`, `permissions`, `rateLimitPerUser`).
  - Add `author` (`UserInfo`) to `MessageDto` for multi-author chats.
  - Transition Companion UI from one OS window per DM to a unified channel-sidebar shell + Discord-side composer guard banner whenever viewing an active private channel.
