#![forbid(unsafe_code)]

use std::{
    collections::HashMap,
    net::{IpAddr, Ipv4Addr, SocketAddr},
    path::{Path, PathBuf},
    sync::{
        atomic::{AtomicU64, AtomicUsize, Ordering},
        Arc, Mutex,
    },
    time::{Duration, Instant},
};

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use duhcord_companion_engine::{
    AttachmentInfo, ChannelId, DmInfo, MessageId, UserId, UserInfo, WireMessage,
};
use duhcord_companion_store::{Store, StoreError};
use duhcord_private_protocol::{self as protocol, Kind};
use futures_util::{SinkExt, StreamExt};
use ring::signature::{Ed25519KeyPair, KeyPair};
use serde_json::{json, Value};
use thiserror::Error;
use tokio::{
    net::{TcpListener, TcpStream},
    sync::{mpsc, watch},
};
use tokio_tungstenite::{
    accept_hdr_async_with_config,
    tungstenite::{
        handshake::server::{Request, Response},
        protocol::{frame::coding::CloseCode, CloseFrame, WebSocketConfig},
        Error as WebSocketError, Message,
    },
    WebSocketStream,
};
use zeroize::Zeroizing;

/// The bridge protocol version (spec/BRIDGE.md), sent as `v` in the plugin's `hello`. 3 = mutual Ed25519
/// challenge-response authentication + private messaging v3 (`dhc3:`): v1/v2 plugins are turned away with
/// `plugin-outdated`.
pub const BRIDGE_VERSION: u64 = 3;
const PORT_START: u16 = 47_823;
const PORT_END: u16 = 47_827;
const MAX_FRAME_SIZE: usize = 1024 * 1024;
const MAX_CONNECTIONS: usize = 8;
const MAX_UNAUTH_CONNECTIONS: usize = 4;
const MAX_FRAMES_PER_SECOND: usize = 200;
const MAX_UNPAIRED_ERRORS: usize = 10;
const UPGRADE_TIMEOUT: Duration = Duration::from_secs(5);
const AUTH_TIMEOUT: Duration = Duration::from_secs(10);
const PAIRING_TIMEOUT: Duration = Duration::from_secs(120);
const ALLOWED_ORIGINS: [&str; 3] = [
    "https://discord.com",
    "https://ptb.discord.com",
    "https://canary.discord.com",
];

/// Exact signed transcript for bridge v3 mutual authentication (spec/BRIDGE.md).
pub fn bridge_auth_transcript(
    port: u16,
    user_id: UserId,
    host: &str,
    client_nonce: &[u8],
    server_nonce: &[u8],
) -> Vec<u8> {
    let user_text = user_id.to_string();
    let mut out = Vec::with_capacity(
        18 + 2 + user_text.len() + 1 + host.len() + 1 + client_nonce.len() + 1 + server_nonce.len(),
    );
    out.extend_from_slice(b"duhcord-bridge-v3\0");
    out.extend_from_slice(&port.to_be_bytes());
    out.extend_from_slice(user_text.as_bytes());
    out.push(0);
    out.extend_from_slice(host.as_bytes());
    out.push(0);
    out.extend_from_slice(client_nonce);
    out.push(0);
    out.extend_from_slice(server_nonce);
    out
}

pub type ConnectionId = u64;

#[derive(Clone)]
pub struct BridgeConfig {
    pub companion_version: String,
}

impl Default for BridgeConfig {
    fn default() -> Self {
        Self {
            companion_version: "1.0.0".to_owned(),
        }
    }
}

pub enum CompanionFrame {
    Send {
        nonce: String,
        channel_id: ChannelId,
        content: String,
    },
    Edit {
        nonce: String,
        channel_id: ChannelId,
        message_id: MessageId,
        content: String,
    },
    Delete {
        nonce: String,
        channel_id: ChannelId,
        message_id: MessageId,
    },
    NeedHistory {
        channel_id: ChannelId,
        before: Option<MessageId>,
    },
    Status {
        channel_id: ChannelId,
        state: String,
        verified: bool,
        new_key: bool,
        peer_class: Option<String>,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ChannelContext {
    pub channel_id: ChannelId,
    pub kind: String,
    pub guild_id: Option<u64>,
    pub owner_id: Option<UserId>,
    pub parent_id: Option<ChannelId>,
    pub is_admin: bool,
    pub is_server_owner: bool,
    pub is_role_restricted: bool,
    pub rate_limit_per_user: u32,
}

pub enum BridgeEvent {
    /// A plugin spoke another bridge version and was turned away. `plugin_outdated`: the plugin is the older side.
    VersionMismatch {
        conn: ConnectionId,
        host: Option<String>,
        plugin_version: Option<String>,
        plugin_outdated: bool,
    },
    PairingRequested {
        conn: ConnectionId,
        host: String,
        user_id: UserId,
        code: String,
    },
    Ready {
        conn: ConnectionId,
        user_id: UserId,
        host: String,
    },
    Dm {
        conn: ConnectionId,
        info: DmInfo,
    },
    ChannelContext {
        conn: ConnectionId,
        info: ChannelContext,
    },
    Messages {
        conn: ConnectionId,
        channel: ChannelId,
        messages: Vec<WireMessage>,
        before: Option<MessageId>,
        exhausted: bool,
    },
    Deleted {
        conn: ConnectionId,
        channel: ChannelId,
        ids: Vec<MessageId>,
    },
    Open {
        conn: ConnectionId,
        channel: ChannelId,
    },
    Sent {
        conn: ConnectionId,
        nonce: String,
        message_id: MessageId,
    },
    SendFailed {
        conn: ConnectionId,
        nonce: String,
        error: String,
    },
    Disconnected {
        conn: ConnectionId,
        user_id: Option<UserId>,
    },
}

#[derive(Debug, Error)]
pub enum BridgeError {
    #[error("bridge I/O failed: {0}")]
    Io(#[from] std::io::Error),
    #[error("pairing store failed: {0}")]
    Store(#[from] StoreError),
    #[error("no available bridge port in 47823-47827")]
    NoPort,
    #[error("connection is not available")]
    NoConnection,
    #[error("connection is not paired")]
    NotReady,
    #[error("only handshake and encrypted content may be sent")]
    NotPrivate,
    #[error("bridge command channel is closed")]
    Closed,
}

struct Connection {
    user_id: Option<UserId>,
    ready: bool,
    pairing_pending: bool,
    token_hash: Option<[u8; 32]>,
    commands: mpsc::UnboundedSender<ConnectionCommand>,
}

enum ConnectionCommand {
    Approve,
    Deny,
    Frame(CompanionFrame),
    Revoke,
}

pub struct BridgeHandle {
    local_addr: SocketAddr,
    bridge_file: PathBuf,
    companion_key: String,
    connections: Arc<Mutex<HashMap<ConnectionId, Connection>>>,
    store: Arc<Store>,
    shutdown: watch::Sender<bool>,
    shutdown_done: watch::Receiver<bool>,
}

impl Clone for BridgeHandle {
    fn clone(&self) -> Self {
        Self {
            local_addr: self.local_addr,
            bridge_file: self.bridge_file.clone(),
            companion_key: self.companion_key.clone(),
            connections: Arc::clone(&self.connections),
            store: Arc::clone(&self.store),
            shutdown: self.shutdown.clone(),
            shutdown_done: self.shutdown_done.clone(),
        }
    }
}

impl BridgeHandle {
    pub fn local_addr(&self) -> SocketAddr {
        self.local_addr
    }

    /// The companion's persistent Ed25519 bridge-identity public key (base64url, 32 raw bytes).
    pub fn companion_key(&self) -> &str {
        &self.companion_key
    }

    pub fn approve_pairing(&self, conn: ConnectionId) -> Result<(), BridgeError> {
        let connections = lock_connections(&self.connections);
        let connection = connections.get(&conn).ok_or(BridgeError::NoConnection)?;
        if !connection.pairing_pending {
            return Err(BridgeError::NotReady);
        }
        connection
            .commands
            .send(ConnectionCommand::Approve)
            .map_err(|_| BridgeError::Closed)
    }

    pub fn deny_pairing(&self, conn: ConnectionId) -> Result<(), BridgeError> {
        let connections = lock_connections(&self.connections);
        let connection = connections.get(&conn).ok_or(BridgeError::NoConnection)?;
        if !connection.pairing_pending {
            return Err(BridgeError::NotReady);
        }
        connection
            .commands
            .send(ConnectionCommand::Deny)
            .map_err(|_| BridgeError::Closed)
    }

    pub fn send(&self, conn: ConnectionId, frame: CompanionFrame) -> Result<(), BridgeError> {
        validate_frame(&frame)?;
        let connections = lock_connections(&self.connections);
        let connection = connections.get(&conn).ok_or(BridgeError::NoConnection)?;
        if !connection.ready {
            return Err(BridgeError::NotReady);
        }
        connection
            .commands
            .send(ConnectionCommand::Frame(frame))
            .map_err(|_| BridgeError::Closed)
    }

    pub fn send_user(&self, user_id: UserId, frame: CompanionFrame) -> Result<usize, BridgeError> {
        validate_frame(&frame)?;
        let connections = lock_connections(&self.connections);
        let mut sent = 0;
        for connection in connections
            .values()
            .filter(|connection| connection.ready && connection.user_id == Some(user_id))
        {
            if connection
                .commands
                .send(ConnectionCommand::Frame(clone_frame(&frame)))
                .is_ok()
            {
                sent += 1;
            }
        }
        Ok(sent)
    }

    pub fn revoke(&self, token_hash: [u8; 32]) -> Result<bool, BridgeError> {
        let revoked = self.store.revoke_pairing(&token_hash)?;
        let connections = lock_connections(&self.connections);
        for connection in connections.values() {
            if connection.token_hash == Some(token_hash) {
                let _ = connection.commands.send(ConnectionCommand::Revoke);
            }
        }
        Ok(revoked)
    }

    pub async fn shutdown(&self) {
        let _ = self.shutdown.send(true);
        {
            let connections = lock_connections(&self.connections);
            for connection in connections.values() {
                let _ = connection.commands.send(ConnectionCommand::Revoke);
            }
        }
        let mut done = self.shutdown_done.clone();
        if !*done.borrow() {
            let _ = done.changed().await;
        }
        let _ = std::fs::remove_file(&self.bridge_file);
    }
}

pub struct Bridge;

impl Bridge {
    pub async fn start(
        config_dir: impl AsRef<Path>,
        config: BridgeConfig,
    ) -> Result<(BridgeHandle, mpsc::UnboundedReceiver<BridgeEvent>), BridgeError> {
        let store = Arc::new(Store::open(config_dir.as_ref())?);
        Self::start_with_store(config_dir, store, config).await
    }

    /// Starts the bridge with a store shared with the rest of the companion.
    pub async fn start_with_store(
        config_dir: impl AsRef<Path>,
        store: Arc<Store>,
        config: BridgeConfig,
    ) -> Result<(BridgeHandle, mpsc::UnboundedReceiver<BridgeEvent>), BridgeError> {
        let config_dir = config_dir.as_ref();
        let seed = store.load_or_create_bridge_key()?;
        let identity = Arc::new(
            Ed25519KeyPair::from_seed_unchecked(&seed[..])
                .map_err(|_| BridgeError::Store(StoreError::Crypto))?,
        );
        let companion_key = URL_SAFE_NO_PAD.encode(identity.public_key().as_ref());
        let (listener, local_addr) = bind_listener().await?;
        let bridge_file = config_dir.join("bridge.json");
        let config_file = json!({"port": local_addr.port(), "version": BRIDGE_VERSION});
        Store::write_private_file(
            &bridge_file,
            &serde_json::to_vec(&config_file).expect("bridge config serializes"),
        )?;
        let (event_tx, event_rx) = mpsc::unbounded_channel();
        let (shutdown_tx, mut shutdown_rx) = watch::channel(false);
        let (shutdown_done_tx, shutdown_done_rx) = watch::channel(false);
        let connections = Arc::new(Mutex::new(HashMap::new()));
        let next_connection = Arc::new(AtomicU64::new(1));
        let active_connections = Arc::new(AtomicUsize::new(0));
        let unauth_connections = Arc::new(AtomicUsize::new(0));
        let handle = BridgeHandle {
            local_addr,
            bridge_file,
            companion_key,
            connections: Arc::clone(&connections),
            store: Arc::clone(&store),
            shutdown: shutdown_tx,
            shutdown_done: shutdown_done_rx,
        };
        let accept_handle = handle.clone();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    changed = shutdown_rx.changed() => {
                        if changed.is_err() || *shutdown_rx.borrow() {
                            break;
                        }
                    }
                    accepted = listener.accept() => {
                        let Ok((stream, remote_addr)) = accepted else {
                            continue;
                        };
                        if active_connections.fetch_add(1, Ordering::AcqRel) >= MAX_CONNECTIONS {
                            active_connections.fetch_sub(1, Ordering::AcqRel);
                            drop(stream);
                            continue;
                        }
                        if unauth_connections.fetch_add(1, Ordering::AcqRel) >= MAX_UNAUTH_CONNECTIONS {
                            unauth_connections.fetch_sub(1, Ordering::AcqRel);
                            active_connections.fetch_sub(1, Ordering::AcqRel);
                            drop(stream);
                            continue;
                        }
                        let conn = next_connection.fetch_add(1, Ordering::Relaxed);
                        let connection_handle = accept_handle.clone();
                        let permit = ConnectionPermit(Arc::clone(&active_connections));
                        let unauth_permit = ConnectionPermit(Arc::clone(&unauth_connections));
                        let event_tx = event_tx.clone();
                        let config = config.clone();
                        let identity = Arc::clone(&identity);
                        tokio::spawn(async move {
                            handle_connection(
                                connection_handle,
                                conn,
                                stream,
                                remote_addr,
                                permit,
                                unauth_permit,
                                identity,
                                config,
                                event_tx,
                            )
                            .await;
                        });
                    }
                }
            }
            let _ = shutdown_done_tx.send(true);
        });
        Ok((handle, event_rx))
    }
}

async fn bind_listener() -> Result<(TcpListener, SocketAddr), BridgeError> {
    for port in PORT_START..=PORT_END {
        match TcpListener::bind(SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port)).await {
            Ok(listener) => {
                let address = listener.local_addr()?;
                return Ok((listener, address));
            }
            Err(_) => continue,
        }
    }
    Err(BridgeError::NoPort)
}

#[derive(Debug)]
enum AuthState {
    AwaitingHello,
    AwaitingAuth { host: String, user_id: UserId },
    AwaitingPairing { host: String, user_id: UserId },
    Ready,
}

#[allow(clippy::result_large_err, clippy::too_many_arguments)]
async fn handle_connection(
    handle: BridgeHandle,
    conn: ConnectionId,
    stream: TcpStream,
    _remote_addr: SocketAddr,
    _permit: ConnectionPermit,
    unauth_permit: ConnectionPermit,
    identity: Arc<Ed25519KeyPair>,
    config: BridgeConfig,
    event_tx: mpsc::UnboundedSender<BridgeEvent>,
) {
    let mut unauth_permit = Some(unauth_permit);
    let origin_allowed = Arc::new(Mutex::new(true));
    let origin_status = Arc::clone(&origin_allowed);
    let port = handle.local_addr.port();
    let callback = move |request: &Request, response: Response| {
        let mut hosts = request.headers().get_all("host").iter();
        let host_valid = match (hosts.next(), hosts.next()) {
            (Some(value), None) => value.to_str().ok().is_some_and(|host| {
                host == format!("127.0.0.1:{port}")
                    || host.eq_ignore_ascii_case(&format!("localhost:{port}"))
            }),
            _ => false,
        };
        if !host_valid {
            return Err(Response::builder()
                .status(403)
                .body(Some("Host must be localhost".to_owned()))
                .expect("valid rejection response"));
        }
        let mut origins = request.headers().get_all("origin").iter();
        let origin_valid = match (origins.next(), origins.next()) {
            (None, _) => true,
            (Some(value), None) => value
                .to_str()
                .is_ok_and(|origin| ALLOWED_ORIGINS.contains(&origin)),
            _ => false,
        };
        *origin_status
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner) = origin_valid;
        Ok(response)
    };
    let mut ws_config = WebSocketConfig::default();
    ws_config.max_message_size = Some(MAX_FRAME_SIZE);
    ws_config.max_frame_size = Some(MAX_FRAME_SIZE);
    let Ok(Ok(mut socket)) = tokio::time::timeout(
        UPGRADE_TIMEOUT,
        accept_hdr_async_with_config(stream, callback, Some(ws_config)),
    )
    .await
    else {
        return;
    };
    if !*origin_allowed
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
    {
        close_socket(&mut socket, CloseCode::Policy, "origin not allowed").await;
        return;
    }

    let (command_tx, mut command_rx) = mpsc::unbounded_channel();
    lock_connections(&handle.connections).insert(
        conn,
        Connection {
            user_id: None,
            ready: false,
            pairing_pending: false,
            token_hash: None,
            commands: command_tx,
        },
    );
    let mut user_id = None;
    let mut auth_state = AuthState::AwaitingHello;
    let mut auth_deadline = Some(tokio::time::Instant::now() + AUTH_TIMEOUT);
    let mut bad_frames = 0usize;
    let mut unpaired_errors = 0usize;
    let mut window_start = Instant::now();
    let mut frame_count = 0usize;

    loop {
        let timeout_fut = async {
            if let Some(deadline) = auth_deadline {
                tokio::time::sleep_until(deadline).await;
            } else {
                std::future::pending::<()>().await;
            }
        };
        tokio::select! {
            _ = timeout_fut => {
                close_socket(&mut socket, CloseCode::Policy, "authentication timeout").await;
                break;
            }
            incoming = socket.next() => {
                let Some(incoming) = incoming else { break };
                let message = match incoming {
                    Ok(message) => message,
                    Err(WebSocketError::Capacity(_)) => {
                        close_socket(&mut socket, CloseCode::Size, "frame too large").await;
                        break;
                    }
                    Err(_) => break,
                };
                match message {
                    Message::Text(text) => {
                        if text.len() > MAX_FRAME_SIZE {
                            close_socket(&mut socket, CloseCode::Size, "frame too large").await;
                            break;
                        }
                        if window_start.elapsed() >= Duration::from_secs(1) {
                            window_start = Instant::now();
                            frame_count = 0;
                        }
                        frame_count += 1;
                        if frame_count > MAX_FRAMES_PER_SECOND {
                            close_socket(&mut socket, CloseCode::Policy, "rate limit exceeded").await;
                            break;
                        }
                        let Ok(value) = serde_json::from_str::<Value>(&text) else {
                            bad_frames += 1;
                            if send_json(&mut socket, json!({"t":"error","code":"bad-frame"})).await.is_err()
                                || bad_frames >= 10
                            {
                                close_socket(&mut socket, CloseCode::Policy, "too many bad frames").await;
                                break;
                            }
                            continue;
                        };
                        let Some(frame_type) = value.get("t").and_then(Value::as_str) else {
                            bad_frames += 1;
                            if send_json(&mut socket, json!({"t":"error","code":"bad-frame"})).await.is_err()
                                || bad_frames >= 10
                            {
                                close_socket(&mut socket, CloseCode::Policy, "too many bad frames").await;
                                break;
                            }
                            continue;
                        };
                        match &auth_state {
                            AuthState::AwaitingHello => {
                                if frame_type != "hello" {
                                    unpaired_errors += 1;
                                    if send_json(&mut socket, json!({"t":"error","code":"unpaired"})).await.is_err()
                                        || unpaired_errors >= MAX_UNPAIRED_ERRORS
                                    {
                                        close_socket(&mut socket, CloseCode::Policy, "unpaired").await;
                                        break;
                                    }
                                    continue;
                                }
                                // spec/BRIDGE.md "Versions": say which side to update, then close.
                                if let Some(version) = value.get("v").and_then(Value::as_u64) {
                                    if version != BRIDGE_VERSION {
                                        let code = if version < BRIDGE_VERSION {
                                            "plugin-outdated"
                                        } else {
                                            "companion-outdated"
                                        };
                                        let _ = send_json(&mut socket, json!({"t":"error","code":code})).await;
                                        close_socket(&mut socket, CloseCode::Policy, code).await;
                                        let _ = event_tx.send(BridgeEvent::VersionMismatch {
                                            conn,
                                            host: value.get("host").and_then(Value::as_str).map(str::to_owned),
                                            plugin_version: value.get("plugin").and_then(Value::as_str).map(str::to_owned),
                                            plugin_outdated: version < BRIDGE_VERSION,
                                        });
                                        break;
                                    }
                                }
                                match parse_hello(&value) {
                                    Some(hello) => {
                                        let mut server_nonce = [0u8; 16];
                                        if getrandom::fill(&mut server_nonce).is_err() {
                                            close_socket(&mut socket, CloseCode::Error, "rng failed").await;
                                            break;
                                        }
                                        let transcript = bridge_auth_transcript(
                                            port,
                                            hello.user_id,
                                            &hello.host,
                                            &hello.client_nonce,
                                            &server_nonce,
                                        );
                                        let sig = identity.sign(&transcript);
                                        let challenge = json!({
                                            "t": "challenge",
                                            "serverNonce": URL_SAFE_NO_PAD.encode(server_nonce),
                                            "companionKey": handle.companion_key,
                                            "sig": URL_SAFE_NO_PAD.encode(sig.as_ref()),
                                        });
                                        if send_json(&mut socket, challenge).await.is_err() {
                                            break;
                                        }
                                        user_id = Some(hello.user_id);
                                        auth_state = AuthState::AwaitingAuth {
                                            host: hello.host,
                                            user_id: hello.user_id,
                                        };
                                    }
                                    None => {
                                        bad_frames += 1;
                                        if send_json(&mut socket, json!({"t":"error","code":"bad-frame"})).await.is_err()
                                            || bad_frames >= 10
                                        {
                                            close_socket(&mut socket, CloseCode::Policy, "too many bad frames").await;
                                            break;
                                        }
                                    }
                                }
                                continue;
                            }
                            AuthState::AwaitingAuth { host, user_id: uid } => {
                                if frame_type == "hello" {
                                    bad_frames += 1;
                                    if send_json(&mut socket, json!({"t":"error","code":"bad-frame"})).await.is_err()
                                        || bad_frames >= 10
                                    {
                                        close_socket(&mut socket, CloseCode::Policy, "too many bad frames").await;
                                        break;
                                    }
                                    continue;
                                }
                                if frame_type != "auth" {
                                    unpaired_errors += 1;
                                    if send_json(&mut socket, json!({"t":"error","code":"unpaired"})).await.is_err()
                                        || unpaired_errors >= MAX_UNPAIRED_ERRORS
                                    {
                                        close_socket(&mut socket, CloseCode::Policy, "unpaired").await;
                                        break;
                                    }
                                    continue;
                                }
                                let Some(raw_token) = parse_auth(&value) else {
                                    bad_frames += 1;
                                    if send_json(&mut socket, json!({"t":"error","code":"bad-frame"})).await.is_err()
                                        || bad_frames >= 10
                                    {
                                        close_socket(&mut socket, CloseCode::Policy, "too many bad frames").await;
                                        break;
                                    }
                                    continue;
                                };
                                let host = host.clone();
                                let uid = *uid;
                                let valid_token = raw_token.as_deref().and_then(decode_token);
                                let paired = valid_token.as_ref().is_some_and(|token| {
                                    matches!(handle.store.has_pairing(token, &host, uid), Ok(true))
                                });
                                if paired {
                                    let token = valid_token.expect("checked paired");
                                    let token_hash = Some(Store::pairing_hash(&token));
                                    auth_state = AuthState::Ready;
                                    auth_deadline = None;
                                    drop(unauth_permit.take());
                                    update_connection(&handle, conn, |entry| {
                                        entry.user_id = Some(uid);
                                        entry.ready = true;
                                        entry.token_hash = token_hash;
                                    });
                                    let _ = send_json(&mut socket, json!({"t":"ready","userId":uid.to_string(),"companion":config.companion_version})).await;
                                    let _ = event_tx.send(BridgeEvent::Ready {
                                        conn,
                                        user_id: uid,
                                        host,
                                    });
                                } else {
                                    begin_pairing(
                                        &handle,
                                        conn,
                                        host.clone(),
                                        uid,
                                        &mut socket,
                                        &event_tx,
                                    )
                                    .await;
                                    auth_state = AuthState::AwaitingPairing { host, user_id: uid };
                                    auth_deadline = Some(tokio::time::Instant::now() + PAIRING_TIMEOUT);
                                }
                                continue;
                            }
                            AuthState::AwaitingPairing { .. } => {
                                if frame_type == "hello" || frame_type == "auth" {
                                    bad_frames += 1;
                                    if send_json(&mut socket, json!({"t":"error","code":"bad-frame"})).await.is_err()
                                        || bad_frames >= 10
                                    {
                                        close_socket(&mut socket, CloseCode::Policy, "too many bad frames").await;
                                        break;
                                    }
                                } else {
                                    unpaired_errors += 1;
                                    if send_json(&mut socket, json!({"t":"error","code":"unpaired"})).await.is_err()
                                        || unpaired_errors >= MAX_UNPAIRED_ERRORS
                                    {
                                        close_socket(&mut socket, CloseCode::Policy, "unpaired").await;
                                        break;
                                    }
                                }
                                continue;
                            }
                            AuthState::Ready => {}
                        }

                        if !dispatch_plugin_frame(
                            frame_type,
                            &value,
                            conn,
                            &mut socket,
                            &event_tx,
                            &mut bad_frames,
                        )
                        .await
                            && bad_frames >= 10
                        {
                            close_socket(&mut socket, CloseCode::Policy, "too many bad frames").await;
                            break;
                        }
                    }
                    Message::Binary(_) => {
                        bad_frames += 1;
                        if send_json(&mut socket, json!({"t":"error","code":"bad-frame"})).await.is_err()
                            || bad_frames >= 10
                        {
                            close_socket(&mut socket, CloseCode::Policy, "too many bad frames").await;
                            break;
                        }
                    }
                    Message::Close(_) => break,
                    Message::Ping(bytes) => {
                        if window_start.elapsed() >= Duration::from_secs(1) {
                            window_start = Instant::now();
                            frame_count = 0;
                        }
                        frame_count += 1;
                        if frame_count > MAX_FRAMES_PER_SECOND {
                            close_socket(&mut socket, CloseCode::Policy, "rate limit exceeded").await;
                            break;
                        }
                        if socket.send(Message::Pong(bytes)).await.is_err() {
                            break;
                        }
                    }
                    Message::Pong(_) => {}
                    Message::Frame(_) => {}
                }
            }
            command = command_rx.recv() => {
                let Some(command) = command else {
                    break;
                };
                match command {
                    ConnectionCommand::Approve => {
                        let AuthState::AwaitingPairing { host: host_value, user_id: user_value } = &auth_state else {
                            continue;
                        };
                        let host_value = host_value.clone();
                        let user_value = *user_value;
                        let mut token = Zeroizing::new([0u8; 32]);
                        if getrandom::fill(&mut *token).is_err()
                            || handle.store.add_pairing(&token[..], &host_value, user_value).is_err()
                        {
                            let _ = send_json(&mut socket, json!({"t":"error","code":"denied"})).await;
                            close_socket(&mut socket, CloseCode::Error, "pairing failed").await;
                            break;
                        }
                        let token_string = Zeroizing::new(URL_SAFE_NO_PAD.encode(*token));
                        let token_hash = Some(Store::pairing_hash(&token[..]));
                        auth_state = AuthState::Ready;
                        auth_deadline = None;
                        drop(unauth_permit.take());
                        update_connection(&handle, conn, |entry| {
                            entry.ready = true;
                            entry.pairing_pending = false;
                            entry.token_hash = token_hash;
                        });
                        let _ = send_json(&mut socket, json!({
                            "t": "paired",
                            "token": &*token_string,
                            "companionKey": handle.companion_key,
                        })).await;
                        let _ = send_json(&mut socket, json!({"t":"ready","userId":user_value.to_string(),"companion":config.companion_version})).await;
                        let _ = event_tx.send(BridgeEvent::Ready {
                            conn,
                            user_id: user_value,
                            host: host_value,
                        });
                    }
                    ConnectionCommand::Deny => {
                        if !matches!(auth_state, AuthState::AwaitingPairing { .. }) {
                            continue;
                        }
                        let _ = send_json(&mut socket, json!({"t":"error","code":"denied"})).await;
                        close_socket(&mut socket, CloseCode::Policy, "pairing denied").await;
                        break;
                    }
                    ConnectionCommand::Frame(frame) if matches!(auth_state, AuthState::Ready) => {
                        if send_json(&mut socket, frame_value(&frame)).await.is_err() {
                            break;
                        }
                    }
                    ConnectionCommand::Revoke => {
                        close_socket(&mut socket, CloseCode::Policy, "pairing revoked").await;
                        break;
                    }
                    ConnectionCommand::Frame(_) => {}
                }
            }
        }
    }
    lock_connections(&handle.connections).remove(&conn);
    let _ = event_tx.send(BridgeEvent::Disconnected { conn, user_id });
}

async fn begin_pairing(
    handle: &BridgeHandle,
    conn: ConnectionId,
    host: String,
    user_id: UserId,
    socket: &mut WebSocketStream<TcpStream>,
    events: &mpsc::UnboundedSender<BridgeEvent>,
) {
    let code = pairing_code();
    update_connection(handle, conn, |entry| {
        entry.user_id = Some(user_id);
        entry.pairing_pending = true;
    });
    let _ = send_json(socket, json!({"t":"pairing","code":code})).await;
    let _ = events.send(BridgeEvent::PairingRequested {
        conn,
        host,
        user_id,
        code,
    });
}

async fn dispatch_plugin_frame(
    frame_type: &str,
    value: &Value,
    conn: ConnectionId,
    socket: &mut WebSocketStream<TcpStream>,
    events: &mpsc::UnboundedSender<BridgeEvent>,
    bad_frames: &mut usize,
) -> bool {
    let event = match frame_type {
        "dm" => parse_dm(value).map(|info| BridgeEvent::Dm { conn, info }),
        "channel" => {
            parse_channel_context(value).map(|info| BridgeEvent::ChannelContext { conn, info })
        }
        "messages" => parse_messages(value).map(|(channel, messages, before, exhausted)| {
            BridgeEvent::Messages {
                conn,
                channel,
                messages,
                before,
                exhausted,
            }
        }),
        "deleted" => {
            parse_deleted(value).map(|(channel, ids)| BridgeEvent::Deleted { conn, channel, ids })
        }
        "open" => parse_channel(value).map(|channel| BridgeEvent::Open { conn, channel }),
        "sent" => parse_sent(value).map(|(nonce, message_id)| BridgeEvent::Sent {
            conn,
            nonce,
            message_id,
        }),
        "sendFailed" => parse_send_failed(value).map(|(nonce, error)| BridgeEvent::SendFailed {
            conn,
            nonce,
            error,
        }),
        _ => return true,
    };
    let Some(event) = event else {
        *bad_frames += 1;
        let _ = send_json(socket, json!({"t":"error","code":"bad-frame"})).await;
        return false;
    };
    let _ = events.send(event);
    true
}

struct Hello {
    host: String,
    user_id: UserId,
    client_nonce: Vec<u8>,
}

fn parse_hello(value: &Value) -> Option<Hello> {
    if value.get("v").and_then(Value::as_u64) != Some(BRIDGE_VERSION) {
        return None;
    }
    let host = value.get("host")?.as_str()?;
    if !matches!(
        host,
        "vencord" | "vesktop" | "replugged" | "betterdiscord" | "dorion"
    ) {
        return None;
    }
    value.get("plugin")?.as_str()?;
    let user_id = parse_snowflake(value.get("userId")?)?;
    let nonce_str = value.get("clientNonce")?.as_str()?;
    let client_nonce = URL_SAFE_NO_PAD.decode(nonce_str).ok()?;
    if !(16..=64).contains(&client_nonce.len()) {
        return None;
    }
    Some(Hello {
        host: host.to_owned(),
        user_id,
        client_nonce,
    })
}

fn parse_auth(value: &Value) -> Option<Option<String>> {
    match value.get("token")? {
        Value::Null => Some(None),
        Value::String(token) => Some(Some(token.clone())),
        _ => None,
    }
}

fn parse_dm(value: &Value) -> Option<DmInfo> {
    let channel_id = parse_snowflake(value.get("channelId")?)?;
    let peer = value.get("peer")?;
    let me = value.get("me")?;
    Some(DmInfo {
        channel_id,
        peer: UserInfo {
            id: parse_snowflake(peer.get("id")?)?,
            username: peer.get("username")?.as_str()?.to_owned(),
            global_name: peer
                .get("globalName")
                .and_then(Value::as_str)
                .map(str::to_owned),
            avatar_url: peer
                .get("avatarUrl")
                .and_then(Value::as_str)
                .map(str::to_owned),
        },
        me: UserInfo {
            id: parse_snowflake(me.get("id")?)?,
            username: me.get("username")?.as_str()?.to_owned(),
            global_name: me
                .get("globalName")
                .and_then(Value::as_str)
                .map(str::to_owned),
            avatar_url: me
                .get("avatarUrl")
                .and_then(Value::as_str)
                .map(str::to_owned),
        },
    })
}

fn parse_channel_context(value: &Value) -> Option<ChannelContext> {
    let channel_id = parse_snowflake(value.get("channelId")?)?;
    let kind = value.get("kind")?.as_str()?.to_owned();
    if !matches!(kind.as_str(), "dm" | "group_dm" | "guild_text" | "thread") {
        return None;
    }
    let guild_id = value.get("guildId").and_then(parse_snowflake);
    let owner_id = value.get("ownerId").and_then(parse_snowflake);
    let parent_id = value.get("parentId").and_then(parse_snowflake);
    let is_admin = value
        .get("isAdmin")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let is_server_owner = value
        .get("isServerOwner")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let is_role_restricted = value
        .get("isRoleRestricted")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let rate_limit_per_user = value
        .get("rateLimitPerUser")
        .and_then(Value::as_u64)
        .unwrap_or(0)
        .min(21_600) as u32;
    Some(ChannelContext {
        channel_id,
        kind,
        guild_id,
        owner_id,
        parent_id,
        is_admin,
        is_server_owner,
        is_role_restricted,
        rate_limit_per_user,
    })
}

fn parse_messages(value: &Value) -> Option<(ChannelId, Vec<WireMessage>, Option<MessageId>, bool)> {
    let channel = parse_snowflake(value.get("channelId")?)?;
    let messages = value.get("messages")?.as_array()?;
    let parsed = messages
        .iter()
        .map(parse_message)
        .collect::<Option<Vec<_>>>()?;
    let before = match value.get("before")? {
        Value::Null => None,
        value => Some(parse_snowflake(value)?),
    };
    let exhausted = value.get("exhausted")?.as_bool()?;
    Some((channel, parsed, before, exhausted))
}

fn parse_message(value: &Value) -> Option<WireMessage> {
    let edited_at = match value.get("editedAt")? {
        Value::Null => None,
        Value::String(timestamp) => Some(
            time::OffsetDateTime::parse(timestamp, &time::format_description::well_known::Rfc3339)
                .ok()?
                .unix_timestamp(),
        ),
        _ => return None,
    };
    let attachments = value
        .get("attachments")?
        .as_array()?
        .iter()
        .map(|attachment| {
            Some(AttachmentInfo {
                id: attachment.get("id")?.as_str()?.to_owned(),
                filename: attachment.get("filename")?.as_str()?.to_owned(),
                size: attachment.get("size")?.as_u64()?,
                url: attachment.get("url")?.as_str()?.to_owned(),
            })
        })
        .collect::<Option<Vec<_>>>()?;
    Some(WireMessage {
        id: parse_snowflake(value.get("id")?)?,
        author_id: parse_snowflake(value.get("authorId")?)?,
        content: value.get("content")?.as_str()?.to_owned(),
        edited_at,
        attachments,
    })
}

fn parse_deleted(value: &Value) -> Option<(ChannelId, Vec<MessageId>)> {
    let channel = parse_snowflake(value.get("channelId")?)?;
    let ids = value
        .get("ids")?
        .as_array()?
        .iter()
        .map(parse_snowflake)
        .collect::<Option<Vec<_>>>()?;
    Some((channel, ids))
}

fn parse_channel(value: &Value) -> Option<ChannelId> {
    parse_snowflake(value.get("channelId")?)
}

fn parse_sent(value: &Value) -> Option<(String, MessageId)> {
    Some((
        value.get("nonce")?.as_str()?.to_owned(),
        parse_snowflake(value.get("messageId")?)?,
    ))
}

fn parse_send_failed(value: &Value) -> Option<(String, String)> {
    Some((
        value.get("nonce")?.as_str()?.to_owned(),
        value.get("error")?.as_str()?.to_owned(),
    ))
}

fn parse_snowflake(value: &Value) -> Option<u64> {
    value.as_str()?.parse().ok()
}

fn validate_frame(frame: &CompanionFrame) -> Result<(), BridgeError> {
    let content = match frame {
        CompanionFrame::Send { content, .. } | CompanionFrame::Edit { content, .. } => content,
        CompanionFrame::Delete { .. }
        | CompanionFrame::NeedHistory { .. }
        | CompanionFrame::Status { .. } => return Ok(()),
    };
    // Enforce exact spec/PROTOCOL-v4.md or spec/PROTOCOL.md framing so no plaintext or oversized content crosses the bridge.
    if content.encode_utf16().count() > protocol::MAX_CONTENT_UTF16 || content.contains('\r') {
        return Err(BridgeError::NotPrivate);
    }
    // Protocol v4 carriers (`dhc4:`, `dhc4a:`, `dhc4f:`): strictly single-line canonical frames with no banner.
    if duhcord_crypto_v4::is_v4_carrier(content) {
        if content.contains('\n') || content.trim() != content {
            return Err(BridgeError::NotPrivate);
        }
        return duhcord_crypto_v4::decode_carrier(content, None)
            .map(|_| ())
            .ok_or(BridgeError::NotPrivate);
    }
    let expected_with_notice = format!("{}\n{}", protocol::NOTICE, protocol::PREFIX);
    let body = if let Some(rest) = content.strip_prefix(&expected_with_notice) {
        rest
    } else if let Some(rest) = content.strip_prefix(protocol::PREFIX) {
        rest
    } else {
        return Err(BridgeError::NotPrivate);
    };
    if body.contains('\n') {
        return Err(BridgeError::NotPrivate);
    }
    match protocol::kind(content) {
        Kind::Handshake(_) | Kind::Encrypted(_) => Ok(()),
        // The companion never produces another version's frames or plain text.
        Kind::NewerHandshake { .. } | Kind::Plain => Err(BridgeError::NotPrivate),
    }
}

fn clone_frame(frame: &CompanionFrame) -> CompanionFrame {
    match frame {
        CompanionFrame::Send {
            nonce,
            channel_id,
            content,
        } => CompanionFrame::Send {
            nonce: nonce.clone(),
            channel_id: *channel_id,
            content: content.clone(),
        },
        CompanionFrame::Edit {
            nonce,
            channel_id,
            message_id,
            content,
        } => CompanionFrame::Edit {
            nonce: nonce.clone(),
            channel_id: *channel_id,
            message_id: *message_id,
            content: content.clone(),
        },
        CompanionFrame::Delete {
            nonce,
            channel_id,
            message_id,
        } => CompanionFrame::Delete {
            nonce: nonce.clone(),
            channel_id: *channel_id,
            message_id: *message_id,
        },
        CompanionFrame::NeedHistory { channel_id, before } => CompanionFrame::NeedHistory {
            channel_id: *channel_id,
            before: *before,
        },
        CompanionFrame::Status {
            channel_id,
            state,
            verified,
            new_key,
            peer_class,
        } => CompanionFrame::Status {
            channel_id: *channel_id,
            state: state.clone(),
            verified: *verified,
            new_key: *new_key,
            peer_class: peer_class.clone(),
        },
    }
}

fn frame_value(frame: &CompanionFrame) -> Value {
    match frame {
        CompanionFrame::Send {
            nonce,
            channel_id,
            content,
        } => json!({"t":"send","nonce":nonce,"channelId":channel_id.to_string(),"content":content}),
        CompanionFrame::Edit {
            nonce,
            channel_id,
            message_id,
            content,
        } => {
            json!({"t":"edit","nonce":nonce,"channelId":channel_id.to_string(),"messageId":message_id.to_string(),"content":content})
        }
        CompanionFrame::Delete {
            nonce,
            channel_id,
            message_id,
        } => {
            json!({"t":"delete","nonce":nonce,"channelId":channel_id.to_string(),"messageId":message_id.to_string()})
        }
        CompanionFrame::NeedHistory { channel_id, before } => {
            json!({"t":"needHistory","channelId":channel_id.to_string(),"before":before.map(|id| id.to_string())})
        }
        CompanionFrame::Status {
            channel_id,
            state,
            verified,
            new_key,
            peer_class,
        } => {
            json!({"t":"status","channelId":channel_id.to_string(),"state":state,"verified":verified,"newKey":new_key,"peerClass":peer_class})
        }
    }
}

async fn send_json(socket: &mut WebSocketStream<TcpStream>, value: Value) -> Result<(), ()> {
    socket
        .send(Message::Text(value.to_string().into()))
        .await
        .map_err(|_| ())
}

async fn close_socket(socket: &mut WebSocketStream<TcpStream>, code: CloseCode, reason: &str) {
    let frame = CloseFrame {
        code,
        reason: reason.to_owned().into(),
    };
    let _ = socket.send(Message::Close(Some(frame))).await;
}

fn decode_token(token: &str) -> Option<Zeroizing<Vec<u8>>> {
    let token = Zeroizing::new(URL_SAFE_NO_PAD.decode(token).ok()?);
    (token.len() == 32).then_some(token)
}

fn pairing_code() -> String {
    let mut random = [0u8; 4];
    getrandom::fill(&mut random).expect("OS random number generator available for pairing");
    format!("{:06}", u32::from_be_bytes(random) % 1_000_000)
}

fn update_connection(
    handle: &BridgeHandle,
    conn: ConnectionId,
    update: impl FnOnce(&mut Connection),
) {
    if let Some(connection) = lock_connections(&handle.connections).get_mut(&conn) {
        update(connection);
    }
}

fn lock_connections(
    connections: &Mutex<HashMap<ConnectionId, Connection>>,
) -> std::sync::MutexGuard<'_, HashMap<ConnectionId, Connection>> {
    connections
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner)
}

struct ConnectionPermit(Arc<AtomicUsize>);

impl Drop for ConnectionPermit {
    fn drop(&mut self) {
        self.0.fetch_sub(1, Ordering::AcqRel);
    }
}

#[cfg(test)]
mod tests;
