# One meeting, one Steno

**Design proposal for the next protocol.** See the [pilot boundary](#pilot-boundary) before testing. No infrastructure migration is required to test private capture.

## The promise

One person can say “I’ll Steno this.” Everyone keeps using their existing meeting tool. A participant on a phone needs no installation. A colleague who was absent can open the same conversation later if explicitly included. The useful artifact is a readable transcript with a stable reference to the decision.

### Before, during and after

1. **Start.** After getting permission, press ⌘N in Steno. The mic starts immediately, subject to macOS permission. No title, account, connection, calendar or setup step. The mic and Stop control remain visible. Choose a playing app to include its output. Name the app in the control and warn that all its tabs and windows count. Never default to system-wide audio. Muting the mic leaves the selected app audible. Stop drains both tracks.
2. **Read.** A page with a quiet previous thought, a large current thought, and a thin history of completed phrases. No timer, speaker guesses, notes, chat or sign-in prompts. Speech indicators respond to detected input. Ink settles only when text is saved. Open the full transcript for selection, editing and timestamp navigation. A mic can hear several people and the meeting app can play many voices. Only show sources when useful.
3. **Name and share.** Type `Station reading @ma` in the title. Return resolves a verified device suggestion to a removable chip. Typing, pasting or accepting a completion grants nothing. Only explicit confirmation can share. The recorder sees the workspace, complete names and exactly what they will receive. A new recipient needs one deliberate decision about whether to include the earlier conversation. Offer **Share from now** by default and **Include earlier transcript** only when the recorder reviews the scope. Never include other transcripts.
4. **Receive.** A new live row appears in the same date-grouped library. It shows the verified sender and a Live indicator even before the first words. Open to read, with no join, permission prompt or mic. A closed Steno stays in that row. No unread count. No extra inbox. A recipient who opens late sees the permitted history to date.
5. **Revisit.** ⌘K finds titles, handles and people. ⌘F searches locally available passages. A match opens the passage in context. Copy a scoped agent link, then ask a question in your existing agent. There is no separate summary tool.

## Trust and ownership

Use **one recorder and equal editorial rights**. All current participants can correct or redact any portion they can read. Redaction also applies to the recorder. Only the recorder changes access and the audio sources. Otherwise one person could quietly forward everyone’s conversation to a new reader. Display every reader change. Never interpret a contact tag as proof of who spoke. Anyone can leave. If the recorder disappears, existing readers can still read and redact their copies. No silent transfer of ownership.

One app works offline or connects to a single trusted workspace. One deployment serves one directory. A personal deployment requires admission and authentication. A managed deployment can use its own identity provider and membership policy without invitation links. Bind each identity to the provider issuer and immutable subject, scoped by workspace. Display names and aliases are mutable, non-authoritative search terms. Keep the picker local to admitted members and pin device keys independently. Unknown, changed or unverified devices never receive content automatically. No global directory.

Disconnect closes the socket, cancels pending sends, drops directory suggestions and agent grants, and locks the workspace partition. Private transcripts remain available. Reconnecting requires the same identity and a sync before showing shared content. Leaving membership and erasing the local partition are separate, explicit operations. Never silently import a workspace’s text into a second workspace. The recorder should see one document even when some intervals were private.

## Local data and delivery

- Keep SQLCipher and the Keychain-backed database key independent of network identity. Use one encrypted private store and an isolated encrypted store per workspace and account. Preserve legacy databases read-only during any migration. Separate a local capture ID from the opaque shared ID. A local mapping links them. Display one row per transcript. Never deduplicate unrelated documents by title or text.
- Store transcript metadata, access revisions, reader intervals, finalized phrases (random stable ID, onset, duration, input source, text, revision), a durable outbox, receipt cursor, and redaction tombstones. Use transactional FTS5 updates. Keep unfinished audio and VAD buffers ephemeral. No raw audio persistence or audio upload.
- Start and continue capture independently of connectivity. Save finalized phrases locally before scheduling encryption. Never publish unconfirmed private history. Recheck grants and device keys before flushing an outbox. Suspend sharing if authorization is uncertain. On a disconnect, visibly distinguish private capture from pending sync. A stale client cannot advance the audience.
- Retain the existing WebSocket gateway, Rust Lambda and DynamoDB initially. Split the hot workspace item into workspace member, short-lived connection, transcript access, versioned encrypted content, and per-device inbox records. Use a conditional write per document revision rather than rewriting the roster per phrase. Events have stable IDs for idempotent retries. Push is a wakeup. Fetch missing revisions on reconnect with a bounded cursor. Store one encrypted content body plus authorized wrapped keys or references. An ACK deletes that delivery pointer only. Never put titles, transcript text or keys in routing logs.
- Begin with a **seven-day retrieval window** for encrypted shared text after Stop, subject to review. Expire abandoned live sessions by a recorder lease and bound each live item’s lifetime even if no Stop arrives. Read paths must reject expired data. [DynamoDB TTL](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/TTL.html) performs later cleanup. No indefinite server archive, remote audio, search service, S3 queue, additional paid telemetry or scheduled sweeper. After expiry a never-synced reader sees “No longer available.” Do not present a recoverable backup.
- A short content window cannot handle a returning reader’s stale edits by itself. Retain a small authenticated current access revision and deletion manifest while the transcript remains shared, independent of content TTL. Compact superseded revisions. Show cached shared content only after reconciling removals and redactions. If keys, manifest or freshness cannot be established, fail closed for that shared item. Private transcription and search continue offline. Reconcile the recorder’s linked ranges too. Document this availability trade-off before release.

## Access changes and privacy

A client must authenticate every edit and audience change against a verified device and current membership revision. The relay can route ciphertext, deny requests and throttle abuse. Treat relay membership assertions alone as insufficient. Design the next version around an independently reviewed group protocol such as [MLS](https://www.rfc-editor.org/rfc/rfc9420.html) with verified device credentials. Require recorder authorization for audience changes. Bind ciphertext to workspace, transcript, epoch, event and sender. No custom key schedule.

Adding a reader starts a new epoch. An explicit history grant packages only permitted, already-sanitized text under fresh keys. Never hand over earlier epoch secrets. Removal cuts off future keys, messages and outstanding delivery permissions, including on reconnect. Already exported content, previously delivered packets and a compromised Mac are outside the recall guarantee. The relay still sees participant IDs, message timing and sizes.

A correction replaces a phrase at a checked revision. Concurrent corrections require reloading the current text. Redaction wins over late edits and replay. For a selected span, retire affected phrase IDs and replace with new, sanitized fragments atomically. A conflicting or stale redaction must hide the disputed phrase while reconciling, never apply offsets to different text. Remove superseded ciphertext, snippets, cached previews, search terms, outstanding sends and agent grants. Keep a minimal marker without the old words. Do not claim forensic erasure. Show “Pending sync” until acknowledged. Make bulk deletion of local files distinct from redaction for everyone.

## Search and agent access

Sync authorized text automatically within the retrieval window. Index on insertion, correction and redaction, without a startup rebuild or remote plaintext search. Stream the newest page first. Show whether older results are still syncing. Keep search partitioned by workspace. Match names against tagged readers, never inferred speakers.

Keep MCP read-only. Resolve opaque references through local authorization. Default to one selected transcript up to the approval point for at most 15 minutes. Each page checks the account, access revision, redactions, expiry and approved upper bound. Exclude pending text. A request for the current meeting must use an explicit grant, never whichever library row happens to be focused. Revoke on disconnect, removal, redaction or expiration. External agents can retain text already returned.

## Pilot boundary

The current pilot uses separate personal and delivery stores, a fixed reader list for each sharing interval and seven-day, delete-on-ACK envelopes. **Share from now** publishes new finalized text and a title with the next eligible phrase. A short guard around confirmation excludes decoder lead-in. Stop sharing ends that interval. Changing recipients requires a fresh interval. The pilot has no retroactive grants or synchronized redaction. Editing or deleting the private transcript leaves delivered copies intact. The pilot still has a separate shared library and supports legacy clients. Do not use it for sensitive meetings.

## Release gates

1. Test the quick start, cancellation, muted mic with app audio, closing the selected app, three-channel input, permission denial, long speech, overlapping output, headphone bleed and app sleep on real Macs.
2. Prove a passive recipient can open, search and grant an agent a live transcript without ever enabling capture. Check wrong identity, expired mail, late join, changed device, reordered packets and an interrupted Stop.
3. Exercise adding and removing readers with a stale client, concurrent corrections and redaction while offline. Assert absence of redacted terms in local and agent search after restart. Test access expiry independently of physical TTL deletion.
4. Version the wire protocol. Block clients that cannot honor redactions from joining new documents. Verify migration on disposable copies, measure costs and review the threat model before enabling any new cloud path. Remove legacy paths only after a verified rollback window.
