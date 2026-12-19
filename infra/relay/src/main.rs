mod document_store;
mod model;
#[cfg(test)]
mod tests;
#[cfg(test)]
mod wire_check;
use aws_sdk_apigatewaymanagement::{primitives::Blob, Client as Gateway};
use aws_sdk_dynamodb::{
    operation::transact_write_items::TransactWriteItemsError,
    types::{AttributeValue as A, ConditionCheck, Put, TransactWriteItem},
    Client as Db,
};
use jsonwebtoken::{decode, decode_header, jwk::JwkSet, Algorithm, DecodingKey, Validation};
use lambda_runtime::{run, service_fn, Error, LambdaEvent};
use model::*;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::HashMap,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

// API Gateway wraps client input in Event.body. Only an exact top-level
// invocation can probe the table, with no input-controlled key or table name.
#[derive(Deserialize)]
#[serde(untagged)]
enum Invocation {
    Gateway(Event),
    Probe(Probe),
}

#[derive(Deserialize)]
#[serde(tag = "check", rename_all = "camelCase", deny_unknown_fields)]
enum Probe {
    Workspace {},
}

fn check_workspace(result: Result<Option<Workspace>>, days: u64) -> Value {
    let healthy = matches!(result, Ok(Some(w)) if w.owner().is_some());
    json!({"healthy":healthy,"documents":DOCUMENTS_VERSION,
           "scopedSync":SCOPED_SYNC_VERSION,"retentionDays":days})
}

fn decode_workspace(item: &HashMap<String, A>) -> Result<Workspace> {
    let encoded = item
        .get("data")
        .and_then(|x| x.as_s().ok())
        .ok_or("format")?;
    let w: Workspace = serde_json::from_str(encoded).map_err(|_| "format")?;
    if w.version == 0 || item.get("revision") != Some(&A::N(w.version.to_string())) {
        return Err("revision");
    }
    Ok(w)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Event {
    request_context: Context,
    headers: Option<HashMap<String, String>>,
    body: Option<String>,
    is_base64_encoded: Option<bool>,
}
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Context {
    route_key: String,
    connection_id: String,
    api_id: String,
    stage: String,
}
#[derive(Deserialize)]
struct Claims {
    sub: String,
    exp: u64,
    name: String,
}
struct Server {
    db: Db,
    gateway: Gateway,
    table: String,
    api: String,
    client: String,
    bootstrap: String,
    retention_days: u64,
    http: reqwest::Client,
}
fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
}
fn key(user: &str, id: &str) -> HashMap<String, A> {
    HashMap::from([
        ("pk".into(), A::S(user.into())),
        ("sk".into(), A::S(id.into())),
    ])
}
fn parse(body: &str) -> Result<Action> {
    if body.len() > 24576 {
        return Err("size");
    }
    serde_json::from_str(body).map_err(|_| "invalid")
}
// The first write item guards the roster revision. Later items guard the
// uniqueness of each mailbox entry. Only retry a confirmed roster conflict.
fn roster_conflict(err: &TransactWriteItemsError) -> bool {
    let TransactWriteItemsError::TransactionCanceledException(cancelled) = err else {
        return false;
    };
    let Some((guard, puts)) = cancelled.cancellation_reasons().split_first() else {
        return false;
    };
    matches!(
        guard.code(),
        Some("ConditionalCheckFailed" | "TransactionConflict")
    ) && puts
        .iter()
        .all(|reason| matches!(reason.code(), Some("None") | None))
}

impl Action {
    // Retry hints contain only the identity of the outstanding operation.
    // Membership changes and microphone starts must never be replayed here.
    pub fn retry_hint(&self) -> Option<Value> {
        match self {
            Self::Documents(page) if page.valid() => page
                .request
                .as_ref()
                .map(|request| json!({"type":"retry","request":request})),
            Self::Phrase(c) if valid_id(&c.room) && valid_id(&c.id) => {
                Some(json!({"type":"retry","room":c.room,"id":c.id,"base":c.base}))
            }
            _ => None,
        }
    }
}

impl Server {
    async fn identify(&self, e: &Event) -> Result<Admission> {
        let headers = e.headers.as_ref().ok_or("headers")?;
        let header = |name: &str| {
            headers
                .iter()
                .find(|(k, _)| k.eq_ignore_ascii_case(name))
                .map(|(_, v)| v.as_str())
                .unwrap_or("")
        };
        let token = header("Authorization")
            .strip_prefix("Bearer ")
            .ok_or("auth")?;
        let meta = decode_header(token).map_err(|_| "header")?;
        if meta.alg != Algorithm::RS256 {
            return Err("algorithm");
        }
        let kid = meta.kid.ok_or("kid")?;
        #[cfg(not(test))]
        let certificates = "https://www.googleapis.com/oauth2/v3/certs";
        #[cfg(test)]
        let certificates = wire_check::certificates();
        let keys = self
            .http
            .get(certificates)
            .send()
            .await
            .map_err(|_| "keys")?
            .error_for_status()
            .map_err(|_| "keys")?
            .json::<JwkSet>()
            .await
            .map_err(|_| "keys")?;
        let key = DecodingKey::from_jwk(keys.find(&kid).ok_or("kid")?).map_err(|_| "key")?;
        let mut v = Validation::new(Algorithm::RS256);
        v.set_required_spec_claims(&["exp", "iss", "aud", "sub"]);
        v.set_issuer(&["https://accounts.google.com", "accounts.google.com"]);
        v.set_audience(&[&self.client]);
        v.leeway = 0;
        let c = decode::<Claims>(token, &key, &v)
            .map_err(|_| "token")?
            .claims;
        if c.sub.is_empty() {
            return Err("empty");
        }
        Ok(Admission {
            id: digest(&format!("{}:{}", self.api, c.sub)),
            name: c.name,
            until: c.exp,
            key: header("X-Steno-Key").into(),
            code: header("X-Steno-Invite").into(),
        })
    }
    async fn read(&self) -> Result<Option<Workspace>> {
        let item = self
            .db
            .get_item()
            .table_name(&self.table)
            .set_key(Some(key("workspace", "v1")))
            .consistent_read(true)
            .send()
            .await
            .map_err(|_| "read")?
            .item;
        item.as_ref().map(decode_workspace).transpose()
    }
    async fn save(&self, w: &mut Workspace) -> Result<bool> {
        let old = w.version;
        w.version += 1;
        let mut op = self
            .db
            .put_item()
            .table_name(&self.table)
            .set_item(Some(key("workspace", "v1")))
            .item("revision", A::N(w.version.to_string()))
            .item(
                "data",
                A::S(serde_json::to_string(w).map_err(|_| "format")?),
            );
        if old == 0 {
            op = op.condition_expression("attribute_not_exists(pk)")
        } else {
            op = op
                .condition_expression("revision = :r")
                .expression_attribute_values(":r", A::N(old.to_string()))
        }
        match op.send().await {
            Ok(_) => Ok(true),
            Err(e)
                if e.as_service_error()
                    .is_some_and(|x| x.is_conditional_check_failed_exception()) =>
            {
                Ok(false)
            }
            Err(_) => Err("write"),
        }
    }
    async fn post(&self, socket: &str, msg: Value) -> Result<()> {
        self.gateway
            .post_to_connection()
            .connection_id(socket)
            .data(Blob::new(msg.to_string().into_bytes()))
            .send()
            .await
            .map(|_| ())
            .map_err(|_| "delivery")
    }
    // Every call site supplies at most one frame per workspace member.
    // Poll those independent posts together so a single slow callback cannot
    // delay everyone behind it. Finish all work within this invocation.
    async fn post_all<'a>(&self, frames: impl IntoIterator<Item = (&'a str, Value)>) {
        let requests = frames.into_iter().map(|(s, frame)| self.post(s, frame));
        let _ = futures_util::future::join_all(requests).await;
    }
    async fn notify(&self, w: &Workspace, except: &str, ended: Option<(&str, &str)>) {
        let roster = w
            .live(now())
            .filter(|(_, s)| *s != except)
            .map(|(id, s)| (s, w.view(id)));
        let revoked = ended.map(|(s, reason)| (s, json!({"type":"accessEnded","reason":reason})));
        self.post_all(revoked.into_iter().chain(roster)).await;
    }
    async fn send(&self, w: &Workspace, packets: &[Packet]) -> Result<bool> {
        // An intervening membership change invalidates the entire batch.
        let guard = ConditionCheck::builder()
            .table_name(&self.table)
            .set_key(Some(key("workspace", "v1")))
            .condition_expression("revision = :r")
            .expression_attribute_values(":r", A::N(w.version.to_string()))
            .build()
            .map_err(|_| "guard")?;
        let mut tx = self
            .db
            .transact_write_items()
            .transact_items(TransactWriteItem::builder().condition_check(guard).build());
        for p in packets {
            let put = Put::builder()
                .table_name(&self.table)
                .set_item(Some(key(&p.recipient, &p.id)))
                .item(
                    "data",
                    A::S(serde_json::to_string(p).map_err(|_| "format")?),
                )
                .item("expires", A::N((p.created + MAIL_LIFETIME).to_string()))
                .condition_expression("attribute_not_exists(pk)")
                .build()
                .map_err(|_| "put")?;
            tx = tx.transact_items(TransactWriteItem::builder().put(put).build());
        }
        match tx.send().await {
            Ok(_) => {}
            Err(e) if e.as_service_error().is_some_and(roster_conflict) => return Ok(false),
            Err(_) => return Err("write"),
        }
        let time = now();
        self.post_all(packets.iter().filter_map(|p| {
            w.live(time)
                .find(|(id, _)| **id == p.recipient)
                .map(|(_, s)| (s, json!({"type":"packet","packet":p})))
        }))
        .await;
        Ok(true)
    }
    async fn pickup(&self, id: &str, s: &str, after: Option<String>) -> Result<()> {
        // Advance past held/unverified envelopes even if their acknowledgements never arrive.
        // Never accept a partition from the client.
        let page = self
            .db
            .query()
            .table_name(&self.table)
            .consistent_read(true)
            .key_condition_expression("pk = :p")
            .expression_attribute_values(":p", A::S(id.into()))
            .set_exclusive_start_key(after.map(|cursor| key(id, &cursor)))
            .limit(5)
            .send()
            .await
            .map_err(|_| "read")?;
        let next = page
            .last_evaluated_key()
            .and_then(|item| item.get("sk"))
            .and_then(|a| a.as_s().ok());
        let mut rows = Vec::new();
        for x in page.items() {
            let data = x.get("data").and_then(|a| a.as_s().ok()).ok_or("data")?;
            let packet: Packet = serde_json::from_str(data).map_err(|_| "format")?;
            if packet.recipient != id {
                return Err("owner");
            }
            if packet.created + MAIL_LIFETIME > now() {
                rows.push(packet)
            } else {
                self.remove(id, &packet.id).await?
            }
        }
        self.post(s, json!({"type":"mail","packets":rows,"next":next}))
            .await
    }
    async fn remove(&self, id: &str, nonce: &str) -> Result<()> {
        self.db
            .delete_item()
            .table_name(&self.table)
            .set_key(Some(key(id, nonce)))
            .send()
            .await
            .map_err(|_| "ack")?;
        Ok(())
    }
    // Both Lambda and the loopback test gateway use this response path.
    async fn respond(&self, event: &Event) -> u16 {
        let ctx = &event.request_context;
        match self.handle(event).await {
            Ok(()) => 200,
            Err(reason)
                if ctx.route_key == "$default"
                    && ctx.api_id == self.api
                    && ctx.stage == "pilot" =>
            {
                let hint = match reason {
                    "expired" => Some(json!({"type":"accessEnded","reason":"expired"})),
                    "read" | "write" | "delivery" | "conflict" => event
                        .body
                        .as_deref()
                        .and_then(|body| parse(body).ok())
                        .and_then(|a| a.retry_hint()),
                    _ => None,
                };
                let _ = self
                    .post(
                        &ctx.connection_id,
                        hint.unwrap_or_else(|| json!({"type":"rejected"})),
                    )
                    .await;
                400
            }
            Err(_) => 403,
        }
    }
    async fn handle(&self, e: &Event) -> Result<()> {
        let ctx = &e.request_context;
        if ctx.api_id != self.api
            || ctx.stage != "pilot"
            || ctx.connection_id.is_empty()
            || e.is_base64_encoded == Some(true)
        {
            return Err("source");
        }
        let s = ctx.connection_id.as_str();
        let (admit, action) = match ctx.route_key.as_str() {
            "$connect" => (Some(self.identify(e).await?), None),
            "$disconnect" => (None, None),
            "$default" => (None, Some(parse(e.body.as_deref().ok_or("body")?)?)),
            _ => return Err("route"),
        };
        self.dispatch(s, admit, action).await
    }

    async fn dispatch(
        &self,
        s: &str,
        admit: Option<Admission>,
        action: Option<Action>,
    ) -> Result<()> {
        for attempt in 0..4 {
            if attempt > 0 {
                // A transaction was cancelled, or a newer roster won the
                // conditional save. Avoid racing the same writer in a tight loop.
                tokio::time::sleep(Duration::from_millis(30 << (attempt - 1))).await;
            }
            let mut w = self.read().await?.unwrap_or_default();
            w.retention_days = Some(self.retention_days);
            let time = now();
            let expired = w.prune(time);
            if let Some(a) = &admit {
                let replaced = w
                    .live(time)
                    .find(|(id, socket)| **id == a.id && *socket != s)
                    .map(|(_, socket)| socket.to_owned());
                w.connect(s, a, &self.bootstrap, time)?;
                if self.save(&mut w).await? {
                    self.notify(&w, s, replaced.as_deref().map(|old| (old, "replaced")))
                        .await;
                    return Ok(());
                }
            } else if let Some(action) = &action {
                if expired {
                    if self.save(&mut w).await? {
                        self.notify(&w, s, None).await;
                    }
                    continue;
                }
                let id = w.actor(s, time)?;
                let removed = if let Action::Revoke { id, .. } = action {
                    w.live(time)
                        .find(|(member, _)| *member == id)
                        .map(|(_, socket)| socket.to_owned())
                } else {
                    None
                };
                match w.apply(&id, action, time)? {
                    Effect::Record(doc) => {
                        if !self.open_room(&mut w, &doc.room, Some(&doc)).await? {
                            continue;
                        }
                        self.notify(&w, "", None).await;
                    }
                    Effect::Documents { page, subscribed } => {
                        if subscribed {
                            if !self.save(&mut w).await? {
                                continue;
                            }
                            self.post(s, w.view(&id)).await?;
                        }
                        self.documents(&w, &id, s, page).await?
                    }
                    Effect::Phrase => {
                        let Action::Phrase(c) = action else {
                            return Err("invalid");
                        };
                        if !self.revise(&w, &id, s, c).await? {
                            continue;
                        }
                    }
                    Effect::Notify => {
                        let saved = match action {
                            Action::Start { room, .. } => {
                                self.open_room(&mut w, room, None).await?
                            }
                            _ => self.save(&mut w).await?,
                        };
                        if !saved {
                            continue;
                        }
                        if let Action::Invite { digest } = action {
                            // Acknowledge the invite on its own socket in order.
                            // Work on other members' roster frames in parallel.
                            let owner = async {
                                let _ = self.post(s, w.view(&id)).await;
                                self.post(s, json!({"type":"invited","digest":digest}))
                                    .await
                            };
                            let (receipt, _) = tokio::join!(owner, self.notify(&w, s, None));
                            receipt?;
                        } else {
                            self.notify(&w, "", removed.as_deref().map(|old| (old, "removed")))
                                .await;
                        }
                    }
                    Effect::Sync(after) => {
                        if after.is_none() {
                            self.post(s, w.view(&id)).await?;
                        }
                        self.pickup(&id, s, after).await?
                    }
                    Effect::Ack(n) => self.remove(&id, &n).await?,
                    Effect::Send(p) => {
                        if !self.send(&w, &p).await? {
                            // Recheck the actor, room and exact recipient set on a fresh read.
                            continue;
                        }
                        self.post(s, json!({"type":"sent","id":p[0].id})).await?;
                    }
                }
                return Ok(());
            } else {
                if !w.disconnect(s) && !expired {
                    return Ok(());
                }
                if self.save(&mut w).await? {
                    self.notify(&w, s, None).await;
                    return Ok(());
                }
            }
        }
        Err("conflict")
    }
}
#[tokio::main]
async fn main() -> std::result::Result<(), Error> {
    let env = std::env::var;
    let config = aws_config::load_defaults(aws_config::BehaviorVersion::latest()).await;
    let api = env("STENO_API")?;
    let endpoint = format!(
        "https://{}.execute-api.{}.amazonaws.com/pilot",
        api,
        env("AWS_REGION")?
    );
    let cfg = aws_sdk_apigatewaymanagement::config::Builder::from(&config)
        .endpoint_url(endpoint)
        .build();
    let retention_days = match env("STENO_RETENTION_DAYS") {
        Ok(value) => value.parse::<u64>()?,
        Err(std::env::VarError::NotPresent) => DEFAULT_DAYS,
        Err(e) => return Err(e.into()),
    };
    if !(1..=365).contains(&retention_days) {
        return Err("invalid retention days".into());
    }
    let server = Server {
        retention_days,
        db: Db::new(&config),
        gateway: Gateway::from_conf(cfg),
        api,
        table: env("STENO_TABLE")?,
        client: env("STENO_CLIENT")?,
        bootstrap: env("STENO_BOOTSTRAP")?,
        http: reqwest::Client::builder()
            .timeout(Duration::from_secs(3))
            .redirect(reqwest::redirect::Policy::none())
            .build()?,
    };
    let server = &server;
    run(service_fn(|e: LambdaEvent<Invocation>| async move {
        let event = match e.payload {
            Invocation::Gateway(event) => event,
            Invocation::Probe(Probe::Workspace {}) => {
                return Ok::<_, Error>(check_workspace(server.read().await, server.retention_days));
            }
        };
        let status = server.respond(&event).await;
        Ok::<_, Error>(json!({"statusCode":status}))
    }))
    .await
}
