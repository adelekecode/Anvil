//! Known peers and trust-on-first-use.
//!
//! Anvil has no certificate authority and no directory, so the only thing it can
//! honestly tell a user is: *is this the same device you talked to before?*
//! That is SSH's model, and it is the right one here for the same reason — the
//! alternative would be inventing an authority Anvil deliberately does not have.
//!
//! ```text
//!   first meeting   →  record the key.        "Daniel — new"
//!   same key again  →  recognise it.          "Daniel ★"
//!   same name, new key →  WARN. LOUDLY.       "Daniel's identity has changed"
//! ```
//!
//! ## The attack this defends against
//!
//! Display names are free. Anyone in radio range can advertise "Daniel". Without
//! this, a stranger typing the right name is indistinguishable from the person
//! you spoke to yesterday.
//!
//! With it, the impostor is a **new peer who happens to share a name** — which
//! the UI can show plainly — and the far more dangerous case, someone
//! substituting a new key for a name you already trust, produces an explicit
//! warning rather than silence.
//!
//! ## What TOFU does not defend against
//!
//! The *first* meeting. If the very first "Daniel" you meet is an impostor, TOFU
//! faithfully remembers the impostor. That is inherent to the model, and it is
//! why out-of-band verification (QR, in person) exists as a second step: it
//! upgrades a peer from "same as last time" to "confirmed by a human".
//!
//! The honest summary for the UI: **unverified means unverified**, not "probably
//! fine".

use std::collections::HashMap;

use crate::time::{Monotonic, WallClock};
use crate::PeerId;

use super::{Fingerprint, PublicIdentity};

/// First byte of the stored form, so it can change later.
const STORED_VERSION: u8 = 1;

/// Most contacts worth keeping. Platform keystores are not databases.
const MOST_CONTACTS: usize = 500;

/// Contact within this long of the last is the same conversation, and not
/// worth another write to storage.
const SAME_CONVERSATION_SECS: u64 = 60;

/// How much a user has confirmed about a peer.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrustState {
    /// Seen and remembered, never confirmed out of band.
    ///
    /// The normal state for almost everyone. Not a warning — just not a promise.
    Unverified,

    /// Confirmed out of band: QR scan, or comparing fingerprints in person.
    Verified,

    /// A peer claiming a known name presented a **different key**.
    ///
    /// The dangerous state. Either the person reinstalled Anvil — which
    /// genuinely regenerates their identity — or someone is impersonating them.
    /// Anvil cannot tell which, and must not guess.
    Changed,
}

impl TrustState {
    /// Whether the UI should show a warning.
    #[must_use]
    pub const fn needs_warning(self) -> bool {
        matches!(self, Self::Changed)
    }
}

/// A peer this device has met before. Stored locally, and only locally.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct KnownPeer {
    /// Cryptographic identity.
    pub peer_id: PeerId,
    /// Public identity key, as first recorded.
    pub public_key: [u8; 32],
    /// Most recent display name they advertised.
    pub display_name: String,
    /// First time we met.
    pub first_seen: Monotonic,
    /// Most recent contact.
    pub last_seen: Monotonic,
    /// Trust state.
    pub trust: TrustState,
    /// Fingerprint of the key we previously trusted, when trust is
    /// [`TrustState::Changed`], so the UI can show what changed rather than
    /// just that something did.
    pub previous_fingerprint: Option<Fingerprint>,
    /// When we last talked, if we ever have.
    ///
    /// This is what separates a contact from a passer-by. Devices introduce
    /// themselves to everyone in range, so only people with a value here are
    /// shown as connections or remembered across restarts.
    pub last_contact: Option<WallClock>,
}

impl KnownPeer {
    /// Fingerprint of the current key.
    #[must_use]
    pub fn fingerprint(&self) -> Fingerprint {
        Fingerprint::of(self.peer_id)
    }
}

/// What happened when a peer presented an identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum TofuOutcome {
    /// Never met before. Recorded.
    FirstContact,

    /// Same key, same name.
    Recognised,

    /// Same key, different name. Not suspicious on its own — people rename
    /// themselves — but worth showing, because a *sudden* rename to match
    /// someone else is a social attack even when the crypto is honest.
    Renamed {
        /// What we knew them as.
        previous_name: String,
    },

    /// **Same name, different key.** The warning case.
    IdentityChanged {
        /// Fingerprint we previously trusted for this name.
        previous_fingerprint: Fingerprint,
        /// Fingerprint now being presented.
        new_fingerprint: Fingerprint,
    },
}

impl TofuOutcome {
    /// Whether this should be surfaced to the user rather than logged.
    #[must_use]
    pub const fn is_noteworthy(&self) -> bool {
        matches!(self, Self::IdentityChanged { .. } | Self::Renamed { .. })
    }
}

/// Everyone this device has met. On-device only; never synced anywhere.
#[derive(Debug, Default)]
pub struct KnownPeers {
    peers: HashMap<PeerId, KnownPeer>,
}

impl KnownPeers {
    /// An empty store.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// Record a peer that has just completed an authenticated handshake.
    ///
    /// Only call this **after** the peer has proved possession of the private
    /// key. Recording an unauthenticated claim would let anyone poison the
    /// store by advertising, which would turn the identity-change warning from
    /// a defence into a nuisance that trains users to dismiss it.
    pub fn observe(
        &mut self,
        peer_id: PeerId,
        public_key: [u8; 32],
        display_name: &str,
        now: Monotonic,
    ) -> TofuOutcome {
        // Same key: a peer we know. Keys are identities, so this is the
        // authoritative match.
        if let Some(known) = self.peers.get_mut(&peer_id) {
            known.last_seen = now;

            if known.display_name != display_name {
                let previous_name =
                    core::mem::replace(&mut known.display_name, display_name.to_owned());
                return TofuOutcome::Renamed { previous_name };
            }
            return TofuOutcome::Recognised;
        }

        // Different key. Do we already trust *this name* with another key?
        let collision = self
            .peers
            .values()
            .find(|known| known.display_name == display_name)
            .map(|known| (known.peer_id, known.fingerprint()));

        let new_fingerprint = Fingerprint::of(peer_id);

        let (trust, previous_fingerprint, outcome) = match collision {
            Some((_, previous_fingerprint)) => (
                TrustState::Changed,
                Some(previous_fingerprint),
                TofuOutcome::IdentityChanged { previous_fingerprint, new_fingerprint },
            ),
            None => (TrustState::Unverified, None, TofuOutcome::FirstContact),
        };

        self.peers.insert(
            peer_id,
            KnownPeer {
                peer_id,
                public_key,
                display_name: display_name.to_owned(),
                first_seen: now,
                last_seen: now,
                trust,
                previous_fingerprint,
                last_contact: None,
            },
        );

        outcome
    }

    /// Mark a peer verified after an out-of-band check.
    ///
    /// Clears any previous change warning: the user has looked at the new key
    /// and accepted it, which is exactly the human judgement the warning was
    /// asking for.
    pub fn mark_verified(&mut self, peer_id: PeerId) -> bool {
        let Some(known) = self.peers.get_mut(&peer_id) else {
            return false;
        };
        known.trust = TrustState::Verified;
        known.previous_fingerprint = None;
        true
    }

    /// Accept a changed identity without verifying it — "yes, they reinstalled".
    ///
    /// Downgrades to [`TrustState::Unverified`] rather than up to `Verified`,
    /// because dismissing a warning is not the same as checking a fingerprint
    /// and should not be recorded as though it were.
    pub fn accept_change(&mut self, peer_id: PeerId) -> bool {
        let Some(known) = self.peers.get_mut(&peer_id) else {
            return false;
        };
        known.trust = TrustState::Unverified;
        known.previous_fingerprint = None;
        true
    }

    /// Note that we talked to someone: a call, a message, a shared room.
    ///
    /// Returns whether that is news worth saving.
    pub fn contacted(&mut self, peer_id: PeerId, at: WallClock) -> bool {
        let Some(known) = self.peers.get_mut(&peer_id) else {
            return false;
        };
        if known.last_contact.is_some_and(|last| last.0.abs_diff(at.0) < SAME_CONVERSATION_SECS) {
            return false;
        }
        known.last_contact = Some(at);
        true
    }

    /// Whether we have talked to this peer.
    #[must_use]
    pub fn is_contact(&self, peer_id: PeerId) -> bool {
        self.get(peer_id).is_some_and(|known| known.last_contact.is_some())
    }

    /// Everyone we have talked to, most recent first.
    #[must_use]
    pub fn contacts(&self) -> Vec<&KnownPeer> {
        let mut contacts: Vec<&KnownPeer> =
            self.peers.values().filter(|known| known.last_contact.is_some()).collect();
        contacts
            .sort_by(|a, b| b.last_contact.cmp(&a.last_contact).then(a.peer_id.cmp(&b.peer_id)));
        contacts
    }

    /// Drop someone from the contacts, along with any trust placed in them.
    ///
    /// They stay recognised until the app restarts, because they may be
    /// connected right now.
    pub fn forget_contact(&mut self, peer_id: PeerId) -> bool {
        let Some(known) = self.peers.get_mut(&peer_id) else {
            return false;
        };
        known.trust = TrustState::Unverified;
        known.previous_fingerprint = None;
        known.last_contact.take().is_some()
    }

    /// The contacts as bytes to store on this device.
    ///
    /// ```text
    ///   version u8, then for each contact:
    ///   public key [32] · trust u8 · last contact u64 · name length u16 · name
    /// ```
    #[must_use]
    pub fn encode_contacts(&self) -> Vec<u8> {
        let mut out = vec![STORED_VERSION];
        for contact in self.contacts().into_iter().take(MOST_CONTACTS) {
            let name = contact.display_name.as_bytes();
            let Ok(length) = u16::try_from(name.len()) else { continue };
            out.extend_from_slice(&contact.public_key);
            out.push(match contact.trust {
                TrustState::Unverified => 0,
                TrustState::Verified => 1,
                TrustState::Changed => 2,
            });
            out.extend_from_slice(&contact.last_contact.unwrap_or_default().0.to_be_bytes());
            out.extend_from_slice(&length.to_be_bytes());
            out.extend_from_slice(name);
        }
        out
    }

    /// Add back contacts from [`Self::encode_contacts`]. Anyone already met
    /// since launch is left alone.
    ///
    /// All or nothing: returns false, changing nothing, if the bytes make no
    /// sense.
    pub fn restore_contacts(&mut self, stored: &[u8]) -> bool {
        let Some(contacts) = decode_contacts(stored) else {
            return false;
        };
        for contact in contacts {
            self.peers.entry(contact.peer_id).or_insert(contact);
        }
        true
    }

    /// Forget a peer entirely.
    pub fn forget(&mut self, peer_id: PeerId) -> Option<KnownPeer> {
        self.peers.remove(&peer_id)
    }

    /// Look one up.
    #[must_use]
    pub fn get(&self, peer_id: PeerId) -> Option<&KnownPeer> {
        self.peers.get(&peer_id)
    }

    /// Whether this peer has been met before.
    #[must_use]
    pub fn is_known(&self, peer_id: PeerId) -> bool {
        self.peers.contains_key(&peer_id)
    }

    /// Everyone known, most recently seen first.
    #[must_use]
    pub fn all(&self) -> Vec<&KnownPeer> {
        let mut peers: Vec<&KnownPeer> = self.peers.values().collect();
        peers.sort_by(|a, b| b.last_seen.cmp(&a.last_seen).then(a.peer_id.cmp(&b.peer_id)));
        peers
    }

    /// How many peers are known.
    #[must_use]
    pub fn len(&self) -> usize {
        self.peers.len()
    }

    /// Whether nobody is known.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.peers.is_empty()
    }
}

fn decode_contacts(stored: &[u8]) -> Option<Vec<KnownPeer>> {
    fn take<'a>(rest: &mut &'a [u8], length: usize) -> Option<&'a [u8]> {
        let (taken, left) = rest.split_at_checked(length)?;
        *rest = left;
        Some(taken)
    }

    let (&version, mut rest) = stored.split_first()?;
    if version != STORED_VERSION {
        return None;
    }
    let mut contacts = Vec::new();
    while !rest.is_empty() {
        let public_key: [u8; 32] = take(&mut rest, 32)?.try_into().ok()?;
        let trust = match take(&mut rest, 1)? {
            [0] => TrustState::Unverified,
            [1] => TrustState::Verified,
            [2] => TrustState::Changed,
            _ => return None,
        };
        let last_contact = u64::from_be_bytes(take(&mut rest, 8)?.try_into().ok()?);
        let length = u16::from_be_bytes(take(&mut rest, 2)?.try_into().ok()?);
        let name = std::str::from_utf8(take(&mut rest, length.into())?).ok()?;
        contacts.push(KnownPeer {
            peer_id: PublicIdentity::new(public_key).peer_id(),
            public_key,
            display_name: name.to_owned(),
            first_seen: Monotonic::ZERO,
            last_seen: Monotonic::ZERO,
            trust,
            previous_fingerprint: None,
            last_contact: Some(WallClock(last_contact)),
        });
    }
    Some(contacts)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Meet someone whose peer id really is the one their key implies.
    fn meet(known: &mut KnownPeers, key: u8, name: &str) -> PeerId {
        let public_key = [key; 32];
        let peer_id = PublicIdentity::new(public_key).peer_id();
        known.observe(peer_id, public_key, name, Monotonic(1));
        peer_id
    }

    #[test]
    fn contacts_survive_a_restart_and_passers_by_do_not() {
        let mut known = KnownPeers::new();
        let alice = meet(&mut known, 1, "Alice");
        let bob = meet(&mut known, 2, "Bob 🧗");
        let stranger = meet(&mut known, 3, "Stranger");
        known.contacted(alice, WallClock(1_000));
        known.contacted(bob, WallClock(2_000));
        known.mark_verified(bob);

        let mut restarted = KnownPeers::new();
        assert!(restarted.restore_contacts(&known.encode_contacts()));

        let names: Vec<_> =
            restarted.contacts().iter().map(|contact| contact.display_name.as_str()).collect();
        assert_eq!(names, ["Bob 🧗", "Alice"], "most recent first");
        assert_eq!(restarted.get(bob).unwrap().trust, TrustState::Verified);
        assert_eq!(restarted.get(alice).unwrap().trust, TrustState::Unverified);
        assert!(!restarted.is_known(stranger));
    }

    #[test]
    fn a_restored_contact_still_exposes_an_impostor() {
        let mut known = KnownPeers::new();
        let alice = meet(&mut known, 1, "Alice");
        known.contacted(alice, WallClock(1_000));

        let mut restarted = KnownPeers::new();
        restarted.restore_contacts(&known.encode_contacts());
        let outcome = restarted.observe(peer(9), [9; 32], "Alice", Monotonic(5));
        assert!(matches!(outcome, TofuOutcome::IdentityChanged { .. }));
    }

    #[test]
    fn damaged_contacts_are_refused_whole() {
        let mut known = KnownPeers::new();
        let alice = meet(&mut known, 1, "Alice");
        known.contacted(alice, WallClock(1_000));
        let stored = known.encode_contacts();

        let mut restarted = KnownPeers::new();
        // Cutting right after the version leaves a valid, empty list.
        for cut in (0..stored.len()).filter(|cut| *cut != 1) {
            assert!(!restarted.restore_contacts(&stored[..cut]), "accepted {cut} bytes");
        }
        let mut newer = stored;
        newer[0] = STORED_VERSION + 1;
        assert!(!restarted.restore_contacts(&newer));
        assert!(restarted.is_empty());
    }

    #[test]
    fn a_conversation_is_saved_once_not_once_a_message() {
        let mut known = KnownPeers::new();
        let alice = meet(&mut known, 1, "Alice");
        assert!(known.contacted(alice, WallClock(9_000)));
        assert!(!known.contacted(alice, WallClock(9_030)));
        assert!(known.contacted(alice, WallClock(9_060)));
        // A clock set back an hour is still news.
        assert!(known.contacted(alice, WallClock(9_060 - 3_600)));
    }

    #[test]
    fn a_forgotten_contact_is_not_stored_or_trusted() {
        let mut known = KnownPeers::new();
        let alice = meet(&mut known, 1, "Alice");
        known.contacted(alice, WallClock(1_000));
        known.mark_verified(alice);

        assert!(known.forget_contact(alice));
        assert!(!known.forget_contact(alice), "already forgotten");
        assert!(known.contacts().is_empty());
        assert_eq!(known.encode_contacts(), [STORED_VERSION]);
        assert_eq!(known.get(alice).unwrap().trust, TrustState::Unverified);
    }

    fn peer(n: u8) -> PeerId {
        let mut bytes = [0u8; 32];
        bytes[0] = n;
        PeerId(bytes)
    }

    fn key(n: u8) -> [u8; 32] {
        [n; 32]
    }

    #[test]
    fn first_contact_is_recorded_as_unverified() {
        let mut known = KnownPeers::new();

        let outcome = known.observe(peer(1), key(1), "Daniel", Monotonic(100));

        assert_eq!(outcome, TofuOutcome::FirstContact);
        assert!(!outcome.is_noteworthy(), "meeting someone new is not an alarm");
        assert_eq!(known.get(peer(1)).unwrap().trust, TrustState::Unverified);
    }

    #[test]
    fn meeting_the_same_peer_again_is_recognised() {
        let mut known = KnownPeers::new();
        known.observe(peer(1), key(1), "Daniel", Monotonic(100));

        let outcome = known.observe(peer(1), key(1), "Daniel", Monotonic(9_000));

        assert_eq!(outcome, TofuOutcome::Recognised);
        assert_eq!(known.get(peer(1)).unwrap().last_seen, Monotonic(9_000));
        assert_eq!(known.len(), 1);
    }

    #[test]
    fn the_same_name_with_a_different_key_raises_the_warning() {
        // The attack: someone advertises a name you already trust.
        let mut known = KnownPeers::new();
        known.observe(peer(1), key(1), "Daniel", Monotonic(100));

        let outcome = known.observe(peer(2), key(2), "Daniel", Monotonic(200));

        match outcome {
            TofuOutcome::IdentityChanged { previous_fingerprint, new_fingerprint } => {
                assert_ne!(previous_fingerprint, new_fingerprint);
            }
            other => panic!("impostor went unflagged: {other:?}"),
        }
        assert!(outcome.is_noteworthy());
        assert_eq!(known.get(peer(2)).unwrap().trust, TrustState::Changed);
        assert!(known.get(peer(2)).unwrap().trust.needs_warning());
    }

    #[test]
    fn the_original_peer_is_not_disturbed_by_an_impostor() {
        // An impostor must not be able to degrade the real peer's standing —
        // otherwise the attack becomes a denial of trust.
        let mut known = KnownPeers::new();
        known.observe(peer(1), key(1), "Daniel", Monotonic(100));
        known.mark_verified(peer(1));

        known.observe(peer(2), key(2), "Daniel", Monotonic(200));

        assert_eq!(known.get(peer(1)).unwrap().trust, TrustState::Verified);
    }

    #[test]
    fn two_different_people_with_the_same_key_is_impossible_by_construction() {
        // Identity is the key. Same key, new name = a rename, not a new person.
        let mut known = KnownPeers::new();
        known.observe(peer(1), key(1), "Daniel", Monotonic(100));

        let outcome = known.observe(peer(1), key(1), "Dan", Monotonic(200));

        assert_eq!(outcome, TofuOutcome::Renamed { previous_name: "Daniel".into() });
        assert_eq!(known.len(), 1);
        assert_eq!(known.get(peer(1)).unwrap().display_name, "Dan");
    }

    #[test]
    fn verification_clears_a_change_warning() {
        let mut known = KnownPeers::new();
        known.observe(peer(1), key(1), "Daniel", Monotonic(100));
        known.observe(peer(2), key(2), "Daniel", Monotonic(200));
        assert!(known.get(peer(2)).unwrap().trust.needs_warning());

        assert!(known.mark_verified(peer(2)));

        let peer2 = known.get(peer(2)).unwrap();
        assert_eq!(peer2.trust, TrustState::Verified);
        assert_eq!(peer2.previous_fingerprint, None);
    }

    #[test]
    fn dismissing_a_warning_does_not_count_as_verifying() {
        // "They reinstalled" is a plausible explanation, not a fingerprint check.
        let mut known = KnownPeers::new();
        known.observe(peer(1), key(1), "Daniel", Monotonic(100));
        known.observe(peer(2), key(2), "Daniel", Monotonic(200));

        assert!(known.accept_change(peer(2)));

        assert_eq!(known.get(peer(2)).unwrap().trust, TrustState::Unverified);
    }

    #[test]
    fn peers_are_listed_most_recently_seen_first() {
        let mut known = KnownPeers::new();
        known.observe(peer(1), key(1), "Daniel", Monotonic(100));
        known.observe(peer(2), key(2), "Sarah", Monotonic(500));
        known.observe(peer(3), key(3), "Michael", Monotonic(300));

        let order: Vec<&str> = known.all().iter().map(|p| p.display_name.as_str()).collect();
        assert_eq!(order, vec!["Sarah", "Michael", "Daniel"]);
    }

    #[test]
    fn forgetting_a_peer_removes_them_entirely() {
        let mut known = KnownPeers::new();
        known.observe(peer(1), key(1), "Daniel", Monotonic(100));

        assert!(known.forget(peer(1)).is_some());
        assert!(!known.is_known(peer(1)));
        assert!(known.is_empty());

        // ...and meeting them again is a genuine first contact.
        assert_eq!(
            known.observe(peer(1), key(1), "Daniel", Monotonic(200)),
            TofuOutcome::FirstContact
        );
    }
}
