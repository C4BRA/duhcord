import AppKit
import DuhcordCore
import DuhcordCryptoKit
import Foundation

/// Coordinates Protocol v4 (RFC 9420 MLS + Hybrid Post-Quantum X-Wing `ML-KEM-768 + X25519`)
/// across all four Private Mode tiers (spec/PROTOCOL-v4.md, spec/PRIVATE-CHANNELS.md):
///   - Tier 1: 1:1 DM (bilateral MLS, max 2 users)
///   - Tier 2: Group DM (founding Admin + signed policy)
///   - Tier 3: Server Channel + child Threads (Discord Administrator+ initializes; crypto `admin_keys` govern)
///   - Tier 4: Entire Server Private by Default (Server Owner initializes Guild Root + per-channel forward-secret
///             exporter ratchets + automatic Tier 3 isolation for role-restricted channels + fail-closed pinning)
///
/// All private keys, MLS group trees, and decrypted history (Strict Forward Secrecy) live strictly
/// inside the zero-network sandboxed `com.duhcord.app.Crypto.xpc` helper.
@MainActor
final class PrivateV4Controller {
    var onChange: ((Snowflake?) -> Void)?
    var onLocalMentionNotification: ((Message, String) -> Void)?

    private let session: DiscordSession
    private var store: Store { session.store }
    private let crypto = CryptoXPCClient.shared

    private(set) var activeUserID: Snowflake?
    private(set) var vaultLocked = false
    private(set) var lockError: String?
    private(set) var identity: CryptoIdentityInfo?

    /// Cached group summaries per channelID (updated asynchronously from DuhcordCrypto.xpc).
    private(set) var summaries: [Snowflake: CryptoGroupSummary] = [:]
    /// Cached decrypted messages per channelID -> messageID (read straight from DuhcordCrypto.xpc encrypted vault).
    private(set) var decryptedMessages: [Snowflake: [Snowflake: CryptoStoredMessage]] = [:]
    /// Decoded Reel v2 manifests keyed by messageID.
    private(set) var decodedReels: [Snowflake: CryptoReelManifest] = [:]
    /// Live Discord-Admin vs. cryptographic-Admin audit alerts per channelID.
    private(set) var adminAudits: [Snowflake: CryptoAdminAudit] = [:]
    /// Active warnings surfaced for a channel (e.g. rogue commit rejected, Group DM member removed).
    private(set) var channelAlerts: [Snowflake: String] = [:]
    /// Channels where user explicitly toggled v4 Private composer on (for optional-mode channels).
    private var composerPrivateToggle: Set<Snowflake> = []
    /// Tracked pin IDs per channel so Admin checkpoint updates replace the single checkpoint pin cleanly.
    private var checkpointPinMessageIDs: [Snowflake: Snowflake] = [:]
    /// Carrier message IDs already ingested in this session so repeated scans don't duplicate XPC work.
    private var ingestedMessageIDs: Set<Snowflake> = []

    init(session: DiscordSession) {
        self.session = session
    }

    static func isV4Carrier(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("dhc4:") || trimmed.hasPrefix("dhc4a:") || trimmed.hasPrefix("dhc4f:")
    }

    // MARK: - Vault Lifecycle (Fail-Closed)

    func unlockIfNeeded() {
        guard let me = store.me?.id, let uid = UInt64(me) else { return }
        if activeUserID == me, !vaultLocked, identity != nil { return }
        activeUserID = me
        vaultLocked = false
        lockError = nil

        guard crypto.isAvailable else {
            // Unbundled `swift run` has no XPC bundle; keep inactive without locking standard channels.
            return
        }

        let masterKey: Data
        switch Keychain.read(service: Keychain.privateV4MasterKeyService, account: me) {
        case .value(let data) where data.count == 32:
            masterKey = data
        case .value:
            vaultLocked = true
            lockError = "Corrupted 32-byte vault master key in Keychain (fail-closed)."
            onChange?(nil)
            return
        case .denied:
            vaultLocked = true
            lockError = "Keychain access denied — Private Mode paused (fail-closed)."
            onChange?(nil)
            return
        case .missing:
            guard let fresh = CryptoXPCClient.generateMasterKey(),
                  Keychain.setData(fresh, service: Keychain.privateV4MasterKeyService, account: me) else {
                vaultLocked = true
                lockError = "Could not store new 32-byte master key in Keychain."
                onChange?(nil)
                return
            }
            masterKey = fresh
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.crypto.openVault(userID: uid, masterKey: masterKey)
                self.identity = try await self.crypto.callEngine(
                    ["op": "identity_info"],
                    as: CryptoIdentityInfo.self
                )
                self.vaultLocked = false
                self.lockError = nil
                await self.subscribeTrackedPrivateGuilds()
                self.onChange?(nil)
            } catch {
                self.vaultLocked = true
                self.lockError = error.localizedDescription
                self.onChange?(nil)
            }
        }
    }

    func lock() {
        activeUserID = nil
        identity = nil
        summaries = [:]
        decryptedMessages = [:]
        decodedReels = [:]
        adminAudits = [:]
        channelAlerts = [:]
        composerPrivateToggle = []
        ingestedMessageIDs = []
        Task { [crypto] in
            await crypto.lockVault()
        }
        onChange?(nil)
    }

    private func subscribeTrackedPrivateGuilds() async {
        guard let scopes = try? await crypto.callEngine(
            ["op": "tracked_private_scopes"],
            as: CryptoTrackedScopes.self
        ) else { return }
        let guildIDs = scopes.guilds.map(String.init)
        if !guildIDs.isEmpty {
            session.ensureSubscribed(toGuilds: guildIDs)
        }
    }

    // MARK: - Scope & Mode Queries

    /// Resolves parent channel ID for threads (Threads inherit parent channel's MLS group with `thread_id` AAD).
    func effectiveGroupChannelID(for channelID: Snowflake) -> (groupChannelID: Snowflake, threadID: UInt64) {
        guard let ch = store.channel(channelID) else { return (channelID, 0) }
        if ch.isThread, let parentID = ch.parentId {
            return (parentID, UInt64(channelID) ?? 0)
        }
        return (channelID, 0)
    }

    func summary(for channelID: Snowflake) -> CryptoGroupSummary? {
        summaries[channelID]
    }

    /// True if Private v4 mode is active for sending in `channelID` (across Tiers 1–4).
    func isChannelPrivate(_ channelID: Snowflake) -> Bool {
        if let s = summaries[channelID] {
            if s.requiresPrivateSend { return true }
            if s.active && composerPrivateToggle.contains(channelID) { return true }
            if s.active && s.policy?.privateModeLevel == .enforced { return true }
        }
        return false
    }

    /// Fail-closed check: returns true if plaintext sends MUST be blocked in `channelID`.
    func mustBlockPlaintext(in channelID: Snowflake) -> Bool {
        if vaultLocked { return true }
        if let s = summaries[channelID], s.requiresPrivateSend { return true }
        return false
    }

    func canSendEncrypted(in channelID: Snowflake) -> Bool {
        guard !vaultLocked, let s = summaries[channelID] else { return false }
        return s.active
    }

    func setOptionalPrivateMode(_ on: Bool, for channelID: Snowflake) {
        if on { composerPrivateToggle.insert(channelID) } else { composerPrivateToggle.remove(channelID) }
        onChange?(channelID)
    }

    func decryptedMessage(id: Snowflake, in channelID: Snowflake) -> CryptoStoredMessage? {
        let (groupCh, _) = effectiveGroupChannelID(for: channelID)
        return decryptedMessages[groupCh]?[id] ?? decryptedMessages[channelID]?[id]
    }

    func refreshSummary(for channelID: Snowflake) {
        guard !vaultLocked, identity != nil, let ch = store.channel(channelID) else { return }
        let (groupCh, threadID) = effectiveGroupChannelID(for: channelID)
        guard let chNum = UInt64(groupCh) else { return }
        let restricted = store.isRoleRestrictedChannel(channelID)
        var req: [String: Any] = [
            "op": "group_summary",
            "channel_id": chNum,
            "is_role_restricted": restricted,
        ]
        if let gid = ch.guildId.flatMap(UInt64.init) { req["guild_id"] = gid }
        guard let reqData = try? JSONSerialization.data(withJSONObject: req) else { return }

        Task { @MainActor [weak self] in
            guard let self else { return }
            if let summary = try? await self.crypto.callEngineData(reqData, as: CryptoGroupSummary.self) {
                self.summaries[channelID] = summary
                if summary.active {
                    await self.loadCachedHistory(groupChannelID: groupCh, threadID: threadID == 0 ? nil : threadID)
                    await self.runAdminAudit(channelID: groupCh, guildID: ch.guildId)
                }
                self.onChange?(channelID)
            }
        }
    }

    /// Tier B Bootstrap: fetches the single pinned `ChannelCheckpoint` / `GuildAnchor` (`GET /channels/{id}/pins`, 1 call).
    func bootstrapFromPins(in channelID: Snowflake) {
        guard !vaultLocked, identity != nil, let ch = store.channel(channelID) else { return }
        let founderHint = expectedFounderID(for: ch)
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let pins = try? await self.session.rest.pins(in: channelID) else { return }
            for msg in pins where Self.isV4Carrier(msg.content) {
                self.checkpointPinMessageIDs[channelID] = msg.id
                await self.ingestAsync(msg, expectedFounderOverride: founderHint)
            }
            self.refreshSummary(for: channelID)
        }
    }

    // MARK: - Tier 1–4 Setup & Governance Actions

    /// Post our signed Hybrid-PQ MLS `KeyPackage` (`0x42`) into `channelID` to start Tier 1 DM or join Tier 2–4.
    func postKeyPackage(in channelID: Snowflake, carrier: CryptoCarrierMode = .denseText) async throws {
        let kp: CryptoEncodedCarrier = try await crypto.callEngine(
            ["op": "create_key_package", "carrier": carrier.rawValue],
            as: CryptoEncodedCarrier.self
        )
        _ = try await postCarrier(kp, to: channelID)
    }

    /// Tier 1 (1:1 DM): Accept a peer's incoming `KeyPackage` and establish Epoch 1 PQ-MLS DM group.
    func acceptDMRequest(in channelID: Snowflake, pending: CryptoPendingKeyPackage,
                         carrier: CryptoCarrierMode = .denseText) async throws {
        guard let chNum = UInt64(channelID) else { throw CryptoClientError.remoteError("invalid channel") }
        let mut: CryptoMutationOutput = try await crypto.callEngine([
            "op": "create_dm_group",
            "channel_id": chNum,
            "peer_user_id": pending.userID,
            "peer_key_package_b64": pending.keyPackageBase64,
            "carrier": carrier.rawValue,
        ], as: CryptoMutationOutput.self)
        if let welcome = mut.welcome {
            _ = try await postCarrier(welcome, to: channelID)
        }
        refreshSummary(for: channelID)
    }

    /// Tier 2 (Group DM) or Tier 3 (Server Channel): Initialize Epoch 0 MLS group with caller as founding Admin.
    /// For Tier 3, UI enforces Discord `Administrator` (or Server Owner) eligibility.
    func enableManagedPrivate(
        in channelID: Snowflake,
        privateMode: CryptoPrivateMode = .enforced,
        carrier: CryptoCarrierMode = .denseText,
        flags: UInt16 = CryptoKitInfo.defaultPolicyFlags
    ) async throws {
        guard let ch = store.channel(channelID), let chNum = UInt64(channelID) else {
            throw CryptoClientError.remoteError("channel not found")
        }
        let tier: CryptoTier
        let guildNum: UInt64
        let restricted: Bool
        if ch.kind == .groupDM {
            tier = .groupDM
            guildNum = 0
            restricted = false
        } else if let gid = ch.guildId, let gNum = UInt64(gid) {
            guard store.isAdministrator(in: gid) else {
                throw CryptoClientError.remoteError("Only a Discord Administrator or Server Owner can initialize Private Channel mode.")
            }
            tier = .channel
            guildNum = gNum
            restricted = store.isRoleRestrictedChannel(channelID)
        } else {
            throw CryptoClientError.remoteError("Unsupported channel type for managed private mode.")
        }

        let out: CryptoBootstrapOutput = try await crypto.callEngine([
            "op": "create_managed_group",
            "tier": tier.rawValue,
            "channel_id": chNum,
            "guild_id": guildNum,
            "is_role_restricted": restricted,
            "private_mode": privateMode.rawValue,
            "carrier": carrier.rawValue,
            "flags": flags,
        ], as: CryptoBootstrapOutput.self)

        try await postAndPinCheckpoint(out.checkpoint, in: channelID)
        refreshSummary(for: channelID)
    }

    /// Tier 4 (Entire Server Private by Default): Strictly Discord Server Owner ONLY!
    func enablePrivateServer(
        guildID: Snowflake,
        anchorChannelID: Snowflake,
        carrier: CryptoCarrierMode = .denseText,
        flags: UInt16 = CryptoKitInfo.defaultPolicyFlags
    ) async throws {
        guard store.isServerOwner(in: guildID),
              let meID = store.me?.id.snowflakeValue,
              let gNum = UInt64(guildID),
              let anchorNum = UInt64(anchorChannelID) else {
            throw CryptoClientError.remoteError("Only the Discord Server Owner can enable Tier 4 Private Server mode.")
        }
        let out: CryptoBootstrapOutput = try await crypto.callEngine([
            "op": "create_guild_root",
            "guild_id": gNum,
            "anchor_channel_id": anchorNum,
            "guild_owner_id": meID,
            "carrier": carrier.rawValue,
            "flags": flags,
        ], as: CryptoBootstrapOutput.self)

        try await postAndPinCheckpoint(out.checkpoint, in: anchorChannelID)
        session.ensureSubscribed(toGuilds: [guildID])
        refreshSummary(for: anchorChannelID)
    }

    /// Cryptographic Admin: Admit 1..N pending `KeyPackage`s in ONE single Commit + single Welcome!
    func admitMembers(in channelID: Snowflake, pending: [CryptoPendingKeyPackage]) async throws {
        guard !pending.isEmpty, let chNum = UInt64(channelID) else { return }
        let mut: CryptoMutationOutput = try await crypto.callEngine([
            "op": "admit_members",
            "channel_id": chNum,
            "key_packages_b64": pending.map(\.keyPackageBase64),
        ], as: CryptoMutationOutput.self)
        _ = try await postCarrier(mut.commit, to: channelID)
        if let welcome = mut.welcome {
            _ = try await postCarrier(welcome, to: channelID)
        }
        if let cp = mut.checkpoint {
            try? await postAndPinCheckpoint(cp, in: channelID)
        }
        refreshSummary(for: channelID)
    }

    /// Cryptographic Admin (or Tier 1 peer/self): Remove a member (all devices or specific device) and rotate epoch keys!
    func removeMember(in channelID: Snowflake, userID: UInt64, deviceIDHex: String? = nil) async throws {
        guard let chNum = UInt64(channelID) else { return }
        var req: [String: Any] = [
            "op": "remove_member",
            "channel_id": chNum,
            "target_user_id": userID,
        ]
        if let dev = deviceIDHex { req["target_device_id_hex"] = dev }
        let mut: CryptoMutationOutput = try await crypto.callEngine(req, as: CryptoMutationOutput.self)
        _ = try await postCarrier(mut.commit, to: channelID)
        if let cp = mut.checkpoint {
            try? await postAndPinCheckpoint(cp, in: channelID)
        }
        channelAlerts[channelID] = nil
        refreshSummary(for: channelID)
    }

    /// Cryptographic Admin: Update carrier (DenseText / Ascii85), private mode, flags, or promote/demote cryptographic Admins.
    func updatePolicy(
        in channelID: Snowflake,
        privateMode: CryptoPrivateMode? = nil,
        carrier: CryptoCarrierMode? = nil,
        flags: UInt16? = nil,
        promoteUserIDs: [UInt64] = [],
        demoteUserIDs: [UInt64] = []
    ) async throws {
        guard let chNum = UInt64(channelID) else { return }
        var req: [String: Any] = [
            "op": "update_policy",
            "channel_id": chNum,
            "promote_admin_user_ids": promoteUserIDs,
            "demote_admin_user_ids": demoteUserIDs,
        ]
        if let pm = privateMode { req["private_mode"] = pm.rawValue }
        if let c = carrier { req["carrier"] = c.rawValue }
        if let f = flags { req["flags"] = f }
        let mut: CryptoMutationOutput = try await crypto.callEngine(req, as: CryptoMutationOutput.self)
        _ = try await postCarrier(mut.commit, to: channelID)
        if let cp = mut.checkpoint {
            try? await postAndPinCheckpoint(cp, in: channelID)
        }
        refreshSummary(for: channelID)
    }

    /// Any group member: manually trigger a PCS leaf key rotation Commit.
    func rotateMyKeys(in channelID: Snowflake) async throws {
        guard let chNum = UInt64(channelID) else { return }
        let commit: CryptoEncodedCarrier = try await crypto.callEngine(
            ["op": "self_pcs_update", "channel_id": chNum],
            as: CryptoEncodedCarrier.self
        )
        _ = try await postCarrier(commit, to: channelID)
        refreshSummary(for: channelID)
    }

    // MARK: - Encrypt & Send (All 4 Tiers)

    func encryptAndSendText(
        _ text: String,
        in channelID: Snowflake,
        hasQuotedReply: Bool = false
    ) async throws {
        guard !vaultLocked else {
            throw CryptoClientError.locked(lockError ?? "Encrypted vault is locked")
        }
        let (groupCh, threadID) = effectiveGroupChannelID(for: channelID)
        guard let chNum = UInt64(groupCh) else { throw CryptoClientError.remoteError("invalid channel") }
        let ch = store.channel(channelID)
        let restricted = store.isRoleRestrictedChannel(channelID)
        let bodyData = Data(text.utf8)

        var req: [String: Any] = [
            "op": "encrypt_message",
            "channel_id": chNum,
            "thread_id": threadID,
            "is_role_restricted": restricted,
            "kind": CryptoInnerKind.text.rawValue,
            "body_b64": bodyData.base64EncodedString(),
            "has_quoted_reply": hasQuotedReply,
        ]
        if let gid = ch?.guildId.flatMap(UInt64.init) { req["guild_id"] = gid }

        let out: CryptoOutgoingOutput = try await crypto.callEngine(req, as: CryptoOutgoingOutput.self)
        let sentID = try await postCarrier(out.carrier, to: channelID)

        if let sentID, let msgNum = UInt64(sentID) {
            _ = try? await crypto.callEngineRaw([
                "op": "record_sent_message",
                "channel_id": chNum,
                "thread_id": threadID,
                "message_id": msgNum,
                "kind": CryptoInnerKind.text.rawValue,
                "body_b64": bodyData.base64EncodedString(),
            ])
            await loadCachedHistory(groupChannelID: groupCh, threadID: threadID == 0 ? nil : threadID)
            onChange?(channelID)
        }
        if let pcsCommit = out.pcsUpdateCommit {
            _ = try? await postCarrier(pcsCommit, to: groupCh)
        }
    }

    // MARK: - Gateway Ingestion & Deletion

    func ingest(_ message: Message) {
        guard !vaultLocked, identity != nil, Self.isV4Carrier(message.content) else { return }
        guard ingestedMessageIDs.insert(message.id).inserted else { return }
        Task { @MainActor [weak self] in
            await self?.ingestAsync(message, expectedFounderOverride: nil)
        }
    }

    func scan(channelID: Snowflake) {
        refreshSummary(for: channelID)
        guard let msgs = store.messages(in: channelID) else { return }
        for m in msgs where Self.isV4Carrier(m.content) {
            ingest(m)
        }
    }

    func handleDeleted(channelID: Snowflake, ids: [Snowflake]) {
        let (groupCh, _) = effectiveGroupChannelID(for: channelID)
        for id in ids {
            ingestedMessageIDs.remove(id)
            decryptedMessages[groupCh]?[id] = nil
            decryptedMessages[channelID]?[id] = nil
            decodedReels[id] = nil
        }
        guard !vaultLocked, identity != nil, let chNum = UInt64(groupCh) else { return }
        let nums = ids.compactMap(UInt64.init)
        guard !nums.isEmpty else { return }
        let payload: [String: Any] = [
            "op": "delete_cached_messages",
            "channel_id": chNum,
            "message_ids": nums,
        ]
        guard let reqData = try? JSONSerialization.data(withJSONObject: payload) else { return }
        Task { [crypto] in
            _ = try? await crypto.callEngineRawData(reqData)
        }
    }

    func handleGroupDMRecipientRemoved(channelID: Snowflake, removedUserID: Snowflake) {
        guard let summary = summaries[channelID], summary.active, summary.isLocalAdmin,
              let uid = UInt64(removedUserID),
              summary.members.contains(where: { $0.userID == uid }) else { return }
        let name = store.user(removedUserID)?.displayName ?? removedUserID
        channelAlerts[channelID] = "\(name) left this Group DM — open Private Security to remove their key & rotate the epoch."
        onChange?(channelID)
    }

    func handleRolesUpdated(guildID: Snowflake) {
        for (chID, summary) in summaries where summary.guildID == UInt64(guildID) && summary.active {
            Task { @MainActor [weak self] in
                await self?.runAdminAudit(channelID: chID, guildID: guildID)
                self?.onChange?(chID)
            }
        }
    }

    // MARK: - Internals

    private func ingestAsync(_ message: Message, expectedFounderOverride: UInt64?) async {
        let (groupCh, threadID) = effectiveGroupChannelID(for: message.channelId)
        guard let chNum = UInt64(groupCh),
              let msgNum = UInt64(message.id),
              let authorNum = UInt64(message.author.id) else { return }

        let ch = store.channel(message.channelId)
        let restricted = store.isRoleRestrictedChannel(message.channelId)
        let founderHint = expectedFounderOverride ?? ch.flatMap(expectedFounderID(for:))

        var attachmentB64: String?
        if message.content.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("dhc4f:"),
           let att = message.attachments.first,
           let req = MediaRequest.attachment(att.url),
           let (data, resp) = try? await SecureSession.media.session.data(for: req),
           let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
            attachmentB64 = data.base64EncodedString()
        }

        var payload: [String: Any] = [
            "op": "process_incoming",
            "channel_id": chNum,
            "thread_id": threadID,
            "message_id": msgNum,
            "author_user_id": authorNum,
            "content": message.content,
            "is_role_restricted": restricted,
        ]
        if let gid = ch?.guildId.flatMap(UInt64.init) { payload["guild_id"] = gid }
        if let attB64 = attachmentB64 { payload["attachment_b64"] = attB64 }
        if let f = founderHint { payload["expected_founder_user_id"] = f }

        guard let result = try? await crypto.callEngineRaw(payload),
              let eventName = result["event"] as? String else { return }

        switch eventName {
        case "decrypted":
            if let data = try? JSONSerialization.data(withJSONObject: result),
               let stored = try? JSONDecoder().decode(CryptoStoredMessage.self, from: data) {
                decryptedMessages[groupCh, default: [:]][message.id] = stored
                if stored.kind == CryptoInnerKind.reelManifest.rawValue {
                    await decodeReelManifest(messageID: message.id, rawManifest: stored.bodyData)
                } else if let text = stored.textBody,
                          message.author.id != store.me?.id,
                          store.localDecryptedMentionsMe(text: text, in: message.channelId) {
                    onLocalMentionNotification?(message, text)
                }
                onChange?(message.channelId)
            }
        case "key_package_received", "commit_applied", "welcome_joined", "checkpoint_verified":
            refreshSummary(for: message.channelId)
            if eventName == "checkpoint_verified", let gid = ch?.guildId {
                session.ensureSubscribed(toGuilds: [gid])
            }
        case "unauthorized_commit_rejected":
            let who = store.user(message.author.id)?.displayName ?? message.author.id
            channelAlerts[message.channelId] =
                "Blocked unauthorized commit from \(who) (not a cryptographic Admin — possible Discord role tampering)."
            onChange?(message.channelId)
        default:
            break
        }
    }

    private func decodeReelManifest(messageID: Snowflake, rawManifest: Data) async {
        guard let manifest = try? await crypto.callReel([
            "op": "decode_manifest",
            "manifest_b64": rawManifest.base64EncodedString(),
        ], as: CryptoReelManifest.self) else { return }
        decodedReels[messageID] = manifest
    }

    private func loadCachedHistory(groupChannelID: Snowflake, threadID: UInt64?) async {
        guard let chNum = UInt64(groupChannelID) else { return }
        var req: [String: Any] = ["op": "cached_messages", "channel_id": chNum]
        if let threadID { req["thread_id"] = threadID }
        guard let list = try? await crypto.callEngine(req, as: [CryptoStoredMessage].self) else { return }
        var map = decryptedMessages[groupChannelID] ?? [:]
        for item in list {
            let idStr = String(item.messageID)
            map[idStr] = item
            if item.kind == CryptoInnerKind.reelManifest.rawValue, decodedReels[idStr] == nil {
                await decodeReelManifest(messageID: idStr, rawManifest: item.bodyData)
            }
        }
        decryptedMessages[groupChannelID] = map
    }

    private func runAdminAudit(channelID: Snowflake, guildID: Snowflake?) async {
        guard let gid = guildID, let chNum = UInt64(channelID) else { return }
        let discordAdmins = store.knownDiscordAdminIDs(in: gid).compactMap(UInt64.init)
        guard !discordAdmins.isEmpty else { return }
        if let audit = try? await crypto.callEngine([
            "op": "audit_discord_admins",
            "channel_id": chNum,
            "discord_admin_user_ids": discordAdmins,
        ], as: CryptoAdminAudit.self) {
            adminAudits[channelID] = audit
            if !audit.rogueDiscordAdmins.isEmpty {
                channelAlerts[channelID] =
                    "Discord modified Administrator roles — cryptographic admins unchanged. Review in Private Security."
            } else if !audit.demotedCryptoAdmins.isEmpty, summaries[channelID]?.isLocalAdmin == true {
                channelAlerts[channelID] =
                    "A cryptographic Admin lost their Discord Administrator role — demote & rotate keys in Private Security."
            }
        }
    }

    private func expectedFounderID(for channel: Channel) -> UInt64? {
        if let gid = channel.guildId, let owner = store.guilds[gid]?.ownerId {
            return UInt64(owner)
        }
        if channel.kind == .groupDM, let owner = channel.ownerId {
            return UInt64(owner)
        }
        return nil
    }

    private func postCarrier(_ carrier: CryptoEncodedCarrier, to channelID: Snowflake) async throws -> Snowflake? {
        try await session.rest.waitForMessageSlot(in: channelID)
        var files: [UploadFile] = []
        if let att = carrier.attachmentData {
            files = [UploadFile(name: "encrypted.bin", data: att, contentType: "application/octet-stream")]
        }
        let nonce = String(UInt64.random(in: 1...UInt64.max))
        return try await session.rest.sendMessage(carrier.content, to: channelID, nonce: nonce, files: files)
    }

    /// Posts a signed `ChannelCheckpoint` (`0x45`), pins it, and unpins the previous checkpoint
    /// so Private Mode uses at most 1 of Discord's 50 channel pins.
    private func postAndPinCheckpoint(_ checkpoint: CryptoEncodedCarrier, in channelID: Snowflake) async throws {
        guard let msgID = try await postCarrier(checkpoint, to: channelID) else { return }
        guard store.canPinMessages(in: channelID) else { return }
        let oldPin = checkpointPinMessageIDs[channelID]
        try? await session.rest.pinMessage(msgID, in: channelID)
        checkpointPinMessageIDs[channelID] = msgID
        if let oldPin, oldPin != msgID {
            try? await session.rest.unpinMessage(oldPin, in: channelID)
        }
    }
}
