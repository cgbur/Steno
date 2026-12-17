//! Document metadata, revision heads, and recipient views use reserved
//! prefixes, separate from the v1 mailbox and its destructive acknowledgement.
use super::*;
use serde::{de::DeserializeOwned, Serialize};

type Row = HashMap<String, A>;

fn data<T: DeserializeOwned>(row: &Row) -> Result<T> {
    let json = row
        .get("data")
        .and_then(|a| a.as_s().ok())
        .ok_or("format")?;
    serde_json::from_str(json).map_err(|_| "format")
}

fn stored<T: Serialize>(pk: &str, sk: &str, payload: &T, expiry: u64) -> Result<Row> {
    let mut row = key(pk, sk);
    row.insert(
        "data".into(),
        A::S(serde_json::to_string(payload).map_err(|_| "format")?),
    );
    row.insert("expires".into(), A::N(expiry.to_string()));
    Ok(row)
}

fn put(put: Put) -> TransactWriteItem {
    TransactWriteItem::builder().put(put).build()
}

enum Applied {
    Done,
    Retry,
    Stale,
}
fn open_writes(
    table: &str,
    w: &mut Workspace,
    room: &str,
    document: Option<&Document>,
) -> Result<Vec<TransactWriteItem>> {
    let old = w.version;
    w.version += 1;
    let roster = Put::builder()
        .table_name(table)
        .set_item(Some(key("workspace", "v1")))
        .item("revision", A::N(w.version.to_string()))
        .item(
            "data",
            A::S(serde_json::to_string(w).map_err(|_| "format")?),
        )
        .condition_expression("revision = :r")
        .expression_attribute_values(":r", A::N(old.to_string()))
        .build()
        .map_err(|_| "roster")?;

    let claim_key = key(&format!("used#{}", digest(room)), "v1");
    let Some(d) = document else {
        // Keep legacy Starts from re-opening a retired document as a mailbox.
        let guard = ConditionCheck::builder()
            .table_name(table)
            .set_key(Some(claim_key))
            .condition_expression("attribute_not_exists(pk)")
            .build()
            .map_err(|_| "claim")?;
        return Ok(vec![
            put(roster),
            TransactWriteItem::builder().condition_check(guard).build(),
        ]);
    };
    if d.room != room {
        return Err("manifest");
    }
    // One permanent digest only, no reader identities, timestamps or speech.
    // The room cannot be recycled after TTL removes a redaction.
    let claim = Put::builder()
        .table_name(table)
        .set_item(Some(claim_key))
        .condition_expression("attribute_not_exists(pk)")
        .build()
        .map_err(|_| "claim")?;
    let manifest = Put::builder()
        .table_name(table)
        .set_item(Some(stored(
            &format!("doc#{}", d.room),
            "readers",
            d,
            d.expires,
        )?))
        .condition_expression("attribute_not_exists(pk)")
        .build()
        .map_err(|_| "manifest")?;
    Ok(vec![put(roster), put(claim), put(manifest)])
}

fn conflicting_data(err: &TransactWriteItemsError) -> bool {
    let TransactWriteItemsError::TransactionCanceledException(c) = err else {
        return false;
    };
    c.cancellation_reasons().iter().skip(1).any(|r| {
        matches!(
            r.code(),
            Some("ConditionalCheckFailed" | "TransactionConflict")
        )
    })
}

fn revision_writes(
    table: &str,
    version: u64,
    time: u64,
    doc: &Document,
    c: &Change,
    head: &Head,
    rows: &std::collections::BTreeMap<String, Phrase>,
) -> Result<Vec<TransactWriteItem>> {
    if c.room != doc.room || !rows.keys().eq(doc.readers.keys()) {
        return Err("manifest");
    }
    let pk = format!("doc#{}", doc.room);
    let manifest = ConditionCheck::builder()
        .table_name(table)
        .set_key(Some(key(&pk, "readers")))
        .condition_expression("#ttl = :expiry AND #ttl > :now")
        .expression_attribute_names("#ttl", "expires")
        .expression_attribute_values(":expiry", A::N(doc.expires.to_string()))
        .expression_attribute_values(":now", A::N(time.to_string()))
        .build()
        .map_err(|_| "manifest")?;
    let guard = ConditionCheck::builder()
        .table_name(table)
        .set_key(Some(key("workspace", "v1")))
        .condition_expression("revision = :r")
        .expression_attribute_values(":r", A::N(version.to_string()))
        .build()
        .map_err(|_| "guard")?;
    let mut meta = Put::builder()
        .table_name(table)
        .set_item(Some(stored(&pk, &c.id, head, doc.expires)?))
        .item("revision", A::N(head.revision.to_string()));
    meta = if c.base == 0 {
        meta.condition_expression("attribute_not_exists(pk)")
    } else {
        meta.condition_expression("revision = :base AND #ttl > :now")
            .expression_attribute_names("#ttl", "expires")
            .expression_attribute_values(":base", A::N(c.base.to_string()))
            .expression_attribute_values(":now", A::N(time.to_string()))
    };
    let mut writes = vec![
        TransactWriteItem::builder().condition_check(guard).build(),
        TransactWriteItem::builder()
            .condition_check(manifest)
            .build(),
        put(meta.build().map_err(|_| "head")?),
    ];
    for (reader, row) in rows {
        let inbox = format!("read#{}", doc.readers[reader]);
        writes.push(put(Put::builder()
            .table_name(table)
            .set_item(Some(stored(&inbox, &row.cursor(), row, doc.expires)?))
            .build()
            .map_err(|_| "projection")?));
    }

    Ok(writes)
}

impl Server {
    async fn item<T: DeserializeOwned>(&self, pk: &str, sk: &str) -> Result<Option<T>> {
        self.db
            .get_item()
            .table_name(&self.table)
            .set_key(Some(key(pk, sk)))
            .consistent_read(true)
            .send()
            .await
            .map_err(|_| "read")?
            .item
            .as_ref()
            .map(data)
            .transpose()
    }

    // Only a positively identified roster version race can re-run authorization.
    // An ambiguous write outcome is reconciled by the client's next read.
    async fn transact(&self, writes: Vec<TransactWriteItem>) -> Result<Applied> {
        match self
            .db
            .transact_write_items()
            .set_transact_items(Some(writes))
            .send()
            .await
        {
            Ok(_) => Ok(Applied::Done),
            Err(e) if e.as_service_error().is_some_and(roster_conflict) => Ok(Applied::Retry),
            Err(e) if e.as_service_error().is_some_and(conflicting_data) => Ok(Applied::Stale),
            Err(_) => Err("write"),
        }
    }

    pub(super) async fn open_room(
        &self,
        w: &mut Workspace,
        room: &str,
        doc: Option<&Document>,
    ) -> Result<bool> {
        match self
            .transact(open_writes(&self.table, w, room, doc)?)
            .await?
        {
            Applied::Done => Ok(true),
            Applied::Retry => Ok(false),
            Applied::Stale => Err("room"),
        }
    }

    pub(super) async fn revise(
        &self,
        w: &Workspace,
        actor: &str,
        socket: &str,
        c: &Change,
    ) -> Result<bool> {
        let pk = format!("doc#{}", c.room);
        let doc: Option<Document> = self.item(&pk, "readers").await?;
        let Some(doc) = doc.filter(|d| d.authorized(w, actor) && d.expires > now()) else {
            return self.post(socket, c.conflict()).await.map(|_| true);
        };
        let prior: Option<Head> = self.item(&pk, &c.id).await?;
        let time = now();
        let Ok(head) = doc.advance(w, actor, c, prior.as_ref(), time) else {
            return self.post(socket, c.conflict()).await.map(|_| true);
        };
        let rows = doc.projections(actor, c, &head);
        let writes = revision_writes(&self.table, w.version, time, &doc, c, &head, &rows)?;
        match self.transact(writes).await? {
            Applied::Retry => return Ok(false),
            Applied::Stale => return self.post(socket, c.conflict()).await.map(|_| true),
            Applied::Done => {}
        }
        // The recipient-specific echo is the writer's receipt. Offline clients
        // read the latest revision, regardless of push success or delivery order.
        let receipt = self.post(socket, rows[actor].frame()).await;
        for (reader, s) in w.live(now()) {
            if reader != actor && w.subscribed(reader) && doc.authorized(w, reader) {
                let _ = self.post(s, rows[reader].frame()).await;
            }
        }
        receipt.map(|_| true)
    }

    pub(super) async fn documents(
        &self,
        w: &Workspace,
        id: &str,
        s: &str,
        after: Option<String>,
    ) -> Result<()> {
        let pk = format!("read#{}", w.inbox(id).ok_or("reader")?);
        let result = self
            .db
            .query()
            .table_name(&self.table)
            .consistent_read(true)
            .key_condition_expression("pk = :p")
            .expression_attribute_values(":p", A::S(pk.clone()))
            .set_exclusive_start_key(after.map(|cursor| key(&pk, &cursor)))
            .limit(PAGE as i32)
            .send()
            .await
            .map_err(|_| "read")?;
        let next = result
            .last_evaluated_key()
            .and_then(|item| item.get("sk"))
            .and_then(|a| a.as_s().ok());
        let mut phrases = Vec::new();
        for item in result.items() {
            let p: Phrase = data(item)?;
            if p.expires > now() && p.readers.iter().any(|reader| reader == id) {
                phrases.push(p);
            }
        }
        self.post(s, json!({"type":"documents","phrases":phrases,"next":next}))
            .await
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::tests::document;
    #[test]
    fn single_use_claim_and_manifest_are_atomic_with_roster() {
        let (mut w, d, _) = document();
        let legacy = open_writes("pilot", &mut w, &d.room, None).unwrap();
        let start = open_writes("pilot", &mut w, &d.room, Some(&d)).unwrap();
        assert_eq!(start.len(), 3);
        assert_eq!(
            start[0].put().unwrap().condition_expression(),
            Some("revision = :r")
        );
        let claim = start[1].put().unwrap();
        let guard = legacy[1].condition_check().unwrap();
        assert_eq!(guard.key(), claim.item());
        assert_eq!(claim.item().len(), 2);
        assert_eq!(
            claim.condition_expression(),
            Some("attribute_not_exists(pk)")
        );
        assert_eq!(
            Some(guard.condition_expression()),
            claim.condition_expression()
        );
        let manifest = start[2].put().unwrap();
        assert_eq!(manifest.item()["expires"], A::N(d.expires.to_string()));
        assert_eq!(
            manifest.condition_expression(),
            claim.condition_expression()
        );
    }

    #[test]
    fn tombstone_replaces_same_recipient_rows_under_roster_manifest_and_revision_checks() {
        let (w, d, mut c) = document();
        let a = digest("A");
        let first = d.advance(&w, &a, &c, None, 15).unwrap();
        let original = revision_writes(
            "pilot",
            w.version,
            15,
            &d,
            &c,
            &first,
            &d.projections(&a, &c, &first),
        )
        .unwrap();
        c.base = 1;
        c.deleted = true;
        for value in c.boxes.values_mut() {
            *value = data_encoding::BASE64.encode(&[99; 31]);
        }
        let deletion = d.advance(&w, &a, &c, Some(&first), 20).unwrap();
        let mut rows = d.projections(&a, &c, &deletion);
        let writes = revision_writes("pilot", w.version, 20, &d, &c, &deletion, &rows).unwrap();
        assert_eq!(writes.len(), 3 + d.readers.len());
        assert_eq!(
            writes[0].condition_check().unwrap().key(),
            &key("workspace", "v1")
        );
        assert_eq!(
            writes[1].condition_check().unwrap().key(),
            &key(&format!("doc#{}", d.room), "readers")
        );
        assert_eq!(
            writes[2].put().unwrap().condition_expression(),
            Some("revision = :base AND #ttl > :now")
        );
        assert!(
            data::<Head>(writes[2].put().unwrap().item())
                .unwrap()
                .redacted
        );
        for (before, after) in original.iter().zip(&writes).skip(3) {
            let (old, new) = (before.put().unwrap().item(), after.put().unwrap().item());
            for attr in ["pk", "sk", "expires"] {
                assert_eq!(old[attr], new[attr]);
            }
            let prior: Phrase = data(old).unwrap();
            assert!(!prior.deleted);
            let value: Phrase = data(new).unwrap();
            assert!(value.deleted);
            assert_ne!(prior.sealed, value.sealed);
            assert_eq!(value.revision, 2);
        }
        rows.remove(&a);
        assert!(revision_writes("pilot", w.version, 20, &d, &c, &deletion, &rows).is_err());
    }
}
