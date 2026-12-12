//! Direct calls, end to end: whole engines talking to each other.
//!
//! Every device here is a complete [`Engine`] with a generated identity. They
//! discover each other, run the real handshake, and exchange the real encrypted
//! bytes; only the radio, the microphone and the speaker are fakes. The
//! assertions are about what comes out of the *other* device's speaker, because
//! a call that rings, connects and carries nothing passes every weaker check.

#![cfg(all(feature = "crypto", feature = "opus"))]

use std::collections::{HashMap, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anvil_core::audio::PcmFrame;
use anvil_core::chat::Conversation;
use anvil_core::crypto::PublicIdentity;
use anvil_core::diagnostics::Counters;
use anvil_core::discovery::{Advertisement, PeerAdvertisement};
use anvil_core::peer::{CallEnded, CallState};
use anvil_core::platform::{
    AudioAdapter, Capabilities, DiscoveryAdapter, KeyStoreAdapter, TransportAdapter,
};
use anvil_core::transport::{Endpoint, PathKind};
use anvil_core::{
    AnvilConfig, AudioConfig, Clock, Command, Engine, Event, MediaTimestamp, PathId, PeerId,
    PlatformAdapter, PlatformEvent, RecordingSink, Result, TestClock,
};

/// One 20 ms frame at 48 kHz mono.
const FRAME_SAMPLES: usize = 960;

/// Average level above which a speaker is unmistakably playing a voice.
const AUDIBLE: f64 = 500.0;

#[derive(Debug)]
enum Sent {
    Reliable(PathId, Vec<u8>),
    Datagram(PathId, Vec<u8>),
}

/// The fake phone under an engine: records what it sends and plays.
#[derive(Debug, Default)]
struct Phone {
    dialled: Mutex<Option<PathId>>,
    sent: Mutex<VecDeque<Sent>>,
    speaker: Mutex<Vec<i16>>,
    microphone_on: Mutex<bool>,
    /// What is still there after the app restarts.
    identity: Mutex<Option<Vec<u8>>>,
    contacts: Mutex<Option<Vec<u8>>>,
}

impl DiscoveryAdapter for Phone {
    fn start_lan_discovery(&self) -> Result<()> {
        Ok(())
    }
    fn stop_lan_discovery(&self) -> Result<()> {
        Ok(())
    }
    fn start_aware_discovery(&self) -> Result<()> {
        Ok(())
    }
    fn stop_aware_discovery(&self) -> Result<()> {
        Ok(())
    }
    fn advertise(&self, _payload: &[u8]) -> Result<()> {
        Ok(())
    }
    fn stop_advertising(&self) -> Result<()> {
        Ok(())
    }
}

impl TransportAdapter for Phone {
    fn connect(&self, path: PathId, _endpoint: &Endpoint) -> Result<()> {
        *self.dialled.lock().unwrap() = Some(path);
        Ok(())
    }
    fn close(&self, _path: PathId) -> Result<()> {
        Ok(())
    }
    fn send_datagram(&self, path: PathId, data: &[u8]) -> Result<()> {
        self.sent.lock().unwrap().push_back(Sent::Datagram(path, data.to_vec()));
        Ok(())
    }
    fn send_reliable(&self, path: PathId, data: &[u8]) -> Result<()> {
        self.sent.lock().unwrap().push_back(Sent::Reliable(path, data.to_vec()));
        Ok(())
    }
    fn listen(&self, kind: PathKind) -> Result<Endpoint> {
        Ok(Endpoint::new(kind, "test"))
    }
}

impl AudioAdapter for Phone {
    fn start_capture(&self, _config: &AudioConfig) -> Result<()> {
        *self.microphone_on.lock().unwrap() = true;
        Ok(())
    }
    fn stop_capture(&self) -> Result<()> {
        *self.microphone_on.lock().unwrap() = false;
        Ok(())
    }
    fn start_playback(&self, _config: &AudioConfig) -> Result<()> {
        Ok(())
    }
    fn stop_playback(&self) -> Result<()> {
        Ok(())
    }
    fn play(&self, frame: &PcmFrame) -> Result<()> {
        self.speaker.lock().unwrap().extend_from_slice(&frame.samples);
        Ok(())
    }
}

impl KeyStoreAdapter for Phone {
    fn load_identity(&self) -> Result<Option<Vec<u8>>> {
        Ok(self.identity.lock().unwrap().clone())
    }
    fn store_identity(&self, bytes: &[u8]) -> Result<()> {
        *self.identity.lock().unwrap() = Some(bytes.to_vec());
        Ok(())
    }
    fn clear_identity(&self) -> Result<()> {
        Ok(())
    }
    fn load_contacts(&self) -> Result<Option<Vec<u8>>> {
        Ok(self.contacts.lock().unwrap().clone())
    }
    fn store_contacts(&self, bytes: &[u8]) -> Result<()> {
        *self.contacts.lock().unwrap() = Some(bytes.to_vec());
        Ok(())
    }
}

impl PlatformAdapter for Phone {
    fn capabilities(&self) -> Capabilities {
        Capabilities {
            lan: true,
            wifi_aware: false,
            microphone: true,
            nearby_devices: true,
            secure_key_storage: true,
        }
    }
    fn request_permission(&self, _capability: &'static str) -> Result<()> {
        Ok(())
    }
}

/// Several phones within radio range of each other.
struct Nearby {
    clock: Arc<TestClock>,
    engines: Vec<Engine>,
    phones: Vec<Arc<Phone>>,
    sinks: Vec<Arc<RecordingSink>>,
    /// (device, its path) → (device at the other end, that device's path).
    links: HashMap<(usize, PathId), (usize, PathId)>,
    spoken: u32,
    /// Damage every media datagram on its way across.
    tamper: bool,
}

impl Nearby {
    fn new(names: &[&str]) -> Self {
        let clock = Arc::new(TestClock::new());
        let mut engines = Vec::new();
        let mut phones = Vec::new();
        let mut sinks = Vec::new();
        for name in names {
            let phone = Arc::new(Phone::default());
            let sink = Arc::new(RecordingSink::new());
            let (mut engine, _handle) = Engine::new(
                AnvilConfig::default(),
                phone.clone(),
                sink.clone(),
                clock.clone(),
                PeerId::UNSPECIFIED,
            );
            engine.handle_command(Command::CreateProfile { display_name: (*name).into() });
            engines.push(engine);
            phones.push(phone);
            sinks.push(sink);
        }
        Self { clock, engines, phones, sinks, links: HashMap::new(), spoken: 0, tamper: false }
    }

    fn identity(&self, device: usize) -> PublicIdentity {
        PublicIdentity::new(self.engines[device].profile().expect("profile").public_key)
    }

    fn id(&self, device: usize) -> PeerId {
        self.identity(device).peer_id()
    }

    /// Discover each other and complete the authenticated handshake.
    fn introduce(&mut self, a: usize, b: usize) {
        let dial = |world: &mut Self, from: usize, to: usize| {
            let address = format!("10.0.0.{to}:47820");
            let fingerprint = world.identity(to).fingerprint();
            world.engines[from].handle_command(Command::Platform(PlatformEvent::PeerAdvertised {
                advertisement: PeerAdvertisement {
                    kind: PathKind::Lan,
                    handle: address.clone(),
                    endpoint: Endpoint::new(PathKind::Lan, address),
                    advertisement: Advertisement::new(fingerprint, None, "peer"),
                },
            }));
            world.phones[from].dialled.lock().unwrap().take().expect("engine dialled the peer")
        };
        let path_a = dial(self, a, b);
        let path_b = dial(self, b, a);
        self.links.insert((a, path_a), (b, path_b));
        self.links.insert((b, path_b), (a, path_a));
        for (device, path) in [(a, path_a), (b, path_b)] {
            self.engines[device].handle_command(Command::Platform(
                PlatformEvent::PathEstablished { path, max_datagram_size: 1_200 },
            ));
        }
        self.deliver();
    }

    /// Carry everything sent so far, and whatever that provokes. Returns how
    /// many media datagrams crossed.
    fn deliver(&mut self) -> usize {
        let mut datagrams = 0;
        loop {
            let mut idle = true;
            for from in 0..self.phones.len() {
                let Some(sent) = self.phones[from].sent.lock().unwrap().pop_front() else {
                    continue;
                };
                idle = false;
                let (to, event) = match sent {
                    Sent::Reliable(path, data) => {
                        let (to, path) = self.links[&(from, path)];
                        (to, PlatformEvent::ReliableReceived { path, data })
                    }
                    Sent::Datagram(path, mut data) => {
                        datagrams += 1;
                        if self.tamper {
                            *data.last_mut().expect("datagram") ^= 1;
                        }
                        let (to, path) = self.links[&(from, path)];
                        (to, PlatformEvent::DatagramReceived { path, data })
                    }
                };
                self.engines[to].handle_command(Command::Platform(event));
            }
            if idle {
                return datagrams;
            }
        }
    }

    /// One device's user talks for half a second while everyone's clock runs.
    /// Returns how many media datagrams crossed.
    fn talk(&mut self, device: usize) -> usize {
        for phone in &self.phones {
            phone.speaker.lock().unwrap().clear();
        }
        let mut datagrams = 0;
        for _ in 0..25 {
            self.clock.advance(Duration::from_millis(20));
            // A microphone that is off captures nothing.
            if *self.phones[device].microphone_on.lock().unwrap() {
                let first = self.spoken * FRAME_SAMPLES as u32;
                let samples = (0..FRAME_SAMPLES as u32)
                    .map(|n| {
                        let t = f64::from(first + n) / 48_000.0;
                        ((t * 440.0 * std::f64::consts::TAU).sin() * 8_000.0) as i16
                    })
                    .collect();
                let frame = PcmFrame::new(samples, 48_000, 1, MediaTimestamp(first));
                self.spoken += 1;
                self.engines[device]
                    .handle_command(Command::Platform(PlatformEvent::AudioCaptured { frame }));
            }
            datagrams += self.deliver();
            for engine in &mut self.engines {
                engine.tick();
            }
        }
        datagrams
    }

    /// Whether a voice came out of this device during the last [`Self::talk`].
    fn heard(&self, device: usize) -> bool {
        let speaker = self.phones[device].speaker.lock().unwrap();
        if speaker.is_empty() {
            return false;
        }
        let energy: f64 = speaker.iter().map(|s| f64::from(*s).powi(2)).sum();
        (energy / speaker.len() as f64).sqrt() > AUDIBLE
    }

    fn command(&mut self, device: usize, command: Command) {
        self.engines[device].handle_command(command);
        self.deliver();
    }

    /// The counters a device would show on its diagnostics screen.
    fn counters(&mut self, device: usize) -> Counters {
        self.engines[device].handle_command(Command::RequestDiagnostics);
        let events = self.sinks[device].events();
        events
            .iter()
            .rev()
            .find_map(|event| match event {
                Event::Diagnostics { snapshot } => Some(snapshot.counters),
                _ => None,
            })
            .expect("diagnostics")
    }

    /// The app is killed and opened again, and everyone's link to it breaks.
    fn restart(&mut self, device: usize) {
        let (mut engine, _handle) = Engine::new(
            AnvilConfig::default(),
            self.phones[device].clone(),
            self.sinks[device].clone(),
            self.clock.clone(),
            PeerId::UNSPECIFIED,
        );
        engine.handle_command(Command::Platform(PlatformEvent::LifecycleChanged {
            foreground: true,
        }));
        *self.phones[device].microphone_on.lock().unwrap() = false;
        self.engines[device] = engine;
        let broken: Vec<_> = self.links.keys().filter(|(end, _)| *end == device).copied().collect();
        for end in broken {
            if let Some((other, path)) = self.links.remove(&end) {
                self.links.remove(&(other, path));
                self.lose(other, path);
            }
        }
    }

    fn lose(&mut self, device: usize, path: PathId) {
        self.engines[device].handle_command(Command::Platform(PlatformEvent::PathLost {
            path,
            reason: "timed out".into(),
        }));
    }

    /// Let time pass with nothing happening.
    fn wait(&mut self, time: Duration) {
        self.clock.advance(time);
        for engine in &mut self.engines {
            engine.tick();
        }
    }

    /// Whether a device has tried to connect since last asked.
    fn dialled(&self, device: usize) -> bool {
        self.phones[device].dialled.lock().unwrap().take().is_some()
    }

    /// Who a device lists as a connection, by name.
    fn contacts(&self, device: usize) -> Vec<String> {
        let contacts = self.engines[device].known_peers().contacts();
        contacts.iter().map(|contact| contact.display_name.clone()).collect()
    }

    /// Place and answer a call.
    fn connect_call(&mut self, caller: usize, callee: usize) {
        let peer_id = self.id(callee);
        self.command(caller, Command::CallPeer { peer_id });
        self.command(callee, Command::AcceptCall);
        assert!(self.engines[caller].call().is_active(), "caller did not connect");
        assert!(self.engines[callee].call().is_active(), "callee did not connect");
    }
}

#[test]
fn a_connected_call_carries_voice_both_ways() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    nearby.connect_call(0, 1);

    nearby.talk(0);
    assert!(nearby.heard(1), "callee heard nothing from the caller");
    assert!(!nearby.heard(0), "caller heard their own voice back");

    nearby.talk(1);
    assert!(nearby.heard(0), "caller heard nothing from the callee");
}

#[test]
fn no_voice_leaves_the_caller_before_the_call_is_answered() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    let peer_id = nearby.id(1);
    nearby.command(0, Command::CallPeer { peer_id });
    // Even with a live microphone, which a caller in a room would have.
    *nearby.phones[0].microphone_on.lock().unwrap() = true;

    assert_eq!(nearby.talk(0), 0, "voice was sent while still ringing");
    assert!(!nearby.heard(1));
}

#[test]
fn two_people_calling_each_other_at_once_can_talk() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    let (alice, bob) = (nearby.id(0), nearby.id(1));
    // Both press call before either request arrives.
    nearby.engines[0].handle_command(Command::CallPeer { peer_id: bob });
    nearby.engines[1].handle_command(Command::CallPeer { peer_id: alice });
    nearby.deliver();

    nearby.talk(0);
    assert!(nearby.heard(1));
    nearby.talk(1);
    assert!(nearby.heard(0));
}

#[test]
fn hanging_up_silences_the_call_and_the_next_one_works() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    nearby.connect_call(0, 1);
    nearby.talk(0);

    nearby.command(1, Command::EndCall);
    assert_eq!(nearby.engines[0].call(), CallState::Idle);
    assert_eq!(nearby.talk(0), 0, "voice was sent after hanging up");

    // The other way round, so neither side can lean on leftover keys.
    nearby.connect_call(1, 0);
    nearby.talk(0);
    assert!(nearby.heard(1));
    nearby.talk(1);
    assert!(nearby.heard(0));
}

#[test]
fn a_bystander_can_neither_answer_nor_end_someone_elses_call() {
    let mut nearby = Nearby::new(&["Alice", "Bob", "Mallory"]);
    nearby.introduce(0, 1);
    nearby.introduce(0, 2);

    // Mallory hangs up on Alice, who is talking to Bob. Mallory needs a call of
    // their own for the engine to send anything, so they ring Alice first.
    nearby.connect_call(0, 1);
    let alice = nearby.id(0);
    nearby.engines[2].handle_command(Command::CallPeer { peer_id: alice });
    nearby.engines[2].handle_command(Command::EndCall);
    nearby.deliver();

    assert!(nearby.engines[0].call().is_active(), "a third device ended the call");
    nearby.talk(0);
    assert!(nearby.heard(1));
    assert!(!nearby.heard(2));
}

#[test]
fn a_call_taken_in_a_room_is_private_and_the_room_resumes_after_it() {
    let mut nearby = Nearby::new(&["Alice", "Bob", "Chris"]);
    nearby.introduce(0, 1);
    nearby.introduce(0, 2);

    nearby.command(0, Command::CreateRoom);
    let room_id = nearby.engines[0].room().expect("room").room_id;
    let code = nearby.engines[0].join_code().expect("code").formatted();
    nearby.command(1, Command::JoinRoom { room_id, credential: Some(code.into_bytes()) });
    nearby.talk(0);
    assert!(nearby.heard(1), "the room should carry voice before the call");

    nearby.connect_call(2, 0);
    nearby.talk(0);
    assert!(nearby.heard(2), "the caller should hear Alice");
    assert!(!nearby.heard(1), "a private call leaked into the room");
    nearby.talk(1);
    assert!(!nearby.heard(0), "the room talked over the call");

    nearby.command(2, Command::EndCall);
    nearby.talk(0);
    assert!(nearby.heard(1), "Alice fell silent in the room after the call");
    assert!(!nearby.heard(2), "the ended call kept carrying voice");
    nearby.talk(1);
    assert!(nearby.heard(0), "Alice stopped hearing the room after the call");
}

#[test]
fn leaving_the_room_does_not_cut_off_a_call() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    nearby.command(0, Command::CreateRoom);
    nearby.connect_call(1, 0);

    nearby.command(0, Command::LeaveRoom);

    nearby.talk(0);
    assert!(nearby.heard(1));
    nearby.talk(1);
    assert!(nearby.heard(0));
}

/// A counter that is always zero is worse than none: "0 failed authentication"
/// reads as proof that nothing failed.
#[test]
fn diagnostics_tell_a_healthy_call_from_one_being_tampered_with() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    nearby.connect_call(0, 1);

    let crossed = nearby.talk(0) as u64;
    assert!(crossed > 0);
    assert_eq!(nearby.counters(0).packets_sent, crossed);
    assert_eq!(nearby.counters(1).packets_received, crossed);
    assert_eq!(nearby.counters(1).packets_rejected_auth, 0);

    nearby.tamper = true;
    let damaged = nearby.talk(0) as u64;
    assert_eq!(nearby.counters(1).packets_rejected_auth, damaged);

    // A gap only becomes one when something arrives after it.
    nearby.tamper = false;
    nearby.talk(0);
    assert!(nearby.counters(1).frames_concealed > 0, "the gap was not reported");
}

/// Discovery only reports changes, so a device that is simply still there goes
/// unmentioned. Forgetting it made its next advertisement look like a stranger,
/// and dialling that stranger broke the session already open.
#[test]
fn a_room_opened_long_after_meeting_can_be_joined_by_code() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    for _ in 0..120 {
        nearby.clock.advance(Duration::from_secs(1));
        nearby.engines.iter_mut().for_each(Engine::tick);
    }

    nearby.command(0, Command::CreateRoom);
    let code = nearby.engines[0].join_code().expect("code");
    let advertisement = PeerAdvertisement {
        kind: PathKind::Lan,
        handle: "10.0.0.0:47820".into(),
        endpoint: Endpoint::new(PathKind::Lan, "10.0.0.0:47820"),
        advertisement: Advertisement::with_room_hint(
            nearby.identity(0).fingerprint(),
            Some(code.discovery_token()),
            "Alice",
        ),
    };
    nearby.command(1, Command::Platform(PlatformEvent::PeerAdvertised { advertisement }));
    assert!(
        nearby.phones[1].dialled.lock().unwrap().is_none(),
        "dialled someone it was already connected to"
    );
    let told_user = nearby.sinks[1]
        .events()
        .iter()
        .any(|event| matches!(event, Event::PeerDiscovered { peer } if peer.room_hint.is_some()));
    assert!(told_user, "the user was not told that Alice is hosting");

    nearby.command(1, Command::JoinRoomByCode { code: code.formatted() });
    assert!(nearby.engines[1].room().is_some(), "could not join");
    nearby.talk(0);
    assert!(nearby.heard(1));
    nearby.talk(1);
    assert!(nearby.heard(0));
}

#[test]
fn people_you_talk_to_become_contacts_and_people_you_pass_do_not() {
    let mut nearby = Nearby::new(&["Alice", "Bob", "Carol", "Stranger"]);
    for other in 1..4 {
        nearby.introduce(0, other);
    }
    assert!(nearby.contacts(0).is_empty(), "being nearby is not a connection");

    // A call nobody answers connects nobody.
    let stranger = nearby.id(3);
    nearby.command(0, Command::CallPeer { peer_id: stranger });
    nearby.command(0, Command::EndCall);
    assert!(nearby.contacts(0).is_empty());

    nearby.connect_call(0, 1);
    nearby.command(0, Command::EndCall);
    assert_eq!(nearby.contacts(0), ["Bob"]);
    assert_eq!(nearby.contacts(1), ["Alice"]);

    let carol = nearby.id(2);
    nearby.command(
        0,
        Command::SendMessage { conversation: Conversation::Direct(carol), body: "hi".into() },
    );
    let mut names = nearby.contacts(0);
    names.sort();
    assert_eq!(names, ["Bob", "Carol"]);
    assert_eq!(nearby.contacts(2), ["Alice"]);
}

#[test]
fn contacts_are_still_there_after_a_restart() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    nearby.connect_call(0, 1);

    // A new engine on the same phone, as after closing and reopening the app.
    let sink = Arc::new(RecordingSink::new());
    let (mut restarted, _handle) = Engine::new(
        AnvilConfig::default(),
        nearby.phones[0].clone(),
        sink.clone(),
        nearby.clock.clone(),
        PeerId::UNSPECIFIED,
    );
    restarted
        .handle_command(Command::Platform(PlatformEvent::LifecycleChanged { foreground: true }));

    let announced = sink.events().into_iter().find_map(|event| match event {
        Event::ContactsChanged { contacts } => Some(contacts),
        _ => None,
    });
    let announced = announced.expect("the app is told who it knows");
    assert_eq!(announced[0].display_name, "Bob");
    assert_eq!(announced[0].peer_id, nearby.id(1));

    restarted.handle_command(Command::ForgetContact { peer_id: nearby.id(1) });
    assert!(restarted.known_peers().contacts().is_empty());
    assert_eq!(nearby.phones[0].contacts.lock().unwrap().as_deref(), Some(&[1u8][..]));
}

#[test]
fn a_member_who_restarts_can_rejoin_and_hear_the_room() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    nearby.command(0, Command::CreateRoom);
    let code = nearby.engines[0].join_code().expect("code").formatted();
    let room_id = nearby.engines[0].room().expect("room").room_id;
    let join = || Command::JoinRoom { room_id, credential: Some(code.clone().into_bytes()) };
    nearby.command(1, join());
    nearby.talk(0);
    assert!(nearby.heard(1), "the room should carry voice to begin with");

    nearby.restart(1);
    nearby.introduce(0, 1);
    nearby.command(1, join());
    nearby.talk(0);
    assert!(nearby.heard(1), "Bob came back to a silent room");
    nearby.talk(1);
    assert!(nearby.heard(0), "nobody hears Bob since he came back");
}

#[test]
fn losing_the_link_ends_the_call() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    nearby.connect_call(0, 1);

    nearby.restart(1);

    assert!(!nearby.engines[0].call().is_active());
    assert!(!*nearby.phones[0].microphone_on.lock().unwrap(), "still listening to Alice");
    assert!(nearby.sinks[0]
        .events()
        .iter()
        .any(|event| matches!(event, Event::CallFinished { reason: CallEnded::Unreachable, .. })));
}

#[test]
fn a_lost_peer_is_retried_less_and_less_until_they_are_gone() {
    let mut nearby = Nearby::new(&["Alice", "Bob"]);
    nearby.introduce(0, 1);
    let path = nearby.links.keys().find(|(device, _)| *device == 0).expect("link").1;
    nearby.wait(Duration::from_millis(20));
    nearby.lose(0, path);
    assert!(!nearby.dialled(0), "not in the same breath");

    let started = nearby.clock.now();
    let mut attempts = Vec::new();
    for _ in 0..600 {
        nearby.wait(Duration::from_millis(100));
        let path = *nearby.phones[0].dialled.lock().unwrap();
        if nearby.dialled(0) {
            attempts.push(nearby.clock.now().saturating_since(started).as_secs());
            nearby.lose(0, path.expect("a path"));
        }
    }
    assert_eq!(attempts, [1, 3, 7, 15, 23], "1s, 2s, 4s, then every 8s, until Bob expires");
    assert!(nearby.engines[0].peers().is_empty());
}
