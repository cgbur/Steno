//! Local notes only. No account, device identity, relay, or demo state.
use rusqlite::{ffi, params, Connection, OpenFlags, Result};
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::sync::Mutex;

#[path = "agent.rs"]
pub(crate) mod agent;

const RECORDS_V1: &str = "
CREATE TABLE records (
 id INTEGER PRIMARY KEY AUTOINCREMENT,
 parent INTEGER REFERENCES records(id) ON DELETE CASCADE,
 kind TEXT NOT NULL CHECK(kind IN ('note','session','phrase')),
 body TEXT NOT NULL, wall INTEGER NOT NULL, elapsed INTEGER NOT NULL DEFAULT 0,
 removed INTEGER NOT NULL DEFAULT 0, closed INTEGER NOT NULL DEFAULT 0,
 CHECK((kind='phrase')=(parent IS NOT NULL))
);
CREATE INDEX children ON records(parent,id);
PRAGMA user_version=1;
PRAGMA application_id=1398031695;";

const ADD_TYPED: &str = "
ALTER TABLE records ADD COLUMN typed INTEGER NOT NULL DEFAULT 0
 CHECK(typed=0 OR (typed=1 AND kind='phrase'));
PRAGMA user_version=2;";

// Both a rebuild and incremental updates must exclude the same rows. The view
// supplies the original text to FTS5 without a separate terms_content table.
const SEARCH_INDEX: &str = "
CREATE VIEW searchable_records AS
 SELECT id,body FROM records WHERE removed=0 AND body<>'';
CREATE VIRTUAL TABLE terms USING fts5(body,content='searchable_records',content_rowid='id',
 tokenize='unicode61 remove_diacritics 2');
INSERT INTO terms(terms,rank) VALUES('secure-delete',1);
CREATE TRIGGER added AFTER INSERT ON records WHEN new.removed=0 AND new.body<>'' BEGIN
 INSERT INTO terms(rowid,body) VALUES(new.id,new.body);
END;
CREATE TRIGGER revised AFTER UPDATE OF body,removed ON records BEGIN
 INSERT INTO terms(terms,rowid,body) SELECT 'delete',old.id,old.body WHERE old.removed=0 AND old.body<>'';
 INSERT INTO terms(rowid,body) SELECT new.id,new.body WHERE new.removed=0 AND new.body<>'';
END;
CREATE TRIGGER erased AFTER DELETE ON records WHEN old.removed=0 AND old.body<>'' BEGIN
 INSERT INTO terms(terms,rowid,body) VALUES('delete',old.id,old.body);
END;";

fn setup_history(db: &mut Connection, create: bool) -> Result<()> {
    if !create {
        // Validate the encrypted library before writing, including truncated files.
        let app: i64 = db.query_row("PRAGMA application_id", [], |r| r.get(0))?;
        let version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        if app != 1398031695 || !matches!(version, 1..=3) {
            return Err(invalid());
        }
        db.query_row("SELECT count(*) FROM records WHERE id=0", [], |_| Ok(()))?;
        db.query_row("SELECT count(*) FROM terms WHERE rowid=0", [], |_| Ok(()))?;
        if version == 3 {
            db.prepare("SELECT typed FROM records LIMIT 0")?;
            db.prepare("SELECT id,body FROM searchable_records LIMIT 0")?;
            return Ok(());
        }
    }

    // Recheck the version under the write lock. Replace only the derived
    // index, and keep the old one intact on interruption or any error.
    let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
    if create {
        tx.execute_batch(RECORDS_V1)?;
    }
    match tx.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))? {
        1 => tx.execute_batch(ADD_TYPED)?,
        2 => (),
        3 => return tx.commit(),
        _ => return Err(invalid()),
    }
    tx.prepare("SELECT typed FROM records LIMIT 0")?;
    if !create {
        tx.execute_batch(
            "DROP TRIGGER added;
             DROP TRIGGER revised;
             DROP TRIGGER erased;
             DROP TABLE terms;",
        )?;
    }
    tx.execute_batch(SEARCH_INDEX)?;
    if !create {
        tx.execute_batch(
            "INSERT INTO terms(terms) VALUES('rebuild');
             INSERT INTO terms(terms,rank) VALUES('integrity-check',1);",
        )?;
    }
    tx.execute_batch("PRAGMA user_version=3;")?;
    tx.commit()
}

fn invalid() -> rusqlite::Error {
    rusqlite::Error::InvalidQuery
}

fn connect(path: &Path, key: &[u8; 32], create: bool) -> Result<Connection> {
    if create {
        std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
            .map_err(|_| invalid())?;
    }
    let db = Connection::open_with_flags(
        path,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NO_MUTEX,
    )?;
    // Pass bytes directly, never format secrets into SQL, logs or argv.
    if unsafe { ffi::sqlite3_key(db.handle(), key.as_ptr().cast(), 32) } != ffi::SQLITE_OK {
        return Err(invalid());
    }
    let version: String = db.query_row("PRAGMA cipher_version", [], |r| r.get(0))?;
    if version.is_empty() {
        return Err(invalid());
    }
    db.execute_batch("PRAGMA temp_store=MEMORY; PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON;")?;
    Ok(db)
}

fn open(path: &Path, key: &[u8; 32], create: bool) -> Result<Connection> {
    let mut db = connect(path, key, create)?;
    setup_history(&mut db, create)?;
    // A mark never holds a second copy of the text.
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS people(
          thread INTEGER NOT NULL REFERENCES records(id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          PRIMARY KEY(thread,name));
         CREATE INDEX IF NOT EXISTS people_by_name ON people(name,thread);
         CREATE INDEX IF NOT EXISTS phrase_time ON records(parent,elapsed,wall,id);
         CREATE TABLE IF NOT EXISTS phrase_sources(
          phrase INTEGER PRIMARY KEY REFERENCES records(id) ON DELETE CASCADE,
          source TEXT NOT NULL CHECK(source IN ('Microphone','Meeting audio')));
         CREATE TABLE IF NOT EXISTS captured_phrases(
          phrase INTEGER PRIMARY KEY REFERENCES records(id) ON DELETE CASCADE);
         -- Older releases used the presence of a source as the sync eligibility bit.
         -- Retain those IDs without reading labels or changing existing transcripts.
         CREATE TEMP VIEW syncable AS SELECT phrase FROM captured_phrases
             UNION ALL SELECT phrase FROM phrase_sources;
         CREATE TABLE IF NOT EXISTS marks(
          phrase INTEGER PRIMARY KEY REFERENCES records(id) ON DELETE CASCADE);
         CREATE TRIGGER IF NOT EXISTS clear_mark AFTER UPDATE OF removed ON records
         WHEN new.removed=1 BEGIN DELETE FROM marks WHERE phrase=new.id; END;",
    )?;
    Ok(db)
}

fn record(row: &rusqlite::Row<'_>) -> Result<Value> {
    let value = json!({"id":row.get::<_,i64>(0)?, "parent":row.get::<_,Option<i64>>(1)?,
        "kind":row.get::<_,String>(2)?, "text":row.get::<_,String>(3)?,
        "unixMS":row.get::<_,i64>(4)?, "ms":row.get::<_,i64>(5)?,
        "removed":row.get::<_,bool>(6)?, "preview":row.get::<_,Option<String>>(7)?});
    Ok(value)
}

fn run(db: &mut Connection, q: &Value) -> Result<Value> {
    let op = q["op"].as_str().ok_or_else(invalid)?;
    let id = q["id"].as_i64().unwrap_or(0);
    let before = q["before"].as_i64().unwrap_or(i64::MAX);
    let body = q["text"].as_str().unwrap_or("").trim();
    let wall = q["unixMS"].as_i64().unwrap_or_default();
    let elapsed = q["ms"].as_i64().unwrap_or_default();
    let captured = q.get("captured").and_then(Value::as_bool).unwrap_or(false);
    if q.get("source").is_some() || (captured && (op != "phrase" || elapsed < 0)) {
        return Err(invalid());
    }
    if op == "deliverySource" && id > 0 {
        let mut statement = db.prepare(
            "SELECT id,parent,kind,body,wall,elapsed,removed,NULL FROM records
             WHERE id=? AND kind='phrase' AND typed=0 AND removed=0
               AND id IN (SELECT phrase FROM syncable WHERE phrase=?1)",
        )?;
        let rows = statement
            .query_map([id], record)?
            .collect::<Result<Vec<_>>>()?;
        return Ok(json!({"rows":rows}));
    }
    if op == "matchesPhrase" && id > 0 {
        let matches = db.query_row(
            "SELECT EXISTS(SELECT 1 FROM records JOIN syncable ON id=phrase
             WHERE id=? AND body=? AND kind='phrase' AND typed=0 AND removed=0)",
            params![id, body],
            |row| row.get::<_, bool>(0),
        )?;
        return Ok(if matches { json!({"id":id}) } else { json!({}) });
    }
    // The local row ID comes only from the recorder's encrypted device map.
    // Replays after a crash or user-initiated cleanup are successful no-ops.
    if matches!(op, "syncCorrection" | "syncRedaction") && id > 0 {
        let remove = op == "syncRedaction";
        if remove != body.is_empty() {
            return Err(invalid());
        }
        let mut statement = db.prepare(
            "UPDATE records SET body=?1, removed=?2
             WHERE id=?3 AND kind='phrase' AND typed=0 AND removed=0 AND body<>?1
               AND id IN (SELECT phrase FROM syncable WHERE phrase=?3)
             RETURNING parent",
        )?;
        let result = statement
            .query_map(params![body, remove, id], |r| r.get::<_, i64>(0))?
            .next()
            .transpose()?;
        return Ok(json!({"id":result}));
    }
    if op == "grant" && id > 0 {
        return agent::issue(db, id, body);
    }
    if op == "revoke" {
        agent::revoke();
        return Ok(json!({}));
    }
    // File imports become visible to the library, FTS and the agent together.
    // Nothing is written while decoding or if the input is empty or malformed.
    if op == "import" {
        let lines = q["lines"]
            .as_array()
            .filter(|v| !v.is_empty())
            .ok_or_else(invalid)?;
        if wall <= 0 || elapsed <= 0 || id != 0 || wall.checked_add(elapsed).is_none() {
            return Err(invalid());
        }
        let tx = db.transaction()?;
        tx.execute(
            "INSERT INTO records(kind,body,wall,elapsed,closed) VALUES('session',?,?,?,1)",
            params![body, wall, elapsed],
        )?;
        let thread = tx.last_insert_rowid();
        let mut previous = 0;
        {
            let mut insert = tx.prepare(
                "INSERT INTO records(parent,kind,body,wall,elapsed) VALUES(?,'phrase',?,?,?)",
            )?;
            let mut mark = tx.prepare("INSERT INTO captured_phrases(phrase) VALUES(?)")?;
            for line in lines {
                let text = line["text"]
                    .as_str()
                    .map(str::trim)
                    .filter(|v| !v.is_empty())
                    .ok_or_else(invalid)?;
                let ms = line["ms"]
                    .as_i64()
                    .filter(|v| (previous..=elapsed).contains(v))
                    .ok_or_else(invalid)?;
                insert.execute(params![thread, text, wall + ms, ms])?;
                mark.execute([tx.last_insert_rowid()])?;
                previous = ms;
            }
        }
        tx.commit()?;
        return Ok(json!({"id":thread}));
    }
    if op == "redactRange" || op == "redactSelection" || op == "editSaved" {
        // Use only the exact phrases that appeared in the review. Even a
        // single stale correction, duplicate, or different parent aborts all.
        let rows = q["lines"]
            .as_array()
            .filter(|v| !v.is_empty())
            .ok_or_else(invalid)?;
        let edit = op == "editSaved";
        if id <= 0 || edit && (rows.len() != 1 || body.is_empty()) {
            return Err(invalid());
        }
        let tx = db.transaction()?;
        {
            let mut change = tx.prepare(
                "UPDATE records SET body=?1,removed=?2
                 WHERE parent=?3 AND id=?4 AND elapsed=?5 AND body=?6
                 AND kind='phrase' AND removed=0 AND (typed=0 OR ?7)
                 AND EXISTS(SELECT 1 FROM records WHERE id=?3 AND kind='session' AND closed=1)",
            )?;
            for line in rows {
                let phrase = line["id"].as_i64().ok_or_else(invalid)?;
                let ms = line["ms"].as_i64().ok_or_else(invalid)?;
                let original = line["text"].as_str().ok_or_else(invalid)?;
                // Exact text cuts use byte offsets within the verified original.
                // A stale edge or invalid UTF-8 boundary aborts the entire cut.
                let retained;
                let replacement = if op == "redactSelection" {
                    let offset = |field: &str| {
                        line[field]
                            .as_u64()
                            .and_then(|value| usize::try_from(value).ok())
                            .ok_or_else(invalid)
                    };
                    let (start, end) = (offset("start")?, offset("end")?);
                    if start >= end || original.get(start..end).is_none() {
                        return Err(invalid());
                    }
                    let left = &original[..start];
                    let right = &original[end..];
                    let right = if left.ends_with(char::is_whitespace) {
                        right.trim_start()
                    } else {
                        right
                    };
                    retained = format!("{left}{right}");
                    retained.trim()
                } else if edit {
                    body
                } else {
                    ""
                };
                if change.execute(params![
                    replacement,
                    replacement.is_empty(),
                    id,
                    phrase,
                    ms,
                    original,
                    edit
                ])? != 1
                {
                    return Err(invalid());
                }
            }
        }
        tx.commit()?;
        return Ok(json!({"id":id}));
    }
    if op == "deleteSelected" {
        let ids = q["threads"]
            .as_array()
            .filter(|ids| !ids.is_empty())
            .ok_or_else(invalid)?;
        // Scope the mutation to completed local recordings. A stale, repeated,
        // or ineligible ID rolls the entire selection back.
        let tx = db.transaction()?;
        for value in ids {
            let selected = value.as_i64().filter(|id| *id > 0).ok_or_else(invalid)?;
            if tx.execute(
                "DELETE FROM records WHERE id=? AND kind='session' AND closed=1",
                [selected],
            )? != 1
            {
                return Err(invalid());
            }
        }
        tx.commit()?;
        return Ok(json!({"threads":ids}));
    }
    if matches!(op, "previewCleanup" | "deletePreview") {
        let cutoff = q["before"]
            .as_i64()
            .filter(|t| *t > 0)
            .ok_or_else(invalid)?;
        let tx = db.transaction()?;
        let ids = tx
            .prepare(
                "SELECT id FROM records WHERE kind='session' AND closed=1 AND wall < ? ORDER BY id",
            )?
            .query_map([cutoff], |r| r.get::<_, i64>(0))?
            .collect::<Result<Vec<_>>>()?;
        if op == "deletePreview" {
            if ids.is_empty() || q["threads"] != json!(ids) {
                return Err(invalid());
            }
            let n = tx.execute(
                "DELETE FROM records WHERE kind='session' AND closed=1 AND wall < ?",
                [cutoff],
            )?;
            if n != ids.len() {
                return Err(invalid());
            }
        }
        tx.commit()?;
        return Ok(json!({"threads":ids}));
    }
    // Private labels for recall, independent of authorship and access grants.
    if op == "setPeople" && id > 0 {
        let names = q["names"]
            .as_array()
            .filter(|v| v.len() <= 32)
            .ok_or_else(invalid)?;
        let tx = db.transaction()?;
        tx.query_row(
            "SELECT 1 FROM records WHERE id=? AND kind='session'",
            [id],
            |_| Ok(()),
        )?;
        tx.execute("DELETE FROM people WHERE thread=?", [id])?;
        let mut seen = std::collections::HashSet::new();
        for raw in names {
            let name = raw.as_str().ok_or_else(invalid)?.trim();
            if name.is_empty()
                || name.len() > 160
                || name.chars().any(char::is_control)
                || !seen.insert(name.to_lowercase())
            {
                return Err(invalid());
            }
            tx.execute(
                "INSERT INTO people(thread,name) VALUES(?,?)",
                params![id, name],
            )?;
        }
        tx.commit()?;
        return Ok(json!({"id":id}));
    }
    if op == "people" {
        let mut stmt = db.prepare("SELECT thread,name FROM people ORDER BY thread DESC, rowid")?;
        let mut labels = std::collections::BTreeMap::<i64, Vec<String>>::new();
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            labels.entry(row.get(0)?).or_default().push(row.get(1)?);
        }
        return Ok(json!({"labels":labels}));
    }
    // Export one consistent revision even if a second decoder completes a
    // phrase out of order while the user is copying a long live transcript.
    if op == "snapshot" && id > 0 {
        let mut stmt = db.prepare(
            "SELECT id,parent,CASE WHEN typed=1 THEN 'note' ELSE kind END,body,wall,elapsed,removed,NULL
             FROM records WHERE parent=? ORDER BY elapsed,wall,id",
        )?;
        let rows = stmt.query_map([id], record)?.collect::<Result<Vec<_>>>()?;
        return Ok(json!({"rows":rows}));
    }
    if op == "marks" && id > 0 {
        let mut stmt = db.prepare(
            "SELECT id,parent,kind,body,wall,elapsed,removed,NULL FROM records
             JOIN marks ON marks.phrase=records.id
             WHERE parent=? AND removed=0 AND typed=0 ORDER BY elapsed,wall,id",
        )?;
        let rows = stmt.query_map([id], record)?.collect::<Result<Vec<_>>>()?;
        return Ok(json!({"rows":rows}));
    }
    if op == "page" {
        // Top-level history stays in creation order. Independent decoders finish
        // out of order, so a phrase cursor refers to its onset, wall time and ID.
        let window = if id > 0 {
            "WHERE parent=?1 AND (elapsed,wall,id)<(?2,?3,?4)
             ORDER BY elapsed DESC,wall DESC,id DESC LIMIT 51"
        } else {
            "WHERE parent IS NULL AND id<?4 ORDER BY id DESC LIMIT 51"
        };
        let (at, timestamp) = if id > 0 && before != i64::MAX {
            db.query_row(
                "SELECT elapsed,wall FROM records WHERE parent=? AND id=?",
                (id, before),
                |row| Ok((row.get(0)?, row.get(1)?)),
            )?
        } else {
            (i64::MAX, i64::MAX)
        };
        let mut stmt = db.prepare(&format!("SELECT id,parent,CASE WHEN typed=1 THEN 'note' ELSE kind END,body,wall,elapsed,removed,
          CASE WHEN kind='session' THEN
            (SELECT substr(body,1,160) FROM records p WHERE p.parent=r.id AND removed=0 ORDER BY p.typed,p.elapsed,p.wall,p.id LIMIT 1)
          END, CASE WHEN kind='session' THEN
            (SELECT COUNT(*) FROM marks JOIN records p ON p.id=marks.phrase WHERE p.parent=r.id)
          END, CASE WHEN kind='session' THEN
            (SELECT json_group_array(name) FROM (SELECT name FROM people WHERE thread=r.id ORDER BY rowid))
          END
          FROM records r {window}"))?;
        let rows = stmt
            .query_map(params![id, at, timestamp, before], |row| {
                let mut value = record(row)?;
                if let Some(count) = row.get::<_, Option<i64>>(8)? {
                    value["markCount"] = json!(count);
                    value["people"] =
                        serde_json::from_str(&row.get::<_, String>(9)?).map_err(|_| invalid())?;
                }
                Ok(value)
            })?
            .collect::<Result<Vec<_>>>()?;
        return Ok(json!({"rows":rows}));
    }
    if matches!(op, "search" | "titles" | "bookmarks") {
        // Bound the set handed to Swift's fuzzy scorer. Include recent non-prefix
        // matches, even for punctuation and short fragments that FTS can't index.
        let tokens = body
            .split(|c: char| !c.is_alphanumeric())
            .filter(|s| !s.is_empty())
            .take(8)
            .map(|s| format!("\"{}\"*", s.chars().take(64).collect::<String>()))
            .collect::<Vec<_>>();
        let query = if tokens.is_empty() {
            "\"\"".to_owned()
        } else {
            tokens.join(" OR ")
        };
        if op == "titles" {
            let threads = q.get("threads").cloned().unwrap_or_else(|| json!([]));
            if !threads
                .as_array()
                .is_some_and(|ids| ids.len() <= 160 && ids.iter().all(Value::is_i64))
            {
                return Err(invalid());
            }
            // Look beyond the visible history. Untitled transcripts are
            // identified by the same first visible line used by the UI.
            let mut stmt = db.prepare(
                "WITH matches AS (
                  SELECT DISTINCT coalesce(r.parent,r.id) AS root
                  FROM terms JOIN records r ON r.id=terms.rowid
                  WHERE terms MATCH ? AND r.removed=0 ORDER BY root DESC LIMIT 160
                ) SELECT id,parent,kind,body,wall,elapsed,removed,
                    (SELECT substr(body,1,160) FROM records p
                     WHERE p.parent=s.id AND p.removed=0 ORDER BY p.typed,p.elapsed,p.wall,p.id LIMIT 1),
                    (SELECT count(*) FROM marks JOIN records p ON p.id=marks.phrase WHERE p.parent=s.id)
                  FROM records s WHERE id IN (SELECT root FROM matches UNION SELECT value FROM json_each(?))
                  AND kind='session' AND closed=1 ORDER BY id DESC")?;
            let rows = stmt
                .query_map(params![query, threads.to_string()], |row| {
                    let mut value = record(row)?;
                    value["markCount"] = json!(row.get::<_, i64>(8)?);
                    Ok(value)
                })?
                .collect::<Result<Vec<_>>>()?;
            return Ok(json!({"rows":rows}));
        }
        let person = q.get("withPerson").and_then(Value::as_str);
        // Restrict both indexed and fallback candidates before applying the
        // library limits. Within one transcript keep every indexed hit, even
        // when the same word occurs hundreds of times. Fuzzy fallback stays bounded.
        let thread = match q.get("id") {
            Some(value) => value.as_i64().filter(|n| *n >= 0).ok_or_else(invalid)?,
            None => 0,
        };
        let mut stmt = db.prepare(
            "WITH scoped AS (
            SELECT id FROM records WHERE (?4=0 OR parent=?4)
              AND (?3 IS NULL OR coalesce(parent,id) IN (SELECT thread FROM people WHERE name=?3))
          ), exact AS (
            SELECT rowid FROM terms WHERE terms MATCH ?1 AND ((?3 IS NULL AND ?4=0) OR rowid IN scoped)
              AND (?2=0 OR rowid IN (SELECT phrase FROM marks))
              ORDER BY rowid DESC LIMIT CASE WHEN ?4=0 THEN 160 ELSE -1 END
          ), recent AS (
            SELECT id FROM records WHERE removed=0 AND body<>'' AND ?2=0 AND ((?3 IS NULL AND ?4=0) OR id IN scoped) ORDER BY id DESC LIMIT 240
          ), marked AS (
            SELECT phrase FROM marks WHERE ?2=1 AND ((?3 IS NULL AND ?4=0) OR phrase IN scoped) ORDER BY phrase DESC LIMIT 240
          ) SELECT id,parent,CASE WHEN typed=1 THEN 'note' ELSE kind END,body,wall,elapsed,removed,
                (SELECT nullif(substr(s.body,1,120),'') FROM records s WHERE s.id=r.parent),
                id IN (SELECT phrase FROM marks)
            FROM records r
            WHERE removed=0 AND id IN (SELECT rowid FROM exact UNION SELECT id FROM recent UNION SELECT phrase FROM marked)
            ORDER BY id DESC",
        )?;
        let rows = stmt
            .query_map(params![query, op == "bookmarks", person, thread], |row| {
                let mut value = record(row)?;
                value["bookmarked"] = json!(row.get::<_, bool>(8)?);
                Ok(value)
            })?
            .collect::<Result<Vec<_>>>()?;
        return Ok(json!({"rows":rows}));
    }

    let tx = db.transaction()?;
    let changed = match op {
        "note" | "session" if id==0 && wall>0 && (op=="session" || !body.is_empty()) =>
            tx.execute("INSERT INTO records(kind,body,wall) VALUES(?,?,?)",params![op,body,wall])?,
        "phrase" | "note" if id>0 && !body.is_empty() && wall>0 =>
            tx.execute("INSERT INTO records(parent,kind,body,wall,elapsed,typed)
               SELECT id,'phrase',?,?,?,? FROM records WHERE id=? AND kind='session' AND closed=0",
               params![body,wall,elapsed,op=="note",id])?,
        "mark" => tx.execute("INSERT INTO marks(phrase)
             SELECT id FROM records WHERE id=? AND kind='phrase' AND typed=0 AND removed=0",[id])?,
        "unmark" => tx.execute("DELETE FROM marks WHERE phrase=?",[id])?,
        "edit" if !body.is_empty() => tx.execute(
            "UPDATE records SET body=? WHERE id=? AND kind<>'session' AND removed=0",params![body,id])?,
        "stop" => tx.execute("UPDATE records SET closed=1,elapsed=max(elapsed,?) WHERE id=? AND kind='session' AND closed=0",params![elapsed,id])?,
        "rename" => tx.execute("UPDATE records SET body=? WHERE id=? AND kind='session'",params![body,id])?,
        "redact" => tx.execute("UPDATE records SET body='',removed=1 WHERE id=? AND kind<>'session' AND removed=0",[id])?,
        "delete" => tx.execute("DELETE FROM records WHERE id=? AND parent IS NULL",[id])?,
        _ => return Err(invalid())
    };
    if changed != 1 {
        return Err(invalid());
    }
    let new_id = tx.last_insert_rowid();
    if captured {
        tx.execute("INSERT INTO captured_phrases(phrase) VALUES(?)", [new_id])?;
    }
    tx.commit()?;
    if matches!(op, "stop" | "delete") {
        agent::end_live(id);
    }
    Ok(json!({"id":new_id}))
}

static STORE: Mutex<Option<Connection>> = Mutex::new(None);

/// # Safety
/// path must be NUL terminated and key must point to exactly 32 readable bytes.
#[no_mangle]
pub unsafe extern "C" fn st_history_open(
    path: *const c_char,
    key: *const u8,
    create: bool,
) -> bool {
    let Ok(mut slot) = STORE.lock() else {
        return false;
    };
    agent::revoke();
    *slot = None;
    if key.is_null() || path.is_null() {
        return false;
    }
    let Ok(path) = CStr::from_ptr(path).to_str() else {
        return false;
    };
    *slot = open(Path::new(path), &*key.cast::<[u8; 32]>(), create).ok();
    slot.is_some()
}

/// # Safety
/// input is borrowed UTF-8 JSON. Free a non-null result once with st_free.
#[no_mangle]
pub unsafe extern "C" fn st_history(input: *const c_char) -> *mut c_char {
    let result = (|| {
        let q: Value = serde_json::from_slice(CStr::from_ptr(input).to_bytes()).ok()?;
        let mut slot = STORE.lock().ok()?;
        let value = run(slot.as_mut()?, &q).ok()?;
        CString::new(value.to_string()).ok()
    })();
    result.map_or(std::ptr::null_mut(), CString::into_raw)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn has_body_copy(db: &Connection) -> Result<bool> {
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM sqlite_schema WHERE name='terms_content')",
            [],
            |r| r.get(0),
        )
    }

    const OLD_INDEX: &str = "
CREATE VIRTUAL TABLE terms USING fts5(body,tokenize='unicode61 remove_diacritics 2');
INSERT INTO terms(terms,rank) VALUES('secure-delete',1);
CREATE TRIGGER added AFTER INSERT ON records WHEN new.body<>'' BEGIN
 INSERT INTO terms(rowid,body) VALUES(new.id,new.body);
END;
CREATE TRIGGER revised AFTER UPDATE OF body,removed ON records BEGIN
 DELETE FROM terms WHERE rowid=old.id;
 INSERT INTO terms(rowid,body) SELECT new.id,new.body WHERE new.removed=0 AND new.body<>'';
END;
CREATE TRIGGER erased AFTER DELETE ON records BEGIN
 DELETE FROM terms WHERE rowid=old.id;
END;";

    #[test]
    fn migrate_search_index_once() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        for version in 1..=2 {
            let path = dir.path().join(format!("v{version}"));
            let key = [63; 32];
            let db = connect(&path, &key, true)?;
            db.execute_batch(RECORDS_V1)?;
            if version == 2 {
                db.execute_batch(ADD_TYPED)?;
            }
            db.execute_batch(OLD_INDEX)?;
            db.execute_batch(
                "BEGIN;
                 INSERT INTO records(kind,body,wall) VALUES('session','',1);
                 WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<900)
                 INSERT INTO records(kind,parent,body,wall,elapsed)
                   SELECT 'phrase',1,'Café at the lighthouse, temporary landing and passenger maps for the new ferry route '||x,x+1,x*8000 FROM n;
                 INSERT INTO records(kind,parent,body,wall,removed) VALUES('phrase',1,'excluded',902,1);
                 UPDATE records SET body='',removed=1 WHERE id=2;
                 COMMIT;"
            )?;
            let used = |db: &Connection| -> Result<i64> {
                db.query_row(
                    "SELECT (page_count-freelist_count)*page_size
                     FROM pragma_page_count,pragma_freelist_count,pragma_page_size",
                    [],
                    |r| r.get(0),
                )
            };
            let count = |db: &Connection, term: &str| -> Result<i64> {
                db.query_row(
                    "SELECT count(*) FROM terms WHERE terms MATCH ?",
                    [term],
                    |r| r.get(0),
                )
            };
            assert!(has_body_copy(&db)?);
            let before = used(&db)?;
            drop(db);
            let mut db = open(&path, &key, false)?;
            let after = used(&db)?;
            println!("v{version} SQLCipher used bytes {before} -> {after}");
            assert!(after < before);
            assert!(!has_body_copy(&db)?);
            assert_eq!(count(&db, "cafe AND light*")?, 899);
            assert_eq!(count(&db, "excluded")?, 0);
            assert_eq!(
                db.query_row("SELECT count(*) FROM records", [], |r| r.get::<_, i64>(0))?,
                902
            );
            assert_eq!(
                db.query_row(
                    "SELECT v FROM terms_config WHERE k='secure-delete'",
                    [],
                    |r| r.get::<_, i64>(0)
                )?,
                1
            );
            assert_eq!(
                db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))?,
                3
            );
            let changes = db.total_changes();
            setup_history(&mut db, false)?;
            assert_eq!(db.total_changes(), changes);
            drop(db);
            let db = open(&path, &key, false)?;
            db.execute_batch(
                "UPDATE records SET body='sunrise' WHERE id=1;
               UPDATE records SET body='replacement' WHERE id=3;
               UPDATE records SET body='',removed=1 WHERE id=4;
               INSERT INTO terms(terms,rank) VALUES('integrity-check',1);",
            )?;
            assert_eq!(count(&db, "ferry")?, 897);
            assert_eq!(count(&db, "sunrise OR replacement")?, 2);
            db.execute_batch(
                "DELETE FROM records WHERE id=1;
               INSERT INTO terms(terms,rank) VALUES('integrity-check',1);",
            )?;
            assert_eq!(count(&db, "sunrise OR replacement OR ferry")?, 0);
        }
        Ok(())
    }

    #[test]
    fn failed_index_upgrade_rolls_back() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = connect(&dir.path().join("fail"), &[56; 32], true)?;
        db.execute_batch(RECORDS_V1)?;
        db.execute_batch(OLD_INDEX)?;
        db.execute_batch(
            "INSERT INTO records(kind,body,wall) VALUES('note','sunrise',1);
                          CREATE TABLE searchable_records(dummy);",
        )?;
        assert!(setup_history(&mut db, false).is_err());
        assert!(has_body_copy(&db)?);
        assert_eq!(
            db.query_row("PRAGMA user_version", [], |r| r.get::<_, i64>(0))?,
            1
        );
        db.execute_batch("UPDATE records SET body='sunset' WHERE id=1;")?;
        assert_eq!(
            db.query_row(
                "SELECT body FROM terms WHERE terms MATCH 'sunset'",
                [],
                |r| r.get::<_, String>(0)
            )?,
            "sunset"
        );
        db.execute_batch("DROP TABLE searchable_records;")?;
        setup_history(&mut db, false)?;
        assert!(!has_body_copy(&db)?);
        Ok(())
    }

    #[test]
    fn sync_is_scoped_idempotent_and_final() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(&dir.path().join("history"), &[8; 32], true)?;
        run(&mut db, &json!({"op":"session","unixMS":1}))?;
        run(
            &mut db,
            &json!({"op":"phrase","unixMS":2,"id":1,"captured":true,"text":"before"}),
        )?;
        run(
            &mut db,
            &json!({"op":"note","unixMS":3,"id":1,"text":"personal"}),
        )?;
        let source = json!({"op":"deliverySource","id":2});
        assert_eq!(run(&mut db, &source)?["rows"][0]["text"], "before");
        assert_eq!(
            run(&mut db, &json!({"op":"deliverySource","id":3}))?["rows"],
            json!([])
        );
        let edit = json!({"op":"syncCorrection","id":2,"text":"after"});
        let remove = json!({"op":"syncRedaction","id":2});
        assert_eq!(run(&mut db, &edit)?["id"], 1);
        assert_eq!(run(&mut db, &edit)?["id"], Value::Null);
        for id in [1, 3, 99] {
            assert!(run(&mut db, &json!({"op":"syncRedaction","id":id}))?["id"].is_null());
        }
        assert_eq!(run(&mut db, &remove)?["id"], 1);
        assert_eq!(run(&mut db, &source)?["rows"], json!([]));
        assert!(run(&mut db, &edit)?["id"].is_null());
        assert!(run(&mut db, &remove)?["id"].is_null());
        assert_eq!(
            db.query_row(
                "SELECT count(*) FROM terms WHERE terms MATCH 'before OR after'",
                [],
                |r| r.get::<_, i64>(0)
            )?,
            0
        );
        run(&mut db, &json!({"op":"delete","id":1}))?;
        assert!(run(&mut db, &edit)?["id"].is_null());
        Ok(())
    }

    #[test]
    fn selection_checks_unicode_and_rolls_back_stale_edges() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(&dir.path().join("selection"), &[18; 32], true)?;
        run(
            &mut db,
            &json!({"op":"import","text":"Test","ms":900,"unixMS":1,
            "lines":[{"text":"one secret","ms":10},{"text":"middle","ms":20},
                     {"text":"éclair three","ms":30}]}),
        )?;
        let mut cut = json!({"op":"redactSelection","id":1,"lines":[
            {"id":2,"text":"one secret","ms":10,"start":4,"end":10},
            {"id":3,"text":"middle","ms":20,"start":0,"end":6},
            {"id":4,"text":"éclair three","ms":30,"start":0,"end":1}
        ]});
        assert!(run(&mut db, &cut).is_err());
        cut["lines"][2]["end"] = json!(7);
        cut["lines"][2]["text"] = json!("changed three");
        assert!(run(&mut db, &cut).is_err());
        cut["lines"][2]["text"] = json!("éclair three");
        run(&mut db, &cut)?;
        assert!(run(&mut db, &cut).is_err());
        let rows = run(&mut db, &json!({"op":"snapshot","id":1}))?;
        assert_eq!(rows["rows"][0]["text"], "one");
        assert_eq!(rows["rows"][1]["removed"], true);
        assert_eq!(rows["rows"][2]["text"], "three");
        assert_eq!(rows["rows"][2]["ms"], 30);
        for word in ["secret", "middle", "éclair"] {
            assert_eq!(
                db.query_row(
                    "SELECT count(*) FROM terms WHERE terms MATCH ?",
                    [word],
                    |r| r.get::<_, i64>(0)
                )?,
                0
            );
        }
        Ok(())
    }

    #[test]
    fn range_review_is_atomic_scoped_and_final() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(&dir.path().join("cut"), &[26; 32], true)?;
        run(&mut db, &json!({"op":"session","text":"Test","unixMS":1}))?;
        for word in ["keep", "remove", "last"] {
            run(
                &mut db,
                &json!({"op":"phrase","id":1,"text":word,"ms":500,"unixMS":501,"captured":true}),
            )?;
        }
        let first = json!({"id":3,"text":"remove","ms":500});
        let last = json!({"id":4,"text":"last","ms":500});
        let cut = json!({"op":"redactRange","id":1,"lines":[first,last]});
        assert!(run(&mut db, &cut).is_err());
        run(&mut db, &json!({"op":"stop","id":1,"ms":1000}))?;
        let other = run(
            &mut db,
            &json!({"op":"import","text":"Other","ms":1000,"unixMS":1,
            "lines":[{"text":"other","ms":900}]}),
        )?;
        let foreign = run(&mut db, &json!({"op":"snapshot","id":other["id"]}))?["rows"][0].clone();
        for invalid in [
            first.clone(),
            foreign,
            json!({"id":4,"text":"stale","ms":500}),
        ] {
            assert!(run(
                &mut db,
                &json!({"op":"redactRange","id":1,"lines":[first,invalid]})
            )
            .is_err());
            assert_eq!(
                db.query_row(
                    "SELECT rowid FROM terms WHERE terms MATCH 'remove'",
                    [],
                    |r| r.get::<_, i64>(0)
                )?,
                3
            );
        }
        let edit = json!({"op":"editSaved","id":1,"text":"updated","lines":[last]});
        run(&mut db, &edit)?;
        assert!(run(&mut db, &cut).is_err());
        let mut reviewed = cut.clone();
        reviewed["lines"][1]["text"] = json!("updated");
        run(&mut db, &reviewed)?;
        assert!(run(&mut db, &reviewed).is_err());
        for word in ["updated", "remove"] {
            assert_eq!(
                db.query_row(
                    "SELECT count(*) FROM terms WHERE terms MATCH ?",
                    [word],
                    |r| r.get::<_, i64>(0)
                )?,
                0
            );
        }
        run(
            &mut db,
            &json!({"op":"syncCorrection","id":3,"text":"stale"}),
        )?;
        let rows = run(&mut db, &json!({"op":"snapshot","id":1}))?;
        assert_eq!(rows["rows"][0]["text"], "keep");
        assert_eq!(rows["rows"][1]["text"], "");
        assert_eq!(rows["rows"][2]["removed"], true);
        Ok(())
    }

    #[test]
    fn live_and_saved_snapshots_include_only_the_selected_transcript() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(&dir.path().join("snapshot"), &[13; 32], true)?;
        for title in ["First", "Other"] {
            run(&mut db, &json!({"op":"session","text":title,"unixMS":1000}))?;
        }
        for (id, ms, text) in [(1, 50, "later"), (2, 40, "other"), (1, 30, "earlier")] {
            run(
                &mut db,
                &json!({"op":"phrase","id":id,"text":text,"ms":ms,"unixMS":1000+ms}),
            )?;
        }
        let request = json!({"op":"snapshot","id":1});
        let live = run(&mut db, &request)?;
        assert_eq!(live["rows"].as_array().unwrap().len(), 2);
        assert_eq!(live["rows"][0]["text"], "earlier");
        assert_eq!(live["rows"][1]["text"], "later");
        run(&mut db, &json!({"op":"stop","id":1,"ms":100}))?;
        assert_eq!(run(&mut db, &request)?, live);
        run(&mut db, &json!({"op":"redact","id":3}))?;
        let saved = run(&mut db, &request)?;
        assert!(!saved.to_string().contains("later"));
        assert_eq!(saved["rows"][1]["removed"], true);
        Ok(())
    }

    #[test]
    fn imported_speech_is_atomic_finished_searchable_and_shareable() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(&dir.path().join("import"), &[23; 32], true)?;
        let mut q = json!({"op":"import","unixMS":10000,"ms":5000,"text":"Review",
            "lines":[{"text":"lighthouse","ms":420},{"text":"moonlight","ms":100}]});
        assert!(run(&mut db, &q).is_err());
        assert_eq!(run(&mut db, &json!({"op":"page"}))?["rows"], json!([]));
        q["lines"][1]["ms"] = json!(4300);
        let id = run(&mut db, &q)?["id"].clone();
        let result = run(&mut db, &json!({"op":"search","text":"moonlight"}))?;
        let line = &result["rows"][0];
        assert_eq!(line["parent"], id);
        assert_eq!(line["ms"], 4300);
        assert_eq!(line["unixMS"], 14300);
        assert_eq!(
            run(
                &mut db,
                &json!({"op":"matchesPhrase","id":line["id"],"text":"moonlight"})
            )?["id"],
            line["id"]
        );
        assert!(run(
            &mut db,
            &json!({"op":"phrase","id":id,"text":"later","unixMS":17000})
        )
        .is_err());
        run(&mut db, &json!({"op":"deleteSelected","threads":[id]}))?;
        assert_eq!(
            run(&mut db, &json!({"op":"search","text":"moonlight"}))?["rows"],
            json!([])
        );
        Ok(())
    }

    #[test]
    fn selected_delete_is_atomic_and_only_removes_closed_transcripts() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(&dir.path().join("selection"), &[21; 32], true)?;
        for wall in 1..=4 {
            let id = run(&mut db, &json!({"op":"session","unixMS":wall}))?["id"].clone();
            run(
                &mut db,
                &json!({"op":"phrase","id":id,"text":"lighthouse","unixMS":wall}),
            )?;
            if wall < 4 {
                run(&mut db, &json!({"op":"stop","id":id}))?;
            }
        }
        run(&mut db, &json!({"op":"note","text":"legacy","unixMS":5}))?;
        for ids in [
            json!([]),
            json!([1, 1]),
            json!([1, 2]),
            json!([1, 7]),
            json!([1, 9]),
            json!([1, 200]),
        ] {
            assert!(run(&mut db, &json!({"op":"deleteSelected","threads":ids})).is_err());
        }
        run(&mut db, &json!({"op":"deleteSelected","threads":[5,1]}))?;
        let kept = db
            .prepare("SELECT id FROM records ORDER BY id")?
            .query_map([], |r| r.get::<_, i64>(0))?
            .collect::<Result<Vec<_>>>()?;
        assert_eq!(kept, [3, 4, 7, 8, 9]);
        let indexed: i64 = db.query_row(
            "SELECT count(*) FROM terms WHERE terms MATCH 'lighthouse'",
            [],
            |r| r.get(0),
        )?;
        assert_eq!(indexed, 2);
        Ok(())
    }

    #[test]
    fn cleanup_requires_exact_preview_and_preserves_open_and_boundary() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(&dir.path().join("cleanup"), &[23; 32], true)?;
        for wall in [1, 2, 10] {
            let id = run(&mut db, &json!({"op":"session","unixMS":wall}))?["id"].clone();
            run(
                &mut db,
                &json!({"op":"phrase","id":id,"text":"oldphrase","unixMS":wall}),
            )?;
            if wall != 2 {
                run(&mut db, &json!({"op":"stop","id":id}))?;
            }
        }
        run(&mut db, &json!({"op":"note","text":"legacy","unixMS":1}))?;
        run(
            &mut db,
            &json!({"op":"setPeople","id":1,"names":["Example"]}),
        )?;
        let preview = json!({"op":"previewCleanup","before":10});
        assert_eq!(run(&mut db, &preview)?["threads"], json!([1]));
        assert!(run(&mut db, &json!({"op":"deletePreview","threads":[1]})).is_err());
        let stale = json!({"op":"deletePreview","before":10,"threads":[1]});
        run(&mut db, &json!({"op":"stop","id":3}))?;
        assert!(run(&mut db, &stale).is_err());
        assert_eq!(run(&mut db, &preview)?["threads"], json!([1, 3]));
        run(
            &mut db,
            &json!({"op":"deletePreview","before":10,"threads":[1,3]}),
        )?;
        assert_eq!(
            db.query_row("SELECT count(*) FROM people", [], |r| r.get::<_, i64>(0))?,
            0
        );
        assert_eq!(
            db.query_row("SELECT count(*) FROM records", [], |r| r.get::<_, i64>(0))?,
            3
        );
        assert_eq!(
            db.query_row(
                "SELECT count(*) FROM terms WHERE terms MATCH 'oldphrase'",
                [],
                |r| r.get::<_, i64>(0),
            )?,
            1
        );
        Ok(())
    }

    #[test]
    fn open_transcript_search_keeps_all_indexed_matches() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(&dir.path().join("search"), &[23; 32], true)?;
        run(&mut db, &json!({"op":"session","unixMS":1}))?;
        db.execute_batch("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<900)
            INSERT INTO records(kind,parent,body,wall,elapsed) SELECT 'phrase',1,'ferry landing',x+1,x*8000 FROM n;")?;
        let scoped = run(&mut db, &json!({"op":"search","id":1,"text":"ferry"}))?;
        assert_eq!(scoped["rows"].as_array().unwrap().len(), 900);
        assert_eq!(scoped["rows"][899]["id"], 2);
        let global = run(&mut db, &json!({"op":"search","text":"ferry"}))?;
        assert!(global["rows"].as_array().unwrap().len() <= 400);
        Ok(())
    }

    #[test]
    fn private_people_follow_threads_and_filter_before_limits() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("history");
        let mut db = open(&path, &[31; 32], true)?;
        run(&mut db, &json!({"op":"session","unixMS":1}))?;
        run(
            &mut db,
            &json!({"op":"phrase","id":1,"text":"morning ferry","unixMS":2}),
        )?;
        run(&mut db, &json!({"op":"mark","id":2}))?;
        let names = json!(["Sample Person", "Example Reader"]);
        run(&mut db, &json!({"op":"setPeople","id":1,"names":names}))?;
        for invalid in [
            json!(["Sample", "sample"]),
            json!(["A", ""]),
            json!(["\u{0}"]),
            json!([7]),
        ] {
            assert!(run(&mut db, &json!({"op":"setPeople","id":1,"names":invalid})).is_err());
        }
        assert!(run(&mut db, &json!({"op":"setPeople","id":2,"names":names})).is_err());
        run(&mut db, &json!({"op":"stop","id":1}))?;
        drop(db);
        assert!(!std::fs::read(&path)
            .unwrap()
            .windows(13)
            .any(|w| w == b"Sample Person"));
        let mut db = open(&path, &[31; 32], false)?;
        assert_eq!(
            run(&mut db, &json!({"op":"page"}))?["rows"][0]["people"],
            names
        );
        db.execute_batch("WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<300)
            INSERT INTO records(kind,body,wall,closed) SELECT 'session','morning ferry',x+3,1 FROM n;")?;
        let got = run(
            &mut db,
            &json!({"op":"titles","text":"sp er","threads":[1]}),
        )?;
        assert_eq!(got["rows"][0]["id"], 1);
        assert_eq!(got["rows"][0]["markCount"], 1);
        for text in ["", "ferry"] {
            let scoped = run(&mut db, &json!({"op":"search","id":1,"text":text}))?;
            assert_eq!(scoped["rows"].as_array().unwrap().len(), 1);
            assert_eq!(scoped["rows"][0]["id"], 2);
            let unrelated = run(
                &mut db,
                &json!({"op":"search","id":1,"text":text,"withPerson":"Absent"}),
            )?;
            assert!(unrelated["rows"].as_array().unwrap().is_empty());
        }
        assert!(run(&mut db, &json!({"op":"search","id":-1})).is_err());
        for op in ["search", "bookmarks"] {
            for text in ["", "ferry"] {
                let scoped = run(
                    &mut db,
                    &json!({"op":op,"text":text,"withPerson":"Sample Person"}),
                )?;
                assert_eq!(scoped["rows"].as_array().unwrap().len(), 1);
                assert_eq!(scoped["rows"][0]["id"], 2);
            }
        }
        run(
            &mut db,
            &json!({"op":"setPeople","id":1,"names":["Example Reader"]}),
        )?;
        assert_eq!(
            run(&mut db, &json!({"op":"people"}))?["labels"]["1"],
            json!(["Example Reader"])
        );
        run(&mut db, &json!({"op":"delete","id":1}))?;
        assert_eq!(run(&mut db, &json!({"op":"people"}))?["labels"], json!({}));
        Ok(())
    }

    #[test]
    fn marks_follow_corrections_and_disappear_on_redaction_or_delete() -> Result<()> {
        let path = std::env::temp_dir().join(format!("steno-marks-{}.sqlite3", std::process::id()));
        let key = [47; 32];
        let mut db = open(&path, &key, true)?;
        run(&mut db, &json!({"op":"session","unixMS":100}))?;
        run(
            &mut db,
            &json!({"op":"note","id":1,"text":"link","unixMS":110}),
        )?;
        for word in ["one", "two"] {
            run(
                &mut db,
                &json!({"op":"phrase","id":1,"text":word,"unixMS":120}),
            )?;
        }
        for id in [1, 2, 7] {
            assert!(run(&mut db, &json!({"op":"mark","id":id})).is_err());
        }
        for id in [3, 4] {
            run(&mut db, &json!({"op":"mark","id":id}))?;
        }
        run(&mut db, &json!({"op":"unmark","id":4}))?;
        run(&mut db, &json!({"op":"mark","id":4}))?;
        drop(db);
        let mut db = open(&path, &key, false)?;
        assert_eq!(
            run(&mut db, &json!({"op":"page"}))?["rows"][0]["markCount"],
            2
        );
        run(&mut db, &json!({"op":"edit","id":3,"text":"changed"}))?;
        let marks = json!({"op":"marks","id":1});
        assert_eq!(run(&mut db, &marks)?["rows"][0]["text"], "changed");
        run(&mut db, &json!({"op":"redact","id":3}))?;
        assert!(run(&mut db, &json!({"op":"mark","id":3})).is_err());
        assert_eq!(run(&mut db, &marks)?["rows"].as_array().unwrap().len(), 1);
        run(&mut db, &json!({"op":"delete","id":1}))?;
        assert_eq!(
            db.query_row("SELECT count(*) FROM marks", [], |r| r.get::<_, i64>(0))?,
            0
        );
        drop(db);
        std::fs::remove_file(path).unwrap();
        Ok(())
    }

    #[test]
    fn older_titles_and_bookmarks_respect_redaction() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let mut db = open(&dir.path().join("history"), &[9; 32], true)?;
        run(&mut db, &json!({"op":"session","unixMS":10}))?;
        run(
            &mut db,
            &json!({"op":"phrase","id":1,"text":"Orchard path","unixMS":11}),
        )?;
        run(&mut db, &json!({"op":"mark","id":2}))?;
        run(&mut db, &json!({"op":"stop","id":1}))?;
        db.execute_batch(
            "WITH RECURSIVE numbers(n) AS (VALUES(1) UNION ALL
            SELECT n+1 FROM numbers WHERE n<300) INSERT INTO records(kind,body,wall,closed)
            SELECT 'session','Unrelated',20+n,1 FROM numbers",
        )?;
        let titles = json!({"op":"titles","text":"orch"});
        assert_eq!(run(&mut db, &titles)?["rows"][0]["preview"], "Orchard path");
        run(
            &mut db,
            &json!({"op":"rename","id":1,"text":"November walk"}),
        )?;
        let named = run(&mut db, &json!({"op":"titles","text":"Novem"}))?;
        assert_eq!(named["rows"][0]["id"], 1);
        let marks = json!({"op":"bookmarks","text":""});
        let results = run(&mut db, &marks)?;
        assert_eq!(results["rows"].as_array().unwrap().len(), 1);
        assert_eq!(results["rows"][0]["preview"], "November walk");
        assert_eq!(results["rows"][0]["bookmarked"], true);
        run(&mut db, &json!({"op":"redact","id":2}))?;
        assert_eq!(run(&mut db, &marks)?["rows"], json!([]));
        assert_eq!(run(&mut db, &titles)?["rows"], json!([]));
        Ok(())
    }

    #[test]
    fn meeting_sources_and_onset_pagination() -> Result<()> {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("meeting");
        let mut db = open(&path, &[21; 32], true)?;
        run(
            &mut db,
            &json!({"op":"session","unixMS":1,"text":"Meeting"}),
        )?;
        assert!(run(
            &mut db,
            &json!({"op":"phrase","unixMS":2,"id":1,"text":"No","source":"Microphone"})
        )
        .is_err());
        // Delivery order differs from speech order and several onsets tie at the page boundary.
        for i in 0..60 {
            let ms = (i * 19 % 60) / 5;
            run(
                &mut db,
                &json!({"op":"phrase","id":1,"text":format!("Word {i}"),"unixMS":ms+1,"ms":ms,"captured":true}),
            )?;
        }
        assert_eq!(
            db.query_row("SELECT count(*) FROM phrase_sources", [], |r| r
                .get::<_, i64>(0))?,
            0
        );
        // Emulate one row written by a pre-upgrade build.
        db.execute_batch(
            "DELETE FROM captured_phrases WHERE phrase=3;
            INSERT INTO phrase_sources VALUES(3,'Meeting audio');",
        )?;
        run(&mut db, &json!({"op":"stop","id":1}))?;
        drop(db);
        let mut db = open(&path, &[21; 32], false)?;
        let first = run(&mut db, &json!({"op":"page","id":1}))?;
        let more = run(
            &mut db,
            &json!({"op":"page","id":1,"before":first["rows"][50]["id"]}),
        )?;
        let mut prior = (i64::MAX, i64::MAX);
        let mut count = 0;
        for page in [first, more] {
            for row in page["rows"].as_array().unwrap() {
                let id = row["id"].as_i64().unwrap();
                let key = (row["ms"].as_i64().unwrap(), id);
                assert!(key < prior);
                assert!(row.get("source").is_none());
                count += 1;
                prior = key;
            }
        }
        assert_eq!(count, 60);
        assert_eq!(
            run(
                &mut db,
                &json!({"op":"syncCorrection","id":3,"text":"Revised"})
            )?["id"],
            1
        );
        let hits = run(&mut db, &json!({"op":"search","text":"Revised"}))?;
        assert!(hits["rows"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["text"] == "Revised" && r.get("source").is_none()));
        run(&mut db, &json!({"op":"delete","id":1}))?;
        assert_eq!(
            db.query_row("SELECT count(*) FROM phrase_sources", [], |r| r
                .get::<_, i64>(0))?,
            0
        );
        Ok(())
    }

    #[test]
    fn transcript_note_and_corrections() -> Result<()> {
        let path = std::env::temp_dir().join(format!("steno-edits-{}.sqlite3", std::process::id()));
        let key = [94; 32];
        let mut db = open(&path, &key, true)?;
        run(&mut db, &json!({"op":"note","text":"loose","unixMS":90}))?;
        run(&mut db, &json!({"op":"session","unixMS":100}))?;
        let typed = json!({"op":"note","id":2,"text":"WrongWord","ms":30,"unixMS":130});
        run(&mut db, &typed)?;
        run(
            &mut db,
            &json!({"op":"phrase","id":2,"text":"Earlier","ms":10,"unixMS":110}),
        )?;
        run(&mut db, &json!({"op":"stop","id":2,"ms":40}))?;
        assert!(run(&mut db, &typed).is_err());
        let edit = json!({"op":"edit","id":3,"text":"Corrected"});
        run(&mut db, &edit)?;
        run(&mut db, &json!({"op":"edit","id":4,"text":"Opening"}))?;
        drop(db);
        let mut db = open(&path, &key, false)?;
        let page = json!({"op":"page"});
        assert_eq!(run(&mut db, &page)?["rows"][0]["preview"], "Opening");
        let children = run(&mut db, &json!({"op":"page","id":2}))?;
        assert_eq!(
            children["rows"][0],
            json!({"id":3,"parent":2,"kind":"note","text":"Corrected",
            "unixMS":130,"ms":30,"removed":false,"preview":null})
        );
        let hits = |db: &Connection, word: &str| {
            db.query_row(
                "SELECT count(*) FROM terms WHERE terms MATCH ?",
                [word],
                |r| r.get::<_, i64>(0),
            )
        };
        assert_eq!(hits(&db, "WrongWord OR Earlier")?, 0);
        assert_eq!(hits(&db, "Corrected OR Opening")?, 2);
        run(&mut db, &json!({"op":"redact","id":3}))?;
        assert!(run(&mut db, &edit).is_err());
        assert_eq!(hits(&db, "Corrected")?, 0);
        run(&mut db, &json!({"op":"delete","id":2}))?;
        assert_eq!(hits(&db, "Opening")?, 0);
        assert_eq!(run(&mut db, &page)?["rows"][0]["text"], "loose");
        drop(db);
        std::fs::remove_file(path).unwrap();
        Ok(())
    }
    #[test]
    fn encrypted_reopen_index_and_erasure() -> Result<()> {
        let path = std::env::temp_dir().join(format!(
            "steno-{}-{}.sqlite3",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        let key = [37; 32];
        let mut db = open(&path, &key, true)?;
        let secret = "OrchardSyntheticSecret";
        run(&mut db, &json!({"op":"session","unixMS":101}))?;
        for text in [secret, "Second preview"] {
            run(
                &mut db,
                &json!({"op":"phrase","id":1,"unixMS":201,"ms":100,"text":text}),
            )?;
        }
        run(
            &mut db,
            &json!({"op":"rename","id":1,"text":"Demo meeting"}),
        )?;
        run(&mut db, &json!({"op":"stop","id":1,"ms":125}))?;
        assert!(run(
            &mut db,
            &json!({"op":"phrase","id":1,"unixMS":250,"text":"late"})
        )
        .is_err());
        drop(db);
        let bytes = std::fs::read(&path).unwrap();
        assert!(!bytes.starts_with(b"SQLite format 3"));
        assert!(!bytes.windows(secret.len()).any(|w| w == secret.as_bytes()));
        assert!(open(&path, &[45; 32], false).is_err());
        assert!(open(&path, &key, true).is_err());
        assert_eq!(bytes, std::fs::read(&path).unwrap());
        let mut db = open(&path, &key, false)?;
        let page = json!({"op":"page"});
        assert_eq!(run(&mut db, &page)?["rows"][0]["preview"], secret);
        assert_eq!(run(&mut db, &page)?["rows"][0]["text"], "Demo meeting");
        let count = |db: &Connection| {
            db.query_row(
                "SELECT count(*) FROM terms WHERE terms MATCH 'Orchard*'",
                [],
                |r| r.get::<_, i32>(0),
            )
        };
        assert_eq!(count(&db)?, 1);
        run(&mut db, &json!({"op":"redact","id":2}))?;
        assert_eq!(count(&db)?, 0);
        assert_eq!(run(&mut db, &page)?["rows"][0]["preview"], "Second preview");
        assert!(!run(&mut db, &json!({"op":"search","text":"orchard"}))?
            .to_string()
            .contains(secret));
        for n in 0..260 {
            run(
                &mut db,
                &json!({"op":"note","text":"fixture","unixMS":300+n}),
            )?;
        }
        assert_eq!(run(&mut db, &page)?["rows"].as_array().unwrap().len(), 51);
        assert_eq!(
            run(&mut db, &json!({"op":"page","before":4}))?["rows"][0]["id"],
            1
        );
        assert!(
            run(&mut db, &json!({"op":"search","text":"second"}))?["rows"]
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["id"] == 3)
        );
        run(&mut db, &json!({"op":"delete","id":1}))?;
        assert_eq!(
            db.query_row(
                "SELECT count(*) FROM terms WHERE terms MATCH 'second'",
                [],
                |r| r.get::<_, i32>(0)
            )?,
            0
        );
        drop(db);
        std::fs::remove_file(path).unwrap();
        Ok(())
    }
}
