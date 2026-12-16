# Steno interaction decisions

## Product direction

Start, mark, find and reuse a passage. Steno works alongside an existing call. It has no inbox or unread queue. Audio calls and messaging are outside this preview. If voice is added later, joining audio must leave transcription consent independent. The [local MCP helper](agent.md) accepts an explicitly approved thread link. A live link includes only finalized speech already available to this copy. A finished personal link can be limited to bookmarks. Group history and sharing with absent readers still need an explicit access model.

## Personal history

Start appends a transcript after the microphone starts successfully. Pause drains the current phrase. Resume continues the same entry. Stop closes it. The live entry stays compact until opened. Its artwork changes gently with detected speech, respects Reduce Motion and gains detail as finalized phrases accumulate. The count uses finalized speech only. Hover shows a short excerpt. No running timer is shown. Existing standalone notes and typed entries remain accessible.

⌘B toggles a bookmark on the latest pending onset or the last saved phrase. A discarded pending onset loses its bookmark. Saved bookmarks reference phrase IDs in the encrypted database. They follow corrections. Redaction clears a bookmark and deleting the transcript cascades to it. Selecting a marked moment opens the transcript at the matching passage.

Click the time to inspect a phrase, change a bookmark, correct or redact your words. Consecutive phrases share a selectable native text view. Manual scrolling pauses follow. Copy Transcript reads all pages in capture order, including earlier typed notes. Removed entries, unfinished speech and join notices are omitted. The clipboard receives plaintext on request.

## Shared examples

The library includes a fictional live transcript and completed examples. Select one or more faces to show past transcripts with everyone selected. Start demo creates a practice transcript. Join creates local sample content only from the simulated join time. Next phrase advances a finite script. Browsing away preserves participation. Leave exits. The hikers example keeps two simulated participants until the demo menu ends their participation. Locally started practice transcripts close on leave. Only examples you took part in appear in history. This illustrates the flow without network membership or cryptographic access enforcement. Any existing private capture continues separately.

### Reader access in the practice transcript

The Audience panel models a reader separately from a speaker. A reader included from the start can see speech without contributing any audio. Each reader has a set of delivered phrase IDs. Adding a reader from now on includes the next finalized phrase. Removing a reader stops delivery and preserves the phrases already received. Restoring future access leaves gaps intact. Sharing the entire thread requires a separate simulated approval from all contributors and fills those gaps. The panel projects the latest visible speech from the original rows, so a redaction also applies to a former reader’s preview. Leaving the practice transcript makes the previews read-only.

This is a local UI simulation. The real relay, Nearby, personal people labels and MCP link permissions never consult this model. A real group implementation would need authenticated membership changes, key rotation and explicit consent for any transfer of earlier history.

## Speech

AVFoundation supplies PCM audio. A bounded queue decouples capture from serial CPU inference. Audio is converted to 16 kHz mono. Silero evaluates 32 ms frames with 0.50 onset and 0.35 continuation thresholds. Steno keeps 256 ms of leading context and requires four voiced frames before decoding. Each must contain a sample of magnitude at least 1/32768. This rejects digital silence even if a detector stays high after a split. Real background noise can still trigger recognition. Silence normally ends a phrase after 576 ms. After eight seconds, a 192 ms pause is sufficient. A forced split at about 15 seconds can cut words. Brief or quiet utterances can be missed.

Capture and decoding have separate queues. The input budget is six seconds or 24 MiB. The decoder budget is sixty seconds or 5 MiB. Overload stops capture with an explicit warning. Conversion changes rebuild the resampler while preserving the speech clock. An explicitly selected missing device never authorizes recording from another device.

Speech reserves its place at onset and receives a single final result or disappears for noise. Steno uses Handy’s library directly with its own capture, segmentation and presentation. It shows no estimated confidence.

## Navigation and search

⌘K searches the current library. Personal names live in a separate table inside the encrypted database and cascade on transcript deletion. The People editor accepts up to 32 names per transcript and 160 UTF-8 bytes per name. Suggestions come exclusively from names already on the Mac. There is no contact discovery or identity match. Labels only organize history.

Quick open matches name parts in any order, including initials, accent-insensitive prefixes, scattered letters and small spelling errors. It requires a distinct name component for each term in a people match. Title matches can also combine a topic with a name. The picker reads the name index when opened, then looks up at most 160 name matches and 160 full-text candidates beyond loaded history. ⌘Return on a personal result opens grant review and leaves access unchanged until approval. The With filter in content search narrows records before applying the search result limits. It finds every utterance in labeled conversations regardless of the microphone source.

⌘F searches content. Tab keeps the query when switching. Escape closes the panel. ⇧⌘P opens app commands. ⇧⌘R starts, pauses or resumes private capture. In the demo library it previews a scripted transcript or returns to the current practice. Slash outside a field opens search. ⌘+ and ⌘− adjust text size and ⌘0 resets it.

One Filters menu holds scope, type and author. Demo content search scopes to here or all examples, with authors derived from visible messages. Personal content search uses the encrypted store. Bookmarks only narrows the candidate set before ranking so unmarked passages cannot displace older marks. Examples are explicitly selectable as a separate scope. Newest-first pages contain 50 records. SQLite triggers maintain FTS5 in the same transaction as edits. Swift checks up to 160 indexed matches plus 240 recent records. Old approximate matches can be missed. Search jumps may load intervening pages synchronously. Large archives still need profiling.

Search folds case and accents, accepts fragments and ordered noncontiguous characters, and checks word edit distance. Terms of four or five characters allow one edit and longer terms allow two. Each query term must match. Exact fragments rank before approximate matches. When exact results exist, scattered letter matches are suppressed. Notices, pending rows and removed entries are excluded.

## Nearby

**New Nearby Transcript** opens a separate process. A single-use invitation connects two copies. Joining, approving the comparison code and starting the microphone are distinct actions. The compact transcript shows the most recent speaker and finalized word count. Bookmarks are private to this window. Leaving ends the pair and opens a temporary read-only copy. See the [Nearby pilot](nearby.md) for privacy and delivery limits.

## Local pair experiment

**Pairing demo** is a separate local exercise for Maya and Leo. The window shows both stores in one process. Each side creates a new identity, computes a comparison string from both ordered public keys, and needs explicit approval. After five minutes the pending comparison expires. A changed key invalidates approval. The fixture holds the original full keys and pins them before connecting. This flow illustrates verification. Nearby exercises independent invitations separately. Both designs need review.

A manual step supplies the next scripted utterance at a preset time. Rust routes the encrypted packets through the local text gateway. Disconnect drops both client sessions. Each device can keep its own changes queued until a fresh handshake and delivery. Editing and redacting affect only the speaker’s own records. A marker remains after redaction. Closing or resetting the demo drops the temporary stores and keys. A crash could leave encrypted temporary files behind. Personal history, microphone capture, and agent grants are outside this exercise.

The peer library accepts loopback socket addresses only. Each encrypted store binds to one endpoint and one pinned peer. The harness compares public keys with independently generated device values held in the test process. Database secrets are separate from Noise private keys. The test keeps database secrets in memory for reopening and deletes temporary stores on completion.

The test relay accepts two WebSocket connections on an ephemeral loopback port. Routes assign roles only. Device authentication comes from a fresh `Noise_KK_25519_ChaChaPoly_BLAKE2s` handshake with a versioned endpoint prologue. Peers exchange no application data before the handshake completes. The relay can observe addresses, traffic sizes, timing and roles, interrupt delivery or deny service. The status listener never forwards content.

Each client queues the latest version of each local entry in SQLCipher. The binary harness exchanges up to eight pending entries per side, each at most 1024 UTF-8 bytes. The routed text harness keeps the connection open and sends a batch only when updates are pending. It trims batches to fit the ciphertext budget before encryption. Both sides can send concurrently. An earlier receipt cannot clear a newer pending revision. The receiver derives authorship from the paired channel and commits a batch before acknowledging the exact numbers and revisions. A lost receipt leaves updates queued. A duplicate cannot append another copy. A removed row cannot be edited back into existence. Peers order by capture wall time, author public key and local sequence. This resolves ties deterministically but cannot correct clock skew. This is a pair prototype with no remote queue, automatic retries or recovery after device loss.

## Remaining work

- [ ] Test real microphone authorization, hot disconnects, long sessions, noise, sleep and recovery. Exercise VoiceOver, keyboard focus and scroll preservation under load.
- [ ] Plan recovery and migration for local keys and databases. Preview retention effects before offering any purge. Keep manual deletion as the default and never delete automatically today.
- [ ] Keep personal storage independent of accounts and relay addresses. Design configurable endpoints and replaceable authentication behind a common interface. Scope identity, sessions, device trust and credentials per server. Reject cross-endpoint credential forwarding, including redirects.
- [x] Exercise encrypted two-client delivery on loopback with independent identity keys, encrypted stores and authenticated updates.
- [x] Show two local copies in the native app and exercise both approvals, corrections, offline redaction and reconnect with disposable identities.
- [x] Verify temporary invitations, encrypted delivery and explicit comparison across two local Steno processes.
- [ ] Design persistent device trust, account authentication, mailbox limits and membership key changes. Review the protocol and key lifecycle before enabling real private communication.
- [ ] Test transcript access, late joins, author ordering, reconnect, revocation and redaction propagation across two Macs.
- [ ] Review redistribution terms, signing, notarization and upgrade permissions before distribution.
