//! Protocol v4 (RFC 9420 MLS + Hybrid Post-Quantum X-Wing `ML-KEM-768 + X25519`)
//! service layer inside Duhcord Private Companion.
//!
//! Directly links the exact same `duhcord-crypto-v4` engine used by macOS `DuhcordCrypto.xpc`,
//! providing byte-identical 4-Tier MLS + PQ messaging, cryptographic Admin governance,
//! Strict Forward Secrecy local encrypted vaults, and Reel v2 chunk decryption (`duhcord-reel://`).

use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};

use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use duhcord_companion_bridge::ChannelContext;
use duhcord_companion_engine::{ChannelId, MessageId, UserId, WireMessage};
use duhcord_companion_store::Store;
use duhcord_crypto_v4::{
    is_v4_carrier, open_reel_chunk, AdminAuditResult, CarrierMode, ClientKind, DuhcordEngine,
    EncodedCarrier, GroupMutationOutput, GroupSummary, HostOs, IdentityInfo, IncomingEvent,
    InnerKind, PrivateModeLevel, ReelManifest, StoredMessage, Tier, COMPANION_FEATURES,
    DEFAULT_POLICY_FLAGS,
};
use zeroize::Zeroizing;

#[derive(Clone)]
pub struct V4Manager {
    store: Arc<Store>,
    state: Arc<Mutex<V4State>>,
}

#[derive(Default)]
struct V4State {
    engines: HashMap<UserId, DuhcordEngine>,
    locked_reason: HashMap<UserId, String>,
    channels: HashMap<(UserId, ChannelId), ChannelContext>,
    decoded_reels: HashMap<(UserId, MessageId), ReelManifest>,
}

fn current_host_os() -> HostOs {
    #[cfg(target_os = "macos")]
    {
        HostOs::MacOs
    }
    #[cfg(target_os = "windows")]
    {
        HostOs::Windows
    }
    #[cfg(target_os = "linux")]
    {
        HostOs::Linux
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows", target_os = "linux")))]
    {
        HostOs::Other
    }
}

impl V4Manager {
    pub fn new(store: Arc<Store>) -> Self {
        Self {
            store,
            state: Arc::new(Mutex::new(V4State::default())),
        }
    }

    /// Lock and zeroize all in-memory Protocol v4 MLS engines immediately.
    pub fn lock_all(&self) {
        if let Ok(mut guard) = self.state.lock() {
            guard.engines.clear();
            guard.decoded_reels.clear();
        }
    }

    pub fn record_channel_context(&self, user_id: UserId, ctx: ChannelContext) {
        if let Ok(mut guard) = self.state.lock() {
            guard.channels.insert((user_id, ctx.channel_id), ctx);
        }
    }

    fn with_engine<R>(
        &self,
        user_id: UserId,
        f: impl FnOnce(&mut DuhcordEngine, Option<&ChannelContext>) -> Result<R, String>,
        channel_id: Option<ChannelId>,
    ) -> Result<R, String> {
        let mut guard = self
            .state
            .lock()
            .map_err(|_| "v4 state lock poisoned".to_owned())?;

        if !guard.engines.contains_key(&user_id) {
            if let Some(reason) = guard.locked_reason.get(&user_id) {
                return Err(format!("v4 vault locked: {reason}"));
            }
            let master_key = match self.store.load_or_create_v4_master_key(user_id) {
                Ok(k) => k,
                Err(e) => {
                    let msg = e.to_string();
                    guard.locked_reason.insert(user_id, msg.clone());
                    return Err(msg);
                }
            };
            let vault_path = self.store.v4_vault_path(user_id);
            let engine = match DuhcordEngine::open(
                Some(vault_path),
                *master_key,
                user_id,
                ClientKind::Companion,
                current_host_os(),
                COMPANION_FEATURES,
            ) {
                Ok(e) => e,
                Err(e) => {
                    let msg = e.to_string();
                    guard.locked_reason.insert(user_id, msg.clone());
                    return Err(msg);
                }
            };
            guard.engines.insert(user_id, engine);
        }

        let ctx = channel_id.and_then(|ch| guard.channels.get(&(user_id, ch)).cloned());
        let engine = guard
            .engines
            .get_mut(&user_id)
            .ok_or_else(|| "engine missing".to_owned())?;
        f(engine, ctx.as_ref())
    }

    pub fn identity_info(&self, user_id: UserId) -> Result<IdentityInfo, String> {
        self.with_engine(user_id, |e, _| Ok(e.identity_info()), None)
    }

    pub fn group_summary(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
    ) -> Result<GroupSummary, String> {
        self.with_engine(
            user_id,
            |e, ctx| {
                let effective_ch = ctx.and_then(|c| c.parent_id).unwrap_or(channel_id);
                let guild_id = ctx.and_then(|c| c.guild_id);
                let restricted = ctx.is_some_and(|c| c.is_role_restricted);
                e.group_summary(effective_ch, guild_id, restricted)
                    .map_err(|err| err.to_string())
            },
            Some(channel_id),
        )
    }

    pub fn create_key_package(
        &self,
        user_id: UserId,
        carrier: u8,
    ) -> Result<EncodedCarrier, String> {
        let mode = CarrierMode::from_u8(carrier).ok_or_else(|| "invalid carrier".to_owned())?;
        self.with_engine(
            user_id,
            |e, _| e.create_key_package(mode).map_err(|err| err.to_string()),
            None,
        )
    }

    pub fn create_dm_group(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
        peer_user_id: UserId,
        peer_kp_b64: &str,
        carrier: u8,
    ) -> Result<GroupMutationOutput, String> {
        let kp = B64.decode(peer_kp_b64).map_err(|e| e.to_string())?;
        let mode = CarrierMode::from_u8(carrier).ok_or_else(|| "invalid carrier".to_owned())?;
        self.with_engine(
            user_id,
            |e, _| {
                e.create_dm_group(channel_id, peer_user_id, &kp, mode)
                    .map_err(|err| err.to_string())
            },
            Some(channel_id),
        )
    }

    #[allow(clippy::too_many_arguments)]
    pub fn create_managed_group(
        &self,
        user_id: UserId,
        tier: u8,
        channel_id: ChannelId,
        guild_id: u64,
        is_role_restricted: bool,
        private_mode: u8,
        carrier: u8,
    ) -> Result<(EncodedCarrier, String), String> {
        let t = Tier::from_u8(tier).ok_or_else(|| "invalid tier".to_owned())?;
        let pm = PrivateModeLevel::from_u8(private_mode)
            .ok_or_else(|| "invalid private_mode".to_owned())?;
        let mode = CarrierMode::from_u8(carrier).ok_or_else(|| "invalid carrier".to_owned())?;
        self.with_engine(
            user_id,
            |e, _| {
                e.create_managed_group(
                    t,
                    channel_id,
                    guild_id,
                    is_role_restricted,
                    pm,
                    mode,
                    DEFAULT_POLICY_FLAGS,
                )
                .map_err(|err| err.to_string())
            },
            Some(channel_id),
        )
    }

    pub fn create_guild_root(
        &self,
        user_id: UserId,
        guild_id: u64,
        anchor_channel_id: ChannelId,
        guild_owner_id: UserId,
        carrier: u8,
    ) -> Result<(EncodedCarrier, String), String> {
        let mode = CarrierMode::from_u8(carrier).ok_or_else(|| "invalid carrier".to_owned())?;
        self.with_engine(
            user_id,
            |e, _| {
                e.create_guild_root(
                    guild_id,
                    anchor_channel_id,
                    guild_owner_id,
                    mode,
                    DEFAULT_POLICY_FLAGS,
                )
                .map_err(|err| err.to_string())
            },
            Some(anchor_channel_id),
        )
    }

    pub fn admit_members(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
        key_packages_b64: &[String],
    ) -> Result<GroupMutationOutput, String> {
        let mut kps = Vec::with_capacity(key_packages_b64.len());
        for b in key_packages_b64 {
            kps.push(B64.decode(b).map_err(|e| e.to_string())?);
        }
        self.with_engine(
            user_id,
            |e, _| {
                e.admit_members(channel_id, &kps)
                    .map_err(|err| err.to_string())
            },
            Some(channel_id),
        )
    }

    pub fn remove_member(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
        target_user_id: UserId,
        target_device_id_hex: Option<&str>,
    ) -> Result<GroupMutationOutput, String> {
        self.with_engine(
            user_id,
            |e, _| {
                e.remove_member(channel_id, target_user_id, target_device_id_hex)
                    .map_err(|err| err.to_string())
            },
            Some(channel_id),
        )
    }

    pub fn update_policy(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
        private_mode: Option<u8>,
        carrier: Option<u8>,
        promote_admin_user_ids: &[UserId],
        demote_admin_user_ids: &[UserId],
    ) -> Result<GroupMutationOutput, String> {
        let pm = match private_mode {
            Some(v) => Some(
                PrivateModeLevel::from_u8(v).ok_or_else(|| "invalid private_mode".to_owned())?,
            ),
            None => None,
        };
        let mode = match carrier {
            Some(v) => Some(CarrierMode::from_u8(v).ok_or_else(|| "invalid carrier".to_owned())?),
            None => None,
        };
        self.with_engine(
            user_id,
            |e, _| {
                e.update_policy(
                    channel_id,
                    pm,
                    mode,
                    None,
                    promote_admin_user_ids,
                    demote_admin_user_ids,
                )
                .map_err(|err| err.to_string())
            },
            Some(channel_id),
        )
    }

    pub fn encrypt_text(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
        text: &str,
    ) -> Result<(EncodedCarrier, Option<EncodedCarrier>), String> {
        self.with_engine(
            user_id,
            |e, ctx| {
                let effective_ch = ctx.and_then(|c| c.parent_id).unwrap_or(channel_id);
                let thread_id = if ctx.and_then(|c| c.parent_id).is_some() {
                    channel_id
                } else {
                    0
                };
                let guild_id = ctx.and_then(|c| c.guild_id);
                let restricted = ctx.is_some_and(|c| c.is_role_restricted);
                let out = e
                    .encrypt_message(
                        effective_ch,
                        guild_id,
                        thread_id,
                        restricted,
                        InnerKind::Text,
                        text.as_bytes(),
                        false,
                    )
                    .map_err(|err| err.to_string())?;
                Ok((out.carrier, out.pcs_update_commit))
            },
            Some(channel_id),
        )
    }

    pub fn record_sent_text(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
        message_id: MessageId,
        text: &str,
    ) -> Result<(), String> {
        self.with_engine(
            user_id,
            |e, ctx| {
                let effective_ch = ctx.and_then(|c| c.parent_id).unwrap_or(channel_id);
                let thread_id = if ctx.and_then(|c| c.parent_id).is_some() {
                    channel_id
                } else {
                    0
                };
                e.record_sent_message(
                    effective_ch,
                    thread_id,
                    message_id,
                    InnerKind::Text,
                    text.as_bytes().to_vec(),
                )
                .map_err(|err| err.to_string())
            },
            Some(channel_id),
        )
    }

    /// Ingest an incoming v4 Discord message (if it starts with `dhc4:`/`dhc4a:`/`dhc4f:`).
    pub fn ingest_message(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
        msg: &WireMessage,
        attachment_bytes: Option<&[u8]>,
    ) -> Result<Option<IncomingEvent>, String> {
        if !is_v4_carrier(&msg.content) {
            return Ok(None);
        }
        let ev = self.with_engine(
            user_id,
            |e, ctx| {
                let effective_ch = ctx.and_then(|c| c.parent_id).unwrap_or(channel_id);
                let thread_id = if ctx.and_then(|c| c.parent_id).is_some() {
                    channel_id
                } else {
                    0
                };
                let guild_id = ctx.and_then(|c| c.guild_id);
                let founder = ctx.and_then(|c| c.owner_id);
                let restricted = ctx.is_some_and(|c| c.is_role_restricted);
                e.process_incoming(
                    effective_ch,
                    guild_id,
                    thread_id,
                    msg.id,
                    msg.author_id,
                    None,
                    &msg.content,
                    attachment_bytes,
                    founder,
                    restricted,
                )
                .map_err(|err| err.to_string())
            },
            Some(channel_id),
        )?;

        if let IncomingEvent::Decrypted(ref stored) = ev {
            if stored.kind == InnerKind::ReelManifest as u8 {
                if let Ok(manifest) = ReelManifest::decode(&stored.body) {
                    if let Ok(mut guard) = self.state.lock() {
                        guard.decoded_reels.insert((user_id, msg.id), manifest);
                    }
                }
            }
        }
        Ok(Some(ev))
    }

    pub fn cached_messages(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
    ) -> Result<Vec<StoredMessage>, String> {
        self.with_engine(
            user_id,
            |e, ctx| {
                let effective_ch = ctx.and_then(|c| c.parent_id).unwrap_or(channel_id);
                let thread_id = ctx.and_then(|c| c.parent_id).map(|_| channel_id);
                Ok(e.cached_messages(effective_ch, thread_id))
            },
            Some(channel_id),
        )
    }

    pub fn delete_cached_messages(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
        ids: &[MessageId],
    ) {
        let _ = self.with_engine(
            user_id,
            |e, ctx| {
                let effective_ch = ctx.and_then(|c| c.parent_id).unwrap_or(channel_id);
                e.delete_cached_messages(effective_ch, ids)
                    .map_err(|err| err.to_string())
            },
            Some(channel_id),
        );
        if let Ok(mut guard) = self.state.lock() {
            for id in ids {
                guard.decoded_reels.remove(&(user_id, *id));
            }
        }
    }

    pub fn audit_discord_admins(
        &self,
        user_id: UserId,
        channel_id: ChannelId,
        discord_admin_user_ids: &[UserId],
    ) -> Result<AdminAuditResult, String> {
        self.with_engine(
            user_id,
            |e, _| {
                e.audit_discord_admins(channel_id, discord_admin_user_ids)
                    .map_err(|err| err.to_string())
            },
            Some(channel_id),
        )
    }

    pub fn get_reel_manifest(
        &self,
        user_id: UserId,
        message_id: MessageId,
    ) -> Option<ReelManifest> {
        self.state
            .lock()
            .ok()
            .and_then(|g| g.decoded_reels.get(&(user_id, message_id)).cloned())
    }

    /// Decrypt and verify a downloaded Reel v2 sealed chunk (for `duhcord-reel://` streaming playback).
    pub fn open_reel_chunk(
        manifest: &ReelManifest,
        channel_id: ChannelId,
        chunk_index: usize,
        sealed: &[u8],
    ) -> Result<Zeroizing<Vec<u8>>, String> {
        let entry = manifest
            .chunks
            .get(chunk_index)
            .ok_or_else(|| "chunk index out of range".to_owned())?;
        open_reel_chunk(
            &manifest.master_file_key,
            &manifest.reel_id,
            channel_id,
            chunk_index as u32,
            manifest.chunks.len() as u32,
            manifest.total_bytes,
            entry.plain_len,
            &entry.sha256,
            sealed,
        )
        .map_err(|e| e.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use duhcord_crypto_v4::{decode_key_package_carrier, DUHCORD_MAC_FEATURES};

    #[test]
    fn mac_duhcord_and_companion_v4_pq_mls_interop() {
        Store::use_mock_keyring();
        let tmp = std::env::temp_dir().join(format!("duhcord-v4-interop-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let store = Arc::new(Store::open(&tmp).expect("store"));
        let companion = V4Manager::new(store);

        // macOS Duhcord client (in-memory)
        let mut mac = DuhcordEngine::open(
            None,
            [0x11; 32],
            5001,
            ClientKind::Duhcord,
            HostOs::MacOs,
            DUHCORD_MAC_FEATURES,
        )
        .expect("mac engine");

        // Companion generates PQ KeyPackage
        let comp_kp = companion.create_key_package(5002, 0).expect("comp kp");
        let comp_kp_bytes =
            decode_key_package_carrier(&comp_kp.content, comp_kp.attachment.as_deref()).unwrap();

        // macOS Duhcord initializes Tier 1 DM with Companion
        let dm_ch = 77_001;
        let init = mac
            .create_dm_group(dm_ch, 5002, &comp_kp_bytes, CarrierMode::DenseText)
            .expect("mac create dm");
        let welcome = init.welcome.as_ref().expect("welcome");

        // Companion ingests Welcome
        let wire_welcome = WireMessage {
            id: 1001,
            author_id: 5001,
            content: welcome.content.clone(),
            edited_at: None,
            attachments: Vec::new(),
        };
        let ev = companion
            .ingest_message(5002, dm_ch, &wire_welcome, welcome.attachment.as_deref())
            .expect("ingest welcome")
            .expect("v4 event");
        match ev {
            IncomingEvent::WelcomeJoined { safety_number, .. } => {
                assert_eq!(safety_number, init.safety_number);
            }
            other => panic!("expected WelcomeJoined, got {other:?}"),
        }

        // Companion sends encrypted PQ-MLS message -> macOS Duhcord decrypts!
        let (carrier, _) = companion
            .encrypt_text(5002, dm_ch, "hello from companion v4 PQ-MLS!")
            .expect("comp encrypt");
        let mac_ev = mac
            .process_incoming(
                dm_ch,
                None,
                0,
                1002,
                5002,
                None,
                &carrier.content,
                carrier.attachment.as_deref(),
                None,
                false,
            )
            .expect("mac decrypt");
        assert!(matches!(
            mac_ev,
            IncomingEvent::Decrypted(m) if m.body == b"hello from companion v4 PQ-MLS!"
        ));

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
