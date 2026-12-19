//! A fixed audience survives departure. A document references one admission
//! per reader, so removing and inviting a reader again grants no old access.
use super::*;

pub const DEFAULT_DAYS: u64 = 30;
const LEGACY_PAGE: usize = 5;
const SYNC_PAGE: usize = 12;
// Leave room for the JSON wrapper, request ID and continuation cursor.
const PAGE_BYTES: usize = 30 * 1024;

// Membership selects the partition. A room can only narrow it. Each page
// carries a fresh request ID so a delayed reply can't complete a later pass.
#[derive(Clone, Default, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DocumentPage {
    pub after: Option<String>,
    pub room: Option<String>,
    pub request: Option<String>,
}

impl DocumentPage {
    pub fn valid(&self) -> bool {
        self.request.as_deref().is_none_or(valid_id)
            && self.room.as_deref().is_none_or(valid_id)
            && self.after.as_deref().is_none_or(|cursor| {
                valid_cursor(cursor)
                    && self
                        .room
                        .as_deref()
                        .is_none_or(|room| cursor.starts_with(room))
            })
    }

    pub fn limit(&self) -> usize {
        if self.request.is_some() {
            SYNC_PAGE
        } else {
            LEGACY_PAGE
        }
    }

    pub fn frame(&self, phrases: &[Phrase], next: Option<&str>) -> Value {
        // A small phrase should not cost a whole round trip. Large phrases
        // still have to fit one callback. Continue from the last *sent*
        // row, not DynamoDB's last evaluated key, if we hit the byte limit.
        let mut bytes = 0;
        let mut end = phrases.len();
        for (i, row) in phrases.iter().enumerate() {
            bytes += serde_json::to_vec(row).expect("serializable phrase").len() + 1;
            if i > 0 && bytes > PAGE_BYTES {
                end = i;
                break;
            }
        }
        let resume = (end < phrases.len()).then(|| phrases[end - 1].cursor());
        let mut value =
            json!({"type":"documents","phrases":&phrases[..end],"next":resume.as_deref().or(next)});
        if let Some(request) = &self.request {
            value["request"] = json!(request);
        }
        value
    }
}

#[derive(Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Change {
    pub room: String,
    pub id: String,
    pub base: u64,
    #[serde(default)]
    pub deleted: bool,
    pub order: u64,
    pub boxes: BTreeMap<String, String>,
}
impl Change {
    pub fn cursor(&self) -> String {
        format!("{}#{:020}#{}", self.room, self.order, self.id)
    }
    // A retry can arrive after the original commit. Only the same writer's
    // identical sealed receipt counts, never a second edit at the same base.
    pub fn replay(&self, actor: &str, current: &Phrase) -> bool {
        self.room == current.room
            && self.id == current.id
            && self.order == current.order
            && self.base.checked_add(1) == Some(current.revision)
            && self.deleted == current.deleted
            && current.editor == actor
            && self.boxes.get(actor) == Some(&current.sealed)
    }
    pub fn conflict(&self) -> Value {
        json!({"type":"conflict","room":self.room,"id":self.id,"base":self.base})
    }
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Document {
    pub room: String,
    pub recorder: String,
    pub readers: BTreeMap<String, String>,
    pub expires: u64,
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Head {
    pub revision: u64,
    pub order: u64,
    pub redacted: bool,
}

#[derive(Serialize, Deserialize, Clone)]
pub struct Phrase {
    pub room: String,
    pub id: String,
    pub order: u64,
    pub revision: u64,
    pub recorder: String,
    pub editor: String,
    pub readers: Vec<String>,
    pub expires: u64,
    pub sealed: String,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub deleted: bool,
}
impl Phrase {
    pub fn cursor(&self) -> String {
        format!("{}#{:020}#{}", self.room, self.order, self.id)
    }
    pub fn frame(&self) -> Value {
        json!({"type":"phrase","phrase":self})
    }
}

pub fn valid_cursor(s: &str) -> bool {
    let mut parts = s.split('#');
    parts.next().is_some_and(valid_id)
        && parts.next().is_some_and(|n| {
            n.len() == 20 && n.bytes().all(|x| x.is_ascii_digit()) && n.parse::<u64>().is_ok()
        })
        && parts.next().is_some_and(valid_id)
        && parts.next().is_none()
}

impl Workspace {
    pub fn inbox(&self, id: &str) -> Option<String> {
        self.members
            .get(id)
            .map(|m| digest(&format!("documents:{id}:{}:{}", m.key, m.incarnation)))
    }
    pub fn subscribed(&self, id: &str) -> bool {
        self.members.get(id).is_some_and(|m| m.documents)
    }
    pub(super) fn record(
        &mut self,
        id: &str,
        room: &str,
        readers: &[String],
        now: u64,
    ) -> Result<Document> {
        let set: BTreeSet<_> = readers.iter().cloned().collect();
        if !valid_id(room)
            || set.len() != readers.len()
            || set.len() < 2
            || !set.contains(id)
            || self.rooms.contains_key(room)
            || self.rooms.values().any(|r| r.joined.contains(id))
        {
            return Err("roster");
        }
        let mut inboxes = BTreeMap::new();
        for reader in &set {
            inboxes.insert(reader.clone(), self.inbox(reader).ok_or("roster")?);
        }
        let days = self.retention_days.unwrap_or(DEFAULT_DAYS);
        if !(1..=365).contains(&days) {
            return Err("retention");
        }
        let expires = now.checked_add(days * 86400).ok_or("retention")?;
        self.members.get_mut(id).ok_or("roster")?.interrupted = None;
        // Committed atomically with the room, in the existing roster write.
        for peer in set.iter().filter(|reader| reader.as_str() != id) {
            let member = self.members.get_mut(peer).ok_or("roster")?;
            member.received = member.received.saturating_add(1);
        }
        self.rooms.insert(
            room.into(),
            Room {
                readers: set,
                joined: BTreeSet::from([id.into()]),
                recorder: Some(id.into()),
                expires: Some(expires),
            },
        );
        Ok(Document {
            room: room.into(),
            readers: inboxes,
            recorder: id.into(),
            expires,
        })
    }
}

impl Document {
    pub fn authorized(&self, w: &Workspace, id: &str) -> bool {
        self.readers
            .get(id)
            .is_some_and(|k| w.inbox(id).as_ref() == Some(k))
    }

    // No ciphertext arrives from a prior revision. A successful transaction
    // replaces every projection including the recorder's own encrypted copy.
    pub fn advance(
        &self,
        w: &Workspace,
        actor: &str,
        c: &Change,
        prior: Option<&Head>,
        now: u64,
    ) -> Result<Head> {
        if !(1..253_402_300_800_000).contains(&c.order)
            || self.room != c.room
            || self.expires <= now
            || !self.authorized(w, actor)
        {
            return Err("conflict");
        }
        let redacted = c.deleted;
        match prior {
            None if c.base == 0
                && !redacted
                && actor == self.recorder
                && (w.rooms.get(&self.room).is_some_and(|r| {
                    r.recorder.as_deref() == Some(actor)
                        && r.joined.contains(actor)
                        && r.readers.iter().eq(self.readers.keys())
                }) || (w.subscribed(actor)
                    && w.members
                        .get(actor)
                        .and_then(|m| m.interrupted.as_ref())
                        .is_some_and(|(room, end)| {
                            room == &self.room && *end == self.expires
                        }))) => {}
            Some(h) if h.revision == c.base && !h.redacted && h.order == c.order => {}
            _ => return Err("conflict"),
        }
        // A deletion also carries an authenticated replacement to every
        // original inbox. Removed members cannot fetch those inboxes.
        if !c.boxes.keys().eq(self.readers.keys())
            || c.boxes.iter().any(|(id, b)| {
                (!redacted && !self.authorized(w, id))
                    || b.len() > 4096
                    || BASE64.decode(b.as_bytes()).map_or(true, |v| v.len() < 28)
            })
        {
            return Err("conflict");
        }
        Ok(Head {
            order: c.order,
            revision: c.base.checked_add(1).ok_or("conflict")?,
            redacted,
        })
    }

    pub fn projections(&self, editor: &str, c: &Change, h: &Head) -> BTreeMap<String, Phrase> {
        self.readers
            .keys()
            .map(|member| {
                (
                    member.clone(),
                    Phrase {
                        room: self.room.clone(),
                        id: c.id.clone(),
                        recorder: self.recorder.clone(),
                        order: h.order,
                        revision: h.revision,
                        editor: editor.into(),
                        readers: self.readers.keys().cloned().collect(),
                        expires: self.expires,
                        sealed: c.boxes[member].clone(),
                        deleted: h.redacted,
                    },
                )
            })
            .collect()
    }
}
