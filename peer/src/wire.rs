use super::*;
use std::{net::TcpStream, time::Duration};
use steno_relay::gateway;
use tungstenite::{protocol::WebSocketConfig, Message, WebSocket};

const MAX: usize = 65535;

#[derive(Serialize, Deserialize)]
pub(super) enum Packet {
    Updates(Vec<Entry>),
    Committed(Vec<(i64, i64)>),
}

/// From a locally verified pair configuration. Routing names never replace
/// pinned device keys. A different room or membership needs a fresh store.
#[derive(Clone)]
pub struct Route {
    pub room: String,
    pub epoch: u64,
    pub local: String,
    pub peer: String,
}

type Socket = WebSocket<TcpStream>;
struct Link {
    ws: Socket,
    route: Option<Route>,
    state: snow::TransportState,
}

fn read(ws: &mut Socket, route: Option<&Route>) -> Result<Vec<u8>> {
    match (ws.read()?, route) {
        (Message::Binary(bytes), None) => Ok(bytes.to_vec()),
        (Message::Text(body), Some(r)) => gateway::decode(&body, &r.room, r.epoch, &r.peer)
            .map_err(|_| anyhow::anyhow!("unexpected delivery")),
        _ => anyhow::bail!("unexpected frame"),
    }
}

fn write(ws: &mut Socket, route: Option<&Route>, data: Vec<u8>) -> Result<()> {
    let frame = if let Some(r) = route {
        Message::text(
            gateway::encode(&r.room, r.epoch, &r.peer, &data)
                .map_err(|_| anyhow::anyhow!("invalid outbound envelope"))?,
        )
    } else {
        Message::binary(data)
    };
    ws.send(frame)?;
    Ok(())
}

impl Link {
    fn send(&mut self, packet: Packet) -> Result<()> {
        let plain = serde_json::to_vec(&packet)?;
        ensure!(plain.len() <= MAX - 16);
        let mut out = vec![0; MAX];
        let n = self.state.write_message(&plain, &mut out)?;
        out.truncate(n);
        write(&mut self.ws, self.route.as_ref(), out)?;
        Ok(())
    }
    fn receive(&mut self) -> Result<Packet> {
        let data = read(&mut self.ws, self.route.as_ref())?;
        let mut out = vec![0; MAX];
        let n = self.state.read_message(&data, &mut out)?;
        Ok(serde_json::from_slice(&out[..n])?)
    }
}

impl Device {
    fn handshake(&self, mut ws: Socket, initiator: bool, route: Option<Route>) -> Result<Link> {
        let private =
            Zeroizing::new(self.db.query_row("SELECT private FROM identity", [], |r| {
                r.get::<_, [u8; 32]>(0)
            })?);
        let peer = self.peer()?;
        let scope = if let Some(r) = &route {
            ensure!(r.local != r.peer);
            let (a, b) = if initiator {
                (&r.local, &r.peer)
            } else {
                (&r.peer, &r.local)
            };
            serde_json::to_string(&(
                "steno/routed-pair/v1",
                self.endpoint,
                &r.room,
                r.epoch,
                a,
                b,
            ))?
        } else {
            format!("steno/local-pair/v1/{}", self.endpoint)
        };
        let builder = Builder::new(SUITE.parse()?)
            .prologue(scope.as_bytes())?
            .local_private_key(&*private)?
            .remote_public_key(&peer)?;
        let mut handshake = if initiator {
            builder.build_initiator()?
        } else {
            builder.build_responder()?
        };
        let mut buf = [0; 1024];
        // No application data before the complete KK exchange.
        for sending in [initiator, !initiator] {
            if sending {
                let n = handshake.write_message(&[], &mut buf)?;
                write(&mut ws, route.as_ref(), buf[..n].to_vec())?;
            } else {
                let bytes = read(&mut ws, route.as_ref())?;
                ensure!(bytes.len() <= buf.len());
                ensure!(handshake.read_message(&bytes, &mut buf)? == 0);
            }
        }
        ensure!(
            handshake.is_handshake_finished()
                && handshake.get_remote_static() == Some(peer.as_slice())
        );
        // Bind the outbox before exchanging any application data. Never let
        // a reconnect send queued history into a different membership.
        let binding = match &route {
            Some(r) => serde_json::to_string(&(&r.room, r.epoch, &r.local, &r.peer))?,
            None => "binary".to_owned(),
        };
        self.db.execute_batch(
            "CREATE TABLE IF NOT EXISTS transport (
            slot INTEGER PRIMARY KEY CHECK(slot=1), binding TEXT NOT NULL)",
        )?;
        self.db
            .execute("INSERT OR IGNORE INTO transport VALUES(1,?)", [&binding])?;
        let stored: String =
            self.db
                .query_row("SELECT binding FROM transport WHERE slot=1", [], |r| {
                    r.get(0)
                })?;
        ensure!(stored == binding, "store belongs to a different route");
        Ok(Link {
            ws,
            route,
            state: handshake.into_transport_mode()?,
        })
    }

    /// Perform one bounded bidirectional exchange with fresh session keys.
    /// A lost response leaves the same revision queued on the sender.
    pub fn sync(&mut self, initiator: bool) -> Result<()> {
        self.connect(initiator, None)?.sync()
    }

    /// One Noise handshake and WebSocket for multiple committed exchanges.
    pub fn connect(&mut self, initiator: bool, route: Option<Route>) -> Result<PairSession<'_>> {
        let timeout = Duration::from_secs(4);
        let stream = TcpStream::connect_timeout(&self.endpoint, timeout)?;
        stream.set_read_timeout(Some(timeout))?;
        stream.set_write_timeout(Some(timeout))?;
        let limit = if route.is_some() {
            gateway::MAX_FRAME
        } else {
            MAX
        };
        let config = WebSocketConfig::default()
            .max_message_size(Some(limit))
            .max_frame_size(Some(limit));
        let (ws, _) = tungstenite::client::client_with_config(
            format!(
                "ws://{}/pair/{}",
                self.endpoint,
                if initiator { "init" } else { "reply" }
            ),
            stream,
            Some(config),
        )?;
        let link = self.handshake(ws, initiator, route)?;
        Ok(PairSession {
            device: self,
            link: Some(link),
            inflight: None,
            initiator,
        })
    }

    pub(super) fn batch(&self, routed: bool) -> Result<Vec<Entry>> {
        let mut entries: Vec<_> = self.rows(true)?.into_iter().map(|(_, e)| e).collect();
        if routed {
            // JSON escapes can multiply the size of a valid 1024-byte phrase.
            // Trim before Noise advances its nonce. Remaining rows stay queued.
            while serde_json::to_vec(&Packet::Updates(entries.clone()))?.len() + 16
                > gateway::MAX_CIPHERTEXT
            {
                ensure!(entries.len() > 1, "oversized update");
                entries.pop();
            }
        }
        Ok(entries)
    }

    fn exchange(&mut self, link: &mut Link, initiator: bool) -> Result<()> {
        let outgoing = self.batch(link.route.is_some())?;
        let sent = ids(&outgoing);
        if initiator {
            link.send(Packet::Updates(outgoing.clone()))?;
        }
        let Packet::Updates(incoming) = link.receive()? else {
            anyhow::bail!("expected updates")
        };
        self.receive(&incoming)?;
        if !initiator {
            link.send(Packet::Updates(outgoing))?;
        }
        let ack = Packet::Committed(ids(&incoming));
        if initiator {
            link.send(ack)?;
        }
        let Packet::Committed(receipt) = link.receive()? else {
            anyhow::bail!("expected receipt")
        };
        ensure!(receipt == sent);
        if !initiator {
            link.send(Packet::Committed(ids(&incoming)))?;
        }
        self.commit_receipt(receipt)
    }

    pub(super) fn commit_receipt(&mut self, receipt: Vec<(i64, i64)>) -> Result<()> {
        let tx = self.db.transaction()?;
        for (number, revision) in receipt {
            tx.execute(
                "UPDATE entries SET pending=0 WHERE author=? AND number=? AND revision=?",
                params![self.public, number, revision],
            )?;
        }
        tx.commit()?;

        Ok(())
    }
}

/// A failed round discards the cryptographic state. Retry with a fresh
/// handshake. The durable outbox is acknowledged only by the pinned peer.
pub struct PairSession<'a> {
    device: &'a mut Device,
    link: Option<Link>,
    inflight: Option<Vec<(i64, i64)>>,
    initiator: bool,
}
impl PairSession<'_> {
    pub fn device(&self) -> &Device {
        self.device
    }
    pub fn sync(&mut self) -> Result<()> {
        ensure!(self.inflight.is_none(), "awaiting a receipt");
        let mut link = self
            .link
            .take()
            .ok_or_else(|| anyhow::anyhow!("disconnected"))?;
        self.device.exchange(&mut link, self.initiator)?;
        self.link = Some(link);
        Ok(())
    }

    /// Send at most one batch without waiting for the other device. Empty
    /// outboxes and a pending receipt generate no traffic.
    pub fn flush(&mut self) -> Result<bool> {
        let routed = self
            .link
            .as_ref()
            .ok_or_else(|| anyhow::anyhow!("disconnected"))?
            .route
            .is_some();
        if self.inflight.is_some() {
            return Ok(false);
        }
        let updates = self.device.batch(routed)?;
        if updates.is_empty() {
            return Ok(false);
        }
        let mut link = self.link.take().expect("connected above");
        self.inflight = Some(ids(&updates));
        link.send(Packet::Updates(updates))?;
        self.link = Some(link);
        Ok(true)
    }

    /// Read one available packet. The sender may receive the peer's speech
    /// before its own receipt. Only acknowledge after the SQL transaction.
    pub fn receive_next(&mut self) -> Result<()> {
        let mut link = self
            .link
            .take()
            .ok_or_else(|| anyhow::anyhow!("disconnected"))?;
        match link.receive()? {
            Packet::Committed(receipt) => {
                ensure!(
                    self.inflight.take().as_ref() == Some(&receipt),
                    "unexpected receipt"
                );
                self.device.commit_receipt(receipt)?;
            }
            Packet::Updates(updates) => {
                ensure!(!updates.is_empty());
                self.device.receive(&updates)?;
                link.send(Packet::Committed(ids(&updates)))?;
            }
        }
        self.link = Some(link);
        Ok(())
    }
}
impl Drop for PairSession<'_> {
    fn drop(&mut self) {
        if let Some(link) = self.link.as_mut() {
            let _ = link.ws.close(None);
        }
    }
}

pub(super) fn ids(rows: &[Entry]) -> Vec<(i64, i64)> {
    rows.iter().map(|r| (r.number, r.revision)).collect()
}
