//! Durable delivery for small fixed audiences. The trusted host supplies
//! device identity, roster and time. None of those come from a client frame.
//! The local SQLite adapter has no network listener or endpoint secrets.
use crate::{gateway::MAX_CIPHERTEXT, telemetry::METRICS};
use rusqlite::{params, Connection, TransactionBehavior};
use serde::{Deserialize, Serialize};
use std::{collections::BTreeSet, path::Path};

pub type DeviceId = [u8; 32];
pub type ThreadId = [u8; 16];
pub const RETENTION: i64 = 30 * 86400;
pub const MAX_PHRASES: i64 = 4096;
pub const PAGE: usize = 32;
pub const MAX_MEMBERS: usize = 8;

#[derive(Debug, PartialEq, Eq, Serialize, Deserialize)]
pub enum Error {
    Invalid,
    Denied,
    Unavailable,
}
impl From<rusqlite::Error> for Error {
    fn from(_: rusqlite::Error) -> Self {
        Self::Unavailable
    }
}
impl std::fmt::Display for Error {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "mailbox {self:?}")
    }
}
impl std::error::Error for Error {}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Version {
    pub thread: ThreadId,
    pub author: DeviceId,
    pub number: i64,
    pub revision: i64,
    pub expires: i64,
}

#[derive(Serialize, Deserialize)]
pub struct Envelope {
    pub recipient: DeviceId,
    pub ciphertext: Vec<u8>,
}

#[derive(Serialize, Deserialize)]
pub struct Delivery {
    pub version: Version,
    pub ciphertext: Vec<u8>,
}

pub struct Mailbox {
    db: Connection,
    next_sweep: i64,
}

impl Mailbox {
    /// The operator controls the directory. Store only opaque envelopes and routing metadata.
    pub fn open(path: &Path) -> Result<Self, Error> {
        let db = Connection::open(path)?;
        db.execute_batch(
            "PRAGMA secure_delete=ON;
          PRAGMA synchronous=FULL;
          CREATE TABLE IF NOT EXISTS members(
            thread BLOB, device BLOB, writer INTEGER NOT NULL, active INTEGER NOT NULL,
            PRIMARY KEY(thread,device)) WITHOUT ROWID;
          CREATE TABLE IF NOT EXISTS mail(
            recipient BLOB, thread BLOB, author BLOB, number INTEGER,
            revision INTEGER NOT NULL, expires INTEGER NOT NULL, packet BLOB,
            PRIMARY KEY(recipient,thread,author,number)) WITHOUT ROWID;
          CREATE INDEX IF NOT EXISTS waiting ON mail(recipient,thread,author,number)
              WHERE packet IS NOT NULL;
          CREATE INDEX IF NOT EXISTS expiry ON mail(expires);",
        )?;
        Ok(Self { db, next_sweep: 0 })
    }

    /// Provision once. Reader access is independent of who speaks or is online.
    pub fn create(&mut self, thread: ThreadId, members: &[(DeviceId, bool)]) -> Result<(), Error> {
        if thread == [0; 16]
            || !(2..=MAX_MEMBERS).contains(&members.len())
            || !members.iter().any(|m| m.1)
            || members.iter().any(|m| m.0 == [0; 32])
            || members.iter().map(|m| m.0).collect::<BTreeSet<_>>().len() != members.len()
        {
            return Err(Error::Invalid);
        }
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        if tx
            .prepare("SELECT 1 FROM members WHERE thread=?")?
            .exists([thread])?
        {
            return Err(Error::Denied);
        }
        for (id, writer) in members {
            tx.execute(
                "INSERT INTO members VALUES(?,?,?,1)",
                params![thread, id, writer],
            )?;
        }
        tx.commit()?;
        Ok(())
    }

    /// Control plane only. Revocation forgets undelivered packets for this reader.
    /// A new roster requires a new thread. Never silently shrink a sender's audience.
    pub fn revoke(&mut self, thread: ThreadId, device: DeviceId) -> Result<(), Error> {
        let tx = self.db.transaction()?;
        tx.execute(
            "UPDATE members SET active=0 WHERE thread=? AND device=?",
            params![thread, device],
        )?;
        tx.execute(
            "DELETE FROM mail WHERE thread=? AND recipient=?",
            params![thread, device],
        )?;
        tx.commit()?;
        Ok(())
    }

    /// One atomic write for every intended device, even those currently online.
    /// Acceptance means queued. It says nothing about recipient delivery.
    pub fn put(
        &mut self,
        sender: DeviceId,
        v: Version,
        packets: &[Envelope],
        now: i64,
    ) -> Result<(), Error> {
        if sender != v.author {
            return Err(Error::Denied);
        }
        if now < 0
            || !(1..=MAX_PHRASES).contains(&v.number)
            || v.revision <= 0
            || v.expires <= now
            || v.expires - now > RETENTION
            || packets.is_empty()
            || packets.len() >= MAX_MEMBERS
            || packets
                .iter()
                .any(|p| p.ciphertext.is_empty() || p.ciphertext.len() > MAX_CIPHERTEXT)
        {
            return Err(Error::Invalid);
        }
        let tx = self
            .db
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut roster = tx
            .prepare("SELECT device,writer FROM members WHERE thread=?1 AND NOT EXISTS (SELECT 1 FROM members WHERE thread=?1 AND active=0)")?
            .query_map([v.thread], |r| {
                Ok((r.get::<_, DeviceId>(0)?, r.get::<_, bool>(1)?))
            })?
            .collect::<rusqlite::Result<std::collections::BTreeMap<_, _>>>()?;
        if roster.remove(&sender) != Some(true)
            || roster.len() != packets.len()
            || packets
                .iter()
                .any(|p| roster.remove(&p.recipient).is_none())
        {
            return Err(Error::Denied);
        }
        let mut queued = 0;
        for p in packets {
            // A new revision cannot let an older, longer-lived retry outlast it.
            if tx
                .prepare(
                    "SELECT 1 FROM mail WHERE recipient=? AND thread=? AND author=?
                    AND number=? AND revision<? AND expires>?",
                )?
                .exists(params![
                    p.recipient,
                    v.thread,
                    sender,
                    v.number,
                    v.revision,
                    v.expires
                ])?
            {
                return Err(Error::Invalid);
            }
            // Keep the highest revision through expiry even after clearing its body.
            // Replaying a retry cannot extend retention or repopulate an acknowledged slot.
            queued += tx.execute(
                "INSERT INTO mail VALUES(?,?,?,?,?,?,?)
               ON CONFLICT(recipient,thread,author,number) DO UPDATE SET
                 revision=excluded.revision,expires=excluded.expires,packet=excluded.packet
               WHERE excluded.revision>mail.revision",
                params![
                    p.recipient,
                    v.thread,
                    sender,
                    v.number,
                    v.revision,
                    v.expires,
                    p.ciphertext
                ],
            )?;
        }
        tx.commit()?;
        METRICS.mail_queued(queued);
        Ok(())
    }

    /// The device drains a bounded page at a time. Fetching never consumes a delivery.
    pub fn fetch(
        &self,
        device: DeviceId,
        thread: ThreadId,
        now: i64,
    ) -> Result<Vec<Delivery>, Error> {
        if now < 0 {
            return Err(Error::Invalid);
        }
        if !self
            .db
            .prepare("SELECT 1 FROM members WHERE thread=? AND device=? AND active=1")?
            .exists(params![thread, device])?
        {
            return Err(Error::Denied);
        }
        let mut query = self.db.prepare(
            "SELECT author,number,revision,expires,packet FROM mail
             WHERE recipient=? AND thread=? AND packet IS NOT NULL AND expires>?
             ORDER BY author,number LIMIT ?",
        )?;
        let rows = query.query_map(params![device, thread, now, PAGE as i64], |r| {
            Ok(Delivery {
                version: Version {
                    thread,
                    author: r.get(0)?,
                    number: r.get(1)?,
                    revision: r.get(2)?,
                    expires: r.get(3)?,
                },
                ciphertext: r.get(4)?,
            })
        })?;
        let deliveries = rows.collect::<rusqlite::Result<Vec<_>>>()?;
        METRICS.mail_fetched(deliveries.len());
        Ok(deliveries)
    }

    /// A stale receipt must never consume an edit or a redaction.
    pub fn ack(&mut self, device: DeviceId, versions: &[Version]) -> Result<(), Error> {
        if versions.len() > PAGE {
            return Err(Error::Invalid);
        }
        let tx = self.db.transaction()?;
        let mut cleared = 0;
        for v in versions {
            cleared += tx.execute(
                "UPDATE mail SET packet=NULL WHERE recipient=? AND thread=? AND author=?
                AND number=? AND revision=? AND expires=? AND packet IS NOT NULL",
                params![device, v.thread, v.author, v.number, v.revision, v.expires],
            )?;
        }
        tx.commit()?;
        METRICS.mail_cleared(cleared);
        Ok(())
    }

    pub fn expire(&mut self, now: i64) -> Result<usize, Error> {
        let expired = self
            .db
            .execute("DELETE FROM mail WHERE expires<=?", [now])?;
        METRICS.mail_expired(expired);
        Ok(expired)
    }
}

/// Only these operations are available to a device. The adapter authenticates
/// the connection and supplies time. A request cannot provision a roster,
/// revoke someone, change the clock or select another device's inbox.
#[derive(Serialize, Deserialize)]
pub enum Request {
    Put(Version, Vec<Envelope>),
    Fetch(ThreadId),
    Ack(Vec<Version>),
}

pub trait Endpoint {
    fn exchange(&mut self, request: Request) -> Result<Vec<Delivery>, Error>;
}

pub struct Session<'a> {
    service: &'a mut Mailbox,
    principal: DeviceId,
}

impl Mailbox {
    /// Bind only after the host has established this device's identity.
    pub fn session(&mut self, principal: DeviceId) -> Session<'_> {
        Session {
            service: self,
            principal,
        }
    }
}

impl Endpoint for Session<'_> {
    fn exchange(&mut self, request: Request) -> Result<Vec<Delivery>, Error> {
        self.handle(request)
            .inspect_err(|error| METRICS.mail_error(error))
    }
}

impl Session<'_> {
    fn handle(&mut self, request: Request) -> Result<Vec<Delivery>, Error> {
        use std::time::{SystemTime, UNIX_EPOCH};
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| Error::Unavailable)?
            .as_secs() as i64;
        if now >= self.service.next_sweep {
            self.service.expire(now)?;
            self.service.next_sweep = now + 3600;
        }
        match request {
            Request::Put(version, packets) => {
                self.service.put(self.principal, version, &packets, now)?
            }
            Request::Fetch(thread) => return self.service.fetch(self.principal, thread, now),
            Request::Ack(receipts) => self.service.ack(self.principal, &receipts)?,
        }
        Ok(vec![])
    }
}
