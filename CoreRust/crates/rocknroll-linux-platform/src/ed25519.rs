use ring::signature::{UnparsedPublicKey, ED25519};
use sha2::{Digest, Sha256};
use thiserror::Error;

/// Pinned Rock'n'Roll Linux Release Ed25519 public key (32 raw bytes, hex-encoded).
/// Private key lives strictly offline at `/Volumes/HQ/VMs/keys/linux-release/ed25519_private.pem`.
pub const PINNED_LINUX_ED25519_PUBKEY_HEX: &str =
    "c07ed8ff68f71511047f91654c303246b7b19d0e1e01ed9976432a95173de19f";

#[derive(Debug, Error)]
pub enum SignatureVerifyError {
    #[error("invalid public key encoding")]
    InvalidPublicKey,
    #[error("invalid signature encoding")]
    InvalidSignature,
    #[error("Ed25519 signature verification failed")]
    VerificationFailed,
    #[error("SHA-256 digest mismatch: expected {expected}, got {actual}")]
    DigestMismatch { expected: String, actual: String },
}

pub fn verify_ed25519_hex(
    payload: &[u8],
    sig_hex: &str,
    pubkey_hex: &str,
) -> Result<(), SignatureVerifyError> {
    let pub_bytes = hex::decode(pubkey_hex.trim())
        .map_err(|_| SignatureVerifyError::InvalidPublicKey)?;
    if pub_bytes.len() != 32 {
        return Err(SignatureVerifyError::InvalidPublicKey);
    }
    let sig_bytes = hex::decode(sig_hex.trim())
        .map_err(|_| SignatureVerifyError::InvalidSignature)?;
    if sig_bytes.len() != 64 {
        return Err(SignatureVerifyError::InvalidSignature);
    }
    let verifier = UnparsedPublicKey::new(&ED25519, &pub_bytes);
    verifier
        .verify(payload, &sig_bytes)
        .map_err(|_| SignatureVerifyError::VerificationFailed)
}

pub fn verify_pinned_ed25519_hex(payload: &[u8], sig_hex: &str) -> Result<(), SignatureVerifyError> {
    verify_ed25519_hex(payload, sig_hex, PINNED_LINUX_ED25519_PUBKEY_HEX)
}

pub fn verify_sha256_and_signature(
    archive_bytes: &[u8],
    expected_sha256_hex: &str,
    manifest_bytes: &[u8],
    manifest_sig_hex: &str,
) -> Result<(), SignatureVerifyError> {
    verify_pinned_ed25519_hex(manifest_bytes, manifest_sig_hex)?;
    let actual = hex::encode(Sha256::digest(archive_bytes));
    let expected = expected_sha256_hex.trim().to_ascii_lowercase();
    if actual != expected {
        return Err(SignatureVerifyError::DigestMismatch { expected, actual });
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use ring::rand::SystemRandom;
    use ring::signature::{Ed25519KeyPair, KeyPair};

    #[test]
    fn verifies_valid_and_rejects_tampered_ed25519_payload() {
        let rng = SystemRandom::new();
        let pkcs8 = Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let kp = Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let pub_hex = hex::encode(kp.public_key().as_ref());
        let msg = b"{\"version\":\"0.3.0\",\"sha256\":\"deadbeef\"}";
        let sig_hex = hex::encode(kp.sign(msg).as_ref());

        verify_ed25519_hex(msg, &sig_hex, &pub_hex).unwrap();
        assert!(verify_ed25519_hex(b"tampered", &sig_hex, &pub_hex).is_err());
        assert_eq!(hex::decode(PINNED_LINUX_ED25519_PUBKEY_HEX).unwrap().len(), 32);
    }
}
