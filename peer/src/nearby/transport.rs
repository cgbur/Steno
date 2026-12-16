//! A one-use private-IPv4 invitation. No DNS, public endpoints, command
//! execution, automatic discovery, HTTP upgrades or browser entry points.
use crate::{Device, PublicKey};
use anyhow::{ensure, Result};
use data_encoding::BASE64URL_NOPAD;
use snow::{Builder, TransportState};
use std::{
    io::{ErrorKind, Read, Write},
    net::{Ipv4Addr, SocketAddrV4, TcpListener, TcpStream},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use zeroize::Zeroizing;

const PREFIX: &str = "steno1-";
const TTL: u64 = 300;
const TIMEOUT: Duration = Duration::from_secs(4);
const MAX: usize = 32 * 1024;
const PATTERN: &str = "Noise_XXpsk0_25519_ChaChaPoly_BLAKE2s";

fn allowed(ip: Ipv4Addr) -> bool {
    ip == Ipv4Addr::LOCALHOST || ip.is_private()
}
fn now() -> Result<u64> {
    Ok(SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs())
}

pub(super) struct Ticket {
    endpoint: SocketAddrV4,
    secret: Zeroizing<[u8; 32]>,
    expires: u64,
    deadline: Instant,
}

impl Ticket {
    pub fn create(ip: Ipv4Addr) -> Result<(TcpListener, Self)> {
        ensure!(allowed(ip));
        let listener = TcpListener::bind((ip, 0))?;
        listener.set_nonblocking(true)?;
        let endpoint = SocketAddrV4::new(ip, listener.local_addr()?.port());
        ensure!(endpoint.port() >= 1024);
        Ok((
            listener,
            Self {
                endpoint,
                secret: Device::new_key()?,
                expires: now()? + TTL,
                deadline: Instant::now() + Duration::from_secs(TTL),
            },
        ))
    }
    fn header(&self) -> [u8; 14] {
        let mut bytes = [0; 14];
        bytes[..4].copy_from_slice(&self.endpoint.ip().octets());
        bytes[4..6].copy_from_slice(&self.endpoint.port().to_be_bytes());
        bytes[6..].copy_from_slice(&self.expires.to_be_bytes());
        bytes
    }
    pub fn encode(&self) -> String {
        let mut raw = Zeroizing::new([0u8; 46]);
        raw[..14].copy_from_slice(&self.header());
        raw[14..].copy_from_slice(&*self.secret);
        format!("{PREFIX}{}", BASE64URL_NOPAD.encode(&*raw))
    }
    pub fn parse(input: &str) -> Result<Self> {
        let body = input
            .trim()
            .strip_prefix(PREFIX)
            .ok_or_else(|| anyhow::anyhow!("invalid invitation"))?;
        ensure!(body.len() == 62);
        let raw = Zeroizing::new(BASE64URL_NOPAD.decode(body.as_bytes())?);
        ensure!(raw.len() == 46);
        let ip = Ipv4Addr::new(raw[0], raw[1], raw[2], raw[3]);
        let port = u16::from_be_bytes(raw[4..6].try_into()?);
        let expires = u64::from_be_bytes(raw[6..14].try_into()?);
        let remaining = expires.saturating_sub(now()?);
        ensure!(allowed(ip) && port >= 1024 && (1..=TTL).contains(&remaining));
        Ok(Self {
            endpoint: SocketAddrV4::new(ip, port),
            secret: Zeroizing::new(raw[14..].try_into()?),
            expires,
            deadline: Instant::now() + Duration::from_secs(remaining),
        })
    }
    pub fn address(&self) -> String {
        self.endpoint.to_string()
    }
    pub fn valid(&self) -> bool {
        self.deadline > Instant::now() && now().is_ok_and(|t| t < self.expires)
    }

    pub fn connect(&self, incoming: Option<TcpStream>) -> Result<Channel> {
        ensure!(self.valid());
        let host = incoming.is_some();
        let mut socket = if let Some(s) = incoming {
            let addr = s.peer_addr()?;
            let std::net::IpAddr::V4(ip) = addr.ip() else {
                anyhow::bail!("IPv4 only")
            };
            ensure!(allowed(ip) && s.local_addr()? == self.endpoint.into());
            s
        } else {
            TcpStream::connect_timeout(&self.endpoint.into(), TIMEOUT)?
        };
        socket.set_nonblocking(false)?;
        socket.set_write_timeout(Some(TIMEOUT))?;
        socket.set_nodelay(true)?;
        let device = Device::initialize(
            rusqlite::Connection::open_in_memory()?,
            self.endpoint.into(),
            true,
        )?;
        let private = Zeroizing::new(device.db.query_row(
            "SELECT private FROM identity",
            [],
            |r| r.get::<_, [u8; 32]>(0),
        )?);
        let domain = [b"steno/nearby/v1/".as_slice(), self.header().as_slice()].concat();
        let b = Builder::new(PATTERN.parse()?)
            .prologue(&domain)?
            .psk(0, &self.secret)?
            .local_private_key(&*private)?;
        let mut hs = if host {
            b.build_responder()?
        } else {
            b.build_initiator()?
        };
        let mut buffer = [0u8; 256];
        let deadline = Instant::now() + TIMEOUT;
        for sending in [!host, host, !host] {
            if sending {
                let n = hs.write_message(&[], &mut buffer)?;
                write(&mut socket, &buffer[..n])?;
            } else {
                let bytes = read(&mut socket, deadline, 256)?;
                ensure!(hs.read_message(&bytes, &mut buffer)? == 0);
            }
        }
        ensure!(hs.is_handshake_finished() && self.valid());
        let remote: PublicKey = hs
            .get_remote_static()
            .ok_or_else(|| anyhow::anyhow!("missing peer"))?
            .try_into()?;
        let code = hs.get_handshake_hash()[..8]
            .as_chunks::<2>()
            .0
            .iter()
            .map(|b| format!("{:02X}{:02X}", b[0], b[1]))
            .collect::<Vec<_>>()
            .join(" ");
        Ok(Channel {
            socket,
            state: hs.into_transport_mode()?,
            device,
            remote,
            code,
            deadline: self.deadline,
            expires: self.expires,
        })
    }
}

fn write(s: &mut TcpStream, bytes: &[u8]) -> Result<()> {
    ensure!(!bytes.is_empty() && bytes.len() <= MAX);
    s.write_all(&(bytes.len() as u16).to_be_bytes())?;
    s.write_all(bytes)?;
    Ok(())
}
fn read(s: &mut TcpStream, deadline: Instant, max: usize) -> Result<Vec<u8>> {
    let mut fill = |mut rest: &mut [u8]| -> Result<()> {
        while !rest.is_empty() {
            let timeout = deadline.saturating_duration_since(Instant::now());
            ensure!(!timeout.is_zero());
            s.set_read_timeout(Some(timeout))?;
            let n = s.read(rest)?;
            ensure!(n > 0);
            rest = &mut rest[n..];
        }
        Ok(())
    };
    let mut length = [0; 2];
    fill(&mut length)?;
    let size = usize::from(u16::from_be_bytes(length));
    ensure!((1..=max).contains(&size));
    let mut bytes = vec![0; size];
    fill(&mut bytes)?;
    Ok(bytes)
}

pub(super) struct Channel {
    socket: TcpStream,
    state: TransportState,
    pub device: Device,
    pub remote: PublicKey,
    pub code: String,
    deadline: Instant,
    expires: u64,
}
impl Channel {
    pub fn valid(&self) -> bool {
        Instant::now() < self.deadline && now().is_ok_and(|n| n < self.expires)
    }
    pub fn send(&mut self, data: &[u8]) -> Result<()> {
        let mut buf = vec![0; MAX];
        let n = self.state.write_message(data, &mut buf)?;
        write(&mut self.socket, &buf[..n])
    }
    pub fn receive(&mut self) -> Result<Option<Vec<u8>>> {
        self.socket.set_nonblocking(true)?;
        let waiting = self.socket.peek(&mut [0; 1]);
        self.socket.set_nonblocking(false)?;
        match waiting {
            Err(e) if e.kind() == ErrorKind::WouldBlock => return Ok(None),
            Ok(0) => anyhow::bail!("closed"),
            n => {
                n?;
            }
        }
        let bytes = read(&mut self.socket, Instant::now() + TIMEOUT, MAX)?;
        let mut buf = vec![0; bytes.len()];
        let n = self.state.read_message(&bytes, &mut buf)?;
        buf.truncate(n);
        Ok(Some(buf))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn altered_invitation_cannot_handshake() -> Result<()> {
        for change_key in [true, false] {
            let (listener, host) = Ticket::create(Ipv4Addr::LOCALHOST)?;
            listener.set_nonblocking(false)?;
            let mut guest = Ticket::parse(&host.encode())?;
            if change_key {
                guest.secret[0] ^= 1;
            } else {
                guest.expires -= 1;
            }
            std::thread::scope(|scope| {
                let other = scope.spawn(|| guest.connect(None).is_err());
                let (incoming, _) = listener.accept().unwrap();
                assert!(host.connect(Some(incoming)).is_err());
                assert!(other.join().unwrap());
            });
        }
        Ok(())
    }

    #[test]
    fn scope_and_expiry() -> Result<()> {
        let (_listener, mut ticket) = Ticket::create(Ipv4Addr::LOCALHOST)?;
        assert_eq!(Ticket::parse(&ticket.encode())?.address(), ticket.address());
        for invalid in ["", "steno1-abc", "https://example.org", &"x".repeat(10000)] {
            assert!(Ticket::parse(invalid).is_err())
        }
        let original = ticket.endpoint;
        for ip in [
            "0.0.0.0",
            "127.0.0.2",
            "192.0.2.20",
            "169.254.169.254",
            "224.0.0.1",
        ] {
            let ip = ip.parse()?;
            assert!(Ticket::create(ip).is_err());
            ticket.endpoint = SocketAddrV4::new(ip, original.port());
            assert!(Ticket::parse(&ticket.encode()).is_err());
        }
        ticket.endpoint = original;
        ticket.expires = now()? - 1;
        assert!(!ticket.valid() && Ticket::parse(&ticket.encode()).is_err());
        ticket.expires = now()? + 3600;
        assert!(Ticket::parse(&ticket.encode()).is_err());
        ticket.deadline = Instant::now();
        assert!(!ticket.valid());
        Ok(())
    }
}
