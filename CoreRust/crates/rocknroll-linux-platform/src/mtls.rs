use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use thiserror::Error;

#[cfg(target_os = "linux")]
const DEFAULT_PKCS11_CANDIDATES: &[&str] = &[
    "p11-kit-proxy.so",
    "/usr/lib/x86_64-linux-gnu/p11-kit-proxy.so",
    "/usr/lib/aarch64-linux-gnu/p11-kit-proxy.so",
    "/usr/lib64/p11-kit-proxy.so",
    "/usr/lib/x86_64-linux-gnu/opensc-pkcs11.so",
    "/usr/lib/aarch64-linux-gnu/opensc-pkcs11.so",
];

#[derive(Debug, Error)]
pub enum MtlsError {
    #[error("PKCS#12 identity file not found: {0}")]
    MissingFile(PathBuf),
    #[error("PKCS#12 identity payload is empty or invalid")]
    InvalidPkcs12,
    #[error("PKCS#11 module failed to load via dlopen: {0}")]
    Pkcs11LoadFailed(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClientIdentityConfig {
    pub pkcs12_path: Option<PathBuf>,
    pub pkcs11_module_path: Option<PathBuf>,
    pub token_label: Option<String>,
}

pub fn load_pkcs12_bytes(path: &Path) -> Result<Vec<u8>, MtlsError> {
    if !path.is_file() {
        return Err(MtlsError::MissingFile(path.to_path_buf()));
    }
    let bytes = std::fs::read(path).map_err(|_| MtlsError::InvalidPkcs12)?;
    if bytes.is_empty() {
        return Err(MtlsError::InvalidPkcs12);
    }
    Ok(bytes)
}

#[cfg(target_os = "linux")]
pub fn probe_pkcs11_module(custom_path: Option<&Path>) -> Result<String, MtlsError> {
    use crate::dlopen::DynLib;

    let mut owned_candidates: Vec<String> = Vec::new();
    if let Some(p) = custom_path {
        owned_candidates.push(p.to_string_lossy().into_owned());
    }
    for c in DEFAULT_PKCS11_CANDIDATES {
        owned_candidates.push((*c).to_string());
    }

    for candidate in &owned_candidates {
        if let Some(lib) = DynLib::open_any(&[candidate.as_str()]) {
            let has_entry = unsafe { lib.symbol("C_GetFunctionList") }.is_some();
            if has_entry {
                return Ok(candidate.clone());
            }
        }
    }
    Err(MtlsError::Pkcs11LoadFailed(
        "no PKCS#11 provider exporting C_GetFunctionList found".into(),
    ))
}

#[cfg(not(target_os = "linux"))]
pub fn probe_pkcs11_module(_custom_path: Option<&Path>) -> Result<String, MtlsError> {
    Err(MtlsError::Pkcs11LoadFailed(
        "PKCS#11 dlopen probe is Linux-only".into(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn validates_pkcs12_file_presence_and_non_empty() {
        let dir = tempdir().unwrap();
        let missing = dir.path().join("client.p12");
        assert!(matches!(load_pkcs12_bytes(&missing), Err(MtlsError::MissingFile(_))));

        let empty = dir.path().join("empty.p12");
        std::fs::write(&empty, b"").unwrap();
        assert!(matches!(load_pkcs12_bytes(&empty), Err(MtlsError::InvalidPkcs12)));

        let valid = dir.path().join("ok.p12");
        std::fs::write(&valid, b"\x30\x82\x01\x00").unwrap();
        assert_eq!(load_pkcs12_bytes(&valid).unwrap().len(), 4);
    }
}
