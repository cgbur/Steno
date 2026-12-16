use std::{
    net::{SocketAddr, TcpStream},
    time::Duration,
};
use steno_protocol::Status;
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
    limit(&stream).ok()?;
    let mut ws = tungstenite::accept_with_config(stream, Some(config())).ok()?;
    match ws.read().ok()? {
        Message::Text(s) if Status::parse(&s) == Some(Status::Probe) => {
            ws.send(Message::text(Status::Ready.wire())).ok()
        }
        _ => None,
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

/// Isolated two-socket loopback rendezvous for the peer harness. No identity
/// lookup, keys or content storage. The test hook can inspect or interrupt
/// forwarding, and only sees wire payloads. Roles are routing labels, not trust.
pub fn forward_pair(
    listener: &std::net::TcpListener,
    mut forward: impl FnMut(&mut [u8]) -> bool,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    if !listener.local_addr()?.ip().is_loopback() {
        return Err("local relay requires loopback".into());
    }
    let accept = || -> Result<_, Box<dyn std::error::Error + Send + Sync>> {
        let (stream, _) = listener.accept()?;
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
    loop {
        match first.read()? {
            Message::Binary(bytes) => {
                let mut bytes = bytes.to_vec();
                if !forward(&mut bytes) {
                    return Ok(());
                }
                second.send(Message::binary(bytes))?;
            }
            Message::Close(_) => return Ok(()),
            _ => return Err("binary frames only".into()),
        }
        std::mem::swap(&mut first, &mut second);
    }
}
