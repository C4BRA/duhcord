//! C-ABI FFI bridge exposing `duhcord-crypto-v4` to macOS Swift (`DuhcordCrypto.xpc`).
//!
//! Uses JSON-over-C-string RPC for all structured operations + stateless Reel v2 chunk crypto
//! so background upload/playback workers never contend with MLS session locking.

use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use duhcord_crypto_v4::{
    decode_carrier, is_v4_carrier, open_reel_chunk, padme_len, seal_reel_chunk, CarrierMode,
    ClientKind, DecodedCarrier, DuhcordEngine, HostOs, InnerKind, PrivateModeLevel, ReelChunkEntry,
    ReelCodec, ReelManifest, ReelSeekPoint, ReelTransport, Tier, UploadJournal,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    ffi::{c_char, CStr, CString},
    panic::{catch_unwind, AssertUnwindSafe},
    path::PathBuf,
    ptr,
    sync::Mutex,
};
use zeroize::{Zeroize, Zeroizing};

pub struct DuhcordCryptoHandle {
    engine: Mutex<DuhcordEngine>,
}

fn into_c_string(s: String) -> *mut c_char {
    match CString::new(s) {
        Ok(cs) => cs.into_raw(),
        Err(err) => {
            let mut bad = err.into_vec();
            bad.zeroize();
            CString::new(r#"{"ok":false,"error":"interior NUL in output"}"#)
                .unwrap()
                .into_raw()
        }
    }
}

fn ok_json<T: Serialize>(result: T) -> *mut c_char {
    let val = json!({ "ok": true, "result": result });
    into_c_string(val.to_string())
}

fn err_json(msg: impl ToString) -> *mut c_char {
    let val = json!({ "ok": false, "error": msg.to_string() });
    into_c_string(val.to_string())
}

/// Open or create an encrypted vault handle.
///
/// # Safety
/// - `master_key_32` must point to 32 readable bytes.
/// - `vault_path_utf8` may be NULL (in-memory) or a valid NUL-terminated UTF-8 path.
/// - `err_out` may be NULL or a valid writable pointer; if written, caller frees via `duhcord_crypto_free_string`.
#[no_mangle]
pub unsafe extern "C" fn duhcord_crypto_open(
    vault_path_utf8: *const c_char,
    master_key_32: *const u8,
    user_id: u64,
    client_kind: u8,
    host_os: u8,
    features: u16,
    err_out: *mut *mut c_char,
) -> *mut DuhcordCryptoHandle {
    if !err_out.is_null() {
        *err_out = ptr::null_mut();
    }
    let res = catch_unwind(AssertUnwindSafe(
        || -> Result<DuhcordCryptoHandle, String> {
            if master_key_32.is_null() {
                return Err("master_key_32 is NULL".into());
            }
            let key_slice = std::slice::from_raw_parts(master_key_32, 32);
            let mut key = Zeroizing::new([0u8; 32]);
            key.copy_from_slice(key_slice);

            let path = if vault_path_utf8.is_null() {
                None
            } else {
                let s = CStr::from_ptr(vault_path_utf8)
                    .to_str()
                    .map_err(|_| "invalid UTF-8 vault path".to_string())?;
                if s.is_empty() {
                    None
                } else {
                    Some(PathBuf::from(s))
                }
            };

            let client = ClientKind::from_u8(client_kind)
                .ok_or_else(|| format!("invalid client_kind {client_kind}"))?;
            let host = HostOs::from_u8(host_os);

            let engine = DuhcordEngine::open(path, *key, user_id, client, host, features)
                .map_err(|e| e.to_string())?;
            Ok(DuhcordCryptoHandle {
                engine: Mutex::new(engine),
            })
        },
    ));

    match res {
        Ok(Ok(handle)) => Box::into_raw(Box::new(handle)),
        Ok(Err(msg)) => {
            if !err_out.is_null() {
                *err_out = into_c_string(msg);
            }
            ptr::null_mut()
        }
        Err(_) => {
            if !err_out.is_null() {
                *err_out = into_c_string("panic inside duhcord_crypto_open".into());
            }
            ptr::null_mut()
        }
    }
}

/// Dispatch a JSON RPC command against an open `DuhcordCryptoHandle`.
///
/// # Safety
/// - `handle` must be a valid pointer returned by `duhcord_crypto_open`.
/// - `request_json_utf8` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn duhcord_crypto_call(
    handle: *mut DuhcordCryptoHandle,
    request_json_utf8: *const c_char,
) -> *mut c_char {
    if handle.is_null() || request_json_utf8.is_null() {
        return err_json("NULL handle or request");
    }
    let res = catch_unwind(AssertUnwindSafe(|| {
        let req_str = CStr::from_ptr(request_json_utf8)
            .to_str()
            .map_err(|_| "invalid UTF-8 request".to_string())?;
        let req: EngineRequest =
            serde_json::from_str(req_str).map_err(|e| format!("bad JSON request: {e}"))?;
        let h = &*handle;
        let mut engine = h
            .engine
            .lock()
            .map_err(|_| "engine mutex poisoned".to_string())?;
        dispatch_engine(&mut engine, req)
    }));

    match res {
        Ok(Ok(val)) => ok_json(val),
        Ok(Err(msg)) => err_json(msg),
        Err(_) => err_json("panic inside duhcord_crypto_call"),
    }
}

/// Stateless Reel v2 chunk crypto & carrier helper RPC (thread-safe, lock-free).
///
/// # Safety
/// - `request_json_utf8` must be a valid NUL-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn duhcord_crypto_reel_call(request_json_utf8: *const c_char) -> *mut c_char {
    if request_json_utf8.is_null() {
        return err_json("NULL request");
    }
    let res = catch_unwind(AssertUnwindSafe(|| {
        let req_str = CStr::from_ptr(request_json_utf8)
            .to_str()
            .map_err(|_| "invalid UTF-8 request".to_string())?;
        let req: ReelRequest =
            serde_json::from_str(req_str).map_err(|e| format!("bad JSON request: {e}"))?;
        dispatch_reel(req)
    }));

    match res {
        Ok(Ok(val)) => ok_json(val),
        Ok(Err(msg)) => err_json(msg),
        Err(_) => err_json("panic inside duhcord_crypto_reel_call"),
    }
}

/// Free a string previously returned by `duhcord_crypto_open`, `duhcord_crypto_call`, or `duhcord_crypto_reel_call`.
///
/// # Safety
/// - `ptr` must be NULL or a pointer previously returned by this library and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn duhcord_crypto_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let mut bytes = CString::from_raw(ptr).into_bytes_with_nul();
        bytes.zeroize();
    }
}

/// Close and zeroize an open `DuhcordCryptoHandle`.
///
/// # Safety
/// - `handle` must be NULL or a valid pointer returned by `duhcord_crypto_open` and not yet closed.
#[no_mangle]
pub unsafe extern "C" fn duhcord_crypto_close(handle: *mut DuhcordCryptoHandle) {
    if !handle.is_null() {
        drop(Box::from_raw(handle));
    }
}

// ---------------------------------------------------------------------------
// JSON RPC Schemas
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum EngineRequest {
    IdentityInfo,
    CreateKeyPackage {
        carrier: u8,
    },
    CreateDmGroup {
        channel_id: u64,
        peer_user_id: u64,
        peer_key_package_b64: String,
        carrier: u8,
    },
    CreateManagedGroup {
        tier: u8,
        channel_id: u64,
        guild_id: u64,
        is_role_restricted: bool,
        private_mode: u8,
        carrier: u8,
        flags: u16,
    },
    CreateGuildRoot {
        guild_id: u64,
        anchor_channel_id: u64,
        guild_owner_id: u64,
        carrier: u8,
        flags: u16,
    },
    AdmitMembers {
        channel_id: u64,
        key_packages_b64: Vec<String>,
    },
    RemoveMember {
        channel_id: u64,
        target_user_id: u64,
        target_device_id_hex: Option<String>,
    },
    UpdatePolicy {
        channel_id: u64,
        private_mode: Option<u8>,
        carrier: Option<u8>,
        flags: Option<u16>,
        #[serde(default)]
        promote_admin_user_ids: Vec<u64>,
        #[serde(default)]
        demote_admin_user_ids: Vec<u64>,
    },
    SelfPcsUpdate {
        channel_id: u64,
    },
    JoinFromWelcome {
        channel_id: u64,
        welcome_b64: String,
        expected_tier: Option<u8>,
        expected_guild_id: Option<u64>,
        expected_founder_user_id: Option<u64>,
        #[serde(default)]
        is_role_restricted: bool,
    },
    EncryptMessage {
        channel_id: u64,
        guild_id: Option<u64>,
        #[serde(default)]
        thread_id: u64,
        #[serde(default)]
        is_role_restricted: bool,
        kind: u8,
        body_b64: String,
        #[serde(default)]
        has_quoted_reply: bool,
    },
    RecordSentMessage {
        channel_id: u64,
        #[serde(default)]
        thread_id: u64,
        message_id: u64,
        kind: u8,
        body_b64: String,
    },
    ProcessIncoming {
        channel_id: u64,
        guild_id: Option<u64>,
        #[serde(default)]
        thread_id: u64,
        message_id: u64,
        author_user_id: u64,
        posted_at_unix: Option<u64>,
        content: String,
        attachment_b64: Option<String>,
        expected_founder_user_id: Option<u64>,
        #[serde(default)]
        is_role_restricted: bool,
    },
    GroupSummary {
        channel_id: u64,
        guild_id: Option<u64>,
        #[serde(default)]
        is_role_restricted: bool,
    },
    AuditDiscordAdmins {
        channel_id: u64,
        discord_admin_user_ids: Vec<u64>,
    },
    CreateSyncRequest {
        channel_id: u64,
    },
    CachedMessages {
        channel_id: u64,
        thread_id: Option<u64>,
    },
    DeleteCachedMessages {
        channel_id: u64,
        message_ids: Vec<u64>,
    },
    TrackedPrivateScopes,
    UpsertUploadJournal {
        journal: UploadJournal,
    },
    ListUploadJournals,
    RemoveUploadJournal {
        reel_id_hex: String,
    },
    RecordChunkUrls {
        message_id: u64,
        entries: Vec<(u64, String)>,
    },
    GetChunkUrl {
        message_id: u64,
        attachment_id: u64,
    },
}

fn dispatch_engine(engine: &mut DuhcordEngine, req: EngineRequest) -> Result<Value, String> {
    match req {
        EngineRequest::IdentityInfo => {
            serde_json::to_value(engine.identity_info()).map_err(|e| e.to_string())
        }
        EngineRequest::CreateKeyPackage { carrier } => {
            let mode = CarrierMode::from_u8(carrier).ok_or("invalid carrier mode")?;
            let out = engine.create_key_package(mode).map_err(|e| e.to_string())?;
            Ok(encoded_carrier_json(&out))
        }
        EngineRequest::CreateDmGroup {
            channel_id,
            peer_user_id,
            peer_key_package_b64,
            carrier,
        } => {
            let kp = B64
                .decode(peer_key_package_b64)
                .map_err(|e| e.to_string())?;
            let mode = CarrierMode::from_u8(carrier).ok_or("invalid carrier mode")?;
            let out = engine
                .create_dm_group(channel_id, peer_user_id, &kp, mode)
                .map_err(|e| e.to_string())?;
            Ok(mutation_json(&out))
        }
        EngineRequest::CreateManagedGroup {
            tier,
            channel_id,
            guild_id,
            is_role_restricted,
            private_mode,
            carrier,
            flags,
        } => {
            let t = Tier::from_u8(tier).ok_or("invalid tier")?;
            let pm = PrivateModeLevel::from_u8(private_mode).ok_or("invalid private_mode")?;
            let mode = CarrierMode::from_u8(carrier).ok_or("invalid carrier")?;
            let (cp, sn) = engine
                .create_managed_group(t, channel_id, guild_id, is_role_restricted, pm, mode, flags)
                .map_err(|e| e.to_string())?;
            Ok(json!({
                "checkpoint": encoded_carrier_json(&cp),
                "safety_number": sn,
            }))
        }
        EngineRequest::CreateGuildRoot {
            guild_id,
            anchor_channel_id,
            guild_owner_id,
            carrier,
            flags,
        } => {
            let mode = CarrierMode::from_u8(carrier).ok_or("invalid carrier")?;
            let (cp, sn) = engine
                .create_guild_root(guild_id, anchor_channel_id, guild_owner_id, mode, flags)
                .map_err(|e| e.to_string())?;
            Ok(json!({
                "checkpoint": encoded_carrier_json(&cp),
                "safety_number": sn,
            }))
        }
        EngineRequest::AdmitMembers {
            channel_id,
            key_packages_b64,
        } => {
            let mut kps = Vec::with_capacity(key_packages_b64.len());
            for b64 in key_packages_b64 {
                kps.push(B64.decode(b64).map_err(|e| e.to_string())?);
            }
            let out = engine
                .admit_members(channel_id, &kps)
                .map_err(|e| e.to_string())?;
            Ok(mutation_json(&out))
        }
        EngineRequest::RemoveMember {
            channel_id,
            target_user_id,
            target_device_id_hex,
        } => {
            let out = engine
                .remove_member(channel_id, target_user_id, target_device_id_hex.as_deref())
                .map_err(|e| e.to_string())?;
            Ok(mutation_json(&out))
        }
        EngineRequest::UpdatePolicy {
            channel_id,
            private_mode,
            carrier,
            flags,
            promote_admin_user_ids,
            demote_admin_user_ids,
        } => {
            let pm = match private_mode {
                Some(v) => Some(PrivateModeLevel::from_u8(v).ok_or("invalid private_mode")?),
                None => None,
            };
            let mode = match carrier {
                Some(v) => Some(CarrierMode::from_u8(v).ok_or("invalid carrier")?),
                None => None,
            };
            let out = engine
                .update_policy(
                    channel_id,
                    pm,
                    mode,
                    flags,
                    &promote_admin_user_ids,
                    &demote_admin_user_ids,
                )
                .map_err(|e| e.to_string())?;
            Ok(mutation_json(&out))
        }
        EngineRequest::SelfPcsUpdate { channel_id } => {
            let commit = engine
                .self_pcs_update(channel_id)
                .map_err(|e| e.to_string())?;
            Ok(encoded_carrier_json(&commit))
        }
        EngineRequest::JoinFromWelcome {
            channel_id,
            welcome_b64,
            expected_tier,
            expected_guild_id,
            expected_founder_user_id,
            is_role_restricted,
        } => {
            let w = B64.decode(welcome_b64).map_err(|e| e.to_string())?;
            let exp_t = match expected_tier {
                Some(v) => Some(Tier::from_u8(v).ok_or("invalid tier")?),
                None => None,
            };
            let (tier, epoch, sn) = engine
                .join_from_welcome(
                    channel_id,
                    &w,
                    exp_t,
                    expected_guild_id,
                    expected_founder_user_id,
                    is_role_restricted,
                )
                .map_err(|e| e.to_string())?;
            Ok(json!({
                "tier": tier as u8,
                "epoch": epoch,
                "safety_number": sn,
            }))
        }
        EngineRequest::EncryptMessage {
            channel_id,
            guild_id,
            thread_id,
            is_role_restricted,
            kind,
            body_b64,
            has_quoted_reply,
        } => {
            let k = InnerKind::from_u8(kind).ok_or("invalid inner kind")?;
            let body = B64.decode(body_b64).map_err(|e| e.to_string())?;
            let out = engine
                .encrypt_message(
                    channel_id,
                    guild_id,
                    thread_id,
                    is_role_restricted,
                    k,
                    &body,
                    has_quoted_reply,
                )
                .map_err(|e| e.to_string())?;
            Ok(json!({
                "carrier": encoded_carrier_json(&out.carrier),
                "pcs_update_commit": out.pcs_update_commit.as_ref().map(encoded_carrier_json),
            }))
        }
        EngineRequest::RecordSentMessage {
            channel_id,
            thread_id,
            message_id,
            kind,
            body_b64,
        } => {
            let k = InnerKind::from_u8(kind).ok_or("invalid inner kind")?;
            let body = B64.decode(body_b64).map_err(|e| e.to_string())?;
            engine
                .record_sent_message(channel_id, thread_id, message_id, k, body)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "recorded": true }))
        }
        EngineRequest::ProcessIncoming {
            channel_id,
            guild_id,
            thread_id,
            message_id,
            author_user_id,
            posted_at_unix,
            content,
            attachment_b64,
            expected_founder_user_id,
            is_role_restricted,
        } => {
            let att = match attachment_b64 {
                Some(b) => Some(B64.decode(b).map_err(|e| e.to_string())?),
                None => None,
            };
            let ev = engine
                .process_incoming(
                    channel_id,
                    guild_id,
                    thread_id,
                    message_id,
                    author_user_id,
                    posted_at_unix,
                    &content,
                    att.as_deref(),
                    expected_founder_user_id,
                    is_role_restricted,
                )
                .map_err(|e| e.to_string())?;
            serde_json::to_value(ev).map_err(|e| e.to_string())
        }
        EngineRequest::GroupSummary {
            channel_id,
            guild_id,
            is_role_restricted,
        } => {
            let summary = engine
                .group_summary(channel_id, guild_id, is_role_restricted)
                .map_err(|e| e.to_string())?;
            serde_json::to_value(summary).map_err(|e| e.to_string())
        }
        EngineRequest::AuditDiscordAdmins {
            channel_id,
            discord_admin_user_ids,
        } => {
            let res = engine
                .audit_discord_admins(channel_id, &discord_admin_user_ids)
                .map_err(|e| e.to_string())?;
            serde_json::to_value(res).map_err(|e| e.to_string())
        }
        EngineRequest::CreateSyncRequest { channel_id } => {
            let out = engine
                .create_sync_request(channel_id)
                .map_err(|e| e.to_string())?;
            Ok(encoded_carrier_json(&out))
        }
        EngineRequest::CachedMessages {
            channel_id,
            thread_id,
        } => {
            let msgs = engine.cached_messages(channel_id, thread_id);
            serde_json::to_value(msgs).map_err(|e| e.to_string())
        }
        EngineRequest::DeleteCachedMessages {
            channel_id,
            message_ids,
        } => {
            engine
                .delete_cached_messages(channel_id, &message_ids)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "deleted": true }))
        }
        EngineRequest::TrackedPrivateScopes => {
            let (channels, guilds) = engine.tracked_private_scopes();
            Ok(json!({ "channels": channels, "guilds": guilds }))
        }
        EngineRequest::UpsertUploadJournal { journal } => {
            engine
                .upsert_upload_journal(journal)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "saved": true }))
        }
        EngineRequest::ListUploadJournals => {
            serde_json::to_value(engine.list_upload_journals()).map_err(|e| e.to_string())
        }
        EngineRequest::RemoveUploadJournal { reel_id_hex } => {
            engine
                .remove_upload_journal(&reel_id_hex)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "removed": true }))
        }
        EngineRequest::RecordChunkUrls {
            message_id,
            entries,
        } => {
            engine
                .record_chunk_urls(message_id, &entries)
                .map_err(|e| e.to_string())?;
            Ok(json!({ "recorded": true }))
        }
        EngineRequest::GetChunkUrl {
            message_id,
            attachment_id,
        } => Ok(json!({ "url": engine.get_chunk_url(message_id, attachment_id) })),
    }
}

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum ReelRequest {
    SealChunk {
        master_file_key_b64: String,
        reel_id_b64: String,
        channel_id: u64,
        chunk_index: u32,
        chunk_count: u32,
        total_bytes: u64,
        plaintext_b64: String,
    },
    OpenChunk {
        master_file_key_b64: String,
        reel_id_b64: String,
        channel_id: u64,
        chunk_index: u32,
        chunk_count: u32,
        total_bytes: u64,
        expected_plain_len: u32,
        expected_sha256_b64: String,
        sealed_b64: String,
    },
    EncodeManifest {
        codec: u8,
        reel_id_b64: String,
        master_file_key_b64: String,
        width: u16,
        height: u16,
        duration_ms: u32,
        total_bytes: u64,
        poster_jpeg_b64: String,
        chunks: Vec<ReelChunkEntryDto>,
        seek_table: Vec<ReelSeekPoint>,
        caption: String,
    },
    DecodeManifest {
        manifest_b64: String,
    },
    PadmeLen {
        plain_len: usize,
    },
    IsV4Carrier {
        content: String,
    },
    PeekCarrier {
        content: String,
    },
}

#[derive(Serialize, Deserialize)]
struct ReelChunkEntryDto {
    message_id: u64,
    attachment_id: u64,
    plain_len: u32,
    sealed_len: u32,
    sha256_b64: String,
}

fn dispatch_reel(req: ReelRequest) -> Result<Value, String> {
    match req {
        ReelRequest::SealChunk {
            mut master_file_key_b64,
            reel_id_b64,
            channel_id,
            chunk_index,
            chunk_count,
            total_bytes,
            mut plaintext_b64,
        } => {
            let key_vec = Zeroizing::new(
                B64.decode(&master_file_key_b64)
                    .map_err(|e| e.to_string())?,
            );
            master_file_key_b64.zeroize();
            let key: Zeroizing<[u8; 32]> = Zeroizing::new(
                key_vec
                    .as_slice()
                    .try_into()
                    .map_err(|_| "master_file_key must be 32 bytes")?,
            );
            let reel_id: [u8; 16] = B64
                .decode(reel_id_b64)
                .map_err(|e| e.to_string())?
                .try_into()
                .map_err(|_| "reel_id must be 16 bytes")?;
            let plain = Zeroizing::new(B64.decode(&plaintext_b64).map_err(|e| e.to_string())?);
            plaintext_b64.zeroize();
            let (sealed, sha256) = seal_reel_chunk(
                &key,
                &reel_id,
                channel_id,
                chunk_index,
                chunk_count,
                total_bytes,
                &plain,
            )
            .map_err(|e| e.to_string())?;
            Ok(json!({
                "sealed_b64": B64.encode(sealed),
                "sha256_b64": B64.encode(sha256),
            }))
        }
        ReelRequest::OpenChunk {
            mut master_file_key_b64,
            reel_id_b64,
            channel_id,
            chunk_index,
            chunk_count,
            total_bytes,
            expected_plain_len,
            expected_sha256_b64,
            sealed_b64,
        } => {
            let key_vec = Zeroizing::new(
                B64.decode(&master_file_key_b64)
                    .map_err(|e| e.to_string())?,
            );
            master_file_key_b64.zeroize();
            let key: Zeroizing<[u8; 32]> = Zeroizing::new(
                key_vec
                    .as_slice()
                    .try_into()
                    .map_err(|_| "master_file_key must be 32 bytes")?,
            );
            let reel_id: [u8; 16] = B64
                .decode(reel_id_b64)
                .map_err(|e| e.to_string())?
                .try_into()
                .map_err(|_| "reel_id must be 16 bytes")?;
            let expected_sha256: [u8; 32] = B64
                .decode(expected_sha256_b64)
                .map_err(|e| e.to_string())?
                .try_into()
                .map_err(|_| "expected_sha256 must be 32 bytes")?;
            let sealed = B64.decode(sealed_b64).map_err(|e| e.to_string())?;
            let plain = open_reel_chunk(
                &key,
                &reel_id,
                channel_id,
                chunk_index,
                chunk_count,
                total_bytes,
                expected_plain_len,
                &expected_sha256,
                &sealed,
            )
            .map_err(|e| e.to_string())?;
            Ok(json!({
                "plaintext_b64": B64.encode(plain.as_slice()),
            }))
        }
        ReelRequest::EncodeManifest {
            codec,
            reel_id_b64,
            mut master_file_key_b64,
            width,
            height,
            duration_ms,
            total_bytes,
            poster_jpeg_b64,
            chunks,
            seek_table,
            caption,
        } => {
            let c = ReelCodec::from_u8(codec).ok_or("invalid codec")?;
            let reel_id: [u8; 16] = B64
                .decode(reel_id_b64)
                .map_err(|e| e.to_string())?
                .try_into()
                .map_err(|_| "reel_id must be 16 bytes")?;
            let key_vec = Zeroizing::new(
                B64.decode(&master_file_key_b64)
                    .map_err(|e| e.to_string())?,
            );
            master_file_key_b64.zeroize();
            let master_file_key: Zeroizing<[u8; 32]> = Zeroizing::new(
                key_vec
                    .as_slice()
                    .try_into()
                    .map_err(|_| "master_file_key must be 32 bytes")?,
            );
            let poster_jpeg = B64.decode(poster_jpeg_b64).map_err(|e| e.to_string())?;
            let mut entries = Vec::with_capacity(chunks.len());
            for ch in chunks {
                let sha256: [u8; 32] = B64
                    .decode(ch.sha256_b64)
                    .map_err(|e| e.to_string())?
                    .try_into()
                    .map_err(|_| "chunk sha256 must be 32 bytes")?;
                entries.push(ReelChunkEntry {
                    message_id: ch.message_id,
                    attachment_id: ch.attachment_id,
                    plain_len: ch.plain_len,
                    sealed_len: ch.sealed_len,
                    sha256,
                });
            }
            let manifest = ReelManifest {
                transport: ReelTransport::Discord,
                codec: c,
                reel_id,
                master_file_key: *master_file_key,
                width,
                height,
                duration_ms,
                total_bytes,
                poster_jpeg,
                chunks: entries,
                seek_table,
                caption,
            };
            let bytes = Zeroizing::new(manifest.encode().map_err(|e| e.to_string())?);
            Ok(json!({ "manifest_b64": B64.encode(bytes.as_slice()) }))
        }
        ReelRequest::DecodeManifest { mut manifest_b64 } => {
            let bytes = Zeroizing::new(B64.decode(&manifest_b64).map_err(|e| e.to_string())?);
            manifest_b64.zeroize();
            let m = ReelManifest::decode(&bytes).map_err(|e| e.to_string())?;
            let chunks: Vec<ReelChunkEntryDto> = m
                .chunks
                .iter()
                .map(|c| ReelChunkEntryDto {
                    message_id: c.message_id,
                    attachment_id: c.attachment_id,
                    plain_len: c.plain_len,
                    sealed_len: c.sealed_len,
                    sha256_b64: B64.encode(c.sha256),
                })
                .collect();
            Ok(json!({
                "transport": m.transport as u8,
                "codec": m.codec as u8,
                "reel_id_b64": B64.encode(m.reel_id),
                "master_file_key_b64": B64.encode(m.master_file_key),
                "width": m.width,
                "height": m.height,
                "duration_ms": m.duration_ms,
                "total_bytes": m.total_bytes,
                "poster_jpeg_b64": B64.encode(&m.poster_jpeg),
                "chunks": chunks,
                "seek_table": m.seek_table,
                "caption": m.caption,
            }))
        }
        ReelRequest::PadmeLen { plain_len } => Ok(json!({ "padded_len": padme_len(plain_len) })),
        ReelRequest::IsV4Carrier { content } => Ok(json!({ "is_v4": is_v4_carrier(&content) })),
        ReelRequest::PeekCarrier { content } => match decode_carrier(&content, None) {
            None => Ok(json!({ "state": "not_v4" })),
            Some(DecodedCarrier::NeedsAttachment { expected_sha256 }) => Ok(json!({
                "state": "needs_attachment",
                "expected_sha256_b64": B64.encode(expected_sha256),
            })),
            Some(DecodedCarrier::Frame { kind, payload }) => Ok(json!({
                "state": "frame",
                "frame_kind": kind as u8,
                "payload_b64": B64.encode(payload),
            })),
        },
    }
}

fn encoded_carrier_json(c: &duhcord_crypto_v4::EncodedCarrier) -> Value {
    json!({
        "content": c.content,
        "attachment_b64": c.attachment.as_ref().map(|b| B64.encode(b)),
    })
}

fn mutation_json(m: &duhcord_crypto_v4::GroupMutationOutput) -> Value {
    json!({
        "commit": encoded_carrier_json(&m.commit),
        "welcome": m.welcome.as_ref().map(encoded_carrier_json),
        "checkpoint": m.checkpoint.as_ref().map(encoded_carrier_json),
        "new_epoch": m.new_epoch,
        "safety_number": m.safety_number,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ffi_open_call_and_reel_roundtrip() {
        unsafe {
            let key = [0x42u8; 32];
            let mut err: *mut c_char = ptr::null_mut();
            let handle = duhcord_crypto_open(
                ptr::null(),
                key.as_ptr(),
                123456,
                0,
                0,
                duhcord_crypto_v4::DUHCORD_MAC_FEATURES,
                &mut err,
            );
            assert!(!handle.is_null());
            assert!(err.is_null());

            let req = CString::new(r#"{"op":"identity_info"}"#).unwrap();
            let resp_ptr = duhcord_crypto_call(handle, req.as_ptr());
            let resp_str = CStr::from_ptr(resp_ptr).to_str().unwrap().to_string();
            duhcord_crypto_free_string(resp_ptr);
            let parsed: Value = serde_json::from_str(&resp_str).unwrap();
            assert_eq!(parsed["ok"], true);
            assert_eq!(parsed["result"]["user_id"], 123456);

            let reel_req = CString::new(r#"{"op":"padme_len","plain_len":1000}"#).unwrap();
            let reel_resp_ptr = duhcord_crypto_reel_call(reel_req.as_ptr());
            let reel_resp: Value =
                serde_json::from_str(CStr::from_ptr(reel_resp_ptr).to_str().unwrap()).unwrap();
            duhcord_crypto_free_string(reel_resp_ptr);
            assert_eq!(reel_resp["ok"], true);
            assert_eq!(reel_resp["result"]["padded_len"], 1024);

            duhcord_crypto_close(handle);
        }
    }
}
