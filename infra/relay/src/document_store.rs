//! Document metadata, revision heads, and recipient views use reserved
//! prefixes, separate from the v1 mailbox and its destructive acknowledgement.
use super::*;
use aws_sdk_dynamodb::types::ReturnConsumedCapacity;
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

// Only the actor gets pacing guidance. Use capacity returned by this
// operation, without extra queries or a metrics service. Reserve headroom
// under the pilot table's 25 units per second and the gateway's 8 requests/s.
fn pace_ms(units: f64) -> u64 {
    ((units * 50.0).ceil() as u64).clamp(200, 4000)
}

enum Applied {
    Done(f64),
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

// DynamoDB cancelled the entire write. Retry only when *all* reported
// reasons allow it, with a new read of the roster, manifest and current head.
fn transient(err: &TransactWriteItemsError) -> bool {
    let TransactWriteItemsError::TransactionCanceledException(c) = err else {
        return false;
    };
    let mut retry = false;
    for reason in c.cancellation_reasons() {
        match reason.code() {
            Some("None") | None => (),
            Some("TransactionConflict" | "ProvisionedThroughputExceeded" | "ThrottlingError") => {
                retry = true
            }
            _ => return false,
        }
    }
    retry
}

fn conflicting_data(err: &TransactWriteItemsError) -> bool {
    let TransactWriteItemsError::TransactionCanceledException(c) = err else {
        return false;
    };
    c.cancellation_reasons()
        .iter()
        .skip(1)
        .any(|r| r.code() == Some("ConditionalCheckFailed"))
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

    // Only a confirmed cancellation can re-run authorization.
    // An ambiguous write outcome is reconciled by the client's next read.
    async fn transact(&self, writes: Vec<TransactWriteItem>) -> Result<Applied> {
        match self
            .db
            .transact_write_items()
            .set_transact_items(Some(writes))
            .return_consumed_capacity(ReturnConsumedCapacity::Total)
            .send()
            .await
        {
            Ok(result) => Ok(Applied::Done(
                result
                    .consumed_capacity()
                    .iter()
                    .filter_map(|entry| {
                        entry
                            .write_capacity_units()
                            .or_else(|| entry.capacity_units())
                    })
                    .sum(),
            )),
            Err(e)
                if e.as_service_error()
                    .is_some_and(|err| roster_conflict(err) || transient(err)) =>
            {
                Ok(Applied::Retry)
            }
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
            Applied::Done(_) => Ok(true),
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
            if prior.as_ref().is_some_and(|h| {
                Some(h.revision) == c.base.checked_add(1)
                    && h.order == c.order
                    && h.redacted == c.deleted
            }) {
                let pk = format!("read#{}", w.inbox(actor).ok_or("reader")?);
                let row: Option<Phrase> = self.item(&pk, &c.cursor()).await?;
                if let Some(p) = row.filter(|p| p.expires > now() && c.replay(actor, p)) {
                    return self.post(socket, p.frame()).await.map(|_| true);
                }
            }
            return self.post(socket, c.conflict()).await.map(|_| true);
        };
        let rows = doc.projections(actor, c, &head);
        let writes = revision_writes(&self.table, w.version, time, &doc, c, &head, &rows)?;
        let consumed = match self.transact(writes).await? {
            Applied::Retry => return Ok(false),
            Applied::Stale => return self.post(socket, c.conflict()).await.map(|_| true),
            Applied::Done(consumed) => consumed,
        };
        // The recipient-specific echo is the writer's receipt. Offline clients
        // read the latest revision, regardless of push success or delivery order.
        // A failed callback doesn't undo a committed transaction. Never
        // report rejection after committing. An identical retry can read it.
        let mut ack = rows[actor].frame();
        let minimum = 2 * (rows.len() + 1); // one transactional head and all projections
        ack["paceMs"] = json!(pace_ms(consumed.max(minimum as f64)));
        let readers = w
            .live(now())
            .filter(|(reader, _)| {
                *reader != actor && w.subscribed(reader) && doc.authorized(w, reader)
            })
            .map(|(reader, s)| (s, rows[reader].frame()));
        self.post_all(std::iter::once((socket, ack)).chain(readers))
            .await;
        Ok(true)
    }

    pub(super) async fn documents(
        &self,
        w: &Workspace,
        id: &str,
        s: &str,
        page: DocumentPage,
    ) -> Result<()> {
        let pk = format!("read#{}", w.inbox(id).ok_or("reader")?);
        let mut query = self
            .db
            .query()
            .table_name(&self.table)
            .consistent_read(true)
            .expression_attribute_values(":p", A::S(pk.clone()))
            .set_exclusive_start_key(page.after.as_ref().map(|cursor| key(&pk, cursor)));
        query = if let Some(room) = &page.room {
            query
                .key_condition_expression("pk = :p AND begins_with(sk, :room)")
                .expression_attribute_values(":room", A::S(format!("{room}#")))
        } else {
            query.key_condition_expression("pk = :p")
        };
        let result = query
            .limit(page.limit() as i32)
            .return_consumed_capacity(ReturnConsumedCapacity::Total)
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
        let mut frame = page.frame(&phrases, next.map(String::as_str));
        if page.request.is_some() {
            let read = result
                .consumed_capacity()
                .and_then(|c| c.capacity_units())
                .unwrap_or(0.);
            frame["paceMs"] = json!(pace_ms(read + 1.)); // one workspace read
        }
        self.post(s, frame).await
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::tests::document;
    #[test]
    fn cancelled_writes_distinguish_load_from_a_stale_revision() {
        use aws_sdk_dynamodb::types::{error::TransactionCanceledException, CancellationReason};
        let reasons = |codes: &[&str]| {
            TransactWriteItemsError::TransactionCanceledException(
                TransactionCanceledException::builder()
                    .set_cancellation_reasons(Some(
                        codes
                            .iter()
                            .map(|c| CancellationReason::builder().code(*c).build())
                            .collect(),
                    ))
                    .build(),
            )
        };
        for code in [
            "TransactionConflict",
            "ThrottlingError",
            "ProvisionedThroughputExceeded",
        ] {
            let err = reasons(&["None", "None", code]);
            assert!(transient(&err));
            assert!(!conflicting_data(&err));
            assert!(!transient(&reasons(&[
                "None",
                code,
                "ConditionalCheckFailed"
            ])));
        }
        assert!(!transient(&reasons(&[])));
        assert!(!transient(&reasons(&["None"])));
        assert!(!transient(&reasons(&["None", "ValidationError"])));
        assert!(conflicting_data(&reasons(&[
            "None",
            "ConditionalCheckFailed"
        ])));
    }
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
