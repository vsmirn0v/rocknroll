use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use zbus::zvariant::{OwnedObjectPath, OwnedValue, Value};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum DesktopEnvironmentKind {
    Gnome,
    Kde,
    Cosmic,
    Wlroots,
    X11,
    Unknown,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum PipPlacementStrategy {
    WaylandLayerShell,
    XWaylandAlwaysOnTop,
    X11AlwaysOnTop,
    WaylandUtilityToplevel,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum WindowCloseAction {
    HideToTrayAndReleaseVideo,
    MinimizeAndRaisePipAndReleaseVideo,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CompositorCapabilities {
    pub is_wayland: bool,
    pub has_xwayland_display: bool,
    pub desktop: DesktopEnvironmentKind,
    pub has_status_notifier_watcher: bool,
    pub supports_wlr_layer_shell: bool,
    pub pip_strategy: PipPlacementStrategy,
    pub active_call_close_action: WindowCloseAction,
}

pub fn detect_desktop_environment(xdg_current_desktop: Option<&str>, is_wayland: bool) -> DesktopEnvironmentKind {
    let raw = xdg_current_desktop.unwrap_or("").to_ascii_lowercase();
    if raw.contains("gnome") || raw.contains("ubuntu") {
        DesktopEnvironmentKind::Gnome
    } else if raw.contains("kde") || raw.contains("plasma") {
        DesktopEnvironmentKind::Kde
    } else if raw.contains("cosmic") {
        DesktopEnvironmentKind::Cosmic
    } else if raw.contains("sway") || raw.contains("hyprland") || raw.contains("wlroots") {
        DesktopEnvironmentKind::Wlroots
    } else if !is_wayland {
        DesktopEnvironmentKind::X11
    } else {
        DesktopEnvironmentKind::Unknown
    }
}

pub fn compute_compositor_capabilities(
    is_wayland: bool,
    has_xwayland_display: bool,
    desktop: DesktopEnvironmentKind,
    has_status_notifier_watcher: bool,
) -> CompositorCapabilities {
    let supports_wlr_layer_shell = is_wayland
        && matches!(
            desktop,
            DesktopEnvironmentKind::Kde | DesktopEnvironmentKind::Wlroots | DesktopEnvironmentKind::Cosmic
        );

    let pip_strategy = if !is_wayland {
        PipPlacementStrategy::X11AlwaysOnTop
    } else if supports_wlr_layer_shell {
        PipPlacementStrategy::WaylandLayerShell
    } else if has_xwayland_display {
        // GNOME Mutter lacks wlr-layer-shell and blocks xdg_toplevel always-on-top; use XWayland PiP.
        PipPlacementStrategy::XWaylandAlwaysOnTop
    } else {
        PipPlacementStrategy::WaylandUtilityToplevel
    };

    let active_call_close_action = if has_status_notifier_watcher {
        WindowCloseAction::HideToTrayAndReleaseVideo
    } else {
        // Tray-less vanilla GNOME guard: minimize instead of hiding into an unreachable void.
        WindowCloseAction::MinimizeAndRaisePipAndReleaseVideo
    };

    CompositorCapabilities {
        is_wayland,
        has_xwayland_display,
        desktop,
        has_status_notifier_watcher,
        supports_wlr_layer_shell,
        pip_strategy,
        active_call_close_action,
    }
}

/// Pure-Rust `zbus` check for `org.kde.StatusNotifierWatcher` (zero `libdbus-1.so` linkage).
pub async fn probe_status_notifier_watcher() -> bool {
    let Ok(conn) = zbus::Connection::session().await else {
        return false;
    };
    let Ok(reply) = conn
        .call_method(
            Some("org.freedesktop.DBus"),
            "/org/freedesktop/DBus",
            Some("org.freedesktop.DBus"),
            "NameHasOwner",
            &("org.kde.StatusNotifierWatcher",),
        )
        .await
    else {
        return false;
    };
    reply.body().deserialize::<bool>().unwrap_or(false)
}

/// Probes `org.freedesktop.UPower` `OnBattery` property over pure-Rust `zbus`.
pub async fn is_on_battery() -> bool {
    let Ok(conn) = zbus::Connection::system().await else {
        return false;
    };
    let Ok(reply) = conn
        .call_method(
            Some("org.freedesktop.UPower"),
            "/org/freedesktop/UPower",
            Some("org.freedesktop.DBus.Properties"),
            "Get",
            &("org.freedesktop.UPower", "OnBattery"),
        )
        .await
    else {
        return false;
    };
    if let Ok(val) = reply.body().deserialize::<OwnedValue>() {
        if let Ok(b) = bool::try_from(val) {
            return b;
        }
    }
    false
}

/// Sends a desktop reminder notification via `org.freedesktop.Notifications` (zero `libnotify.so`).
pub async fn send_desktop_notification(
    summary: &str,
    body: &str,
    icon_name: &str,
    expire_ms: i32,
) -> Result<u32, String> {
    let conn = zbus::Connection::session()
        .await
        .map_err(|e| format!("D-Bus session unavailable: {e}"))?;
    let actions: Vec<&str> = Vec::new();
    let hints: HashMap<&str, Value<'_>> = HashMap::new();
    let reply = conn
        .call_method(
            Some("org.freedesktop.Notifications"),
            "/org/freedesktop/Notifications",
            Some("org.freedesktop.Notifications"),
            "Notify",
            &("Rock'n'Roll", 0u32, icon_name, summary, body, actions, hints, expire_ms),
        )
        .await
        .map_err(|e| format!("Notify failed: {e}"))?;
    Ok(reply.body().deserialize::<u32>().unwrap_or(0))
}

/// Inhibits session idle/screen-blanking via `org.freedesktop.portal.Inhibit` while in an active call.
pub async fn inhibit_idle(reason: &str) -> Result<OwnedObjectPath, String> {
    let conn = zbus::Connection::session()
        .await
        .map_err(|e| format!("D-Bus session unavailable: {e}"))?;
    let mut opts: HashMap<&str, Value<'_>> = HashMap::new();
    opts.insert("reason", Value::from(reason));
    // Flags: 8 = Idle
    let reply = conn
        .call_method(
            Some("org.freedesktop.portal.Desktop"),
            "/org/freedesktop/portal/desktop",
            Some("org.freedesktop.portal.Inhibit"),
            "Inhibit",
            &("", 8u32, opts),
        )
        .await
        .map_err(|e| format!("Portal Inhibit failed: {e}"))?;
    reply
        .body()
        .deserialize::<OwnedObjectPath>()
        .map_err(|e| format!("Invalid inhibit handle: {e}"))
}

/// Opens an HTTPS SSO / OAuth URL via `org.freedesktop.portal.OpenURI`, falling back to `xdg-open`.
pub async fn open_external_url(url: &str) -> Result<(), String> {
    if !url.starts_with("https://") && !url.starts_with("http://127.0.0.1") {
        return Err("Refusing to open non-HTTPS external URL".into());
    }
    if let Ok(conn) = zbus::Connection::session().await {
        let opts: HashMap<&str, Value<'_>> = HashMap::new();
        if conn
            .call_method(
                Some("org.freedesktop.portal.Desktop"),
                "/org/freedesktop/portal/desktop",
                Some("org.freedesktop.portal.OpenURI"),
                "OpenURI",
                &("", url, opts),
            )
            .await
            .is_ok()
        {
            return Ok(());
        }
    }
    std::process::Command::new("xdg-open")
        .arg(url)
        .spawn()
        .map(|_| ())
        .map_err(|e| format!("xdg-open failed: {e}"))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ScreenCastSessionSpec {
    pub source_types: u32,
    pub cursor_mode: u32,
    pub persist_mode: u32,
    pub restore_token: Option<String>,
}

impl Default for ScreenCastSessionSpec {
    fn default() -> Self {
        Self {
            source_types: 1 | 2, // Monitor | Window
            cursor_mode: 2,      // Embedded
            persist_mode: 2,     // Persist until explicitly revoked
            restore_token: None,
        }
    }
}

pub async fn check_screencast_portal_available() -> bool {
    let Ok(conn) = zbus::Connection::session().await else {
        return false;
    };
    conn.call_method(
        Some("org.freedesktop.DBus"),
        "/org/freedesktop/DBus",
        Some("org.freedesktop.DBus"),
        "NameHasOwner",
        &("org.freedesktop.portal.Desktop",),
    )
    .await
    .and_then(|r| r.body().deserialize::<bool>())
    .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gnome_wayland_pip_falls_back_to_xwayland_and_trayless_minimizes() {
        let gnome = detect_desktop_environment(Some("ubuntu:GNOME"), true);
        let caps = compute_compositor_capabilities(true, true, gnome, false);
        assert_eq!(caps.pip_strategy, PipPlacementStrategy::XWaylandAlwaysOnTop);
        assert_eq!(
            caps.active_call_close_action,
            WindowCloseAction::MinimizeAndRaisePipAndReleaseVideo
        );

        let kde = detect_desktop_environment(Some("KDE"), true);
        let kde_caps = compute_compositor_capabilities(true, true, kde, true);
        assert_eq!(kde_caps.pip_strategy, PipPlacementStrategy::WaylandLayerShell);
        assert_eq!(
            kde_caps.active_call_close_action,
            WindowCloseAction::HideToTrayAndReleaseVideo
        );
    }
}
