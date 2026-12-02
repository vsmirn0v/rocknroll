use rocknroll_library::{
    has_explicit_data_dir_override, resolve_data_dir_from_env, MeetingLibraryStore,
};
use rocknroll_mcp::{McpProfile, McpServer};
use std::io::{self, BufRead, Write};

fn is_offline_forced() -> bool {
    std::env::args().skip(1).any(|a| a == "--offline")
}

fn main() {
    #[cfg(target_os = "linux")]
    if !is_offline_forced() && !has_explicit_data_dir_override() {
        if let Ok(sock_path) = rocknroll_mcp::default_mcp_socket_path() {
            if let Ok(true) = rocknroll_mcp::try_proxy_stdio_to_socket(&sock_path) {
                return;
            }
        }
    }
    let _ = is_offline_forced();
    let _ = has_explicit_data_dir_override();

    let data_dir = resolve_data_dir_from_env();
    let db_path = data_dir.join("MeetingLibrary").join("library.sqlite3");
    let store = MeetingLibraryStore::open(&db_path).expect("failed to open MeetingLibrary store");
    let mut server = McpServer::new(McpProfile::Offline, store);

    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut out = io::BufWriter::new(stdout.lock());

    for line in stdin.lock().lines() {
        let Ok(raw) = line else {
            break;
        };
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(reply) = server.handle_json_rpc(trimmed) {
            let _ = writeln!(out, "{reply}");
            let _ = out.flush();
        }
    }
}
