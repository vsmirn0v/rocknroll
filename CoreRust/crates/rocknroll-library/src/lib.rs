pub mod normalization;
pub mod obsidian;
pub mod paths;
pub mod schema;
pub mod store;

pub use normalization::{chunks, folded, sql_like_escaped, NoteChunk};
pub use obsidian::{
    ExportMode, ObsidianConflict, ObsidianExportResult, ObsidianExporter,
};
pub use paths::{
    default_user_data_dir, ensure_private_runtime_dir, has_explicit_data_dir_override,
    resolve_data_dir_from_args, resolve_data_dir_from_env, rocknroll_cache_dir,
    rocknroll_config_dir, rocknroll_runtime_dir, xdg_cache_home, xdg_config_home, xdg_data_home,
};
pub use schema::{CURRENT_VERSION, DDL};
pub use store::{
    ExportOutboxItem, LibraryError, MeetingHistorySummary, MeetingLibraryStore, MeetingNoteRecord,
    MeetingOutcomeRecord, MeetingSessionRecord, MeetingTaskRecord, SearchHit, SearchKind,
};
