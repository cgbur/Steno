# Versioned transcript protocol

This is the local implementation for the next relay version. Updating source does not update the deployed Lambda. The existing WebSocket route, table, and runtime permissions support these operations.

## Connect and reconcile

Use the normal authenticated socket and `sync` command. A compatible workspace adds `"documents":1` and `"retentionDays":30` to the workspace frame. If that capability is absent, keep versioned recording disabled. The older mailbox is independent. It has no revision checks or final redaction.

On each new socket, issue `{"action":"documents"}` once after seeing the capability. This subscribes the socket to live document changes. The first response includes a refreshed workspace frame with any active recordings followed by a page of current revisions. Avoid subscribing in response to every roster update.

```json
{"type":"documents","phrases":[],"next":null}
```

Each page covers up to five recipient rows. When `next` is non-null send `{"action":"documents","after":"<next>"}`, even if the page is empty because of expired rows. Cursors are opaque and never choose the reader. A fresh pass always starts without a cursor. A pass can interleave with live updates. Merge by room, phrase ID and highest revision, never by arrival order. Keep final tombstones even when a stale phrase arrives later. Missing rows are not deletion instructions. An interrupted pass must restart after reconnection.

## Record

Use fresh random lowercase 64-character hex room IDs. Reader IDs, phrase IDs and member IDs use the same format. The following examples abbreviate IDs and sealed payloads.

```json
{"action":"record","room":"R","readers":["A","B"]}
```

The recorder is the authenticated sender A. Include the recorder and at least one other workspace member. The original reader list is immutable and includes offline members. On success an ordinary workspace update includes this room.

```json
{"room":"R","readers":["A","B"],"joined":["A"],"recorder":"A"}
```

The same audience may have multiple transcripts. One person can be present in only one room at a time. Presence via `join` or `leave` does not grant access to additional material. Retained history is accessible even to a reader who never joined. Only the original recorder can append, including earlier history. Wait for acknowledgments of pending inserts before leaving. Leaving or disconnecting the recorder ends live presence.

### Recovering interrupted delivery

A workspace with `"recovery":1` can resume writes after a dropped socket. After an involuntary disconnect the recorder alone sees the interrupted room ID in `interrupted`. Only that recorder, resubscribed under the same membership and device key, can insert missing phrases into that document. The server checks the original reader set, admission keys, expiry and phrase revision on every write. This capability authorizes appends until explicitly closed. The relay cannot distinguish previously queued text from new text. The client retries only its saved queue.

Reconcile all pages before retrying. Ignore committed inserts and stale changes. Check each local source again at send time. Keep the same phrase ID across retries. Once the queue drains, send `leave` even if the recorder no longer appears live. If a replacement connection arrived before the disconnect, finish the still-joined document instead. An explicit leave, a new recording or expiry ends recovery. A workspace without this capability requires an upgrade before retrying interrupted inserts.

## Write or redact a phrase

```json
{"action":"phrase","room":"R","id":"P","order":1776112000000,"base":0,"boxes":{"A":"...","B":"..."}}
```

* `order` is the original onset in Unix milliseconds, in the range 1 through 253402300799999. Within a room sort by `(order,id)`. Backfilled phrases can arrive in any order.
* `base:0` inserts an unused phrase ID. Edits require the exact current revision and preserve the original order and ID. Every original reader still authorized in the workspace may edit or redact during or after recording.
* For inserts, edits and redactions seal a separate payload for every reader, including the writer. Bind the room, phrase, order, next revision, recorder, editor, deletion flag, sorted audience and recipient in authenticated client data. Each standard Base64 envelope holds at least 28 decoded bytes and at most 4096 encoded characters. The entire request is limited to 24576 bytes.
* Redaction requires an existing revision, `"deleted":true` and fresh sealed deletion markers for the entire original audience. No cleartext, prior text, title or source is included in the marker. The server replaces every recipient copy with its corresponding authenticated tombstone. Empty envelopes, missing recipients and null markers are invalid. Clients must authenticate the marker and its context before removing text. No future revision is allowed. Clients must remove old local text and invalidate access on receipt. Redaction cannot recall independent exports, disconnected copies or information already supplied to an agent.

A successful write echoes the committed phrase to the writer and pushes a separate frame to each subscribed reader. A receipt confirms persistence, not peer delivery. Each recipient sees just their own `sealed` value. A redaction always carries a sealed value and `"deleted":true`. For other changes `deleted` is omitted or false.

```json
{"type":"phrase","phrase":{"room":"R","id":"P","order":1776112000000,"revision":1,"recorder":"A","editor":"A","readers":["A","B"],"sealed":"...","expires":1778704000}}
{"type":"phrase","phrase":{"room":"R","id":"P","order":1776112000000,"revision":2,"recorder":"A","editor":"B","readers":["A","B"],"deleted":true,"sealed":"...","expires":1778704000}}
```

A stale, expired, unauthorized or incompatible phrase mutation receives `{"type":"conflict","room":"R","id":"P"}` without disclosing any current revision. Reconcile first. Never automatically overwrite the latest revision. Malformed, oversized or failed requests may return `{"type":"rejected"}`. If there is no receipt, fetch the latest state before assuming failure.

## Retention and trust boundaries

The operator can set `STENO_RETENTION_DAYS` to an integer from 1 to 365, default 30. New documents fix their expiry at creation, including backfilled phrases. Corrections and redactions do not extend it. Changes to this setting apply to future documents only. All document data carries the existing numeric DynamoDB TTL field `expires` in Unix seconds. Application checks exclude expired rows before background deletion. This is a server retention policy. It does not expire local copies.

A room manifest stores the original recorder and reader identities bound to their enrolled device keys and membership lifetimes. A removed member loses access even after readmission. A changed audience blocks new encrypted content, while remaining original readers can redact existing phrases. A transaction checks the current workspace revision, unexpired manifest and conditional phrase head, then replaces all recipient projections in place. No earlier ciphertext remains in the active table rows. One permanent digest of each claimed random room ID, without a timestamp, reader list or content, prevents replay after TTL cleanup. Legacy mailbox rooms cannot reuse these IDs. The legacy mailbox independently retains packets for at most seven days of read access, or until acknowledged. Live document presence expires with the manifest even when the socket is refreshed. The workspace roster persists separately.

The relay sees room membership, presence, envelope sizes, timing, ordering, editor IDs and tombstones. It enforces write authorization but cannot validate sealed plaintext. A malicious service can withhold or replay data. Clients must persist the highest authenticated revision and final tombstones. A fresh device cannot establish completeness from the service alone. Recipients must authenticate payloads, reject invalid identities, and compare trusted keys outside the service.

## Code-only upgrade check

An operator with direct Lambda invocation permission can send exactly `{"check":"workspace"}`. Expect `{"healthy":true,"documents":1,"retentionDays":30}` with the configured retention period. This checks a strongly consistent read of an initialized workspace, including the revision and owner membership. A missing, unreadable or inconsistent workspace returns `healthy:false`. The check never sends a socket frame, changes the roster or returns identifiers. API Gateway wraps incoming commands in a separate event and cannot trigger it. Test real connections and writes separately.

## Local checks

From `infra/relay`, run `cargo test --locked --offline --all-targets` and `cargo clippy --locked --offline --all-targets -- -D warnings` with cached dependencies. The rehearsal uses in-memory storage and no network. Its reconnect test covers out-of-order inserts, edits, final redaction and pagination. A real deployment still needs a smoke test for conditional writes, throughput and reconnecting clients. Each write scales with audience size. Keep bursts and backfill concurrency low under the pilot table's capacity limits.
