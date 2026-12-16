pub mod gateway;
pub mod mailbox;
pub mod telemetry;
use std::{
    net::{SocketAddr, TcpStream},
    time::Duration,
};
use steno_protocol::Status;
use telemetry::{Outcome, Telemetry, METRICS};
use tungstenite::{protocol::WebSocketConfig, Message};

pub const ADDRESS: SocketAddr =
    SocketAddr::new(std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST), 47321);
const TIMEOUT: Duration = Duration::from_secs(2);

fn limit(stream: &TcpStream) -> std::io::Result<()> {
    stream.set_read_timeout(Some(TIMEOUT))?;
    stream.set_write_timeout(Some(TIMEOUT))
}
fn config() -> WebSocketConfig {
    WebSocketConfig::default()
        .max_message_size(Some(32))
        .max_frame_size(Some(32))
}
pub fn serve(stream: TcpStream) -> Option<()> {
    serve_with(stream, &METRICS)
}

fn serve_with(stream: TcpStream, metrics: &Telemetry) -> Option<()> {
    let mut operation = metrics.begin(Outcome::ProbeFailure);
    limit(&stream).ok()?;
    let mut ws = tungstenite::accept_with_config(stream, Some(config())).ok()?;
    match ws.read().ok()? {
        Message::Text(s) if Status::parse(&s) == Some(Status::Probe) => {
            ws.send(Message::text(Status::Ready.wire())).ok()?;
            operation.outcome = Outcome::ProbeOk;
            Some(())
        }
        _ => {
            operation.outcome = Outcome::ProbeRejected;
            None
        }
    }
}

pub fn probe() -> bool {
    check(ADDRESS) == Some(Status::Ready)
}
fn check(addr: SocketAddr) -> Option<Status> {
    let stream = TcpStream::connect_timeout(&addr, TIMEOUT).ok()?;
    limit(&stream).ok()?;
    let (mut ws, _) =
        tungstenite::client::client_with_config(format!("ws://{addr}/"), stream, Some(config()))
            .ok()?;
    ws.send(Message::text(Status::Probe.wire())).ok()?;
    match ws.read().ok()? {
        Message::Text(s) => Status::parse(&s),
        _ => None,
    }
}

#[test]
fn round_trip() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let server = std::thread::spawn(move || serve(listener.accept().unwrap().0));
    assert_eq!(check(addr), Some(Status::Ready));
    assert_eq!(server.join().unwrap(), Some(()));
}

/// Accept two loopback test clients in initiator, responder order.
/// Routes are untrusted labels. Only use with synthetic identities.
pub fn accept_pair(
    listener: &std::net::TcpListener,
) -> Result<[tungstenite::WebSocket<TcpStream>; 2], Box<dyn std::error::Error + Send + Sync>> {
    if !listener.local_addr()?.ip().is_loopback() {
        return Err("local relay requires loopback".into());
    }
    let accept = || -> Result<_, Box<dyn std::error::Error + Send + Sync>> {
        // A nonblocking listener lets native previews abandon the rendezvous
        // if either client fails before starting its WebSocket upgrade.
        let start = std::time::Instant::now();
        let stream = loop {
            match listener.accept() {
                Ok((stream, _)) => break stream,
                Err(e)
                    if e.kind() == std::io::ErrorKind::WouldBlock && start.elapsed() < TIMEOUT =>
                {
                    std::thread::sleep(Duration::from_millis(5));
                }
                Err(e) => return Err(e.into()),
            }
        };
        stream.set_nonblocking(false)?;
        limit(&stream)?;
        let mut role = None;
        let ws = tungstenite::accept_hdr_with_config(
            stream,
            |req: &tungstenite::handshake::server::Request, response| {
                role = match req.uri().path() {
                    "/pair/init" => Some(true),
                    "/pair/reply" => Some(false),
                    _ => None,
                };
                Ok(response)
            },
            Some(
                WebSocketConfig::default()
                    .max_message_size(Some(65535))
                    .max_frame_size(Some(65535)),
            ),
        )
        .map_err(|_| "WebSocket upgrade failed")?;
        Ok((ws, role.ok_or("invalid route")?))
    };
    let (mut first, a) = accept()?;
    let (mut second, b) = accept()?;
    if a == b {
        return Err("expected complementary roles".into());
    }
    if !a {
        std::mem::swap(&mut first, &mut second);
    }
    Ok([first, second])
}

/// Isolated two-socket loopback rendezvous for the peer harness. No identity
/// lookup, keys or content storage. The test hook can inspect or interrupt
/// forwarding, and only sees wire payloads. Roles are routing labels, not trust.
pub fn forward_pair(
    listener: &std::net::TcpListener,
    mut forward: impl FnMut(&mut [u8]) -> bool,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let mut operation = METRICS.begin(Outcome::PairFailure);
    let [mut first, mut second] = accept_pair(listener)?;
    loop {
        match first.read()? {
            Message::Binary(bytes) => {
                let mut bytes = bytes.to_vec();
                if !forward(&mut bytes) {
                    operation.outcome = Outcome::PairInterrupted;
                    return Ok(());
                }
                let len = bytes.len();
                second.send(Message::binary(bytes))?;
                operation.frames += 1;
                operation.bytes += len as u64;
            }
            Message::Close(_) => {
                operation.outcome = Outcome::PairClosed;
                return Ok(());
            }
            _ => return Err("binary frames only".into()),
        }
        std::mem::swap(&mut first, &mut second);
    }
}

#[test]
fn status_telemetry_excludes_client_data() {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    let metrics = Telemetry::default();
    std::thread::scope(|scope| {
        let server = scope.spawn(|| {
            for _ in 0..3 {
                serve_with(listener.accept().unwrap().0, &metrics);
            }
        });
        assert_eq!(check(addr), Some(Status::Ready));
        let (mut ws, _) = tungstenite::client(
            format!("ws://{addr}/sensitive-path?token=secret-token"),
            TcpStream::connect(addr).unwrap(),
        )
        .unwrap();
        ws.send(Message::text("private-message")).unwrap();
        drop(ws);
        drop(TcpStream::connect(addr).unwrap());
        server.join().unwrap();
    });
    let report = metrics.snapshot();
    let counts = &report["counts"];
    assert_eq!(counts["probes_ok"], 1);
    assert_eq!(counts["probes_rejected"], 1);
    assert_eq!(counts["probe_failures"], 1);
    assert_eq!(counts["active"], 0);
    assert!(counts
        .as_object()
        .unwrap()
        .values()
        .all(serde_json::Value::is_u64));
    for forbidden in [
        "sensitive-path",
        "secret-token",
        "private-message",
        "127.0.0.1",
    ] {
        assert!(!report.to_string().contains(forbidden));
    }
}
