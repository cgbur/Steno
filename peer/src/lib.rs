//! Loopback-only encrypted pair sync. The paired preview uses temporary stores, separate from personal history.
use anyhow::{ensure, Result};
use rusqlite::{ffi, params, Connection, OpenFlags};
use serde::{Deserialize, Serialize};
use snow::Builder;
use std::{net::SocketAddr, os::unix::fs::OpenOptionsExt, path::Path};
use zeroize::Zeroizing;
pub mod local;
pub mod mailbox;
pub mod nearby;
mod wire;
pub use wire::{PairSession, Route};

pub type PublicKey = [u8; 32];
const SUITE: &str = "Noise_KK_25519_ChaChaPoly_BLAKE2s";
const BATCH: usize = 8;

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Entry {
    pub number: i64,
    pub wall_ms: i64,
    pub speech: bool,
    pub revision: i64,
    pub text: Option<String>, // None is a permanent tombstone
}

fn validate(text: &str) -> Result<()> {
    ensure!(
        !text.trim().is_empty() && text.len() <= 1024,
        "expected 1–1024 bytes of text"
    );
    Ok(())
}

pub struct Device {
    db: Connection,
    endpoint: SocketAddr,
    public: PublicKey,
}

impl Device {
    pub fn new_key() -> Result<Zeroizing<[u8; 32]>> {
        let mut key = Zeroizing::new([0; 32]);
        getrandom::fill(&mut *key).map_err(|_| anyhow::anyhow!("random source unavailable"))?;
        Ok(key)
    }

    /// One file per endpoint and peer. Creation is exclusive, reopen never initializes.
    pub fn open(path: &Path, key: &[u8; 32], endpoint: SocketAddr, create: bool) -> Result<Self> {
        ensure!(endpoint.ip().is_loopback());
        if create {
            std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(path)?;
        }
        let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
        // SAFETY: db owns a live handle and key has exactly 32 bytes.
        ensure!(
            unsafe { ffi::sqlite3_key(db.handle(), key.as_ptr().cast(), 32) } == ffi::SQLITE_OK
        );
        let version: String = db.query_row("PRAGMA cipher_version", [], |r| r.get(0))?;
        ensure!(!version.is_empty());
        Self::initialize(db, endpoint, create)
    }

    fn initialize(db: Connection, endpoint: SocketAddr, create: bool) -> Result<Self> {
        db.execute_batch("PRAGMA secure_delete=ON; PRAGMA temp_store=MEMORY;")?;
        if create {
            let pair = Builder::new(SUITE.parse()?).generate_keypair()?;
            let private = Zeroizing::new(pair.private);
            db.execute_batch("BEGIN IMMEDIATE;
                CREATE TABLE identity (endpoint TEXT PRIMARY KEY, public BLOB, private BLOB, peer BLOB);
                CREATE TABLE entries (
                    author BLOB NOT NULL, number INTEGER NOT NULL, wall INTEGER NOT NULL,
                    speech INTEGER NOT NULL, revision INTEGER NOT NULL, body TEXT,
                    pending INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(author,number)
                );")?;
            db.execute(
                "INSERT INTO identity VALUES(?,?,?,NULL)",
                params![endpoint.to_string(), pair.public, private.as_slice()],
            )?;
            db.execute_batch("COMMIT")?;
        }
        let public = db.query_row(
            "SELECT public FROM identity WHERE endpoint=?",
            [endpoint.to_string()],
            |r| r.get(0),
        )?;
        Ok(Self {
            db,
            endpoint,
            public,
        })
    }

    pub fn public(&self) -> PublicKey {
        self.public
    }

    /// Compare all bytes against a separately trusted out-of-band value.
    /// There is deliberately no trust-on-first-use or silent key replacement.
    pub fn pair(&self, offered: PublicKey, verified: PublicKey) -> Result<()> {
        ensure!(offered == verified && offered != self.public && offered != [0; 32]);
        ensure!(
            self.db.execute(
                "UPDATE identity SET peer=? WHERE peer IS NULL
                        AND NOT EXISTS (SELECT 1 FROM sqlite_master WHERE name='mail_scope')",
                [offered]
            )? == 1
        );
        Ok(())
    }

    fn peer(&self) -> Result<PublicKey> {
        Ok(self
            .db
            .query_row("SELECT peer FROM identity", [], |r| r.get(0))?)
    }

    pub fn post(&self, wall_ms: i64, speech: bool, text: &str) -> Result<i64> {
        self.peer()?;
        self.insert(wall_ms, speech, text)
    }

    fn insert(&self, wall_ms: i64, speech: bool, text: &str) -> Result<i64> {
        validate(text)?;
        ensure!(wall_ms > 0);
        Ok(self.db.query_row(
            "INSERT INTO entries
            SELECT ?1,coalesce(max(number),0)+1,?2,?3,1,?4,1 FROM entries WHERE author=?1
            RETURNING number",
            params![self.public, wall_ms, speech, text],
            |r| r.get(0),
        )?)
    }

    /// Numbers are scoped to the local author. No API accepts another author here.
    pub fn revise(&self, number: i64, replacement: Option<&str>) -> Result<()> {
        if let Some(text) = replacement {
            validate(text)?;
        }
        ensure!(
            self.db.execute(
                "UPDATE entries SET body=?,revision=revision+1,pending=1
            WHERE author=? AND number=? AND body IS NOT NULL",
                params![replacement, self.public, number]
            )? == 1
        );
        Ok(())
    }

    fn rows(&self, pending: bool) -> Result<Vec<(PublicKey, Entry)>> {
        let mut stmt = self.db.prepare(
            "SELECT author,number,wall,speech,revision,body FROM entries
            WHERE ?1=0 OR pending=1 ORDER BY wall,author,number LIMIT ?2",
        )?;
        let rows = stmt.query_map(
            params![pending, if pending { BATCH as i64 } else { -1 }],
            |r| {
                Ok((
                    r.get(0)?,
                    Entry {
                        number: r.get(1)?,
                        wall_ms: r.get(2)?,
                        speech: r.get(3)?,
                        revision: r.get(4)?,
                        text: r.get(5)?,
                    },
                ))
            },
        )?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }

    pub fn timeline(&self) -> Result<Vec<(PublicKey, Entry)>> {
        self.rows(false)
    }
    pub fn has_pending(&self) -> Result<bool> {
        Ok(!self.rows(true)?.is_empty())
    }

    fn receive(&mut self, events: &[Entry]) -> Result<()> {
        self.receive_from(self.peer()?, events)
    }

    // Only after the pair channel or mailbox envelope has authenticated the author.
    fn receive_from(&mut self, peer: PublicKey, events: &[Entry]) -> Result<()> {
        ensure!(events.len() <= BATCH);
        let tx = self.db.transaction()?;
        for e in events {
            ensure!(e.number > 0 && e.wall_ms > 0 && e.revision > 0);
            if let Some(text) = &e.text {
                validate(text)?;
            }
            tx.execute("INSERT INTO entries VALUES(?,?,?,?,?,?,0)
                ON CONFLICT(author,number) DO UPDATE SET body=excluded.body,revision=excluded.revision
                WHERE entries.body IS NOT NULL AND excluded.revision>entries.revision
                  AND entries.wall=excluded.wall AND entries.speech=excluded.speech",
                params![peer,e.number,e.wall_ms,e.speech,e.revision,e.text])?;
        }
        tx.commit()?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stale_delivery_and_terminal_redaction() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let key = Device::new_key()?;
        let mut d = Device::open(
            &dir.path().join("test.db"),
            &key,
            "127.0.0.1:1234".parse()?,
            true,
        )?;
        let p = Builder::new(SUITE.parse()?)
            .generate_keypair()?
            .public
            .try_into()
            .unwrap();
        d.pair(p, p)?;
        let original = Entry {
            number: 1,
            wall_ms: 1,
            speech: false,
            revision: 1,
            text: Some("Initial".into()),
        };
        let changed = Entry {
            revision: 2,
            text: Some("Updated".into()),
            ..original.clone()
        };
        d.receive(&[changed.clone(), original.clone()])?;
        assert_eq!(d.timeline()?, vec![(p, changed)]);
        let removed = Entry {
            revision: 3,
            text: None,
            ..original.clone()
        };
        d.receive(&[
            removed.clone(),
            Entry {
                revision: 4,
                ..original
            },
        ])?;
        assert_eq!(d.timeline()?, vec![(p, removed)]);
        assert!(d.revise(1, Some("Unauthorized edit")).is_err());
        assert!(d.revise(1, None).is_err());
        Ok(())
    }
}
