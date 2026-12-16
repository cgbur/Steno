//! A disposable, one-to-one transcript. One instance per process. Call on a
//! serial background queue. Only Host and Join open sockets. No history key.
mod transport;
use super::wire::{ids, Packet};
use anyhow::{ensure, Result};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    io::ErrorKind,
    net::{Ipv4Addr, TcpListener},
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};
use transport::{Channel, Ticket};

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase", deny_unknown_fields)]
pub enum Action {
    Host { ip: Ipv4Addr },
    Inspect { invite: String },
    Join { invite: String },
    Approve { code: String },
    Poll,
    Phrase { text: String, wall: i64 },
    Edit { id: i64, text: String },
    Redact { id: i64 },
    Leave,
}
#[derive(Serialize, Deserialize)]
enum Event {
    Approve,
    Data(Packet),
    Heartbeat,
    Leave,
}

const LIMIT: i64 = 4096;
struct Conversation {
    channel: Channel,
    approved: bool,
    remote_approved: bool,
    started: Option<i64>,
    outstanding: Option<Vec<(i64, i64)>>,
    last_received: Instant,
    last_sent: Instant,
    posted: i64,
    left: bool,
}
fn wall() -> Result<i64> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)?
        .as_millis()
        .try_into()?)
}

impl Conversation {
    fn new(channel: Channel) -> Self {
        Self {
            channel,
            approved: false,
            remote_approved: false,
            started: None,
            outstanding: None,
            last_received: Instant::now(),
            last_sent: Instant::now(),
            posted: 0,
            left: false,
        }
    }
    fn send(&mut self, e: Event) -> Result<()> {
        self.channel.send(&serde_json::to_vec(&e)?)?;
        self.last_sent = Instant::now();
        Ok(())
    }
    fn flush(&mut self) -> Result<()> {
        if self.outstanding.is_none() {
            let batch = self.channel.device.batch(true)?;
            if !batch.is_empty() {
                self.outstanding = Some(ids(&batch));
                self.send(Event::Data(Packet::Updates(batch)))?;
            }
        }
        Ok(())
    }
    fn activate(&mut self) -> Result<()> {
        if self.approved && self.remote_approved && self.started.is_none() {
            ensure!(self.channel.valid());
            // The comparison code binds the authenticated handshake transcript
            // including both freshly generated static keys. No persistent trust.
            self.channel
                .device
                .pair(self.channel.remote, self.channel.remote)?;
            self.started = Some(wall()?);
        }
        Ok(())
    }
    fn tick(&mut self) -> Result<bool> {
        let mut changed = false;
        for _ in 0..16 {
            let Some(bytes) = self.channel.receive()? else {
                break;
            };
            self.last_received = Instant::now();
            match serde_json::from_slice::<Event>(&bytes)? {
                Event::Heartbeat => continue,
                Event::Leave => {
                    self.left = true;
                    break;
                }
                Event::Approve => {
                    ensure!(!self.remote_approved && self.channel.valid());
                    self.remote_approved = true;
                    self.activate()?;
                }
                Event::Data(packet) => {
                    let start = self
                        .started
                        .ok_or_else(|| anyhow::anyhow!("not approved"))?;
                    match packet {
                        Packet::Committed(receipt) => {
                            ensure!(self.outstanding.take().as_ref() == Some(&receipt));
                            self.channel.device.commit_receipt(receipt)?;
                            self.flush()?;
                        }
                        Packet::Updates(entries) => {
                            let now = wall()?;
                            ensure!(
                                !entries.is_empty()
                                    && entries.iter().all(|e| e.speech
                                        && (1..=LIMIT).contains(&e.number)
                                        && e.wall_ms >= start - 300_000
                                        && e.wall_ms <= now + 300_000)
                            );
                            self.channel.device.receive(&entries)?;
                            self.send(Event::Data(Packet::Committed(ids(&entries))))?;
                        }
                    }
                }
            }
            changed = true;
        }
        if self.left {
            return Ok(true);
        }
        ensure!(self.last_received.elapsed() < Duration::from_secs(20));
        if self.last_sent.elapsed() > Duration::from_secs(5) {
            self.send(Event::Heartbeat)?
        }
        Ok(changed)
    }

    fn step(&mut self, action: Action) -> Result<bool> {
        ensure!(self.started.is_some() || self.channel.valid());
        match action {
            Action::Poll => return self.tick(),
            Action::Approve { code } => {
                ensure!(!self.approved && code == self.channel.code);
                self.send(Event::Approve)?;
                self.approved = true;
                self.activate()?;
            }
            other => {
                let start = self
                    .started
                    .ok_or_else(|| anyhow::anyhow!("not approved"))?;
                let db = &self.channel.device;
                match other {
                    Action::Phrase { text, wall: when } => {
                        ensure!(self.posted < LIMIT);
                        let time = wall()?;
                        ensure!(when >= 0 && when <= time + 1000);
                        db.post(
                            if when == 0 {
                                time.max(start)
                            } else {
                                when.max(start)
                            },
                            true,
                            &text,
                        )?;
                        self.posted += 1;
                    }
                    // A local row has an even handle. IDs for received rows
                    // cannot be interpreted as one's own sequence number.
                    Action::Edit { id, text } if id > 0 && id % 2 == 0 => {
                        db.revise(id / 2, Some(&text))?
                    }
                    Action::Redact { id } if id > 0 && id % 2 == 0 => db.revise(id / 2, None)?,
                    _ => anyhow::bail!("invalid request"),
                }
                self.flush()?;
            }
        }
        Ok(true)
    }

    fn phrases(&self) -> Result<Vec<Phrase>> {
        let db = &self.channel.device;
        Ok(db
            .timeline()?
            .into_iter()
            .map(|(author, e)| {
                let mine = author == db.public();
                Phrase {
                    id: e.number * 2 + i64::from(!mine),
                    mine,
                    text: e.text,
                    wall: e.wall_ms,
                }
            })
            .collect())
    }

    fn snapshot(&self) -> Result<Value> {
        let Some(start) = self.started else {
            return Ok(
                json!({"phase":"verify","code":self.channel.code,"approved":self.approved,
                "remoteApproved":self.remote_approved}),
            );
        };
        Ok(
            json!({"phase":"live","started":start,"pending":self.channel.device.has_pending()?,"rows":self.phrases()?}),
        )
    }
}

#[derive(Serialize)]
pub struct Phrase {
    pub id: i64,
    pub mine: bool,
    pub text: Option<String>,
    pub wall: i64,
}

enum State {
    Idle,
    Waiting(TcpListener, Ticket, u8),
    Connected(Box<Conversation>),
}

/// Null means unchanged. Socket, validation or protocol failures discard the
/// channel. Only the local final snapshot survives on screen until dismissed.
pub struct Nearby(State);
impl Default for Nearby {
    fn default() -> Self {
        Self(State::Idle)
    }
}
impl Nearby {
    /// Same authorized rows as the local view, only during an approved connection.
    pub fn live_phrases(&self) -> Option<(i64, Vec<Phrase>)> {
        let State::Connected(c) = &self.0 else {
            return None;
        };
        Some((c.started?, c.phrases().ok()?))
    }

    fn step(&mut self, action: Action) -> Result<Value> {
        if matches!(action, Action::Leave) {
            if let State::Connected(c) = &mut self.0 {
                let _ = c.send(Event::Leave);
            }
            self.0 = State::Idle;
            return Ok(json!({"phase":"ended"}));
        }
        let channel = match (&mut self.0, action) {
            (State::Idle, Action::Host { ip }) => {
                let (listener, ticket) = Ticket::create(ip)?;
                let value =
                    json!({"phase":"waiting","invite":ticket.encode(),"address":ticket.address()});
                self.0 = State::Waiting(listener, ticket, 0);
                return Ok(value);
            }
            (State::Idle, Action::Inspect { invite }) => {
                let ticket = Ticket::parse(&invite)?;
                return Ok(json!({"phase":"ready","address":ticket.address()}));
            }
            (State::Idle, Action::Join { invite }) => Ticket::parse(&invite)?.connect(None)?,
            (State::Waiting(listener, ticket, failures), Action::Poll) => {
                ensure!(ticket.valid());
                match listener.accept() {
                    Ok((stream, _)) => match ticket.connect(Some(stream)) {
                        Ok(channel) => channel,
                        Err(_) => {
                            *failures += 1;
                            ensure!(*failures < 5);
                            return Ok(Value::Null);
                        }
                    },
                    Err(e) if e.kind() == ErrorKind::WouldBlock => return Ok(Value::Null),
                    Err(e) => return Err(e.into()),
                }
            }
            (State::Connected(c), command) => {
                if !c.step(command)? {
                    return Ok(Value::Null);
                }
                let mut view = c.snapshot()?;
                if c.left {
                    ensure!(c.started.is_some());
                    view["phase"] = json!("ended");
                    self.0 = State::Idle;
                }
                return Ok(view);
            }
            _ => anyhow::bail!("unexpected request"),
        };
        let conversation = Conversation::new(channel);
        let value = conversation.snapshot()?;
        self.0 = State::Connected(Box::new(conversation));
        Ok(value)
    }

    pub fn request(&mut self, action: Action) -> Value {
        match self.step(action) {
            Ok(value) => value,
            Err(_) => {
                let mut value = match &self.0 {
                    State::Connected(c) => c.snapshot().unwrap_or_else(|_| json!({})),
                    _ => json!({}),
                };
                value["phase"] = json!("closed");
                value.as_object_mut().unwrap().remove("code");
                self.0 = State::Idle;
                value
            }
        }
    }
}
