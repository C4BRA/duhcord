#![forbid(unsafe_code)]

use std::{
    fs::{self, OpenOptions},
    io::Write,
    path::{Path, PathBuf},
    sync::Mutex,
    time::{SystemTime, UNIX_EPOCH},
};

use base64::{engine::general_purpose::STANDARD, Engine as _};
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use directories::BaseDirs;
use duhcord_companion_engine::{AccountKeys, Directory};
use keyring::{Entry, Error as KeyringError};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use thiserror::Error;
use zeroize::{Zeroize, Zeroizing};

/// Private messaging v3 is a clean break (spec/PROTOCOL.md §10): a new key-store entry and directory file, so a
/// v3 companion never reads a v2 key or the peer keys it knew under v2.
const SERVICE: &str = "com.duhcord.companion-v3";
const BRIDGE_IDENTITY_ACCOUNT: &str = "bridge-identity";
const DIRECTORY_AAD_PREFIX: &str = "duhcord-companion-directory-v3/";
const NONCE_LENGTH: usize = 24;

#[derive(Debug, Error)]
pub enum StoreError {
    #[error("secure storage is locked: {0}")]
    Locked(String),
    #[error("store I/O failed: {0}")]
    Io(#[from] std::io::Error),
    #[error("store serialization failed: {0}")]
    Serialization(#[from] serde_json::Error),
    #[error("cryptographic operation failed")]
    Crypto,
    #[error("account already exists")]
    AlreadyExists,
    #[error("pairing data is corrupt")]
    PairingsCorrupt,
}

#[derive(Serialize, Deserialize)]
struct KeyringMaterial {
    private_key: String,
    directory_key: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairingRecord {
    pub token_hash: String,
    pub host: String,
    pub user_id: u64,
    pub created_at: u64,
}

#[derive(Default, Serialize, Deserialize)]
struct PairingsFile {
    pairings: Vec<PairingRecord>,
}

pub struct Store {
    config_dir: PathBuf,
    entries: Mutex<std::collections::HashMap<String, Entry>>,
    pairings_lock: Mutex<()>,
}

impl Store {
    pub fn open(config_dir: impl AsRef<Path>) -> Result<Self, StoreError> {
        let config_dir = config_dir.as_ref().to_path_buf();
        create_private_dir(&config_dir)?;
        create_private_dir(&config_dir.join("accounts"))?;
        Ok(Self {
            config_dir,
            entries: Mutex::new(std::collections::HashMap::new()),
            pairings_lock: Mutex::new(()),
        })
    }

    /// Installs the in-memory mock keyring for headless tests and bridge test servers.
    pub fn use_mock_keyring() {
        keyring::set_default_credential_builder(keyring::mock::default_credential_builder());
    }

    /// Writes `bytes` atomically to a private file (`0600` on Unix) via a fresh `O_EXCL` temp file + rename,
    /// avoiding symlink following and crash corruption.
    pub fn write_private_file(path: &Path, bytes: &[u8]) -> Result<(), std::io::Error> {
        let parent = path
            .parent()
            .ok_or_else(|| std::io::Error::other("path has no parent directory"))?;
        create_private_dir(parent)?;
        let file_name = path.file_name().and_then(|n| n.to_str()).unwrap_or("file");
        let mut suffix = [0u8; 8];
        let _ = getrandom::fill(&mut suffix);
        let temp_path = parent.join(format!(
            ".{file_name}.tmp-{}-{}",
            std::process::id(),
            hex(&suffix)
        ));
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let result = (|| -> Result<(), std::io::Error> {
            let mut file = opts.open(&temp_path)?;
            file.write_all(bytes)?;
            file.sync_all()?;
            drop(file);
            fs::rename(&temp_path, path)?;
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(&temp_path);
        }
        result
    }

    /// Loads or creates the persistent 32-byte Ed25519 bridge-identity seed in the OS key store.
    pub fn load_or_create_bridge_key(&self) -> Result<Zeroizing<[u8; 32]>, StoreError> {
        self.with_named_entry(BRIDGE_IDENTITY_ACCOUNT, |entry| {
            match entry.get_password() {
                Ok(encoded) => {
                    let encoded = Zeroizing::new(encoded);
                    decode_key(&encoded)
                }
                Err(KeyringError::NoEntry) => {
                    let mut seed = Zeroizing::new([0u8; 32]);
                    getrandom::fill(&mut *seed).map_err(|_| StoreError::Crypto)?;
                    let encoded = Zeroizing::new(STANDARD.encode(*seed));
                    entry.set_password(&encoded).map_err(locked)?;
                    Ok(seed)
                }
                Err(error) => Err(locked(error)),
            }
        })
    }

    /// Loads or creates the 32-byte Protocol v4 encrypted vault master key for `user_id` in the OS key store.
    /// The keyring stores ONLY these 32 bytes; MLS group states and decrypted history live inside the
    /// AEAD-encrypted `vault-v4-<user_id>.enc` file.
    pub fn load_or_create_v4_master_key(
        &self,
        user_id: u64,
    ) -> Result<Zeroizing<[u8; 32]>, StoreError> {
        let name = format!("v4-master-{user_id}");
        self.with_named_entry(&name, |entry| match entry.get_password() {
            Ok(encoded) => {
                let encoded = Zeroizing::new(encoded);
                decode_key(&encoded)
            }
            Err(KeyringError::NoEntry) => {
                let mut key = Zeroizing::new([0u8; 32]);
                getrandom::fill(&mut *key).map_err(|_| StoreError::Crypto)?;
                let encoded = Zeroizing::new(STANDARD.encode(*key));
                entry.set_password(&encoded).map_err(locked)?;
                Ok(key)
            }
            Err(error) => Err(locked(error)),
        })
    }

    /// Path to the AEAD-encrypted Protocol v4 vault file for `user_id`.
    pub fn v4_vault_path(&self, user_id: u64) -> PathBuf {
        self.config_dir.join(format!("vault-v4-{user_id}.enc"))
    }

    pub fn default_config_dir() -> Result<PathBuf, StoreError> {
        // `spec/BRIDGE.md`: %APPDATA%\DuhcordCompanion, ~/Library/Application Support/DuhcordCompanion,
        // $XDG_CONFIG_HOME/DuhcordCompanion or ~/.config/DuhcordCompanion. (`ProjectDirs` would
        // lowercase the name on Linux and add `\config` on Windows, which plugins can't find.)
        BaseDirs::new()
            .map(|dirs| dirs.config_dir().join("DuhcordCompanion"))
            .ok_or_else(|| StoreError::Io(std::io::Error::other("no config directory available")))
    }

    pub fn load_account(
        &self,
        user_id: u64,
    ) -> Result<Option<(AccountKeys, Directory)>, StoreError> {
        let password = match self.with_entry(user_id, Entry::get_password) {
            Ok(password) => password,
            Err(KeyringError::NoEntry) => return Ok(None),
            Err(error) => return Err(locked(error)),
        };
        let password = Zeroizing::new(password);
        let mut material: KeyringMaterial = serde_json::from_str(&password)
            .map_err(|_| StoreError::Locked("invalid keyring data".to_owned()))?;
        let private_key = decode_key(&material.private_key);
        let directory_key = decode_key(&material.directory_key);
        material.private_key.zeroize();
        material.directory_key.zeroize();
        let private_key = private_key?;
        let directory_key = directory_key?;
        let account = AccountKeys::new(user_id, *private_key, *directory_key);
        let directory = self.load_directory(&account)?;
        Ok(Some((account, directory)))
    }

    pub fn create_account(&self, user_id: u64) -> Result<AccountKeys, StoreError> {
        let account_name = user_id.to_string();
        self.with_named_entry(&account_name, |entry| {
            match entry.get_password() {
                Ok(_) => return Err(StoreError::AlreadyExists),
                Err(KeyringError::NoEntry) => {}
                Err(error) => return Err(locked(error)),
            }
            let mut private_key = Zeroizing::new([0u8; 32]);
            let mut directory_key = Zeroizing::new([0u8; 32]);
            getrandom::fill(&mut *private_key).map_err(|_| StoreError::Crypto)?;
            getrandom::fill(&mut *directory_key).map_err(|_| StoreError::Crypto)?;
            let account = AccountKeys::new(user_id, *private_key, *directory_key);
            let mut material = KeyringMaterial {
                private_key: STANDARD.encode(account.private_key_bytes().as_ref()),
                directory_key: STANDARD.encode(account.directory_key()),
            };
            let password = Zeroizing::new(serde_json::to_string(&material)?);
            material.private_key.zeroize();
            material.directory_key.zeroize();
            entry.set_password(&password).map_err(locked)?;
            Ok(account)
        })
    }

    pub fn save_directory(
        &self,
        account: &AccountKeys,
        directory: &Directory,
    ) -> Result<(), StoreError> {
        let mut nonce = [0u8; NONCE_LENGTH];
        getrandom::fill(&mut nonce).map_err(|_| StoreError::Crypto)?;
        let mut plain = Zeroizing::new(serde_json::to_vec(directory)?);
        let aad = format!("{DIRECTORY_AAD_PREFIX}{}", account.user_id());
        let cipher = XChaCha20Poly1305::new_from_slice(account.directory_key())
            .map_err(|_| StoreError::Crypto)?;
        let ciphertext = cipher
            .encrypt(
                XNonce::from_slice(&nonce),
                Payload {
                    msg: &plain,
                    aad: aad.as_bytes(),
                },
            )
            .map_err(|_| StoreError::Crypto)?;
        plain.zeroize();

        let mut file = Vec::with_capacity(NONCE_LENGTH + ciphertext.len());
        file.extend_from_slice(&nonce);
        file.extend_from_slice(&ciphertext);
        let path = self.directory_path(account.user_id());
        Self::write_private_file(&path, &file)?;
        Ok(())
    }

    pub fn add_pairing(
        &self,
        token: &[u8],
        host: &str,
        user_id: u64,
    ) -> Result<PairingRecord, StoreError> {
        let _guard = self
            .pairings_lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let record = PairingRecord {
            token_hash: hex(&Sha256::digest(token)),
            host: host.to_owned(),
            user_id,
            created_at: now(),
        };
        let mut file = self.read_pairings()?;
        file.pairings
            .retain(|pairing| pairing.host != host || pairing.user_id != user_id);
        file.pairings.push(record.clone());
        self.write_pairings(&file)?;
        Ok(record)
    }

    pub fn has_pairing(&self, token: &[u8], host: &str, user_id: u64) -> Result<bool, StoreError> {
        let _guard = self
            .pairings_lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let expected: [u8; 32] = Sha256::digest(token).into();
        let mut matched = false;
        for pairing in &self.read_pairings()?.pairings {
            if pairing.host == host && pairing.user_id == user_id {
                if let Some(stored) = decode_hex_32(&pairing.token_hash) {
                    if bool::from(stored.ct_eq(&expected)) {
                        matched = true;
                    }
                }
            }
        }
        Ok(matched)
    }

    pub fn pairings(&self) -> Result<Vec<PairingRecord>, StoreError> {
        let _guard = self
            .pairings_lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        Ok(self.read_pairings()?.pairings)
    }

    pub fn revoke_pairing(&self, token_hash: &[u8; 32]) -> Result<bool, StoreError> {
        let _guard = self
            .pairings_lock
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        let mut file = self.read_pairings()?;
        let initial = file.pairings.len();
        file.pairings.retain(|pairing| {
            decode_hex_32(&pairing.token_hash)
                .is_none_or(|stored| !bool::from(stored.ct_eq(token_hash)))
        });
        let changed = file.pairings.len() != initial;
        if changed {
            self.write_pairings(&file)?;
        }
        Ok(changed)
    }

    pub fn pairing_hash(token: &[u8]) -> [u8; 32] {
        Sha256::digest(token).into()
    }

    fn load_directory(&self, account: &AccountKeys) -> Result<Directory, StoreError> {
        let path = self.directory_path(account.user_id());
        let contents = match fs::read(path) {
            Ok(contents) => contents,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                return Ok(Directory::default());
            }
            Err(error) => return Err(error.into()),
        };
        if contents.len() <= NONCE_LENGTH {
            return Err(StoreError::Locked(
                "encrypted directory is truncated".to_owned(),
            ));
        }
        let (nonce, ciphertext) = contents.split_at(NONCE_LENGTH);
        let aad = format!("{DIRECTORY_AAD_PREFIX}{}", account.user_id());
        let cipher = XChaCha20Poly1305::new_from_slice(account.directory_key())
            .map_err(|_| StoreError::Crypto)?;
        let mut plain = Zeroizing::new(
            cipher
                .decrypt(
                    XNonce::from_slice(nonce),
                    Payload {
                        msg: ciphertext,
                        aad: aad.as_bytes(),
                    },
                )
                .map_err(|_| StoreError::Locked("directory authentication failed".to_owned()))?,
        );
        let directory = serde_json::from_slice(&plain)
            .map_err(|_| StoreError::Locked("directory data is corrupt".to_owned()))?;
        plain.zeroize();
        Ok(directory)
    }

    fn directory_path(&self, user_id: u64) -> PathBuf {
        self.config_dir
            .join("accounts")
            .join(format!("{user_id}.v3.dir"))
    }

    fn pairings_path(&self) -> PathBuf {
        self.config_dir.join("pairings.json")
    }

    fn read_pairings(&self) -> Result<PairingsFile, StoreError> {
        let path = self.pairings_path();
        match fs::read(path) {
            Ok(contents) => {
                serde_json::from_slice(&contents).map_err(|_| StoreError::PairingsCorrupt)
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                Ok(PairingsFile::default())
            }
            Err(error) => Err(error.into()),
        }
    }

    fn write_pairings(&self, pairings: &PairingsFile) -> Result<(), StoreError> {
        let serialized = serde_json::to_vec_pretty(pairings)?;
        Self::write_private_file(&self.pairings_path(), &serialized)?;
        Ok(())
    }

    fn with_entry<T>(
        &self,
        user_id: u64,
        operation: impl FnOnce(&Entry) -> Result<T, KeyringError>,
    ) -> Result<T, KeyringError> {
        let account = user_id.to_string();
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !entries.contains_key(&account) {
            let entry = Entry::new(SERVICE, &account)?;
            entries.insert(account.clone(), entry);
        }
        operation(entries.get(&account).expect("entry was inserted"))
    }

    fn with_named_entry<T>(
        &self,
        account: &str,
        operation: impl FnOnce(&Entry) -> Result<T, StoreError>,
    ) -> Result<T, StoreError> {
        let mut entries = self
            .entries
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        if !entries.contains_key(account) {
            let entry = Entry::new(SERVICE, account).map_err(locked)?;
            entries.insert(account.to_owned(), entry);
        }
        operation(entries.get(account).expect("entry was inserted"))
    }
}

fn create_private_dir(path: &Path) -> Result<(), std::io::Error> {
    fs::create_dir_all(path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

fn decode_hex_32(input: &str) -> Option<[u8; 32]> {
    if input.len() != 64 {
        return None;
    }
    let mut out = [0u8; 32];
    for (index, chunk) in input.as_bytes().as_chunks::<2>().0.iter().enumerate() {
        let text = std::str::from_utf8(chunk).ok()?;
        out[index] = u8::from_str_radix(text, 16).ok()?;
    }
    Some(out)
}

fn decode_key(encoded: &str) -> Result<Zeroizing<[u8; 32]>, StoreError> {
    let bytes = Zeroizing::new(
        STANDARD
            .decode(encoded)
            .map_err(|_| StoreError::Locked("invalid keyring data".to_owned()))?,
    );
    if bytes.len() != 32 {
        return Err(StoreError::Locked("invalid keyring data".to_owned()));
    }
    let mut key = Zeroizing::new([0u8; 32]);
    key.copy_from_slice(&bytes);
    Ok(key)
}

fn locked(error: KeyringError) -> StoreError {
    StoreError::Locked(error.to_string())
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs())
        .unwrap_or_default()
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod tests;
