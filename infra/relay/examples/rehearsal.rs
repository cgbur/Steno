// Test process only. No listener, network, credentials or production admission path.
// Two native clients drive the actual workspace state machine through anonymous pipes.
#[path = "../src/model.rs"]
mod model;
use model::*;
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    io::{self, BufRead},
};

#[derive(Default)]
struct Fixture {
    space: Workspace,
    pending: BTreeMap<(String, String), Packet>,
    claims: std::collections::BTreeSet<String>,
    documents: BTreeMap<String, Document>,
    heads: BTreeMap<(String, String), Head>,
    revisions: BTreeMap<String, BTreeMap<String, Phrase>>,
}
impl Fixture {
    fn purge(&mut self, now: u64) {
        self.space.prune(now);
        self.pending.retain(|_, p| p.created + MAIL_LIFETIME > now);
        self.documents.retain(|_, d| d.expires > now);
        self.heads
            .retain(|(room, _), _| self.documents.contains_key(room));
        self.revisions.retain(|_, entries| {
            entries.retain(|_, p| p.expires > now);
            !entries.is_empty()
        });
    }
    fn step(&mut self, v: Value) -> Result<Vec<Value>> {
        let s = v["socket"].as_str().ok_or("socket")?;
        let mut frames = Vec::new();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|_| "clock")?
            .as_secs();
        self.purge(now);
        let mut notify = false;
        match v["op"].as_str() {
            Some("connect") => {
                let name = v["name"].as_str().ok_or("name")?;
                let a = Admission {
                    id: digest(name),
                    name: name.into(),
                    key: v["key"].as_str().ok_or("key")?.into(),
                    code: v["invite"].as_str().unwrap_or_default().into(),
                    until: now + 3600,
                };
                self.space
                    .connect(s, &a, &digest(&digest("fixture")), now)?;
                notify = true;
            }
            Some("disconnect") => notify = self.space.disconnect(s),
            _ => {
                let id = self.space.actor(s, now)?;
                let action: Action =
                    serde_json::from_value(v["command"].clone()).map_err(|_| "invalid")?;
                if let Action::Record { room, .. } | Action::Start { room, .. } = &action {
                    if self.claims.contains(&digest(room)) {
                        return Err("duplicate");
                    }
                }
                match self.space.apply(&id, &action, now)? {
                    Effect::Record(doc) => {
                        self.claims.insert(digest(&doc.room));
                        self.documents.insert(doc.room.clone(), doc);
                        notify = true;
                    }
                    Effect::Documents { page, subscribed } => {
                        if subscribed {
                            self.space.version += 1;
                            frames.push(json!([s, self.space.view(&id)]));
                        }
                        let inbox = self.space.inbox(&id).ok_or("reader")?;
                        let rows: Vec<_> = self
                            .revisions
                            .entry(inbox)
                            .or_default()
                            .iter()
                            .filter(|(key, row)| {
                                page.room.as_ref().is_none_or(|room| room == &row.room)
                                    && page.after.as_ref().is_none_or(|cursor| *key > cursor)
                            })
                            .take(page.limit())
                            .map(|(_, p)| p)
                            .collect();
                        let next =
                            (rows.len() == page.limit()).then(|| rows[page.limit() - 1].cursor());
                        let saved: Vec<_> = rows
                            .into_iter()
                            .filter(|p| p.expires > now)
                            .cloned()
                            .collect();
                        frames.push(json!([s, page.frame(&saved, next.as_deref())]));
                    }
                    Effect::Phrase => {
                        let Action::Phrase(change) = &action else {
                            unreachable!()
                        };
                        let k = (change.room.clone(), change.id.clone());
                        if let Some((doc, head)) = self.documents.get(&change.room).and_then(|d| {
                            d.advance(&self.space, &id, change, self.heads.get(&k), now)
                                .ok()
                                .map(|h| (d, h))
                        }) {
                            for (reader, row) in doc.projections(&id, change, &head) {
                                self.revisions
                                    .entry(doc.readers[&reader].clone())
                                    .or_default()
                                    .insert(row.cursor(), row.clone());
                                if id == reader || self.space.subscribed(&reader) {
                                    if let Some((_, socket)) =
                                        self.space.live(now).find(|(member, _)| {
                                            **member == reader
                                                && doc.authorized(&self.space, member)
                                        })
                                    {
                                        frames.push(json!([socket, row.frame()]));
                                    }
                                }
                            }
                            self.heads.insert(k, head);
                        } else {
                            let inbox = self.space.inbox(&id).ok_or("reader")?;
                            let response = self
                                .revisions
                                .get(&inbox)
                                .and_then(|v| v.get(&change.cursor()))
                                .filter(|p| p.expires > now && change.replay(&id, p))
                                .map(Phrase::frame)
                                .unwrap_or_else(|| change.conflict());
                            frames.push(json!([s, response]));
                        }
                    }
                    Effect::Notify => notify = true,
                    Effect::Send(rows) => {
                        let receipt = rows[0].id.clone();
                        for p in rows {
                            if let Some((_, socket)) =
                                self.space.live(now).find(|(key, _)| **key == p.recipient)
                            {
                                frames.push(json!([socket,{"type":"packet","packet":p}]));
                            }
                            self.pending.insert((p.recipient.clone(), p.id.clone()), p);
                        }
                        frames.push(json!([s,{"type":"sent","id":receipt}]));
                    }
                    Effect::Sync(after) => {
                        if after.is_none() {
                            frames.push(json!([s, self.space.view(&id)]))
                        }
                        let rows: Vec<_> = self
                            .pending
                            .values()
                            .filter(|p| {
                                p.recipient == id
                                    && after.as_ref().is_none_or(|cursor| p.id > *cursor)
                            })
                            .take(5)
                            .collect();
                        let next = if rows.len() == 5 {
                            Some(rows[4].id.clone())
                        } else {
                            None
                        };
                        frames.push(json!([s,{"type":"mail","packets":rows,"next":next}]));
                    }
                    Effect::Ack(nonce) => {
                        self.pending.remove(&(id, nonce));
                    }
                }
            }
        }
        if notify {
            self.space.version += 1;
            for (id, socket) in self.space.live(now) {
                frames.push(json!([socket, self.space.view(id)]))
            }
        }
        Ok(frames)
    }
}

fn main() {
    let mut fixture = Fixture::default();
    for line in io::stdin()
        .lock()
        .lines()
        .map_while(std::result::Result::ok)
    {
        let result = fixture.step(serde_json::from_str(&line).expect("test request"));
        println!(
            "{}",
            json!({"frames":result.ok(),"pending":fixture.pending.len()})
        );
    }
}

#[cfg(test)]
mod test {
    use super::*;
    #[test]
    fn paged_reconnect_gets_latest_only() {
        let mut f = Fixture::default();
        let mut invite = digest("fixture");
        let (a, b) = (digest("A"), digest("B"));
        let connect = |id: &str, byte: u8, code: &str| {
            json!({"op":"connect","socket":id,
            "name":id,"key":data_encoding::BASE64.encode(&[byte;32]),"invite":code})
        };
        let command = |s: &str, action: Value| json!({"socket":s,"command":action});
        f.step(connect("A", 1, &invite)).unwrap();
        invite = digest("new");
        f.step(command(
            "A",
            json!({"action":"invite","digest":digest(&invite)}),
        ))
        .unwrap();
        f.step(connect("B", 2, &invite)).unwrap();
        for s in ["A", "B"] {
            f.step(command(s, json!({"action":"documents"}))).unwrap();
        }
        let room = digest("trial");
        let record = command("A", json!({"action":"record","room":room,"readers":[a,b]}));
        f.step(record.clone()).unwrap();
        let boxes = json!({(&a):data_encoding::BASE64.encode(&[5;39]),(&b):data_encoding::BASE64.encode(&[6;39])});
        let phrase = |i: u64, base: u64, v: Value| json!({"action":"phrase","id":digest(&i.to_string()),"room":room,"order":i+1,"base":base,"boxes":v});
        for i in (0..12).rev() {
            let rows = f.step(command("A", phrase(i, 0, boxes.clone()))).unwrap();
            assert_eq!(rows.len(), 2);
            assert!(rows.iter().all(|frame| frame[1]["type"] == "phrase"));
        }
        f.step(command("A", json!({"action":"leave","room":room})))
            .unwrap();
        assert!(f.step(record).is_err());
        f.step(json!({"op":"disconnect","socket":"A"})).unwrap();
        let corrected = json!({(&a):data_encoding::BASE64.encode(&[7;35]),(&b):data_encoding::BASE64.encode(&[8;35])});
        let sent = f
            .step(command("B", phrase(2, 1, corrected.clone())))
            .unwrap();
        assert_eq!(sent[0][1]["phrase"]["revision"], 2);
        let tombstones = json!({(&a):data_encoding::BASE64.encode(&[10;35]),(&b):data_encoding::BASE64.encode(&[11;35])});
        let mut delete = phrase(0, 1, tombstones.clone());
        delete["deleted"] = json!(true);
        f.step(command("B", delete)).unwrap();
        f.step(connect("A", 1, "")).unwrap();
        let stale = f.step(command("A", phrase(0, 2, boxes.clone()))).unwrap();
        assert_eq!(stale[0][1]["type"], "conflict");
        let mut next = Value::Null;
        let mut rows = vec![];
        let mut counts = vec![];
        loop {
            let page = f
                .step(command("A", json!({"action":"documents","after":next})))
                .unwrap();
            let result = &page.last().unwrap()[1];
            let values = result["phrases"].as_array().unwrap();
            counts.push(values.len());
            rows.extend(values.clone());
            next = result["next"].clone();
            if next.is_null() {
                break;
            }
        }
        assert_eq!(counts, vec![5, 5, 2]);
        for (i, p) in rows.iter().enumerate() {
            assert_eq!(p["order"], i + 1);
            let expected = match i {
                0 => tombstones[&a].clone(),
                2 => corrected[&a].clone(),
                _ => boxes[&a].clone(),
            };
            assert_eq!(p["sealed"], expected);
            assert_eq!(p["deleted"].as_bool().unwrap_or(false), i == 0);
        }
        assert_eq!(f.revisions.values().map(|v| v.len()).sum::<usize>(), 24);
        assert!(f.pending.is_empty());
        let deadline = f.documents[&room].expires;
        f.purge(deadline);
        assert!(f.revisions.is_empty());
        assert!(f.heads.is_empty());
        assert!(f.documents.is_empty());
        assert_eq!(f.claims, std::collections::BTreeSet::from([digest(&room)]));
        f.step(connect("A", 1, "")).unwrap();
        f.step(command("A", json!({"action":"documents"}))).unwrap();
        for verb in ["record", "start"] {
            let replay = command("A", json!({"action":verb,"room":room,"readers":[a,b]}));
            assert!(f.step(replay).is_err());
            assert_eq!(f.space.view(&a)["rooms"], json!([]));
        }
    }
}
