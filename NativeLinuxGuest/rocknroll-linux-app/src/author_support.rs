use serde::{Deserialize, Serialize};

const SUPPORT_DESTINATIONS_JSON: &str =
    include_str!("../../../NativeMacGuest/AuthorSupport/SupportDestinations.json");

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SupportTier {
    pub id: String,
    #[serde(rename = "amountRUB")]
    pub amount_rub: u32,
    #[serde(rename = "checkoutURL")]
    pub checkout_url: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SupportDestination {
    pub id: String,
    pub method: String,
    pub url: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SupportCatalog {
    pub kind: String,
    pub destinations: Vec<SupportDestination>,
    pub tiers: Vec<SupportTier>,
}

pub fn load_embedded_support_catalog() -> Option<SupportCatalog> {
    let outer: serde_json::Value = serde_json::from_str(SUPPORT_DESTINATIONS_JSON).ok()?;
    let b64 = outer.get("payload")?.as_str()?;
    use base64_decode_helper as b64dec;
    let bytes = b64dec::decode(b64).ok()?;
    serde_json::from_slice(&bytes).ok()
}

pub fn should_show_quiet_support_reminder(
    distinct_active_days: u32,
    days_since_last_prompt: Option<u32>,
    already_linked: bool,
) -> bool {
    if already_linked || distinct_active_days < 7 {
        return false;
    }
    match days_since_last_prompt {
        None => true,
        Some(days) => days >= 30,
    }
}

mod base64_decode_helper {
    pub fn decode(input: &str) -> Result<Vec<u8>, ()> {
        let mut out = Vec::with_capacity(input.len() * 3 / 4);
        let mut val: u32 = 0;
        let mut valb: i32 = -8;
        for &b in input.as_bytes() {
            if b == b'=' {
                break;
            }
            let d = match b {
                b'A'..=b'Z' => b - b'A',
                b'a'..=b'z' => b - b'a' + 26,
                b'0'..=b'9' => b - b'0' + 52,
                b'+' => 62,
                b'/' => 63,
                b'\n' | b'\r' | b' ' => continue,
                _ => return Err(()),
            } as u32;
            val = (val << 6) + d;
            valb += 6;
            if valb >= 0 {
                out.push(((val >> valb) & 0xFF) as u8);
                valb -= 8;
            }
        }
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_author_support_catalog_and_reminder_policy() {
        let cat = load_embedded_support_catalog().unwrap();
        assert!(!cat.destinations.is_empty());
        assert!(!cat.tiers.is_empty());
        assert!(!should_show_quiet_support_reminder(6, None, false));
        assert!(should_show_quiet_support_reminder(7, None, false));
        assert!(!should_show_quiet_support_reminder(10, Some(15), false));
        assert!(should_show_quiet_support_reminder(10, Some(30), false));
    }
}
