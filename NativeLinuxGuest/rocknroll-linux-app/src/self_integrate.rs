use rocknroll_library::xdg_data_home;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

const DESKTOP_ENTRY_TEMPLATE: &str =
    include_str!("../../assets/ru.glowsoft.rocknroll.desktop");
const ICON_128: &[u8] =
    include_bytes!("../../assets/icons/hicolor/128x128/apps/ru.glowsoft.rocknroll.png");
const ICON_256: &[u8] =
    include_bytes!("../../assets/icons/hicolor/256x256/apps/ru.glowsoft.rocknroll.png");
const ICON_512: &[u8] =
    include_bytes!("../../assets/icons/hicolor/512x512/apps/ru.glowsoft.rocknroll.png");

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SelfIntegrationReport {
    pub appimage_installed_path: Option<PathBuf>,
    pub desktop_file_path: PathBuf,
    pub mcp_bridge_path: Option<PathBuf>,
    pub uri_handler_registered: bool,
}

pub fn user_applications_dir() -> PathBuf {
    xdg_data_home().join("applications")
}

pub fn user_bin_dir() -> PathBuf {
    if let Ok(home) = std::env::var("HOME") {
        if !home.trim().is_empty() {
            return PathBuf::from(home).join(".local").join("bin");
        }
    }
    xdg_data_home().join("bin")
}

pub fn installed_appimage_path() -> PathBuf {
    xdg_data_home().join("rocknroll").join("RockNRoll.AppImage")
}

pub fn needs_user_appimage_integration() -> bool {
    let Ok(appimage) = std::env::var("APPIMAGE") else {
        return false;
    };
    let current = PathBuf::from(appimage);
    let target = installed_appimage_path();
    current != target && !target.exists()
}

/// Telegram-style non-root first-run desktop integration:
/// moves/copies AppImage into `~/.local/share/rocknroll/`, installs icons & `.desktop`,
/// registers `conferenceguest://`, and refreshes `~/.local/bin/rocknroll-mcp`.
pub fn perform_user_integration(copy_only: bool) -> Result<SelfIntegrationReport, String> {
    let data_home = xdg_data_home();
    let app_dir = data_home.join("rocknroll");
    fs::create_dir_all(&app_dir).map_err(|e| format!("Failed creating {}: {e}", app_dir.display()))?;

    let mut exec_target = std::env::current_exe()
        .map_err(|e| format!("Failed locating current executable: {e}"))?;
    let mut appimage_installed_path = None;

    if let Ok(appimage_env) = std::env::var("APPIMAGE") {
        let src = PathBuf::from(&appimage_env);
        let dst = installed_appimage_path();
        if src.is_file() && src != dst {
            if copy_only || fs::rename(&src, &dst).is_err() {
                fs::copy(&src, &dst)
                    .map_err(|e| format!("Failed copying AppImage to {}: {e}", dst.display()))?;
                if !copy_only {
                    let _ = fs::remove_file(&src);
                }
            }
            fs::set_permissions(&dst, fs::Permissions::from_mode(0o755))
                .map_err(|e| format!("chmod failed: {e}"))?;
            exec_target = dst.clone();
            appimage_installed_path = Some(dst);
        } else if dst.is_file() {
            exec_target = dst.clone();
            appimage_installed_path = Some(dst);
        }
    }

    install_icons(&data_home)?;

    let apps_dir = user_applications_dir();
    fs::create_dir_all(&apps_dir)
        .map_err(|e| format!("Failed creating {}: {e}", apps_dir.display()))?;
    let desktop_path = apps_dir.join("ru.glowsoft.rocknroll.desktop");
    let desktop_contents = DESKTOP_ENTRY_TEMPLATE.replace(
        "Exec=rocknroll %u",
        &format!("Exec=\"{}\" %u", exec_target.display()),
    );
    rocknroll_library::obsidian::atomic_write(&desktop_path, desktop_contents.as_bytes())
        .map_err(|e| format!("Failed writing {}: {e}", desktop_path.display()))?;

    let mcp_bridge_path = refresh_user_mcp_bridge()?;

    let uri_handler_registered = Command::new("xdg-mime")
        .args([
            "default",
            "ru.glowsoft.rocknroll.desktop",
            "x-scheme-handler/conferenceguest",
        ])
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    let _ = Command::new("update-desktop-database").arg(&apps_dir).status();

    Ok(SelfIntegrationReport {
        appimage_installed_path,
        desktop_file_path: desktop_path,
        mcp_bridge_path,
        uri_handler_registered,
    })
}

fn install_icons(data_home: &Path) -> Result<(), String> {
    for (size, bytes) in [("128x128", ICON_128), ("256x256", ICON_256), ("512x512", ICON_512)] {
        let dir = data_home
            .join("icons")
            .join("hicolor")
            .join(size)
            .join("apps");
        fs::create_dir_all(&dir)
            .map_err(|e| format!("Failed creating icon dir {}: {e}", dir.display()))?;
        let icon_file = dir.join("ru.glowsoft.rocknroll.png");
        rocknroll_library::obsidian::atomic_write(&icon_file, bytes)
            .map_err(|e| format!("Failed writing icon {}: {e}", icon_file.display()))?;
    }
    Ok(())
}

/// Refreshes standalone `~/.local/bin/rocknroll-mcp` from APPDIR or sibling binary so
/// external MCP clients run without FUSE mount overhead and survive AppImage updates.
pub fn refresh_user_mcp_bridge() -> Result<Option<PathBuf>, String> {
    let mut candidates: Vec<PathBuf> = Vec::new();
    if let Ok(appdir) = std::env::var("APPDIR") {
        candidates.push(PathBuf::from(&appdir).join("usr/bin/rocknroll-mcp"));
        candidates.push(PathBuf::from(&appdir).join("rocknroll-mcp"));
    }
    if let Ok(exe) = std::env::current_exe() {
        if let Some(parent) = exe.parent() {
            candidates.push(parent.join("rocknroll-mcp"));
        }
    }
    let Some(source) = candidates.into_iter().find(|p| p.is_file()) else {
        return Ok(None);
    };
    let bin_dir = user_bin_dir();
    fs::create_dir_all(&bin_dir)
        .map_err(|e| format!("Failed creating {}: {e}", bin_dir.display()))?;
    let target = bin_dir.join("rocknroll-mcp");
    if source == target {
        return Ok(Some(target));
    }
    let bytes = fs::read(&source).map_err(|e| format!("Failed reading {}: {e}", source.display()))?;
    rocknroll_library::obsidian::atomic_write(&target, &bytes)
        .map_err(|e| format!("Failed installing {}: {e}", target.display()))?;
    fs::set_permissions(&target, fs::Permissions::from_mode(0o755))
        .map_err(|e| format!("chmod failed: {e}"))?;
    Ok(Some(target))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn integrates_desktop_icons_and_mcp_bridge_into_xdg_home() {
        let tmp = tempdir().unwrap();
        let prev_xdg = std::env::var_os("XDG_DATA_HOME");
        let prev_home = std::env::var_os("HOME");
        std::env::set_var("XDG_DATA_HOME", tmp.path().join("share"));
        std::env::set_var("HOME", tmp.path());

        let rep = perform_user_integration(true).unwrap();
        assert!(rep.desktop_file_path.is_file());
        assert!(tmp
            .path()
            .join("share/icons/hicolor/256x256/apps/ru.glowsoft.rocknroll.png")
            .is_file());

        if let Some(v) = prev_xdg {
            std::env::set_var("XDG_DATA_HOME", v);
        } else {
            std::env::remove_var("XDG_DATA_HOME");
        }
        if let Some(v) = prev_home {
            std::env::set_var("HOME", v);
        } else {
            std::env::remove_var("HOME");
        }
    }
}
