#![forbid(unsafe_code)]

//! Duhcord Protocol v4 — Unified MLS + Hybrid Post-Quantum Crypto Core
//! Shared by macOS `DuhcordCrypto.xpc` (via C-ABI FFI) and Duhcord Private Companion (native Rust).

pub mod carrier;
pub mod policy;
pub mod reel;
pub mod session;
pub mod vault;

pub use carrier::{
    decode_carrier, encode_carrier, is_v4_carrier, CarrierMode, DecodedCarrier, EncodedCarrier,
    FrameKind, InnerEnvelope, InnerKind, PREFIX_ASCII85, PREFIX_ATTACHMENT, PREFIX_DENSE_TEXT,
};
pub use policy::{
    compute_device_id, device_key_code, group_safety_number, AdminEntry, ChannelCheckpoint,
    ClientKind, DuhcordCredential, DuhcordPolicy, HostOs, PrivateModeLevel, SyncRequest, Tier,
    COMPANION_FEATURES, DEFAULT_POLICY_FLAGS, DUHCORD_MAC_FEATURES, FEATURE_OPEN_FILES,
    FEATURE_OPEN_IMAGES, FEATURE_OPEN_VIDEO_H264, FEATURE_OPEN_VIDEO_HEVC, FEATURE_SEND_MEDIA,
    FEATURE_TEXT, POLICY_FLAG_ALLOW_COMPANION, POLICY_FLAG_ALLOW_IMAGES, POLICY_FLAG_ALLOW_VIDEO,
    POLICY_FLAG_PREFER_HEVC,
};
pub use reel::{
    open_reel_chunk, padme_len, seal_reel_chunk, ReelChunkEntry, ReelCodec, ReelError,
    ReelManifest, ReelSeekPoint, ReelTransport, SingleFileRef,
};
pub use session::{
    decode_key_package_carrier, AdminAuditResult, DuhcordEngine, EngineError, GroupMutationOutput,
    GroupSummary, IdentityInfo, IncomingEvent, MemberSummary, OutgoingMessageOutput,
};
pub use vault::{StoredMessage, UploadJournal};

#[cfg(test)]
mod tests {
    use super::*;
    use crate::carrier::{CarrierMode, InnerKind};

    fn new_engine(uid: u64, client: ClientKind) -> DuhcordEngine {
        DuhcordEngine::open(
            None,
            [uid as u8; 32],
            uid,
            client,
            HostOs::MacOs,
            DUHCORD_MAC_FEATURES,
        )
        .expect("open engine")
    }

    #[test]
    fn tier1_dm_pq_mls_roundtrip_and_strict_forward_secrecy() {
        let mut alice = new_engine(1001, ClientKind::Duhcord);
        let mut bob = new_engine(1002, ClientKind::Companion);
        let mut eve = new_engine(1003, ClientKind::Duhcord);

        let bob_kp = bob
            .create_key_package(CarrierMode::DenseText)
            .expect("bob kp");
        assert!(bob_kp.content.starts_with(PREFIX_DENSE_TEXT));
        assert!(!bob_kp.content.contains("C4BRA/duhcord")); // zero self-identifying banner!
        let bob_kp_bytes =
            decode_key_package_carrier(&bob_kp.content, bob_kp.attachment.as_deref()).unwrap();

        let dm_id = 50001;
        let init = alice
            .create_dm_group(dm_id, 1002, &bob_kp_bytes, CarrierMode::DenseText)
            .expect("create dm");
        let welcome = init.welcome.as_ref().expect("welcome");

        // Bob joins via Welcome
        let ev = bob
            .process_incoming(
                dm_id,
                None,
                0,
                9001,
                1001,
                None,
                &welcome.content,
                welcome.attachment.as_deref(),
                None,
                false,
            )
            .expect("bob join");
        match ev {
            IncomingEvent::WelcomeJoined {
                tier,
                epoch,
                safety_number,
                ..
            } => {
                assert_eq!(tier, Tier::Dm);
                assert_eq!(epoch, 1);
                assert_eq!(safety_number, init.safety_number);
            }
            other => panic!("expected WelcomeJoined, got {other:?}"),
        }

        // Alice encrypts message -> Bob decrypts
        let msg = alice
            .encrypt_message(
                dm_id,
                None,
                0,
                false,
                InnerKind::Text,
                b"hello pq world!",
                false,
            )
            .expect("alice encrypt");
        let dec = bob
            .process_incoming(
                dm_id,
                None,
                0,
                9002,
                1001,
                None,
                &msg.carrier.content,
                msg.carrier.attachment.as_deref(),
                None,
                false,
            )
            .expect("bob decrypt");
        match dec {
            IncomingEvent::Decrypted(m) => {
                assert_eq!(m.body, b"hello pq world!");
                assert_eq!(m.sender_user_id, 1001);
                assert!(m.warnings.is_empty());
            }
            other => panic!("expected Decrypted, got {other:?}"),
        }

        // STRICT FORWARD SECRECY TEST:
        // Replaying the exact same ciphertext under a fresh message_id (bypassing local decrypted cache)
        // MUST FAIL because MLS Secret Tree already deleted the single-use key!
        let replay = bob
            .process_incoming(
                dm_id,
                None,
                0,
                9999, // different Discord message ID -> bypasses local vault cache
                1001,
                None,
                &msg.carrier.content,
                msg.carrier.attachment.as_deref(),
                None,
                false,
            )
            .expect("replay call");
        assert!(
            matches!(replay, IncomingEvent::DecryptFailed { .. }),
            "Strict FS violated: replayed ciphertext decrypted again: {replay:?}"
        );

        // Tier 1 MUST REJECT adding a 3rd Discord user!
        let eve_kp = eve.create_key_package(CarrierMode::DenseText).unwrap();
        let eve_kp_bytes =
            decode_key_package_carrier(&eve_kp.content, eve_kp.attachment.as_deref()).unwrap();
        assert!(
            alice.admit_members(dm_id, &[eve_kp_bytes]).is_err(),
            "Tier 1 DM must never allow a 3rd user"
        );
    }

    #[test]
    fn tier2_group_dm_multi_member_admit_and_remove() {
        let mut owner = new_engine(1501, ClientKind::Duhcord);
        let mut bob = new_engine(1502, ClientKind::Companion);
        let mut carol = new_engine(1503, ClientKind::Duhcord);

        let gdm_id = 60001;
        let (_cp, _) = owner
            .create_managed_group(
                Tier::GroupDm,
                gdm_id,
                0,
                false,
                PrivateModeLevel::Enforced,
                CarrierMode::DenseText,
                DEFAULT_POLICY_FLAGS,
            )
            .expect("create group dm");

        let bob_kp = decode_key_package_carrier(
            &bob.create_key_package(CarrierMode::DenseText)
                .unwrap()
                .content,
            None,
        )
        .unwrap();
        let carol_kp = decode_key_package_carrier(
            &carol
                .create_key_package(CarrierMode::DenseText)
                .unwrap()
                .content,
            None,
        )
        .unwrap();

        let admit = owner
            .admit_members(gdm_id, &[bob_kp, carol_kp])
            .expect("admit group dm members");
        let w = admit.welcome.as_ref().unwrap();
        for u in [&mut bob, &mut carol] {
            let ev = u
                .process_incoming(
                    gdm_id,
                    None,
                    0,
                    500,
                    1501,
                    None,
                    &w.content,
                    w.attachment.as_deref(),
                    Some(1501),
                    false,
                )
                .unwrap();
            assert!(matches!(
                ev,
                IncomingEvent::WelcomeJoined {
                    tier: Tier::GroupDm,
                    ..
                }
            ));
        }

        // Bob sends to Group DM -> Owner and Carol both decrypt
        let msg = bob
            .encrypt_message(
                gdm_id,
                None,
                0,
                false,
                InnerKind::Text,
                b"group dm hello",
                false,
            )
            .unwrap();
        for u in [&mut owner, &mut carol] {
            let ev = u
                .process_incoming(
                    gdm_id,
                    None,
                    0,
                    501,
                    1502,
                    None,
                    &msg.carrier.content,
                    msg.carrier.attachment.as_deref(),
                    None,
                    false,
                )
                .unwrap();
            assert!(matches!(ev, IncomingEvent::Decrypted(m) if m.body == b"group dm hello"));
        }

        // Owner removes Bob -> Carol applies commit -> Bob cannot decrypt next message
        let rem = owner.remove_member(gdm_id, 1502, None).unwrap();
        carol
            .process_incoming(
                gdm_id,
                None,
                0,
                502,
                1501,
                None,
                &rem.commit.content,
                rem.commit.attachment.as_deref(),
                None,
                false,
            )
            .unwrap();
        let secret = carol
            .encrypt_message(gdm_id, None, 0, false, InnerKind::Text, b"bob left", false)
            .unwrap();
        assert!(matches!(
            owner
                .process_incoming(
                    gdm_id,
                    None,
                    0,
                    503,
                    1503,
                    None,
                    &secret.carrier.content,
                    secret.carrier.attachment.as_deref(),
                    None,
                    false
                )
                .unwrap(),
            IncomingEvent::Decrypted(m) if m.body == b"bob left"
        ));
        assert!(matches!(
            bob.process_incoming(
                gdm_id,
                None,
                0,
                503,
                1503,
                None,
                &secret.carrier.content,
                secret.carrier.attachment.as_deref(),
                None,
                false
            )
            .unwrap(),
            IncomingEvent::DecryptFailed { .. }
        ));
    }

    #[test]
    fn tier3_channel_admin_governance_blocks_spoofed_discord_admin_and_supports_threads() {
        let mut admin = new_engine(2001, ClientKind::Duhcord);
        let mut member = new_engine(2002, ClientKind::Duhcord);
        let mut rogue = new_engine(2003, ClientKind::Duhcord);

        let guild_id = 777;
        let ch_id = 888;
        let thread_id = 888999;

        // Admin creates Tier 3 channel with Ascii85 AutoMod-safe carrier
        let (cp_carrier, _) = admin
            .create_managed_group(
                Tier::Channel,
                ch_id,
                guild_id,
                false,
                PrivateModeLevel::Enforced,
                CarrierMode::Ascii85,
                DEFAULT_POLICY_FLAGS,
            )
            .expect("create channel");
        assert!(cp_carrier.content.starts_with(PREFIX_ASCII85));

        // Member verifies pinned checkpoint
        let cp_ev = member
            .process_incoming(
                ch_id,
                Some(guild_id),
                0,
                100,
                2001,
                None,
                &cp_carrier.content,
                cp_carrier.attachment.as_deref(),
                Some(2001),
                false,
            )
            .expect("verify cp");
        assert!(matches!(cp_ev, IncomingEvent::CheckpointVerified { .. }));

        // Member posts KeyPackage; Admin admits Member
        let mem_kp = member.create_key_package(CarrierMode::Ascii85).unwrap();
        let mem_kp_bytes =
            decode_key_package_carrier(&mem_kp.content, mem_kp.attachment.as_deref()).unwrap();
        let admit = admin
            .admit_members(ch_id, &[mem_kp_bytes])
            .expect("admit member");
        let w = admit.welcome.as_ref().unwrap();
        let joined = member
            .process_incoming(
                ch_id,
                Some(guild_id),
                0,
                101,
                2001,
                None,
                &w.content,
                w.attachment.as_deref(),
                Some(2001),
                false,
            )
            .expect("member join");
        assert!(matches!(joined, IncomingEvent::WelcomeJoined { .. }));

        // SPOOFED DISCORD ADMIN ATTACK:
        // Suppose Discord secretly gives `member` the Discord Administrator bit and `member` tries
        // to add `rogue` or change policy -> DuhcordMlsRules MUST REJECT cryptographically!
        let rogue_kp = rogue.create_key_package(CarrierMode::Ascii85).unwrap();
        let rogue_kp_bytes =
            decode_key_package_carrier(&rogue_kp.content, rogue_kp.attachment.as_deref()).unwrap();
        assert!(
            member.admit_members(ch_id, &[rogue_kp_bytes]).is_err(),
            "non-admin member MUST NOT be able to admit rogue user"
        );
        assert!(
            member
                .update_policy(ch_id, Some(PrivateModeLevel::Off), None, None, &[], &[])
                .is_err(),
            "non-admin member MUST NOT be able to downgrade policy"
        );

        // Admin audit flags Discord-injected rogue admin
        let audit = admin
            .audit_discord_admins(ch_id, &[2001, 2002])
            .expect("audit");
        assert_eq!(audit.rogue_discord_admins, vec![2002]);
        assert!(audit.demoted_crypto_admins.is_empty());

        // Non-admin CAN still perform lazy PCS self-Update!
        let pcs = member
            .self_pcs_update(ch_id)
            .expect("member PCS self-update");
        let pcs_ev = admin
            .process_incoming(
                ch_id,
                Some(guild_id),
                0,
                102,
                2002,
                None,
                &pcs.content,
                pcs.attachment.as_deref(),
                None,
                false,
            )
            .expect("admin accepts member PCS update");
        assert!(matches!(
            pcs_ev,
            IncomingEvent::CommitApplied { new_epoch: 2, .. }
        ));

        // Child Thread inherits parent channel MLS group with thread_id bound!
        let t_msg = member
            .encrypt_message(
                ch_id,
                Some(guild_id),
                thread_id,
                false,
                InnerKind::Text,
                b"secret thread reply",
                false,
            )
            .expect("thread encrypt");
        let t_dec = admin
            .process_incoming(
                ch_id,
                Some(guild_id),
                thread_id,
                103,
                2002,
                None,
                &t_msg.carrier.content,
                t_msg.carrier.attachment.as_deref(),
                None,
                false,
            )
            .expect("thread decrypt");
        match t_dec {
            IncomingEvent::Decrypted(m) => {
                assert_eq!(m.body, b"secret thread reply");
                assert_eq!(m.thread_id, thread_id);
                assert!(m.warnings.is_empty());
            }
            other => panic!("expected Decrypted, got {other:?}"),
        }

        // Admin removes member -> rotates keys immediately; member CANNOT decrypt subsequent message!
        let rem = admin
            .remove_member(ch_id, 2002, None)
            .expect("remove member");
        assert_eq!(rem.new_epoch, 3);
        let after_rem = admin
            .encrypt_message(
                ch_id,
                Some(guild_id),
                0,
                false,
                InnerKind::Text,
                b"post-kick secret",
                false,
            )
            .expect("encrypt post kick");
        let kicked_try = member
            .process_incoming(
                ch_id,
                Some(guild_id),
                0,
                104,
                2001,
                None,
                &after_rem.carrier.content,
                after_rem.carrier.attachment.as_deref(),
                None,
                false,
            )
            .expect("kicked try");
        assert!(matches!(kicked_try, IncomingEvent::DecryptFailed { .. }));
    }

    #[test]
    fn tier4_private_server_owner_only_exporter_channels_and_role_restricted_isolation() {
        let mut owner = new_engine(3001, ClientKind::Duhcord);
        let mut alice = new_engine(3002, ClientKind::Duhcord);
        let mut mod_user = new_engine(3003, ClientKind::Duhcord);

        let guild_id = 4000;
        let anchor_ch = 4001;
        let general_ch = 4002;
        let mods_only_ch = 4003;

        // Non-owner CANNOT initialize Tier 4 Private Server!
        assert!(alice
            .create_guild_root(
                guild_id,
                anchor_ch,
                3001,
                CarrierMode::DenseText,
                DEFAULT_POLICY_FLAGS
            )
            .is_err());

        // Server Owner initializes Tier 4 Guild Root
        let (anchor_cp, _) = owner
            .create_guild_root(
                guild_id,
                anchor_ch,
                3001,
                CarrierMode::DenseText,
                DEFAULT_POLICY_FLAGS,
            )
            .expect("owner creates tier 4");

        // Alice verifies pinned GuildAnchor -> fail-closed private_mode pinned immediately!
        let cp_ev = alice
            .process_incoming(
                anchor_ch,
                Some(guild_id),
                0,
                200,
                3001,
                None,
                &anchor_cp.content,
                anchor_cp.attachment.as_deref(),
                Some(3001),
                false,
            )
            .expect("alice verify anchor");
        assert!(matches!(
            cp_ev,
            IncomingEvent::CheckpointVerified {
                pinned_fail_closed: true,
                ..
            }
        ));
        let pre_join_summary = alice
            .group_summary(general_ch, Some(guild_id), false)
            .unwrap();
        assert!(pre_join_summary.requires_private_send);

        // Owner admits Alice and Mod in 1 single Commit + 1 Welcome!
        let alice_kp = decode_key_package_carrier(
            &alice
                .create_key_package(CarrierMode::DenseText)
                .unwrap()
                .content,
            None,
        )
        .unwrap();
        let mod_kp = decode_key_package_carrier(
            &mod_user
                .create_key_package(CarrierMode::DenseText)
                .unwrap()
                .content,
            None,
        )
        .unwrap();
        let admit = owner
            .admit_members(anchor_ch, &[alice_kp, mod_kp])
            .expect("admit both");
        let w = admit.welcome.as_ref().unwrap();
        for u in [&mut alice, &mut mod_user] {
            let ev = u
                .process_incoming(
                    anchor_ch,
                    Some(guild_id),
                    0,
                    201,
                    3001,
                    None,
                    &w.content,
                    w.attachment.as_deref(),
                    Some(3001),
                    false,
                )
                .unwrap();
            assert!(matches!(
                ev,
                IncomingEvent::WelcomeJoined {
                    tier: Tier::GuildRoot,
                    ..
                }
            ));
        }

        // Standard channel `#general` works INSTANTLY with ZERO per-channel handshake (`0x47`)!
        let gen_msg = alice
            .encrypt_message(
                general_ch,
                Some(guild_id),
                0,
                false,
                InnerKind::Text,
                b"hello whole private server!",
                false,
            )
            .expect("alice sends to #general");
        let owner_dec = owner
            .process_incoming(
                general_ch,
                Some(guild_id),
                0,
                202,
                3002,
                None,
                &gen_msg.carrier.content,
                gen_msg.carrier.attachment.as_deref(),
                None,
                false,
            )
            .expect("owner decrypts #general");
        match owner_dec {
            IncomingEvent::Decrypted(m) => assert_eq!(m.body, b"hello whole private server!"),
            other => panic!("expected Decrypted, got {other:?}"),
        }

        // Strict FS on Tier 4 `0x47`: replaying same ciphertext under new message_id MUST FAIL!
        let replay = owner
            .process_incoming(
                general_ch,
                Some(guild_id),
                0,
                9999,
                3002,
                None,
                &gen_msg.carrier.content,
                gen_msg.carrier.attachment.as_deref(),
                None,
                false,
            )
            .unwrap();
        assert!(matches!(replay, IncomingEvent::DecryptFailed { .. }));

        // Cross-channel splicing `#general` ciphertext into `#other` MUST FAIL!
        let splice = mod_user
            .process_incoming(
                4999,
                Some(guild_id),
                0,
                202,
                3002,
                None,
                &gen_msg.carrier.content,
                gen_msg.carrier.attachment.as_deref(),
                None,
                false,
            )
            .unwrap();
        assert!(matches!(splice, IncomingEvent::DecryptFailed { .. }));

        // Role-restricted channel `#mods-only` REFUSES Guild Root exporter key!
        assert!(matches!(
            owner.encrypt_message(
                mods_only_ch,
                Some(guild_id),
                0,
                true, // is_role_restricted!
                InnerKind::Text,
                b"mods secret",
                false
            ),
            Err(EngineError::RoleRestrictedRequiresTier3(_))
        ));

        // Owner promotes Mod to cryptographic Admin in Guild Root -> Mod can now remove Alice!
        let promote = owner
            .update_policy(anchor_ch, None, None, None, &[3003], &[])
            .expect("promote mod");
        let mod_apply = mod_user
            .process_incoming(
                anchor_ch,
                Some(guild_id),
                0,
                203,
                3001,
                None,
                &promote.commit.content,
                promote.commit.attachment.as_deref(),
                None,
                false,
            )
            .unwrap();
        assert!(matches!(mod_apply, IncomingEvent::CommitApplied { .. }));

        // Promoted Mod removes Alice across the ENTIRE server in 1 single Commit!
        let kick = mod_user
            .remove_member(anchor_ch, 3002, None)
            .expect("promoted mod removes alice");
        owner
            .process_incoming(
                anchor_ch,
                Some(guild_id),
                0,
                204,
                3003,
                None,
                &kick.commit.content,
                kick.commit.attachment.as_deref(),
                None,
                false,
            )
            .unwrap();

        // Owner posts in `#general` at new epoch -> Mod decrypts, kicked Alice CANNOT!
        let post_kick = owner
            .encrypt_message(
                general_ch,
                Some(guild_id),
                0,
                false,
                InnerKind::Text,
                b"alice is revoked server-wide",
                false,
            )
            .unwrap();
        assert!(matches!(
            mod_user
                .process_incoming(
                    general_ch,
                    Some(guild_id),
                    0,
                    205,
                    3001,
                    None,
                    &post_kick.carrier.content,
                    post_kick.carrier.attachment.as_deref(),
                    None,
                    false
                )
                .unwrap(),
            IncomingEvent::Decrypted(_)
        ));
        assert!(matches!(
            alice
                .process_incoming(
                    general_ch,
                    Some(guild_id),
                    0,
                    205,
                    3001,
                    None,
                    &post_kick.carrier.content,
                    post_kick.carrier.attachment.as_deref(),
                    None,
                    false
                )
                .unwrap(),
            IncomingEvent::DecryptFailed { .. }
        ));
    }
}
