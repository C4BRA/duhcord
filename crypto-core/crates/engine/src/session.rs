//! Unified 4-Tier MLS + Hybrid Post-Quantum Session Engine (`DuhcordEngine`).
//!
//! Covers:
//! - Tier 1: 1:1 DM private mode (bilateral MLS, max 2 users)
//! - Tier 2: Group DM private mode (founding Admin + signed policy)
//! - Tier 3: Server channel private mode + Threads (`thread_id` in encrypted inner envelope + AAD)
//! - Tier 4: Entire server private mode by default (Owner-founded Guild Root MLS Group +
//!   `MLS-Exporter("duhcord-channel-v4", ...)` per-channel forward-secret ratchets +
//!   automatic Tier 3 isolation for role-restricted channels + fail-closed policy pinning)

use crate::{
    carrier::{
        decode_carrier, encode_carrier, CarrierMode, DecodedCarrier, EncodedCarrier, FrameKind,
        InnerEnvelope, InnerKind,
    },
    policy::{
        compute_device_id, device_key_code, group_safety_number, AdminEntry, ChannelCheckpoint,
        ClientKind, DuhcordCredential, DuhcordIdentityProvider, DuhcordMlsRules, DuhcordPolicy,
        HostOs, PrivateModeLevel, SyncRequest, Tier, DEFAULT_PCS_DAY_CADENCE,
        DEFAULT_PCS_MSG_CADENCE, DEFAULT_POLICY_FLAGS, DUHCORD_POLICY_EXTENSION_TYPE,
        FEATURE_OPEN_VIDEO_HEVC,
    },
    reel::padme_len,
    vault::{
        ChannelRecord, EmptyPskStore, GuildSenderRatchet, IdentityRecord, PendingKeyPackage,
        PinnedGuildPolicy, StoredMessage, UploadJournal, VaultError, VaultMlsStorage,
        VaultPersistence, VaultSnapshot, MAX_SKIPPED_GUILD_KEYS,
    },
};
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    ChaCha20Poly1305, Key, Nonce,
};
use duhcord_mls_pq::{DuhcordCryptoProvider, DUHCORD_CIPHER_SUITE};
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use hkdf::Hkdf;
use mls_rs::{
    client_builder::{
        BaseConfig, IntoConfigOutput, WithCryptoProvider, WithGroupStateStorage,
        WithIdentityProvider, WithKeyPackageRepo, WithMlsRules, WithPskStore,
    },
    group::ReceivedMessage,
    Client, ExtensionList, MlsMessage, ProtocolVersion,
};
use mls_rs_core::{
    crypto::{SignaturePublicKey, SignatureSecretKey},
    identity::SigningIdentity,
};
use serde::{Deserialize, Serialize};
use sha2::Sha256;
use std::{
    collections::BTreeSet,
    path::PathBuf,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use zeroize::{Zeroize, Zeroizing};

/// Maximum acceptable clock skew between inner `sent_at` and Discord Snowflake timestamp (10 min).
const DELAY_WARNING_SECONDS: u64 = 600;

/// Discord Snowflake epoch (2015-01-01T00:00:00.000Z in ms).
const DISCORD_EPOCH_MS: u64 = 1_420_070_400_000;

/// Maximum forward ratchet jump allowed for out-of-order Tier 4 messages.
const MAX_GUILD_RATCHET_SKIP: u32 = 64;

type DuhcordClientConfig = IntoConfigOutput<
    WithMlsRules<
        DuhcordMlsRules,
        WithPskStore<
            EmptyPskStore,
            WithKeyPackageRepo<
                VaultMlsStorage,
                WithGroupStateStorage<
                    VaultMlsStorage,
                    WithIdentityProvider<
                        DuhcordIdentityProvider,
                        WithCryptoProvider<DuhcordCryptoProvider, BaseConfig>,
                    >,
                >,
            >,
        >,
    >,
>;

#[derive(Debug, thiserror::Error)]
pub enum EngineError {
    #[error("vault error: {0}")]
    Vault(#[from] VaultError),
    #[error("MLS protocol error: {0}")]
    Mls(String),
    #[error("policy error: {0}")]
    Policy(String),
    #[error("invalid wire carrier or frame: {0}")]
    Wire(&'static str),
    #[error("channel {0} has no active MLS group")]
    GroupNotFound(u64),
    #[error("guild {0} has no active Tier 4 Guild Root group")]
    GuildRootNotFound(u64),
    #[error("unauthorized action: {0}")]
    Unauthorized(&'static str),
    #[error("role-restricted channel {0} requires an isolated Tier 3 MLS group")]
    RoleRestrictedRequiresTier3(u64),
    #[error("Tier 4 guild {0} enforces private mode — plaintext blocked (fail-closed)")]
    FailClosedPrivateRequired(u64),
    #[error("crypto error: {0}")]
    Crypto(&'static str),
}

/// Public summary of local device identity.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IdentityInfo {
    pub user_id: u64,
    pub device_id_hex: String,
    pub public_key_hex: String,
    pub key_code: String,
    pub client: ClientKind,
    pub host: HostOs,
    pub features: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct MemberSummary {
    pub leaf_index: u32,
    pub user_id: u64,
    pub device_id_hex: String,
    pub public_key_hex: String,
    pub key_code: String,
    pub client: ClientKind,
    pub host: HostOs,
    pub features: u16,
    pub is_admin: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GroupSummary {
    pub active: bool,
    pub channel_id: u64,
    pub guild_id: u64,
    pub tier: Option<Tier>,
    pub group_id_hex: Option<String>,
    pub epoch: u64,
    pub safety_number: Option<String>,
    pub policy: Option<DuhcordPolicy>,
    pub members: Vec<MemberSummary>,
    pub pending_requests: Vec<PendingKeyPackage>,
    pub all_support_hevc: bool,
    pub effective_features: u16,
    pub requires_private_send: bool,
    pub needs_pcs_update: bool,
    pub is_local_admin: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct AdminAuditResult {
    /// Users Discord claims have `Administrator` who are NOT in cryptographic `DuhcordPolicy.admin_keys`.
    pub rogue_discord_admins: Vec<u64>,
    /// Cryptographic Admins who lost Discord `Administrator` (prompt remaining Admins to Demote + Remove).
    pub demoted_crypto_admins: Vec<u64>,
}

/// Output from an MLS structural operation (admit, remove, policy update).
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GroupMutationOutput {
    pub commit: EncodedCarrier,
    pub welcome: Option<EncodedCarrier>,
    pub checkpoint: Option<EncodedCarrier>,
    pub new_epoch: u64,
    pub safety_number: String,
}

/// Output from encrypting an outgoing application message.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct OutgoingMessageOutput {
    pub carrier: EncodedCarrier,
    /// Optional lazy PCS self-`Update` Commit to post right before or after if cadence elapsed.
    pub pcs_update_commit: Option<EncodedCarrier>,
}

/// High-level event emitted by `process_incoming`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "event", rename_all = "snake_case")]
pub enum IncomingEvent {
    NotEncrypted,
    NeedsAttachment {
        expected_sha256_hex: String,
    },
    Decrypted(StoredMessage),
    KeyPackageReceived {
        user_id: u64,
        device_id_hex: String,
        key_code: String,
        client: ClientKind,
    },
    CommitApplied {
        channel_id: u64,
        new_epoch: u64,
        safety_number: String,
    },
    CommitIgnored {
        reason: String,
    },
    UnauthorizedCommitRejected {
        channel_id: u64,
        author_user_id: u64,
        reason: String,
    },
    WelcomeJoined {
        channel_id: u64,
        tier: Tier,
        epoch: u64,
        safety_number: String,
    },
    WelcomeNotForUs,
    CheckpointVerified {
        channel_id: u64,
        guild_id: u64,
        tier: Tier,
        epoch: u64,
        signer_user_id: u64,
        pinned_fail_closed: bool,
    },
    SyncRequestReceived {
        requester_user_id: u64,
        known_epoch: u64,
    },
    DecryptFailed {
        reason: String,
    },
}

pub struct DuhcordEngine {
    persistence: VaultPersistence,
    snapshot: VaultSnapshot,
    mls_storage: VaultMlsStorage,
    signing_key: SigningKey,
    credential: DuhcordCredential,
    client: Client<DuhcordClientConfig>,
}

impl DuhcordEngine {
    /// Open (or create on first run) an encrypted vault for a Discord account.
    /// Fails closed if an existing vault file is corrupt or the master key is wrong!
    pub fn open(
        vault_path: Option<PathBuf>,
        mut master_key: [u8; 32],
        user_id: u64,
        client_kind: ClientKind,
        host: HostOs,
        features: u16,
    ) -> Result<Self, EngineError> {
        if user_id == 0 {
            master_key.zeroize();
            return Err(EngineError::Policy("user_id must be nonzero".into()));
        }
        let persistence = match vault_path {
            Some(p) => VaultPersistence::on_disk(p, master_key),
            None => VaultPersistence::in_memory(master_key),
        };
        master_key.zeroize();

        let snapshot = match persistence.load_if_exists()? {
            Some(existing) => {
                if existing.identity.user_id != user_id {
                    return Err(EngineError::Policy(
                        "vault belongs to a different Discord account".into(),
                    ));
                }
                existing
            }
            None => {
                let mut seed = Zeroizing::new([0u8; 32]);
                getrandom::fill(seed.as_mut())
                    .map_err(|e| EngineError::Vault(VaultError::Random(e.to_string())))?;
                let snap = VaultSnapshot::new(IdentityRecord {
                    user_id,
                    ed25519_seed: *seed,
                    client: client_kind,
                    host,
                    features,
                });
                persistence.save(&snap)?;
                snap
            }
        };

        let signing_key = SigningKey::from_bytes(&snapshot.identity.ed25519_seed);
        let pk_bytes = signing_key.verifying_key().to_bytes();
        let credential = DuhcordCredential::new(
            snapshot.identity.user_id,
            &pk_bytes,
            snapshot.identity.client,
            snapshot.identity.host,
            snapshot.identity.features,
        );
        let mls_storage = VaultMlsStorage::from_data(snapshot.mls.clone());
        let client = build_mls_client(&signing_key, &credential, mls_storage.clone());

        Ok(Self {
            persistence,
            snapshot,
            mls_storage,
            signing_key,
            credential,
            client,
        })
    }

    pub fn identity_info(&self) -> IdentityInfo {
        let pk = self.signing_key.verifying_key().to_bytes();
        IdentityInfo {
            user_id: self.credential.user_id,
            device_id_hex: hex::encode(self.credential.device_id),
            public_key_hex: hex::encode(pk),
            key_code: device_key_code(self.credential.user_id, &pk),
            client: self.credential.client,
            host: self.credential.host,
            features: self.credential.features,
        }
    }

    fn my_pk(&self) -> [u8; 32] {
        self.signing_key.verifying_key().to_bytes()
    }

    fn save(&mut self) -> Result<(), EngineError> {
        self.snapshot.mls = self.mls_storage.snapshot()?;
        self.persistence.save(&self.snapshot)?;
        Ok(())
    }

    /// Generate a fresh signed Hybrid-PQ MLS `KeyPackage` ready to post on Discord (`0x42`).
    pub fn create_key_package(
        &mut self,
        carrier: CarrierMode,
    ) -> Result<EncodedCarrier, EngineError> {
        let kp_msg = self
            .client
            .generate_key_package_message(ExtensionList::new(), ExtensionList::new(), None)
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        let bytes = kp_msg
            .to_bytes()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        self.save()?;
        Ok(encode_carrier(carrier, FrameKind::KeyPackage, &bytes))
    }

    // -----------------------------------------------------------------------
    // Tier 1: 1:1 DM Private Mode
    // -----------------------------------------------------------------------

    /// Initialize a Tier 1 1:1 DM MLS group with a peer's received `KeyPackage` bytes.
    /// Returns the `Welcome` carrier to send to the peer (who joins at Epoch 1).
    pub fn create_dm_group(
        &mut self,
        channel_id: u64,
        peer_user_id: u64,
        peer_key_package_bytes: &[u8],
        carrier: CarrierMode,
    ) -> Result<GroupMutationOutput, EngineError> {
        if peer_user_id == 0 || peer_user_id == self.credential.user_id {
            return Err(EngineError::Policy("invalid DM peer user_id".into()));
        }
        let kp_msg = MlsMessage::from_bytes(peer_key_package_bytes)
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        let kp = kp_msg
            .as_key_package()
            .ok_or(EngineError::Wire("expected MLS KeyPackage"))?;
        let (peer_cred, _) = DuhcordCredential::from_signing_identity(kp.signing_identity())
            .ok_or(EngineError::Wire("invalid peer DuhcordCredential"))?;
        if peer_cred.user_id != peer_user_id {
            return Err(EngineError::Unauthorized(
                "KeyPackage user_id does not match expected DM peer",
            ));
        }

        let policy = DuhcordPolicy {
            tier: Tier::Dm,
            guild_id: 0,
            channel_id,
            private_mode: PrivateModeLevel::Enforced,
            carrier,
            flags: DEFAULT_POLICY_FLAGS,
            pcs_msg_cadence: DEFAULT_PCS_MSG_CADENCE,
            pcs_day_cadence: DEFAULT_PCS_DAY_CADENCE,
            admin_keys: Vec::new(),
        };
        policy
            .validate()
            .map_err(|e| EngineError::Policy(e.to_string()))?;

        let group_id = random_group_id()?;
        let mut group = self
            .client
            .create_group_with_id(
                group_id.clone(),
                policy.to_extension_list(),
                ExtensionList::new(),
                None,
            )
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let commit_out = group
            .commit_builder()
            .add_member(kp_msg)
            .map_err(|e| EngineError::Mls(e.to_string()))?
            .build()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .apply_pending_commit()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .write_to_storage()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let commit_bytes = commit_out
            .commit_message()
            .to_bytes()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        let welcome_bytes = commit_out
            .welcome_messages()
            .first()
            .ok_or_else(|| EngineError::Mls("missing Welcome message".into()))?
            .to_bytes()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let safety_number = compute_group_safety_number(&group)?;
        let new_epoch = group.current_epoch();

        self.snapshot.channels.insert(
            channel_id,
            ChannelRecord {
                channel_id,
                guild_id: 0,
                tier: Tier::Dm,
                group_id,
                is_role_restricted: false,
                pinned_policy: policy,
                last_checkpoint: None,
                msgs_since_pcs: 0,
                last_pcs_unix: now_unix(),
                pending_key_packages: Vec::new(),
                adopted_epoch_commits: Default::default(),
            },
        );
        self.save()?;

        Ok(GroupMutationOutput {
            commit: encode_carrier(carrier, FrameKind::Commit, &commit_bytes),
            welcome: Some(encode_carrier(carrier, FrameKind::Welcome, &welcome_bytes)),
            checkpoint: None,
            new_epoch,
            safety_number,
        })
    }

    // -----------------------------------------------------------------------
    // Tiers 2 & 3: Managed Group DM / Server Channel Private Mode
    // -----------------------------------------------------------------------

    /// Initialize an Epoch 0 MLS group for Tier 2 (Group DM) or Tier 3 (Server Channel).
    /// Caller becomes the founding cryptographic Admin. Returns the signed `ChannelCheckpoint` (`0x45`) to pin.
    #[allow(clippy::too_many_arguments)]
    pub fn create_managed_group(
        &mut self,
        tier: Tier,
        channel_id: u64,
        guild_id: u64,
        is_role_restricted: bool,
        private_mode: PrivateModeLevel,
        carrier: CarrierMode,
        flags: u16,
    ) -> Result<(EncodedCarrier, String), EngineError> {
        if !matches!(tier, Tier::GroupDm | Tier::Channel) {
            return Err(EngineError::Policy(
                "create_managed_group only supports Tier 2 (GroupDm) or Tier 3 (Channel)".into(),
            ));
        }
        let policy = DuhcordPolicy {
            tier,
            guild_id: if tier == Tier::GroupDm { 0 } else { guild_id },
            channel_id,
            private_mode,
            carrier,
            flags,
            pcs_msg_cadence: DEFAULT_PCS_MSG_CADENCE,
            pcs_day_cadence: DEFAULT_PCS_DAY_CADENCE,
            admin_keys: vec![AdminEntry {
                user_id: self.credential.user_id,
                ed25519_pk: self.my_pk(),
            }],
        };
        policy
            .validate()
            .map_err(|e| EngineError::Policy(e.to_string()))?;

        let group_id = random_group_id()?;
        let mut group = self
            .client
            .create_group_with_id(
                group_id.clone(),
                policy.to_extension_list(),
                ExtensionList::new(),
                None,
            )
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .write_to_storage()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let epoch_auth = group_epoch_auth(&group)?;
        let cp = ChannelCheckpoint::sign(
            group_id.clone(),
            group.current_epoch(),
            epoch_auth,
            self.credential.user_id,
            &self.signing_key,
            policy.clone(),
        )
        .map_err(|e| EngineError::Policy(e.to_string()))?;
        let cp_carrier = encode_carrier(carrier, FrameKind::ChannelCheckpoint, &cp.encode());
        let safety_number = compute_group_safety_number(&group)?;

        self.snapshot.channels.insert(
            channel_id,
            ChannelRecord {
                channel_id,
                guild_id: policy.guild_id,
                tier,
                group_id,
                is_role_restricted,
                pinned_policy: policy,
                last_checkpoint: Some(cp),
                msgs_since_pcs: 0,
                last_pcs_unix: now_unix(),
                pending_key_packages: Vec::new(),
                adopted_epoch_commits: Default::default(),
            },
        );
        self.save()?;
        Ok((cp_carrier, safety_number))
    }

    // -----------------------------------------------------------------------
    // Tier 4: Entire Server Private Mode by Default (Server Owner Only!)
    // -----------------------------------------------------------------------

    /// Initialize a Tier 4 Server-Wide Private Root MLS group.
    /// STRICTLY enforces `self.user_id == guild_owner_id` (only the Discord Server Owner
    /// may found Tier 4; they can then promote trusted Discord `Administrator`s).
    /// Pins `PinnedGuildPolicy` fail-closed and returns the signed `GuildAnchor` (`0x45`) to pin.
    pub fn create_guild_root(
        &mut self,
        guild_id: u64,
        anchor_channel_id: u64,
        guild_owner_id: u64,
        carrier: CarrierMode,
        flags: u16,
    ) -> Result<(EncodedCarrier, String), EngineError> {
        if self.credential.user_id != guild_owner_id {
            return Err(EngineError::Unauthorized(
                "only the Discord Server Owner may initialize Tier 4 Private Server mode",
            ));
        }
        let policy = DuhcordPolicy {
            tier: Tier::GuildRoot,
            guild_id,
            channel_id: anchor_channel_id,
            private_mode: PrivateModeLevel::Enforced,
            carrier,
            flags,
            pcs_msg_cadence: DEFAULT_PCS_MSG_CADENCE,
            pcs_day_cadence: DEFAULT_PCS_DAY_CADENCE,
            admin_keys: vec![AdminEntry {
                user_id: self.credential.user_id,
                ed25519_pk: self.my_pk(),
            }],
        };
        policy
            .validate()
            .map_err(|e| EngineError::Policy(e.to_string()))?;

        let group_id = random_group_id()?;
        let mut group = self
            .client
            .create_group_with_id(
                group_id.clone(),
                policy.to_extension_list(),
                ExtensionList::new(),
                None,
            )
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .write_to_storage()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let epoch_auth = group_epoch_auth(&group)?;
        let cp = ChannelCheckpoint::sign(
            group_id.clone(),
            group.current_epoch(),
            epoch_auth,
            self.credential.user_id,
            &self.signing_key,
            policy.clone(),
        )
        .map_err(|e| EngineError::Policy(e.to_string()))?;
        let cp_carrier = encode_carrier(carrier, FrameKind::ChannelCheckpoint, &cp.encode());
        let safety_number = compute_group_safety_number(&group)?;

        self.snapshot.channels.insert(
            anchor_channel_id,
            ChannelRecord {
                channel_id: anchor_channel_id,
                guild_id,
                tier: Tier::GuildRoot,
                group_id: group_id.clone(),
                is_role_restricted: false,
                pinned_policy: policy.clone(),
                last_checkpoint: Some(cp),
                msgs_since_pcs: 0,
                last_pcs_unix: now_unix(),
                pending_key_packages: Vec::new(),
                adopted_epoch_commits: Default::default(),
            },
        );
        self.snapshot.pinned_guilds.insert(
            guild_id,
            PinnedGuildPolicy {
                guild_id,
                anchor_channel_id,
                root_group_id: group_id,
                founder_owner_id: guild_owner_id,
                policy,
                epoch: 0,
                epoch_authenticator: epoch_auth,
            },
        );
        self.save()?;
        Ok((cp_carrier, safety_number))
    }

    // -----------------------------------------------------------------------
    // Cryptographic Admin Governance (Admit / Remove / Policy & Admin Updates / PCS)
    // -----------------------------------------------------------------------

    /// Admit 1..N devices into an active MLS group in ONE single Commit + single Welcome.
    /// Enforced cryptographically by `DuhcordMlsRules` (non-admin commits fail in Tiers 2-4).
    pub fn admit_members(
        &mut self,
        channel_id: u64,
        key_packages_bytes: &[Vec<u8>],
    ) -> Result<GroupMutationOutput, EngineError> {
        if key_packages_bytes.is_empty() {
            return Err(EngineError::Policy(
                "at least one KeyPackage required".into(),
            ));
        }
        let rec = self
            .snapshot
            .channels
            .get(&channel_id)
            .ok_or(EngineError::GroupNotFound(channel_id))?
            .clone();

        let mut group = self
            .client
            .load_group(&rec.group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let mut builder = group.commit_builder();
        let mut admitted_device_hexes = BTreeSet::new();
        for kp_raw in key_packages_bytes {
            let kp_msg =
                MlsMessage::from_bytes(kp_raw).map_err(|e| EngineError::Mls(e.to_string()))?;
            if let Some(kp) = kp_msg.as_key_package() {
                if let Some((cred, _)) =
                    DuhcordCredential::from_signing_identity(kp.signing_identity())
                {
                    admitted_device_hexes.insert(hex::encode(cred.device_id));
                }
            }
            builder = builder
                .add_member(kp_msg)
                .map_err(|e| EngineError::Mls(e.to_string()))?;
        }

        let commit_out = builder
            .build()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .apply_pending_commit()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .write_to_storage()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let out =
            self.finalize_mutation(channel_id, &group, commit_out, Some(&admitted_device_hexes))?;
        Ok(out)
    }

    /// Remove a user (all their devices, or one specific `device_id_hex`) with mandatory TreeKEM
    /// `UpdatePath` rotating the epoch secret immediately.
    pub fn remove_member(
        &mut self,
        channel_id: u64,
        target_user_id: u64,
        target_device_id_hex: Option<&str>,
    ) -> Result<GroupMutationOutput, EngineError> {
        let rec = self
            .snapshot
            .channels
            .get(&channel_id)
            .ok_or(EngineError::GroupNotFound(channel_id))?
            .clone();
        let mut group = self
            .client
            .load_group(&rec.group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let mut indices_to_remove = Vec::new();
        let mut removed_pks = BTreeSet::new();
        for member in group.roster().members_iter() {
            if let Some((cred, pk)) =
                DuhcordCredential::from_signing_identity(&member.signing_identity)
            {
                let matches_user = cred.user_id == target_user_id;
                let matches_dev = target_device_id_hex
                    .map(|h| h.eq_ignore_ascii_case(&hex::encode(cred.device_id)))
                    .unwrap_or(true);
                if matches_user && matches_dev {
                    indices_to_remove.push(member.index);
                    removed_pks.insert((cred.user_id, pk));
                }
            }
        }
        if indices_to_remove.is_empty() {
            return Err(EngineError::Policy(
                "target member not found in group".into(),
            ));
        }

        // If any removed leaf was also in `admin_keys`, atomically demote them in the same Commit!
        let mut policy = DuhcordPolicy::from_extension_list(&group.context().extensions)
            .map_err(|e| EngineError::Policy(e.to_string()))?;
        let orig_admin_len = policy.admin_keys.len();
        policy
            .admin_keys
            .retain(|a| !removed_pks.contains(&(a.user_id, a.ed25519_pk)));

        let mut builder = group.commit_builder();
        for idx in indices_to_remove {
            builder = builder
                .remove_member(idx)
                .map_err(|e| EngineError::Mls(e.to_string()))?;
        }
        if policy.admin_keys.len() != orig_admin_len {
            builder = builder
                .set_group_context_ext(policy.to_extension_list())
                .map_err(|e| EngineError::Mls(e.to_string()))?;
        }

        let commit_out = builder
            .build()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .apply_pending_commit()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .write_to_storage()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        // Prune any old Tier 4 sender ratchets for removed epoch
        if rec.tier == Tier::GuildRoot {
            self.prune_guild_ratchets(rec.guild_id, group.current_epoch());
        }

        self.finalize_mutation(channel_id, &group, commit_out, None)
    }

    /// Update channel/server policy and/or promote/demote cryptographic Admins.
    #[allow(clippy::too_many_arguments)]
    pub fn update_policy(
        &mut self,
        channel_id: u64,
        private_mode: Option<PrivateModeLevel>,
        carrier: Option<CarrierMode>,
        flags: Option<u16>,
        promote_admin_user_ids: &[u64],
        demote_admin_user_ids: &[u64],
    ) -> Result<GroupMutationOutput, EngineError> {
        let rec = self
            .snapshot
            .channels
            .get(&channel_id)
            .ok_or(EngineError::GroupNotFound(channel_id))?
            .clone();
        let mut group = self
            .client
            .load_group(&rec.group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let mut new_policy = DuhcordPolicy::from_extension_list(&group.context().extensions)
            .map_err(|e| EngineError::Policy(e.to_string()))?;

        if let Some(pm) = private_mode {
            new_policy.private_mode = pm;
        }
        if let Some(c) = carrier {
            new_policy.carrier = c;
        }
        if let Some(f) = flags {
            new_policy.flags = f;
        }

        // Promote active roster devices of specified user IDs
        for &uid in promote_admin_user_ids {
            let mut found = false;
            for member in group.roster().members_iter() {
                if let Some((cred, pk)) =
                    DuhcordCredential::from_signing_identity(&member.signing_identity)
                {
                    if cred.user_id == uid {
                        found = true;
                        let entry = AdminEntry {
                            user_id: uid,
                            ed25519_pk: pk,
                        };
                        if !new_policy.admin_keys.contains(&entry) {
                            new_policy.admin_keys.push(entry);
                        }
                    }
                }
            }
            if !found {
                return Err(EngineError::Policy(
                    "cannot promote user who is not yet a member of the MLS group".into(),
                ));
            }
        }

        // Demote specified user IDs
        if !demote_admin_user_ids.is_empty() {
            new_policy
                .admin_keys
                .retain(|a| !demote_admin_user_ids.contains(&a.user_id));
        }

        new_policy
            .validate()
            .map_err(|e| EngineError::Policy(e.to_string()))?;

        let commit_out = group
            .commit_builder()
            .set_group_context_ext(new_policy.to_extension_list())
            .map_err(|e| EngineError::Mls(e.to_string()))?
            .build()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .apply_pending_commit()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .write_to_storage()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        self.finalize_mutation(channel_id, &group, commit_out, None)
    }

    /// Perform a lazy human-triggered self-`Update` Commit (Post-Compromise Security leaf rotation).
    /// Allowed for ANY group member (even non-admins in Tiers 2-4).
    pub fn self_pcs_update(&mut self, channel_id: u64) -> Result<EncodedCarrier, EngineError> {
        let rec = self
            .snapshot
            .channels
            .get(&channel_id)
            .ok_or(EngineError::GroupNotFound(channel_id))?
            .clone();
        let mut group = self
            .client
            .load_group(&rec.group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        // Empty commit forces TreeKEM UpdatePath via DuhcordMlsRules::commit_options
        let commit_out = group
            .commit_builder()
            .build()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .apply_pending_commit()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        group
            .write_to_storage()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let commit_bytes = commit_out
            .commit_message()
            .to_bytes()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        if let Some(ch) = self.snapshot.channels.get_mut(&channel_id) {
            ch.msgs_since_pcs = 0;
            ch.last_pcs_unix = now_unix();
        }
        if rec.tier == Tier::GuildRoot {
            let epoch_auth = group_epoch_auth(&group)?;
            if let Some(pg) = self.snapshot.pinned_guilds.get_mut(&rec.guild_id) {
                pg.epoch = group.current_epoch();
                pg.epoch_authenticator = epoch_auth;
            }
            self.prune_guild_ratchets(rec.guild_id, group.current_epoch());
        }
        self.save()?;

        Ok(encode_carrier(
            rec.pinned_policy.carrier,
            FrameKind::Commit,
            &commit_bytes,
        ))
    }

    /// Join an MLS group from a received `Welcome` (`0x44`) payload.
    /// Validates expected tier/guild/founder constraints before persisting.
    pub fn join_from_welcome(
        &mut self,
        channel_id: u64,
        welcome_bytes: &[u8],
        expected_tier: Option<Tier>,
        expected_guild_id: Option<u64>,
        expected_founder_user_id: Option<u64>,
        is_role_restricted: bool,
    ) -> Result<(Tier, u64, String), EngineError> {
        let welcome_msg =
            MlsMessage::from_bytes(welcome_bytes).map_err(|e| EngineError::Mls(e.to_string()))?;
        let (mut group, _new_member_info) = self
            .client
            .join_group(None, &welcome_msg, None)
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let policy = DuhcordPolicy::from_extension_list(&group.context().extensions)
            .map_err(|e| EngineError::Policy(e.to_string()))?;

        if let Some(exp_t) = expected_tier {
            if policy.tier != exp_t {
                return Err(EngineError::Policy("Welcome tier mismatch".into()));
            }
        }
        if let Some(exp_g) = expected_guild_id {
            if policy.guild_id != exp_g {
                return Err(EngineError::Policy("Welcome guild_id mismatch".into()));
            }
        }
        if let Some(founder_uid) = expected_founder_user_id {
            if policy.tier != Tier::Dm
                && !policy.admin_keys.iter().any(|a| a.user_id == founder_uid)
            {
                return Err(EngineError::Unauthorized(
                    "Welcome policy does not contain expected founding Admin / Server Owner",
                ));
            }
        }

        group
            .write_to_storage()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let group_id = group.group_id().to_vec();
        let epoch = group.current_epoch();
        let epoch_auth = group_epoch_auth(&group)?;
        let safety_number = compute_group_safety_number(&group)?;

        let effective_channel = if policy.tier == Tier::GuildRoot {
            policy.channel_id
        } else {
            channel_id
        };

        self.snapshot.channels.insert(
            effective_channel,
            ChannelRecord {
                channel_id: effective_channel,
                guild_id: policy.guild_id,
                tier: policy.tier,
                group_id: group_id.clone(),
                is_role_restricted,
                pinned_policy: policy.clone(),
                last_checkpoint: None,
                msgs_since_pcs: 0,
                last_pcs_unix: now_unix(),
                pending_key_packages: Vec::new(),
                adopted_epoch_commits: Default::default(),
            },
        );

        if policy.tier == Tier::GuildRoot {
            let founder = expected_founder_user_id
                .or_else(|| policy.admin_keys.first().map(|a| a.user_id))
                .unwrap_or(0);
            self.snapshot.pinned_guilds.insert(
                policy.guild_id,
                PinnedGuildPolicy {
                    guild_id: policy.guild_id,
                    anchor_channel_id: policy.channel_id,
                    root_group_id: group_id,
                    founder_owner_id: founder,
                    policy: policy.clone(),
                    epoch,
                    epoch_authenticator: epoch_auth,
                },
            );
        }

        self.save()?;
        Ok((policy.tier, epoch, safety_number))
    }

    // -----------------------------------------------------------------------
    // Encrypting & Sending Application Messages (Unified Tiers 1-4)
    // -----------------------------------------------------------------------

    /// Encrypt an outgoing application message across ANY of the 4 Tiers:
    /// - If `channel_id` has an active direct MLS group (Tier 1 DM, Tier 2 Group DM, Tier 3 Channel,
    ///   or Tier 3 isolated role-restricted channel) -> MLS `PrivateMessage` (`0x41`).
    /// - Else if `guild_id` has an active Tier 4 Guild Root MLS group:
    ///   - If `is_role_restricted` -> returns `Err(RoleRestrictedRequiresTier3)` (NEVER uses Guild Root key!).
    ///   - Otherwise -> derives per-channel forward-secret ratchet from `MLS-Exporter("duhcord-channel-v4", ...)`
    ///     and emits signed `GuildChannelMessage` (`0x47`), deleting/zeroizing the message key immediately!
    #[allow(clippy::too_many_arguments)]
    pub fn encrypt_message(
        &mut self,
        channel_id: u64,
        guild_id: Option<u64>,
        thread_id: u64,
        is_role_restricted: bool,
        kind: InnerKind,
        body: &[u8],
        has_quoted_reply: bool,
    ) -> Result<OutgoingMessageOutput, EngineError> {
        let now = now_unix();
        let envelope = InnerEnvelope {
            kind,
            sent_at: now as u32,
            thread_id,
            body: body.to_vec(),
        };
        let encoded_inner = envelope.encode(has_quoted_reply);

        // Case A: Direct MLS group exists for this channel (Tiers 1, 2, 3, or Tier 4 Anchor channel itself)
        if let Some(rec) = self.snapshot.channels.get(&channel_id).cloned() {
            let mut group = self
                .client
                .load_group(&rec.group_id)
                .map_err(|e| EngineError::Mls(e.to_string()))?;

            // Strict Forward Secrecy: mls-rs advances sender's Secret Tree and deletes used key immediately!
            let mls_msg = group
                .encrypt_application_message(&encoded_inner, Vec::new())
                .map_err(|e| EngineError::Mls(e.to_string()))?;
            let wire = mls_msg
                .to_bytes()
                .map_err(|e| EngineError::Mls(e.to_string()))?;
            group
                .write_to_storage()
                .map_err(|e| EngineError::Mls(e.to_string()))?;

            let mut needs_pcs = false;
            if let Some(ch) = self.snapshot.channels.get_mut(&channel_id) {
                ch.msgs_since_pcs = ch.msgs_since_pcs.saturating_add(1);
                let day_secs = u64::from(ch.pinned_policy.pcs_day_cadence) * 86_400;
                if (ch.pinned_policy.pcs_msg_cadence > 0
                    && ch.msgs_since_pcs >= ch.pinned_policy.pcs_msg_cadence)
                    || (day_secs > 0 && now.saturating_sub(ch.last_pcs_unix) >= day_secs)
                {
                    needs_pcs = true;
                }
            }
            self.save()?;

            let pcs_update_commit = if needs_pcs {
                self.self_pcs_update(channel_id).ok()
            } else {
                None
            };

            return Ok(OutgoingMessageOutput {
                carrier: encode_carrier(
                    rec.pinned_policy.carrier,
                    FrameKind::MlsPrivateMessage,
                    &wire,
                ),
                pcs_update_commit,
            });
        }

        // Case B: Tier 4 Guild-Wide Derived Channel (`0x47`)
        if let Some(gid) = guild_id {
            if let Some(pinned) = self.snapshot.pinned_guilds.get(&gid).cloned() {
                if is_role_restricted {
                    return Err(EngineError::RoleRestrictedRequiresTier3(channel_id));
                }
                let wire = self.encrypt_guild_channel_frame(
                    &pinned,
                    channel_id,
                    thread_id,
                    &encoded_inner,
                )?;
                self.save()?;
                return Ok(OutgoingMessageOutput {
                    carrier: encode_carrier(
                        pinned.policy.carrier,
                        FrameKind::GuildChannelMessage,
                        &wire,
                    ),
                    pcs_update_commit: None,
                });
            }
        }

        Err(EngineError::GroupNotFound(channel_id))
    }

    /// Record our own newly sent message in the local encrypted vault once Discord assigns its `message_id`.
    /// Required by Strict Forward Secrecy (since we already deleted the encryption key!).
    #[allow(clippy::too_many_arguments)]
    pub fn record_sent_message(
        &mut self,
        channel_id: u64,
        thread_id: u64,
        message_id: u64,
        kind: InnerKind,
        body: Vec<u8>,
    ) -> Result<(), EngineError> {
        let now = now_unix();
        self.snapshot.insert_decrypted_message(StoredMessage {
            message_id,
            channel_id,
            thread_id,
            sender_user_id: self.credential.user_id,
            sender_device_id_hex: hex::encode(self.credential.device_id),
            kind: kind as u8,
            sent_at: now as u32,
            posted_at: snowflake_unix(message_id).unwrap_or(now),
            body,
            warnings: Vec::new(),
        });
        self.save()
    }

    // -----------------------------------------------------------------------
    // Processing Incoming Discord Messages (Unified Tiers 1-4)
    // -----------------------------------------------------------------------

    #[allow(clippy::too_many_arguments)]
    pub fn process_incoming(
        &mut self,
        channel_id: u64,
        guild_id: Option<u64>,
        thread_id: u64,
        message_id: u64,
        author_user_id: u64,
        posted_at_unix: Option<u64>,
        content: &str,
        attachment_bytes: Option<&[u8]>,
        expected_founder_user_id: Option<u64>,
        is_role_restricted: bool,
    ) -> Result<IncomingEvent, EngineError> {
        // 1. Strict FS local encrypted cache hit (reopening channel NEVER tries to re-decrypt!)
        if let Some(cached) = self
            .snapshot
            .decrypted_messages
            .get(&channel_id)
            .and_then(|m| m.get(&message_id))
            .cloned()
        {
            return Ok(IncomingEvent::Decrypted(cached));
        }

        let Some(decoded) = decode_carrier(content, attachment_bytes) else {
            return Ok(IncomingEvent::NotEncrypted);
        };

        let (kind, payload) = match decoded {
            DecodedCarrier::NeedsAttachment { expected_sha256 } => {
                return Ok(IncomingEvent::NeedsAttachment {
                    expected_sha256_hex: hex::encode(expected_sha256),
                });
            }
            DecodedCarrier::Frame { kind, payload } => (kind, payload),
        };

        let posted_at = posted_at_unix
            .or_else(|| snowflake_unix(message_id))
            .unwrap_or_else(now_unix);

        match kind {
            FrameKind::MlsPrivateMessage => self.handle_incoming_mls_message(
                channel_id,
                thread_id,
                message_id,
                author_user_id,
                posted_at,
                &payload,
            ),
            FrameKind::KeyPackage => {
                self.handle_incoming_key_package(channel_id, message_id, author_user_id, &payload)
            }
            FrameKind::Commit => {
                self.handle_incoming_commit(channel_id, message_id, author_user_id, &payload)
            }
            FrameKind::Welcome => self.handle_incoming_welcome(
                channel_id,
                guild_id,
                expected_founder_user_id,
                is_role_restricted,
                &payload,
            ),
            FrameKind::ChannelCheckpoint => self.handle_incoming_checkpoint(
                channel_id,
                guild_id,
                expected_founder_user_id,
                &payload,
            ),
            FrameKind::SyncRequest => {
                let req = SyncRequest::decode_and_verify(&payload)
                    .map_err(|e| EngineError::Policy(e.to_string()))?;
                if req.requester_user_id != author_user_id {
                    return Ok(IncomingEvent::DecryptFailed {
                        reason: "sync request author mismatch".into(),
                    });
                }
                Ok(IncomingEvent::SyncRequestReceived {
                    requester_user_id: req.requester_user_id,
                    known_epoch: req.known_epoch,
                })
            }
            FrameKind::GuildChannelMessage => self.handle_incoming_guild_channel_message(
                channel_id,
                guild_id,
                thread_id,
                message_id,
                author_user_id,
                posted_at,
                is_role_restricted,
                &payload,
            ),
        }
    }

    fn handle_incoming_mls_message(
        &mut self,
        channel_id: u64,
        expected_thread_id: u64,
        message_id: u64,
        author_user_id: u64,
        posted_at: u64,
        payload: &[u8],
    ) -> Result<IncomingEvent, EngineError> {
        let Some(rec) = self.snapshot.channels.get(&channel_id).cloned() else {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "no active MLS group for channel".into(),
            });
        };
        let Ok(mls_msg) = MlsMessage::from_bytes(payload) else {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "malformed MLS message".into(),
            });
        };
        let mut group = self
            .client
            .load_group(&rec.group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let received = match group.process_incoming_message(mls_msg) {
            Ok(r) => r,
            Err(err) => {
                return Ok(IncomingEvent::DecryptFailed {
                    reason: format!(
                        "MLS decrypt/auth failed (replayed, wrong epoch, or tampered): {err}"
                    ),
                });
            }
        };
        group
            .write_to_storage()
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        match received {
            ReceivedMessage::ApplicationMessage(app) => {
                let sender_leaf = group.member_at_index(app.sender_index);
                let Some((sender_cred, _)) = sender_leaf
                    .as_ref()
                    .and_then(|m| DuhcordCredential::from_signing_identity(&m.signing_identity))
                else {
                    return Ok(IncomingEvent::DecryptFailed {
                        reason: "unknown sender credential".into(),
                    });
                };

                let Some(inner) = InnerEnvelope::decode(app.data()) else {
                    return Ok(IncomingEvent::DecryptFailed {
                        reason: "malformed inner application envelope".into(),
                    });
                };

                let mut warnings = Vec::new();
                if sender_cred.user_id != author_user_id {
                    warnings.push("Discord author ID does not match cryptographic sender".into());
                }
                if expected_thread_id != 0 && inner.thread_id != expected_thread_id {
                    warnings.push("Message thread_id does not match current thread".into());
                }
                if posted_at.abs_diff(u64::from(inner.sent_at)) > DELAY_WARNING_SECONDS {
                    warnings.push("Message delivery delayed (>10 min skew)".into());
                }

                let stored = StoredMessage {
                    message_id,
                    channel_id,
                    thread_id: inner.thread_id,
                    sender_user_id: sender_cred.user_id,
                    sender_device_id_hex: hex::encode(sender_cred.device_id),
                    kind: inner.kind as u8,
                    sent_at: inner.sent_at,
                    posted_at,
                    body: inner.body,
                    warnings,
                };
                self.snapshot.insert_decrypted_message(stored.clone());
                self.save()?;
                Ok(IncomingEvent::Decrypted(stored))
            }
            ReceivedMessage::Commit(_) => {
                self.sync_after_received_commit(channel_id, message_id, &group)
            }
            _ => {
                self.save()?;
                Ok(IncomingEvent::CommitIgnored {
                    reason: "non-application MLS frame".into(),
                })
            }
        }
    }

    fn handle_incoming_key_package(
        &mut self,
        channel_id: u64,
        message_id: u64,
        author_user_id: u64,
        payload: &[u8],
    ) -> Result<IncomingEvent, EngineError> {
        let Ok(mls_msg) = MlsMessage::from_bytes(payload) else {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "malformed KeyPackage".into(),
            });
        };
        let Some(kp) = mls_msg.as_key_package() else {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "frame 0x42 is not a KeyPackage".into(),
            });
        };
        if kp.cipher_suite() != DUHCORD_CIPHER_SUITE {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "KeyPackage ciphersuite mismatch".into(),
            });
        }
        let Some((cred, pk)) = DuhcordCredential::from_signing_identity(kp.signing_identity())
        else {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "invalid DuhcordCredential in KeyPackage".into(),
            });
        };
        if cred.user_id != author_user_id {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "KeyPackage user_id does not match Discord author".into(),
            });
        }
        let device_id_hex = hex::encode(cred.device_id);
        let key_code = device_key_code(cred.user_id, &pk);

        if let Some(ch) = self.snapshot.channels.get_mut(&channel_id) {
            ch.pending_key_packages
                .retain(|p| p.device_id_hex != device_id_hex);
            ch.pending_key_packages.push(PendingKeyPackage {
                message_id,
                user_id: cred.user_id,
                device_id_hex: device_id_hex.clone(),
                ed25519_pk: pk,
                key_code: key_code.clone(),
                client: cred.client,
                features: cred.features,
                key_package_bytes: payload.to_vec(),
                received_unix: now_unix(),
            });
            self.save()?;
        }

        Ok(IncomingEvent::KeyPackageReceived {
            user_id: cred.user_id,
            device_id_hex,
            key_code,
            client: cred.client,
        })
    }

    fn handle_incoming_commit(
        &mut self,
        channel_id: u64,
        message_id: u64,
        author_user_id: u64,
        payload: &[u8],
    ) -> Result<IncomingEvent, EngineError> {
        let Some(rec) = self.snapshot.channels.get(&channel_id).cloned() else {
            return Ok(IncomingEvent::CommitIgnored {
                reason: "no active group for channel".into(),
            });
        };
        let Ok(mls_msg) = MlsMessage::from_bytes(payload) else {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "malformed MLS Commit".into(),
            });
        };
        let mut group = self
            .client
            .load_group(&rec.group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        let current_epoch = group.current_epoch();
        if let Some(&winner_snowflake) = rec.adopted_epoch_commits.get(&current_epoch) {
            if message_id >= winner_snowflake {
                return Ok(IncomingEvent::CommitIgnored {
                    reason: format!(
                        "lost Snowflake race for epoch {current_epoch} (winner={winner_snowflake})"
                    ),
                });
            }
        }

        // `process_incoming_message` runs `DuhcordMlsRules::filter_proposals` BEFORE committing!
        // Any spoofed Discord Admin commit is rejected right here.
        match group.process_incoming_message(mls_msg) {
            Ok(ReceivedMessage::Commit(_)) => {
                group
                    .write_to_storage()
                    .map_err(|e| EngineError::Mls(e.to_string()))?;
                self.sync_after_received_commit(channel_id, message_id, &group)
            }
            Ok(_) => Ok(IncomingEvent::CommitIgnored {
                reason: "frame 0x43 did not yield a Commit".into(),
            }),
            Err(err) => {
                let msg = err.to_string();
                if msg.contains("unauthorized")
                    || msg.contains("non-admin")
                    || msg.contains("illegal")
                    || msg.contains("ExternalCommitDisabled")
                {
                    Ok(IncomingEvent::UnauthorizedCommitRejected {
                        channel_id,
                        author_user_id,
                        reason: msg,
                    })
                } else {
                    Ok(IncomingEvent::CommitIgnored { reason: msg })
                }
            }
        }
    }

    fn sync_after_received_commit(
        &mut self,
        channel_id: u64,
        message_id: u64,
        group: &mls_rs::Group<DuhcordClientConfig>,
    ) -> Result<IncomingEvent, EngineError> {
        let new_epoch = group.current_epoch();
        let new_policy = DuhcordPolicy::from_extension_list(&group.context().extensions)
            .map_err(|e| EngineError::Policy(e.to_string()))?;
        let epoch_auth = group_epoch_auth(group)?;
        let safety_number = compute_group_safety_number(group)?;

        if let Some(ch) = self.snapshot.channels.get_mut(&channel_id) {
            ch.adopted_epoch_commits
                .insert(new_epoch.saturating_sub(1), message_id);
            ch.pinned_policy = new_policy.clone();
            // Prune pending KPs whose device is now in roster
            let active_devs: BTreeSet<String> = group
                .roster()
                .members_iter()
                .filter_map(|m| {
                    DuhcordCredential::from_signing_identity(&m.signing_identity)
                        .map(|(c, _)| hex::encode(c.device_id))
                })
                .collect();
            ch.pending_key_packages
                .retain(|p| !active_devs.contains(&p.device_id_hex));
        }
        if new_policy.tier == Tier::GuildRoot {
            if let Some(pg) = self.snapshot.pinned_guilds.get_mut(&new_policy.guild_id) {
                pg.policy = new_policy.clone();
                pg.epoch = new_epoch;
                pg.epoch_authenticator = epoch_auth;
            }
            self.prune_guild_ratchets(new_policy.guild_id, new_epoch);
        }
        self.save()?;

        Ok(IncomingEvent::CommitApplied {
            channel_id,
            new_epoch,
            safety_number,
        })
    }

    fn handle_incoming_welcome(
        &mut self,
        channel_id: u64,
        guild_id: Option<u64>,
        expected_founder_user_id: Option<u64>,
        is_role_restricted: bool,
        payload: &[u8],
    ) -> Result<IncomingEvent, EngineError> {
        match self.join_from_welcome(
            channel_id,
            payload,
            None,
            guild_id,
            expected_founder_user_id,
            is_role_restricted,
        ) {
            Ok((tier, epoch, safety_number)) => Ok(IncomingEvent::WelcomeJoined {
                channel_id,
                tier,
                epoch,
                safety_number,
            }),
            Err(_) => Ok(IncomingEvent::WelcomeNotForUs),
        }
    }

    fn handle_incoming_checkpoint(
        &mut self,
        channel_id: u64,
        guild_id: Option<u64>,
        expected_founder_user_id: Option<u64>,
        payload: &[u8],
    ) -> Result<IncomingEvent, EngineError> {
        let cp = ChannelCheckpoint::decode_and_verify(payload)
            .map_err(|e| EngineError::Policy(e.to_string()))?;
        if let Some(gid) = guild_id {
            if cp.policy.guild_id != gid {
                return Err(EngineError::Policy("checkpoint guild_id mismatch".into()));
            }
        }
        if cp.policy.tier == Tier::GuildRoot {
            if let Some(owner_uid) = expected_founder_user_id {
                if !cp.policy.admin_keys.iter().any(|a| a.user_id == owner_uid) {
                    return Err(EngineError::Unauthorized(
                        "Tier 4 GuildAnchor does not include Discord Server Owner",
                    ));
                }
            }
            // Pin Tier 4 GuildAnchor fail-closed even before joining!
            let already_pinned = self.snapshot.pinned_guilds.get(&cp.policy.guild_id);
            let should_pin = match already_pinned {
                None => true,
                Some(existing) => {
                    // Only allow updating a pinned policy if signed by an already-trusted admin!
                    existing.policy.is_admin(cp.signer_user_id, &cp.signer_pk)
                        && cp.epoch >= existing.epoch
                }
            };
            if should_pin {
                self.snapshot.pinned_guilds.insert(
                    cp.policy.guild_id,
                    PinnedGuildPolicy {
                        guild_id: cp.policy.guild_id,
                        anchor_channel_id: cp.policy.channel_id,
                        root_group_id: cp.group_id.clone(),
                        founder_owner_id: expected_founder_user_id.unwrap_or(cp.signer_user_id),
                        policy: cp.policy.clone(),
                        epoch: cp.epoch,
                        epoch_authenticator: cp.epoch_authenticator,
                    },
                );
                self.save()?;
            }
        } else if let Some(ch) = self.snapshot.channels.get_mut(&channel_id) {
            if ch.pinned_policy.is_admin(cp.signer_user_id, &cp.signer_pk) {
                ch.last_checkpoint = Some(cp.clone());
                self.save()?;
            }
        }

        Ok(IncomingEvent::CheckpointVerified {
            channel_id: cp.policy.channel_id,
            guild_id: cp.policy.guild_id,
            tier: cp.policy.tier,
            epoch: cp.epoch,
            signer_user_id: cp.signer_user_id,
            pinned_fail_closed: cp.policy.private_mode == PrivateModeLevel::Enforced,
        })
    }

    // -----------------------------------------------------------------------
    // Tier 4 Guild-Root Derived Channel Messages (`0x47`)
    // -----------------------------------------------------------------------

    fn encrypt_guild_channel_frame(
        &mut self,
        pinned: &PinnedGuildPolicy,
        channel_id: u64,
        thread_id: u64,
        encoded_inner: &[u8],
    ) -> Result<Vec<u8>, EngineError> {
        let group = self
            .client
            .load_group(&pinned.root_group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        let epoch = group.current_epoch();
        let sender_user_id = self.credential.user_id;
        let sender_device_id = self.credential.device_id;

        let ratchet_key = guild_ratchet_storage_key(
            pinned.guild_id,
            epoch,
            channel_id,
            thread_id,
            &sender_device_id,
        );
        let ratchet = match self.snapshot.guild_ratchets.get_mut(&ratchet_key) {
            Some(r) => r,
            None => {
                let init_chain = derive_guild_sender_chain(
                    &group,
                    epoch,
                    channel_id,
                    thread_id,
                    sender_user_id,
                    &sender_device_id,
                )?;
                self.snapshot.guild_ratchets.insert(
                    ratchet_key.clone(),
                    GuildSenderRatchet {
                        epoch,
                        next_generation: 0,
                        chain_key: *init_chain,
                        skipped: Default::default(),
                    },
                );
                self.snapshot
                    .guild_ratchets
                    .get_mut(&ratchet_key)
                    .expect("just inserted")
            }
        };

        let generation = ratchet.next_generation;
        let (msg_key, next_chain) = ratchet_step(&ratchet.chain_key, generation);
        // STRICT FORWARD SECRECY: overwrite chain_key IMMEDIATELY; msg_key zeroized at scope exit!
        ratchet.chain_key = *next_chain;
        ratchet.next_generation = generation.saturating_add(1);

        // Pad inner plaintext with Padmé + 4-byte real length prefix
        let raw_len = encoded_inner.len();
        let padded_len = padme_len(raw_len + 4);
        let mut padded = Zeroizing::new(vec![0u8; padded_len]);
        padded[..4].copy_from_slice(&(raw_len as u32).to_be_bytes());
        padded[4..4 + raw_len].copy_from_slice(encoded_inner);

        let mut header = Vec::with_capacity(53);
        header.push(1u8); // version
        header.extend_from_slice(&pinned.guild_id.to_be_bytes());
        header.extend_from_slice(&channel_id.to_be_bytes());
        header.extend_from_slice(&thread_id.to_be_bytes());
        header.extend_from_slice(&epoch.to_be_bytes());
        header.extend_from_slice(&sender_user_id.to_be_bytes());
        header.extend_from_slice(&sender_device_id);
        header.extend_from_slice(&generation.to_be_bytes());

        let cipher = ChaCha20Poly1305::new(Key::from_slice(msg_key.as_ref()));
        let ct = cipher
            .encrypt(
                Nonce::from_slice(&[0u8; 12]),
                Payload {
                    msg: padded.as_slice(),
                    aad: &header,
                },
            )
            .map_err(|_| EngineError::Crypto("guild channel AEAD seal failed"))?;

        let mut sig_input = Vec::with_capacity(20 + header.len() + ct.len());
        sig_input.extend_from_slice(b"duhcord-guild-msg-v4");
        sig_input.extend_from_slice(&header);
        sig_input.extend_from_slice(&ct);
        let sig = self.signing_key.sign(&sig_input);

        let mut wire = Vec::with_capacity(header.len() + 4 + ct.len() + 64);
        wire.extend_from_slice(&header);
        wire.extend_from_slice(&(ct.len() as u32).to_be_bytes());
        wire.extend_from_slice(&ct);
        wire.extend_from_slice(&sig.to_bytes());
        Ok(wire)
    }

    #[allow(clippy::too_many_arguments)]
    fn handle_incoming_guild_channel_message(
        &mut self,
        channel_id: u64,
        guild_id_opt: Option<u64>,
        expected_thread_id: u64,
        message_id: u64,
        author_user_id: u64,
        posted_at: u64,
        is_role_restricted: bool,
        payload: &[u8],
    ) -> Result<IncomingEvent, EngineError> {
        if is_role_restricted {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "rejected Guild Root message inside role-restricted channel".into(),
            });
        }
        if payload.len() < 57 + 64 || payload[0] != 1 {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "malformed GuildChannelMessage header".into(),
            });
        }
        let header = &payload[..53];
        let guild_id = u64::from_be_bytes(payload[1..9].try_into().unwrap());
        let wire_channel_id = u64::from_be_bytes(payload[9..17].try_into().unwrap());
        let wire_thread_id = u64::from_be_bytes(payload[17..25].try_into().unwrap());
        let epoch = u64::from_be_bytes(payload[25..33].try_into().unwrap());
        let sender_user_id = u64::from_be_bytes(payload[33..41].try_into().unwrap());
        let sender_device_id: [u8; 8] = payload[41..49].try_into().unwrap();
        let generation = u32::from_be_bytes(payload[49..53].try_into().unwrap());
        let ct_len = u32::from_be_bytes(payload[53..57].try_into().unwrap()) as usize;
        if payload.len() != 57 + ct_len + 64 {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "malformed GuildChannelMessage length".into(),
            });
        }
        if wire_channel_id != channel_id || guild_id_opt.is_some_and(|g| g != guild_id) {
            return Ok(IncomingEvent::DecryptFailed {
                reason:
                    "GuildChannelMessage channel/guild mismatch (possible cross-channel splice)"
                        .into(),
            });
        }

        let ct = &payload[57..57 + ct_len];
        let sig_bytes: [u8; 64] = payload[57 + ct_len..].try_into().unwrap();

        let Some(pinned) = self.snapshot.pinned_guilds.get(&guild_id).cloned() else {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "no active Tier 4 Guild Root group".into(),
            });
        };
        let group = self
            .client
            .load_group(&pinned.root_group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;

        // Verify sender is an active leaf in the Guild Root MLS group and verify Ed25519 signature FIRST!
        let mut sender_pk_opt = None;
        for member in group.roster().members_iter() {
            if let Some((cred, pk)) =
                DuhcordCredential::from_signing_identity(&member.signing_identity)
            {
                if cred.user_id == sender_user_id && cred.device_id == sender_device_id {
                    sender_pk_opt = Some(pk);
                    break;
                }
            }
        }
        let Some(sender_pk) = sender_pk_opt else {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "sender device is not an active member of Guild Root group".into(),
            });
        };

        let vk = VerifyingKey::from_bytes(&sender_pk)
            .map_err(|_| EngineError::Crypto("invalid sender Ed25519 key"))?;
        let mut sig_input = Vec::with_capacity(20 + header.len() + ct.len());
        sig_input.extend_from_slice(b"duhcord-guild-msg-v4");
        sig_input.extend_from_slice(header);
        sig_input.extend_from_slice(ct);
        if vk
            .verify(&sig_input, &Signature::from_bytes(&sig_bytes))
            .is_err()
        {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "invalid Ed25519 signature on GuildChannelMessage".into(),
            });
        }

        if epoch != group.current_epoch() {
            return Ok(IncomingEvent::DecryptFailed {
                reason: format!(
                    "GuildChannelMessage epoch {epoch} != current epoch {}",
                    group.current_epoch()
                ),
            });
        }

        let ratchet_key = guild_ratchet_storage_key(
            guild_id,
            epoch,
            channel_id,
            wire_thread_id,
            &sender_device_id,
        );
        let ratchet = match self.snapshot.guild_ratchets.get_mut(&ratchet_key) {
            Some(r) => r,
            None => {
                let init_chain = derive_guild_sender_chain(
                    &group,
                    epoch,
                    channel_id,
                    wire_thread_id,
                    sender_user_id,
                    &sender_device_id,
                )?;
                self.snapshot.guild_ratchets.insert(
                    ratchet_key.clone(),
                    GuildSenderRatchet {
                        epoch,
                        next_generation: 0,
                        chain_key: *init_chain,
                        skipped: Default::default(),
                    },
                );
                self.snapshot
                    .guild_ratchets
                    .get_mut(&ratchet_key)
                    .expect("just inserted")
            }
        };

        // Consume single-use message key (replayed generations fail outright — Strict FS!)
        let msg_key: Zeroizing<[u8; 32]> = if generation < ratchet.next_generation {
            match ratchet.skipped.remove(&generation) {
                Some(k) => Zeroizing::new(k),
                None => {
                    return Ok(IncomingEvent::DecryptFailed {
                        reason: "replayed or already-deleted message key (Strict Forward Secrecy)"
                            .into(),
                    });
                }
            }
        } else {
            let gap = generation - ratchet.next_generation;
            if gap > MAX_GUILD_RATCHET_SKIP {
                return Ok(IncomingEvent::DecryptFailed {
                    reason: "generation jump exceeds out-of-order window".into(),
                });
            }
            while ratchet.next_generation < generation {
                let g = ratchet.next_generation;
                let (sk, nc) = ratchet_step(&ratchet.chain_key, g);
                ratchet.chain_key = *nc;
                ratchet.next_generation += 1;
                if ratchet.skipped.len() >= MAX_SKIPPED_GUILD_KEYS {
                    if let Some(oldest) = ratchet.skipped.keys().next().copied() {
                        if let Some(mut old_k) = ratchet.skipped.remove(&oldest) {
                            old_k.zeroize();
                        }
                    }
                }
                ratchet.skipped.insert(g, *sk);
            }
            let (mk, nc) = ratchet_step(&ratchet.chain_key, generation);
            ratchet.chain_key = *nc;
            ratchet.next_generation += 1;
            mk
        };

        let cipher = ChaCha20Poly1305::new(Key::from_slice(msg_key.as_ref()));
        let padded = match cipher.decrypt(
            Nonce::from_slice(&[0u8; 12]),
            Payload {
                msg: ct,
                aad: header,
            },
        ) {
            Ok(p) => Zeroizing::new(p),
            Err(_) => {
                return Ok(IncomingEvent::DecryptFailed {
                    reason: "GuildChannelMessage AEAD verification failed".into(),
                });
            }
        };
        if padded.len() < 4 {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "truncated GuildChannelMessage plaintext".into(),
            });
        }
        let real_len = u32::from_be_bytes(padded[..4].try_into().unwrap()) as usize;
        if 4 + real_len > padded.len() || padded[4 + real_len..].iter().any(|&b| b != 0) {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "invalid Padmé padding on GuildChannelMessage".into(),
            });
        }
        let Some(inner) = InnerEnvelope::decode(&padded[4..4 + real_len]) else {
            return Ok(IncomingEvent::DecryptFailed {
                reason: "malformed inner envelope".into(),
            });
        };

        let mut warnings = Vec::new();
        if sender_user_id != author_user_id {
            warnings.push("Discord author ID does not match cryptographic sender".into());
        }
        if expected_thread_id != 0 && inner.thread_id != expected_thread_id {
            warnings.push("Message thread_id does not match current thread".into());
        }
        if posted_at.abs_diff(u64::from(inner.sent_at)) > DELAY_WARNING_SECONDS {
            warnings.push("Message delivery delayed (>10 min skew)".into());
        }

        let stored = StoredMessage {
            message_id,
            channel_id,
            thread_id: inner.thread_id,
            sender_user_id,
            sender_device_id_hex: hex::encode(sender_device_id),
            kind: inner.kind as u8,
            sent_at: inner.sent_at,
            posted_at,
            body: inner.body,
            warnings,
        };
        self.snapshot.insert_decrypted_message(stored.clone());
        self.save()?;
        Ok(IncomingEvent::Decrypted(stored))
    }

    // -----------------------------------------------------------------------
    // Inspection, Governance Audit, Fail-Closed Checks & Vault Queries
    // -----------------------------------------------------------------------

    /// Full UI & policy snapshot for a channel (or Tier 4 guild standard channel).
    pub fn group_summary(
        &self,
        channel_id: u64,
        guild_id: Option<u64>,
        is_role_restricted: bool,
    ) -> Result<GroupSummary, EngineError> {
        let pinned_guild = guild_id.and_then(|g| self.snapshot.pinned_guilds.get(&g));
        let requires_private_by_guild =
            pinned_guild.is_some_and(|pg| pg.policy.private_mode == PrivateModeLevel::Enforced);

        let direct = self.snapshot.channels.get(&channel_id);
        let (rec, effective_tier) = match direct {
            Some(r) => (r, r.tier),
            None => {
                if let Some(pg) = pinned_guild {
                    if !is_role_restricted {
                        if let Some(anchor_rec) = self.snapshot.channels.get(&pg.anchor_channel_id)
                        {
                            (anchor_rec, Tier::GuildRoot)
                        } else {
                            return Ok(GroupSummary {
                                active: false,
                                channel_id,
                                guild_id: pg.guild_id,
                                tier: Some(Tier::GuildRoot),
                                group_id_hex: Some(hex::encode(&pg.root_group_id)),
                                epoch: pg.epoch,
                                safety_number: None,
                                policy: Some(pg.policy.clone()),
                                members: Vec::new(),
                                pending_requests: Vec::new(),
                                all_support_hevc: false,
                                effective_features: 0,
                                requires_private_send: requires_private_by_guild,
                                needs_pcs_update: false,
                                is_local_admin: pg
                                    .policy
                                    .is_admin(self.credential.user_id, &self.my_pk()),
                            });
                        }
                    } else {
                        // Role-restricted channel in Tier 4 private server: MUST NOT send plaintext,
                        // and needs an isolated Tier 3 group before messaging!
                        return Ok(GroupSummary {
                            active: false,
                            channel_id,
                            guild_id: pg.guild_id,
                            tier: Some(Tier::Channel),
                            group_id_hex: None,
                            epoch: 0,
                            safety_number: None,
                            policy: None,
                            members: Vec::new(),
                            pending_requests: Vec::new(),
                            all_support_hevc: false,
                            effective_features: 0,
                            requires_private_send: requires_private_by_guild,
                            needs_pcs_update: false,
                            is_local_admin: pg
                                .policy
                                .is_admin(self.credential.user_id, &self.my_pk()),
                        });
                    }
                } else {
                    return Ok(GroupSummary {
                        active: false,
                        channel_id,
                        guild_id: guild_id.unwrap_or(0),
                        tier: None,
                        group_id_hex: None,
                        epoch: 0,
                        safety_number: None,
                        policy: None,
                        members: Vec::new(),
                        pending_requests: Vec::new(),
                        all_support_hevc: false,
                        effective_features: 0,
                        requires_private_send: false,
                        needs_pcs_update: false,
                        is_local_admin: false,
                    });
                }
            }
        };

        let group = self
            .client
            .load_group(&rec.group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        let policy = DuhcordPolicy::from_extension_list(&group.context().extensions)
            .unwrap_or_else(|_| rec.pinned_policy.clone());
        let safety_number = compute_group_safety_number(&group)?;

        let mut members = Vec::new();
        let mut effective_features: u16 = u16::MAX;
        for m in group.roster().members_iter() {
            if let Some((cred, pk)) = DuhcordCredential::from_signing_identity(&m.signing_identity)
            {
                effective_features &= cred.features;
                members.push(MemberSummary {
                    leaf_index: m.index,
                    user_id: cred.user_id,
                    device_id_hex: hex::encode(cred.device_id),
                    public_key_hex: hex::encode(pk),
                    key_code: device_key_code(cred.user_id, &pk),
                    client: cred.client,
                    host: cred.host,
                    features: cred.features,
                    is_admin: policy.is_admin(cred.user_id, &pk),
                });
            }
        }
        if members.is_empty() {
            effective_features = 0;
        }

        let now = now_unix();
        let day_secs = u64::from(policy.pcs_day_cadence) * 86_400;
        let needs_pcs_update = (policy.pcs_msg_cadence > 0
            && rec.msgs_since_pcs >= policy.pcs_msg_cadence)
            || (day_secs > 0 && now.saturating_sub(rec.last_pcs_unix) >= day_secs);

        Ok(GroupSummary {
            active: true,
            channel_id,
            guild_id: rec.guild_id,
            tier: Some(effective_tier),
            group_id_hex: Some(hex::encode(&rec.group_id)),
            epoch: group.current_epoch(),
            safety_number: Some(safety_number),
            is_local_admin: policy.is_admin(self.credential.user_id, &self.my_pk()),
            requires_private_send: policy.private_mode == PrivateModeLevel::Enforced
                || requires_private_by_guild,
            policy: Some(policy),
            members,
            pending_requests: rec.pending_key_packages.clone(),
            all_support_hevc: (effective_features & FEATURE_OPEN_VIDEO_HEVC) != 0,
            effective_features,
            needs_pcs_update,
        })
    }

    /// Compare Discord's reported `Administrator` user IDs against cryptographic `DuhcordPolicy.admin_keys`.
    pub fn audit_discord_admins(
        &self,
        channel_id: u64,
        discord_admin_user_ids: &[u64],
    ) -> Result<AdminAuditResult, EngineError> {
        let rec = self
            .snapshot
            .channels
            .get(&channel_id)
            .ok_or(EngineError::GroupNotFound(channel_id))?;
        let crypto_admins: BTreeSet<u64> = rec
            .pinned_policy
            .admin_keys
            .iter()
            .map(|a| a.user_id)
            .collect();
        let discord_set: BTreeSet<u64> = discord_admin_user_ids.iter().copied().collect();

        let rogue_discord_admins: Vec<u64> =
            discord_set.difference(&crypto_admins).copied().collect();
        let demoted_crypto_admins: Vec<u64> =
            crypto_admins.difference(&discord_set).copied().collect();

        Ok(AdminAuditResult {
            rogue_discord_admins,
            demoted_crypto_admins,
        })
    }

    /// Create a signed `SyncRequest` (`0x46`) carrier for a channel/group.
    pub fn create_sync_request(&self, channel_id: u64) -> Result<EncodedCarrier, EngineError> {
        let rec = self
            .snapshot
            .channels
            .get(&channel_id)
            .ok_or(EngineError::GroupNotFound(channel_id))?;
        let group = self
            .client
            .load_group(&rec.group_id)
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        let req = SyncRequest::sign(
            rec.group_id.clone(),
            self.credential.user_id,
            &self.signing_key,
            group.current_epoch(),
        );
        Ok(encode_carrier(
            rec.pinned_policy.carrier,
            FrameKind::SyncRequest,
            &req.encode(),
        ))
    }

    /// Read decrypted messages from local encrypted vault (0 Discord API calls).
    pub fn cached_messages(&self, channel_id: u64, thread_id: Option<u64>) -> Vec<StoredMessage> {
        let Some(map) = self.snapshot.decrypted_messages.get(&channel_id) else {
            return Vec::new();
        };
        map.values()
            .filter(|m| thread_id.map(|t| m.thread_id == t).unwrap_or(true))
            .cloned()
            .collect()
    }

    /// Remove deleted messages from local decrypted vault.
    pub fn delete_cached_messages(
        &mut self,
        channel_id: u64,
        message_ids: &[u64],
    ) -> Result<(), EngineError> {
        if let Some(map) = self.snapshot.decrypted_messages.get_mut(&channel_id) {
            for id in message_ids {
                map.remove(id);
            }
            self.save()?;
        }
        Ok(())
    }

    /// List all tracked private channels & pinned private guilds (for background Gateway tap & fail-closed checks).
    pub fn tracked_private_scopes(&self) -> (Vec<u64>, Vec<u64>) {
        let channels = self.snapshot.channels.keys().copied().collect();
        let guilds = self.snapshot.pinned_guilds.keys().copied().collect();
        (channels, guilds)
    }

    // Reel v2 upload journal & chunk URL persistence
    pub fn upsert_upload_journal(&mut self, journal: UploadJournal) -> Result<(), EngineError> {
        self.snapshot
            .upload_journals
            .insert(journal.reel_id_hex.clone(), journal);
        self.save()
    }

    pub fn list_upload_journals(&self) -> Vec<UploadJournal> {
        self.snapshot.upload_journals.values().cloned().collect()
    }

    pub fn remove_upload_journal(&mut self, reel_id_hex: &str) -> Result<(), EngineError> {
        self.snapshot.upload_journals.remove(reel_id_hex);
        self.save()
    }

    pub fn record_chunk_urls(
        &mut self,
        message_id: u64,
        entries: &[(u64, String)],
    ) -> Result<(), EngineError> {
        let map = self.snapshot.reel_chunk_urls.entry(message_id).or_default();
        for (att_id, url) in entries {
            map.insert(*att_id, url.clone());
        }
        self.save()
    }

    pub fn get_chunk_url(&self, message_id: u64, attachment_id: u64) -> Option<String> {
        self.snapshot
            .reel_chunk_urls
            .get(&message_id)
            .and_then(|m| m.get(&attachment_id))
            .cloned()
    }

    // -----------------------------------------------------------------------
    // Internal helpers
    // -----------------------------------------------------------------------

    fn finalize_mutation(
        &mut self,
        channel_id: u64,
        group: &mls_rs::Group<DuhcordClientConfig>,
        commit_out: mls_rs::group::CommitOutput,
        admitted_devices: Option<&BTreeSet<String>>,
    ) -> Result<GroupMutationOutput, EngineError> {
        let new_epoch = group.current_epoch();
        let new_policy = DuhcordPolicy::from_extension_list(&group.context().extensions)
            .map_err(|e| EngineError::Policy(e.to_string()))?;
        let epoch_auth = group_epoch_auth(group)?;
        let safety_number = compute_group_safety_number(group)?;
        let carrier = new_policy.carrier;

        let commit_bytes = commit_out
            .commit_message()
            .to_bytes()
            .map_err(|e| EngineError::Mls(e.to_string()))?;
        let welcome = match commit_out.welcome_messages().first() {
            Some(w) => {
                let wb = w.to_bytes().map_err(|e| EngineError::Mls(e.to_string()))?;
                Some(encode_carrier(carrier, FrameKind::Welcome, &wb))
            }
            None => None,
        };

        let checkpoint = if new_policy.tier != Tier::Dm
            && new_policy.is_admin(self.credential.user_id, &self.my_pk())
        {
            let cp = ChannelCheckpoint::sign(
                group.group_id().to_vec(),
                new_epoch,
                epoch_auth,
                self.credential.user_id,
                &self.signing_key,
                new_policy.clone(),
            )
            .map_err(|e| EngineError::Policy(e.to_string()))?;
            let encoded = encode_carrier(carrier, FrameKind::ChannelCheckpoint, &cp.encode());
            if let Some(ch) = self.snapshot.channels.get_mut(&channel_id) {
                ch.last_checkpoint = Some(cp);
            }
            Some(encoded)
        } else {
            None
        };

        if let Some(ch) = self.snapshot.channels.get_mut(&channel_id) {
            ch.pinned_policy = new_policy.clone();
            if let Some(admitted) = admitted_devices {
                ch.pending_key_packages
                    .retain(|p| !admitted.contains(&p.device_id_hex));
            }
        }
        if new_policy.tier == Tier::GuildRoot {
            if let Some(pg) = self.snapshot.pinned_guilds.get_mut(&new_policy.guild_id) {
                pg.policy = new_policy.clone();
                pg.epoch = new_epoch;
                pg.epoch_authenticator = epoch_auth;
            }
        }
        self.save()?;

        Ok(GroupMutationOutput {
            commit: encode_carrier(carrier, FrameKind::Commit, &commit_bytes),
            welcome,
            checkpoint,
            new_epoch,
            safety_number,
        })
    }

    fn prune_guild_ratchets(&mut self, guild_id: u64, current_epoch: u64) {
        let prefix = format!("{guild_id}:");
        let keys_to_remove: Vec<String> = self
            .snapshot
            .guild_ratchets
            .iter()
            .filter(|(k, v)| k.starts_with(&prefix) && v.epoch < current_epoch)
            .map(|(k, _)| k.clone())
            .collect();
        for k in keys_to_remove {
            self.snapshot.guild_ratchets.remove(&k);
        }
    }
}

fn build_mls_client(
    signing_key: &SigningKey,
    credential: &DuhcordCredential,
    storage: VaultMlsStorage,
) -> Client<DuhcordClientConfig> {
    let pk = signing_key.verifying_key().to_bytes().to_vec();
    let kp = Zeroizing::new(signing_key.to_keypair_bytes());
    let sk = kp.as_slice().to_vec();
    let signing_identity =
        SigningIdentity::new(credential.to_mls_credential(), SignaturePublicKey::from(pk));

    Client::builder()
        .crypto_provider(DuhcordCryptoProvider::new())
        .identity_provider(DuhcordIdentityProvider)
        .group_state_storage(storage.clone())
        .key_package_repo(storage)
        .psk_store(EmptyPskStore)
        .mls_rules(DuhcordMlsRules)
        .extension_type(DUHCORD_POLICY_EXTENSION_TYPE)
        .protocol_version(ProtocolVersion::MLS_10)
        .key_package_lifetime(Duration::from_secs(90 * 86_400))
        .signing_identity(
            signing_identity,
            SignatureSecretKey::from(sk),
            DUHCORD_CIPHER_SUITE,
        )
        .build()
}

fn random_group_id() -> Result<Vec<u8>, EngineError> {
    let mut id = vec![0u8; 16];
    getrandom::fill(&mut id).map_err(|e| EngineError::Vault(VaultError::Random(e.to_string())))?;
    Ok(id)
}

fn group_epoch_auth(group: &mls_rs::Group<DuhcordClientConfig>) -> Result<[u8; 32], EngineError> {
    let auth = group
        .epoch_authenticator()
        .map_err(|e| EngineError::Mls(e.to_string()))?;
    let bytes: [u8; 32] = auth
        .as_ref()
        .try_into()
        .map_err(|_| EngineError::Mls("epoch_authenticator length != 32".into()))?;
    Ok(bytes)
}

fn compute_group_safety_number(
    group: &mls_rs::Group<DuhcordClientConfig>,
) -> Result<String, EngineError> {
    let auth = group_epoch_auth(group)?;
    let mut members = Vec::new();
    for m in group.roster().members_iter() {
        if let Some((cred, pk)) = DuhcordCredential::from_signing_identity(&m.signing_identity) {
            members.push((cred.user_id, pk, cred.client));
        }
    }
    Ok(group_safety_number(group.group_id(), &auth, &members))
}

fn derive_guild_sender_chain(
    group: &mls_rs::Group<DuhcordClientConfig>,
    epoch: u64,
    channel_id: u64,
    thread_id: u64,
    sender_user_id: u64,
    sender_device_id: &[u8; 8],
) -> Result<Zeroizing<[u8; 32]>, EngineError> {
    let mut context = [0u8; 16];
    context[..8].copy_from_slice(&channel_id.to_be_bytes());
    context[8..16].copy_from_slice(&thread_id.to_be_bytes());
    let channel_secret = group
        .export_secret(b"duhcord-channel-v4", &context, 32)
        .map_err(|e| EngineError::Mls(e.to_string()))?;

    let hk = Hkdf::<Sha256>::new(Some(&epoch.to_be_bytes()), channel_secret.as_ref());
    let mut info = Vec::with_capacity(23 + 8 + 8);
    info.extend_from_slice(b"duhcord-sender-chain-v4");
    info.extend_from_slice(&sender_user_id.to_be_bytes());
    info.extend_from_slice(sender_device_id);
    let mut out = Zeroizing::new([0u8; 32]);
    hk.expand(&info, out.as_mut())
        .map_err(|_| EngineError::Crypto("HKDF expand failed"))?;
    Ok(out)
}

fn ratchet_step(
    chain_key: &[u8; 32],
    generation: u32,
) -> (Zeroizing<[u8; 32]>, Zeroizing<[u8; 32]>) {
    let gen_bytes = generation.to_be_bytes();
    let hk_msg = Hkdf::<Sha256>::new(Some(b"duhcord-msg-v4"), chain_key);
    let mut msg_key = Zeroizing::new([0u8; 32]);
    hk_msg
        .expand(&gen_bytes, msg_key.as_mut())
        .expect("32-byte HKDF");

    let hk_next = Hkdf::<Sha256>::new(Some(b"duhcord-next-v4"), chain_key);
    let mut next_chain = Zeroizing::new([0u8; 32]);
    hk_next
        .expand(&gen_bytes, next_chain.as_mut())
        .expect("32-byte HKDF");

    (msg_key, next_chain)
}

fn guild_ratchet_storage_key(
    guild_id: u64,
    epoch: u64,
    channel_id: u64,
    thread_id: u64,
    sender_device_id: &[u8; 8],
) -> String {
    format!(
        "{guild_id}:{epoch}:{channel_id}:{thread_id}:{}",
        hex::encode(sender_device_id)
    )
}

fn now_unix() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn snowflake_unix(id: u64) -> Option<u64> {
    if id < (1u64 << 22) {
        return None;
    }
    Some(((id >> 22) + DISCORD_EPOCH_MS) / 1000)
}

/// Helper: extract raw KeyPackage bytes from an encoded carrier string (for tests and FFI).
pub fn decode_key_package_carrier(
    content: &str,
    attachment: Option<&[u8]>,
) -> Result<Vec<u8>, EngineError> {
    match decode_carrier(content, attachment) {
        Some(DecodedCarrier::Frame {
            kind: FrameKind::KeyPackage,
            payload,
        }) => Ok(payload),
        _ => Err(EngineError::Wire("expected KeyPackage carrier (0x42)")),
    }
}

/// Helper: compute deterministic device_id from `(user_id, ed25519_pk)`.
pub fn device_id_for(user_id: u64, pk: &[u8; 32]) -> [u8; 8] {
    compute_device_id(user_id, pk)
}
