import Foundation

public enum CryptoKitInfo {
    public static let serviceName = "com.duhcord.app.Crypto"
    public static let clientKindDuhcord: UInt8 = 0
    public static let hostOSMacOS: UInt8 = 0

    // Feature bitmask matching spec/PROTOCOL-v4.md §2.2
    public static let featureText: UInt16 = 1 << 0
    public static let featureOpenImages: UInt16 = 1 << 1
    public static let featureOpenVideoH264: UInt16 = 1 << 2
    public static let featureOpenVideoHEVC: UInt16 = 1 << 3
    public static let featureOpenFiles: UInt16 = 1 << 4
    public static let featureSendMedia: UInt16 = 1 << 8

    public static let macFeatures: UInt16 =
        featureText | featureOpenImages | featureOpenVideoH264 | featureOpenVideoHEVC
        | featureOpenFiles | featureSendMedia

    // Policy bitmask matching spec/PROTOCOL-v4.md §5
    public static let policyFlagAllowCompanion: UInt16 = 1 << 0
    public static let policyFlagAllowImages: UInt16 = 1 << 1
    public static let policyFlagAllowVideo: UInt16 = 1 << 2
    public static let policyFlagPreferHEVC: UInt16 = 1 << 3

    public static let defaultPolicyFlags: UInt16 =
        policyFlagAllowCompanion | policyFlagAllowImages | policyFlagAllowVideo | policyFlagPreferHEVC
}

/// XPC interface served by `com.duhcord.app.Crypto.xpc` (network-free App Sandbox).
/// Private cryptographic keys, MLS trees, and decrypted local history never leave this helper.
@objc public protocol DuhcordCryptoServiceProtocol {
    /// Open or create the AEAD-encrypted vault for `userID` using the 32-byte Keychain master key.
    /// Fails closed if an existing vault is corrupt or the key does not match.
    func openVault(
        userID: UInt64,
        masterKey: Data,
        features: UInt16,
        reply: @escaping @Sendable (Bool, String?) -> Void
    )

    /// Close and zeroize the active in-memory crypto handle immediately.
    func lockVault(reply: @escaping @Sendable () -> Void)

    /// Execute a JSON RPC call against the open MLS + encrypted vault engine.
    func callEngine(
        _ requestJSON: Data,
        reply: @escaping @Sendable (Data?, String?) -> Void
    )

    /// Execute a lock-free stateless Reel v2 chunk crypto / carrier inspection JSON RPC call.
    func callReel(
        _ requestJSON: Data,
        reply: @escaping @Sendable (Data?, String?) -> Void
    )
}

// MARK: - Typed Protocol v4 / Reel v2 DTOs

public enum CryptoTier: UInt8, Codable, Sendable {
    case dm = 1
    case groupDM = 2
    case channel = 3
    case guildRoot = 4
}

public enum CryptoCarrierMode: UInt8, Codable, Sendable {
    case denseText = 0
    case ascii85 = 1
    case attachment = 2
}

public enum CryptoPrivateMode: UInt8, Codable, Sendable {
    case off = 0
    case optional = 1
    case enforced = 2
}

public enum CryptoInnerKind: UInt8, Codable, Sendable {
    case text = 1
    case edit = 2
    case delete = 3
    case file = 4
    case reelManifest = 5
    case reaction = 6
}

public enum CryptoReelCodec: UInt8, Codable, Sendable {
    case h264 = 1
    case hevc = 2
    case rawFile = 3
}

public struct CryptoEncodedCarrier: Codable, Sendable, Equatable {
    public let content: String
    public let attachmentB64: String?

    enum CodingKeys: String, CodingKey {
        case content
        case attachmentB64 = "attachment_b64"
    }

    public var attachmentData: Data? {
        attachmentB64.flatMap { Data(base64Encoded: $0) }
    }
}

public struct CryptoIdentityInfo: Codable, Sendable, Equatable {
    public let userID: UInt64
    public let deviceIDHex: String
    public let publicKeyHex: String
    public let keyCode: String
    public let client: String
    public let host: String
    public let features: UInt16

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case deviceIDHex = "device_id_hex"
        case publicKeyHex = "public_key_hex"
        case keyCode = "key_code"
        case client, host, features
    }
}

public struct CryptoAdminEntry: Codable, Sendable, Equatable {
    public let userID: UInt64
    public let ed25519PK: [UInt8]

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case ed25519PK = "ed25519_pk"
    }
}

public struct CryptoPolicy: Codable, Sendable, Equatable {
    public let tier: String
    public let guildID: UInt64
    public let channelID: UInt64
    public let privateMode: String
    public let carrier: String
    public let flags: UInt16
    public let pcsMsgCadence: UInt32
    public let pcsDayCadence: UInt16
    public let adminKeys: [CryptoAdminEntry]

    enum CodingKeys: String, CodingKey {
        case tier
        case guildID = "guild_id"
        case channelID = "channel_id"
        case privateMode = "private_mode"
        case carrier, flags
        case pcsMsgCadence = "pcs_msg_cadence"
        case pcsDayCadence = "pcs_day_cadence"
        case adminKeys = "admin_keys"
    }

    public var carrierMode: CryptoCarrierMode {
        switch carrier {
        case "Ascii85": return .ascii85
        case "Attachment": return .attachment
        default: return .denseText
        }
    }

    public var privateModeLevel: CryptoPrivateMode {
        switch privateMode {
        case "Off": return .off
        case "Optional": return .optional
        default: return .enforced
        }
    }
}

public struct CryptoMemberSummary: Codable, Sendable, Equatable {
    public let leafIndex: UInt32
    public let userID: UInt64
    public let deviceIDHex: String
    public let publicKeyHex: String
    public let keyCode: String
    public let client: String
    public let host: String
    public let features: UInt16
    public let isAdmin: Bool

    enum CodingKeys: String, CodingKey {
        case leafIndex = "leaf_index"
        case userID = "user_id"
        case deviceIDHex = "device_id_hex"
        case publicKeyHex = "public_key_hex"
        case keyCode = "key_code"
        case client, host, features
        case isAdmin = "is_admin"
    }
}

public struct CryptoPendingKeyPackage: Codable, Sendable, Equatable {
    public let messageID: UInt64
    public let userID: UInt64
    public let deviceIDHex: String
    public let keyCode: String
    public let client: String
    public let features: UInt16
    public let keyPackageBytes: [UInt8]
    public let receivedUnix: UInt64

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case userID = "user_id"
        case deviceIDHex = "device_id_hex"
        case keyCode = "key_code"
        case client, features
        case keyPackageBytes = "key_package_bytes"
        case receivedUnix = "received_unix"
    }

    public var keyPackageBase64: String {
        Data(keyPackageBytes).base64EncodedString()
    }
}

public struct CryptoGroupSummary: Codable, Sendable, Equatable {
    public let active: Bool
    public let channelID: UInt64
    public let guildID: UInt64
    public let tier: String?
    public let groupIDHex: String?
    public let epoch: UInt64
    public let safetyNumber: String?
    public let policy: CryptoPolicy?
    public let members: [CryptoMemberSummary]
    public let pendingRequests: [CryptoPendingKeyPackage]
    public let allSupportHEVC: Bool
    public let effectiveFeatures: UInt16
    public let requiresPrivateSend: Bool
    public let needsPCSUpdate: Bool
    public let isLocalAdmin: Bool

    enum CodingKeys: String, CodingKey {
        case active
        case channelID = "channel_id"
        case guildID = "guild_id"
        case tier
        case groupIDHex = "group_id_hex"
        case epoch
        case safetyNumber = "safety_number"
        case policy, members
        case pendingRequests = "pending_requests"
        case allSupportHEVC = "all_support_hevc"
        case effectiveFeatures = "effective_features"
        case requiresPrivateSend = "requires_private_send"
        case needsPCSUpdate = "needs_pcs_update"
        case isLocalAdmin = "is_local_admin"
    }
}

public struct CryptoMutationOutput: Codable, Sendable, Equatable {
    public let commit: CryptoEncodedCarrier
    public let welcome: CryptoEncodedCarrier?
    public let checkpoint: CryptoEncodedCarrier?
    public let newEpoch: UInt64
    public let safetyNumber: String

    enum CodingKeys: String, CodingKey {
        case commit, welcome, checkpoint
        case newEpoch = "new_epoch"
        case safetyNumber = "safety_number"
    }
}

public struct CryptoBootstrapOutput: Codable, Sendable, Equatable {
    public let checkpoint: CryptoEncodedCarrier
    public let safetyNumber: String

    enum CodingKeys: String, CodingKey {
        case checkpoint
        case safetyNumber = "safety_number"
    }
}

public struct CryptoOutgoingOutput: Codable, Sendable, Equatable {
    public let carrier: CryptoEncodedCarrier
    public let pcsUpdateCommit: CryptoEncodedCarrier?

    enum CodingKeys: String, CodingKey {
        case carrier
        case pcsUpdateCommit = "pcs_update_commit"
    }
}

public struct CryptoStoredMessage: Codable, Sendable, Equatable {
    public let messageID: UInt64
    public let channelID: UInt64
    public let threadID: UInt64
    public let senderUserID: UInt64
    public let senderDeviceIDHex: String
    public let kind: UInt8
    public let sentAt: UInt32
    public let postedAt: UInt64
    public let body: [UInt8]
    public let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case channelID = "channel_id"
        case threadID = "thread_id"
        case senderUserID = "sender_user_id"
        case senderDeviceIDHex = "sender_device_id_hex"
        case kind
        case sentAt = "sent_at"
        case postedAt = "posted_at"
        case body, warnings
    }

    public var bodyData: Data { Data(body) }
    public var textBody: String? { String(data: Data(body), encoding: .utf8) }
}

public struct CryptoAdminAudit: Codable, Sendable, Equatable {
    public let rogueDiscordAdmins: [UInt64]
    public let demotedCryptoAdmins: [UInt64]

    enum CodingKeys: String, CodingKey {
        case rogueDiscordAdmins = "rogue_discord_admins"
        case demotedCryptoAdmins = "demoted_crypto_admins"
    }
}

public struct CryptoTrackedScopes: Codable, Sendable, Equatable {
    public let channels: [UInt64]
    public let guilds: [UInt64]
}

public struct CryptoReelChunkEntry: Codable, Sendable, Equatable {
    public let messageID: UInt64
    public let attachmentID: UInt64
    public let plainLen: UInt32
    public let sealedLen: UInt32
    public let sha256B64: String

    public init(messageID: UInt64, attachmentID: UInt64, plainLen: UInt32, sealedLen: UInt32, sha256B64: String) {
        self.messageID = messageID
        self.attachmentID = attachmentID
        self.plainLen = plainLen
        self.sealedLen = sealedLen
        self.sha256B64 = sha256B64
    }

    enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case attachmentID = "attachment_id"
        case plainLen = "plain_len"
        case sealedLen = "sealed_len"
        case sha256B64 = "sha256_b64"
    }
}

public struct CryptoReelSeekPoint: Codable, Sendable, Equatable {
    public let ptsMS: UInt32
    public let byteOffset: UInt64

    public init(ptsMS: UInt32, byteOffset: UInt64) {
        self.ptsMS = ptsMS
        self.byteOffset = byteOffset
    }

    enum CodingKeys: String, CodingKey {
        case ptsMS = "pts_ms"
        case byteOffset = "byte_offset"
    }
}

public struct CryptoReelManifest: Codable, Sendable, Equatable {
    public let transport: UInt8
    public let codec: UInt8
    public let reelIDB64: String
    public let masterFileKeyB64: String
    public let width: UInt16
    public let height: UInt16
    public let durationMS: UInt32
    public let totalBytes: UInt64
    public let posterJPEGB64: String
    public let chunks: [CryptoReelChunkEntry]
    public let seekTable: [CryptoReelSeekPoint]
    public let caption: String

    enum CodingKeys: String, CodingKey {
        case transport, codec
        case reelIDB64 = "reel_id_b64"
        case masterFileKeyB64 = "master_file_key_b64"
        case width, height
        case durationMS = "duration_ms"
        case totalBytes = "total_bytes"
        case posterJPEGB64 = "poster_jpeg_b64"
        case chunks
        case seekTable = "seek_table"
        case caption
    }

    public var posterData: Data? { Data(base64Encoded: posterJPEGB64) }
    public var isHEVC: Bool { codec == CryptoReelCodec.hevc.rawValue }
}

public struct CryptoSealedChunk: Codable, Sendable, Equatable {
    public let sealedB64: String
    public let sha256B64: String

    enum CodingKeys: String, CodingKey {
        case sealedB64 = "sealed_b64"
        case sha256B64 = "sha256_b64"
    }
}

public struct CryptoOpenedChunk: Codable, Sendable, Equatable {
    public let plaintextB64: String

    enum CodingKeys: String, CodingKey {
        case plaintextB64 = "plaintext_b64"
    }
}

public struct CryptoRPCEnvelope<T: Decodable>: Decodable {
    public let ok: Bool
    public let result: T?
    public let error: String?
}
