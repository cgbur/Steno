//! Temporary local read grants. The app owns the SQLCipher connection. The
//! stdio helper has neither a key nor a database path. No relay is involved.
use super::{invalid, STORE};
use rusqlite::{Connection, Result};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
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
    // Freeze the selection so adding another bookmark never broadens a grant.
    selected: Option<HashSet<i64>>,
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

pub(super) fn revoke() {
    if let Ok(mut current) = CURRENT.lock() {
        *current = None;
    }
}

pub(super) fn issue(db: &Connection, parent: i64, only_marks: bool) -> Result<Value> {
    let mut query = db.prepare(
        "SELECT p.id FROM records p JOIN records s ON s.id=p.parent
      WHERE s.kind='session' AND s.closed=1 AND s.id=?1 AND p.typed=0 AND p.removed=0
      AND (?2=0 OR p.id IN (SELECT phrase FROM marks))",
    )?;
    let ids = query
        .query_map((parent, only_marks), |row| row.get(0))?
        .collect::<Result<HashSet<i64>>>()?;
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
        selected: only_marks.then_some(ids),
        until: Instant::now() + LIFETIME,
        deadline: SystemTime::now() + LIFETIME,
        path,
    };
    let socket = UnixListener::bind(grant.path.join("read")).map_err(|_| invalid())?;
    socket.set_nonblocking(true).map_err(|_| invalid())?;
    let reply = json!({"reference":format!("steno:{}",grant.token),"lifetime":LIFETIME.as_secs()});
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
    // Lock order matches issuance and database replacement.
    let store = STORE.lock().ok()?;
    let slot = CURRENT.lock().ok()?;
    let grant = slot.as_ref()?;
    if !grant.valid() || !bool::from(grant.token.as_bytes().ct_eq(token.as_bytes())) {
        return None;
    }
    let mut stmt = store
        .as_ref()?
        .prepare(
            "SELECT p.id,p.elapsed,p.wall,p.body,m.phrase IS NOT NULL FROM records p
         JOIN records s ON s.id=p.parent LEFT JOIN marks m ON m.phrase=p.id
         WHERE p.parent=? AND p.typed=0 AND p.removed=0 AND s.closed=1
         ORDER BY p.elapsed,p.wall,p.id",
        )
        .ok()?;
    let mut rows = stmt.query([grant.parent]).ok()?;
    let mut results = Vec::new();
    let mut skipped = 0;
    let mut next = None;
    let mut bytes = 0;
    while let Some(row) = rows.next().ok()? {
        let id: i64 = row.get(0).ok()?;
        let marked: bool = row.get(4).ok()?;
        if let Some(ids) = &grant.selected {
            if !marked || !ids.contains(&id) {
                continue;
            }
        }
        let text: String = row.get(3).ok()?;
        if !query.is_empty() && !text.to_lowercase().contains(&query) {
            continue;
        }
        if skipped < offset {
            skipped += 1;
            continue;
        }
        if results.len() == 25 || (!results.is_empty() && bytes + text.len() > 32768) {
            next = Some(offset + results.len());
            break;
        }
        let elapsed: i64 = row.get(1).ok()?;
        let wall: i64 = row.get(2).ok()?;
        bytes += text.len();
        let excerpt: String = text.chars().take(8192).collect();
        results.push(
            json!({"elapsedMs":elapsed,"unixMs":wall,"bookmarked":marked,
            "text":excerpt,"truncated":excerpt.len()<text.len()}),
        );
    }
    grant
        .valid()
        .then(|| json!({"phrases":results,"nextOffset":next}))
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
            selected: None,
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
