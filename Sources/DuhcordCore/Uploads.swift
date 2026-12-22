import Foundation

/// How much one message's files may add up to: Discord's limit for the account's Nitro tier, but never more than
/// Duhcord's own cap, since it holds a message's files in memory while sending them.
public enum UploadLimit {
    /// Duhcord's cap per message, whatever the account allows.
    public static let duhcordCap = 100 * 1024 * 1024
    /// What a multipart request adds around the files.
    static let overhead = 64 * 1024

    /// Discord's per-message limit for `premiumType` (0 or nil: no Nitro, 1: Nitro Classic, 2: Nitro, 3: Nitro Basic).
    public static func discordLimit(premiumType: Int?) -> Int {
        switch premiumType ?? 0 {
        case 2: return 500 * 1024 * 1024
        case 1, 3: return 50 * 1024 * 1024
        default: return 10 * 1024 * 1024
        }
    }

    /// What a message's files may add up to, leaving room for the rest of the request.
    public static func bytes(premiumType: Int?) -> Int {
        min(discordLimit(premiumType: premiumType), duhcordCap) - overhead
    }

    /// How many private video chunks one message carries for this Nitro tier so total batch bytes always stay
    /// inside Discord's per-message limit.
    public static func privateBatchCount(premiumType: Int?) -> Int {
        discordLimit(premiumType: premiumType) <= 10 * 1024 * 1024 ? 1 : PrivateMessaging.maxFiles
    }

    /// How large one private video piece may be before it is sealed. A batch of `privateBatchCount` chunks stays
    /// strictly inside both Discord's per-message cap and Duhcord's memory cap.
    public static func privatePiecePlaintext(premiumType: Int?) -> Int {
        let batch = max(1, privateBatchCount(premiumType: premiumType))
        let perFile = bytes(premiumType: premiumType) / batch
        return PrivateMessaging.largestPlaintext(sealingWithin: perFile)
    }

    /// Maximum source size to try unchanged before streaming an encode.
    public static let privateUnchangedReelPlaintext = 200 * 1024 * 1024

    // MARK: - Reel v2 Tier Limits & Cloud Attachment Flow (spec/REEL-v2.md)

    public static let reelV2MaxChunks = 2048

    /// Chunks packed into a single Discord message: 1 (Free), 4 (Nitro Basic/Classic), 10 (Nitro).
    public static func reelV2ChunksPerMessage(premiumType: Int?) -> Int {
        switch premiumType ?? 0 {
        case 2: return 10
        case 1, 3: return 4
        default: return 1
        }
    }

    /// Safe per-message byte budget for Reel v2 (deducting overhead and Padmé expansion).
    public static func reelV2MessageBudget(premiumType: Int?) -> Int {
        switch premiumType ?? 0 {
        case 2: return 480 * 1024 * 1024
        case 1, 3: return 48 * 1024 * 1024
        default: return 9_500_000
        }
    }

    /// Plaintext byte cap per Reel v2 chunk so Padmé-padded + 16B ChaCha20-Poly1305 tag fits cleanly.
    public static func reelV2ChunkPlaintextCap(premiumType: Int?) -> Int {
        switch premiumType ?? 0 {
        case 2: return 42 * 1024 * 1024        // Padmé <= 47.5 MiB; 10 chunks ~= 420 MiB in 1 message!
        case 1, 3: return 10_500_000           // Padmé <= 11.9 MiB; 4 chunks ~= 42 MiB in 1 message!
        default: return 8_300_000              // Padmé <= 9.4 MiB; 1 chunk fits Free 10 MiB cap!
        }
    }

    /// Whether to use Discord's official two-step `/attachments` + GCS `PUT` flow (mandatory for batches >9.5 MiB or Nitro).
    public static func usesCloudAttachmentFlow(premiumType: Int?, batchBytes: Int) -> Bool {
        (premiumType ?? 0) != 0 || batchBytes > 9_000_000
    }
}
