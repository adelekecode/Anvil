//! Session-encrypted application control carried over reliable QUIC streams.

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{ChaCha20Poly1305, Nonce};
use zeroize::ZeroizeOnDrop;

use crate::chat::{FileInfo, FileKind, MessageId};
use crate::{CryptoError, ProtocolError, Result};

const MAGIC: &[u8; 4] = b"CTL1";

/// Live application actions exchanged after identity authentication.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AppControl {
    /// Ask the authenticated peer to ring.
    ///
    /// Carries the caller's media key rather than sending it separately:
    /// reliable records travel on independent QUIC streams, so a key that
    /// followed in its own record could arrive out of order.
    CallRequest {
        /// Key the caller's voice will be sealed with, for this call only.
        key: [u8; 32],
        /// Per-key nonce salt.
        salt: [u8; 12],
    },
    /// Answer a pending call.
    CallAccept {
        /// Key the callee's voice will be sealed with, for this call only.
        key: [u8; 32],
        /// Per-key nonce salt.
        salt: [u8; 12],
    },
    /// Decline a pending call.
    CallDecline,
    /// End a ringing or active call.
    CallEnd,
    /// Live direct chat message.
    Chat {
        /// Sender-generated message id.
        id: MessageId,
        /// UTF-8 body.
        body: String,
    },
    /// Application-level receipt for a chat message.
    ChatAck {
        /// Acknowledged id.
        id: MessageId,
    },
    /// A file is about to follow, in order, as [`AppControl::FileChunk`]s.
    FileOffer {
        /// Sender-generated id of the message it belongs to.
        id: MessageId,
        /// What it is.
        info: FileInfo,
    },
    /// The next piece of an offered file.
    FileChunk {
        /// Which file.
        id: MessageId,
        /// Its bytes.
        data: Vec<u8>,
    },
    /// How much of a file has been stored. All of it means it was delivered.
    FileAck {
        /// Which file.
        id: MessageId,
        /// Bytes stored so far.
        received: u64,
    },
    /// Either side gives up on a file.
    FileCancel {
        /// Which file.
        id: MessageId,
    },
    /// Present a human-entered room code to an authenticated nearby host.
    RoomJoin {
        /// Normalized displayed code.
        code: String,
    },
    /// Host admitted this peer and supplied the stable room identity.
    RoomAccept {
        /// Full room id.
        room_id: [u8; 16],
        /// Membership epoch after admission.
        epoch: u64,
    },
    /// Deliver this authenticated sender's media key for one room epoch.
    MediaKey {
        /// Room membership epoch.
        epoch: u64,
        /// ChaCha20-Poly1305 key.
        key: [u8; 32],
        /// Per-key nonce salt.
        salt: [u8; 12],
    },
}

/// Per-path ordered encryption state. Sequence numbers are never reused.
///
/// The nonce is the sequence number and both ends count from zero, so each
/// direction must have its own key.
#[derive(ZeroizeOnDrop)]
pub struct SecureControl {
    send_key: [u8; 32],
    receive_key: [u8; 32],
    send_sequence: u64,
    receive_sequence: u64,
}

impl core::fmt::Debug for SecureControl {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("SecureControl")
            .field("send_sequence", &self.send_sequence)
            .field("receive_sequence", &self.receive_sequence)
            .finish_non_exhaustive()
    }
}

impl SecureControl {
    /// Install the per-direction keys derived by the X25519 handshake.
    #[must_use]
    pub const fn new(send_key: [u8; 32], receive_key: [u8; 32]) -> Self {
        Self { send_key, receive_key, send_sequence: 0, receive_sequence: 0 }
    }

    /// Encrypt one control record with its sequence bound as associated data.
    pub fn seal(&mut self, message: &AppControl) -> Result<Vec<u8>> {
        let sequence = self.send_sequence;
        self.send_sequence = self
            .send_sequence
            .checked_add(1)
            .ok_or(CryptoError::HandshakeFailed("control sequence exhausted"))?;
        let plaintext = encode(message)?;
        let mut associated = [0u8; 12];
        associated[..4].copy_from_slice(MAGIC);
        associated[4..].copy_from_slice(&sequence.to_be_bytes());
        let cipher = ChaCha20Poly1305::new((&self.send_key).into());
        let ciphertext = cipher
            .encrypt(
                Nonce::from_slice(&nonce(sequence)),
                Payload { msg: &plaintext, aad: &associated },
            )
            .map_err(|_| CryptoError::AuthenticationFailed)?;
        let mut out = associated.to_vec();
        out.extend_from_slice(&ciphertext);
        Ok(out)
    }

    /// Authenticate, order-check and decode one control record.
    pub fn open(&mut self, record: &[u8]) -> Result<AppControl> {
        if record.len() < 12 + 16 || &record[..4] != MAGIC {
            return Err(ProtocolError::Malformed("invalid encrypted control record").into());
        }
        let sequence = u64::from_be_bytes(record[4..12].try_into().expect("checked length"));
        if sequence != self.receive_sequence {
            return Err(CryptoError::ReplayRejected.into());
        }
        let cipher = ChaCha20Poly1305::new((&self.receive_key).into());
        let plaintext = cipher
            .decrypt(
                Nonce::from_slice(&nonce(sequence)),
                Payload { msg: &record[12..], aad: &record[..12] },
            )
            .map_err(|_| CryptoError::AuthenticationFailed)?;
        let message = decode(&plaintext)?;
        self.receive_sequence += 1;
        Ok(message)
    }

    /// Whether bytes are an encrypted application record.
    #[must_use]
    pub fn is_record(record: &[u8]) -> bool {
        record.starts_with(MAGIC)
    }
}

fn nonce(sequence: u64) -> [u8; 12] {
    let mut nonce = [0u8; 12];
    nonce[..4].copy_from_slice(b"CTRL");
    nonce[4..].copy_from_slice(&sequence.to_be_bytes());
    nonce
}

fn encode(message: &AppControl) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    match message {
        AppControl::CallRequest { key, salt } => {
            out.push(1);
            out.extend_from_slice(key);
            out.extend_from_slice(salt);
        }
        AppControl::CallAccept { key, salt } => {
            out.push(2);
            out.extend_from_slice(key);
            out.extend_from_slice(salt);
        }
        AppControl::CallDecline => out.push(3),
        AppControl::CallEnd => out.push(4),
        AppControl::Chat { id, body } => {
            let body = body.as_bytes();
            let length = u16::try_from(body.len())
                .map_err(|_| ProtocolError::Malformed("chat body too large"))?;
            out.push(5);
            out.extend_from_slice(&id.0);
            out.extend_from_slice(&length.to_be_bytes());
            out.extend_from_slice(body);
        }
        AppControl::ChatAck { id } => {
            out.push(6);
            out.extend_from_slice(&id.0);
        }
        AppControl::RoomJoin { code } => {
            let code = code.as_bytes();
            let length = u8::try_from(code.len())
                .map_err(|_| ProtocolError::Malformed("room code too long"))?;
            out.push(7);
            out.push(length);
            out.extend_from_slice(code);
        }
        AppControl::RoomAccept { room_id, epoch } => {
            out.push(8);
            out.extend_from_slice(room_id);
            out.extend_from_slice(&epoch.to_be_bytes());
        }
        AppControl::MediaKey { epoch, key, salt } => {
            out.push(9);
            out.extend_from_slice(&epoch.to_be_bytes());
            out.extend_from_slice(key);
            out.extend_from_slice(salt);
        }
        AppControl::FileOffer { id, info } => {
            let name = info.name.as_bytes();
            let name_length = u8::try_from(name.len())
                .map_err(|_| ProtocolError::Malformed("file name too long"))?;
            out.push(10);
            out.extend_from_slice(&id.0);
            out.push(match info.kind {
                FileKind::Voice => 1,
                FileKind::Image => 2,
                FileKind::Document => 3,
            });
            out.extend_from_slice(&info.size.to_be_bytes());
            out.extend_from_slice(&info.duration_ms.to_be_bytes());
            out.push(name_length);
            out.extend_from_slice(name);
            // Whatever is left is the waveform.
            out.extend_from_slice(&info.waveform);
        }
        AppControl::FileChunk { id, data } => {
            out.push(11);
            out.extend_from_slice(&id.0);
            out.extend_from_slice(data);
        }
        AppControl::FileAck { id, received } => {
            out.push(12);
            out.extend_from_slice(&id.0);
            out.extend_from_slice(&received.to_be_bytes());
        }
        AppControl::FileCancel { id } => {
            out.push(13);
            out.extend_from_slice(&id.0);
        }
    }
    Ok(out)
}

fn decode(bytes: &[u8]) -> Result<AppControl> {
    let Some(kind) = bytes.first().copied() else {
        return Err(ProtocolError::Malformed("empty application control").into());
    };
    Ok(match kind {
        1 if bytes.len() == 45 => {
            let (key, salt) = decode_media_key(&bytes[1..]);
            AppControl::CallRequest { key, salt }
        }
        2 if bytes.len() == 45 => {
            let (key, salt) = decode_media_key(&bytes[1..]);
            AppControl::CallAccept { key, salt }
        }
        3 if bytes.len() == 1 => AppControl::CallDecline,
        4 if bytes.len() == 1 => AppControl::CallEnd,
        5 if bytes.len() >= 15 => {
            let mut id = [0u8; 12];
            id.copy_from_slice(&bytes[1..13]);
            let length = u16::from_be_bytes([bytes[13], bytes[14]]) as usize;
            if bytes.len() != 15 + length {
                return Err(ProtocolError::Malformed("invalid chat length").into());
            }
            let body = std::str::from_utf8(&bytes[15..])
                .map_err(|_| ProtocolError::Malformed("chat is not UTF-8"))?
                .to_owned();
            AppControl::Chat { id: MessageId(id), body }
        }
        6 if bytes.len() == 13 => {
            let mut id = [0u8; 12];
            id.copy_from_slice(&bytes[1..]);
            AppControl::ChatAck { id: MessageId(id) }
        }
        7 if bytes.len() >= 2 => {
            let length = bytes[1] as usize;
            if bytes.len() != 2 + length {
                return Err(ProtocolError::Malformed("invalid room code length").into());
            }
            let code = std::str::from_utf8(&bytes[2..])
                .map_err(|_| ProtocolError::Malformed("room code is not UTF-8"))?
                .to_owned();
            AppControl::RoomJoin { code }
        }
        8 if bytes.len() == 25 => {
            let mut room_id = [0u8; 16];
            room_id.copy_from_slice(&bytes[1..17]);
            let epoch = u64::from_be_bytes(bytes[17..25].try_into().expect("checked length"));
            AppControl::RoomAccept { room_id, epoch }
        }
        9 if bytes.len() == 53 => {
            let epoch = u64::from_be_bytes(bytes[1..9].try_into().expect("checked length"));
            let (key, salt) = decode_media_key(&bytes[9..]);
            AppControl::MediaKey { epoch, key, salt }
        }
        10 if bytes.len() >= 27 => {
            let kind = match bytes[13] {
                1 => FileKind::Voice,
                2 => FileKind::Image,
                _ => FileKind::Document,
            };
            let size = u64::from_be_bytes(bytes[14..22].try_into().expect("checked length"));
            let duration_ms = u32::from_be_bytes(bytes[22..26].try_into().expect("checked length"));
            let (name, waveform) = bytes[27..]
                .split_at_checked(bytes[26] as usize)
                .ok_or(ProtocolError::Malformed("invalid file name length"))?;
            let name = std::str::from_utf8(name)
                .map_err(|_| ProtocolError::Malformed("file name is not UTF-8"))?
                .to_owned();
            let waveform = waveform.to_vec();
            AppControl::FileOffer {
                id: decode_id(bytes),
                info: FileInfo { kind, name, size, duration_ms, waveform },
            }
        }
        11 if bytes.len() > 13 => {
            AppControl::FileChunk { id: decode_id(bytes), data: bytes[13..].to_vec() }
        }
        12 if bytes.len() == 21 => AppControl::FileAck {
            id: decode_id(bytes),
            received: u64::from_be_bytes(bytes[13..].try_into().expect("checked length")),
        },
        13 if bytes.len() == 13 => AppControl::FileCancel { id: decode_id(bytes) },
        _ => return Err(ProtocolError::Malformed("unknown application control").into()),
    })
}

/// The message id after the tag. The caller has already checked it is there.
fn decode_id(bytes: &[u8]) -> MessageId {
    let mut id = [0u8; 12];
    id.copy_from_slice(&bytes[1..13]);
    MessageId(id)
}

/// Split `key ‖ salt`. The caller has already checked that 44 bytes are there.
fn decode_media_key(bytes: &[u8]) -> ([u8; 32], [u8; 12]) {
    let mut key = [0u8; 32];
    key.copy_from_slice(&bytes[..32]);
    let mut salt = [0u8; 12];
    salt.copy_from_slice(&bytes[32..44]);
    (key, salt)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn control_is_encrypted_and_ordered() {
        let mut sender = SecureControl::new([7; 32], [1; 32]);
        let mut receiver = SecureControl::new([1; 32], [7; 32]);
        let record = sender.seal(&AppControl::CallEnd).unwrap();
        assert!(record.len() > 1);
        assert_eq!(receiver.open(&record).unwrap(), AppControl::CallEnd);
        assert!(receiver.open(&record).is_err());
    }

    #[test]
    fn chat_round_trips() {
        let id = MessageId([3; 12]);
        let message = AppControl::Chat { id, body: "hello".into() };
        let mut sender = SecureControl::new([9; 32], [1; 32]);
        let mut receiver = SecureControl::new([1; 32], [9; 32]);
        assert_eq!(receiver.open(&sender.seal(&message).unwrap()).unwrap(), message);
    }
    #[test]
    fn media_keys_round_trip_in_every_record_that_carries_one() {
        let mut key = [0u8; 32];
        key.iter_mut().zip(1..).for_each(|(byte, n)| *byte = n);
        let mut salt = [0u8; 12];
        salt.iter_mut().zip(100..).for_each(|(byte, n)| *byte = n);
        for message in [
            AppControl::CallRequest { key, salt },
            AppControl::CallAccept { key, salt },
            AppControl::MediaKey { epoch: 7, key, salt },
        ] {
            assert_eq!(decode(&encode(&message).unwrap()).unwrap(), message);
        }
    }

    #[test]
    fn file_records_round_trip() {
        let id = MessageId([3; 12]);
        let info = FileInfo {
            kind: FileKind::Voice,
            name: "Né.m4a".into(),
            size: 70_000,
            duration_ms: 4_200,
            waveform: vec![0, 128, 255],
        };
        let bare = FileInfo {
            kind: FileKind::Document,
            name: String::new(),
            waveform: Vec::new(),
            ..info.clone()
        };
        for message in [
            AppControl::FileOffer { id, info },
            AppControl::FileOffer { id, info: bare },
            AppControl::FileChunk { id, data: vec![9; 16 * 1024] },
            AppControl::FileAck { id, received: 70_000 },
            AppControl::FileCancel { id },
        ] {
            assert_eq!(decode(&encode(&message).unwrap()).unwrap(), message);
        }
    }

    #[test]
    fn truncated_file_records_are_malformed() {
        for kind in 10..=13 {
            for length in 1..13 {
                assert!(decode(&vec![kind; length]).is_err());
            }
        }
        // A name said to be longer than what is there.
        let mut offer = vec![10; 27];
        offer[26] = 1;
        assert!(decode(&offer).is_err());
    }

    #[test]
    fn a_call_record_without_its_key_is_malformed() {
        for kind in [1, 2] {
            assert!(decode(&[kind]).is_err());
            assert!(decode(&[kind; 44]).is_err());
            assert!(decode(&[kind; 46]).is_err());
        }
    }
}
