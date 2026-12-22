//! Duhcord v4 identity credentials, `DuhcordPolicy` MLS GroupContext extension (`0xF401`),
//! signed `ChannelCheckpoint` (`0x45`), `SyncRequest` (`0x46`), stretched 5200-round safety
//! numbers, and cryptographic `MlsRules` enforcing Admin authority against Discord tampering.

use crate::carrier::CarrierMode;
use ed25519_dalek::{Signature, Signer, SigningKey, Verifier, VerifyingKey};
use mls_rs::{
    group::{GroupContext, Roster},
    mls_rules::{CommitDirection, CommitOptions, CommitSource, EncryptionOptions, ProposalBundle},
    ExtensionList, MlsRules,
};
use mls_rs_core::{
    error::IntoAnyError,
    extension::{Extension, ExtensionType},
    identity::{
        BasicCredential, Credential, CredentialType, IdentityProvider, MemberValidationContext,
        SigningIdentity,
    },
    time::MlsTime,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256, Sha512};
use std::collections::BTreeSet;

/// MLS GroupContext extension type carrying `DuhcordPolicy`.
pub const DUHCORD_POLICY_EXTENSION_TYPE: ExtensionType = ExtensionType::new(0xF401);

pub const CREDENTIAL_VERSION: u8 = 4;
pub const CREDENTIAL_LEN: usize = 21;
pub const POLICY_VERSION: u8 = 1;
pub const MAX_ADMINS: usize = 16;

// Feature flags (`features: u16`)
pub const FEATURE_TEXT: u16 = 1 << 0;
pub const FEATURE_OPEN_IMAGES: u16 = 1 << 1;
pub const FEATURE_OPEN_VIDEO_H264: u16 = 1 << 2;
pub const FEATURE_OPEN_VIDEO_HEVC: u16 = 1 << 3;
pub const FEATURE_OPEN_FILES: u16 = 1 << 4;
pub const FEATURE_SEND_MEDIA: u16 = 1 << 8;

pub const DUHCORD_MAC_FEATURES: u16 = FEATURE_TEXT
    | FEATURE_OPEN_IMAGES
    | FEATURE_OPEN_VIDEO_H264
    | FEATURE_OPEN_VIDEO_HEVC
    | FEATURE_OPEN_FILES
    | FEATURE_SEND_MEDIA;

pub const COMPANION_FEATURES: u16 = FEATURE_TEXT
    | FEATURE_OPEN_IMAGES
    | FEATURE_OPEN_VIDEO_H264
    | FEATURE_OPEN_VIDEO_HEVC
    | FEATURE_OPEN_FILES
    | FEATURE_SEND_MEDIA;

// Policy flags (`flags: u16`)
pub const POLICY_FLAG_ALLOW_COMPANION: u16 = 1 << 0;
pub const POLICY_FLAG_ALLOW_IMAGES: u16 = 1 << 1;
pub const POLICY_FLAG_ALLOW_VIDEO: u16 = 1 << 2;
pub const POLICY_FLAG_PREFER_HEVC: u16 = 1 << 3;

pub const DEFAULT_POLICY_FLAGS: u16 = POLICY_FLAG_ALLOW_COMPANION
    | POLICY_FLAG_ALLOW_IMAGES
    | POLICY_FLAG_ALLOW_VIDEO
    | POLICY_FLAG_PREFER_HEVC;

pub const DEFAULT_PCS_MSG_CADENCE: u32 = 500;
pub const DEFAULT_PCS_DAY_CADENCE: u16 = 7;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum ClientKind {
    Duhcord = 0,
    Companion = 1,
}

impl ClientKind {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0 => Some(Self::Duhcord),
            1 => Some(Self::Companion),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum HostOs {
    MacOs = 0,
    Windows = 1,
    Linux = 2,
    Other = 255,
}

impl HostOs {
    pub fn from_u8(v: u8) -> Self {
        match v {
            0 => Self::MacOs,
            1 => Self::Windows,
            2 => Self::Linux,
            _ => Self::Other,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum Tier {
    Dm = 1,
    GroupDm = 2,
    Channel = 3,
    GuildRoot = 4,
}

impl Tier {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::Dm),
            2 => Some(Self::GroupDm),
            3 => Some(Self::Channel),
            4 => Some(Self::GuildRoot),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum PrivateModeLevel {
    Off = 0,
    Optional = 1,
    Enforced = 2,
}

impl PrivateModeLevel {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0 => Some(Self::Off),
            1 => Some(Self::Optional),
            2 => Some(Self::Enforced),
            _ => None,
        }
    }
}

/// 21-byte signed MLS `BasicCredential` payload.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct DuhcordCredential {
    pub user_id: u64,
    pub device_id: [u8; 8],
    pub client: ClientKind,
    pub host: HostOs,
    pub features: u16,
}

impl DuhcordCredential {
    pub fn new(
        user_id: u64,
        ed25519_pk: &[u8; 32],
        client: ClientKind,
        host: HostOs,
        features: u16,
    ) -> Self {
        Self {
            user_id,
            device_id: compute_device_id(user_id, ed25519_pk),
            client,
            host,
            features,
        }
    }

    pub fn encode(&self) -> [u8; CREDENTIAL_LEN] {
        let mut out = [0u8; CREDENTIAL_LEN];
        out[0] = CREDENTIAL_VERSION;
        out[1..9].copy_from_slice(&self.user_id.to_be_bytes());
        out[9..17].copy_from_slice(&self.device_id);
        out[17] = self.client as u8;
        out[18] = self.host as u8;
        out[19..21].copy_from_slice(&self.features.to_be_bytes());
        out
    }

    pub fn decode(bytes: &[u8]) -> Option<Self> {
        if bytes.len() != CREDENTIAL_LEN || bytes[0] != CREDENTIAL_VERSION {
            return None;
        }
        let user_id = u64::from_be_bytes(bytes[1..9].try_into().ok()?);
        if user_id == 0 {
            return None;
        }
        let device_id: [u8; 8] = bytes[9..17].try_into().ok()?;
        let client = ClientKind::from_u8(bytes[17])?;
        let host = HostOs::from_u8(bytes[18]);
        let features = u16::from_be_bytes(bytes[19..21].try_into().ok()?);
        Some(Self {
            user_id,
            device_id,
            client,
            host,
            features,
        })
    }

    pub fn to_mls_credential(&self) -> Credential {
        Credential::Basic(BasicCredential::new(self.encode().to_vec()))
    }

    pub fn from_signing_identity(si: &SigningIdentity) -> Option<(Self, [u8; 32])> {
        let basic = si.credential.as_basic()?;
        let cred = Self::decode(&basic.identifier)?;
        let pk: [u8; 32] = si.signature_key.as_ref().try_into().ok()?;
        if VerifyingKey::from_bytes(&pk).is_err() {
            return None;
        }
        if cred.device_id != compute_device_id(cred.user_id, &pk) {
            return None;
        }
        Some((cred, pk))
    }

    pub fn unique_mls_identity(&self) -> Vec<u8> {
        let mut id = Vec::with_capacity(16);
        id.extend_from_slice(&self.user_id.to_be_bytes());
        id.extend_from_slice(&self.device_id);
        id
    }
}

pub fn compute_device_id(user_id: u64, ed25519_pk: &[u8; 32]) -> [u8; 8] {
    let mut h = Sha256::new();
    h.update(b"duhcord-device-v4");
    h.update(user_id.to_be_bytes());
    h.update(ed25519_pk);
    let digest = h.finalize();
    let mut id = [0u8; 8];
    id.copy_from_slice(&digest[..8]);
    id
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct AdminEntry {
    pub user_id: u64,
    pub ed25519_pk: [u8; 32],
}

/// Cryptographically authenticated channel/guild policy stored inside MLS GroupContext (`0xF401`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DuhcordPolicy {
    pub tier: Tier,
    pub guild_id: u64,
    pub channel_id: u64,
    pub private_mode: PrivateModeLevel,
    pub carrier: CarrierMode,
    pub flags: u16,
    pub pcs_msg_cadence: u32,
    pub pcs_day_cadence: u16,
    pub admin_keys: Vec<AdminEntry>,
}

impl DuhcordPolicy {
    pub fn validate(&self) -> Result<(), PolicyError> {
        if self.channel_id == 0 {
            return Err(PolicyError::InvalidPolicy("channel_id cannot be 0"));
        }
        match self.tier {
            Tier::Dm => {
                if self.guild_id != 0 {
                    return Err(PolicyError::InvalidPolicy("Tier 1 DM must have guild_id=0"));
                }
                if !self.admin_keys.is_empty() {
                    return Err(PolicyError::InvalidPolicy("Tier 1 DM must have 0 admins"));
                }
            }
            Tier::GroupDm => {
                if self.guild_id != 0 {
                    return Err(PolicyError::InvalidPolicy(
                        "Tier 2 GroupDM must have guild_id=0",
                    ));
                }
                if self.admin_keys.is_empty() || self.admin_keys.len() > MAX_ADMINS {
                    return Err(PolicyError::InvalidPolicy(
                        "Tier 2 GroupDM needs 1..=16 admins",
                    ));
                }
            }
            Tier::Channel | Tier::GuildRoot => {
                if self.guild_id == 0 {
                    return Err(PolicyError::InvalidPolicy(
                        "Tiers 3-4 require nonzero guild_id",
                    ));
                }
                if self.admin_keys.is_empty() || self.admin_keys.len() > MAX_ADMINS {
                    return Err(PolicyError::InvalidPolicy(
                        "Tiers 3-4 require 1..=16 admins",
                    ));
                }
            }
        }
        let mut seen = BTreeSet::new();
        for a in &self.admin_keys {
            if a.user_id == 0 || VerifyingKey::from_bytes(&a.ed25519_pk).is_err() {
                return Err(PolicyError::InvalidPolicy("invalid admin entry key"));
            }
            if !seen.insert(*a) {
                return Err(PolicyError::InvalidPolicy("duplicate admin entry"));
            }
        }
        Ok(())
    }

    pub fn is_admin(&self, user_id: u64, pk: &[u8; 32]) -> bool {
        self.admin_keys
            .iter()
            .any(|a| a.user_id == user_id && &a.ed25519_pk == pk)
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(29 + self.admin_keys.len() * 40);
        out.push(POLICY_VERSION);
        out.push(self.tier as u8);
        out.extend_from_slice(&self.guild_id.to_be_bytes());
        out.extend_from_slice(&self.channel_id.to_be_bytes());
        out.push(self.private_mode as u8);
        out.push(self.carrier as u8);
        out.extend_from_slice(&self.flags.to_be_bytes());
        out.extend_from_slice(&self.pcs_msg_cadence.to_be_bytes());
        out.extend_from_slice(&self.pcs_day_cadence.to_be_bytes());
        out.push(self.admin_keys.len() as u8);
        for a in &self.admin_keys {
            out.extend_from_slice(&a.user_id.to_be_bytes());
            out.extend_from_slice(&a.ed25519_pk);
        }
        out
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, PolicyError> {
        if bytes.len() < 29 || bytes[0] != POLICY_VERSION {
            return Err(PolicyError::InvalidPolicy("bad policy header or version"));
        }
        let tier = Tier::from_u8(bytes[1]).ok_or(PolicyError::InvalidPolicy("invalid tier"))?;
        let guild_id = u64::from_be_bytes(bytes[2..10].try_into().unwrap());
        let channel_id = u64::from_be_bytes(bytes[10..18].try_into().unwrap());
        let private_mode = PrivateModeLevel::from_u8(bytes[18])
            .ok_or(PolicyError::InvalidPolicy("invalid private_mode"))?;
        let carrier =
            CarrierMode::from_u8(bytes[19]).ok_or(PolicyError::InvalidPolicy("invalid carrier"))?;
        let flags = u16::from_be_bytes(bytes[20..22].try_into().unwrap());
        let pcs_msg_cadence = u32::from_be_bytes(bytes[22..26].try_into().unwrap());
        let pcs_day_cadence = u16::from_be_bytes(bytes[26..28].try_into().unwrap());
        let admin_count = usize::from(bytes[28]);
        let expected_len = 29 + admin_count * 40;
        if bytes.len() != expected_len {
            return Err(PolicyError::InvalidPolicy(
                "policy trailing/truncated bytes",
            ));
        }
        let mut admin_keys = Vec::with_capacity(admin_count);
        for i in 0..admin_count {
            let off = 29 + i * 40;
            let user_id = u64::from_be_bytes(bytes[off..off + 8].try_into().unwrap());
            let ed25519_pk: [u8; 32] = bytes[off + 8..off + 40].try_into().unwrap();
            admin_keys.push(AdminEntry {
                user_id,
                ed25519_pk,
            });
        }
        let policy = Self {
            tier,
            guild_id,
            channel_id,
            private_mode,
            carrier,
            flags,
            pcs_msg_cadence,
            pcs_day_cadence,
            admin_keys,
        };
        policy.validate()?;
        Ok(policy)
    }

    pub fn policy_hash(&self) -> [u8; 32] {
        let mut h = Sha256::new();
        h.update(b"duhcord-policy-v4");
        h.update(self.encode());
        h.finalize().into()
    }

    pub fn to_extension_list(&self) -> ExtensionList {
        let mut list = ExtensionList::new();
        list.set(Extension::new(DUHCORD_POLICY_EXTENSION_TYPE, self.encode()));
        list
    }

    pub fn from_extension_list(list: &ExtensionList) -> Result<Self, PolicyError> {
        let ext = list
            .get(DUHCORD_POLICY_EXTENSION_TYPE)
            .ok_or(PolicyError::MissingPolicyExtension)?;
        Self::decode(&ext.extension_data)
    }
}

/// Signed compact anchor pinned in a channel / Tier 4 Guild Anchor (`0x45`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChannelCheckpoint {
    pub group_id: Vec<u8>,
    pub epoch: u64,
    pub epoch_authenticator: [u8; 32],
    pub policy_hash: [u8; 32],
    pub signer_user_id: u64,
    pub signer_pk: [u8; 32],
    pub policy: DuhcordPolicy,
    pub signature: Vec<u8>,
}

impl ChannelCheckpoint {
    pub fn sign(
        group_id: Vec<u8>,
        epoch: u64,
        epoch_authenticator: [u8; 32],
        signer_user_id: u64,
        signing_key: &SigningKey,
        policy: DuhcordPolicy,
    ) -> Result<Self, PolicyError> {
        policy.validate()?;
        let signer_pk = signing_key.verifying_key().to_bytes();
        if policy.tier != Tier::Dm && !policy.is_admin(signer_user_id, &signer_pk) {
            return Err(PolicyError::UnauthorizedCommit(
                "checkpoint signer must be a cryptographic admin",
            ));
        }
        let policy_hash = policy.policy_hash();
        let mut cp = Self {
            group_id,
            epoch,
            epoch_authenticator,
            policy_hash,
            signer_user_id,
            signer_pk,
            policy,
            signature: Vec::new(),
        };
        let to_sign = cp.signing_payload();
        let sig = signing_key.sign(&to_sign);
        cp.signature = sig.to_bytes().to_vec();
        Ok(cp)
    }

    fn signing_payload(&self) -> Vec<u8> {
        let policy_bytes = self.policy.encode();
        let mut out = Vec::with_capacity(140 + self.group_id.len() + policy_bytes.len());
        out.extend_from_slice(b"duhcord-checkpoint-v4");
        out.push(1u8); // version
        out.extend_from_slice(&(self.group_id.len() as u16).to_be_bytes());
        out.extend_from_slice(&self.group_id);
        out.extend_from_slice(&self.epoch.to_be_bytes());
        out.extend_from_slice(&self.epoch_authenticator);
        out.extend_from_slice(&self.policy_hash);
        out.extend_from_slice(&self.signer_user_id.to_be_bytes());
        out.extend_from_slice(&self.signer_pk);
        out.extend_from_slice(&(policy_bytes.len() as u16).to_be_bytes());
        out.extend_from_slice(&policy_bytes);
        out
    }

    pub fn encode(&self) -> Vec<u8> {
        let policy_bytes = self.policy.encode();
        let mut out = Vec::with_capacity(120 + self.group_id.len() + policy_bytes.len() + 64);
        out.push(1u8); // version
        out.extend_from_slice(&(self.group_id.len() as u16).to_be_bytes());
        out.extend_from_slice(&self.group_id);
        out.extend_from_slice(&self.epoch.to_be_bytes());
        out.extend_from_slice(&self.epoch_authenticator);
        out.extend_from_slice(&self.policy_hash);
        out.extend_from_slice(&self.signer_user_id.to_be_bytes());
        out.extend_from_slice(&self.signer_pk);
        out.extend_from_slice(&(policy_bytes.len() as u16).to_be_bytes());
        out.extend_from_slice(&policy_bytes);
        out.extend_from_slice(&self.signature);
        out
    }

    pub fn decode_and_verify(bytes: &[u8]) -> Result<Self, PolicyError> {
        if bytes.len() < 3 || bytes[0] != 1 {
            return Err(PolicyError::InvalidCheckpoint("bad version or length"));
        }
        let gid_len = usize::from(u16::from_be_bytes([bytes[1], bytes[2]]));
        if gid_len == 0 || gid_len > 64 {
            return Err(PolicyError::InvalidCheckpoint("invalid group_id length"));
        }
        let mut pos = 3;
        if bytes.len() < pos + gid_len + 8 + 32 + 32 + 8 + 32 + 2 + 64 {
            return Err(PolicyError::InvalidCheckpoint("truncated checkpoint"));
        }
        let group_id = bytes[pos..pos + gid_len].to_vec();
        pos += gid_len;
        let epoch = u64::from_be_bytes(bytes[pos..pos + 8].try_into().unwrap());
        pos += 8;
        let epoch_authenticator: [u8; 32] = bytes[pos..pos + 32].try_into().unwrap();
        pos += 32;
        let policy_hash: [u8; 32] = bytes[pos..pos + 32].try_into().unwrap();
        pos += 32;
        let signer_user_id = u64::from_be_bytes(bytes[pos..pos + 8].try_into().unwrap());
        pos += 8;
        let signer_pk: [u8; 32] = bytes[pos..pos + 32].try_into().unwrap();
        pos += 32;
        let policy_len = usize::from(u16::from_be_bytes(bytes[pos..pos + 2].try_into().unwrap()));
        pos += 2;
        if bytes.len() != pos + policy_len + 64 {
            return Err(PolicyError::InvalidCheckpoint(
                "bad policy/signature length",
            ));
        }
        let policy = DuhcordPolicy::decode(&bytes[pos..pos + policy_len])?;
        pos += policy_len;
        let sig_bytes: [u8; 64] = bytes[pos..pos + 64].try_into().unwrap();

        if policy.policy_hash() != policy_hash {
            return Err(PolicyError::InvalidCheckpoint("policy hash mismatch"));
        }
        if policy.tier != Tier::Dm && !policy.is_admin(signer_user_id, &signer_pk) {
            return Err(PolicyError::InvalidCheckpoint(
                "checkpoint signer is not a cryptographic admin",
            ));
        }

        let cp = Self {
            group_id,
            epoch,
            epoch_authenticator,
            policy_hash,
            signer_user_id,
            signer_pk,
            policy,
            signature: sig_bytes.to_vec(),
        };
        let vk = VerifyingKey::from_bytes(&signer_pk)
            .map_err(|_| PolicyError::InvalidCheckpoint("invalid signer pubkey"))?;
        let sig = Signature::from_bytes(&sig_bytes);
        vk.verify(&cp.signing_payload(), &sig)
            .map_err(|_| PolicyError::InvalidCheckpoint("invalid Ed25519 signature"))?;
        Ok(cp)
    }
}

/// Signed compact sync request (`0x46`) used when no pin exists or a device missed epochs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SyncRequest {
    pub group_id: Vec<u8>,
    pub requester_user_id: u64,
    pub requester_pk: [u8; 32],
    pub known_epoch: u64,
    pub signature: Vec<u8>,
}

impl SyncRequest {
    pub fn sign(
        group_id: Vec<u8>,
        requester_user_id: u64,
        signing_key: &SigningKey,
        known_epoch: u64,
    ) -> Self {
        let requester_pk = signing_key.verifying_key().to_bytes();
        let mut req = Self {
            group_id,
            requester_user_id,
            requester_pk,
            known_epoch,
            signature: Vec::new(),
        };
        let sig = signing_key.sign(&req.signing_payload());
        req.signature = sig.to_bytes().to_vec();
        req
    }

    fn signing_payload(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(80 + self.group_id.len());
        out.extend_from_slice(b"duhcord-sync-req-v4");
        out.push(1u8);
        out.extend_from_slice(&(self.group_id.len() as u16).to_be_bytes());
        out.extend_from_slice(&self.group_id);
        out.extend_from_slice(&self.requester_user_id.to_be_bytes());
        out.extend_from_slice(&self.requester_pk);
        out.extend_from_slice(&self.known_epoch.to_be_bytes());
        out
    }

    pub fn encode(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(115 + self.group_id.len());
        out.push(1u8);
        out.extend_from_slice(&(self.group_id.len() as u16).to_be_bytes());
        out.extend_from_slice(&self.group_id);
        out.extend_from_slice(&self.requester_user_id.to_be_bytes());
        out.extend_from_slice(&self.requester_pk);
        out.extend_from_slice(&self.known_epoch.to_be_bytes());
        out.extend_from_slice(&self.signature);
        out
    }

    pub fn decode_and_verify(bytes: &[u8]) -> Result<Self, PolicyError> {
        if bytes.len() < 3 || bytes[0] != 1 {
            return Err(PolicyError::InvalidCheckpoint("bad sync request header"));
        }
        let gid_len = usize::from(u16::from_be_bytes([bytes[1], bytes[2]]));
        if gid_len == 0 || gid_len > 64 || bytes.len() != 3 + gid_len + 8 + 32 + 8 + 64 {
            return Err(PolicyError::InvalidCheckpoint("bad sync request length"));
        }
        let mut pos = 3;
        let group_id = bytes[pos..pos + gid_len].to_vec();
        pos += gid_len;
        let requester_user_id = u64::from_be_bytes(bytes[pos..pos + 8].try_into().unwrap());
        pos += 8;
        let requester_pk: [u8; 32] = bytes[pos..pos + 32].try_into().unwrap();
        pos += 32;
        let known_epoch = u64::from_be_bytes(bytes[pos..pos + 8].try_into().unwrap());
        pos += 8;
        let sig_bytes: [u8; 64] = bytes[pos..pos + 64].try_into().unwrap();
        let req = Self {
            group_id,
            requester_user_id,
            requester_pk,
            known_epoch,
            signature: sig_bytes.to_vec(),
        };
        let vk = VerifyingKey::from_bytes(&requester_pk)
            .map_err(|_| PolicyError::InvalidCheckpoint("invalid sync requester pubkey"))?;
        vk.verify(&req.signing_payload(), &Signature::from_bytes(&sig_bytes))
            .map_err(|_| PolicyError::InvalidCheckpoint("invalid sync request signature"))?;
        Ok(req)
    }
}

// ---------------------------------------------------------------------------
// Stretched Safety Numbers & Device Key Codes (5,200 SHA-512 rounds)
// ---------------------------------------------------------------------------

const STRETCH_ROUNDS: usize = 5200;

fn stretched_digits(label: &[u8], input: &[u8], groups: usize) -> String {
    let mut h = Sha512::new();
    h.update(label);
    h.update(input);
    let mut state: [u8; 64] = h.finalize().into();

    for _ in 0..STRETCH_ROUNDS {
        let mut round = Sha512::new();
        round.update(state);
        round.update(input);
        state = round.finalize().into();
    }

    let mut second = Sha512::new();
    second.update(state);
    let state2: [u8; 64] = second.finalize().into();

    let mut combined = [0u8; 128];
    combined[..64].copy_from_slice(&state);
    combined[64..].copy_from_slice(&state2);

    let mut parts = Vec::with_capacity(groups);
    for g in 0..groups {
        let off = g * 5;
        let val = (u64::from(combined[off]) << 32)
            | (u64::from(combined[off + 1]) << 24)
            | (u64::from(combined[off + 2]) << 16)
            | (u64::from(combined[off + 3]) << 8)
            | u64::from(combined[off + 4]);
        parts.push(format!("{:05}", val % 100_000));
    }
    parts.join(" ")
}

/// 30-digit Device Key Code (6 groups of 5), bound to `(user_id, ed25519_pk)`.
pub fn device_key_code(user_id: u64, ed25519_pk: &[u8; 32]) -> String {
    let mut input = [0u8; 40];
    input[..8].copy_from_slice(&user_id.to_be_bytes());
    input[8..40].copy_from_slice(ed25519_pk);
    stretched_digits(b"duhcord-key-code-v4", &input, 6)
}

/// 60-digit Group / DM Safety Number (12 groups of 5), bound to `(group_id, epoch_authenticator, sorted roster)`.
pub fn group_safety_number(
    group_id: &[u8],
    epoch_authenticator: &[u8],
    members: &[(u64, [u8; 32], ClientKind)],
) -> String {
    let mut sorted: Vec<(u64, [u8; 32], u8)> =
        members.iter().map(|&(u, pk, c)| (u, pk, c as u8)).collect();
    sorted.sort();
    sorted.dedup();

    let mut input =
        Vec::with_capacity(group_id.len() + epoch_authenticator.len() + sorted.len() * 41);
    input.extend_from_slice(group_id);
    input.extend_from_slice(epoch_authenticator);
    for (u, pk, c) in sorted {
        input.extend_from_slice(&u.to_be_bytes());
        input.extend_from_slice(&pk);
        input.push(c);
    }
    stretched_digits(b"duhcord-safety-number-v4", &input, 12)
}

// ---------------------------------------------------------------------------
// MLS IdentityProvider & Cryptographic Governance MlsRules
// ---------------------------------------------------------------------------

#[derive(Debug, thiserror::Error)]
pub enum PolicyError {
    #[error("invalid Duhcord credential")]
    InvalidCredential,
    #[error("missing DuhcordPolicy extension (0xF401)")]
    MissingPolicyExtension,
    #[error("invalid DuhcordPolicy: {0}")]
    InvalidPolicy(&'static str),
    #[error("invalid checkpoint: {0}")]
    InvalidCheckpoint(&'static str),
    #[error("unauthorized commit: {0}")]
    UnauthorizedCommit(&'static str),
    #[error("external commits are disabled")]
    ExternalCommitDisabled,
    #[error("tier 1 DM cannot have more than 2 distinct Discord accounts")]
    DmMemberLimitExceeded,
    #[error("unsupported proposal type")]
    UnsupportedProposal,
}

impl IntoAnyError for PolicyError {
    fn into_dyn_error(self) -> Result<Box<dyn std::error::Error + Send + Sync>, Self> {
        Ok(self.into())
    }
}

/// Validates that every MLS leaf carries a genuine 21-byte `DuhcordCredential`
/// whose `device_id` matches `SHA-256("duhcord-device-v4" || user_id || ed25519_pk)[0..8]`.
#[derive(Clone, Debug, Default)]
pub struct DuhcordIdentityProvider;

impl IdentityProvider for DuhcordIdentityProvider {
    type Error = PolicyError;

    fn validate_member(
        &self,
        signing_identity: &SigningIdentity,
        _timestamp: Option<MlsTime>,
        context: MemberValidationContext<'_>,
    ) -> Result<(), Self::Error> {
        let (cred, _pk) = DuhcordCredential::from_signing_identity(signing_identity)
            .ok_or(PolicyError::InvalidCredential)?;

        // Enforce allow_companion policy flag when present in GroupContext
        if let Some(exts) = context.new_extensions() {
            if let Ok(policy) = DuhcordPolicy::from_extension_list(exts) {
                if cred.client == ClientKind::Companion
                    && (policy.flags & POLICY_FLAG_ALLOW_COMPANION == 0)
                {
                    return Err(PolicyError::UnauthorizedCommit(
                        "Companion devices are disabled by channel policy",
                    ));
                }
            }
        }
        Ok(())
    }

    fn validate_external_sender(
        &self,
        _signing_identity: &SigningIdentity,
        _timestamp: Option<MlsTime>,
        _extensions: Option<&ExtensionList>,
    ) -> Result<(), Self::Error> {
        Err(PolicyError::ExternalCommitDisabled)
    }

    fn identity(
        &self,
        signing_identity: &SigningIdentity,
        _extensions: &ExtensionList,
    ) -> Result<Vec<u8>, Self::Error> {
        let (cred, _pk) = DuhcordCredential::from_signing_identity(signing_identity)
            .ok_or(PolicyError::InvalidCredential)?;
        Ok(cred.unique_mls_identity())
    }

    fn valid_successor(
        &self,
        predecessor: &SigningIdentity,
        successor: &SigningIdentity,
        _extensions: &ExtensionList,
    ) -> Result<bool, Self::Error> {
        let Some((p_cred, _)) = DuhcordCredential::from_signing_identity(predecessor) else {
            return Ok(false);
        };
        let Some((s_cred, _)) = DuhcordCredential::from_signing_identity(successor) else {
            return Ok(false);
        };
        Ok(p_cred.user_id == s_cred.user_id && p_cred.device_id == s_cred.device_id)
    }

    fn supported_types(&self) -> Vec<CredentialType> {
        vec![CredentialType::BASIC]
    }
}

/// Cryptographic governance engine plugged directly into `mls-rs`.
/// Prevents Discord from forging Adds, Removes, or Policy changes even if Discord
/// manipulates a user's Discord `Administrator` role bit!
#[derive(Clone, Debug, Default)]
pub struct DuhcordMlsRules;

impl MlsRules for DuhcordMlsRules {
    type Error = PolicyError;

    fn filter_proposals(
        &self,
        _direction: CommitDirection,
        source: CommitSource,
        current_roster: &Roster,
        current_context: &GroupContext,
        proposals: ProposalBundle,
    ) -> Result<ProposalBundle, Self::Error> {
        let committer = match source {
            CommitSource::ExistingMember(m) => m,
            CommitSource::NewMember(_) => return Err(PolicyError::ExternalCommitDisabled),
        };

        let (committer_cred, committer_pk) =
            DuhcordCredential::from_signing_identity(&committer.signing_identity)
                .ok_or(PolicyError::InvalidCredential)?;

        let current_policy = DuhcordPolicy::from_extension_list(&current_context.extensions)?;

        // Reject unsupported proposal kinds unconditionally
        if !proposals.reinit_proposals().is_empty()
            || !proposals.external_init_proposals().is_empty()
            || !proposals.custom_proposals().is_empty()
        {
            return Err(PolicyError::UnsupportedProposal);
        }

        let has_structural = !proposals.add_proposals().is_empty()
            || !proposals.remove_proposals().is_empty()
            || !proposals.group_context_ext_proposals().is_empty();

        match current_policy.tier {
            Tier::Dm => {
                // Tier 1: bilateral; no policy tier/admin changes allowed; max 2 distinct users.
                for gce in proposals.group_context_ext_proposals() {
                    let new_policy = DuhcordPolicy::from_extension_list(&gce.proposal)?;
                    if new_policy.tier != Tier::Dm
                        || new_policy.guild_id != 0
                        || new_policy.channel_id != current_policy.channel_id
                        || !new_policy.admin_keys.is_empty()
                    {
                        return Err(PolicyError::UnauthorizedCommit(
                            "illegal Tier 1 DM policy transition",
                        ));
                    }
                }
                let mut distinct_users = BTreeSet::new();
                for member in current_roster.members_iter() {
                    if let Some((c, _)) =
                        DuhcordCredential::from_signing_identity(&member.signing_identity)
                    {
                        distinct_users.insert(c.user_id);
                    }
                }
                for add in proposals.add_proposals() {
                    let (c, _) = DuhcordCredential::from_signing_identity(
                        add.proposal.key_package().signing_identity(),
                    )
                    .ok_or(PolicyError::InvalidCredential)?;
                    distinct_users.insert(c.user_id);
                }
                if distinct_users.len() > 2 {
                    return Err(PolicyError::DmMemberLimitExceeded);
                }
            }
            Tier::GroupDm | Tier::Channel | Tier::GuildRoot => {
                if has_structural {
                    // MUST be signed by a cryptographic Admin in the PRIOR epoch's DuhcordPolicy!
                    if !current_policy.is_admin(committer_cred.user_id, &committer_pk) {
                        return Err(PolicyError::UnauthorizedCommit(
                            "non-admin attempted structural commit",
                        ));
                    }
                }
                // Validate any proposed GroupContextExtensions policy update
                for gce in proposals.group_context_ext_proposals() {
                    let new_policy = DuhcordPolicy::from_extension_list(&gce.proposal)?;
                    if new_policy.tier != current_policy.tier
                        || new_policy.guild_id != current_policy.guild_id
                        || new_policy.channel_id != current_policy.channel_id
                    {
                        return Err(PolicyError::UnauthorizedCommit(
                            "immutable policy scope (tier/guild/channel) changed",
                        ));
                    }
                    if new_policy.admin_keys.is_empty() {
                        return Err(PolicyError::UnauthorizedCommit(
                            "cannot remove the last cryptographic admin",
                        ));
                    }
                }
            }
        }

        Ok(proposals)
    }

    fn commit_options(
        &self,
        _new_roster: &Roster,
        _new_context: &GroupContext,
        proposals: &ProposalBundle,
    ) -> Result<CommitOptions, Self::Error> {
        // Force an UpdatePath on empty PCS commits, removals, or policy/admin changes.
        let path_required = proposals.length() == 0
            || !proposals.remove_proposals().is_empty()
            || !proposals.self_remove_proposals().is_empty()
            || !proposals.group_context_ext_proposals().is_empty();
        Ok(CommitOptions::new()
            .with_path_required(path_required)
            .with_ratchet_tree_extension(true)
            .with_single_welcome_message(true)
            .with_allow_external_commit(false))
    }

    fn encryption_options(
        &self,
        _current_roster: &Roster,
        _current_context: &GroupContext,
    ) -> Result<EncryptionOptions, Self::Error> {
        // Encrypt BOTH application messages AND control messages (`PrivateMessage`)
        // with step-function bucket padding (hides message lengths & sender leaf index).
        let mut opts = EncryptionOptions::default();
        opts.encrypt_control_messages = true;
        Ok(opts)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn credential_and_policy_roundtrip() {
        let sk = SigningKey::from_bytes(&[7u8; 32]);
        let pk = sk.verifying_key().to_bytes();
        let cred = DuhcordCredential::new(
            42,
            &pk,
            ClientKind::Duhcord,
            HostOs::MacOs,
            DUHCORD_MAC_FEATURES,
        );
        let enc = cred.encode();
        assert_eq!(DuhcordCredential::decode(&enc), Some(cred));

        let policy = DuhcordPolicy {
            tier: Tier::Channel,
            guild_id: 1001,
            channel_id: 2002,
            private_mode: PrivateModeLevel::Enforced,
            carrier: CarrierMode::DenseText,
            flags: DEFAULT_POLICY_FLAGS,
            pcs_msg_cadence: DEFAULT_PCS_MSG_CADENCE,
            pcs_day_cadence: DEFAULT_PCS_DAY_CADENCE,
            admin_keys: vec![AdminEntry {
                user_id: 42,
                ed25519_pk: pk,
            }],
        };
        let encoded = policy.encode();
        assert_eq!(DuhcordPolicy::decode(&encoded).expect("decode"), policy);

        let cp = ChannelCheckpoint::sign(vec![1, 2, 3, 4], 9, [0xAA; 32], 42, &sk, policy.clone())
            .expect("sign checkpoint");
        let cp_bytes = cp.encode();
        assert_eq!(
            ChannelCheckpoint::decode_and_verify(&cp_bytes).expect("verify"),
            cp
        );

        // Tamper epoch -> signature fails
        let mut bad = cp_bytes.clone();
        bad[10] ^= 0xFF;
        assert!(ChannelCheckpoint::decode_and_verify(&bad).is_err());
    }

    #[test]
    fn stretched_safety_numbers_format_and_order_invariance() {
        let pk_a = [1u8; 32];
        let pk_b = [2u8; 32];
        let code = device_key_code(12345, &pk_a);
        assert_eq!(code.split(' ').count(), 6);
        assert!(code
            .split(' ')
            .all(|g| g.len() == 5 && g.chars().all(|c| c.is_ascii_digit())));

        let sn1 = group_safety_number(
            b"gid",
            &[9u8; 32],
            &[
                (1, pk_a, ClientKind::Duhcord),
                (2, pk_b, ClientKind::Companion),
            ],
        );
        let sn2 = group_safety_number(
            b"gid",
            &[9u8; 32],
            &[
                (2, pk_b, ClientKind::Companion),
                (1, pk_a, ClientKind::Duhcord),
            ],
        );
        assert_eq!(sn1, sn2);
        assert_eq!(sn1.split(' ').count(), 12);
    }
}
