//! AEAD-encrypted local vault (`XChaCha20-Poly1305`) holding MLS group states,
//! one-time KeyPackage private keys, pinned Tier 4 guild policies, forward-secret
//! Tier 4 channel ratchets, decrypted message history (Strict FS), and Reel v2 upload journals.

use crate::policy::{ChannelCheckpoint, ClientKind, DuhcordPolicy, HostOs, Tier};
use crate::reel::ReelChunkEntry;
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use mls_rs_core::{
    crypto::HpkeSecretKey,
    error::IntoAnyError,
    group::{EpochRecord, GroupState, GroupStateStorage},
    key_package::{KeyPackageData, KeyPackageStorage},
    psk::{ExternalPskId, PreSharedKey, PreSharedKeyStorage},
};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    fs::{self, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
    sync::{Arc, RwLock},
};
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

const VAULT_MAGIC: &[u8; 8] = b"DUHV4\x00\x00\x01";
const NONCE_LEN: usize = 24;
const MAX_PRIOR_EPOCHS: usize = 5;
pub const MAX_SKIPPED_GUILD_KEYS: usize = 64;
const MAX_STORED_MESSAGES_PER_CHANNEL: usize = 2000;

#[derive(Debug, thiserror::Error)]
pub enum VaultError {
    #[error("vault I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("vault corrupted or wrong master key (fail-closed)")]
    CorruptOrWrongKey,
    #[error("vault serialization failed: {0}")]
    Serialization(String),
    #[error("CSPRNG failed: {0}")]
    Random(String),
    #[error("vault lock poisoned")]
    LockPoisoned,
}

impl IntoAnyError for VaultError {
    fn into_dyn_error(self) -> Result<Box<dyn std::error::Error + Send + Sync>, Self> {
        Ok(self.into())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct IdentityRecord {
    #[zeroize(skip)]
    pub user_id: u64,
    pub ed25519_seed: [u8; 32],
    #[zeroize(skip)]
    pub client: ClientKind,
    #[zeroize(skip)]
    pub host: HostOs,
    #[zeroize(skip)]
    pub features: u16,
}

#[derive(Debug, Clone, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct StoredKeyPackage {
    #[zeroize(skip)]
    pub key_package_bytes: Vec<u8>,
    pub init_key: Vec<u8>,
    pub leaf_node_key: Vec<u8>,
    #[zeroize(skip)]
    pub expiration: u64,
}

impl From<KeyPackageData> for StoredKeyPackage {
    fn from(d: KeyPackageData) -> Self {
        Self {
            key_package_bytes: d.key_package_bytes,
            init_key: d.init_key.as_ref().to_vec(),
            leaf_node_key: d.leaf_node_key.as_ref().to_vec(),
            expiration: d.expiration,
        }
    }
}

impl From<&StoredKeyPackage> for KeyPackageData {
    fn from(s: &StoredKeyPackage) -> Self {
        KeyPackageData::new(
            s.key_package_bytes.clone(),
            HpkeSecretKey::from(s.init_key.clone()),
            HpkeSecretKey::from(s.leaf_node_key.clone()),
            s.expiration,
        )
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PendingKeyPackage {
    pub message_id: u64,
    pub user_id: u64,
    pub device_id_hex: String,
    pub ed25519_pk: [u8; 32],
    pub key_code: String,
    pub client: ClientKind,
    pub features: u16,
    pub key_package_bytes: Vec<u8>,
    pub received_unix: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChannelRecord {
    pub channel_id: u64,
    pub guild_id: u64,
    pub tier: Tier,
    pub group_id: Vec<u8>,
    pub is_role_restricted: bool,
    pub pinned_policy: DuhcordPolicy,
    pub last_checkpoint: Option<ChannelCheckpoint>,
    pub msgs_since_pcs: u32,
    pub last_pcs_unix: u64,
    pub pending_key_packages: Vec<PendingKeyPackage>,
    /// Lowest Discord Snowflake accepted for each epoch transition (deterministic conflict resolution).
    pub adopted_epoch_commits: BTreeMap<u64, u64>,
}

/// Fail-closed pinned Tier 4 Private Server policy.
/// Even if Discord deletes the pinned `GuildAnchor`, clients stay locked to Private mode.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PinnedGuildPolicy {
    pub guild_id: u64,
    pub anchor_channel_id: u64,
    pub root_group_id: Vec<u8>,
    pub founder_owner_id: u64,
    pub policy: DuhcordPolicy,
    pub epoch: u64,
    pub epoch_authenticator: [u8; 32],
}

/// Forward-secret per-(guild, epoch, channel, thread, sender_device) symmetric ratchet.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GuildSenderRatchet {
    pub epoch: u64,
    pub next_generation: u32,
    pub chain_key: [u8; 32],
    /// Out-of-order skipped keys (deleted immediately on decrypt; capped at `MAX_SKIPPED_GUILD_KEYS`).
    pub skipped: BTreeMap<u32, [u8; 32]>,
}

impl Zeroize for GuildSenderRatchet {
    fn zeroize(&mut self) {
        self.chain_key.zeroize();
        for key in self.skipped.values_mut() {
            key.zeroize();
        }
        self.skipped.clear();
    }
}

impl Drop for GuildSenderRatchet {
    fn drop(&mut self) {
        self.zeroize();
    }
}

impl ZeroizeOnDrop for GuildSenderRatchet {}

/// Decrypted application message stored locally in the encrypted vault (Strict Forward Secrecy).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct StoredMessage {
    #[zeroize(skip)]
    pub message_id: u64,
    #[zeroize(skip)]
    pub channel_id: u64,
    #[zeroize(skip)]
    pub thread_id: u64,
    #[zeroize(skip)]
    pub sender_user_id: u64,
    #[zeroize(skip)]
    pub sender_device_id_hex: String,
    #[zeroize(skip)]
    pub kind: u8,
    #[zeroize(skip)]
    pub sent_at: u32,
    #[zeroize(skip)]
    pub posted_at: u64,
    pub body: Vec<u8>,
    #[zeroize(skip)]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct UploadJournal {
    pub reel_id_hex: String,
    pub channel_id: u64,
    pub total_chunks: u32,
    pub total_bytes: u64,
    pub uploaded_chunks: Vec<ReelChunkEntry>,
    pub created_unix: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct MlsStorageData {
    pub group_states: BTreeMap<String, Vec<u8>>,
    pub group_epochs: BTreeMap<String, BTreeMap<u64, Vec<u8>>>,
    pub key_packages: BTreeMap<String, StoredKeyPackage>,
}

impl Zeroize for MlsStorageData {
    fn zeroize(&mut self) {
        for bytes in self.group_states.values_mut() {
            bytes.zeroize();
        }
        self.group_states.clear();
        for epochs in self.group_epochs.values_mut() {
            for bytes in epochs.values_mut() {
                bytes.zeroize();
            }
            epochs.clear();
        }
        self.group_epochs.clear();
        for kp in self.key_packages.values_mut() {
            kp.zeroize();
        }
        self.key_packages.clear();
    }
}

impl Drop for MlsStorageData {
    fn drop(&mut self) {
        self.zeroize();
    }
}

impl ZeroizeOnDrop for MlsStorageData {}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VaultSnapshot {
    pub version: u32,
    pub identity: IdentityRecord,
    pub mls: MlsStorageData,
    pub channels: BTreeMap<u64, ChannelRecord>,
    pub pinned_guilds: BTreeMap<u64, PinnedGuildPolicy>,
    pub guild_ratchets: BTreeMap<String, GuildSenderRatchet>,
    pub decrypted_messages: BTreeMap<u64, BTreeMap<u64, StoredMessage>>,
    pub upload_journals: BTreeMap<String, UploadJournal>,
    pub reel_chunk_urls: BTreeMap<u64, BTreeMap<u64, String>>,
}

impl VaultSnapshot {
    pub fn new(identity: IdentityRecord) -> Self {
        Self {
            version: 1,
            identity,
            mls: MlsStorageData::default(),
            channels: BTreeMap::new(),
            pinned_guilds: BTreeMap::new(),
            guild_ratchets: BTreeMap::new(),
            decrypted_messages: BTreeMap::new(),
            upload_journals: BTreeMap::new(),
            reel_chunk_urls: BTreeMap::new(),
        }
    }

    pub fn insert_decrypted_message(&mut self, msg: StoredMessage) {
        let map = self.decrypted_messages.entry(msg.channel_id).or_default();
        map.insert(msg.message_id, msg);
        while map.len() > MAX_STORED_MESSAGES_PER_CHANNEL {
            if let Some(oldest) = map.keys().next().copied() {
                map.remove(&oldest);
            } else {
                break;
            }
        }
    }
}

/// Shared in-memory MLS storage backend synced atomically into `VaultSnapshot`.
#[derive(Clone, Default)]
pub struct VaultMlsStorage {
    inner: Arc<RwLock<MlsStorageData>>,
}

impl VaultMlsStorage {
    pub fn from_data(data: MlsStorageData) -> Self {
        Self {
            inner: Arc::new(RwLock::new(data)),
        }
    }

    pub fn snapshot(&self) -> Result<MlsStorageData, VaultError> {
        let guard = self.inner.read().map_err(|_| VaultError::LockPoisoned)?;
        Ok(guard.clone())
    }

    pub fn remove_group(&self, group_id: &[u8]) -> Result<(), VaultError> {
        let key = hex::encode(group_id);
        let mut guard = self.inner.write().map_err(|_| VaultError::LockPoisoned)?;
        if let Some(mut state) = guard.group_states.remove(&key) {
            state.zeroize();
        }
        if let Some(mut epochs) = guard.group_epochs.remove(&key) {
            for bytes in epochs.values_mut() {
                bytes.zeroize();
            }
        }
        Ok(())
    }
}

impl GroupStateStorage for VaultMlsStorage {
    type Error = VaultError;

    fn state(&self, group_id: &[u8]) -> Result<Option<Zeroizing<Vec<u8>>>, Self::Error> {
        let key = hex::encode(group_id);
        let guard = self.inner.read().map_err(|_| VaultError::LockPoisoned)?;
        Ok(guard
            .group_states
            .get(&key)
            .map(|b| Zeroizing::new(b.clone())))
    }

    fn epoch(
        &self,
        group_id: &[u8],
        epoch_id: u64,
    ) -> Result<Option<Zeroizing<Vec<u8>>>, Self::Error> {
        let key = hex::encode(group_id);
        let guard = self.inner.read().map_err(|_| VaultError::LockPoisoned)?;
        Ok(guard
            .group_epochs
            .get(&key)
            .and_then(|m| m.get(&epoch_id))
            .map(|b| Zeroizing::new(b.clone())))
    }

    fn write(
        &mut self,
        state: GroupState,
        epoch_inserts: Vec<EpochRecord>,
        epoch_updates: Vec<EpochRecord>,
    ) -> Result<(), Self::Error> {
        let key = hex::encode(&state.id);
        let mut guard = self.inner.write().map_err(|_| VaultError::LockPoisoned)?;
        if let Some(mut old) = guard.group_states.insert(key.clone(), state.data.to_vec()) {
            old.zeroize();
        }
        let epochs = guard.group_epochs.entry(key).or_default();
        for rec in epoch_inserts {
            if let Some(mut old) = epochs.insert(rec.id, rec.data.to_vec()) {
                old.zeroize();
            }
        }
        for rec in epoch_updates {
            if let Some(mut old) = epochs.insert(rec.id, rec.data.to_vec()) {
                old.zeroize();
            }
        }
        // Strict FS bound: retain only the newest MAX_PRIOR_EPOCHS prior epochs for out-of-order jitter
        while epochs.len() > MAX_PRIOR_EPOCHS {
            if let Some(oldest) = epochs.keys().next().copied() {
                if let Some(mut old) = epochs.remove(&oldest) {
                    old.zeroize();
                }
            } else {
                break;
            }
        }
        Ok(())
    }

    fn max_epoch_id(&self, group_id: &[u8]) -> Result<Option<u64>, Self::Error> {
        let key = hex::encode(group_id);
        let guard = self.inner.read().map_err(|_| VaultError::LockPoisoned)?;
        Ok(guard
            .group_epochs
            .get(&key)
            .and_then(|m| m.keys().next_back().copied()))
    }
}

impl KeyPackageStorage for VaultMlsStorage {
    type Error = VaultError;

    fn delete(&mut self, id: &[u8]) -> Result<(), Self::Error> {
        let key = hex::encode(id);
        let mut guard = self.inner.write().map_err(|_| VaultError::LockPoisoned)?;
        if let Some(mut old) = guard.key_packages.remove(&key) {
            old.init_key.zeroize();
            old.leaf_node_key.zeroize();
        }
        Ok(())
    }

    fn insert(&mut self, id: Vec<u8>, pkg: KeyPackageData) -> Result<(), Self::Error> {
        let key = hex::encode(id);
        let mut guard = self.inner.write().map_err(|_| VaultError::LockPoisoned)?;
        guard.key_packages.insert(key, StoredKeyPackage::from(pkg));
        Ok(())
    }

    fn get(&self, id: &[u8]) -> Result<Option<KeyPackageData>, Self::Error> {
        let key = hex::encode(id);
        let guard = self.inner.read().map_err(|_| VaultError::LockPoisoned)?;
        Ok(guard.key_packages.get(&key).map(KeyPackageData::from))
    }
}

#[derive(Clone, Default)]
pub struct EmptyPskStore;

impl PreSharedKeyStorage for EmptyPskStore {
    type Error = VaultError;

    fn get(&self, _id: &ExternalPskId) -> Result<Option<PreSharedKey>, Self::Error> {
        Ok(None)
    }
}

/// Encrypted vault file manager (in-memory only when `path` is `None`, e.g. unit tests).
pub struct VaultPersistence {
    path: Option<PathBuf>,
    master_key: Zeroizing<[u8; 32]>,
}

impl VaultPersistence {
    pub fn in_memory(master_key: [u8; 32]) -> Self {
        Self {
            path: None,
            master_key: Zeroizing::new(master_key),
        }
    }

    pub fn on_disk(path: PathBuf, master_key: [u8; 32]) -> Self {
        Self {
            path: Some(path),
            master_key: Zeroizing::new(master_key),
        }
    }

    pub fn load_if_exists(&self) -> Result<Option<VaultSnapshot>, VaultError> {
        let Some(path) = &self.path else {
            return Ok(None);
        };
        if !path.exists() {
            return Ok(None);
        }
        let bytes = fs::read(path)?;
        if bytes.len() < VAULT_MAGIC.len() + NONCE_LEN + 16 {
            return Err(VaultError::CorruptOrWrongKey);
        }
        if &bytes[..VAULT_MAGIC.len()] != VAULT_MAGIC {
            return Err(VaultError::CorruptOrWrongKey);
        }
        let nonce = XNonce::from_slice(&bytes[VAULT_MAGIC.len()..VAULT_MAGIC.len() + NONCE_LEN]);
        let ct = &bytes[VAULT_MAGIC.len() + NONCE_LEN..];
        let cipher = XChaCha20Poly1305::new(self.master_key.as_ref().into());
        let plain = Zeroizing::new(
            cipher
                .decrypt(
                    nonce,
                    Payload {
                        msg: ct,
                        aad: VAULT_MAGIC,
                    },
                )
                .map_err(|_| VaultError::CorruptOrWrongKey)?,
        );
        let snapshot: VaultSnapshot =
            serde_json::from_slice(&plain).map_err(|_| VaultError::CorruptOrWrongKey)?;
        Ok(Some(snapshot))
    }

    pub fn save(&self, snapshot: &VaultSnapshot) -> Result<(), VaultError> {
        let Some(path) = &self.path else {
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let plain = Zeroizing::new(
            serde_json::to_vec(snapshot).map_err(|e| VaultError::Serialization(e.to_string()))?,
        );
        let mut nonce_bytes = [0u8; NONCE_LEN];
        getrandom::fill(&mut nonce_bytes).map_err(|e| VaultError::Random(e.to_string()))?;
        let cipher = XChaCha20Poly1305::new(self.master_key.as_ref().into());
        let ct = cipher
            .encrypt(
                XNonce::from_slice(&nonce_bytes),
                Payload {
                    msg: plain.as_slice(),
                    aad: VAULT_MAGIC,
                },
            )
            .map_err(|_| VaultError::CorruptOrWrongKey)?;

        let mut blob = Vec::with_capacity(VAULT_MAGIC.len() + NONCE_LEN + ct.len());
        blob.extend_from_slice(VAULT_MAGIC);
        blob.extend_from_slice(&nonce_bytes);
        blob.extend_from_slice(&ct);

        atomic_write_0600(path, &blob)
    }
}

fn atomic_write_0600(path: &Path, data: &[u8]) -> Result<(), VaultError> {
    let mut rand_suffix = [0u8; 8];
    getrandom::fill(&mut rand_suffix).map_err(|e| VaultError::Random(e.to_string()))?;
    let file_name = path
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("vault-v4.enc");
    let tmp_path = path.with_file_name(format!(".{file_name}.tmp.{}", hex::encode(rand_suffix)));

    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }

    let mut file = opts.open(&tmp_path)?;
    if let Err(err) = file.write_all(data).and_then(|()| file.sync_all()) {
        let _ = fs::remove_file(&tmp_path);
        return Err(VaultError::Io(err));
    }
    drop(file);

    if let Err(err) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(VaultError::Io(err));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::policy::DUHCORD_MAC_FEATURES;

    #[test]
    fn vault_encrypt_decrypt_and_fail_closed_on_wrong_key_or_corruption() {
        let tmp =
            std::env::temp_dir().join(format!("duhcord-vault-test-{}.enc", std::process::id()));
        let _ = fs::remove_file(&tmp);

        let key = [0x55u8; 32];
        let pers = VaultPersistence::on_disk(tmp.clone(), key);
        let snap = VaultSnapshot::new(IdentityRecord {
            user_id: 99,
            ed25519_seed: [0x11u8; 32],
            client: ClientKind::Duhcord,
            host: HostOs::MacOs,
            features: DUHCORD_MAC_FEATURES,
        });
        pers.save(&snap).expect("save");

        let loaded = pers.load_if_exists().expect("load").expect("some");
        assert_eq!(loaded.identity.user_id, 99);
        assert_eq!(loaded.identity.ed25519_seed, [0x11u8; 32]);

        // Wrong key fails closed
        let wrong = VaultPersistence::on_disk(tmp.clone(), [0x66u8; 32]);
        assert!(matches!(
            wrong.load_if_exists(),
            Err(VaultError::CorruptOrWrongKey)
        ));

        // Corrupted file fails closed
        let mut raw = fs::read(&tmp).unwrap();
        raw[35] ^= 0xFF;
        fs::write(&tmp, &raw).unwrap();
        assert!(matches!(
            pers.load_if_exists(),
            Err(VaultError::CorruptOrWrongKey)
        ));

        let _ = fs::remove_file(&tmp);
    }
}
