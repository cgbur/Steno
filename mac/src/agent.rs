//! Temporary local read grants. The app owns the SQLCipher connection. The
//! stdio helper has neither a key nor a database path. No relay is involved.
use super::{invalid, STORE};
use rusqlite::{Connection, Result};
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    fs::{self, DirBuilder},
    io::{BufRead, BufReader, Read, Write},
    os::unix::{fs::DirBuilderExt, net::UnixListener},
    path::PathBuf,
    sync::Mutex,
    thread,
    time::{Duration, Instant, SystemTime},
};
use subtle::ConstantTimeEq;

const LIFETIME: Duration = Duration::from_secs(15 * 60);
static CURRENT: Mutex<Option<Grant>> = Mutex::new(None);

struct Grant {
    token: String,
    parent: i64,
    live: bool,
    only_marks: bool,
    // Position in the authorized time order. Later commits cannot expand the
    // selection, even if the speech began before approval.
    positions: HashMap<i64, usize>,
    until: Instant,
    deadline: SystemTime,
    path: PathBuf,
}
impl Grant {
    fn valid(&self) -> bool {
        Instant::now() < self.until && SystemTime::now() < self.deadline
    }
}
impl Drop for Grant {
    fn drop(&mut self) {
        let _ = fs::remove_file(self.path.join("read"));
        let _ = fs::remove_dir(&self.path);
    }
}

pub(crate) fn revoke() {
    if let Ok(mut current) = CURRENT.lock() {
        *current = None;
    }
}

// Positive IDs are personal transcripts. Zero denotes this process's single
// Nearby connection. Called under the source lock before another can begin.
pub(crate) fn end_live(parent: i64) {
    if let Ok(mut slot) = CURRENT.lock() {
        if slot.as_ref().is_some_and(|g| g.live && g.parent == parent) {
            *slot = None;
        }
    }
}

pub(super) fn issue(db: &Connection, parent: i64, scope: &str) -> Result<Value> {
    let (live, only_marks) = match scope {
        "bookmarks" => (false, true),
        "speech" => (false, false),
        "snapshot" => (true, false),
        _ => return Err(invalid()),
    };
    let mut query = db.prepare(
        "SELECT p.id FROM records p JOIN records s ON s.id=p.parent
      WHERE s.kind='session' AND s.closed=?3 AND s.id=?1 AND p.typed=0 AND p.removed=0
      AND (?2=0 OR p.id IN (SELECT phrase FROM marks)) ORDER BY p.elapsed,p.wall,p.id",
    )?;
    let ids = query
        .query_map((parent, only_marks, !live), |row| row.get(0))?
        .collect::<Result<Vec<i64>>>()?;
    create(parent, live, only_marks, ids)
}

pub(crate) fn issue_nearby(rows: Vec<steno_peer::nearby::Phrase>) -> Result<Value> {
    let ids = rows
        .into_iter()
        .filter(|r| r.text.is_some())
        .map(|r| r.id)
        .collect();
    create(0, true, false, ids)
}

const SAMPLE: i64 = -1;
pub(crate) fn issue_sample(ids: Vec<i64>) -> Result<Value> {
    create(SAMPLE, false, false, ids)
}
pub(crate) fn end_sample() {
    if let Ok(mut slot) = CURRENT.lock() {
        if slot.as_ref().is_some_and(|g| g.parent == SAMPLE) {
            *slot = None;
        }
    }
}

fn create(parent: i64, live: bool, only_marks: bool, ids: Vec<i64>) -> Result<Value> {
    if ids.is_empty() {
        return Err(invalid());
    }
    let mut random = [0u8; 44];
    getrandom::fill(&mut random).map_err(|_| invalid())?;
    let token: String = random.iter().map(|b| format!("{b:02x}")).collect();
    let name = token[..24].to_string();
    let path = PathBuf::from(format!("/tmp/steno-{name}"));
    DirBuilder::new()
        .mode(0o700)
        .create(&path)
        .map_err(|_| invalid())?;
    let grant = Grant {
        token,
        parent,
        live,
        only_marks,
        positions: ids.into_iter().enumerate().map(|(i, id)| (id, i)).collect(),
        until: Instant::now() + LIFETIME,
        deadline: SystemTime::now() + LIFETIME,
        path,
    };
    let socket = UnixListener::bind(grant.path.join("read")).map_err(|_| invalid())?;
    socket.set_nonblocking(true).map_err(|_| invalid())?;
    let reply =
        json!({"reference":format!("steno://thread/{}",grant.token),"lifetime":LIFETIME.as_secs()});
    let mut slot = CURRENT.lock().map_err(|_| invalid())?;
    thread::Builder::new()
        .name("steno-read".into())
        .spawn(move || listen(socket, &name))
        .map_err(|_| invalid())?;
    *slot = Some(grant);
    Ok(reply)
}

fn listen(socket: UnixListener, name: &str) {
    loop {
        {
            let Ok(mut slot) = CURRENT.lock() else { return };
            let Some(grant) = slot.as_ref() else { return };
            if !grant.token.starts_with(name) {
                return;
            }
            if !grant.valid() {
                *slot = None;
                return;
            }
        }
        match socket.accept() {
            Ok((mut client, _)) => {
                let timeout = Some(Duration::from_secs(1));
                if client.set_read_timeout(timeout).is_err()
                    || client.set_write_timeout(timeout).is_err()
                {
                    continue;
                }
                let mut buf = Vec::new();
                let reader = BufReader::new(&client);
                if reader.take(4097).read_until(b'\n', &mut buf).is_err()
                    || buf.len() > 4096
                    || !buf.ends_with(b"\n")
                {
                    continue;
                }
                let Some(reply) = serde_json::from_slice::<Value>(&buf)
                    .ok()
                    .and_then(|q| read(&q))
                else {
                    continue;
                };
                // Never wait for a client while the app database is locked.
                let _ = client.write_all(reply.to_string().as_bytes());
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(100))
            }
            Err(_) => return,
        }
    }
}

fn read(q: &Value) -> Option<Value> {
    let token = q["reference"].as_str()?.strip_prefix("steno:")?;
    let offset = usize::try_from(q["offset"].as_u64()?).ok()?;
    let query = q["query"].as_str()?;
    if query.len() > 512 || token.len() != 88 {
        return None;
    }
    let query = query.to_lowercase();
    let authorized =
        |grant: &Grant| grant.valid() && bool::from(grant.token.as_bytes().ct_eq(token.as_bytes()));
    // Choose the source, release CURRENT, then revalidate after acquiring the
    // source lock. Issuance, disconnect and database replacement use that order.
    let parent = CURRENT
        .lock()
        .ok()?
        .as_ref()
        .filter(|g| authorized(g))?
        .parent;
    let from = q.get("fromMs").map_or(Some(0), Value::as_i64)?;
    let until = q.get("untilMs").map_or(Some(i64::MAX), Value::as_i64)?;
    if from < 0 || from >= until {
        return None;
    }
    let mut page = Page {
        time: from..until,
        describe: q["describe"].as_bool().unwrap_or(false),
        first: None,
        last: None,
        count: 0,
        offset,
        query,
        results: Vec::new(),
        bytes: 0,
        next: None,
    };
    if parent == SAMPLE {
        let rows = crate::mail_demo::delivered()?;
        let slot = CURRENT.lock().ok()?;
        let grant = slot.as_ref().filter(|g| authorized(g))?;
        for row in rows {
            let Some(text) = row.text else { continue };
            if !page.add(
                grant,
                row.id,
                &text,
                false,
                (row.wall, row.elapsed),
                row.speaker,
            ) {
                break;
            }
        }
        page.finish(grant)
    } else if parent == 0 {
        let conn = crate::CONNECTION.lock().ok()?;
        let slot = CURRENT.lock().ok()?;
        let grant = slot.as_ref().filter(|g| authorized(g))?;
        let (start, rows) = conn.live_phrases()?;
        for row in rows {
            let Some(text) = row.text else {
                continue;
            };
            let speaker = if row.mine { "local" } else { "peer" };
            if !page.add(
                grant,
                row.id,
                &text,
                false,
                (row.wall, (row.wall - start).max(0)),
                speaker,
            ) {
                break;
            }
        }
        page.finish(grant)
    } else {
        let store = STORE.lock().ok()?;
        let slot = CURRENT.lock().ok()?;
        let grant = slot.as_ref().filter(|g| authorized(g))?;
        let mut stmt = store
            .as_ref()?
            .prepare(
                "SELECT p.id,p.elapsed,p.wall,p.body,m.phrase IS NOT NULL FROM records p
             JOIN records s ON s.id=p.parent LEFT JOIN marks m ON m.phrase=p.id
             WHERE p.parent=? AND p.typed=0 AND p.removed=0 AND s.closed=?
             ORDER BY p.elapsed,p.wall,p.id",
            )
            .ok()?;
        let mut rows = stmt.query((grant.parent, !grant.live)).ok()?;
        while let Some(row) = rows.next().ok()? {
            let text: String = row.get(3).ok()?;
            if !page.add(
                grant,
                row.get(0).ok()?,
                &text,
                row.get(4).ok()?,
                (row.get(2).ok()?, row.get(1).ok()?),
                "local",
            ) {
                break;
            }
        }
        page.finish(grant)
    }
}

struct Page {
    time: std::ops::Range<i64>,
    describe: bool,
    first: Option<i64>,
    last: Option<i64>,
    count: usize,
    offset: usize,
    query: String,
    results: Vec<Value>,
    bytes: usize,
    next: Option<usize>,
}

impl Page {
    fn add(
        &mut self,
        grant: &Grant,
        id: i64,
        text: &str,
        marked: bool,
        timing: (i64, i64),
        speaker: &str,
    ) -> bool {
        let (wall, elapsed) = timing;
        let Some(&index) = grant.positions.get(&id) else {
            return true;
        };
        if grant.only_marks && !marked {
            return true;
        }
        if self.describe {
            self.first.get_or_insert(elapsed);
            self.last = Some(elapsed);
            self.count += 1;
            return true;
        }
        if index < self.offset
            || !self.time.contains(&elapsed)
            || (!self.query.is_empty() && !text.to_lowercase().contains(&self.query))
        {
            return true;
        }
        // Cursor into the frozen order so redacting an earlier phrase does
        // not skip the first unread phrase on the next page.
        if self.results.len() == 25 || (!self.results.is_empty() && self.bytes + text.len() > 32768)
        {
            self.next = Some(index);
            return false;
        }
        self.bytes += text.len();
        let excerpt: String = text.chars().take(8192).collect();
        self.results.push(
            json!({"elapsedMs":elapsed,"unixMs":wall,"bookmarked":marked,
            "source":speaker,"text":excerpt,"truncated":excerpt.len()<text.len()}),
        );
        true
    }

    fn finish(self, grant: &Grant) -> Option<Value> {
        let scope = if grant.live {
            "snapshot"
        } else if grant.only_marks {
            "bookmarks"
        } else {
            "speech"
        };
        if !grant.valid() {
            return None;
        }
        let mut info = json!({
            "scope":scope,
            "state":if grant.live {"live"} else {"finished"},
            "kind":if grant.parent == SAMPLE {"offline-demo"} else if grant.parent == 0 {"nearby"} else {"personal"},
            "expiresUnixMs":grant.deadline.duration_since(SystemTime::UNIX_EPOCH).ok()?.as_millis(),
        });
        if self.describe {
            info["phraseCount"] = json!(self.count);
            info["firstElapsedMs"] = json!(self.first);
            info["lastElapsedMs"] = json!(self.last);
        } else {
            info["phrases"] = json!(self.results);
            info["nextOffset"] = json!(self.next);
        }
        Some(info)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn expiration_obeys_both_clocks() {
        let dir = tempfile::tempdir().unwrap();
        let mut grant = Grant {
            token: String::new(),
            parent: 1,
            live: false,
            only_marks: false,
            positions: HashMap::new(),
            until: Instant::now() + LIFETIME,
            deadline: SystemTime::now() + LIFETIME,
            path: dir.path().join("test"),
        };
        assert!(grant.valid());
        grant.until = Instant::now();
        assert!(!grant.valid());
        grant.until = Instant::now() + LIFETIME;
        grant.deadline = SystemTime::now();
        assert!(!grant.valid());
    }
}
