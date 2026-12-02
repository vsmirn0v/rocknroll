use reqwest::{Certificate, Client, ClientBuilder};
#[cfg(not(target_os = "windows"))]
use rustls::{ClientConfig, RootCertStore};
#[cfg(not(target_os = "windows"))]
use rustls_pki_types::CertificateDer;
#[cfg(not(target_os = "windows"))]
use std::sync::Arc;
use std::path::PathBuf;
use std::time::Duration;

const ADDITIONAL_ROOT_CA_DER: &[u8] = include_bytes!(
    "../../../../NativeMacGuest/Assets.xcassets/AdditionalRootCA.dataset/AdditionalRootCA.cer"
);

const LINUX_CA_BUNDLE_PATHS: &[&str] = &[
    "/etc/ssl/certs/ca-certificates.crt",
    "/etc/pki/tls/certs/ca-bundle.crt",
    "/etc/ssl/ca-bundle.pem",
    "/etc/ssl/cert.pem",
];

/// Discovers readable system CA PEM bundles on Linux (including `SSL_CERT_FILE` override).
pub fn linux_ca_bundle_paths() -> Vec<PathBuf> {
    let mut found = Vec::new();
    if let Ok(env_path) = std::env::var("SSL_CERT_FILE") {
        let p = PathBuf::from(env_path.trim());
        if p.is_file() {
            found.push(p);
        }
    }
    for candidate in LINUX_CA_BUNDLE_PATHS {
        let p = PathBuf::from(candidate);
        if p.is_file() && !found.contains(&p) {
            found.push(p);
        }
    }
    found
}

/// Configures a `reqwest::ClientBuilder` with `AdditionalRootCA` (Russian Trusted Root CA),
/// Linux PEM CA bundles, and built-in `webpki-roots` fallback.
pub fn configure_client_builder(mut builder: ClientBuilder) -> ClientBuilder {
    if let Ok(cert) = Certificate::from_der(ADDITIONAL_ROOT_CA_DER) {
        builder = builder.add_root_certificate(cert);
    }
    #[cfg(target_os = "linux")]
    for path in linux_ca_bundle_paths() {
        if let Ok(pem) = std::fs::read(&path) {
            if let Ok(certs) = Certificate::from_pem_bundle(&pem) {
                for cert in certs {
                    builder = builder.add_root_certificate(cert);
                }
            }
        }
    }
    builder
}

pub fn build_http_client(timeout: Duration) -> Result<Client, reqwest::Error> {
    configure_client_builder(Client::builder().timeout(timeout)).build()
}

#[cfg(not(target_os = "windows"))]
pub fn build_rustls_client_config() -> Arc<ClientConfig> {
    let mut roots = RootCertStore::empty();
    roots.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let native = rustls_native_certs::load_native_certs();
    for cert in native.certs {
        let _ = roots.add(cert);
    }
    let additional = CertificateDer::from(ADDITIONAL_ROOT_CA_DER.to_vec());
    let _ = roots.add(additional);

    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let config = ClientConfig::builder_with_provider(provider)
        .with_safe_default_protocol_versions()
        .expect("valid TLS protocol versions")
        .with_root_certificates(roots)
        .with_no_client_auth();
    Arc::new(config)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_additional_root_ca_and_builds_client() {
        let cert = Certificate::from_der(ADDITIONAL_ROOT_CA_DER);
        assert!(cert.is_ok(), "AdditionalRootCA.cer must parse cleanly");
        let client = build_http_client(Duration::from_secs(12));
        assert!(client.is_ok());
    }
}
