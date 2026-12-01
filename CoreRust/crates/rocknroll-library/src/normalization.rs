use serde::{Deserialize, Serialize};
use unicode_normalization::{char::is_combining_mark, UnicodeNormalization};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NoteChunk {
    pub id: String,
    pub session_id: String,
    pub note_id: String,
    pub note_revision: i64,
    pub ordinal: i64,
    pub start_offset: i64,
    pub end_offset: i64,
    pub start_line: i64,
    pub end_line: i64,
    pub text: String,
    pub text_folded: String,
}

/// Unicode case-insensitive + diacritic-insensitive folding for SQLite offline search
/// (handles Cyrillic and accented Latin identically without SQLite ICU).
pub fn folded(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for ch in text.nfd().filter(|c| !is_combining_mark(*c)) {
        for lower in ch.to_lowercase() {
            out.push(lower);
        }
    }
    out
}

pub fn sql_like_escaped(text: &str) -> String {
    text.replace('\\', "\\\\")
        .replace('%', "\\%")
        .replace('_', "\\_")
}

pub fn chunks(markdown: &str, note_id: &str, session_id: &str, revision: i64) -> Vec<NoteChunk> {
    let mut out = Vec::new();
    let mut block = String::new();
    let mut block_bytes = 0usize;
    let mut newlines = 0usize;
    let mut byte_offset = 0usize;
    let mut block_start_offset = 0usize;
    let mut line = 1usize;
    let mut block_start_line = 1usize;
    let mut ordinal = 0i64;

    let mut emit = |block: &mut String,
                    block_bytes: &mut usize,
                    newlines: &mut usize,
                    end_offset: usize,
                    end_line: usize,
                    block_start_offset: usize,
                    block_start_line: usize| {
        let clean = block.trim();
        let clean_owned = if clean.is_empty() {
            String::new()
        } else {
            clean.chars().take(4000).collect()
        };
        block.clear();
        *block_bytes = 0;
        *newlines = 0;
        if clean_owned.is_empty() {
            return;
        }
        let text_folded = folded(&clean_owned);
        out.push(NoteChunk {
            id: format!("{note_id}-{revision}-{ordinal}"),
            session_id: session_id.to_string(),
            note_id: note_id.to_string(),
            note_revision: revision,
            ordinal,
            start_offset: block_start_offset as i64,
            end_offset: end_offset as i64,
            start_line: block_start_line as i64,
            end_line: end_line as i64,
            text: clean_owned,
            text_folded,
        });
        ordinal += 1;
    };

    for ch in markdown.chars() {
        let bytes = ch.len_utf8();
        if block.is_empty() {
            block_start_offset = byte_offset;
            block_start_line = line;
        }
        block.push(ch);
        block_bytes += bytes;
        if ch == '\n' {
            newlines += 1;
            line += 1;
        }
        byte_offset += bytes;
        if block_bytes >= 4000 || newlines >= 40 {
            emit(
                &mut block,
                &mut block_bytes,
                &mut newlines,
                byte_offset,
                line,
                block_start_offset,
                block_start_line,
            );
        }
    }
    emit(
        &mut block,
        &mut block_bytes,
        &mut newlines,
        byte_offset,
        line,
        block_start_offset,
        block_start_line,
    );
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn folds_cyrillic_and_diacritics() {
        assert_eq!(folded("Запуск Релиза Café"), "запуск релиза cafe");
        assert_eq!(folded("Ёжик"), "ежик");
        assert_eq!(sql_like_escaped(r"100%_done\"), r"100\%\_done\\");
    }
}
