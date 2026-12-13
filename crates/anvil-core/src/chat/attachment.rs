//! Photos, voice notes and documents sent in a conversation.
//!
//! An attachment is a message like any other: same history, same delivery
//! states, same encryption. Only its bytes travel separately, in pieces, so a
//! large file never holds up a message or a call. See `engine/files.rs`.

use std::path::PathBuf;

/// Largest file accepted, in either direction.
pub const MAX_FILE_SIZE: u64 = 100 * 1024 * 1024;

/// Most loudness samples kept for drawing a voice note.
pub const MAX_WAVEFORM: usize = 64;

const MAX_FILE_NAME: usize = 120;
const MAX_EXTENSION: usize = 8;

/// How an attachment should be shown.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum FileKind {
    /// Recorded in the chat, and played there.
    Voice,
    /// Shown as a picture.
    Image,
    /// Anything else. Shown by name.
    Document,
}

/// What the other side is told about a file before its bytes arrive.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FileInfo {
    /// How to show it.
    pub kind: FileKind,
    /// Name to show. Never used as a path.
    pub name: String,
    /// Exact size in bytes.
    pub size: u64,
    /// Length of a voice note. Zero for anything else.
    pub duration_ms: u32,
    /// Loudness over time, for drawing a voice note. Empty for anything else.
    pub waveform: Vec<u8>,
}

impl FileInfo {
    /// Bring everything a peer or the host controls within bounds.
    #[must_use]
    pub fn cleaned(mut self) -> Self {
        self.name = clean_name(&self.name);
        self.waveform.truncate(MAX_WAVEFORM);
        self
    }

    /// Whether the size is one we are willing to send or store.
    #[must_use]
    pub const fn has_valid_size(&self) -> bool {
        self.size > 0 && self.size <= MAX_FILE_SIZE
    }

    /// The name's extension, if it is safe to use in a path.
    #[must_use]
    pub fn extension(&self) -> Option<String> {
        let (_, extension) = self.name.rsplit_once('.')?;
        let safe = (1..=MAX_EXTENSION).contains(&extension.len())
            && extension.bytes().all(|byte| byte.is_ascii_alphanumeric());
        safe.then(|| extension.to_ascii_lowercase())
    }
}

/// A file belonging to a message, and where this device keeps it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Attachment {
    /// What it is.
    pub info: FileInfo,
    /// Where it is on this device. Incomplete until the message is delivered.
    pub path: PathBuf,
}

/// Reduce a name to something safe to show.
///
/// The sender picks it, so it may hold a path, or characters that reorder text
/// to make `exe.jpg` out of something that is not a picture.
fn clean_name(name: &str) -> String {
    let last = name.rsplit(['/', '\\']).next().unwrap_or_default();
    let shown: String = last
        .chars()
        .filter(|c| {
            !c.is_control()
                && !matches!(*c, '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{2069}' | '\u{FEFF}')
        })
        .collect();
    let shown = shown.trim();
    if shown.trim_matches('.').is_empty() {
        return "File".to_owned();
    }
    if shown.len() <= MAX_FILE_NAME {
        return shown.to_owned();
    }
    // The extension says what it is, so shorten what comes before it.
    let (stem, extension) = match shown.rsplit_once('.') {
        Some((stem, extension)) if extension.len() <= MAX_EXTENSION => (stem, extension),
        _ => (shown, ""),
    };
    let mut end = stem.len().min(MAX_FILE_NAME - MAX_EXTENSION - "….".len());
    while !stem.is_char_boundary(end) {
        end -= 1;
    }
    if extension.is_empty() {
        format!("{}…", &stem[..end])
    } else {
        format!("{}….{extension}", &stem[..end])
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn info(name: &str) -> FileInfo {
        FileInfo {
            kind: FileKind::Document,
            name: name.into(),
            size: 1,
            duration_ms: 0,
            waveform: vec![0; 500],
        }
        .cleaned()
    }

    #[test]
    fn names_cannot_carry_a_path_or_disguise_themselves() {
        assert_eq!(info("../../etc/passwd").name, "passwd");
        assert_eq!(info(r"C:\temp\notes.txt").name, "notes.txt");
        assert_eq!(info("photo\u{202E}gpj.exe").name, "photogpj.exe");
        assert_eq!(info("a\nb.txt").name, "ab.txt");
        for nothing in ["", "..", "a/", "  "] {
            assert_eq!(info(nothing).name, "File");
        }
    }

    #[test]
    fn a_long_name_keeps_its_extension() {
        let name = info(&format!("{}.pdf", "é".repeat(200))).name;
        assert!(name.len() <= MAX_FILE_NAME && name.ends_with("….pdf"), "{name}");
        assert!(info(&"x".repeat(500)).name.len() <= MAX_FILE_NAME);
    }

    #[test]
    fn only_plain_extensions_reach_the_disk() {
        assert_eq!(info("Photo.JPG").extension().as_deref(), Some("jpg"));
        assert_eq!(info("archive.tar.gz").extension().as_deref(), Some("gz"));
        for none in ["README", "odd.p-df", "long.extension", "dot."] {
            assert_eq!(info(none).extension(), None, "{none}");
        }
    }

    #[test]
    fn sizes_and_waveforms_are_bounded() {
        assert_eq!(info("a").waveform.len(), MAX_WAVEFORM);
        for (size, valid) in
            [(0, false), (1, true), (MAX_FILE_SIZE, true), (MAX_FILE_SIZE + 1, false)]
        {
            assert_eq!(FileInfo { size, ..info("a") }.has_valid_size(), valid);
        }
    }
}
