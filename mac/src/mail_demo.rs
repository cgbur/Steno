//! Disposable three-device exercise. Each participant has a distinct SQLCipher
//! store. Closing the two writers also drops their keys and the relay handle.
use crate::history::agent;
use anyhow::{ensure, Result};
use serde::Serialize;
use serde_json::{json, Value};
use std::{
    ffi::{c_char, CStr, CString},
    sync::Mutex,
    time::{SystemTime, UNIX_EPOCH},
};
use steno_peer::{mailbox::Reader, Device, PublicKey};
use steno_relay::mailbox::{Mailbox, ThreadId};
use zeroize::Zeroizing;

static PILOT: Mutex<Option<Pilot>> = Mutex::new(None);

struct Pilot {
    active: Option<([Reader; 2], Mailbox)>,
    delivered: Option<Reader>,
    key: Zeroizing<[u8; 32]>,
    roster: [(PublicKey, bool); 3],
    thread: ThreadId,
    start: i64,
    dir: tempfile::TempDir,
}

#[derive(Serialize)]
pub(crate) struct Row {
    pub id: i64,
    pub speaker: &'static str,
    pub wall: i64,
    pub elapsed: i64,
    pub text: Option<String>,
    edited: bool,
}

impl Pilot {
    fn new() -> Result<Self> {
        let dir = tempfile::tempdir()?;
        let mut thread = [0; 16];
        getrandom::fill(&mut thread).map_err(|_| anyhow::anyhow!("no randomness"))?;
        let key = Device::new_key()?;
        let a = Reader::identity(&dir.path().join("a"), &*Device::new_key()?, true)?;
        let b = Reader::identity(&dir.path().join("b"), &*Device::new_key()?, true)?;
        let c = Reader::identity(&dir.path().join("c"), &key, true)?;
        let roster = [(a.public(), true), (b.public(), true), (c.public(), false)];
        let mut service = Mailbox::open(&dir.path().join("service"))?;
        service.create(thread, &roster)?;
        drop(Reader::bind(c, thread, &roster)?);
        let clients = [
            Reader::bind(a, thread, &roster)?,
            Reader::bind(b, thread, &roster)?,
        ];
        let start =
            i64::try_from(SystemTime::now().duration_since(UNIX_EPOCH)?.as_millis())? - 90000;
        clients[0].post(start, "Let’s take the morning ferry at nine.")?;
        clients[1].post(start + 14000, "I’ll book the tickets for all three of us.")?;
        clients[0].post(start + 25000, "The reservation code is BLUEBIRD.")?;
        clients[1].post(start + 47000, "We’ll meet at the café beside the pier.")?;
        Ok(Self {
            active: Some((clients, service)),
            delivered: None,
            key,
            roster,
            thread,
            start,
            dir,
        })
    }

    fn rows(&self, device: &Reader) -> Result<Vec<Row>> {
        device
            .timeline()?
            .into_iter()
            .map(|(author, e)| {
                let index = self.roster[..2]
                    .iter()
                    .position(|m| m.0 == author)
                    .ok_or(anyhow::anyhow!("unknown speaker"))?;
                Ok(Row {
                    id: e.number * 2 + index as i64,
                    speaker: ["Maya", "Leo"][index],
                    wall: e.wall_ms,
                    elapsed: e.wall_ms - self.start,
                    text: e.text,
                    edited: e.revision > 1,
                })
            })
            .collect()
    }

    fn open_reader(&self) -> Result<Reader> {
        Reader::bind(
            Reader::identity(&self.dir.path().join("c"), &self.key, false)?,
            self.thread,
            &self.roster,
        )
    }

    fn advance(&mut self, op: &str) -> Result<Value> {
        match op {
            "start" | "correct" | "redact" => {
                let (writers, service) = self.active.as_mut().ok_or(anyhow::anyhow!("closed"))?;
                if op == "correct" {
                    writers[0].revise(1, Some("Let’s take the morning ferry at nine thirty."))?;
                }
                if op == "redact" {
                    writers[0].revise(2, None)?;
                }
                for w in writers.iter() {
                    w.flush(&mut service.session(w.public()))?;
                }
                for w in writers.iter_mut() {
                    w.drain(&mut service.session(w.public()))?;
                }
                ensure!(writers[0].timeline()? == writers[1].timeline()?);
                let (writers, _) = self.active.as_ref().unwrap();
                Ok(json!({"stage":"writing","rows":self.rows(&writers[0])?}))
            }
            "close" => {
                ensure!(self.active.take().is_some());
                Ok(json!({"stage":"waiting","rows":[]}))
            }
            "receive" => {
                ensure!(self.active.is_none() && self.delivered.is_none());
                let mut service = Mailbox::open(&self.dir.path().join("service"))?;
                let mut reader = self.open_reader()?;
                reader.drain(&mut service.session(reader.public()))?;
                drop(reader);
                let reader = self.open_reader()?;
                let rows = self.rows(&reader)?;
                ensure!(rows.len() == 4);
                self.delivered = Some(reader);
                Ok(json!({"stage":"received","rows":rows}))
            }
            "grant" => {
                let reader = self
                    .delivered
                    .as_ref()
                    .ok_or(anyhow::anyhow!("not received"))?;
                let ids = self
                    .rows(reader)?
                    .into_iter()
                    .filter(|r| r.text.is_some())
                    .map(|r| r.id)
                    .collect();
                Ok(agent::issue_sample(ids)?)
            }
            _ => anyhow::bail!("unsupported demo step"),
        }
    }
}

pub(crate) fn delivered() -> Option<Vec<Row>> {
    let guard = PILOT.lock().ok()?;
    let demo = guard.as_ref()?;
    demo.rows(demo.delivered.as_ref()?).ok()
}

fn request(op: &str) -> Result<Value> {
    let mut slot = PILOT.lock().map_err(|_| anyhow::anyhow!("unavailable"))?;
    if op == "end" || op == "start" {
        agent::end_sample();
        *slot = None;
        if op == "end" {
            return Ok(json!({}));
        }
        *slot = Some(Pilot::new()?);
    }
    slot.as_mut()
        .ok_or(anyhow::anyhow!("not started"))?
        .advance(op)
}

/// # Safety
/// Pass a NUL-terminated operation name. Release a non-null reply with st_free.
#[no_mangle]
pub unsafe extern "C" fn st_mail_demo(op: *const c_char) -> *mut c_char {
    if op.is_null() {
        return std::ptr::null_mut();
    }
    CStr::from_ptr(op)
        .to_str()
        .ok()
        .and_then(|op| request(op).ok())
        .and_then(|v| CString::new(v.to_string()).ok())
        .map_or(std::ptr::null_mut(), CString::into_raw)
}
