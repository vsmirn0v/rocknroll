use rocknroll_library::MeetingLibraryStore;
use rocknroll_mcp::{McpProfile, McpServer};
use std::io::{self, BufRead, Write};
use std::path::PathBuf;

fn resolve_data_dir() -> PathBuf {
    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        if arg == "--data-dir" {
            if let Some(dir) = args.next() {
                return PathBuf::from(dir);
            }
        }
    }
    if let Ok(env_dir) = std::env::var("ROCKNROLL_DATA_DIR") {
        if !env_dir.trim().is_empty() {
            return PathBuf::from(env_dir);
        }
    }
    if let Ok(local_app_data) = std::env::var("LOCALAPPDATA") {
        return PathBuf::from(local_app_data).join("RockNRoll");
    }
    if let Ok(home) = std::env::var("HOME") {
        return PathBuf::from(home).join(".rocknroll");
    }
    std::env::temp_dir().join("rocknroll")
}

fn main() {
    let data_dir = resolve_data_dir();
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
