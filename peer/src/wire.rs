use super::*;
use std::{net::TcpStream, time::Duration};
use tungstenite::{protocol::WebSocketConfig, Message, WebSocket};

const MAX: usize = 65535;

#[derive(Serialize, Deserialize)]
enum Packet {
    Updates(Vec<Entry>),
    Committed(Vec<(i64, i64)>),
}

struct Link {
    ws: WebSocket<TcpStream>,
    state: snow::TransportState,
}

fn read(ws: &mut WebSocket<TcpStream>) -> Result<Vec<u8>> {
    match ws.read()? {
        Message::Binary(bytes) => Ok(bytes.to_vec()),
        _ => anyhow::bail!("expected a binary frame"),
    }
}

impl Link {
    fn send(&mut self, packet: Packet) -> Result<()> {
        let plain = serde_json::to_vec(&packet)?;
        ensure!(plain.len() <= MAX - 16);
        let mut out = vec![0; MAX];
        let n = self.state.write_message(&plain, &mut out)?;
        out.truncate(n);
        self.ws.send(Message::binary(out))?;
        Ok(())
    }
    fn receive(&mut self) -> Result<Packet> {
        let data = read(&mut self.ws)?;
        let mut out = vec![0; MAX];
        let n = self.state.read_message(&data, &mut out)?;
        Ok(serde_json::from_slice(&out[..n])?)
    }
}

impl Device {
    fn handshake(&self, mut ws: WebSocket<TcpStream>, initiator: bool) -> Result<Link> {
        let private =
            Zeroizing::new(self.db.query_row("SELECT private FROM identity", [], |r| {
                r.get::<_, [u8; 32]>(0)
            })?);
        let peer = self.peer()?;
        let scope = format!("steno/local-pair/v1/{}", self.endpoint);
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
                ws.send(Message::binary(buf[..n].to_vec()))?;
            } else {
                let bytes = read(&mut ws)?;
                ensure!(bytes.len() <= buf.len());
                ensure!(handshake.read_message(&bytes, &mut buf)? == 0);
            }
        }
        ensure!(
            handshake.is_handshake_finished()
                && handshake.get_remote_static() == Some(peer.as_slice())
        );
        Ok(Link {
            ws,
            state: handshake.into_transport_mode()?,
        })
    }

    /// Perform one bounded bidirectional exchange with fresh session keys.
    /// A lost response leaves the same revision queued on the sender.
    pub fn sync(&mut self, initiator: bool) -> Result<()> {
        let timeout = Duration::from_secs(4);
        let stream = TcpStream::connect_timeout(&self.endpoint, timeout)?;
        stream.set_read_timeout(Some(timeout))?;
        stream.set_write_timeout(Some(timeout))?;
        let config = WebSocketConfig::default()
            .max_message_size(Some(MAX))
            .max_frame_size(Some(MAX));
        let (ws, _) = tungstenite::client::client_with_config(
            format!(
                "ws://{}/pair/{}",
                self.endpoint,
                if initiator { "init" } else { "reply" }
            ),
            stream,
            Some(config),
        )?;
        let mut link = self.handshake(ws, initiator)?;
        let outgoing: Vec<_> = self.rows(true)?.into_iter().map(|(_, e)| e).collect();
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
        let tx = self.db.transaction()?;
        for (number, revision) in receipt {
            tx.execute(
                "UPDATE entries SET pending=0 WHERE author=? AND number=? AND revision=?",
                params![self.public, number, revision],
            )?;
        }
        tx.commit()?;
        let _ = link.ws.close(None);
        Ok(())
    }
}

fn ids(rows: &[Entry]) -> Vec<(i64, i64)> {
    rows.iter().map(|r| (r.number, r.revision)).collect()
}
