//! Wire carriers (`dhc4:`, `dhc4a:`, `dhc4f:`), frame dispatch tags (`0x41..0x47`),
//! and inner encrypted application message framing (with CRIME/BREACH-safe inner compression).

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use flate2::{read::DeflateDecoder, write::DeflateEncoder, Compression};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::io::{Read, Write};
use subtle::ConstantTimeEq;

/// Wire carrier prefixes (no self-identifying Duhcord URL banner).
pub const PREFIX_DENSE_TEXT: &str = "dhc4:";
pub const PREFIX_ASCII85: &str = "dhc4a:";
pub const PREFIX_ATTACHMENT: &str = "dhc4f:";

/// Maximum UTF-16 code units in a standard Discord message.
pub const MAX_DISCORD_UTF16: usize = 2000;

/// Maximum raw frame bytes that fit in a single `dhc4:` DenseText message (with prefix).
/// `(2000 - 5) = 1995` UTF-16 chars * 15 / 8 = 3740 bytes.
pub const MAX_DENSE_TEXT_BYTES: usize = 3740;

/// Maximum raw frame bytes that fit in a single `dhc4a:` ASCII85 message (with prefix).
/// `(2000 - 6) = 1994` chars -> floor(1994 / 5) * 4 + 3 = 1595 bytes.
pub const MAX_ASCII85_BYTES: usize = 1595;

/// Upper bound for decompressed inner application payload (blocks zip-bombs).
pub const MAX_INNER_UNCOMPRESSED: usize = 2 * 1024 * 1024;

/// Inner application payload format version.
pub const INNER_VERSION: u8 = 1;

/// Flag bit indicating raw DEFLATE compression inside the encrypted payload.
pub const INNER_FLAG_COMPRESSED: u8 = 1 << 0;

/// 85-character printable ASCII alphabet with ZERO Discord markdown/mention/URL triggers.
/// Excludes space, `*`, `_`, `~`, `` ` ``, `|`, `\`, `<`, `>`, `:`.
const ASCII85_ALPHABET: &[u8; 85] =
    b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz!\"#$%&'()+,-./;=?@[]^{}";

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum CarrierMode {
    DenseText = 0,
    Ascii85 = 1,
    Attachment = 2,
}

impl CarrierMode {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0 => Some(Self::DenseText),
            1 => Some(Self::Ascii85),
            2 => Some(Self::Attachment),
            _ => None,
        }
    }
}

/// First byte of every decoded v4 wire frame.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum FrameKind {
    MlsPrivateMessage = 0x41,
    KeyPackage = 0x42,
    Commit = 0x43,
    Welcome = 0x44,
    ChannelCheckpoint = 0x45,
    SyncRequest = 0x46,
    GuildChannelMessage = 0x47,
}

impl FrameKind {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            0x41 => Some(Self::MlsPrivateMessage),
            0x42 => Some(Self::KeyPackage),
            0x43 => Some(Self::Commit),
            0x44 => Some(Self::Welcome),
            0x45 => Some(Self::ChannelCheckpoint),
            0x46 => Some(Self::SyncRequest),
            0x47 => Some(Self::GuildChannelMessage),
            _ => None,
        }
    }
}

/// Output of encoding a v4 frame for Discord transmission.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EncodedCarrier {
    pub content: String,
    /// When `Some`, must be uploaded as a single `encrypted.bin` attachment alongside `content`.
    pub attachment: Option<Vec<u8>>,
}

/// Encode a v4 frame using the requested carrier, falling back to `dhc4f:` attachment carrier
/// automatically when the payload exceeds the selected text carrier's 2000-char capacity.
pub fn encode_carrier(mode: CarrierMode, kind: FrameKind, payload: &[u8]) -> EncodedCarrier {
    let mut raw = Vec::with_capacity(1 + payload.len());
    raw.push(kind as u8);
    raw.extend_from_slice(payload);

    match mode {
        CarrierMode::DenseText if raw.len() <= MAX_DENSE_TEXT_BYTES => {
            let encoded = encode_dense_text(&raw);
            let content = format!("{PREFIX_DENSE_TEXT}{encoded}");
            debug_assert!(content.encode_utf16().count() <= MAX_DISCORD_UTF16);
            EncodedCarrier {
                content,
                attachment: None,
            }
        }
        CarrierMode::Ascii85 if raw.len() <= MAX_ASCII85_BYTES => {
            let encoded = encode_ascii85(&raw);
            let content = format!("{PREFIX_ASCII85}{encoded}");
            debug_assert!(content.encode_utf16().count() <= MAX_DISCORD_UTF16);
            EncodedCarrier {
                content,
                attachment: None,
            }
        }
        _ => {
            let digest = Sha256::digest(&raw);
            let hash_b64 = URL_SAFE_NO_PAD.encode(digest);
            EncodedCarrier {
                content: format!("{PREFIX_ATTACHMENT}{hash_b64}"),
                attachment: Some(raw),
            }
        }
    }
}

/// Result of inspecting a Discord message's content for a v4 carrier.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodedCarrier {
    /// Complete frame decoded directly from message content (or verified against provided attachment).
    Frame { kind: FrameKind, payload: Vec<u8> },
    /// Message uses `dhc4f:<sha256>` carrier and requires fetching the `encrypted.bin` attachment.
    NeedsAttachment { expected_sha256: [u8; 32] },
}

/// Inspect a Discord message's text content (and optional fetched attachment bytes).
/// Returns `None` for normal plaintext messages or malformed/non-canonical carriers.
pub fn decode_carrier(content: &str, attachment: Option<&[u8]>) -> Option<DecodedCarrier> {
    let trimmed = content.trim();
    if let Some(rest) = trimmed.strip_prefix(PREFIX_DENSE_TEXT) {
        let raw = decode_dense_text(rest)?;
        let (&tag, payload) = raw.split_first()?;
        let kind = FrameKind::from_u8(tag)?;
        return Some(DecodedCarrier::Frame {
            kind,
            payload: payload.to_vec(),
        });
    }
    if let Some(rest) = trimmed.strip_prefix(PREFIX_ASCII85) {
        let raw = decode_ascii85(rest)?;
        let (&tag, payload) = raw.split_first()?;
        let kind = FrameKind::from_u8(tag)?;
        return Some(DecodedCarrier::Frame {
            kind,
            payload: payload.to_vec(),
        });
    }
    if let Some(rest) = trimmed.strip_prefix(PREFIX_ATTACHMENT) {
        let hash_bytes = URL_SAFE_NO_PAD.decode(rest).ok()?;
        let expected_sha256: [u8; 32] = hash_bytes.try_into().ok()?;
        let Some(bytes) = attachment else {
            return Some(DecodedCarrier::NeedsAttachment { expected_sha256 });
        };
        let actual: [u8; 32] = Sha256::digest(bytes).into();
        if actual.ct_eq(&expected_sha256).unwrap_u8() != 1 {
            return None;
        }
        let (&tag, payload) = bytes.split_first()?;
        let kind = FrameKind::from_u8(tag)?;
        return Some(DecodedCarrier::Frame {
            kind,
            payload: payload.to_vec(),
        });
    }
    None
}

/// Returns `true` if the Discord message content starts with any v4 carrier prefix.
pub fn is_v4_carrier(content: &str) -> bool {
    let trimmed = content.trim();
    trimmed.starts_with(PREFIX_DENSE_TEXT)
        || trimmed.starts_with(PREFIX_ASCII85)
        || trimmed.starts_with(PREFIX_ATTACHMENT)
}

// ---------------------------------------------------------------------------
// Canonical DenseText (15 bits / BMP UTF-16 char)
// ---------------------------------------------------------------------------

pub fn encode_dense_text(bytes: &[u8]) -> String {
    let mut output = String::with_capacity((bytes.len() * 8).div_ceil(15) + 1);
    let mut accumulator = 0u32;
    let mut bits = 0u32;

    for &byte in bytes {
        accumulator = (accumulator << 8) | u32::from(byte);
        bits += 8;
        while bits >= 15 {
            bits -= 15;
            output.push(dense_char((accumulator >> bits) & 0x7fff));
        }
        accumulator &= (1 << bits) - 1;
    }

    if bits > 7 {
        output.push(dense_char((accumulator << (15 - bits)) & 0x7fff));
    } else if bits > 0 {
        let tail = 0xc040 + ((accumulator << (7 - bits)) & 0x7f);
        output.push(char::from_u32(tail).expect("valid BMP Hangul codepoint"));
    }

    output
}

/// Strictly canonical DenseText decoder: rejects unknown scalars, misplaced tails,
/// nonzero leftover padding bits, and any non-canonical representation.
pub fn decode_dense_text(text: &str) -> Option<Vec<u8>> {
    let scalars: Vec<char> = text.chars().collect();
    let mut output = Vec::with_capacity(scalars.len() * 15 / 8);
    let mut accumulator = 0u32;
    let mut bits = 0u32;

    for (index, &scalar) in scalars.iter().enumerate() {
        let code = scalar as u32;
        let value = match code {
            0x3400..=0x4dbf => code - 0x3400,
            0x4e00..=0x9fff => code - 0x4e00 + 6592,
            0xac00..=0xc03f => code - 0xac00 + 27584,
            0xc040..=0xc0bf if index + 1 == scalars.len() => {
                accumulator = (accumulator << 7) | (code - 0xc040);
                bits += 7;
                while bits >= 8 {
                    bits -= 8;
                    output.push((accumulator >> bits) as u8);
                }
                accumulator &= (1 << bits) - 1;
                if accumulator != 0 {
                    return None;
                }
                // Canonical bijection check
                return (encode_dense_text(&output) == text).then_some(output);
            }
            _ => return None,
        };

        accumulator = (accumulator << 15) | value;
        bits += 15;
        while bits >= 8 {
            bits -= 8;
            output.push((accumulator >> bits) as u8);
        }
        accumulator &= (1 << bits) - 1;
    }

    if accumulator != 0 {
        return None;
    }
    (encode_dense_text(&output) == text).then_some(output)
}

fn dense_char(value: u32) -> char {
    let scalar = match value {
        0..=6591 => 0x3400 + value,
        6592..=27583 => 0x4e00 + value - 6592,
        _ => 0xac00 + value - 27584,
    };
    char::from_u32(scalar).expect("valid BMP CJK/Hangul codepoint")
}

// ---------------------------------------------------------------------------
// Canonical ASCII-safe Base85 (`dhc4a:`)
// ---------------------------------------------------------------------------

pub fn encode_ascii85(bytes: &[u8]) -> String {
    let full_chunks = bytes.len() / 4;
    let rem = bytes.len() % 4;
    let mut out = String::with_capacity(full_chunks * 5 + if rem == 0 { 0 } else { rem + 1 });

    for chunk in bytes.as_chunks::<4>().0 {
        let mut val = u32::from_be_bytes(*chunk);
        let mut digits = [0u8; 5];
        for slot in digits.iter_mut().rev() {
            *slot = ASCII85_ALPHABET[(val % 85) as usize];
            val /= 85;
        }
        out.push_str(std::str::from_utf8(&digits).expect("ASCII"));
    }

    if rem > 0 {
        let mut buf = [0u8; 4];
        buf[..rem].copy_from_slice(&bytes[full_chunks * 4..]);
        let mut val = u32::from_be_bytes(buf);
        let mut digits = [0u8; 5];
        for slot in digits.iter_mut().rev() {
            *slot = ASCII85_ALPHABET[(val % 85) as usize];
            val /= 85;
        }
        out.push_str(std::str::from_utf8(&digits[..rem + 1]).expect("ASCII"));
    }

    out
}

pub fn decode_ascii85(text: &str) -> Option<Vec<u8>> {
    if !text.is_ascii() {
        return None;
    }
    let bytes = text.as_bytes();
    let rem = bytes.len() % 5;
    if rem == 1 {
        return None;
    }

    let mut lut = [0xFFu8; 128];
    for (idx, &ch) in ASCII85_ALPHABET.iter().enumerate() {
        lut[ch as usize] = idx as u8;
    }

    let full_blocks = bytes.len() / 5;
    let out_len = full_blocks * 4 + if rem == 0 { 0 } else { rem - 1 };
    let mut out = Vec::with_capacity(out_len);

    for block in bytes.as_chunks::<5>().0 {
        let mut acc: u64 = 0;
        for &ch in block {
            let d = lut[ch as usize];
            if d == 0xFF {
                return None;
            }
            acc = acc * 85 + u64::from(d);
        }
        if acc > u64::from(u32::MAX) {
            return None;
        }
        out.extend_from_slice(&(acc as u32).to_be_bytes());
    }

    if rem > 0 {
        let tail = &bytes[full_blocks * 5..];
        let mut padded = [ASCII85_ALPHABET[84]; 5];
        padded[..rem].copy_from_slice(tail);
        let mut acc: u64 = 0;
        for &ch in &padded {
            let d = lut[ch as usize];
            if d == 0xFF {
                return None;
            }
            acc = acc * 85 + u64::from(d);
        }
        if acc > u64::from(u32::MAX) {
            return None;
        }
        let decoded = (acc as u32).to_be_bytes();
        out.extend_from_slice(&decoded[..rem - 1]);
    }

    // Strict canonicality check (rejects non-canonical trailing partial block encodings)
    (encode_ascii85(&out) == text).then_some(out)
}

// ---------------------------------------------------------------------------
// Inner Application Payload (strictly inside MLS/Guild AEAD ciphertext)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[repr(u8)]
pub enum InnerKind {
    Text = 1,
    Edit = 2,
    Delete = 3,
    File = 4,
    ReelManifest = 5,
    Reaction = 6,
}

impl InnerKind {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::Text),
            2 => Some(Self::Edit),
            3 => Some(Self::Delete),
            4 => Some(Self::File),
            5 => Some(Self::ReelManifest),
            6 => Some(Self::Reaction),
            _ => None,
        }
    }
}

/// Encrypted application message envelope.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct InnerEnvelope {
    pub kind: InnerKind,
    pub sent_at: u32,
    pub thread_id: u64,
    pub body: Vec<u8>,
}

impl InnerEnvelope {
    /// Serialize the inner envelope. Compression is strictly inside AEAD ciphertext and is
    /// disabled for short payloads (<256 B) or messages containing quoted reply text (CRIME/BREACH defense).
    pub fn encode(&self, has_quoted_reply: bool) -> Vec<u8> {
        let mut flags = 0u8;
        let payload = if !has_quoted_reply && self.body.len() >= 256 {
            let mut encoder = DeflateEncoder::new(Vec::new(), Compression::default());
            if encoder.write_all(&self.body).is_ok() {
                if let Ok(compressed) = encoder.finish() {
                    if compressed.len() < self.body.len() {
                        flags |= INNER_FLAG_COMPRESSED;
                        compressed
                    } else {
                        self.body.clone()
                    }
                } else {
                    self.body.clone()
                }
            } else {
                self.body.clone()
            }
        } else {
            self.body.clone()
        };

        let mut out = Vec::with_capacity(15 + payload.len());
        out.push(INNER_VERSION);
        out.push(self.kind as u8);
        out.push(flags);
        out.extend_from_slice(&self.sent_at.to_be_bytes());
        out.extend_from_slice(&self.thread_id.to_be_bytes());
        out.extend_from_slice(&payload);
        out
    }

    pub fn decode(bytes: &[u8]) -> Option<Self> {
        if bytes.len() < 15 {
            return None;
        }
        if bytes[0] != INNER_VERSION {
            return None;
        }
        let kind = InnerKind::from_u8(bytes[1])?;
        let flags = bytes[2];
        if flags & !INNER_FLAG_COMPRESSED != 0 {
            return None;
        }
        let sent_at = u32::from_be_bytes(bytes[3..7].try_into().ok()?);
        let thread_id = u64::from_be_bytes(bytes[7..15].try_into().ok()?);
        let raw_body = &bytes[15..];

        let body = if flags & INNER_FLAG_COMPRESSED != 0 {
            let mut decoder = DeflateDecoder::new(raw_body);
            let mut limited = decoder.by_ref().take((MAX_INNER_UNCOMPRESSED + 1) as u64);
            let mut out = Vec::new();
            limited.read_to_end(&mut out).ok()?;
            if out.len() > MAX_INNER_UNCOMPRESSED {
                return None;
            }
            out
        } else {
            if raw_body.len() > MAX_INNER_UNCOMPRESSED {
                return None;
            }
            raw_body.to_vec()
        };

        Some(Self {
            kind,
            sent_at,
            thread_id,
            body,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dense_text_roundtrip_all_lengths_and_canonical_rejection() {
        for len in 0..64 {
            let data: Vec<u8> = (0..len).map(|i| (i * 37 + 13) as u8).collect();
            let enc = encode_dense_text(&data);
            assert_eq!(decode_dense_text(&enc).as_deref(), Some(data.as_slice()));
        }
        // Reject non-zero leftover bit in tail char (1 byte = 8 bits -> 1st char 0x3400 + ...? Actually 1 byte = 8 bits -> >7 -> single 15-bit char with 7 trailing zero bits!)
        let one = encode_dense_text(&[0xAB]);
        let mut chars: Vec<char> = one.chars().collect();
        assert_eq!(chars.len(), 1);
        // Flip lowest padding bit
        chars[0] = char::from_u32(chars[0] as u32 + 1).unwrap();
        let tampered: String = chars.into_iter().collect();
        assert!(decode_dense_text(&tampered).is_none());
    }

    #[test]
    fn ascii85_roundtrip_safe_alphabet_and_canonical_rejection() {
        for len in 0..64 {
            let data: Vec<u8> = (0..len).map(|i| (i * 73 + 5) as u8).collect();
            let enc = encode_ascii85(&data);
            assert!(enc.is_ascii());
            for forbidden in [' ', '*', '_', '~', '`', '|', '\\', '<', '>', ':'] {
                assert!(
                    !enc.contains(forbidden),
                    "forbidden char {forbidden} in {enc}"
                );
            }
            assert_eq!(decode_ascii85(&enc).as_deref(), Some(data.as_slice()));
        }
        assert!(decode_ascii85("A").is_none()); // rem == 1 impossible
        assert!(decode_ascii85("}}}}}").is_none()); // > u32::MAX
    }

    #[test]
    fn carrier_auto_fallback_and_attachment_hash_verification() {
        let small = vec![0x11u8; 100];
        let c = encode_carrier(CarrierMode::DenseText, FrameKind::MlsPrivateMessage, &small);
        assert!(c.content.starts_with(PREFIX_DENSE_TEXT));
        assert!(c.attachment.is_none());
        assert_eq!(
            decode_carrier(&c.content, None),
            Some(DecodedCarrier::Frame {
                kind: FrameKind::MlsPrivateMessage,
                payload: small
            })
        );

        let big = vec![0x22u8; 4000];
        let c_big = encode_carrier(CarrierMode::DenseText, FrameKind::Welcome, &big);
        assert!(c_big.content.starts_with(PREFIX_ATTACHMENT));
        let att = c_big.attachment.as_ref().expect("attachment fallback");
        assert!(matches!(
            decode_carrier(&c_big.content, None),
            Some(DecodedCarrier::NeedsAttachment { .. })
        ));
        assert_eq!(
            decode_carrier(&c_big.content, Some(att)),
            Some(DecodedCarrier::Frame {
                kind: FrameKind::Welcome,
                payload: big
            })
        );
        // Tampered attachment fails SHA-256 verification
        let mut tampered = att.clone();
        tampered[5] ^= 1;
        assert!(decode_carrier(&c_big.content, Some(&tampered)).is_none());
    }

    #[test]
    fn inner_envelope_compression_crime_guard() {
        let repeated = "hello private world ".repeat(40).into_bytes();
        let env = InnerEnvelope {
            kind: InnerKind::Text,
            sent_at: 1_700_000_000,
            thread_id: 999,
            body: repeated.clone(),
        };
        let compressed = env.encode(false);
        assert_ne!(compressed[2] & INNER_FLAG_COMPRESSED, 0);
        assert!(compressed.len() < repeated.len());
        assert_eq!(InnerEnvelope::decode(&compressed), Some(env.clone()));

        // Quoted reply MUST NOT compress (CRIME/BREACH defense)
        let uncompressed = env.encode(true);
        assert_eq!(uncompressed[2] & INNER_FLAG_COMPRESSED, 0);
        assert_eq!(InnerEnvelope::decode(&uncompressed), Some(env));
    }
}
