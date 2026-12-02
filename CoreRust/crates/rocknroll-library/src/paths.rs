use std::env;
use std::fs;
use std::io;
use std::path::PathBuf;

/// Cross-platform data directory resolution:
/// `--data-dir <path>` > `ROCKNROLL_DATA_DIR` > OS standard user data dir.
pub fn resolve_data_dir_from_args<I, S>(args: I) -> PathBuf
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    let mut iter = args.into_iter().skip(1);
    while let Some(arg) = iter.next() {
        if arg.as_ref() == "--data-dir" {
            if let Some(dir) = iter.next() {
                let trimmed = dir.as_ref().trim();
                if !trimmed.is_empty() {
                    return PathBuf::from(trimmed);
                }
            }
        } else if let Some(val) = arg.as_ref().strip_prefix("--data-dir=") {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return PathBuf::from(trimmed);
            }
        }
    }
    if let Ok(env_dir) = env::var("ROCKNROLL_DATA_DIR") {
        if !env_dir.trim().is_empty() {
            return PathBuf::from(env_dir);
        }
    }
    default_user_data_dir()
}

pub fn resolve_data_dir_from_env() -> PathBuf {
    resolve_data_dir_from_args(env::args_os().map(|s| s.to_string_lossy().into_owned()))
}

pub fn has_explicit_data_dir_override() -> bool {
    let args: Vec<String> = env::args_os()
        .skip(1)
        .map(|s| s.to_string_lossy().into_owned())
        .collect();
    args.iter()
        .any(|a| a == "--data-dir" || a.starts_with("--data-dir="))
        || env::var("ROCKNROLL_DATA_DIR")
            .map(|v| !v.trim().is_empty())
            .unwrap_or(false)
}

pub fn default_user_data_dir() -> PathBuf {
    #[cfg(target_os = "linux")]
    {
        return xdg_data_home().join("rocknroll");
    }
    #[cfg(target_os = "windows")]
    {
        if let Ok(local_app_data) = env::var("LOCALAPPDATA") {
            if !local_app_data.trim().is_empty() {
                return PathBuf::from(local_app_data).join("RockNRoll");
            }
        }
    }
    #[cfg(target_os = "macos")]
    {
        if let Ok(home) = env::var("HOME") {
            if !home.trim().is_empty() {
                return PathBuf::from(home)
                    .join("Library")
                    .join("Application Support")
                    .join("RockNRoll");
            }
        }
    }
    #[allow(unreachable_code)]
    {
        if let Ok(home) = env::var("HOME") {
            if !home.trim().is_empty() {
                return PathBuf::from(home).join(".local").join("share").join("rocknroll");
            }
        }
        env::temp_dir().join("rocknroll")
    }
}

pub fn xdg_data_home() -> PathBuf {
    if let Ok(dir) = env::var("XDG_DATA_HOME") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir);
        }
    }
    if let Ok(home) = env::var("HOME") {
        if !home.trim().is_empty() {
            return PathBuf::from(home).join(".local").join("share");
        }
    }
    env::temp_dir()
}

pub fn xdg_config_home() -> PathBuf {
    if let Ok(dir) = env::var("XDG_CONFIG_HOME") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir);
        }
    }
    if let Ok(home) = env::var("HOME") {
        if !home.trim().is_empty() {
            return PathBuf::from(home).join(".config");
        }
    }
    env::temp_dir()
}

pub fn xdg_cache_home() -> PathBuf {
    if let Ok(dir) = env::var("XDG_CACHE_HOME") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir);
        }
    }
    if let Ok(home) = env::var("HOME") {
        if !home.trim().is_empty() {
            return PathBuf::from(home).join(".cache");
        }
    }
    env::temp_dir()
}

pub fn rocknroll_config_dir() -> PathBuf {
    xdg_config_home().join("rocknroll")
}

pub fn rocknroll_cache_dir() -> PathBuf {
    xdg_cache_home().join("rocknroll")
}

pub fn rocknroll_runtime_dir() -> PathBuf {
    if let Ok(dir) = env::var("XDG_RUNTIME_DIR") {
        if !dir.trim().is_empty() {
            return PathBuf::from(dir).join("rocknroll");
        }
    }
    #[cfg(unix)]
    {
        let uid = unsafe { geteuid_portable() };
        return env::temp_dir().join(format!("rocknroll-runtime-{uid}"));
    }
    #[cfg(not(unix))]
    {
        env::temp_dir().join("rocknroll-runtime")
    }
}

#[cfg(unix)]
unsafe fn geteuid_portable() -> u32 {
    // Avoid adding a libc dependency to rocknroll-library by inspecting /proc/self/status
    // on Linux or falling back to USER/UID env vars.
    if let Ok(status) = fs::read_to_string("/proc/self/status") {
        for line in status.lines() {
            if let Some(rest) = line.strip_prefix("Uid:") {
                if let Some(euid) = rest.split_whitespace().nth(1) {
                    if let Ok(parsed) = euid.parse::<u32>() {
                        return parsed;
                    }
                }
            }
        }
    }
    env::var("UID")
        .ok()
        .and_then(|v| v.parse::<u32>().ok())
        .unwrap_or(1000)
}

/// Ensures the private IPC runtime directory exists with strict `0700` permissions on Unix.
pub fn ensure_private_runtime_dir() -> io::Result<PathBuf> {
    let dir = rocknroll_runtime_dir();
    fs::create_dir_all(&dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))?;
    }
    Ok(dir)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolves_cli_data_dir_before_environment() {
        let resolved = resolve_data_dir_from_args(["rocknroll", "--data-dir", "/tmp/rnr-test"]);
        assert_eq!(resolved, PathBuf::from("/tmp/rnr-test"));

        let eq = resolve_data_dir_from_args(["rocknroll", "--data-dir=/tmp/rnr-eq"]);
        assert_eq!(eq, PathBuf::from("/tmp/rnr-eq"));
    }

    #[test]
    fn runtime_dir_creates_with_private_permissions() {
        let tmp = tempfile::tempdir().unwrap();
        let prev = env::var_os("XDG_RUNTIME_DIR");
        env::set_var("XDG_RUNTIME_DIR", tmp.path());
        let rt = ensure_private_runtime_dir().unwrap();
        assert_eq!(rt, tmp.path().join("rocknroll"));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&rt).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o700);
        }
        if let Some(val) = prev {
            env::set_var("XDG_RUNTIME_DIR", val);
        } else {
            env::remove_var("XDG_RUNTIME_DIR");
        }
    }
}
