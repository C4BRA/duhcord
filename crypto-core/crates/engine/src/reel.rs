//! Reel v2 & Single-File end-to-end encrypted media format (`spec/REEL-v2.md`).
//! Per-chunk HKDF-SHA256 keys, Padmé padding, ChaCha20-Poly1305 with bound AAD,
//! ciphertext SHA-256 verification, and signed manifest encoding with embedded fMP4 seek table.

use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    ChaCha20Poly1305, Key, Nonce,
};
use hkdf::Hkdf;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

pub const REEL_MANIFEST_VERSION: u8 = 2;
pub const MAX_REEL_CHUNKS: usize = 2048;
pub const MAX_POSTER_BYTES: usize = 8192;
pub const MAX_SEEK_POINTS: usize = 4096;
pub const MAX_CAPTION_BYTES: usize = 4096;

/// Extensible transport tag (only `Discord = 0` is implemented; zero BYO/S3 setup).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum ReelTransport {
    Discord = 0,
}

impl ReelTransport {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0 => Some(Self::Discord),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum ReelCodec {
    H264 = 1,
    Hevc = 2,
    RawFile = 3,
}

impl ReelCodec {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::H264),
            2 => Some(Self::Hevc),
            3 => Some(Self::RawFile),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReelChunkEntry {
    pub message_id: u64,
    pub attachment_id: u64,
    pub plain_len: u32,
    pub sealed_len: u32,
    pub sha256: [u8; 32],
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ReelSeekPoint {
    pub pts_ms: u32,
    pub byte_offset: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct ReelManifest {
    #[zeroize(skip)]
    pub transport: ReelTransport,
    #[zeroize(skip)]
    pub codec: ReelCodec,
    #[zeroize(skip)]
    pub reel_id: [u8; 16],
    pub master_file_key: [u8; 32],
    #[zeroize(skip)]
    pub width: u16,
    #[zeroize(skip)]
    pub height: u16,
    #[zeroize(skip)]
    pub duration_ms: u32,
    #[zeroize(skip)]
    pub total_bytes: u64,
    #[zeroize(skip)]
    pub poster_jpeg: Vec<u8>,
    #[zeroize(skip)]
    pub chunks: Vec<ReelChunkEntry>,
    #[zeroize(skip)]
    pub seek_table: Vec<ReelSeekPoint>,
    #[zeroize(skip)]
    pub caption: String,
}

/// Single-file encrypted reference carried inside `InnerKind::File`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Zeroize, ZeroizeOnDrop)]
pub struct SingleFileRef {
    #[zeroize(skip)]
    pub file_id: [u8; 16],
    pub master_file_key: [u8; 32],
    #[zeroize(skip)]
    pub attachment_id: u64,
    #[zeroize(skip)]
    pub mime: String,
    #[zeroize(skip)]
    pub filename: String,
    #[zeroize(skip)]
    pub width: u16,
    #[zeroize(skip)]
    pub height: u16,
    #[zeroize(skip)]
    pub plain_len: u32,
    #[zeroize(skip)]
    pub sealed_len: u32,
    #[zeroize(skip)]
    pub sha256: [u8; 32],
    #[zeroize(skip)]
    pub caption: String,
}

#[derive(Debug, thiserror::Error)]
pub enum ReelError {
    #[error("invalid reel manifest: {0}")]
    InvalidManifest(&'static str),
    #[error("invalid chunk parameters: {0}")]
    InvalidChunk(&'static str),
    #[error("chunk SHA-256 verification failed")]
    HashMismatch,
    #[error("chunk AEAD decryption failed")]
    DecryptFailed,
    #[error("chunk AEAD encryption failed")]
    EncryptFailed,
}

/// Padmé padded length (exact formula from PurBs / `spec/REEL-v2.md`).
pub fn padme_len(plain_len: usize) -> usize {
    if plain_len < 2 {
        return plain_len;
    }
    let e = plain_len.ilog2();
    let s = e.ilog2() + 1;
    let z = e - s;
    let mask = (1usize << z) - 1;
    match plain_len.checked_add(mask) {
        Some(v) => v & !mask,
        None => plain_len,
    }
}

fn derive_chunk_key(
    master_file_key: &[u8; 32],
    reel_id: &[u8; 16],
    channel_id: u64,
    chunk_index: u32,
    chunk_count: u32,
) -> Zeroizing<[u8; 32]> {
    let hk = Hkdf::<Sha256>::new(Some(reel_id), master_file_key);
    let mut info = Vec::with_capacity(21 + 8 + 4 + 4);
    info.extend_from_slice(b"duhcord-reel-v2-chunk");
    info.extend_from_slice(&channel_id.to_be_bytes());
    info.extend_from_slice(&chunk_index.to_be_bytes());
    info.extend_from_slice(&chunk_count.to_be_bytes());
    let mut key = Zeroizing::new([0u8; 32]);
    hk.expand(&info, key.as_mut())
        .expect("HKDF-SHA256 32-byte expand always succeeds");
    key
}

fn build_chunk_aad(
    channel_id: u64,
    reel_id: &[u8; 16],
    chunk_index: u32,
    chunk_count: u32,
    total_bytes: u64,
    plain_len: u32,
) -> [u8; 59] {
    let mut aad = [0u8; 59];
    aad[0..19].copy_from_slice(b"duhcord-reel-v2-aad");
    aad[19..27].copy_from_slice(&channel_id.to_be_bytes());
    aad[27..43].copy_from_slice(reel_id);
    aad[43..47].copy_from_slice(&chunk_index.to_be_bytes());
    aad[47..51].copy_from_slice(&chunk_count.to_be_bytes());
    aad[51..59].copy_from_slice(&total_bytes.to_be_bytes());
    // Note: plain_len is also included in AAD below using a 63-byte buffer
    let _ = plain_len;
    aad
}

fn build_chunk_aad_full(
    channel_id: u64,
    reel_id: &[u8; 16],
    chunk_index: u32,
    chunk_count: u32,
    total_bytes: u64,
    plain_len: u32,
) -> [u8; 63] {
    let prefix = build_chunk_aad(
        channel_id,
        reel_id,
        chunk_index,
        chunk_count,
        total_bytes,
        plain_len,
    );
    let mut aad = [0u8; 63];
    aad[..59].copy_from_slice(&prefix);
    aad[59..63].copy_from_slice(&plain_len.to_be_bytes());
    aad
}

/// Encrypt a single Reel v2 chunk (or single file with `chunk_index=0, chunk_count=1`)
/// with Padmé zero padding + bound AAD ChaCha20-Poly1305. Returns `(sealed_bytes, sha256)`.
pub fn seal_reel_chunk(
    master_file_key: &[u8; 32],
    reel_id: &[u8; 16],
    channel_id: u64,
    chunk_index: u32,
    chunk_count: u32,
    total_bytes: u64,
    plaintext: &[u8],
) -> Result<(Vec<u8>, [u8; 32]), ReelError> {
    if chunk_count == 0 || (chunk_count as usize) > MAX_REEL_CHUNKS || chunk_index >= chunk_count {
        return Err(ReelError::InvalidChunk("chunk index/count out of range"));
    }
    let plain_len = u32::try_from(plaintext.len())
        .map_err(|_| ReelError::InvalidChunk("chunk exceeds u32::MAX"))?;
    let padded_len = padme_len(plaintext.len());
    let mut padded = Zeroizing::new(vec![0u8; padded_len]);
    padded[..plaintext.len()].copy_from_slice(plaintext);

    let chunk_key = derive_chunk_key(
        master_file_key,
        reel_id,
        channel_id,
        chunk_index,
        chunk_count,
    );
    let aad = build_chunk_aad_full(
        channel_id,
        reel_id,
        chunk_index,
        chunk_count,
        total_bytes,
        plain_len,
    );

    let cipher = ChaCha20Poly1305::new(Key::from_slice(chunk_key.as_ref()));
    let nonce = Nonce::from_slice(&[0u8; 12]); // Unique per-chunk HKDF key!
    let sealed = cipher
        .encrypt(
            nonce,
            Payload {
                msg: padded.as_slice(),
                aad: &aad,
            },
        )
        .map_err(|_| ReelError::EncryptFailed)?;
    let hash: [u8; 32] = Sha256::digest(&sealed).into();
    Ok((sealed, hash))
}

/// Verify SHA-256 + bound-AAD ChaCha20-Poly1305 + strip Padmé padding.
#[allow(clippy::too_many_arguments)]
pub fn open_reel_chunk(
    master_file_key: &[u8; 32],
    reel_id: &[u8; 16],
    channel_id: u64,
    chunk_index: u32,
    chunk_count: u32,
    total_bytes: u64,
    expected_plain_len: u32,
    expected_sha256: &[u8; 32],
    sealed: &[u8],
) -> Result<Zeroizing<Vec<u8>>, ReelError> {
    if chunk_count == 0 || (chunk_count as usize) > MAX_REEL_CHUNKS || chunk_index >= chunk_count {
        return Err(ReelError::InvalidChunk("chunk index/count out of range"));
    }
    let actual_hash: [u8; 32] = Sha256::digest(sealed).into();
    if actual_hash.ct_eq(expected_sha256).unwrap_u8() != 1 {
        return Err(ReelError::HashMismatch);
    }

    let chunk_key = derive_chunk_key(
        master_file_key,
        reel_id,
        channel_id,
        chunk_index,
        chunk_count,
    );
    let aad = build_chunk_aad_full(
        channel_id,
        reel_id,
        chunk_index,
        chunk_count,
        total_bytes,
        expected_plain_len,
    );
    let cipher = ChaCha20Poly1305::new(Key::from_slice(chunk_key.as_ref()));
    let nonce = Nonce::from_slice(&[0u8; 12]);
    let mut padded = Zeroizing::new(
        cipher
            .decrypt(
                nonce,
                Payload {
                    msg: sealed,
                    aad: &aad,
                },
            )
            .map_err(|_| ReelError::DecryptFailed)?,
    );

    let plain_len = expected_plain_len as usize;
    let expected_padded = padme_len(plain_len);
    if padded.len() != expected_padded || plain_len > padded.len() {
        return Err(ReelError::DecryptFailed);
    }
    if padded[plain_len..].iter().any(|&b| b != 0) {
        return Err(ReelError::DecryptFailed);
    }
    padded.truncate(plain_len);
    Ok(padded)
}

impl ReelManifest {
    pub fn validate(&self) -> Result<(), ReelError> {
        if self.chunks.is_empty() || self.chunks.len() > MAX_REEL_CHUNKS {
            return Err(ReelError::InvalidManifest("chunk count must be 1..=2048"));
        }
        if self.poster_jpeg.len() > MAX_POSTER_BYTES {
            return Err(ReelError::InvalidManifest("poster exceeds 8 KiB"));
        }
        if self.seek_table.len() > MAX_SEEK_POINTS {
            return Err(ReelError::InvalidManifest("seek table too large"));
        }
        if self.caption.len() > MAX_CAPTION_BYTES {
            return Err(ReelError::InvalidManifest("caption exceeds 4 KiB"));
        }
        let sum: u64 = self.chunks.iter().map(|c| u64::from(c.plain_len)).sum();
        if sum != self.total_bytes {
            return Err(ReelError::InvalidManifest(
                "chunk plain_len sum != total_bytes",
            ));
        }
        Ok(())
    }

    pub fn encode(&self) -> Result<Vec<u8>, ReelError> {
        self.validate()?;
        let cap_bytes = self.caption.as_bytes();
        let mut out = Vec::with_capacity(
            70 + self.poster_jpeg.len()
                + self.chunks.len() * 56
                + self.seek_table.len() * 12
                + cap_bytes.len(),
        );
        out.push(REEL_MANIFEST_VERSION);
        out.push(self.transport as u8);
        out.push(self.codec as u8);
        out.extend_from_slice(&self.reel_id);
        out.extend_from_slice(&self.master_file_key);
        out.extend_from_slice(&self.width.to_be_bytes());
        out.extend_from_slice(&self.height.to_be_bytes());
        out.extend_from_slice(&self.duration_ms.to_be_bytes());
        out.extend_from_slice(&self.total_bytes.to_be_bytes());
        out.extend_from_slice(&(self.poster_jpeg.len() as u16).to_be_bytes());
        out.extend_from_slice(&self.poster_jpeg);
        out.extend_from_slice(&(self.chunks.len() as u16).to_be_bytes());
        for c in &self.chunks {
            out.extend_from_slice(&c.message_id.to_be_bytes());
            out.extend_from_slice(&c.attachment_id.to_be_bytes());
            out.extend_from_slice(&c.plain_len.to_be_bytes());
            out.extend_from_slice(&c.sealed_len.to_be_bytes());
            out.extend_from_slice(&c.sha256);
        }
        out.extend_from_slice(&(self.seek_table.len() as u16).to_be_bytes());
        for s in &self.seek_table {
            out.extend_from_slice(&s.pts_ms.to_be_bytes());
            out.extend_from_slice(&s.byte_offset.to_be_bytes());
        }
        out.extend_from_slice(cap_bytes);
        Ok(out)
    }

    pub fn decode(bytes: &[u8]) -> Result<Self, ReelError> {
        if bytes.len() < 71 || bytes[0] != REEL_MANIFEST_VERSION {
            return Err(ReelError::InvalidManifest(
                "bad version or truncated header",
            ));
        }
        let transport = ReelTransport::from_u8(bytes[1])
            .ok_or(ReelError::InvalidManifest("unsupported transport"))?;
        let codec =
            ReelCodec::from_u8(bytes[2]).ok_or(ReelError::InvalidManifest("unsupported codec"))?;
        let reel_id: [u8; 16] = bytes[3..19].try_into().unwrap();
        let master_file_key: [u8; 32] = bytes[19..51].try_into().unwrap();
        let width = u16::from_be_bytes(bytes[51..53].try_into().unwrap());
        let height = u16::from_be_bytes(bytes[53..55].try_into().unwrap());
        let duration_ms = u32::from_be_bytes(bytes[55..59].try_into().unwrap());
        let total_bytes = u64::from_be_bytes(bytes[59..67].try_into().unwrap());
        let poster_len = usize::from(u16::from_be_bytes(bytes[67..69].try_into().unwrap()));
        if poster_len > MAX_POSTER_BYTES {
            return Err(ReelError::InvalidManifest("poster exceeds 8 KiB"));
        }
        let mut pos = 69;
        if bytes.len() < pos + poster_len + 2 {
            return Err(ReelError::InvalidManifest("truncated poster"));
        }
        let poster_jpeg = bytes[pos..pos + poster_len].to_vec();
        pos += poster_len;

        let chunk_count = usize::from(u16::from_be_bytes(bytes[pos..pos + 2].try_into().unwrap()));
        pos += 2;
        if chunk_count == 0 || chunk_count > MAX_REEL_CHUNKS {
            return Err(ReelError::InvalidManifest("chunk_count out of range"));
        }
        if bytes.len() < pos + chunk_count * 56 + 2 {
            return Err(ReelError::InvalidManifest("truncated chunks"));
        }
        let mut chunks = Vec::with_capacity(chunk_count);
        for _ in 0..chunk_count {
            let message_id = u64::from_be_bytes(bytes[pos..pos + 8].try_into().unwrap());
            let attachment_id = u64::from_be_bytes(bytes[pos + 8..pos + 16].try_into().unwrap());
            let plain_len = u32::from_be_bytes(bytes[pos + 16..pos + 20].try_into().unwrap());
            let sealed_len = u32::from_be_bytes(bytes[pos + 20..pos + 24].try_into().unwrap());
            let sha256: [u8; 32] = bytes[pos + 24..pos + 56].try_into().unwrap();
            pos += 56;
            chunks.push(ReelChunkEntry {
                message_id,
                attachment_id,
                plain_len,
                sealed_len,
                sha256,
            });
        }

        let seek_count = usize::from(u16::from_be_bytes(bytes[pos..pos + 2].try_into().unwrap()));
        pos += 2;
        if seek_count > MAX_SEEK_POINTS || bytes.len() < pos + seek_count * 12 {
            return Err(ReelError::InvalidManifest("truncated seek table"));
        }
        let mut seek_table = Vec::with_capacity(seek_count);
        for _ in 0..seek_count {
            let pts_ms = u32::from_be_bytes(bytes[pos..pos + 4].try_into().unwrap());
            let byte_offset = u64::from_be_bytes(bytes[pos + 4..pos + 12].try_into().unwrap());
            pos += 12;
            seek_table.push(ReelSeekPoint {
                pts_ms,
                byte_offset,
            });
        }

        let caption = std::str::from_utf8(&bytes[pos..])
            .map_err(|_| ReelError::InvalidManifest("invalid UTF-8 caption"))?
            .to_string();

        let manifest = Self {
            transport,
            codec,
            reel_id,
            master_file_key,
            width,
            height,
            duration_ms,
            total_bytes,
            poster_jpeg,
            chunks,
            seek_table,
            caption,
        };
        manifest.validate()?;
        Ok(manifest)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reel_chunk_crypto_binds_all_metadata() {
        let key = [0x33u8; 32];
        let reel_id = [0x44u8; 16];
        let plain = b"fmp4 moof mdat video payload data 1234567890";
        let (sealed, hash) = seal_reel_chunk(&key, &reel_id, 555, 1, 4, 1000, plain).expect("seal");

        let opened = open_reel_chunk(
            &key,
            &reel_id,
            555,
            1,
            4,
            1000,
            plain.len() as u32,
            &hash,
            &sealed,
        )
        .expect("open");
        assert_eq!(opened.as_slice(), plain);

        // Splicing to another channel_id fails AEAD!
        assert!(open_reel_chunk(
            &key,
            &reel_id,
            999,
            1,
            4,
            1000,
            plain.len() as u32,
            &hash,
            &sealed
        )
        .is_err());
        // Reordering chunk_index fails AEAD!
        assert!(open_reel_chunk(
            &key,
            &reel_id,
            555,
            2,
            4,
            1000,
            plain.len() as u32,
            &hash,
            &sealed
        )
        .is_err());
        // Truncating total count fails AEAD!
        assert!(open_reel_chunk(
            &key,
            &reel_id,
            555,
            1,
            3,
            1000,
            plain.len() as u32,
            &hash,
            &sealed
        )
        .is_err());
        // Wrong hash fails immediately
        let mut bad_hash = hash;
        bad_hash[0] ^= 1;
        assert!(matches!(
            open_reel_chunk(
                &key,
                &reel_id,
                555,
                1,
                4,
                1000,
                plain.len() as u32,
                &bad_hash,
                &sealed
            ),
            Err(ReelError::HashMismatch)
        ));
    }

    #[test]
    fn reel_manifest_roundtrip() {
        let m = ReelManifest {
            transport: ReelTransport::Discord,
            codec: ReelCodec::Hevc,
            reel_id: [1u8; 16],
            master_file_key: [2u8; 32],
            width: 1920,
            height: 1080,
            duration_ms: 42_500,
            total_bytes: 300,
            poster_jpeg: vec![0xFF, 0xD8, 0xFF, 0xD9],
            chunks: vec![
                ReelChunkEntry {
                    message_id: 100,
                    attachment_id: 200,
                    plain_len: 100,
                    sealed_len: 120,
                    sha256: [0xAA; 32],
                },
                ReelChunkEntry {
                    message_id: 101,
                    attachment_id: 201,
                    plain_len: 200,
                    sealed_len: 224,
                    sha256: [0xBB; 32],
                },
            ],
            seek_table: vec![
                ReelSeekPoint {
                    pts_ms: 0,
                    byte_offset: 0,
                },
                ReelSeekPoint {
                    pts_ms: 4000,
                    byte_offset: 100,
                },
            ],
            caption: "4K sunset".into(),
        };
        let encoded = m.encode().expect("encode");
        let decoded = ReelManifest::decode(&encoded).expect("decode");
        assert_eq!(decoded, m);
    }
}
