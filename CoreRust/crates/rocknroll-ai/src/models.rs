use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::path::{Path, PathBuf};
use thiserror::Error;

#[derive(Debug, Error)]
pub enum ModelCatalogError {
    #[error("Unknown model id: {0}")]
    UnknownModel(String),
    #[error("Missing model file: {0}")]
    MissingFile(PathBuf),
    #[error("SHA-256 verification failed for {file}: expected {expected}, got {actual}")]
    Sha256Mismatch {
        file: String,
        expected: String,
        actual: String,
    },
    #[error("Model file {0} does not have a pinned SHA-256 digest yet")]
    UnpinnedHash(String),
    #[error("HTTP download failed: {0}")]
    Http(String),
    #[error("Invalid AI runtimes lock: {0}")]
    InvalidLock(String),
    #[error("I/O error: {0}")]
    Io(#[from] std::io::Error),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ModelInstallStatus {
    Installed,
    Missing,
    Corrupted,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AiRuntimesLock {
    pub schema_version: u32,
    pub platform: String,
    pub ed25519_public_key_hex: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelFileSpec {
    pub name: String,
    pub size: u64,
    pub url: String,
    pub sha256: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ListenModelEntry {
    pub id: String,
    pub role: String,
    pub title: String,
    pub kind: String,
    pub languages: Vec<String>,
    pub files: Vec<ModelFileSpec>,
}

/// Returns the SHA-256-pinned ONNX ASR/VAD catalog (`ListenModels.json` parity + `gigaam-v4-onnx-int8`).
pub fn pinned_listen_models() -> Vec<ListenModelEntry> {
    vec![
        ListenModelEntry {
            id: "silero-vad".into(),
            role: "vad".into(),
            title: "Silero VAD".into(),
            kind: "silero_vad".into(),
            languages: vec![],
            files: vec![ModelFileSpec {
                name: "silero_vad.onnx".into(),
                size: 643_854,
                url: "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/silero_vad.onnx".into(),
                sha256: "9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6".into(),
            }],
        },
        ListenModelEntry {
            id: "gigaam-v4-onnx-int8".into(),
            role: "listen".into(),
            title: "GigaAM v4 INT8 (ONNX)".into(),
            kind: "nemo_transducer".into(),
            languages: vec!["ru".into(), "en".into()],
            files: vec![
                ModelFileSpec {
                    name: "encoder.int8.onnx".into(),
                    size: 237_974_144,
                    url: "https://rock.glowsoft.ru/models/gigaam-v4-onnx-int8/encoder.int8.onnx".into(),
                    sha256: "0000000000000000000000000000000000000000000000000000000000000000".into(),
                },
            ],
        },
        ListenModelEntry {
            id: "gigaam-v3-rnnt-punct".into(),
            role: "listen".into(),
            title: "GigaAM v3 RNN-T with punctuation".into(),
            kind: "nemo_transducer".into(),
            languages: vec!["ru".into()],
            files: vec![
                ModelFileSpec {
                    name: "encoder.int8.onnx".into(),
                    size: 224_570_820,
                    url: "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-transducer-punct-giga-am-v3-russian-2025-12-16/resolve/a6039be7cee829a9044a69ac0ebaf1c191217c97/encoder.int8.onnx".into(),
                    sha256: "369f35a71bf288d3b8e0391fabd8dba5f2314088d440bca474056b7b4b6e66bf".into(),
                },
                ModelFileSpec {
                    name: "decoder.onnx".into(),
                    size: 4_600_132,
                    url: "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-transducer-punct-giga-am-v3-russian-2025-12-16/resolve/a6039be7cee829a9044a69ac0ebaf1c191217c97/decoder.onnx".into(),
                    sha256: "38fc7475443ea2a26f63211ca350f73ac50fff824ab7a3876ee2bd610c53bbc4".into(),
                },
                ModelFileSpec {
                    name: "joiner.onnx".into(),
                    size: 2_712_896,
                    url: "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-transducer-punct-giga-am-v3-russian-2025-12-16/resolve/a6039be7cee829a9044a69ac0ebaf1c191217c97/joiner.onnx".into(),
                    sha256: "602ff7017a93311aad34df1437c8d7f49911353c13d6eae7a6ee7b041339465c".into(),
                },
                ModelFileSpec {
                    name: "tokens.txt".into(),
                    size: 13_354,
                    url: "https://huggingface.co/csukuangfj/sherpa-onnx-nemo-transducer-punct-giga-am-v3-russian-2025-12-16/resolve/a6039be7cee829a9044a69ac0ebaf1c191217c97/tokens.txt".into(),
                    sha256: "39abae20e692998290c574e606f11a9edef2902a1995463fcff63d1490cf22b7".into(),
                },
            ],
        },
        ListenModelEntry {
            id: "gigaam-v3-e2e-ctc".into(),
            role: "listen".into(),
            title: "GigaAM v3 E2E CTC".into(),
            kind: "nemo_ctc".into(),
            languages: vec!["ru".into()],
            files: vec![
                ModelFileSpec {
                    name: "model.int8.onnx".into(),
                    size: 224_893_668,
                    url: "https://huggingface.co/nocmt/GigaAM-v3-E2E-CTC-int8-ONNX/resolve/0928919f7df949871b507e16497b9e8cff7d0c6b/model.int8.onnx".into(),
                    sha256: "784d77aaa7a0899a247e72c71d667792087ee4dec985db1f57961767a5f6014f".into(),
                },
                ModelFileSpec {
                    name: "tokens.txt".into(),
                    size: 2_007,
                    url: "https://huggingface.co/nocmt/GigaAM-v3-E2E-CTC-int8-ONNX/resolve/0928919f7df949871b507e16497b9e8cff7d0c6b/tokens.txt".into(),
                    sha256: "142de7570b3de5b3035ce111a89c228e80e6085273731d944093ddf24fa539cd".into(),
                },
            ],
        },
        ListenModelEntry {
            id: "whisper-large-v3-turbo".into(),
            role: "listen".into(),
            title: "Whisper large-v3-turbo".into(),
            kind: "whisper".into(),
            languages: vec!["*".into()],
            files: vec![
                ModelFileSpec {
                    name: "turbo-encoder.int8.onnx".into(),
                    size: 674_716_297,
                    url: "https://huggingface.co/csukuangfj/sherpa-onnx-whisper-turbo/resolve/2ca6ff69fc878651b770880507669577ac41c2ff/turbo-encoder.int8.onnx".into(),
                    sha256: "b02dcdf54f348741e93fe732b67d933c8dcb6735655f710640143081db38878b".into(),
                },
                ModelFileSpec {
                    name: "turbo-decoder.int8.onnx".into(),
                    size: 361_080_764,
                    url: "https://huggingface.co/csukuangfj/sherpa-onnx-whisper-turbo/resolve/2ca6ff69fc878651b770880507669577ac41c2ff/turbo-decoder.int8.onnx".into(),
                    sha256: "20accd02388482eb3a46bd615631adfdc85e1eb2c7db9ea3f02a40ffe6b81547".into(),
                },
                ModelFileSpec {
                    name: "turbo-tokens.txt".into(),
                    size: 816_730,
                    url: "https://huggingface.co/csukuangfj/sherpa-onnx-whisper-turbo/resolve/2ca6ff69fc878651b770880507669577ac41c2ff/turbo-tokens.txt".into(),
                    sha256: "b34b360dbb493e781e479794586d661700670d65564001f23024971d1f2fa126".into(),
                },
            ],
        },
    ]
}

pub fn models_root(data_dir: &Path) -> PathBuf {
    data_dir.join("Models")
}

pub fn verify_model_files(models_dir: &Path, entry: &ListenModelEntry) -> Result<(), ModelCatalogError> {
    let dir = models_dir.join(&entry.id);
    for file in &entry.files {
        if file.sha256.chars().all(|c| c == '0') {
            return Err(ModelCatalogError::UnpinnedHash(file.name.clone()));
        }
        let p = dir.join(&file.name);
        if !p.is_file() {
            return Err(ModelCatalogError::MissingFile(p));
        }
        let bytes = std::fs::read(&p)?;
        let actual = hex::encode(Sha256::digest(&bytes));
        let expected = file.sha256.to_ascii_lowercase();
        if actual != expected {
            return Err(ModelCatalogError::Sha256Mismatch {
                file: file.name.clone(),
                expected,
                actual,
            });
        }
    }
    Ok(())
}

pub fn model_status(models_dir: &Path, entry: &ListenModelEntry) -> ModelInstallStatus {
    let dir = models_dir.join(&entry.id);
    if !dir.is_dir() {
        return ModelInstallStatus::Missing;
    }
    let mut any_missing = false;
    for file in &entry.files {
        let p = dir.join(&file.name);
        if !p.is_file() {
            any_missing = true;
            continue;
        }
        if file.sha256.chars().all(|c| c == '0') {
            return ModelInstallStatus::Corrupted;
        }
        match std::fs::read(&p) {
            Ok(bytes) => {
                let actual = hex::encode(Sha256::digest(&bytes));
                if actual != file.sha256.to_ascii_lowercase() {
                    return ModelInstallStatus::Corrupted;
                }
            }
            Err(_) => return ModelInstallStatus::Corrupted,
        }
    }
    if any_missing {
        ModelInstallStatus::Missing
    } else {
        ModelInstallStatus::Installed
    }
}

pub async fn download_and_verify_model(
    models_dir: &Path,
    model_id: &str,
) -> Result<PathBuf, ModelCatalogError> {
    let entry = pinned_listen_models()
        .into_iter()
        .find(|m| m.id == model_id)
        .ok_or_else(|| ModelCatalogError::UnknownModel(model_id.to_string()))?;

    for file in &entry.files {
        if file.sha256.len() != 64
            || !file.sha256.chars().all(|c| c.is_ascii_hexdigit())
            || file.sha256.chars().all(|c| c == '0')
        {
            return Err(ModelCatalogError::UnpinnedHash(file.name.clone()));
        }
    }

    let model_dir = models_dir.join(&entry.id);
    std::fs::create_dir_all(&model_dir)?;

    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(120))
        .user_agent("RockNRoll/0.3.0")
        .build()
        .map_err(|e| ModelCatalogError::Http(e.to_string()))?;

    for file in &entry.files {
        let final_path = model_dir.join(&file.name);
        let expected = file.sha256.to_ascii_lowercase();
        if final_path.is_file() {
            if let Ok(existing) = std::fs::read(&final_path) {
                if hex::encode(Sha256::digest(&existing)) == expected {
                    continue;
                }
            }
        }

        let resp = client
            .get(&file.url)
            .send()
            .await
            .map_err(|e| ModelCatalogError::Http(e.to_string()))?;
        if !resp.status().is_success() {
            return Err(ModelCatalogError::Http(format!(
                "HTTP {} for {}",
                resp.status(),
                file.url
            )));
        }
        let bytes = resp
            .bytes()
            .await
            .map_err(|e| ModelCatalogError::Http(e.to_string()))?;
        let actual = hex::encode(Sha256::digest(&bytes));
        if actual != expected {
            return Err(ModelCatalogError::Sha256Mismatch {
                file: file.name.clone(),
                expected,
                actual,
            });
        }
        let part_path = model_dir.join(format!("{}.part", file.name));
        std::fs::write(&part_path, &bytes)?;
        std::fs::rename(&part_path, &final_path)?;
    }

    verify_model_files(models_dir, &entry)?;
    Ok(model_dir)
}

pub fn verify_ai_runtimes_lock_json(raw: &str) -> Result<AiRuntimesLock, ModelCatalogError> {
    let lock: AiRuntimesLock =
        serde_json::from_str(raw).map_err(|e| ModelCatalogError::InvalidLock(e.to_string()))?;
    if lock.schema_version != 1 || lock.platform != "linux" || lock.ed25519_public_key_hex.len() != 64
    {
        return Err(ModelCatalogError::InvalidLock(
            "unexpected schemaVersion, platform, or ed25519PublicKeyHex".into(),
        ));
    }
    Ok(lock)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_unpinned_model_hash_and_validates_ai_runtimes_lock() {
        let dir = tempfile::tempdir().unwrap();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let err = rt.block_on(download_and_verify_model(dir.path(), "gigaam-v4-onnx-int8"));
        assert!(matches!(err, Err(ModelCatalogError::UnpinnedHash(_))));

        let silero = pinned_listen_models()
            .into_iter()
            .find(|m| m.id == "silero-vad")
            .unwrap();
        assert_eq!(model_status(dir.path(), &silero), ModelInstallStatus::Missing);

        let lock = verify_ai_runtimes_lock_json(include_str!(
            "../../../../Dependencies/native-linux/ai-runtimes.lock.json"
        ))
        .unwrap();
        assert_eq!(lock.schema_version, 1);
        assert_eq!(lock.platform, "linux");
    }
}
