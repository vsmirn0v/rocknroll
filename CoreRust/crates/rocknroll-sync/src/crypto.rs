use base64::{engine::general_purpose::STANDARD, Engine as _};
use ring::aead::{Aad, LessSafeKey, Nonce, UnboundKey, CHACHA20_POLY1305};
use ring::hkdf::{Salt, HKDF_SHA256};
use ring::pbkdf2;
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use std::num::NonZeroU32;
use thiserror::Error;

const PBKDF2_ITERATIONS: u32 = 600_000;

#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum SyncCryptoError {
    #[error("Encryption failed.")]
    EncryptFailed,
    #[error("Decryption or authentication failed.")]
    DecryptFailed,
    #[error("Invalid base64 encoding in envelope.")]
    InvalidEncoding,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EncryptedEnvelope {
    pub version: u32,
    pub zone: String,
    pub record_id: String,
    pub generation: String,
    pub nonce_b64: String,
    pub ciphertext_b64: String,
}

pub fn derive_master_key(passphrase: &str, salt: &[u8]) -> [u8; 32] {
    let mut prk_bytes = [0u8; 32];
    pbkdf2::derive(
        pbkdf2::PBKDF2_HMAC_SHA256,
        NonZeroU32::new(PBKDF2_ITERATIONS).unwrap(),
        salt,
        passphrase.as_bytes(),
        &mut prk_bytes,
    );
    let hkdf_salt = Salt::new(HKDF_SHA256, b"rocknroll-sync-v1");
    let prk = hkdf_salt.extract(&prk_bytes);
    let mut out = [0u8; 32];
    let okm = prk.expand(&[b"envelope-aead-key"], HKDF_SHA256).unwrap();
    okm.fill(&mut out).unwrap();
    out
}

fn aad_bytes(zone: &str, record_id: &str, generation: &str) -> Vec<u8> {
    format!("{zone}\x1f{record_id}\x1f{generation}").into_bytes()
}

pub fn seal_envelope(
    master_key: &[u8; 32],
    zone: &str,
    record_id: &str,
    generation: &str,
    plaintext: &[u8],
) -> Result<EncryptedEnvelope, SyncCryptoError> {
    let rng = SystemRandom::new();
    let mut nonce_bytes = [0u8; 12];
    rng.fill(&mut nonce_bytes)
        .map_err(|_| SyncCryptoError::EncryptFailed)?;

    let unbound = UnboundKey::new(&CHACHA20_POLY1305, master_key)
        .map_err(|_| SyncCryptoError::EncryptFailed)?;
    let key = LessSafeKey::new(unbound);

    let mut in_out = plaintext.to_vec();
    let aad = aad_bytes(zone, record_id, generation);
    key.seal_in_place_append_tag(Nonce::assume_unique_for_key(nonce_bytes), Aad::from(&aad), &mut in_out)
        .map_err(|_| SyncCryptoError::EncryptFailed)?;

    Ok(EncryptedEnvelope {
        version: 1,
        zone: zone.to_string(),
        record_id: record_id.to_string(),
        generation: generation.to_string(),
        nonce_b64: STANDARD.encode(nonce_bytes),
        ciphertext_b64: STANDARD.encode(in_out),
    })
}

pub fn open_envelope(
    master_key: &[u8; 32],
    envelope: &EncryptedEnvelope,
) -> Result<Vec<u8>, SyncCryptoError> {
    let nonce_vec = STANDARD
        .decode(envelope.nonce_b64.as_bytes())
        .map_err(|_| SyncCryptoError::InvalidEncoding)?;
    let nonce_arr: [u8; 12] = nonce_vec
        .try_into()
        .map_err(|_| SyncCryptoError::InvalidEncoding)?;
    let mut ciphertext = STANDARD
        .decode(envelope.ciphertext_b64.as_bytes())
        .map_err(|_| SyncCryptoError::InvalidEncoding)?;

    let unbound = UnboundKey::new(&CHACHA20_POLY1305, master_key)
        .map_err(|_| SyncCryptoError::DecryptFailed)?;
    let key = LessSafeKey::new(unbound);
    let aad = aad_bytes(&envelope.zone, &envelope.record_id, &envelope.generation);
    let plain = key
        .open_in_place(
            Nonce::assume_unique_for_key(nonce_arr),
            Aad::from(&aad),
            &mut ciphertext,
        )
        .map_err(|_| SyncCryptoError::DecryptFailed)?;
    Ok(plain.to_vec())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn e2ee_envelope_roundtrips_and_rejects_aad_tampering() {
        let key = derive_master_key("correct horse battery staple", b"salt-1234567890");
        let mut env = seal_envelope(&key, "library", "rec-1", "gen-1", b"hello sync").unwrap();
        assert_eq!(open_envelope(&key, &env).unwrap(), b"hello sync");

        env.record_id = "rec-2".into();
        assert_eq!(
            open_envelope(&key, &env).unwrap_err(),
            SyncCryptoError::DecryptFailed
        );
    }
}
