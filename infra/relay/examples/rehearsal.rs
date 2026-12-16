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
}
impl Fixture {
    fn step(&mut self, v: Value) -> Result<Vec<Value>> {
        let s = v["socket"].as_str().ok_or("socket")?;
        let mut frames = Vec::new();
        let now = 10;
        self.space.prune(now);
        let mut notify = false;
        match v["op"].as_str() {
            Some("connect") => {
                let name = v["name"].as_str().ok_or("name")?;
                let a = Admission {
                    id: digest(name),
                    name: name.into(),
                    key: v["key"].as_str().ok_or("key")?.into(),
                    code: v["invite"].as_str().unwrap_or_default().into(),
                    until: 500,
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
                match self.space.apply(&id, &action, now)? {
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
