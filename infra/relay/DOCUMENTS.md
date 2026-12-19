# Versioned transcript protocol

The Mac and the relay ship separately. The existing WebSocket route, table and runtime permissions support these operations. Upgrade the function to enable scoped reads and bounded retries.

## Connect and reconcile

Use the normal authenticated socket and `sync` command. A compatible workspace adds `"documents":1` and `"retentionDays":30` to the workspace frame. If that capability is absent, keep versioned recording disabled. The older mailbox is independent. It has no revision checks or final redaction.

On each new socket, issue `{"action":"documents"}` once after seeing the capability. This subscribes the socket to live document changes. The first response includes a refreshed workspace frame with any active recordings followed by a page of current revisions. Avoid subscribing in response to every roster update.

```json
{"type":"documents","phrases":[],"next":null}
```

### Workspace membership

Only the owner receives a true `guardedRemoval` field on a compatible workspace frame. Show removal for other members only. Capture their ID, current device key, account and the workspace version when the owner opens confirmation. Recheck these before sending `{"action":"revoke","id":"M","version":42}`. The relay checks ownership and the expected version in the same conditional update. A stale confirmation cannot remove a new enrollment of the same identity. The legacy unversioned command is still accepted from the owner.

If the response is lost, use `sync` to read the membership. Ask for fresh confirmation before making a new change. Do not replay revocation. The old membership loses its room grants even if it later redeems a new invite.

### Scoped sync

On a relay advertising `"scopedSync":1`, send a fresh random 64-character lowercase hex `request` ID on each page. Supply `room` for a single transcript, for example after Stop or when reopening a saved copy. Omit it to reconcile the whole inbox after reconnecting. The table partition always comes from the authenticated membership. The room only narrows that partition. Example IDs below are abbreviated.

~~~json
{"action":"documents","request":"Q","room":"R"}
{"type":"documents","request":"Q","phrases":[],"next":null,"paceMs":200}
~~~

* Match the request ID and room before consuming a page. Send the opaque `next` cursor in `after` with the same scope and a fresh request ID. Continue even on an empty page until `next` is null. A fresh pass starts without a cursor.
* A correlated page reads up to 12 rows. The frame limits its phrase payload to 30 KiB. When the byte limit cuts a page short, continue from the last sent phrase. Legacy clients omit the request ID and still receive at most five rows. A new client talking to an older relay omits both `request` and `room`.
* On a new socket, the first directory can omit live rooms. Confirm `subscribed:true` before restoring deliveries. If the subscription callback is lost, request a fresh `sync`. In older workspaces the flag is absent. Only the current member sees their own `sessionUntil` deadline.
* The optional `received` field counts recordings addressed to the current membership by other recorders. It increments in the transaction that opens a document. It survives socket changes and resets on re-enrollment. If its increase exceeds the number of new live rooms since the last workspace update, a recording may have ended unseen. Reconcile the inbox once. No other member sees this count.
* Live pushes can interleave with page responses. Merge by room, phrase ID and highest verified revision. Keep final tombstones even when a stale phrase arrives later. A missing row never implies deletion. Restart an interrupted pass after reconnecting.
* The reader refreshes the affected document when the recorder leaves. Reopening that document also refreshes its revisions. A missed push can therefore be recovered without polling all transcripts.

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

A successful write echoes the committed phrase to the writer and pushes a separate frame to each authorized, subscribed reader. Those callbacks run concurrently within the Lambda invocation. Any reader may receive their copy before the writer gets a receipt. A receipt confirms persistence. A recipient may still be offline. Each recipient sees just their own `sealed` value. A redaction always carries a sealed value and `"deleted":true`. For other changes `deleted` is omitted or false.

```json
{"type":"phrase","phrase":{"room":"R","id":"P","order":1776112000000,"revision":1,"recorder":"A","editor":"A","readers":["A","B"],"sealed":"...","expires":1778704000}}
{"type":"phrase","phrase":{"room":"R","id":"P","order":1776112000000,"revision":2,"recorder":"A","editor":"B","readers":["A","B"],"deleted":true,"sealed":"...","expires":1778704000}}
```

A stale, expired, unauthorized or incompatible phrase mutation receives `{"type":"conflict","room":"R","id":"P","base":1}`. The base is the sender's claimed revision. Reconcile first. Never automatically overwrite the latest revision.

### Delays, retries and loss of access

The relay can include `paceMs` on a page or the writer's receipt. Use it to space consecutive requests of that type from the previous send time. The hint is bounded to 200–4,000 ms and uses the database response's capacity counters. An idle connection can send immediately.

A transaction cancelled by contention or throttling can be retried after checking the roster and current revision again. Persistent temporary failures can produce `{"type":"retry","request":"Q"}` or `{"type":"retry","room":"R","id":"P","base":1}`. The Mac retries the matching page or the *identical sealed mutation* once. A lost receipt for a committed mutation is answered from that writer's stored projection if it still matches. Never reseal a new correction on a later base automatically. Reconcile on a new socket if the second receipt fails.

A gateway error without an application frame type does not acknowledge a command. Keep the receipt or page deadline. For an unambiguous 429, back off the single pending request. Never turn this into a second edit, recording or invite.

For a previously verified contributor, a Mac can still authenticate an existing projection with its pinned key after the person leaves. This does not authorize publishing new text. When a new revision needs verification or a save fails, withhold that document from previews, search, export and agent snapshots. A successful save clears only the holds covered by that revision or a newer one.

A missing response to Start or Stop calls for a roster refresh. Never resend a new recording or invite automatically. Invalid requests may return `{"type":"rejected"}`. A displaced, revoked or expired socket may receive `accessEnded`. Clear its session and stop retries. Callback delivery is best effort. The relay checks the active socket on every operation regardless of callback success.

## Retention and trust boundaries

The operator can set `STENO_RETENTION_DAYS` to an integer from 1 to 365, default 30. New documents fix their expiry at creation, including backfilled phrases. Corrections and redactions do not extend it. Changes to this setting apply to future documents only. All document data carries the existing numeric DynamoDB TTL field `expires` in Unix seconds. Application checks exclude expired rows before background deletion. This is a server retention policy. It does not expire local copies.

A room manifest stores the original recorder and reader identities bound to their enrolled device keys and membership lifetimes. A removed member loses access even after readmission. A changed audience blocks new encrypted content, while remaining original readers can redact existing phrases. A transaction checks the current workspace revision, unexpired manifest and conditional phrase head, then replaces all recipient projections in place. No earlier ciphertext remains in the active table rows. One permanent digest of each claimed random room ID, without a timestamp, reader list or content, prevents replay after TTL cleanup. Legacy mailbox rooms cannot reuse these IDs. The legacy mailbox independently retains packets for at most seven days of read access, or until acknowledged. Live document presence expires with the manifest even when the socket is refreshed. The workspace roster persists separately.

The relay sees room membership, presence, envelope sizes, timing, ordering, editor IDs and tombstones. It enforces write authorization but cannot validate sealed plaintext. A malicious service can withhold or replay data. Clients must persist the highest authenticated revision and final tombstones. A fresh device cannot establish completeness from the service alone. Recipients must authenticate payloads, reject invalid identities, and compare trusted keys outside the service.

## Code-only upgrade check

An operator with direct Lambda invocation permission can send exactly `{"check":"workspace"}`. Expect `{"healthy":true,"documents":1,"scopedSync":1,"retentionDays":30}` with the configured retention period. This checks a strongly consistent read of an initialized workspace, including the revision and owner membership. A missing, unreadable or inconsistent workspace returns `healthy:false`. The check never sends a socket frame, changes the roster or returns identifiers. API Gateway wraps incoming commands in a separate event and cannot trigger it. Test real connections and writes separately.

## Local checks

From `infra/relay`, run `cargo test --locked --offline --all-targets` and `cargo clippy --locked --offline --all-targets -- -D warnings` with cached dependencies. From the repository root, run [the Mac workspace suite](../README.md#local-rehearsal) to exercise the ignored loopback driver. It requires an ephemeral test gateway and database. A real deployment still needs a two-device check.
