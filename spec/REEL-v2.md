# Duhcord Media & Large-Video File-Chaining — Reel v2 Specification

**Status:** Authoritative specification for zero-setup encrypted video compression, chunked Discord transport, streaming playback, and resumable uploads across Duhcord macOS and Duhcord Private Companion.

---

## 1. Design Goals

1. **Zero HTTP 413s on every Discord tier:** Strictly enforce Discord's real per-message payload limits (Free **10 MiB**, Nitro Basic/Classic **50 MiB**, Nitro **500 MiB**).
2. **Minimal Discord message count (anti-spam hygiene):** Compress first with hardware **HEVC** (35–45% smaller than H.264), pack up to **10 chunks in ONE single Discord message** on Nitro via Discord's official two-step `/attachments` GCS upload API (~450 MiB in 1 message!), and pace multi-message Free-tier chains conservatively with randomized jitter + user confirmation.
3. **End-to-end cryptographic integrity:** Impossible to splice, reorder, truncate, or swap chunks across devices or messages.
4. **Instant random-access seeking:** Embedded fMP4 `sidx` seek table inside the manifest lets playback jump to any timestamp by fetching only chunk `0` (init segment) + chunk `K` (target fragment).
5. **Immune to channel switching, crashes, and 50-message scrollback caps:** Session-scoped `UploadManager` with pause/resume and rollback cleanup; receiver fetches chunk message ranges in 1 batched GET + batched `/attachments/refresh-urls`.

---

## 2. Tier Limits & Upload Transport

| Discord Account Tier | `premium_type` | Discord Per-Message Cap | Safe Budget (`overhead` deducted) | Upload Flow | Chunks / Message | Plaintext Chunk Cap | Max in 1 Message |
|---|---:|---:|---:|---|---:|---:|---:|
| **Free** | `nil` / `0` | 10 MiB | 9.5 MiB | Multipart or `/attachments` GCS | 1 | ~8.3 MiB (Padmé ≤ 9.4 MiB) | ~8.3 MiB |
| **Nitro Classic / Basic** | `1` / `3` | 50 MiB | 48 MiB | `/channels/{id}/attachments` + GCS `PUT` | up to 4 | ~10.5 MiB (Padmé ≤ 11.9 MiB) | ~42 MiB |
| **Nitro** | `2` | 500 MiB | 480 MiB | `/channels/{id}/attachments` + GCS `PUT` | up to 10 | ~42 MiB (Padmé ≤ 47.5 MiB) | **~420 MiB** |

### Discord Official Two-Step Attachment Flow (Matches Official Desktop Client)
For batches > 9.5 MiB (or all Nitro uploads):
1. `POST /channels/{channel_id}/attachments` with `{"files": [{"id": 0, "filename": "encrypted.bin", "file_size": <sealed_len>}, ...]}` → Discord returns `{upload_url, upload_filename}` on `discord-attachments-uploads-prd.storage.googleapis.com` (validated by a dedicated `SecureSession.upload` allowlist, Apple System Roots only, no Discord auth token sent to GCS!).
2. Stream-`PUT` each encrypted chunk directly from `ReelSpool` to its signed `upload_url` (zero multipart temp file, zero 60s API proxy timeout!).
3. `POST /channels/{channel_id}/messages` with tiny JSON referencing `uploaded_filename` + encrypted chunk note.

---

## 3. Hardware Compression Pipeline

1. **Compress-Before-Chain Default:**
   - Never bypass compression to blast an uncompressed 150 MiB H.264 clip across 18 Free-tier messages when HEVC fits cleanly into 1–3 messages.
   - If the source already fits in **1 message** for the user's tier in H.264 or (if all recipients support `OPEN_VIDEO_HEVC`) HEVC, stream-remux straight to `ReelSpool` (stripping container metadata + H.264/HEVC SEI telemetry NALUs) without holding the full file in RAM.
   - Otherwise, encode with Apple Silicon hardware **HEVC (`hvc1`, 8-bit 4:2:0 or 10-bit Main10 when HDR)** if every channel recipient advertises `OPEN_VIDEO_HEVC`, else hardware **H.264 High**.
2. **Quality-Targeted VBR + Smooth VBV Control:**
   - Replace rigid 1-second CBR `DataRateLimits` (which causes 2-second GOP keyframe pumping) with 3-second VBV window + sensible upper bitrate cap (`8 Mbps` 1080p HEVC / `12 Mbps` 1080p H.264) so short clips never request 700 Mbps.
   - Preserve natural VFR up to 30/60 fps instead of throttling low-nominal-FPS screen recordings to 2 fps.
   - Select **primary audio track only** (`prefix(1)`), encode AAC-LC stereo at 96–128 kbps or **true mono AAC** at 48–64 kbps when constrained, preserve PTS gaps (zero A/V desync), and handle empty/silent audio tracks gracefully.
   - Decompose `preferredTransform` with `atan2` tolerance (handles FFmpeg/Android near-zero floats and mirrored transforms) and honor `pasp` pixel aspect ratio.
   - Output fragmented MP4 (`.mpeg4AppleHLS`, 4–6s fragments) while recording exact `(pts_ms, byte_offset, byte_len)` for every fragment (`moof+mdat`) into the Reel v2 seek index!

---

## 4. Cryptographic Format & Signed Manifest-Last Protocol

### 4.1 Chunk Encryption
For each Reel v2 upload:
- Generate random 16-byte `reel_id` and random 32-byte `master_file_key`.
- Chunk `i` (`0 <= i < count`, `count <= 2048`):
  - `chunk_key_i = HKDF-SHA256(ikm = master_file_key, salt = reel_id, info = "duhcord-reel-v2-chunk" || channel_id_be64 || i_be32 || count_be32, L = 32)`.
  - Pad plaintext chunk `i` with Padmé zero-padding (`padme(plain_len)`).
  - `aad_i = "duhcord-reel-v2-aad" || channel_id_be64 || reel_id(16) || i_be32 || count_be32 || total_bytes_be64 || plain_len_be32`.
  - `sealed_i = ChaCha20-Poly1305(key = chunk_key_i, nonce = [0u8; 12], aad = aad_i, plaintext = padded_chunk_i)`.
  - Compute `ciphertext_sha256_i = SHA-256(sealed_i)`.
- `ReelSpool` writes **only** `sealed_i` to `$TMPDIR/duhcord-reel-<UUID>.sealed` (`O_CREAT | O_EXCL | O_RDWR`, mode `0600`). Zero plaintext ever touches disk.

### 4.2 Upload Order: Chunks First → Signed Manifest Last
1. **Pre-send Check:** Verify recipient feature flags, `count <= 2048`, and if `message_count > 5`, prompt the user with exact message count, estimated duration (factoring channel slowmode + 3–6s jitter), and a 1-click **"Compress smaller to fit in 1–3 messages"** button.
2. **Upload Chunk Batches (`0 ..< message_count`):**
   - For single-message reels (≤10 chunks on Nitro, ≤4 on Basic, 1 on Free), the manifest and chunks ride together in **1 single message**!
   - For multi-message reels, post chunk batches first with minimal MLS-encrypted continuation markers, pacing with `RESTClient` bucket governor + slowmode + randomized 3–6s jitter.
   - Record every returned `(message_id, attachment_id)` in a local encrypted upload journal so:
     - **Switching channels never cancels the upload** (managed by session-scoped `UploadManager`).
     - On network drop, 429, or captcha circuit-breaker, upload **pauses cleanly**; user can **Resume** from the exact next batch OR click **Cancel & Delete Uploaded Chunks** (no orphaned chat clutter!).
3. **Post Final Signed Manifest Message:**
   - Sent inside an MLS `PrivateMessage` (`kind = 5`, signed by sender's Ed25519 key):
     ```
     manifest_version(1 = 2)
     transport(1 = 0 [discord])     // extensible for future transports
     codec(1: 1=h264, 2=hevc, 3=raw_file)
     reel_id(16)
     master_file_key(32)
     width(2 BE) | height(2 BE) | duration_ms(4 BE) | total_bytes(8 BE)
     poster_len(2 BE) | poster_jpeg_bytes[poster_len]   // tiny <= 8 KiB encrypted preview!
     chunk_count(2 BE)
     chunks[chunk_count]: (message_id(8 BE) | attachment_id(8 BE) | plain_len(4 BE) | sealed_len(4 BE) | sha256(32))
     seek_count(2 BE)
     seek_table[seek_count]: (pts_ms(4 BE) | byte_offset(8 BE))
     caption UTF-8
     ```
   - If the serialized manifest exceeds 3,200 bytes (e.g., >50 chunks), the manifest itself is encrypted under `HKDF(master_file_key, "manifest")` and attached as `encrypted.bin` via `dhc4f:` on the final message!

---

## 5. Streaming Playback, Seeking & URL Refresh

- **Zero-Request Preview:** The encrypted `poster_jpeg_bytes` inside the manifest renders the thumbnail immediately with zero network fetches.
- **No 50-Message / 300-Message Scrollback Failures:**
  - Chunk `(message_id, attachment_id, url)` records are saved in the local encrypted DB on arrival.
  - If an older reel's chunk URLs aren't in local DB, Duhcord fetches consecutive chunk messages in **1 single `GET /channels/{id}/messages?after=<first_chunk_msg_id - 1>&limit=100`** call (never 1 call per chunk!).
  - Expired Discord CDN URLs are refreshed in **1 batched `POST /attachments/refresh-urls`** (up to 50 URLs/call) and cached in memory.
- **Hardened `ReelAssetLoader`:**
  - Strict concurrency cap (`≤ 2` in-flight chunk downloads), cancels abandoned flights on `didCancel`, iterative `while` loop in `service()`, non-fatal speculative prefetch failures, verifies `SHA-256(sealed_i)` + ChaCha20-Poly1305 tag before handing any byte to `AVPlayer`, zeroizes evicted LRU chunk buffers.
  - Uses `seek_table` to translate timeline scrubs directly to byte offsets (fetching only chunk `0` + chunk `K`).
- **Delete Whole Reel:** Right-clicking your own Reel offers **"Delete Entire Video"** (deletes manifest + all chunk `message_id`s politely with bucket pacing) and never offers destructive single-chunk removal.
- **Companion Playback:** Companion registers a custom Tauri byte-range scheme (`duhcord-reel://`) in Rust serving verified, decrypted chunks straight to WebView `<video>` (unlocking `OPEN_VIDEO_H264` and `OPEN_VIDEO_HEVC` in Companion).
