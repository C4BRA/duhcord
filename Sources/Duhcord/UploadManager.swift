import Darwin
import DuhcordCore
import DuhcordCryptoKit
import Foundation
import Security

/// Session-scoped Reel v2 encrypted upload & playback coordinator (spec/REEL-v2.md).
///
/// Key guarantees:
/// - Lives on `DiscordSession` (immune to channel switching — switching channels NEVER aborts uploads!).
/// - Encrypts chunks on-the-fly through `DuhcordCrypto.xpc` into `0600` `O_CREAT|O_EXCL` spool files
///   (zero plaintext video ever touches disk).
/// - Uses Discord's official two-step `POST /channels/{id}/attachments` + direct GCS `PUT` (packing up to
///   10 chunks = ~420 MiB into 1 single message on Nitro, 4 on Basic, 1 on Free!).
/// - Supports Pause, Resume (from exact next batch), and Cancel & Delete Uploaded Chunks.
/// - Respects channel `rateLimitPerUser` slowmode + randomized 3–6s jitter + `RESTClient` bucket governor
///   + hard captcha circuit-breaker.
@MainActor
final class UploadManager {
    enum JobPhase: Equatable {
        case encoding(progress: Double)
        case awaitingConfirmation(estimatedMessages: Int, estimatedSeconds: Int)
        case uploading(batch: Int, totalBatches: Int, fraction: Double)
        case paused(completedBatches: Int, totalBatches: Int, reason: String)
        case postingManifest
        case completed
        case failed(String)
        case cancelled
    }

    final class ReelUploadJob {
        let id = UUID()
        let reelID: Data
        let masterFileKey: Data
        let channelID: Snowflake
        let guildID: Snowflake?
        let threadID: Snowflake?
        let isRoleRestricted: Bool
        let sourceURL: URL
        let caption: String
        let slowmodeSeconds: Int

        var phase: JobPhase = .encoding(progress: 0)
        var spool: EncryptedReelSpool?
        var reelMeta: VideoPrep.ReelResult?
        var uploadedChunks: [CryptoReelChunkEntry] = []
        var uploadedMessageIDs: [Snowflake] = []
        var task: Task<Void, Never>?
        var prep: VideoPrep?
        var preferHEVC: Bool
        var targetMaxBitrate: Double?

        init(
            reelID: Data,
            masterFileKey: Data,
            channelID: Snowflake,
            guildID: Snowflake?,
            threadID: Snowflake?,
            isRoleRestricted: Bool,
            sourceURL: URL,
            caption: String,
            slowmodeSeconds: Int,
            preferHEVC: Bool,
            targetMaxBitrate: Double?
        ) {
            self.reelID = reelID
            self.masterFileKey = masterFileKey
            self.channelID = channelID
            self.guildID = guildID
            self.threadID = threadID
            self.isRoleRestricted = isRoleRestricted
            self.sourceURL = sourceURL
            self.caption = caption
            self.slowmodeSeconds = slowmodeSeconds
            self.preferHEVC = preferHEVC
            self.targetMaxBitrate = targetMaxBitrate
        }
    }

    var onUpdate: ((UUID, JobPhase) -> Void)?
    private(set) var jobs: [UUID: ReelUploadJob] = [:]
    private let rest: RESTClient
    private let premiumTypeProvider: () -> Int?

    init(rest: RESTClient, premiumTypeProvider: @escaping () -> Int?) {
        self.rest = rest
        self.premiumTypeProvider = premiumTypeProvider
    }

    /// Starts encoding & uploading a Reel v2 video to a private channel (any Tier 1–4).
    /// If the encoded output would require > 5 Discord messages, pauses in `.awaitingConfirmation`
    /// so the user can choose **"Compress smaller (1–3 messages)"** or **"Send anyway"**.
    @discardableResult
    func startReelUpload(
        sourceURL: URL,
        caption: String,
        channelID: Snowflake,
        guildID: Snowflake?,
        threadID: Snowflake?,
        isRoleRestricted: Bool,
        slowmodeSeconds: Int,
        allRecipientsSupportHEVC: Bool,
        targetMaxBitrate: Double? = nil,
        skipConfirmation: Bool = false
    ) -> UUID? {
        guard let reelID = Self.randomBytes(16),
              let masterKey = Self.randomBytes(32) else { return nil }
        let job = ReelUploadJob(
            reelID: reelID,
            masterFileKey: masterKey,
            channelID: channelID,
            guildID: guildID,
            threadID: threadID,
            isRoleRestricted: isRoleRestricted,
            sourceURL: sourceURL,
            caption: caption,
            slowmodeSeconds: slowmodeSeconds,
            preferHEVC: allRecipientsSupportHEVC,
            targetMaxBitrate: targetMaxBitrate
        )
        jobs[job.id] = job
        runEncodeAndUpload(job, skipConfirmation: skipConfirmation)
        return job.id
    }

    func confirmSend(_ jobID: UUID) {
        guard let job = jobs[jobID], case .awaitingConfirmation = job.phase else { return }
        resumeUpload(jobID)
    }

    /// Re-encodes at a tighter bitrate targeting <= 3 Discord messages for the user's tier.
    func compressSmaller(_ jobID: UUID) {
        guard let job = jobs[jobID], let meta = job.reelMeta, meta.duration > 0.5 else { return }
        let premium = premiumTypeProvider()
        let perMsgPlain = UploadLimit.reelV2ChunkPlaintextCap(premiumType: premium)
            * UploadLimit.reelV2ChunksPerMessage(premiumType: premium)
        let targetBytes = Double(perMsgPlain * 2) * 0.88 // aim comfortably for 2 messages
        let totalBudgetBps = (targetBytes * 8.0) / meta.duration
        let tighterVideoBps = max(VideoEncode.minVideoBitrate, totalBudgetBps - 64_000)
        job.spool?.cleanup()
        job.spool = nil
        job.targetMaxBitrate = tighterVideoBps
        runEncodeAndUpload(job, skipConfirmation: true)
    }

    func pause(_ jobID: UUID) {
        guard let job = jobs[jobID] else { return }
        job.task?.cancel()
        job.task = nil
        job.prep?.cancel()
        let perMsg = UploadLimit.reelV2ChunksPerMessage(premiumType: premiumTypeProvider())
        let totalBatches = max(1, ((job.spool?.chunks.count ?? 0) + perMsg - 1) / perMsg)
        let doneBatches = job.uploadedChunks.count / perMsg
        setPhase(job, .paused(completedBatches: doneBatches, totalBatches: totalBatches, reason: "Paused by user"))
    }

    func resumeUpload(_ jobID: UUID) {
        guard let job = jobs[jobID], job.spool != nil else { return }
        job.task?.cancel()
        job.task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.uploadRemainingBatches(job)
        }
    }

    /// Cancels an active or paused upload AND politely deletes any already-uploaded chunk messages
    /// so chat is never left with orphaned partial video chunks.
    func cancelAndDeleteUploaded(_ jobID: UUID) {
        guard let job = jobs[jobID] else { return }
        job.task?.cancel()
        job.task = nil
        job.prep?.cancel()
        let toDelete = job.uploadedMessageIDs
        let channelID = job.channelID
        let reelIDHex = job.reelID.map { String(format: "%02x", $0) }.joined()
        job.spool?.cleanup()
        job.spool = nil
        setPhase(job, .cancelled)
        jobs[jobID] = nil

        Task { [rest] in
            for msgID in toDelete.reversed() {
                try? await rest.deleteMessage(msgID, in: channelID)
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
            _ = try? await CryptoXPCClient.shared.callEngineRaw([
                "op": "remove_upload_journal",
                "reel_id_hex": reelIDHex,
            ])
        }
    }

    /// Deletes an entire sent Reel v2 (manifest message + all chunk messages) politely with bucket pacing.
    func deleteEntireReel(manifestMessageID: Snowflake, manifest: CryptoReelManifest, in channelID: Snowflake) {
        var uniqueIDs = Array(Set(manifest.chunks.map { String($0.messageID) }))
        uniqueIDs.append(manifestMessageID)
        Task { [rest] in
            for msgID in uniqueIDs.reversed() {
                try? await rest.deleteMessage(msgID, in: channelID)
                try? await Task.sleep(nanoseconds: 550_000_000)
            }
            let numericIDs = uniqueIDs.compactMap(UInt64.init)
            if let chNum = UInt64(channelID), !numericIDs.isEmpty {
                _ = try? await CryptoXPCClient.shared.callEngineRaw([
                    "op": "delete_cached_messages",
                    "channel_id": chNum,
                    "message_ids": numericIDs,
                ])
            }
        }
    }

    // MARK: - Encode + Chunk Encryption + Upload Execution

    private func runEncodeAndUpload(_ job: ReelUploadJob, skipConfirmation: Bool) {
        job.task?.cancel()
        let premium = premiumTypeProvider()
        let chunkCap = UploadLimit.reelV2ChunkPlaintextCap(premiumType: premium)
        let chunksPerMessage = UploadLimit.reelV2ChunksPerMessage(premiumType: premium)
        let prep = VideoPrep()
        job.prep = prep

        let jobID = job.id
        job.task = Task { @MainActor [weak self] in
            guard let self else { return }
            self.setPhase(job, .encoding(progress: 0))
            do {
                let rawSpool = try RawPlaintextCollector(chunkSize: chunkCap)
                let meta = try await prep.encodeReel(
                    job.sourceURL,
                    preferHEVC: job.preferHEVC,
                    targetMaxBitrate: job.targetMaxBitrate,
                    progress: { [weak self] p in
                        Task { @MainActor [weak self] in
                            guard let self, let activeJob = self.jobs[jobID] else { return }
                            self.setPhase(activeJob, .encoding(progress: p * 0.85))
                        }
                    },
                    output: { data in
                        try rawSpool.append(data)
                    }
                )
                try Task.checkCancellation()

                let plainChunks = rawSpool.finish()
                guard !plainChunks.isEmpty, plainChunks.count <= UploadLimit.reelV2MaxChunks else {
                    throw VideoPrep.Failure.tooLong(maxMinutes: 60)
                }
                guard let chNum = UInt64(job.channelID) else {
                    throw CryptoClientError.remoteError("invalid channel snowflake")
                }

                // Seal every chunk inside DuhcordCrypto.xpc into 0600 O_CREAT|O_EXCL encrypted spool files!
                let totalBytes = UInt64(plainChunks.reduce(0) { $0 + $1.count })
                let encryptedSpool = try EncryptedReelSpool(totalBytes: totalBytes)
                let keyB64 = job.masterFileKey.base64EncodedString()
                let reelB64 = job.reelID.base64EncodedString()
                let count = UInt32(plainChunks.count)

                for (idx, chunkPlain) in plainChunks.enumerated() {
                    try Task.checkCancellation()
                    let sealed: CryptoSealedChunk = try await CryptoXPCClient.shared.callReel([
                        "op": "seal_chunk",
                        "master_file_key_b64": keyB64,
                        "reel_id_b64": reelB64,
                        "channel_id": chNum,
                        "chunk_index": UInt32(idx),
                        "chunk_count": count,
                        "total_bytes": totalBytes,
                        "plaintext_b64": chunkPlain.base64EncodedString(),
                    ], as: CryptoSealedChunk.self)
                    guard let sealedBytes = Data(base64Encoded: sealed.sealedB64) else {
                        throw CryptoClientError.decodingFailed("bad sealed chunk b64")
                    }
                    try encryptedSpool.addSealedChunk(
                        plainLen: UInt32(chunkPlain.count),
                        sealedData: sealedBytes,
                        sha256B64: sealed.sha256B64
                    )
                    self.setPhase(job, .encoding(progress: 0.85 + 0.15 * Double(idx + 1) / Double(plainChunks.count)))
                }

                job.reelMeta = meta
                job.spool = encryptedSpool

                let batchCount = (encryptedSpool.chunks.count + chunksPerMessage - 1) / chunksPerMessage
                if !skipConfirmation && batchCount > 5 {
                    let perBatchWait = max(Double(job.slowmodeSeconds), 4.5)
                    let estSeconds = Int((Double(batchCount) * perBatchWait).rounded())
                    self.setPhase(job, .awaitingConfirmation(estimatedMessages: batchCount, estimatedSeconds: estSeconds))
                    return
                }
                await self.uploadRemainingBatches(job)
            } catch is CancellationError {
                // Already handled by pause() or cancelAndDeleteUploaded()
            } catch {
                job.spool?.cleanup()
                job.spool = nil
                self.setPhase(job, .failed(error.localizedDescription))
            }
        }
    }

    private func uploadRemainingBatches(_ job: ReelUploadJob) async {
        guard let spool = job.spool, let meta = job.reelMeta, let chNum = UInt64(job.channelID) else {
            setPhase(job, .failed("Upload state missing"))
            return
        }
        let premium = premiumTypeProvider()
        let perMsg = UploadLimit.reelV2ChunksPerMessage(premiumType: premium)
        let totalChunks = spool.chunks.count
        let totalBatches = max(1, (totalChunks + perMsg - 1) / perMsg)
        let reelIDHex = job.reelID.map { String(format: "%02x", $0) }.joined()

        var nextChunkIndex = job.uploadedChunks.count
        var batchIndex = nextChunkIndex / perMsg

        while nextChunkIndex < totalChunks {
            if Task.isCancelled { return }
            let end = min(totalChunks, nextChunkIndex + perMsg)
            let slice = Array(spool.chunks[nextChunkIndex..<end])
            setPhase(job, .uploading(
                batch: batchIndex + 1,
                totalBatches: totalBatches,
                fraction: Double(nextChunkIndex) / Double(totalChunks)
            ))

            do {
                try await rest.waitForMessageSlot(in: job.channelID)
                let batchBytes = slice.reduce(0) { $0 + Int($1.sealedLen) }
                let nonce = String(UInt64.random(in: 1...UInt64.max))
                let sentInfo: RESTClient.SentMessageInfo

                if UploadLimit.usesCloudAttachmentFlow(premiumType: premium, batchBytes: batchBytes) {
                    // Official 2-step Discord GCS attachment upload flow!
                    let descriptors = slice.enumerated().map { idx, ch in
                        RESTClient.CloudAttachmentDescriptor(
                            id: idx,
                            filename: "encrypted.bin",
                            fileSize: Int(ch.sealedLen)
                        )
                    }
                    let slots = try await rest.allocateAttachments(in: job.channelID, files: descriptors)
                    guard slots.count == slice.count else { throw RESTError.invalidResponse }
                    var uploadedRefs: [(id: Int, filename: String, uploadedFilename: String)] = []
                    for (idx, slot) in slots.enumerated() {
                        try await rest.uploadToCloudSlot(slot, fileURL: slice[idx].fileURL)
                        uploadedRefs.append((id: slot.id, filename: "encrypted.bin", uploadedFilename: slot.uploadFilename))
                    }
                    sentInfo = try await rest.sendMessageWithCloudAttachments(
                        "",
                        to: job.channelID,
                        nonce: nonce,
                        uploaded: uploadedRefs
                    )
                } else {
                    // Single-chunk Free-tier multipart upload
                    let files = try slice.map { ch in
                        UploadFile(name: "encrypted.bin", data: try Data(contentsOf: ch.fileURL), contentType: "application/octet-stream")
                    }
                    guard let info = try await rest.sendMessageReturningInfo(
                        "",
                        to: job.channelID,
                        nonce: nonce,
                        files: files
                    ) else {
                        throw RESTError.invalidResponse
                    }
                    sentInfo = info
                }

                guard sentInfo.attachments.count == slice.count,
                      let msgIDNum = UInt64(sentInfo.id) else {
                    throw RESTError.invalidResponse
                }
                job.uploadedMessageIDs.append(sentInfo.id)
                var urlRecords: [[Any]] = []
                for (i, att) in sentInfo.attachments.enumerated() {
                    guard let attIDNum = UInt64(att.id) else { throw RESTError.invalidResponse }
                    job.uploadedChunks.append(CryptoReelChunkEntry(
                        messageID: msgIDNum,
                        attachmentID: attIDNum,
                        plainLen: slice[i].plainLen,
                        sealedLen: slice[i].sealedLen,
                        sha256B64: slice[i].sha256B64
                    ))
                    urlRecords.append([attIDNum, att.url])
                }

                // Persist uploaded progress + chunk CDN URLs inside encrypted DuhcordCrypto.xpc vault!
                _ = try? await CryptoXPCClient.shared.callEngineRaw([
                    "op": "record_chunk_urls",
                    "message_id": msgIDNum,
                    "entries": urlRecords,
                ])

                nextChunkIndex = end
                batchIndex += 1

                if nextChunkIndex < totalChunks {
                    // Respect channel slowmode + randomized 3.0–6.0s anti-spam jitter
                    let jitter = Double.random(in: 3.0...6.0)
                    let delay = max(Double(job.slowmodeSeconds) + 0.5, jitter)
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
            } catch is CancellationError {
                return
            } catch let restErr as RESTError where restErr.isCaptcha {
                // Hard captcha circuit-breaker: pause cleanly so user can resume or rollback!
                setPhase(job, .paused(
                    completedBatches: batchIndex,
                    totalBatches: totalBatches,
                    reason: "Discord asked for a captcha. Wait before resuming or cancel & delete chunks."
                ))
                return
            } catch {
                setPhase(job, .paused(
                    completedBatches: batchIndex,
                    totalBatches: totalBatches,
                    reason: "Upload paused: \(error.localizedDescription)"
                ))
                return
            }
        }

        // All chunks uploaded! Encode & post the final signed Reel v2 Manifest via MLS / Tier 4!
        setPhase(job, .postingManifest)
        do {
            let chunkDTOs: [[String: Any]] = job.uploadedChunks.map {
                [
                    "message_id": $0.messageID,
                    "attachment_id": $0.attachmentID,
                    "plain_len": $0.plainLen,
                    "sealed_len": $0.sealedLen,
                    "sha256_b64": $0.sha256B64,
                ]
            }
            let seekDTOs: [[String: Any]] = meta.seekTable.map {
                ["pts_ms": $0.ptsMS, "byte_offset": $0.byteOffset]
            }
            struct ManifestResp: Decodable { let manifest_b64: String }
            let manifestResp: ManifestResp = try await CryptoXPCClient.shared.callReel([
                "op": "encode_manifest",
                "codec": (meta.hevc ? CryptoReelCodec.hevc : CryptoReelCodec.h264).rawValue,
                "reel_id_b64": job.reelID.base64EncodedString(),
                "master_file_key_b64": job.masterFileKey.base64EncodedString(),
                "width": UInt16(min(Int(UInt16.max), meta.width)),
                "height": UInt16(min(Int(UInt16.max), meta.height)),
                "duration_ms": UInt32(min(Double(UInt32.max), (meta.duration * 1000).rounded())),
                "total_bytes": spool.totalBytes,
                "poster_jpeg_b64": meta.posterJPEG.base64EncodedString(),
                "chunks": chunkDTOs,
                "seek_table": seekDTOs,
                "caption": job.caption,
            ], as: ManifestResp.self)

            var encPayload: [String: Any] = [
                "op": "encrypt_message",
                "channel_id": chNum,
                "thread_id": job.threadID.flatMap(UInt64.init) ?? 0,
                "is_role_restricted": job.isRoleRestricted,
                "kind": CryptoInnerKind.reelManifest.rawValue,
                "body_b64": manifestResp.manifest_b64,
                "has_quoted_reply": false,
            ]
            if let gid = job.guildID.flatMap(UInt64.init) { encPayload["guild_id"] = gid }

            let outgoing: CryptoOutgoingOutput = try await CryptoXPCClient.shared.callEngine(
                encPayload,
                as: CryptoOutgoingOutput.self
            )
            try await rest.waitForMessageSlot(in: job.channelID)
            var carrierFiles: [UploadFile] = []
            if let att = outgoing.carrier.attachmentData {
                carrierFiles = [UploadFile(name: "encrypted.bin", data: att, contentType: "application/octet-stream")]
            }
            let sentID = try await rest.sendMessage(
                outgoing.carrier.content,
                to: job.channelID,
                nonce: String(UInt64.random(in: 1...UInt64.max)),
                files: carrierFiles
            )
            if let sentID, let msgNum = UInt64(sentID) {
                _ = try? await CryptoXPCClient.shared.callEngineRaw([
                    "op": "record_sent_message",
                    "channel_id": chNum,
                    "thread_id": job.threadID.flatMap(UInt64.init) ?? 0,
                    "message_id": msgNum,
                    "kind": CryptoInnerKind.reelManifest.rawValue,
                    "body_b64": manifestResp.manifest_b64,
                ])
            }
            if let pcs = outgoing.pcsUpdateCommit {
                var pcsFiles: [UploadFile] = []
                if let att = pcs.attachmentData {
                    pcsFiles = [UploadFile(name: "encrypted.bin", data: att, contentType: "application/octet-stream")]
                }
                _ = try? await rest.sendMessage(
                    pcs.content,
                    to: job.channelID,
                    nonce: String(UInt64.random(in: 1...UInt64.max)),
                    files: pcsFiles
                )
            }
            _ = try? await CryptoXPCClient.shared.callEngineRaw([
                "op": "remove_upload_journal",
                "reel_id_hex": reelIDHex,
            ])
            spool.cleanup()
            job.spool = nil
            setPhase(job, .completed)
        } catch {
            setPhase(job, .paused(
                completedBatches: totalBatches,
                totalBatches: totalBatches,
                reason: "Manifest send failed: \(error.localizedDescription). Click Resume to retry."
            ))
        }
    }

    /// Resolves missing chunk CDN URLs for a Reel v2 in ONE single `GET /messages?after=<minID-1>&limit=100`
    /// request + ONE batched `/attachments/refresh-urls` call (never 1 REST call per chunk!).
    func resolveReelChunkURLs(
        manifest: CryptoReelManifest,
        in channelID: Snowflake
    ) async -> [Int: String] {
        var resolved: [Int: String] = [:]
        var missingIndices: [Int] = []
        for (idx, chunk) in manifest.chunks.enumerated() {
            if let resp = try? await CryptoXPCClient.shared.callEngineRaw([
                "op": "get_chunk_url",
                "message_id": chunk.messageID,
                "attachment_id": chunk.attachmentID,
            ]), let cached = resp["url"] as? String, !cached.isEmpty {
                resolved[idx] = cached
            } else {
                missingIndices.append(idx)
            }
        }

        if !missingIndices.isEmpty {
            let neededMsgIDs = Set(missingIndices.map { manifest.chunks[$0].messageID })
            if let minMsgID = neededMsgIDs.min(), minMsgID > 0 {
                let afterSnowflake = String(minMsgID - 1)
                if let fetched = try? await rest.messages(in: channelID, after: afterSnowflake, limit: 100) {
                    var lookup: [UInt64: [UInt64: String]] = [:]
                    for msg in fetched {
                        guard let mid = UInt64(msg.id) else { continue }
                        var attMap: [UInt64: String] = [:]
                        var records: [[Any]] = []
                        for att in msg.attachments {
                            if let aid = UInt64(att.id) {
                                attMap[aid] = att.url
                                records.append([aid, att.url])
                            }
                        }
                        lookup[mid] = attMap
                        if !records.isEmpty {
                            _ = try? await CryptoXPCClient.shared.callEngineRaw([
                                "op": "record_chunk_urls",
                                "message_id": mid,
                                "entries": records,
                            ])
                        }
                    }
                    for idx in missingIndices {
                        let ch = manifest.chunks[idx]
                        if let u = lookup[ch.messageID]?[ch.attachmentID] {
                            resolved[idx] = u
                        }
                    }
                }
            }
        }

        // Batch-refresh any expired URLs in 1 cached call (up to 50 URLs per batch)
        let urls = Array(Set(resolved.values))
        if !urls.isEmpty, let refreshed = try? await rest.refreshAttachmentURLsCached(urls) {
            for (idx, orig) in resolved {
                if let fresh = refreshed[orig] {
                    resolved[idx] = fresh
                }
            }
        }
        return resolved
    }

    /// Creates a hardened `ReelAssetLoader` backed by Reel v2 SHA-256 + bound-AAD ChaCha20-Poly1305 decryption.
    func makeReelV2Loader(
        manifest: CryptoReelManifest,
        channelID: Snowflake,
        chunkURLs: [Int: String]
    ) -> ReelAssetLoader? {
        guard let chNum = UInt64(channelID) else { return nil }
        let lengths = manifest.chunks.map { Int($0.plainLen) }
        let seekPairs = manifest.seekTable.map { (ptsMS: $0.ptsMS, byteOffset: $0.byteOffset) }
        let totalCount = UInt32(manifest.chunks.count)
        let rest = self.rest

        return ReelAssetLoader(lengths: lengths, seekTable: seekPairs) { chunkIdx, done in
            guard manifest.chunks.indices.contains(chunkIdx),
                  let rawURL = chunkURLs[chunkIdx] else {
                done(nil)
                return {}
            }
            let chunk = manifest.chunks[chunkIdx]
            let task = Task {
                do {
                    var targetURLString = rawURL
                    if let refreshed = try? await rest.refreshAttachmentURLsCached([rawURL]),
                       let fresh = refreshed[rawURL] {
                        targetURLString = fresh
                    }
                    guard let request = MediaRequest.attachment(targetURLString) else {
                        done(nil)
                        return
                    }
                    let (sealedData, response) = try await SecureSession.media.session.data(for: request)
                    guard let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode),
                          sealedData.count == Int(chunk.sealedLen) else {
                        done(nil)
                        return
                    }
                    let opened: CryptoOpenedChunk = try await CryptoXPCClient.shared.callReel([
                        "op": "open_chunk",
                        "master_file_key_b64": manifest.masterFileKeyB64,
                        "reel_id_b64": manifest.reelIDB64,
                        "channel_id": chNum,
                        "chunk_index": UInt32(chunkIdx),
                        "chunk_count": totalCount,
                        "total_bytes": manifest.totalBytes,
                        "expected_plain_len": chunk.plainLen,
                        "expected_sha256_b64": chunk.sha256B64,
                        "sealed_b64": sealedData.base64EncodedString(),
                    ], as: CryptoOpenedChunk.self)
                    done(Data(base64Encoded: opened.plaintextB64))
                } catch {
                    done(nil)
                }
            }
            return { task.cancel() }
        }
    }

    private func setPhase(_ job: ReelUploadJob, _ phase: JobPhase) {
        job.phase = phase
        onUpdate?(job.id, phase)
    }

    private static func randomBytes(_ count: Int) -> Data? {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buf -> OSStatus in
            guard let base = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        return status == errSecSuccess ? data : nil
    }
}

private extension RESTError {
    var isCaptcha: Bool {
        if case .captchaRequired = self { return true }
        return false
    }
}

/// Accumulates streamed fMP4 fragments into fixed-size plaintext chunks in RAM (never written to disk).
private final class RawPlaintextCollector: @unchecked Sendable {
    private let chunkSize: Int
    private var current = Data()
    private var completed: [Data] = []
    private let lock = NSLock()

    init(chunkSize: Int) throws {
        guard chunkSize > 0 else { throw VideoPrep.Failure.failed }
        self.chunkSize = chunkSize
        self.current.reserveCapacity(min(chunkSize, 4 * 1024 * 1024))
    }

    func append(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        var offset = 0
        while offset < data.count {
            let space = chunkSize - current.count
            let take = min(space, data.count - offset)
            current.append(data.subdata(in: offset..<(offset + take)))
            offset += take
            if current.count == chunkSize {
                completed.append(current)
                current = Data()
                current.reserveCapacity(min(chunkSize, 4 * 1024 * 1024))
            }
        }
    }

    func finish() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        if !current.isEmpty {
            completed.append(current)
            current = Data()
        }
        let result = completed
        completed = []
        return result
    }
}

/// Holds ONLY ChaCha20-Poly1305 encrypted Reel v2 chunk files on disk (`O_CREAT|O_EXCL`, mode `0600`).
final class EncryptedReelSpool {
    struct ChunkFile {
        let fileURL: URL
        let plainLen: UInt32
        let sealedLen: UInt32
        let sha256B64: String
    }

    let totalBytes: UInt64
    private(set) var chunks: [ChunkFile] = []

    init(totalBytes: UInt64) throws {
        self.totalBytes = totalBytes
    }

    deinit {
        cleanup()
    }

    func addSealedChunk(plainLen: UInt32, sealedData: Data, sha256B64: String) throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("duhcord-reel-\(UUID().uuidString).sealed")
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0o600)
        }
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        try sealedData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var remaining = raw.count
            var ptr = base
            while remaining > 0 {
                let written = Darwin.write(fd, ptr, remaining)
                if written <= 0 { throw CocoaError(.fileWriteUnknown) }
                remaining -= written
                ptr = ptr.advanced(by: written)
            }
        }
        chunks.append(ChunkFile(
            fileURL: url,
            plainLen: plainLen,
            sealedLen: UInt32(sealedData.count),
            sha256B64: sha256B64
        ))
    }

    func cleanup() {
        for chunk in chunks {
            try? FileManager.default.removeItem(at: chunk.fileURL)
        }
        chunks = []
    }
}
