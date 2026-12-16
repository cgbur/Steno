//! A bounded two-client fixture for the Mac preview. The fixture supplies
//! socket identities. No accounts or personal history participate.
use super::{Device, PairSession, PublicKey, Route};
use anyhow::{ensure, Result};
use sha2::{Digest, Sha256};
use std::{
    net::{TcpListener, TcpStream},
    thread,
};
use steno_relay::gateway::{self, Authorizer, Member, Pair, Principal, RouteStore};
use tungstenite::{Message, WebSocket};

const NAMES: [&str; 2] = ["maya", "leo"];
const SOCKETS: [&str; 2] = ["first", "second"];
const ROOM: &str = "local-preview";

/// A comparison aid for these two synthetic devices. Full keys are separately
/// supplied by the fixture. This does not authenticate an external account.
pub fn comparison(own: PublicKey, other: PublicKey, first: bool) -> String {
    let (a, b) = if first { (own, other) } else { (other, own) };
    let digest = Sha256::new()
        .chain_update(b"steno/local-preview/v1")
        .chain_update(a)
        .chain_update(b)
        .finalize();
    digest[..6]
        .as_chunks::<2>()
        .0
        .iter()
        .map(|pair| format!("{:02X}{:02X}", pair[0], pair[1]))
        .collect::<Vec<_>>()
        .join(" ")
}

struct Directory;
impl Authorizer for Directory {
    fn authorize(
        &self,
        connection: &str,
        _: usize,
        _: u64,
    ) -> std::result::Result<Principal, gateway::Error> {
        let i = SOCKETS
            .iter()
            .position(|c| *c == connection)
            .ok_or(gateway::Error::Denied)?;
        Ok(Principal {
            device: NAMES[i].into(),
            generation: 1,
            expires_at: u64::MAX,
        })
    }
}
impl RouteStore for Directory {
    fn current_pair(&self, room: &str) -> std::result::Result<Pair, gateway::Error> {
        if room != ROOM {
            return Err(gateway::Error::Denied);
        }
        Ok(Pair {
            room: ROOM.into(),
            epoch: 1,
            members: [0, 1].map(|i| Member {
                device: NAMES[i].into(),
                approved: true,
                joined: true,
                connection: SOCKETS[i].into(),
                generation: 1,
                expires_at: u64::MAX,
            }),
        })
    }
}

struct Relay([WebSocket<TcpStream>; 2]);
impl Relay {
    fn forward(&mut self, source: usize) -> Result<()> {
        let Message::Text(input) = self.0[source].read()? else {
            anyhow::bail!("text required")
        };
        let delivery = gateway::route(&Directory, &Directory, SOCKETS[source], 0, &input)
            .map_err(|_| anyhow::anyhow!("route refused"))?;
        ensure!(delivery.connection == SOCKETS[1 - source]);
        self.0[1 - source].send(Message::text(delivery.body))?;
        Ok(())
    }
}

/// The owner must drop both channels on a failed transfer. Receipts clear only
/// committed revisions. Reopening creates new Noise and WebSocket state.
pub struct LocalPair<'a> {
    peers: [PairSession<'a>; 2],
    relay: Relay,
}

impl<'a> LocalPair<'a> {
    pub fn connect(listener: &TcpListener, devices: &'a mut [Device; 2]) -> Result<Self> {
        ensure!(listener.local_addr()?.ip().is_loopback());
        listener.set_nonblocking(true)?;
        let config = |i: usize| {
            Some(Route {
                room: ROOM.into(),
                epoch: 1,
                local: NAMES[i].into(),
                peer: NAMES[1 - i].into(),
            })
        };
        let [a, b] = devices;
        thread::scope(|scope| {
            let x = scope.spawn(|| a.connect(true, config(0)));
            let y = scope.spawn(|| b.connect(false, config(1)));
            let mut relay = Relay(
                steno_relay::accept_pair(listener)
                    .map_err(|_| anyhow::anyhow!("rendezvous failed"))?,
            );
            relay.forward(0)?;
            relay.forward(1)?;
            let left = x
                .join()
                .map_err(|_| anyhow::anyhow!("first device unavailable"))??;
            let right = y
                .join()
                .map_err(|_| anyhow::anyhow!("second device unavailable"))??;
            Ok(Self {
                peers: [left, right],
                relay,
            })
        })
    }

    pub fn devices(&self) -> [&Device; 2] {
        [self.peers[0].device(), self.peers[1].device()]
    }

    pub fn drain(&mut self) -> Result<()> {
        for i in 0..2 {
            while self.peers[i].flush()? {
                self.relay.forward(i)?;
                self.peers[1 - i].receive_next()?;
                self.relay.forward(1 - i)?;
                self.peers[i].receive_next()?;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn code_binds_both_devices_and_roles() {
        let a = [1; 32];
        let b = [2; 32];
        let code = comparison(a, b, true);
        assert_eq!(code, comparison(b, a, false));
        assert_ne!(code, comparison(a, b, false));
        assert_ne!(code, comparison(a, [3; 32], true));
        assert_ne!(code, comparison([3; 32], b, true));
    }
}
