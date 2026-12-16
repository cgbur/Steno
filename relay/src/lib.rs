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
