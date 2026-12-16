//! Local pilot. One SQLCipher file and one independently pinned audience per
//! thread. This does not discover keys, grant earlier history or perform MLS.
use super::{Device, Entry, PublicKey};
use anyhow::{ensure, Result};
use rusqlite::params;
use snow::Builder;
use std::{
    collections::BTreeMap,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};
use steno_relay::mailbox::{
    Delivery, Endpoint, Envelope, Request, ThreadId, Version, MAX_MEMBERS, MAX_PHRASES, RETENTION,
};
use zeroize::Zeroizing;

const K: &str = "Noise_K_25519_ChaChaPoly_BLAKE2s";
type Roster = BTreeMap<PublicKey, bool>;

pub struct Reader {
    device: Device,
    thread: ThreadId,
    roster: Roster,
}

fn now() -> Result<i64> {
    Ok(SystemTime::now()
        .duration_since(UNIX_EPOCH)?
        .as_secs()
        .try_into()?)
}

impl Reader {
    // An isolated local namespace for the pilot, shared with no pair connection.
    pub fn identity(path: &Path, key: &[u8; 32], create: bool) -> Result<Device> {
        Device::open(path, key, "127.0.0.1:0".parse()?, create)
    }

    /// The caller provides independently verified pins, including this device.
    /// The server is never the source of this list.
    pub fn bind(
        mut device: Device,
        thread: ThreadId,
        members: &[(PublicKey, bool)],
    ) -> Result<Self> {
        let roster: Roster = members.iter().copied().collect();
        ensure!(
            (2..=MAX_MEMBERS).contains(&roster.len())
                && roster.len() == members.len()
                && !roster.contains_key(&[0; 32])
                && thread != [0; 16]
                && roster.contains_key(&device.public())
                && roster.values().any(|w| *w)
        );
        let pins = serde_json::to_vec(&(thread, roster.iter().collect::<Vec<_>>()))?;
        let tx = device.db.transaction()?;
        ensure!(tx
            .prepare("SELECT 1 FROM identity WHERE peer IS NULL")?
            .exists([])?);
        if !tx
            .prepare("SELECT 1 FROM sqlite_master WHERE name='mail_scope'")?
            .exists([])?
        {
            ensure!(!tx.prepare("SELECT 1 FROM entries")?.exists([])?);
            tx.execute_batch(&format!("CREATE TABLE mail_scope(pins BLOB NOT NULL);
                CREATE TABLE deadlines(number INTEGER PRIMARY KEY, expires INTEGER NOT NULL);
                CREATE TRIGGER stage AFTER INSERT ON entries WHEN new.pending=1 BEGIN
                 INSERT INTO deadlines VALUES(new.number,unixepoch()+{RETENTION}); END;
                CREATE TRIGGER restage AFTER UPDATE OF revision ON entries WHEN new.pending=1 BEGIN
                 UPDATE deadlines SET expires=max(expires,unixepoch()+{RETENTION}) WHERE number=new.number; END;"))?;
            tx.execute("INSERT INTO mail_scope VALUES(?)", [&pins])?;
        }
        ensure!(
            tx.query_row("SELECT pins FROM mail_scope", [], |r| r
                .get::<_, Vec<u8>>(0))?
                == pins
        );
        tx.commit()?;
        Ok(Self {
            device,
            thread,
            roster,
        })
    }

    pub fn public(&self) -> PublicKey {
        self.device.public()
    }
    pub fn timeline(&self) -> Result<Vec<(PublicKey, Entry)>> {
        self.device.timeline()
    }
    pub fn post(&self, wall_ms: i64, text: &str) -> Result<i64> {
        ensure!(self.roster[&self.public()]);
        ensure!(!self
            .device
            .db
            .prepare("SELECT 1 FROM entries WHERE author=? AND number>=?")?
            .exists(params![self.public(), MAX_PHRASES])?);
        self.device.insert(wall_ms, true, text)
    }
    pub fn revise(&self, number: i64, text: Option<&str>) -> Result<()> {
        ensure!(self.roster[&self.public()]);
        self.device.revise(number, text)
    }

    fn private(&self) -> Result<Zeroizing<[u8; 32]>> {
        Ok(Zeroizing::new(self.device.db.query_row(
            "SELECT private FROM identity",
            [],
            |r| r.get(0),
        )?))
    }

    fn scope(&self, v: Version, recipient: PublicKey) -> Result<Vec<u8>> {
        Ok(serde_json::to_vec(&(
            "steno/local-mail/v1",
            v,
            recipient,
            self.roster.iter().collect::<Vec<_>>(),
        ))?)
    }

    fn seal(&self, v: Version, entry: &Entry) -> Result<Vec<Envelope>> {
        let secret = self.private()?;
        let body = Zeroizing::new(serde_json::to_vec(entry)?);
        let mut packets = Vec::new();
        for &recipient in self.roster.keys().filter(|&&id| id != self.public()) {
            let scope = self.scope(v, recipient)?;
            let mut writer = Builder::new(K.parse()?)
                .local_private_key(&*secret)?
                .remote_public_key(&recipient)?
                .prologue(&scope)?
                .build_initiator()?;
            let mut ciphertext = vec![0; body.len() + 128];
            let n = writer.write_message(&body, &mut ciphertext)?;
            ensure!(writer.is_handshake_finished());
            ciphertext.truncate(n);
            packets.push(Envelope {
                recipient,
                ciphertext,
            });
        }
        Ok(packets)
    }

    /// Retry locally committed changes until durable acceptance by the service.
    pub fn flush(&self, service: &mut impl Endpoint) -> Result<usize> {
        // Keep expired unsent revisions locally as failed (2). They must not
        // block newer edits or get a fresh delivery deadline on every retry.
        let expired = self.device.db.execute(
            "UPDATE entries SET pending=2
            WHERE author=? AND pending=1 AND number IN
            (SELECT number FROM deadlines WHERE expires<=unixepoch())",
            [self.public()],
        )?;
        let mut sent = 0;
        loop {
            let batch = self.device.rows(true)?;
            if batch.is_empty() {
                break;
            }
            for (author, e) in batch {
                ensure!(author == self.public());
                let expires = self.device.db.query_row(
                    "SELECT expires FROM deadlines WHERE number=?",
                    [e.number],
                    |r| r.get(0),
                )?;
                let v = Version {
                    thread: self.thread,
                    author,
                    number: e.number,
                    revision: e.revision,
                    expires,
                };
                service.exchange(Request::Put(v, self.seal(v, &e)?))?;
                self.device.db.execute(
                    "UPDATE entries SET pending=0 WHERE author=? AND number=? AND revision=?",
                    params![author, e.number, e.revision],
                )?;
                sent += 1;
            }
        }
        ensure!(expired == 0, "mailbox updates expired before sending");
        Ok(sent)
    }

    pub fn unsent_expired(&self) -> Result<usize> {
        Ok(self.device.db.query_row(
            "SELECT count(*) FROM entries WHERE author=? AND pending=2",
            [self.public()],
            |r| r.get::<_, i64>(0),
        )? as usize)
    }

    fn accept(&mut self, delivery: &Delivery) -> Result<()> {
        let v = delivery.version;
        ensure!(
            v.thread == self.thread
                && v.author != self.public()
                && self.roster.get(&v.author) == Some(&true)
                && v.expires > now()?
        );
        let secret = self.private()?;
        let scope = self.scope(v, self.public())?;
        let mut reader = Builder::new(K.parse()?)
            .local_private_key(&*secret)?
            .remote_public_key(&v.author)?
            .prologue(&scope)?
            .build_responder()?;
        let mut body = Zeroizing::new(vec![0; delivery.ciphertext.len()]);
        let n = reader.read_message(&delivery.ciphertext, &mut body)?;
        ensure!(reader.is_handshake_finished());
        let entry: Entry = serde_json::from_slice(&body[..n])?;
        ensure!(entry.speech && entry.number == v.number && entry.revision == v.revision);
        self.device.receive_from(v.author, &[entry])
    }

    /// The same pull works immediately after a send, on wake or after a crash.
    /// Receipt loss can repeat a page. The recipient's merge is idempotent.
    pub fn drain(&mut self, service: &mut impl Endpoint) -> Result<usize> {
        let mut count = 0;
        loop {
            let batch = service.exchange(Request::Fetch(self.thread))?;
            if batch.is_empty() {
                return Ok(count);
            }
            ensure!(
                batch.len() <= steno_relay::mailbox::PAGE
                    && count + batch.len() <= MAX_MEMBERS * MAX_PHRASES as usize,
                "excessive delivery"
            );
            let mut receipts = Vec::new();
            for delivery in &batch {
                if self.accept(delivery).is_ok() {
                    receipts.push(delivery.version);
                }
            }
            count += receipts.len();
            let all = receipts.len() == batch.len();
            if !receipts.is_empty() {
                service.exchange(Request::Ack(receipts))?;
            }
            ensure!(
                all,
                "one or more mailbox deliveries failed validation or storage"
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use steno_relay::mailbox::Mailbox;
    #[test]
    fn mailbox_rejects_modified_metadata_or_ciphertext_and_retries_lost_ack() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut service = Mailbox::open(&dir.path().join("db"))?;
        let a = Reader::identity(&dir.path().join("a"), &*Device::new_key()?, true)?;
        let b = Reader::identity(&dir.path().join("b"), &*Device::new_key()?, true)?;
        let pins = [(a.public(), true), (b.public(), false)];
        let t = [5; 16];
        service.create(t, &pins)?;
        let a = Reader::bind(a, t, &pins)?;
        let mut b = Reader::bind(b, t, &pins)?;
        let n = a.post(12, "private")?;
        a.flush(&mut service.session(a.public()))?;
        let mut d = service.fetch(b.public(), t, now()?)?.pop().unwrap();
        d.version.revision += 1;
        assert!(b.accept(&d).is_err());
        d.version.revision -= 1;
        d.ciphertext[0] ^= 1;
        assert!(b.accept(&d).is_err());
        assert!(b.timeline()?.is_empty());
        d.ciphertext[0] ^= 1;
        b.accept(&d)?;
        assert_eq!(b.drain(&mut service.session(b.public()))?, 1);
        assert_eq!(b.timeline()?.len(), 1);
        a.revise(n, None)?;
        a.flush(&mut service.session(a.public()))?;
        b.drain(&mut service.session(b.public()))?;
        b.accept(&d)?;
        assert!(b.timeline()?[0].1.text.is_none());
        let old = a.post(24, "offline too long")?;
        a.device
            .db
            .execute("UPDATE deadlines SET expires=1 WHERE number=?", [old])?;
        a.post(36, "still deliverable")?;
        assert!(a.flush(&mut service.session(a.public())).is_err());
        assert_eq!(a.unsent_expired()?, 1);
        assert_eq!(a.flush(&mut service.session(a.public()))?, 0);
        assert_eq!(b.drain(&mut service.session(b.public()))?, 1);
        assert_eq!(
            b.timeline()?[1].1.text.as_deref(),
            Some("still deliverable")
        );
        Ok(())
    }
}
