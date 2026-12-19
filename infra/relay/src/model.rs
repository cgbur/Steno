use data_encoding::{BASE64, HEXLOWER};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, BTreeSet};

#[path = "documents.rs"]
mod documents;
pub use documents::*;

pub const DOCUMENTS_VERSION: u8 = 1;
pub const SCOPED_SYNC_VERSION: u8 = 1;
pub const MAIL_LIFETIME: u64 = 7 * 86400;
const INVITE_LIFETIME: u64 = 24 * 60 * 60;

pub type Result<T> = std::result::Result<T, &'static str>;
pub fn digest(s: &str) -> String {
    HEXLOWER.encode(&Sha256::digest(s.as_bytes()))
}
pub(crate) fn valid_id(s: &str) -> bool {
    s.len() == 64 && HEXLOWER.decode(s.as_bytes()).is_ok()
}
#[derive(Serialize, Deserialize, Clone, Default)]
pub struct Workspace {
    pub version: u64,
    #[serde(skip)]
    pub retention_days: Option<u64>,
    owner: String,
    // Earlier records had a single owner-issued link with a 15-minute expiry.
    #[serde(rename = "invite", skip_serializing_if = "Option::is_none")]
    legacy_invite: Option<(String, u64)>,
    // Each issuer can replace only their own outstanding link.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    invites: BTreeMap<String, (String, u64)>,
    members: BTreeMap<String, Member>,
    rooms: BTreeMap<String, Room>,
}
#[derive(Serialize, Deserialize, Clone)]
struct Member {
    name: String,
    key: String,
    socket: String,
    until: u64,
    #[serde(default)]
    documents: bool,
    // Count only documents this membership was invited to. No list of old
    // documents or reader identities is retained for notification recovery.
    #[serde(default)]
    received: u64,
    // Stable across reconnects, rotated on removal and readmission.
    #[serde(default)]
    incarnation: String,
    // A lost connection ends presence. Remember only the last interrupted
    // document for this admission, so queued writes can drain without rejoining.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    interrupted: Option<(String, u64)>,
}
#[derive(Serialize, Deserialize, Clone, Default)]
struct Room {
    readers: BTreeSet<String>,
    joined: BTreeSet<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    recorder: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    expires: Option<u64>,
}
#[derive(Deserialize)]
#[serde(tag = "action", rename_all = "camelCase", deny_unknown_fields)]
pub enum Action {
    Documents(DocumentPage),
    Record {
        room: String,
        readers: Vec<String>,
    },
    Phrase(Change),
    Sync {
        after: Option<String>,
    },
    Invite {
        digest: String,
    },
    Revoke {
        id: String,
        version: Option<u64>,
    },
    Start {
        room: String,
        readers: Vec<String>,
    },
    Join {
        room: String,
    },
    Leave {
        room: String,
    },
    Send {
        room: String,
        id: String,
        boxes: BTreeMap<String, String>,
    },
    Ack {
        id: String,
    },
}
pub struct Admission {
    pub id: String,
    pub name: String,
    pub key: String,
    pub until: u64,
    pub code: String,
}
pub enum Effect {
    Documents {
        page: DocumentPage,
        subscribed: bool,
    },
    Record(Document),
    Phrase,
    Notify,
    Sync(Option<String>),
    Send(Vec<Packet>),
    Ack(String),
}
#[derive(Clone, Serialize, Deserialize)]
pub struct Packet {
    pub id: String,
    pub room: String,
    pub sender: String,
    pub recipient: String,
    pub sealed: String,
    pub created: u64,
}

impl Workspace {
    fn prepare_invites(&mut self, now: u64) {
        if let Some(invite) = self.legacy_invite.take() {
            self.invites.entry(self.owner.clone()).or_insert(invite);
        }
        self.invites
            .retain(|issuer, (_, end)| *end > now && self.members.contains_key(issuer));
    }
    pub fn connect(
        &mut self,
        socket: &str,
        a: &Admission,
        bootstrap: &str,
        now: u64,
    ) -> Result<()> {
        if socket.is_empty()
            || a.until <= now
            || !valid_id(&a.id)
            || a.name.trim().is_empty()
            || a.name.chars().any(char::is_control)
            || a.name.len() > 100
            || BASE64
                .decode(a.key.as_bytes())
                .map_or(true, |x| x.len() != 32 || x.iter().all(|&b| b == 0))
        {
            return Err("identity");
        }
        let incarnation;
        if let Some(m) = self.members.get_mut(&a.id) {
            incarnation = m.incarnation.clone();
            if m.key != a.key {
                return Err("changed key");
            }
            if m.until <= now {
                self.leave_all(&a.id)
            }
        } else {
            incarnation = digest(&format!("admission:{socket}:{now}:{}", self.version));
            let hash = digest(&a.code);
            if !valid_id(&a.code)
                || self.members.len() >= 8
                || self.members.values().any(|m| m.key == a.key)
            {
                return Err("invite");
            }
            if self.owner.is_empty() && hash == bootstrap {
                self.owner = a.id.clone()
            } else {
                self.prepare_invites(now);
                let issuer = self
                    .invites
                    .iter()
                    .find(|(_, (h, _))| h == &hash)
                    .map(|(id, _)| id.clone())
                    .ok_or("invite")?;
                // Admission and redemption share the existing conditional workspace write.
                self.invites.remove(&issuer);
            }
        }
        self.members.insert(
            a.id.clone(),
            Member {
                name: a.name.clone(),
                key: a.key.clone(),
                socket: socket.into(),
                until: a.until,
                documents: false,
                incarnation,
                received: self.members.get(&a.id).map_or(0, |m| m.received),
                interrupted: self.members.get(&a.id).and_then(|m| m.interrupted.clone()),
            },
        );
        Ok(())
    }
    pub fn actor(&self, socket: &str, now: u64) -> Result<String> {
        self.members
            .iter()
            .find(|(_, m)| !socket.is_empty() && m.socket == socket && m.until > now)
            .map(|(id, _)| id.clone())
            .ok_or("expired")
    }
    fn leave_all(&mut self, id: &str) {
        if let Some((room, until)) = self.rooms.iter().find_map(|(room, r)| {
            if r.recorder.as_deref() == Some(id) {
                Some((room.clone(), r.expires?))
            } else {
                None
            }
        }) {
            if let Some(member) = self.members.get_mut(id) {
                member.interrupted = Some((room, until));
            }
        }
        self.rooms.retain(|_, r| {
            r.joined.remove(id);
            !r.joined.is_empty() && r.recorder.as_deref() != Some(id)
        });
    }
    pub fn disconnect(&mut self, socket: &str) -> bool {
        if let Some((id, m)) = self
            .members
            .iter_mut()
            .find(|(_, m)| !socket.is_empty() && m.socket == socket)
        {
            m.socket.clear();
            m.documents = false;
            let id = id.clone();
            self.leave_all(&id);
            true
        } else {
            false
        }
    }
    pub fn prune(&mut self, now: u64) -> bool {
        let expired: Vec<_> = self
            .members
            .values()
            .filter(|m| m.until <= now && !m.socket.is_empty())
            .map(|m| m.socket.clone())
            .collect();
        for s in &expired {
            self.disconnect(s);
        }
        let mut changed = false;
        for member in self.members.values_mut() {
            if member
                .interrupted
                .as_ref()
                .is_some_and(|(_, end)| *end <= now)
            {
                member.interrupted = None;
                changed = true;
            }
        }
        let old_len = self.rooms.len();
        self.rooms
            .retain(|_, room| room.expires.is_none_or(|until| until > now));
        changed || !expired.is_empty() || old_len != self.rooms.len()
    }
    pub fn live(&self, now: u64) -> impl Iterator<Item = (&String, &str)> {
        self.members
            .iter()
            .filter(move |(_, m)| m.until > now && !m.socket.is_empty())
            .map(|(id, m)| (id, m.socket.as_str()))
    }
    pub fn owner(&self) -> Option<&str> {
        self.members
            .contains_key(&self.owner)
            .then_some(&self.owner)
    }
    pub fn view(&self, id: &str) -> Value {
        let members: Vec<_> = self
            .members
            .iter()
            .map(|(id, m)| json!({"id":id,"name":m.name,"key":m.key}))
            .collect();
        let rooms: Vec<_> = self
            .rooms
            .iter()
            .filter(|(_, r)| {
                r.readers.contains(id) && (r.recorder.is_none() || self.subscribed(id))
            })
            .map(|(room, r)| {
                let mut value = json!({"room":room,"readers":r.readers,"joined":r.joined});
                if let Some(recorder) = &r.recorder {
                    value["recorder"] = json!(recorder);
                }
                value
            })
            .collect();
        let me = self.members.get(id);
        json!({
            "type":"workspace","documents":DOCUMENTS_VERSION,"scopedSync":SCOPED_SYNC_VERSION,
            "recovery":1,"interrupted":me.and_then(|m|m.interrupted.as_ref()).map(|(room,_)| room),
            "sessionUntil":me.map(|m|m.until),"subscribed":self.subscribed(id),
            "received":me.map(|m|m.received),"guardedRemoval":self.owner()==Some(id),
            "retentionDays":self.retention_days.unwrap_or(DEFAULT_DAYS),
            "version":self.version,"me":id,"owner":self.owner()==Some(id),
            "members":members,"rooms":rooms
        })
    }
    pub fn apply(&mut self, id: &str, action: &Action, now: u64) -> Result<Effect> {
        if !self.members.contains_key(id) {
            return Err("forbidden");
        }
        match action {
            Action::Documents(page) if page.valid() => {
                let member = self.members.get_mut(id).ok_or("forbidden")?;
                let subscribed = !member.documents;
                member.documents = true;
                return Ok(Effect::Documents {
                    page: page.clone(),
                    subscribed,
                });
            }
            Action::Record { room, readers } => {
                return self.record(id, room, readers, now).map(Effect::Record)
            }
            Action::Phrase(change) if valid_id(&change.room) && valid_id(&change.id) => {
                return Ok(Effect::Phrase)
            }
            Action::Sync { after } if after.as_deref().is_none_or(valid_id) => {
                return Ok(Effect::Sync(after.clone()))
            }
            Action::Invite { digest } if valid_id(digest) => {
                self.prepare_invites(now);
                if self.invites.values().any(|(h, _)| h == digest) {
                    return Err("duplicate invite");
                }
                self.invites
                    .insert(id.into(), (digest.clone(), now + INVITE_LIFETIME));
            }
            Action::Revoke { id: other, version } if id == self.owner && id != other => {
                // Confirmations apply to the exact roster the owner saw.
                // Never repeat the removal across a new membership or a
                // concurrent change. Return the current roster for review.
                if version.is_some_and(|v| v != self.version) {
                    return Ok(Effect::Sync(None));
                }
                self.members.remove(other).ok_or("unknown")?;
                self.invites.remove(other);
                // Close affected rooms. A replacement needs a fresh roster and fresh keys.
                self.rooms.retain(|_, r| !r.readers.contains(other));
            }
            Action::Start { room, readers } => {
                let set: BTreeSet<_> = readers.iter().cloned().collect();
                if !valid_id(room)
                    || set.len() != readers.len()
                    || set.len() < 2
                    || !set.contains(id)
                    || !set.iter().all(|x| self.members.contains_key(x))
                    || self.rooms.contains_key(room)
                    || self.rooms.values().any(|r| {
                        r.joined.contains(id) || (r.recorder.is_none() && r.readers == set)
                    })
                {
                    return Err("roster");
                }
                self.rooms.insert(
                    room.clone(),
                    Room {
                        readers: set,
                        joined: BTreeSet::from([id.into()]),
                        recorder: None,
                        expires: None,
                    },
                );
            }
            Action::Join { room } => {
                if self
                    .rooms
                    .iter()
                    .any(|(k, r)| k != room && r.joined.contains(id))
                {
                    return Err("already joined");
                }
                let subscribed = self.subscribed(id);
                let r = self
                    .rooms
                    .get_mut(room)
                    .filter(|r| r.readers.contains(id) && (r.recorder.is_none() || subscribed))
                    .ok_or("forbidden")?;
                r.joined.insert(id.into());
            }
            Action::Leave { room }
                if self
                    .members
                    .get(id)
                    .and_then(|m| m.interrupted.as_ref())
                    .is_some_and(|(r, _)| r == room) =>
            {
                self.members.get_mut(id).ok_or("unknown")?.interrupted = None;
            }
            Action::Leave { room } => {
                let r = self.rooms.get_mut(room).ok_or("unknown")?;
                if !r.joined.remove(id) {
                    return Err("not joined");
                }
                if r.joined.is_empty() || r.recorder.as_deref() == Some(id) {
                    self.rooms.remove(room);
                }
            }
            Action::Ack { id } if valid_id(id) => return Ok(Effect::Ack(id.clone())),
            Action::Send {
                room,
                id: nonce,
                boxes,
            } => {
                let r = self
                    .rooms
                    .get(room)
                    .filter(|r| r.recorder.is_none() && r.joined.contains(id))
                    .ok_or("not joined")?;
                if !valid_id(nonce) || !boxes.keys().eq(r.readers.iter().filter(|x| *x != id)) {
                    return Err("recipients");
                }
                let mut packets = vec![];
                for (to, b) in boxes {
                    if b.len() > 4096 || BASE64.decode(b.as_bytes()).map_or(true, |x| x.len() < 28)
                    {
                        return Err("envelope");
                    }
                    packets.push(Packet {
                        id: digest(&format!("{id}{room}{nonce}")),
                        room: room.clone(),
                        sender: id.to_owned(),
                        recipient: to.clone(),
                        sealed: b.clone(),
                        created: now,
                    });
                }
                return Ok(Effect::Send(packets));
            }
            _ => return Err("forbidden"),
        }
        Ok(Effect::Notify)
    }
}
