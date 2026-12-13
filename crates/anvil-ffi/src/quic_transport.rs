use std::collections::HashMap;
use std::future::Future;
use std::io::ErrorKind;
use std::net::{Ipv4Addr, SocketAddr};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use anvil_core::transport::{quic as protocol_quic, Endpoint as AnvilEndpoint, PathKind};
use anvil_core::{EngineHandle, PathId, PlatformError, PlatformEvent, Result};
use bytes::Bytes;
use quinn::crypto::rustls::{QuicClientConfig, QuicServerConfig};
use quinn::{ClientConfig, Connection, Endpoint, Incoming, ServerConfig, TransportConfig};
use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::{CertificateDer, PrivatePkcs8KeyDer, ServerName, UnixTime};
use tokio::sync::mpsc;

/// The port to ask for first. Another app may have it, in which case the next
/// free one is used. Either way the port we got is the one advertised.
const USUAL_LAN_PORT: u16 = 47_820;
const MAX_CONTROL_RECORD: usize = 64 * 1024;

/// How often an otherwise silent connection says it is still there.
///
/// QUIC closes a connection nobody has used for 30 seconds, and people pause
/// for longer than that. Well inside the timeout, so a few lost packets do not
/// end a healthy link.
const KEEP_ALIVE: Duration = Duration::from_secs(5);

/// A connection this device opened, and the queue of control records for it.
struct Link {
    remote: SocketAddr,
    connection: Connection,
    records: mpsc::UnboundedSender<Vec<u8>>,
    /// Whether the peer's own connection back to us has been matched to this
    /// one. Each link has exactly one: a peer who dials again has lost theirs.
    answered: bool,
}

/// Both halves of every conversation.
///
/// Two devices each dial the other and send only on the connection they opened.
/// Everyone dials from the port they listen on, so a peer's two halves share
/// one address.
#[derive(Default)]
struct Links {
    open: HashMap<PathId, Link>,
    /// Peers who dialled before we had a link of our own to match them to.
    waiting: HashMap<SocketAddr, Connection>,
}

/// Shared QUIC data plane used by both mobile hosts.
///
/// Native code discovers IP endpoints and handles radio-specific permissions;
/// QUIC lives here so reliable streams, datagrams, congestion behaviour and
/// failure semantics are identical on Android and iOS.
pub(crate) struct QuicTransport {
    preferred_port: u16,
    runtime: Arc<tokio::runtime::Runtime>,
    endpoint: Mutex<Option<Endpoint>>,
    links: Arc<Mutex<Links>>,
    handle: Arc<Mutex<Option<EngineHandle>>>,
}

impl core::fmt::Debug for QuicTransport {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("QuicTransport")
            .field("listening", &self.endpoint.lock().map(|e| e.is_some()).unwrap_or(false))
            .field("connections", &self.links.lock().map(|links| links.open.len()).unwrap_or(0))
            .finish()
    }
}

impl QuicTransport {
    pub(crate) fn new() -> Result<Self> {
        Self::preferring_port(USUAL_LAN_PORT)
    }

    fn preferring_port(port: u16) -> Result<Self> {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("anvil-quic")
            .build()
            .map_err(adapter)?;
        Ok(Self {
            preferred_port: port,
            runtime: Arc::new(runtime),
            endpoint: Mutex::new(None),
            links: Arc::default(),
            handle: Arc::new(Mutex::new(None)),
        })
    }

    pub(crate) fn set_handle(&self, handle: EngineHandle) {
        if let Ok(mut current) = self.handle.lock() {
            *current = Some(handle);
        }
    }

    /// Start accepting connections, returning the port others must dial.
    pub(crate) fn listen(&self, kind: PathKind) -> Result<u16> {
        if kind != PathKind::Lan {
            return Err(PlatformError::Unsupported("QUIC listener for Wi-Fi Aware").into());
        }
        Ok(self.ensure_endpoint()?.local_addr().map_err(adapter)?.port())
    }

    pub(crate) fn connect(&self, path: PathId, endpoint: &AnvilEndpoint) -> Result<()> {
        if endpoint.kind != PathKind::Lan {
            return Err(PlatformError::Unsupported("QUIC over Wi-Fi Aware").into());
        }
        let remote: SocketAddr = endpoint
            .address
            .parse()
            .map_err(|error| PlatformError::Adapter(format!("invalid LAN endpoint: {error}")))?;
        let quic = self.ensure_endpoint()?;
        // Quinn spawns the connection driver inside `Endpoint::connect` via
        // `tokio::spawn`, which panics unless the calling thread is inside a
        // runtime context. This runs on the engine thread, so the guard must
        // stay alive for the whole synchronous call — the guard from
        // `ensure_endpoint` has already been dropped by the time we get here.
        let _guard = self.runtime.enter();
        let connecting = quic
            .connect(remote, "anvil.local")
            .map_err(|error| PlatformError::Adapter(format!("QUIC connect: {error}")))?;
        let links = self.links.clone();
        let handle = self.handle.clone();
        spawn_reported_on(&self.runtime, "connect", async move {
            match connecting.await {
                Ok(connection) => {
                    let (records, queue) = mpsc::unbounded_channel();
                    spawn_reported("send-reliable", send_records(connection.clone(), queue));
                    let answer = {
                        let Ok(mut links) = links.lock() else { return };
                        let answer = links
                            .waiting
                            .remove(&remote)
                            .filter(|waiting| waiting.close_reason().is_none());
                        links.open.insert(
                            path,
                            Link {
                                remote,
                                connection: connection.clone(),
                                records,
                                answered: answer.is_some(),
                            },
                        );
                        // Said before anyone else can match a connection to
                        // this path, so the engine hears of the path before it
                        // hears anything from it.
                        emit(
                            &handle,
                            PlatformEvent::PathEstablished {
                                path,
                                max_datagram_size: connection.max_datagram_size().unwrap_or_else(
                                    || protocol_quic::conservative_datagram_size(PathKind::Lan),
                                ),
                            },
                        );
                        answer
                    };
                    if let Some(answer) = answer {
                        spawn_readers(handle.clone(), path, answer);
                    }
                    spawn_reported("watch", report_loss(handle, links, path, connection));
                }
                Err(error) => {
                    emit(&handle, PlatformEvent::PathLost { path, reason: error.to_string() })
                }
            }
        });
        Ok(())
    }

    pub(crate) fn close(&self, path: PathId) -> Result<()> {
        if let Some(link) = self.links.lock().ok().and_then(|mut links| links.open.remove(&path)) {
            link.connection.close(0u32.into(), b"path closed");
        }
        Ok(())
    }

    pub(crate) fn has_path(&self, path: PathId) -> bool {
        self.links.lock().map(|links| links.open.contains_key(&path)).unwrap_or(false)
    }

    pub(crate) fn send_datagram(&self, path: PathId, data: &[u8]) -> Result<()> {
        self.with_link(path, |link| link.connection.send_datagram(Bytes::copy_from_slice(data)))?
            .map_err(|error| PlatformError::Adapter(format!("QUIC datagram: {error}")).into())
    }

    /// Queue a control record. Records on one path arrive in the order sent.
    pub(crate) fn send_reliable(&self, path: PathId, data: &[u8]) -> Result<()> {
        if data.len() > MAX_CONTROL_RECORD {
            return Err(PlatformError::Adapter("control record exceeds 64 KiB".into()).into());
        }
        self.with_link(path, |link| link.records.send(data.to_vec()))?
            .map_err(|_| PlatformError::Adapter(format!("QUIC path {} has closed", path.0)).into())
    }

    fn with_link<T>(&self, path: PathId, use_link: impl FnOnce(&Link) -> T) -> Result<T> {
        self.links.lock().ok().and_then(|links| links.open.get(&path).map(use_link)).ok_or_else(
            || PlatformError::Adapter(format!("QUIC path {} is not connected", path.0)).into(),
        )
    }

    fn ensure_endpoint(&self) -> Result<Endpoint> {
        // Hold the lock across the *entire* check-and-build sequence, not
        // just the read and the final write.
        //
        // `listen()` runs as soon as this device starts advertising, and
        // `connect()` runs as soon as discovery finds a peer — on a LAN both
        // can fire within milliseconds of each other, from different
        // threads. With the lock only guarding the read and the final
        // store (as this used to), both threads see `None`, both generate a
        // self-signed certificate, both try to install a process-wide rustls
        // crypto provider, and each binds a port — so one of them ends up on
        // a port nobody was told about. Holding the lock the whole way through instead makes
        // the second caller simply block until the first finishes and reuse
        // its endpoint.
        let mut slot = self
            .endpoint
            .lock()
            .map_err(|_| PlatformError::Adapter("QUIC endpoint lock poisoned".into()))?;
        if let Some(endpoint) = slot.as_ref() {
            return Ok(endpoint.clone());
        }

        let _ = rustls::crypto::ring::default_provider().install_default();
        let certificate =
            rcgen::generate_simple_self_signed(vec!["anvil.local".into()]).map_err(adapter)?;
        let certificate_der = certificate.cert.der().clone();
        let private_key = PrivatePkcs8KeyDer::from(certificate.key_pair.serialize_der());

        let mut server_crypto = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(vec![certificate_der], private_key.into())
            .map_err(adapter)?;
        server_crypto.alpn_protocols = vec![protocol_quic::ALPN.to_vec()];
        let server_crypto = QuicServerConfig::try_from(server_crypto).map_err(adapter)?;
        let mut timing = TransportConfig::default();
        timing.keep_alive_interval(Some(KEEP_ALIVE));
        let timing = Arc::new(timing);
        let mut server = ServerConfig::with_crypto(Arc::new(server_crypto));
        server.transport_config(timing.clone());

        let mut client_crypto = rustls::ClientConfig::builder()
            .dangerous()
            .with_custom_certificate_verifier(SkipServerVerification::new())
            .with_no_client_auth();
        client_crypto.alpn_protocols = vec![protocol_quic::ALPN.to_vec()];
        let client_crypto = QuicClientConfig::try_from(client_crypto).map_err(adapter)?;

        let _guard = self.runtime.enter();
        let mut endpoint = first_free_port(self.preferred_port, |port| {
            Endpoint::server(server.clone(), SocketAddr::from((Ipv4Addr::UNSPECIFIED, port)))
        })
        .map_err(adapter)?;
        let mut client = ClientConfig::new(Arc::new(client_crypto));
        client.transport_config(timing);
        endpoint.set_default_client_config(client);

        let accept_endpoint = endpoint.clone();
        let links = self.links.clone();
        let handle = self.handle.clone();
        spawn_reported_on(&self.runtime, "accept", async move {
            while let Some(incoming) = accept_endpoint.accept().await {
                // One task each: a phone that vanished halfway through saying
                // hello must not keep everyone else waiting.
                spawn_reported("answer", answer(incoming, links.clone(), handle.clone()));
            }
        });

        // `slot` is still the guard acquired at the top of this function —
        // std::sync::Mutex is not reentrant, so re-locking `self.endpoint`
        // here would deadlock the very race this function exists to avoid.
        *slot = Some(endpoint.clone());
        Ok(endpoint)
    }
}

/// Try `port`, then the one after it, and so on until one is free.
///
/// Only a port that is taken is worth stepping past. Any other failure would
/// be the same on all of them.
fn first_free_port<T>(
    port: u16,
    mut bind: impl FnMut(u16) -> std::io::Result<T>,
) -> std::io::Result<T> {
    let mut port = port;
    loop {
        match bind(port) {
            Err(error) if error.kind() == ErrorKind::AddrInUse && port < u16::MAX => {
                tracing::info!(port, "port taken, trying the next");
                port += 1;
            }
            result => return result,
        }
    }
}

fn spawn_readers(handle: Arc<Mutex<Option<EngineHandle>>>, path: PathId, connection: Connection) {
    let datagram_connection = connection.clone();
    let datagram_handle = handle.clone();
    spawn_reported("read-datagram", async move {
        while let Ok(data) = datagram_connection.read_datagram().await {
            emit(&datagram_handle, PlatformEvent::DatagramReceived { path, data: data.to_vec() });
        }
    });

    spawn_reported("read-reliable", async move {
        while let Ok(mut stream) = connection.accept_uni().await {
            match stream.read_to_end(MAX_CONTROL_RECORD).await {
                Ok(data) => emit(&handle, PlatformEvent::ReliableReceived { path, data }),
                Err(_) => break,
            }
        }
    });
}

/// Send one path's control records, one at a time.
///
/// Each record is its own stream and streams are accepted in the order they
/// were opened, so a single sender is what keeps records in order. A task per
/// record let them overtake each other, and the receiver treats a record out of
/// order as an attack and drops the session.
async fn send_records(connection: Connection, mut queue: mpsc::UnboundedReceiver<Vec<u8>>) {
    while let Some(record) = queue.recv().await {
        let Ok(mut stream) = connection.open_uni().await else { return };
        if stream.write_all(&record).await.is_err() {
            return;
        }
        let _ = stream.finish();
    }
}

/// Match a peer's connection to the link we opened to them.
///
/// With no link left to match, they are new to us or are starting over, perhaps
/// after a restart we have not noticed. Either way it takes a link from us to
/// hear them, so the engine is asked for one and they wait until it opens.
async fn answer(
    incoming: Incoming,
    links: Arc<Mutex<Links>>,
    handle: Arc<Mutex<Option<EngineHandle>>>,
) {
    let Ok(connection) = incoming.await else { return };
    let remote = connection.remote_address();
    let Ok(mut all) = links.lock() else { return };
    let unanswered = all.open.iter_mut().find(|(_, link)| link.remote == remote && !link.answered);
    if let Some((path, link)) = unanswered {
        link.answered = true;
        spawn_readers(handle, *path, connection);
    } else {
        all.waiting.retain(|_, waiting| waiting.close_reason().is_none());
        all.waiting.insert(remote, connection);
        let endpoint = AnvilEndpoint::new(PathKind::Lan, remote.to_string());
        emit(&handle, PlatformEvent::PeerDialled { endpoint });
    }
}

/// Tell the engine when a path dies, so nothing is sent into it believing it
/// arrived. Silent if this side closed it: the engine already knows.
async fn report_loss(
    handle: Arc<Mutex<Option<EngineHandle>>>,
    links: Arc<Mutex<Links>>,
    path: PathId,
    connection: Connection,
) {
    let reason = connection.closed().await;
    let was_open =
        links.lock().map(|mut links| links.open.remove(&path).is_some()).unwrap_or(false);
    if was_open {
        emit(&handle, PlatformEvent::PathLost { path, reason: reason.to_string() });
    }
}

/// Spawn a task whose panic is reported instead of being silently dropped
/// with the discarded `JoinHandle`.
///
/// This function must be called from within a tokio runtime context (it is,
/// for every call site today — the connect/accept tasks and `spawn_readers`
/// all run inside the `anvil-quic` runtime).
fn spawn_reported(name: &'static str, task: impl Future<Output = ()> + Send + 'static) {
    let handle = tokio::spawn(task);
    tokio::spawn(async move {
        if let Err(error) = handle.await {
            eprintln!("[anvil] task `{name}` panicked: {error}");
        }
    });
}

/// [`spawn_reported`] for callers on a thread that is *outside* the runtime,
/// where `tokio::spawn` would itself panic (e.g. the engine thread).
fn spawn_reported_on(
    runtime: &tokio::runtime::Runtime,
    name: &'static str,
    task: impl Future<Output = ()> + Send + 'static,
) {
    let handle = runtime.spawn(task);
    runtime.spawn(async move {
        if let Err(error) = handle.await {
            eprintln!("[anvil] task `{name}` panicked: {error}");
        }
    });
}

fn emit(handle: &Mutex<Option<EngineHandle>>, event: PlatformEvent) {
    if let Ok(handle) = handle.lock() {
        if let Some(handle) = handle.as_ref() {
            let _ = handle.platform(event);
        }
    }
}

fn adapter(error: impl core::fmt::Display) -> anvil_core::Error {
    PlatformError::Adapter(error.to_string()).into()
}

#[derive(Debug)]
struct SkipServerVerification(Arc<rustls::crypto::CryptoProvider>);

impl SkipServerVerification {
    fn new() -> Arc<Self> {
        Arc::new(Self(Arc::new(rustls::crypto::ring::default_provider())))
    }
}

impl ServerCertVerifier for SkipServerVerification {
    fn verify_server_cert(
        &self,
        _end_entity: &CertificateDer<'_>,
        _intermediates: &[CertificateDer<'_>],
        _server_name: &ServerName<'_>,
        _ocsp: &[u8],
        _now: UnixTime,
    ) -> core::result::Result<ServerCertVerified, rustls::Error> {
        Ok(ServerCertVerified::assertion())
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> core::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(
            message,
            cert,
            dss,
            &self.0.signature_verification_algorithms,
        )
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &rustls::DigitallySignedStruct,
    ) -> core::result::Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            message,
            cert,
            dss,
            &self.0.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.0.signature_verification_algorithms.supported_schemes()
    }
}

/// Whole engines talking over real QUIC on this machine's loopback.
#[cfg(all(test, feature = "crypto"))]
mod tests {
    use std::time::{Duration, Instant};

    use anvil_core::chat::{Attachment, Conversation, DeliveryState, FileInfo, FileKind};
    use anvil_core::crypto::PublicIdentity;
    use anvil_core::discovery::{Advertisement, PeerAdvertisement};
    use anvil_core::peer::{CallEnded, CallState};
    use anvil_core::platform::{
        AudioAdapter, Capabilities, DiscoveryAdapter, KeyStoreAdapter, TransportAdapter,
    };
    use anvil_core::{
        AnvilConfig, AudioConfig, Command, Engine, Event, PeerId, PlatformAdapter, RecordingSink,
        SystemClock,
    };

    use super::*;

    type Keychain = Arc<Mutex<Option<Vec<u8>>>>;

    /// A phone whose only real parts are its network and its saved identity.
    #[derive(Debug)]
    struct Phone(Arc<QuicTransport>, Keychain);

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
        fn connect(&self, path: PathId, endpoint: &AnvilEndpoint) -> Result<()> {
            self.0.connect(path, endpoint)
        }
        fn close(&self, path: PathId) -> Result<()> {
            self.0.close(path)
        }
        fn send_datagram(&self, path: PathId, data: &[u8]) -> Result<()> {
            self.0.send_datagram(path, data)
        }
        fn send_reliable(&self, path: PathId, data: &[u8]) -> Result<()> {
            self.0.send_reliable(path, data)
        }
        fn listen(&self, kind: PathKind) -> Result<AnvilEndpoint> {
            let port = self.0.listen(kind)?;
            Ok(AnvilEndpoint::new(kind, format!("127.0.0.1:{port}")))
        }
    }

    impl AudioAdapter for Phone {
        fn start_capture(&self, _config: &AudioConfig) -> Result<()> {
            Ok(())
        }
        fn stop_capture(&self) -> Result<()> {
            Ok(())
        }
        fn start_playback(&self, _config: &AudioConfig) -> Result<()> {
            Ok(())
        }
        fn stop_playback(&self) -> Result<()> {
            Ok(())
        }
        fn play(&self, _frame: &anvil_core::audio::PcmFrame) -> Result<()> {
            Ok(())
        }
    }

    impl KeyStoreAdapter for Phone {
        fn load_identity(&self) -> Result<Option<Vec<u8>>> {
            Ok(self.1.lock().unwrap().clone())
        }
        fn store_identity(&self, bytes: &[u8]) -> Result<()> {
            *self.1.lock().unwrap() = Some(bytes.to_vec());
            Ok(())
        }
        fn clear_identity(&self) -> Result<()> {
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

    struct Node {
        port: u16,
        quic: Arc<QuicTransport>,
        sink: Arc<RecordingSink>,
        handle: EngineHandle,
        identity: PublicIdentity,
        keychain: Keychain,
        engine: Option<std::thread::JoinHandle<()>>,
        files: std::path::PathBuf,
    }

    impl Node {
        fn start(name: &str) -> Self {
            // Any free port, so tests can run side by side.
            Self::start_preferring(name, 0)
        }

        fn start_preferring(name: &str, port: u16) -> Self {
            Self::launch(name, port, Keychain::default())
        }

        /// The app is killed, and opened again on `port`.
        ///
        /// Killed means no goodbye: nobody it was connected to is told.
        fn restart(mut self, port: u16) -> Self {
            let keychain = self.keychain.clone();
            self.handle.send(Command::Shutdown);
            self.engine.take().expect("running").join().expect("engine thread");
            drop(self);
            Self::launch("restarted", port, keychain)
        }

        fn launch(name: &str, port: u16, keychain: Keychain) -> Self {
            let quic = Arc::new(QuicTransport::preferring_port(port).expect("transport"));
            let port = quic.listen(PathKind::Lan).expect("listening");
            let sink = Arc::new(RecordingSink::new());
            let files = std::env::temp_dir()
                .join(format!("anvil-test-{}", anvil_core::chat::MessageId::generate().to_hex()));
            let (mut engine, handle) = Engine::new(
                AnvilConfig { files_dir: Some(files.clone()), ..AnvilConfig::default() },
                Arc::new(Phone(quic.clone(), keychain.clone())),
                sink.clone(),
                Arc::new(SystemClock::new()),
                PeerId::UNSPECIFIED,
            );
            quic.set_handle(handle.clone());
            engine.handle_command(Command::Platform(PlatformEvent::LifecycleChanged {
                foreground: true,
            }));
            if engine.profile().is_none() {
                engine.handle_command(Command::CreateProfile { display_name: name.into() });
            }
            let identity = PublicIdentity::new(engine.profile().expect("profile").public_key);
            let engine = Some(std::thread::spawn(move || engine.run()));
            Self { port, quic, sink, handle, identity, keychain, engine, files }
        }

        fn discover(&self, other: &Self) {
            let address = format!("127.0.0.1:{}", other.port);
            self.handle.platform(PlatformEvent::PeerAdvertised {
                advertisement: PeerAdvertisement {
                    kind: PathKind::Lan,
                    handle: address.clone(),
                    endpoint: AnvilEndpoint::new(PathKind::Lan, address),
                    advertisement: Advertisement::new(other.identity.fingerprint(), None, "peer"),
                },
            });
        }

        fn say(&self, to: &Self, body: &str) {
            self.handle.send(Command::SendMessage {
                conversation: Conversation::Direct(to.identity.peer_id()),
                body: body.into(),
            });
        }

        /// Send a file of `size` unremarkable bytes, and say what they were.
        fn send_file(&self, to: &Self, name: &str, size: usize) -> Vec<u8> {
            let bytes: Vec<u8> = (0..size).map(|n| (n * 31 + n / 251) as u8).collect();
            let source = self.files.join("outbox").join(name);
            std::fs::create_dir_all(source.parent().unwrap()).unwrap();
            std::fs::write(&source, &bytes).unwrap();
            self.handle.send(Command::SendFile {
                peer_id: to.identity.peer_id(),
                source,
                info: FileInfo {
                    kind: FileKind::Document,
                    name: name.into(),
                    size: 0,
                    duration_ms: 0,
                    waveform: Vec::new(),
                },
            });
            bytes
        }

        /// Each file seen so far: its name, where it is, and how far it got.
        fn files(events: &[Event]) -> Vec<(String, std::path::PathBuf, DeliveryState)> {
            let mut files = Vec::new();
            for event in events {
                match event {
                    Event::MessageReceived { message } => {
                        if let Some(Attachment { info, path }) = &message.attachment {
                            let (name, path) = (info.name.clone(), path.clone());
                            files.push((message.id, (name, path, message.delivery)));
                        }
                    }
                    Event::MessageDelivery { id, delivery } => {
                        for (_, file) in files.iter_mut().filter(|(file, _)| file == id) {
                            file.2 = *delivery;
                        }
                    }
                    _ => {}
                }
            }
            files.into_iter().map(|(_, file)| file).collect()
        }

        fn wait_for_files(&self, count: usize, state: DeliveryState) -> Vec<std::path::PathBuf> {
            self.wait_for("files", |events| {
                let files = Self::files(events);
                files.len() == count && files.iter().all(|file| file.2 == state)
            });
            Self::files(&self.sink.events()).into_iter().map(|file| file.1).collect()
        }

        fn wait_for(&self, what: &str, wanted: impl Fn(&[Event]) -> bool) {
            let deadline = Instant::now() + Duration::from_secs(5);
            while !wanted(&self.sink.events()) {
                assert!(Instant::now() < deadline, "no {what}; saw {:#?}", self.sink.events());
                std::thread::sleep(Duration::from_millis(20));
            }
        }

        fn met_someone(events: &[Event]) -> bool {
            events.iter().any(
                |event| matches!(event, Event::PeerDiscovered { peer } if peer.peer_id.is_some()),
            )
        }

        fn received(&self) -> Vec<String> {
            let own = self.identity.peer_id();
            self.sink
                .events()
                .iter()
                .filter_map(|event| match event {
                    Event::MessageReceived { message } if message.from != own => {
                        Some(message.body.clone())
                    }
                    _ => None,
                })
                .collect()
        }
    }

    impl Drop for Node {
        fn drop(&mut self) {
            self.handle.send(Command::Shutdown);
            let _ = std::fs::remove_dir_all(&self.files);
            let _ = std::fs::remove_file(&self.files);
        }
    }

    fn connected_pair() -> (Node, Node) {
        introduce(Node::start("Alice"), Node::start("Bob"))
    }

    fn introduce(alice: Node, bob: Node) -> (Node, Node) {
        alice.discover(&bob);
        bob.discover(&alice);
        for node in [&alice, &bob] {
            node.wait_for("authenticated peer", Node::met_someone);
        }
        (alice, bob)
    }

    #[test]
    fn ports_are_tried_one_after_another() {
        let mut tried = Vec::new();
        let port = first_free_port(47_820, |port| {
            tried.push(port);
            if port < 47_823 {
                Err(ErrorKind::AddrInUse.into())
            } else {
                Ok(port)
            }
        });
        assert_eq!(port.unwrap(), 47_823);
        assert_eq!(tried, [47_820, 47_821, 47_822, 47_823]);

        // Nothing left to try, and nothing that trying again would help.
        let full = first_free_port(u16::MAX - 1, |_| Err::<(), _>(ErrorKind::AddrInUse.into()));
        assert_eq!(full.unwrap_err().kind(), ErrorKind::AddrInUse);
        let mut attempts = 0;
        let refused = first_free_port(47_820, |_| {
            attempts += 1;
            Err::<(), _>(ErrorKind::PermissionDenied.into())
        });
        assert!(refused.is_err());
        assert_eq!(attempts, 1);
    }

    /// Another app may be using our usual port. That is not the user's problem.
    #[test]
    fn a_taken_port_does_not_stop_people_connecting() {
        let (_other_app, taken) = (41_000..)
            .find_map(|port| Some((std::net::UdpSocket::bind(("0.0.0.0", port)).ok()?, port)))
            .expect("a port for another app");

        let alice = Node::start_preferring("Alice", taken);
        let bob = Node::start_preferring("Bob", taken);
        assert!(alice.port > taken, "stepped past the other app");
        assert!(bob.port > alice.port, "and past Alice, on the same machine");
        assert_eq!(alice.quic.listen(PathKind::Lan).unwrap(), alice.port, "port is stable");

        let (alice, bob) = introduce(alice, bob);
        alice.say(&bob, "found you");
        bob.wait_for("message", |_| bob.received() == ["found you".to_owned()]);
        bob.say(&alice, "and you");
        alice.wait_for("reply", |_| alice.received() == ["and you".to_owned()]);
    }

    /// People do not talk constantly. A link that dies in a quiet half minute
    /// strands everyone who merely paused.
    #[test]
    fn a_quiet_link_still_delivers() {
        let (alice, bob) = connected_pair();
        std::thread::sleep(Duration::from_secs(32));
        alice.say(&bob, "still there?");
        bob.wait_for("message after the silence", |_| {
            bob.received() == ["still there?".to_owned()]
        });
    }

    /// Records carry a sequence number and one out of order closes the link, so
    /// the transport must not let two sent back to back overtake each other.
    #[test]
    fn records_sent_back_to_back_arrive_in_order() {
        let (alice, bob) = connected_pair();
        let sent: Vec<String> = (0..200).map(|n| format!("message {n}")).collect();
        for body in &sent {
            alice.say(&bob, body);
        }
        bob.wait_for("burst in order", |_| bob.received() == sent);
    }

    fn assert_talking(alice: &Node, bob: &Node) {
        for node in [alice, bob] {
            node.wait_for("authenticated peer", Node::met_someone);
        }
        // Whoever noticed first may still be swapping links, so keep asking.
        for (from, to) in [(alice, bob), (bob, alice)] {
            to.wait_for("a message", |_| {
                from.say(to, "back again");
                std::thread::sleep(Duration::from_millis(100));
                !to.received().is_empty()
            });
        }
        for node in [alice, bob] {
            let alarms: Vec<_> = node
                .sink
                .events()
                .into_iter()
                .filter(|event| matches!(event, Event::Error { .. }))
                .collect();
            assert!(alarms.is_empty(), "reconnecting is not the user's problem: {alarms:?}");
        }
    }

    /// Someone who stopped being discoverable does not answer strangers.
    #[test]
    fn strangers_are_not_answered_while_hidden() {
        let (alice, bob) = (Node::start("Alice"), Node::start("Bob"));
        bob.discover(&alice);
        std::thread::sleep(Duration::from_millis(500));
        assert!(!Node::met_someone(&bob.sink.events()));
        assert!(!Node::met_someone(&alice.sink.events()));

        // Until they are discoverable again, and find each other.
        alice.handle.send(Command::StartDiscovery);
        alice.discover(&bob);
        assert_talking(&alice, &bob);
    }

    /// The restarted phone sees everyone afresh. Everyone else has had it on
    /// their list all along, and still believes in the link that died.
    #[test]
    fn a_restarted_phone_reconnects() {
        let (alice, bob) = connected_pair();
        let port = bob.port;
        let bob = bob.restart(port);
        alice.discover(&bob);
        bob.discover(&alice);
        assert_talking(&alice, &bob);
    }

    /// Discovery only speaks up when something changes, so the phone that
    /// stayed may hear nothing new. Being dialled has to be enough.
    #[test]
    fn a_restarted_phone_reconnects_without_being_rediscovered() {
        let (alice, bob) = connected_pair();
        let port = bob.port;
        let bob = bob.restart(port);
        bob.discover(&alice);
        assert_talking(&alice, &bob);
    }

    #[test]
    fn a_restarted_phone_reconnects_from_another_port() {
        let (alice, bob) = connected_pair();
        alice.handle.send(Command::StartDiscovery);
        let bob = bob.restart(0);
        bob.discover(&alice);
        assert_talking(&alice, &bob);
    }

    /// Both apps are fine and the link between them is not, as after a minute
    /// with no Wi-Fi. Nobody is discovered again.
    #[test]
    fn a_dropped_link_is_restored() {
        let (alice, bob) = connected_pair();
        for node in [&alice, &bob] {
            for link in node.quic.links.lock().unwrap().open.values() {
                link.connection.close(0u32.into(), b"out of range");
            }
        }
        assert_talking(&alice, &bob);
    }

    /// Only one side may notice. The other has to let go of a working link.
    #[test]
    fn a_link_lost_by_one_side_is_restored() {
        let (alice, bob) = connected_pair();
        for link in alice.quic.links.lock().unwrap().open.values() {
            link.connection.close(0u32.into(), b"gone");
        }
        assert_talking(&alice, &bob);
        for node in [&alice, &bob] {
            assert_eq!(node.quic.links.lock().unwrap().open.len(), 1, "old links are closed");
        }
    }

    #[test]
    fn one_phone_finding_the_other_is_enough() {
        let (alice, bob) = (Node::start("Alice"), Node::start("Bob"));
        alice.handle.send(Command::StartDiscovery);
        bob.discover(&alice);
        assert_talking(&alice, &bob);
    }

    /// Nobody on a call with a phone that restarted is on a call any more.
    #[test]
    fn a_restart_ends_the_call() {
        let (alice, bob) = connected_pair();
        alice.handle.send(Command::CallPeer { peer_id: bob.identity.peer_id() });
        bob.wait_for("ringing", |events| {
            events.iter().any(|event| {
                matches!(event, Event::CallStateChanged { state: CallState::Incoming { .. }, .. })
            })
        });
        bob.handle.send(Command::AcceptCall);
        alice.wait_for("answer", |events| {
            events.iter().any(|event| {
                matches!(event, Event::CallStateChanged { state: CallState::Active { .. }, .. })
            })
        });
        let port = bob.port;
        let bob = bob.restart(port);
        bob.discover(&alice);
        alice.wait_for("end of the call", |events| {
            events.iter().any(|event| {
                matches!(event, Event::CallFinished { reason: CallEnded::Unreachable, .. })
            })
        });
    }

    #[test]
    fn files_arrive_whole_in_both_directions_at_once() {
        let (alice, bob) = connected_pair();
        let sent = [
            alice.send_file(&bob, "one.pdf", 3_000_001),
            alice.send_file(&bob, "two.jpg", 16 * 1024),
            alice.send_file(&bob, "three", 1),
        ];
        let reply = bob.send_file(&alice, "reply.m4a", 500_000);

        // Alice and Bob each end up with all four: what they sent and received.
        let at_alice = alice.wait_for_files(4, DeliveryState::Delivered);
        let at_bob = bob.wait_for_files(4, DeliveryState::Delivered);
        let stored = |paths: &[std::path::PathBuf], node: &Node| -> Vec<Vec<u8>> {
            paths
                .iter()
                .filter(|path| path.parent() == Some(node.files.as_path()))
                .map(|path| std::fs::read(path).unwrap())
                .collect()
        };
        assert!(stored(&at_bob, &bob) == sent, "Bob has something else");
        assert!(stored(&at_alice, &alice) == [reply], "Alice has something else");
    }

    /// Records are delivered strictly in order, so a file sent in one go would
    /// hold up everything said after it.
    #[test]
    fn a_message_does_not_wait_for_a_large_file() {
        let (alice, bob) = connected_pair();
        alice.send_file(&bob, "film.mov", 30_000_000);
        alice.say(&bob, "look at this");
        bob.wait_for("message", |events| {
            events.iter().any(|event| {
                matches!(event, Event::MessageReceived { message } if message.body == "look at this")
            })
        });
        assert_eq!(Node::files(&bob.sink.events())[0].2, DeliveryState::Pending);
        assert!(bob.sink.events().len() < 40, "progress is reported sparingly");
        bob.wait_for_files(1, DeliveryState::Delivered);
        alice.wait_for_files(1, DeliveryState::Delivered);
    }

    #[test]
    fn a_file_cut_off_halfway_is_reported_by_both_and_not_kept() {
        let (alice, bob) = connected_pair();
        alice.send_file(&bob, "film.mov", 60_000_000);
        bob.wait_for("progress", |events| {
            events.iter().any(|event| matches!(event, Event::MessageProgress { .. }))
        });
        for link in bob.quic.links.lock().unwrap().open.values() {
            link.connection.close(0u32.into(), b"out of range");
        }
        alice.wait_for_files(1, DeliveryState::Undeliverable);
        let partial = bob.wait_for_files(1, DeliveryState::Undeliverable);
        assert!(!partial[0].exists(), "half a film was kept");

        // And the next one is unaffected, once they are back in touch.
        assert_talking(&alice, &bob);
        alice.send_file(&bob, "small.txt", 10);
        bob.wait_for("the next file", |events| {
            Node::files(events).last().is_some_and(|file| file.2 == DeliveryState::Delivered)
        });
    }

    #[test]
    fn a_file_that_cannot_be_stored_is_refused_without_harming_the_link() {
        let (alice, bob) = connected_pair();
        std::fs::write(&bob.files, b"not a directory").unwrap();
        alice.send_file(&bob, "notes.txt", 400_000);
        alice.wait_for_files(1, DeliveryState::Undeliverable);
        assert!(Node::files(&bob.sink.events()).is_empty());
        assert_talking(&alice, &bob);
    }

    /// When the other phone goes, saying "sent" would be a lie.
    #[test]
    fn a_message_to_a_dead_link_is_reported_undeliverable() {
        let (alice, bob) = connected_pair();
        if let Some(endpoint) = bob.quic.endpoint.lock().unwrap().as_ref() {
            endpoint.close(0u32.into(), b"gone");
        }
        std::thread::sleep(Duration::from_millis(300));
        alice.say(&bob, "hello?");
        alice.wait_for("undeliverable report", |events| {
            events.iter().any(|event| {
                matches!(
                    event,
                    Event::MessageDelivery { delivery: DeliveryState::Undeliverable, .. }
                )
            })
        });
    }
}
