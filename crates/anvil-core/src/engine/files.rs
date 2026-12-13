//! Moving attachments between devices.
//!
//! ```text
//!   sender                         receiver
//!     FileOffer (name, size) ───────▶ shows the message
//!     FileChunk ────────────────────▶ writes it
//!     FileChunk ────────────────────▶
//!     ◀──────────────────── FileAck (bytes stored so far)
//! ```
//!
//! Everything goes through the same encrypted control channel as chat, which
//! delivers strictly in order. So only a little is ever sent ahead of what the
//! other side has confirmed: handed over whole, a large file would sit in front
//! of the next message or call for as long as it took to send.
//!
//! A transfer belongs to the path it started on and ends with it. Nothing is
//! resumed: the sender is told, and can send it again.

use std::fs::{self, File};
use std::io::{Read as _, Write as _};
use std::path::{Path, PathBuf};

use super::Engine;
use crate::chat::{Attachment, DeliveryState, FileInfo, Message, MessageId};
use crate::crypto::AppControl;
use crate::transport::PathKind;
use crate::{Event, PathId, PeerId};

/// Progress is reported this many times per file at most.
const PROGRESS_STEPS: u64 = 50;

#[derive(Debug)]
struct Sending {
    id: MessageId,
    path: PathId,
    to: PeerId,
    file: File,
    info: FileInfo,
    /// Bytes per chunk, and how many may be sent ahead of confirmation.
    chunk: u64,
    window: u64,
    offered: bool,
    sent: u64,
    confirmed: u64,
}

#[derive(Debug)]
struct Receiving {
    id: MessageId,
    path: PathId,
    from: PeerId,
    file: File,
    stored_at: PathBuf,
    size: u64,
    received: u64,
}

/// Files on their way in or out. On each path, one at a time each way.
#[derive(Debug, Default)]
pub(super) struct Files {
    sending: Vec<Sending>,
    receiving: Vec<Receiving>,
}

impl Engine {
    pub(super) fn send_file(&mut self, to: PeerId, source: &Path, info: FileInfo) {
        let opened = File::open(source).and_then(|file| {
            let size = file.metadata()?.len();
            Ok((file, size))
        });
        let (file, size) = match opened {
            Ok(opened) => opened,
            Err(error) => {
                self.emit_error_message("chat", format!("could not read that file: {error}"));
                return;
            }
        };
        let info = FileInfo { size, ..info }.cleaned();
        if !info.has_valid_size() {
            let problem =
                if size == 0 { "that file is empty" } else { "files can be up to 100 MB" };
            self.emit_error_message("chat", problem.into());
            return;
        }

        let attachment = Attachment { info: info.clone(), path: source.to_owned() };
        let message = Message::compose_file(self.local_peer_id, to, attachment, self.clock.now());
        let id = message.id;
        self.history.record(message.clone());
        self.sink.emit(Event::MessageReceived { message });

        let Some(path) = self.transport.active_path(to) else {
            self.set_delivery(id, DeliveryState::Undeliverable);
            return;
        };
        // Wi-Fi Aware carries a couple of hundred bytes at a time and gives up
        // on a record that waits too long behind others.
        let (chunk, ahead) = match path.kind {
            PathKind::WifiAware => (4 * 1024, 2),
            _ => (16 * 1024, 16),
        };
        let path = path.id;
        self.files.sending.push(Sending {
            id,
            path,
            to,
            file,
            info,
            chunk,
            window: chunk * ahead,
            offered: false,
            sent: 0,
            confirmed: 0,
        });
        self.continue_sending(path);
    }

    /// Send whatever the path's current file is allowed to.
    fn continue_sending(&mut self, path: PathId) {
        while let Some(index) = self.files.sending.iter().position(|file| file.path == path) {
            let sending = &mut self.files.sending[index];
            let record = if !sending.offered {
                sending.offered = true;
                Some(AppControl::FileOffer { id: sending.id, info: sending.info.clone() })
            } else if sending.sent < sending.info.size
                && sending.sent - sending.confirmed < sending.window
            {
                let mut data = Vec::new();
                let wanted = sending.chunk.min(sending.info.size - sending.sent);
                let read = (&mut sending.file).take(wanted).read_to_end(&mut data);
                sending.sent += data.len() as u64;
                // Short if the file has shrunk since it was offered.
                (read.is_ok() && data.len() as u64 == wanted)
                    .then_some(AppControl::FileChunk { id: sending.id, data })
            } else {
                return;
            };

            let id = sending.id;
            if record.is_none_or(|record| self.send_control_on(path, record).is_err()) {
                self.files.sending.remove(index);
                let _ = self.send_control_on(path, AppControl::FileCancel { id });
                self.set_delivery(id, DeliveryState::Undeliverable);
            }
        }
    }

    pub(super) fn handle_file_ack(&mut self, path: PathId, id: MessageId, received: u64) {
        let Some(index) =
            self.files.sending.iter().position(|file| file.path == path && file.id == id)
        else {
            return;
        };
        let sending = &mut self.files.sending[index];
        if received <= sending.confirmed || received > sending.sent {
            return;
        }
        let (before, size, to) = (sending.confirmed, sending.info.size, sending.to);
        sending.confirmed = received;
        if received == size {
            self.files.sending.remove(index);
            self.set_delivery(id, DeliveryState::Delivered);
            self.contacted(to);
        } else {
            self.report_progress(id, before, received, size);
        }
        self.continue_sending(path);
    }

    pub(super) fn handle_file_cancel(&mut self, path: PathId, id: MessageId) {
        let sending = self.files.sending.iter().position(|file| file.path == path && file.id == id);
        if let Some(index) = sending {
            self.files.sending.remove(index);
            self.set_delivery(id, DeliveryState::Undeliverable);
            self.continue_sending(path);
        } else if let Some(index) = self.receiving(path, id) {
            self.abandon(index);
        }
    }

    pub(super) fn handle_file_offer(
        &mut self,
        path: PathId,
        from: PeerId,
        id: MessageId,
        info: FileInfo,
    ) {
        // Files are sent one after another, so whatever came before is over.
        if let Some(index) = self.files.receiving.iter().position(|file| file.path == path) {
            self.abandon(index);
        }
        let info = info.cleaned();
        let Some((file, stored_at)) = self.create_file(id, &info) else {
            let _ = self.send_control_on(path, AppControl::FileCancel { id });
            return;
        };
        let size = info.size;
        let attachment = Attachment { info, path: stored_at.clone() };
        let message = Message::received_file(id, from, attachment, self.clock.now());
        self.history.record(message.clone());
        self.sink.emit(Event::MessageReceived { message });
        self.files.receiving.push(Receiving { id, path, from, file, stored_at, size, received: 0 });
    }

    /// Somewhere to put an offered file, or `None` to refuse it.
    fn create_file(&self, id: MessageId, info: &FileInfo) -> Option<(File, PathBuf)> {
        let directory = self.config.files_dir.as_ref()?;
        if !info.has_valid_size() {
            return None;
        }
        // Named by id: the sender's own name must never choose a path.
        let mut path = directory.join(id.to_hex());
        if let Some(extension) = info.extension() {
            path.set_extension(extension);
        }
        let created = fs::create_dir_all(directory)
            .and_then(|()| File::options().write(true).create_new(true).open(&path));
        match created {
            Ok(file) => Some((file, path)),
            Err(error) => {
                tracing::warn!(%error, "could not store an incoming file");
                None
            }
        }
    }

    pub(super) fn handle_file_chunk(&mut self, path: PathId, id: MessageId, data: &[u8]) {
        // Chunks already on their way when a transfer ended are expected.
        let Some(index) = self.receiving(path, id) else { return };
        let receiving = &mut self.files.receiving[index];
        let before = receiving.received;
        let (after, size, from) = (before + data.len() as u64, receiving.size, receiving.from);
        if data.is_empty() || after > size || receiving.file.write_all(data).is_err() {
            self.abandon(index);
            let _ = self.send_control_on(path, AppControl::FileCancel { id });
            return;
        }
        receiving.received = after;
        if after == size {
            self.files.receiving.remove(index);
            self.set_delivery(id, DeliveryState::Delivered);
            self.contacted(from);
        } else {
            self.report_progress(id, before, after, size);
        }
        let _ = self.send_control_on(path, AppControl::FileAck { id, received: after });
    }

    /// A path has gone, and every transfer on it.
    pub(super) fn end_transfers_on(&mut self, path: PathId) {
        while let Some(index) = self.files.sending.iter().position(|file| file.path == path) {
            let id = self.files.sending.remove(index).id;
            self.set_delivery(id, DeliveryState::Undeliverable);
        }
        while let Some(index) = self.files.receiving.iter().position(|file| file.path == path) {
            self.abandon(index);
        }
    }

    fn receiving(&self, path: PathId, id: MessageId) -> Option<usize> {
        self.files.receiving.iter().position(|file| file.path == path && file.id == id)
    }

    /// Give up on an incoming file. Half of one is no use to anyone.
    fn abandon(&mut self, index: usize) {
        let receiving = self.files.receiving.remove(index);
        let _ = fs::remove_file(&receiving.stored_at);
        self.set_delivery(receiving.id, DeliveryState::Undeliverable);
    }

    fn report_progress(&self, id: MessageId, before: u64, done: u64, total: u64) {
        if before * PROGRESS_STEPS / total != done * PROGRESS_STEPS / total {
            self.sink.emit(Event::MessageProgress { id, done, total });
        }
    }
}
