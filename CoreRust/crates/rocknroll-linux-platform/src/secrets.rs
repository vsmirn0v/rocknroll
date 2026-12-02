use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, AES_256_GCM};
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};
use thiserror::Error;
use zbus::zvariant::{OwnedObjectPath, Value};

#[derive(Debug, Error)]
pub enum SecretStoreError {
    #[error("Secret Service D-Bus error: {0}")]
    DBus(String),
    #[error("Vault I/O error: {0}")]
    Io(#[from] std::io::Error),
    #[error("Vault serialization error: {0}")]
    Json(#[from] serde_json::Error),
    #[error("Vault encryption/decryption failed")]
    Crypto,
}

/// Encrypted `0600` local fallback vault used automatically when `org.freedesktop.secrets`
/// is absent (e.g. minimal Wayland/X11 tiling WMs or headless test containers).
#[derive(Debug, Serialize, Deserialize)]
struct EncryptedVaultFile {
    nonce_b64: String,
    ciphertext_b64: String,
}

pub struct LocalEncryptedSecretVault {
    path: PathBuf,
    key_bytes: [u8; 32],
}

impl LocalEncryptedSecretVault {
    pub fn open(path: impl Into<PathBuf>, machine_binding: &str) -> Self {
        let mut h = Sha256::new();
        h.update(b"rocknroll-linux-local-vault-v1:");
        h.update(machine_binding.as_bytes());
        let digest = h.finalize();
        let mut key_bytes = [0u8; 32];
        key_bytes.copy_from_slice(&digest);
        Self {
            path: path.into(),
            key_bytes,
        }
    }

    pub fn get(&self, key: &str) -> Result<Option<String>, SecretStoreError> {
        let map = self.load_map()?;
        Ok(map.get(key).cloned())
    }

    pub fn set(&self, key: &str, value: &str) -> Result<(), SecretStoreError> {
        let mut map = self.load_map()?;
        map.insert(key.to_string(), value.to_string());
        self.save_map(&map)
    }

    pub fn delete(&self, key: &str) -> Result<(), SecretStoreError> {
        let mut map = self.load_map()?;
        map.remove(key);
        self.save_map(&map)
    }

    fn load_map(&self) -> Result<BTreeMap<String, String>, SecretStoreError> {
        if !self.path.exists() {
            return Ok(BTreeMap::new());
        }
        let raw = fs::read_to_string(&self.path)?;
        let env: EncryptedVaultFile = serde_json::from_str(&raw)?;
        let nonce_vec = B64.decode(&env.nonce_b64).map_err(|_| SecretStoreError::Crypto)?;
        let mut ct = B64.decode(&env.ciphertext_b64).map_err(|_| SecretStoreError::Crypto)?;
        if nonce_vec.len() != 12 {
            return Err(SecretStoreError::Crypto);
        }
        let unbound = UnboundKey::new(&AES_256_GCM, &self.key_bytes).map_err(|_| SecretStoreError::Crypto)?;
        let key = LessSafeKey::new(unbound);
        let nonce = Nonce::assume_unique_for_key(nonce_vec.try_into().unwrap());
        let pt = key
            .open_in_place(nonce, Aad::from(b"rocknroll-secrets-v1"), &mut ct)
            .map_err(|_| SecretStoreError::Crypto)?;
        Ok(serde_json::from_slice(pt)?)
    }

    fn save_map(&self, map: &BTreeMap<String, String>) -> Result<(), SecretStoreError> {
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent)?;
        }
        let mut plaintext = serde_json::to_vec(map)?;
        let mut nonce_raw = [0u8; 12];
        SystemRandom::new()
            .fill(&mut nonce_raw)
            .map_err(|_| SecretStoreError::Crypto)?;
        let unbound = UnboundKey::new(&AES_256_GCM, &self.key_bytes).map_err(|_| SecretStoreError::Crypto)?;
        let key = LessSafeKey::new(unbound);
        key.seal_in_place_append_tag(
            Nonce::assume_unique_for_key(nonce_raw),
            Aad::from(b"rocknroll-secrets-v1"),
            &mut plaintext,
        )
        .map_err(|_| SecretStoreError::Crypto)?;

        let env = EncryptedVaultFile {
            nonce_b64: B64.encode(nonce_raw),
            ciphertext_b64: B64.encode(&plaintext),
        };
        let encoded = serde_json::to_vec(&env)?;
        rocknroll_library::obsidian::atomic_write(&self.path, &encoded)
            .map_err(|e| SecretStoreError::DBus(e.to_string()))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(&self.path, fs::Permissions::from_mode(0o600))?;
        }
        Ok(())
    }
}

/// Checks via pure-Rust `zbus` whether `org.freedesktop.secrets` is available on the session bus.
pub async fn is_secret_service_available() -> bool {
    let Ok(conn) = zbus::Connection::session().await else {
        return false;
    };
    let Ok(reply) = conn
        .call_method(
            Some("org.freedesktop.DBus"),
            "/org/freedesktop/DBus",
            Some("org.freedesktop.DBus"),
            "NameHasOwner",
            &("org.freedesktop.secrets",),
        )
        .await
    else {
        return false;
    };
    reply.body().deserialize::<bool>().unwrap_or(false)
}

/// Opens a Secret Service `plain` session over pure-Rust `zbus` to store/read a secret item.
pub async fn secret_service_set(label: &str, account_key: &str, secret: &str) -> Result<(), SecretStoreError> {
    let conn = zbus::Connection::session()
        .await
        .map_err(|e| SecretStoreError::DBus(e.to_string()))?;
    let (_, session_path): (zbus::zvariant::OwnedValue, OwnedObjectPath) = conn
        .call_method(
            Some("org.freedesktop.secrets"),
            "/org/freedesktop/secrets",
            Some("org.freedesktop.Secret.Service"),
            "OpenSession",
            &("plain", Value::from("")),
        )
        .await
        .map_err(|e| SecretStoreError::DBus(e.to_string()))?
        .body()
        .deserialize()
        .map_err(|e| SecretStoreError::DBus(e.to_string()))?;

    let mut attrs: std::collections::HashMap<&str, &str> = std::collections::HashMap::new();
    attrs.insert("application", "ru.glowsoft.rocknroll");
    attrs.insert("account", account_key);

    let mut props: std::collections::HashMap<&str, Value<'_>> = std::collections::HashMap::new();
    props.insert("org.freedesktop.Secret.Item.Label", Value::from(label));
    props.insert("org.freedesktop.Secret.Item.Attributes", Value::from(attrs));

    let secret_struct = (
        session_path,
        Vec::<u8>::new(),
        secret.as_bytes().to_vec(),
        "text/plain",
    );
    conn.call_method(
        Some("org.freedesktop.secrets"),
        "/org/freedesktop/secrets/aliases/default",
        Some("org.freedesktop.Secret.Collection"),
        "CreateItem",
        &(props, secret_struct, true),
    )
    .await
    .map_err(|e| SecretStoreError::DBus(e.to_string()))?;
    Ok(())
}

pub fn default_vault_path(data_dir: &Path) -> PathBuf {
    data_dir.join("secrets.vault.json")
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn local_encrypted_vault_roundtrips_and_sets_0600_mode() {
        let dir = tempdir().unwrap();
        let path = default_vault_path(dir.path());
        let vault = LocalEncryptedSecretVault::open(&path, "machine-id-test");
        vault.set("sync_key", "super-secret-passphrase").unwrap();
        assert_eq!(
            vault.get("sync_key").unwrap().as_deref(),
            Some("super-secret-passphrase")
        );
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        vault.delete("sync_key").unwrap();
        assert_eq!(vault.get("sync_key").unwrap(), None);
    }
}
