//! Pure-Rust MLS CryptoProvider implementing Hybrid Post-Quantum X-Wing
//! (`ML-KEM-768` FIPS 203 + `X25519`) combined with `ChaCha20-Poly1305`,
//! `HKDF-SHA256`, `SHA-256`, and `Ed25519` (`CipherSuite::ML_KEM_768_X25519`).

use ml_kem::{
    array::Array, Ciphertext, Decapsulate, DecapsulationKey, EncapsulationKey, KeyExport, MlKem768,
    Seed, B32,
};
use mls_rs_core::{
    crypto::{
        CipherSuite, CipherSuiteProvider, CryptoProvider, HpkeCiphertext, HpkePsk, HpkePublicKey,
        HpkeSecretKey, SignaturePublicKey, SignatureSecretKey,
    },
    error::{AnyError, IntoAnyError},
};
use mls_rs_crypto_hpke::{
    context::{ContextR, ContextS},
    dhkem::DhKem,
    hpke::{Hpke, HpkeError},
    kem_combiner::{
        xwing::{CombinedKem, XWingSharedSecretHashInput},
        Error as CombinerError, FixedLengthKemType,
    },
};
use mls_rs_crypto_rustcrypto::{
    aead::Aead,
    ec_signer::{EcSigner, EcSignerError},
    ecdh::Ecdh,
    kdf::Kdf,
    mac::{Hash as MacHash, HashError},
};
use mls_rs_crypto_traits::{
    AeadType, Hash as TraitHash, KdfType, KemId, KemResult, KemType, VariableLengthHash,
};
use sha3::{
    digest::{ExtendableOutput, Update, XofReader},
    Digest, Sha3_256, Shake256,
};
use zeroize::{Zeroize, Zeroizing};

/// Duhcord v4 primary hybrid post-quantum ciphersuite:
/// X-Wing (`ML-KEM-768` + `X25519`) + `ChaCha20-Poly1305` + `SHA-256` + `Ed25519`.
pub const DUHCORD_CIPHER_SUITE: CipherSuite = CipherSuite::ML_KEM_768_X25519;

/// Provisional IANA HPKE KEM identifier for X-Wing (`draft-connolly-cfrg-xwing-kem`).
pub const XWING_KEM_ID: u16 = 0x647a;

/// ML-KEM-768 key and ciphertext sizes (FIPS 203).
pub const MLKEM768_PK_LEN: usize = 1184;
pub const MLKEM768_SK_SEED_LEN: usize = 64;
pub const MLKEM768_CT_LEN: usize = 1088;

/// X25519 key size.
pub const X25519_KEY_LEN: usize = 32;

/// Combined X-Wing sizes.
pub const XWING_PK_LEN: usize = MLKEM768_PK_LEN + X25519_KEY_LEN; // 1216
pub const XWING_SK_LEN: usize = MLKEM768_SK_SEED_LEN + X25519_KEY_LEN; // 96
pub const XWING_CT_LEN: usize = MLKEM768_CT_LEN + X25519_KEY_LEN; // 1120

#[derive(Debug, thiserror::Error)]
pub enum PqProviderError {
    #[error("CSPRNG failure: {0}")]
    Random(String),
    #[error("invalid ML-KEM-768 public key")]
    InvalidMlKemPublicKey,
    #[error("invalid ML-KEM-768 secret seed length: expected {MLKEM768_SK_SEED_LEN}, got {0}")]
    InvalidMlKemSecretLength(usize),
    #[error("invalid ML-KEM-768 ciphertext length: expected {MLKEM768_CT_LEN}, got {0}")]
    InvalidMlKemCiphertextLength(usize),
    #[error("invalid X-Wing public key: {0}")]
    InvalidXWingPublicKey(&'static str),
    #[error(transparent)]
    Combiner(#[from] CombinerError),
    #[error(transparent)]
    Hpke(#[from] HpkeError),
    #[error(transparent)]
    Aead(AnyError),
    #[error(transparent)]
    Kdf(AnyError),
    #[error(transparent)]
    Hash(#[from] HashError),
    #[error(transparent)]
    EcSigner(#[from] EcSignerError),
}

impl IntoAnyError for PqProviderError {
    fn into_dyn_error(self) -> Result<Box<dyn std::error::Error + Send + Sync>, Self> {
        Ok(self.into())
    }
}

/// Pure-Rust FIPS 203 `ML-KEM-768` implementing `mls-rs` `KemType` + `FixedLengthKemType`.
#[derive(Clone, Copy, Debug, Default)]
pub struct MlKem768Kem;

impl MlKem768Kem {
    fn parse_public_key(key: &[u8]) -> Result<EncapsulationKey<MlKem768>, PqProviderError> {
        if key.len() != MLKEM768_PK_LEN {
            return Err(PqProviderError::InvalidMlKemPublicKey);
        }
        let arr: Array<u8, _> =
            Array::try_from(key).map_err(|_| PqProviderError::InvalidMlKemPublicKey)?;
        EncapsulationKey::<MlKem768>::new(&arr).map_err(|_| PqProviderError::InvalidMlKemPublicKey)
    }

    fn keypair_from_seed(
        seed_bytes: &[u8],
    ) -> Result<(HpkeSecretKey, HpkePublicKey), PqProviderError> {
        if seed_bytes.len() != MLKEM768_SK_SEED_LEN {
            return Err(PqProviderError::InvalidMlKemSecretLength(seed_bytes.len()));
        }
        let mut seed_arr: Seed = Array::try_from(seed_bytes)
            .map_err(|_| PqProviderError::InvalidMlKemSecretLength(seed_bytes.len()))?;
        let dk = DecapsulationKey::<MlKem768>::from_seed(seed_arr);
        seed_arr.zeroize();
        let pk_bytes = dk.encapsulation_key().to_bytes();
        let sk = HpkeSecretKey::from(seed_bytes.to_vec());
        let pk = HpkePublicKey::from(pk_bytes.as_slice().to_vec());
        Ok((sk, pk))
    }
}

impl KemType for MlKem768Kem {
    type Error = PqProviderError;

    fn kem_id(&self) -> u16 {
        // FIPS 203 / draft-ietf-hpke-pq ML-KEM-768 provisional KEM ID
        0x0041
    }

    fn generate_deterministic(
        &self,
        seed: &[u8],
    ) -> Result<(HpkeSecretKey, HpkePublicKey), Self::Error> {
        Self::keypair_from_seed(seed)
    }

    fn generate(&self) -> Result<(HpkeSecretKey, HpkePublicKey), Self::Error> {
        let mut seed = Zeroizing::new([0u8; MLKEM768_SK_SEED_LEN]);
        getrandom::fill(seed.as_mut()).map_err(|e| PqProviderError::Random(e.to_string()))?;
        Self::keypair_from_seed(seed.as_slice())
    }

    fn public_key_validate(&self, key: &HpkePublicKey) -> Result<(), Self::Error> {
        let _ = Self::parse_public_key(key.as_ref())?;
        Ok(())
    }

    fn encap(&self, remote_key: &HpkePublicKey) -> Result<KemResult, Self::Error> {
        let ek = Self::parse_public_key(remote_key.as_ref())?;
        let mut m_bytes = Zeroizing::new([0u8; 32]);
        getrandom::fill(m_bytes.as_mut()).map_err(|e| PqProviderError::Random(e.to_string()))?;
        let mut m: B32 = Array::from(*m_bytes);
        let (ct, ss) = ek.encapsulate_deterministic(&m);
        m.zeroize();
        Ok(KemResult::new(
            ss.as_slice().to_vec(),
            ct.as_slice().to_vec(),
        ))
    }

    fn decap(
        &self,
        enc: &[u8],
        secret_key: &HpkeSecretKey,
        _local_public: &HpkePublicKey,
    ) -> Result<Vec<u8>, Self::Error> {
        if enc.len() != MLKEM768_CT_LEN {
            return Err(PqProviderError::InvalidMlKemCiphertextLength(enc.len()));
        }
        if secret_key.len() != MLKEM768_SK_SEED_LEN {
            return Err(PqProviderError::InvalidMlKemSecretLength(secret_key.len()));
        }
        let mut seed_arr: Seed = Array::try_from(secret_key.as_ref())
            .map_err(|_| PqProviderError::InvalidMlKemSecretLength(secret_key.len()))?;
        let dk = DecapsulationKey::<MlKem768>::from_seed(seed_arr);
        seed_arr.zeroize();

        let ct: Ciphertext<MlKem768> = Array::try_from(enc)
            .map_err(|_| PqProviderError::InvalidMlKemCiphertextLength(enc.len()))?;
        let ss = dk.decapsulate(&ct);
        Ok(ss.as_slice().to_vec())
    }

    fn seed_length_for_derive(&self) -> usize {
        MLKEM768_SK_SEED_LEN
    }
}

impl FixedLengthKemType for MlKem768Kem {
    fn public_key_size(&self) -> usize {
        MLKEM768_PK_LEN
    }

    fn secret_key_size(&self) -> usize {
        MLKEM768_SK_SEED_LEN
    }

    fn enc_size(&self) -> usize {
        MLKEM768_CT_LEN
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Sha3_256Hash;

impl TraitHash for Sha3_256Hash {
    type Error = PqProviderError;

    fn hash(&self, input: &[u8]) -> Result<Vec<u8>, Self::Error> {
        Ok(Sha3_256::digest(input).to_vec())
    }
}

#[derive(Clone, Copy, Debug, Default)]
pub struct Shake256VarHash;

impl VariableLengthHash for Shake256VarHash {
    type Error = PqProviderError;

    fn hash(&self, input: &[u8], out_len: usize) -> Result<Vec<u8>, Self::Error> {
        let mut hasher = Shake256::default();
        hasher.update(input);
        let mut reader = hasher.finalize_xof();
        let mut out = vec![0u8; out_len];
        reader.read(&mut out);
        Ok(out)
    }
}

type InnerXWing = CombinedKem<
    MlKem768Kem,
    DhKem<Ecdh, Kdf>,
    Sha3_256Hash,
    Shake256VarHash,
    XWingSharedSecretHashInput,
>;

/// Validated X-Wing (`ML-KEM-768` + `X25519`) hybrid post-quantum KEM.
#[derive(Clone)]
pub struct XWingKem {
    inner: InnerXWing,
    x25519: DhKem<Ecdh, Kdf>,
}

impl XWingKem {
    pub fn new() -> Self {
        let kdf = Kdf::new(CipherSuite::CURVE25519_CHACHA)
            .expect("CURVE25519_CHACHA KDF always available");
        let ecdh = Ecdh::new(CipherSuite::CURVE25519_CHACHA)
            .expect("CURVE25519_CHACHA ECDH always available");
        let kem_id = KemId::DhKemX25519Sha256;
        let x25519 = DhKem::new(ecdh, kdf, kem_id as u16, kem_id.n_secret());
        let inner =
            CombinedKem::new_xwing(MlKem768Kem, x25519.clone(), Sha3_256Hash, Shake256VarHash);
        Self { inner, x25519 }
    }
}

impl Default for XWingKem {
    fn default() -> Self {
        Self::new()
    }
}

impl KemType for XWingKem {
    type Error = PqProviderError;

    fn kem_id(&self) -> u16 {
        XWING_KEM_ID
    }

    fn generate_deterministic(
        &self,
        seed: &[u8],
    ) -> Result<(HpkeSecretKey, HpkePublicKey), Self::Error> {
        Ok(self.inner.generate_deterministic(seed)?)
    }

    fn generate(&self) -> Result<(HpkeSecretKey, HpkePublicKey), Self::Error> {
        Ok(self.inner.generate()?)
    }

    fn public_key_validate(&self, key: &HpkePublicKey) -> Result<(), Self::Error> {
        if key.len() != XWING_PK_LEN {
            return Err(PqProviderError::InvalidXWingPublicKey(
                "wrong combined public key length",
            ));
        }
        let (mlkem_pk, x25519_pk) = key.as_ref().split_at(MLKEM768_PK_LEN);
        MlKem768Kem.public_key_validate(&HpkePublicKey::from(mlkem_pk.to_vec()))?;
        if x25519_pk.iter().all(|&b| b == 0) {
            return Err(PqProviderError::InvalidXWingPublicKey(
                "all-zero X25519 public key",
            ));
        }
        self.x25519
            .public_key_validate(&HpkePublicKey::from(x25519_pk.to_vec()))
            .map_err(|_| PqProviderError::InvalidXWingPublicKey("invalid X25519 public key"))?;
        Ok(())
    }

    fn encap(&self, remote_key: &HpkePublicKey) -> Result<KemResult, Self::Error> {
        self.public_key_validate(remote_key)?;
        Ok(self.inner.encap(remote_key)?)
    }

    fn decap(
        &self,
        enc: &[u8],
        secret_key: &HpkeSecretKey,
        local_public: &HpkePublicKey,
    ) -> Result<Vec<u8>, Self::Error> {
        if enc.len() != XWING_CT_LEN {
            return Err(PqProviderError::InvalidXWingPublicKey(
                "wrong combined ciphertext length",
            ));
        }
        if secret_key.len() != XWING_SK_LEN {
            return Err(PqProviderError::InvalidXWingPublicKey(
                "wrong combined secret key length",
            ));
        }
        Ok(self.inner.decap(enc, secret_key, local_public)?)
    }

    fn seed_length_for_derive(&self) -> usize {
        self.inner.seed_length_for_derive()
    }
}

/// MLS `CipherSuiteProvider` for `CipherSuite::ML_KEM_768_X25519`.
#[derive(Clone)]
pub struct DuhcordCipherSuiteProvider {
    cipher_suite: CipherSuite,
    aead: Aead,
    kdf: Kdf,
    hash: MacHash,
    hpke: Hpke<XWingKem, Kdf, Aead>,
    ec_signer: EcSigner,
}

impl DuhcordCipherSuiteProvider {
    pub fn new() -> Self {
        let base = CipherSuite::CURVE25519_CHACHA;
        let kdf = Kdf::new(base).expect("HKDF-SHA256 available");
        let aead = Aead::new(base).expect("ChaCha20-Poly1305 available");
        let hash = MacHash::new(base).expect("SHA-256 available");
        let ec_signer = EcSigner::new(base).expect("Ed25519 available");
        let hpke = Hpke::new(XWingKem::new(), kdf, Some(aead));
        Self {
            cipher_suite: DUHCORD_CIPHER_SUITE,
            aead,
            kdf,
            hash,
            hpke,
            ec_signer,
        }
    }
}

impl Default for DuhcordCipherSuiteProvider {
    fn default() -> Self {
        Self::new()
    }
}

impl CipherSuiteProvider for DuhcordCipherSuiteProvider {
    type Error = PqProviderError;
    type HpkeContextR = ContextR<Kdf, Aead>;
    type HpkeContextS = ContextS<Kdf, Aead>;

    fn hash(&self, data: &[u8]) -> Result<Vec<u8>, Self::Error> {
        Ok(self.hash.hash(data))
    }

    fn mac(&self, key: &[u8], data: &[u8]) -> Result<Vec<u8>, Self::Error> {
        Ok(self.hash.mac(key, data)?)
    }

    fn aead_seal(
        &self,
        key: &[u8],
        data: &[u8],
        aad: Option<&[u8]>,
        nonce: &[u8],
    ) -> Result<Vec<u8>, Self::Error> {
        self.aead
            .seal(key, data, aad, nonce)
            .map_err(|e| PqProviderError::Aead(e.into_any_error()))
    }

    fn aead_open(
        &self,
        key: &[u8],
        cipher_text: &[u8],
        aad: Option<&[u8]>,
        nonce: &[u8],
    ) -> Result<Zeroizing<Vec<u8>>, Self::Error> {
        self.aead
            .open(key, cipher_text, aad, nonce)
            .map_err(|e| PqProviderError::Aead(e.into_any_error()))
            .map(Zeroizing::new)
    }

    fn aead_key_size(&self) -> usize {
        self.aead.key_size()
    }

    fn aead_nonce_size(&self) -> usize {
        self.aead.nonce_size()
    }

    fn kdf_expand(
        &self,
        prk: &[u8],
        info: &[u8],
        len: usize,
    ) -> Result<Zeroizing<Vec<u8>>, Self::Error> {
        self.kdf
            .expand(prk, info, len)
            .map_err(|e| PqProviderError::Kdf(e.into_any_error()))
            .map(Zeroizing::new)
    }

    fn kdf_extract(&self, salt: &[u8], ikm: &[u8]) -> Result<Zeroizing<Vec<u8>>, Self::Error> {
        self.kdf
            .extract(salt, ikm)
            .map_err(|e| PqProviderError::Kdf(e.into_any_error()))
            .map(Zeroizing::new)
    }

    fn kdf_extract_size(&self) -> usize {
        self.kdf.extract_size()
    }

    fn hpke_seal(
        &self,
        remote_key: &HpkePublicKey,
        info: &[u8],
        aad: Option<&[u8]>,
        pt: &[u8],
    ) -> Result<HpkeCiphertext, Self::Error> {
        Ok(self.hpke.seal(remote_key, info, None, aad, pt)?)
    }

    fn hpke_seal_psk(
        &self,
        remote_key: &HpkePublicKey,
        info: &[u8],
        aad: Option<&[u8]>,
        pt: &[u8],
        psk: HpkePsk<'_>,
    ) -> Result<HpkeCiphertext, Self::Error> {
        Ok(self.hpke.seal(remote_key, info, Some(psk), aad, pt)?)
    }

    fn hpke_open(
        &self,
        ciphertext: &HpkeCiphertext,
        local_secret: &HpkeSecretKey,
        local_public: &HpkePublicKey,
        info: &[u8],
        aad: Option<&[u8]>,
    ) -> Result<Zeroizing<Vec<u8>>, Self::Error> {
        Ok(self
            .hpke
            .open(ciphertext, local_secret, local_public, info, None, aad)?)
    }

    fn hpke_open_psk(
        &self,
        ciphertext: &HpkeCiphertext,
        local_secret: &HpkeSecretKey,
        local_public: &HpkePublicKey,
        info: &[u8],
        aad: Option<&[u8]>,
        psk: HpkePsk<'_>,
    ) -> Result<Zeroizing<Vec<u8>>, Self::Error> {
        Ok(self
            .hpke
            .open(ciphertext, local_secret, local_public, info, Some(psk), aad)?)
    }

    fn hpke_setup_r(
        &self,
        enc: &[u8],
        local_secret: &HpkeSecretKey,
        local_public: &HpkePublicKey,
        info: &[u8],
    ) -> Result<Self::HpkeContextR, Self::Error> {
        Ok(self
            .hpke
            .setup_receiver(enc, local_secret, local_public, info, None)?)
    }

    fn hpke_setup_s(
        &self,
        remote_key: &HpkePublicKey,
        info: &[u8],
    ) -> Result<(Vec<u8>, Self::HpkeContextS), Self::Error> {
        Ok(self.hpke.setup_sender(remote_key, info, None)?)
    }

    fn kem_derive(&self, ikm: &[u8]) -> Result<(HpkeSecretKey, HpkePublicKey), Self::Error> {
        Ok(self.hpke.derive(ikm)?)
    }

    fn kem_generate(&self) -> Result<(HpkeSecretKey, HpkePublicKey), Self::Error> {
        Ok(self.hpke.generate()?)
    }

    fn kem_public_key_validate(&self, key: &HpkePublicKey) -> Result<(), Self::Error> {
        Ok(self.hpke.public_key_validate(key)?)
    }

    fn random_bytes(&self, out: &mut [u8]) -> Result<(), Self::Error> {
        getrandom::fill(out).map_err(|e| PqProviderError::Random(e.to_string()))
    }

    fn cipher_suite(&self) -> CipherSuite {
        self.cipher_suite
    }

    fn sign(&self, secret_key: &SignatureSecretKey, data: &[u8]) -> Result<Vec<u8>, Self::Error> {
        Ok(self.ec_signer.sign(secret_key, data)?)
    }

    fn verify(
        &self,
        public_key: &SignaturePublicKey,
        signature: &[u8],
        data: &[u8],
    ) -> Result<(), Self::Error> {
        Ok(self.ec_signer.verify(public_key, signature, data)?)
    }

    fn signature_key_generate(
        &self,
    ) -> Result<(SignatureSecretKey, SignaturePublicKey), Self::Error> {
        Ok(self.ec_signer.signature_key_generate()?)
    }

    fn signature_key_derive_public(
        &self,
        secret_key: &SignatureSecretKey,
    ) -> Result<SignaturePublicKey, Self::Error> {
        Ok(self.ec_signer.signature_key_derive_public(secret_key)?)
    }
}

/// Top-level `mls-rs` `CryptoProvider` exposing `DUHCORD_CIPHER_SUITE`.
#[derive(Clone, Debug, Default)]
pub struct DuhcordCryptoProvider;

impl DuhcordCryptoProvider {
    pub fn new() -> Self {
        Self
    }
}

impl CryptoProvider for DuhcordCryptoProvider {
    type CipherSuiteProvider = DuhcordCipherSuiteProvider;

    fn supported_cipher_suites(&self) -> Vec<CipherSuite> {
        vec![DUHCORD_CIPHER_SUITE]
    }

    fn cipher_suite_provider(
        &self,
        cipher_suite: CipherSuite,
    ) -> Option<Self::CipherSuiteProvider> {
        (cipher_suite == DUHCORD_CIPHER_SUITE).then(DuhcordCipherSuiteProvider::new)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn xwing_kem_roundtrip_and_deterministic_derive() {
        let kem = XWingKem::new();
        let (sk, pk) = kem.generate().expect("generate");
        assert_eq!(pk.len(), XWING_PK_LEN);
        assert_eq!(sk.len(), XWING_SK_LEN);
        kem.public_key_validate(&pk).expect("valid pk");

        let res = kem.encap(&pk).expect("encap");
        assert_eq!(res.enc.len(), XWING_CT_LEN);
        assert_eq!(res.shared_secret.len(), 32);

        let ss = kem.decap(&res.enc, &sk, &pk).expect("decap");
        assert_eq!(ss, res.shared_secret);

        // Deterministic derivation from 32-byte MLS path secret
        let (dsk1, dpk1) = kem.generate_deterministic(&[0x42u8; 32]).expect("derive1");
        let (dsk2, dpk2) = kem.generate_deterministic(&[0x42u8; 32]).expect("derive2");
        assert_eq!(dsk1.as_ref(), dsk2.as_ref());
        assert_eq!(dpk1.as_ref(), dpk2.as_ref());

        // Reject invalid lengths & all-zero X25519
        assert!(kem
            .public_key_validate(&HpkePublicKey::from(vec![0u8; 10]))
            .is_err());
        let mut bad_pk = pk.as_ref().to_vec();
        bad_pk[MLKEM768_PK_LEN..].fill(0);
        assert!(kem
            .public_key_validate(&HpkePublicKey::from(bad_pk))
            .is_err());
    }

    #[test]
    fn hpke_seal_open_roundtrip() {
        let cs = DuhcordCipherSuiteProvider::new();
        let (sk, pk) = cs.kem_generate().expect("kem_generate");
        let ct = cs
            .hpke_seal(&pk, b"duhcord-info", Some(b"aad"), b"hello quantum world")
            .expect("hpke_seal");
        let pt = cs
            .hpke_open(&ct, &sk, &pk, b"duhcord-info", Some(b"aad"))
            .expect("hpke_open");
        assert_eq!(pt.as_slice(), b"hello quantum world");
    }

    #[test]
    fn ed25519_sign_verify() {
        let cs = DuhcordCipherSuiteProvider::new();
        let (sk, pk) = cs.signature_key_generate().expect("sig gen");
        assert_eq!(cs.signature_key_derive_public(&sk).expect("derive"), pk);
        let sig = cs.sign(&sk, b"message").expect("sign");
        cs.verify(&pk, &sig, b"message").expect("verify");
        assert!(cs.verify(&pk, &sig, b"tampered").is_err());
    }
}
