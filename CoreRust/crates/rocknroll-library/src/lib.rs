pub mod normalization;
pub mod obsidian;
pub mod schema;
pub mod store;

pub use normalization::{chunks, folded, sql_like_escaped, NoteChunk};
pub use obsidian::{
    ExportMode, ObsidianConflict, ObsidianExportResult, ObsidianExporter,
};
pub use schema::{CURRENT_VERSION, DDL};
pub use store::{
    ExportOutboxItem, LibraryError, MeetingHistorySummary, MeetingLibraryStore, MeetingNoteRecord,
    MeetingOutcomeRecord, MeetingSessionRecord, MeetingTaskRecord, SearchHit, SearchKind,
};
