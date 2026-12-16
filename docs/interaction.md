# Steno interaction decisions

## Personal history

My Notes is continuous. A successful Start appends a compact transcript. The static illustration carries no timing or volume information. Typed notes stay visible while new speech stays folded away. Pause drains it, Resume keeps its identity, and Stop collapses it after finalization. The summary uses the first surviving phrase. Rename changes the title. Typed notes submitted in My Notes during capture or pause belong to the open transcript. Outside it, notes are independent. A schema upgrade keeps all historical standalone notes independent because their original intent cannot be inferred. During final drain new submissions are disabled. Edits preserve identity and time. Removed entries cannot be edited. Manual deletion requires confirmation. Redaction leaves a marker and removes the text from previews and indexed search.

View transcript expands the same entry. Consecutive phrases share a native selectable text view. A quiet ellipsis marks pending speech. The elapsed gutter sits outside the selection. Click a timestamp for wall times, correction and redaction. Wide views place typed notes beside speech. Compact views interleave them. Manual scrolling pauses follow and a separate footer returns to the latest phrase. Only the small mic symbol in the composer responds to voice activity. There is no ticking clock.

Copy Transcript reads all pages for that transcript, including typed notes, in capture order. The clipboard receives plaintext only on request. Removed entries, unfinished speech and join notices are omitted. Copies already made cannot be recalled.

## Fictional conversations

The sidebar stays in a fixed order. Selecting a person or group opens its own demo thread with local clock times and calendar breaks. Shared sessions have separate titles and dates in Session History. Start Session previews a simulated invitation. Joining opens a separate practice timeline and ending returns to the original destination. Only You can redact your own messages. Join and removal notices illustrate intended behavior without enforcing remote membership. Changing rooms keeps capture pinned to My Notes. The sidebar shows its state and offers Stop from another room. Drafts and edits retain their original destination.

## Speech

AVFoundation supplies PCM audio. A bounded queue decouples capture from serial CPU inference. Audio is converted to 16 kHz mono. Silero evaluates 32 ms frames with 0.50 onset and 0.35 continuation thresholds. Steno keeps 256 ms of leading context and requires four voiced frames before decoding. Silence normally ends a phrase after 576 ms. After eight seconds, a 192 ms pause is sufficient. A forced split at about 15 seconds can cut words. Brief or quiet utterances can be missed.

Capture and decoding have separate queues. The input budget is six seconds or 24 MiB. The decoder budget is sixty seconds or 5 MiB. Overload stops capture with an explicit warning. Conversion changes rebuild the resampler while preserving the speech clock. An explicitly selected missing device never authorizes recording from another device.

Speech reserves its place at onset and receives a single final result or disappears for noise. Steno uses Handy’s library directly with its own capture, segmentation and presentation. It shows no estimated confidence.

## Navigation and search

⌘K and ⌘F open Conversations and Content inside one panel. Tab changes category and keeps the query. Escape closes the panel. ⇧⌘P opens app commands. ⇧⌘R starts, pauses or resumes transcription in My Notes. In a demo conversation it previews an invitation. Slash outside a field opens content search. At the start of an eligible draft, /start, /history and /search offer contextual actions. Escape keeps the literal draft. Embedded slashes remain ordinary text.

One Filters menu holds scope, type and author. Demo content search scopes to here or all examples, with authors derived from visible messages. Demo conversations include private demo threads, groups and session history. My Notes searches only the encrypted store. Newest-first pages contain 50 records. SQLite triggers maintain FTS5 in the same transaction as edits. Swift checks up to 160 indexed matches plus 240 recent records. Old approximate matches can be missed. Search jumps may load intervening pages synchronously. Large archives still need profiling.

Search folds case and accents, accepts fragments and ordered noncontiguous characters, and checks word edit distance. Terms of four or five characters allow one edit and longer terms allow two. Each query term must match. Exact fragments rank before approximate matches. Notices, pending rows and removed entries are excluded.

## Local pair experiment

The peer library accepts loopback socket addresses only. Each encrypted store binds to one endpoint and one pinned peer. The harness compares public keys with independently generated device values held in the test process. Database secrets are separate from Noise private keys. The test keeps database secrets in memory for reopening and deletes temporary stores on completion.

The test relay accepts two WebSocket connections on an ephemeral loopback port. Routes assign roles only. Device authentication comes from a fresh `Noise_KK_25519_ChaChaPoly_BLAKE2s` handshake with a versioned endpoint prologue. Peers exchange no application data before the handshake completes. The relay can observe addresses, traffic sizes, timing and roles, interrupt delivery or deny service. The status listener never forwards content.

Each client queues the latest version of each local entry in SQLCipher. One sync exchanges up to eight pending entries per side, each at most 1024 UTF-8 bytes. The receiver derives authorship from the paired channel and commits a batch before acknowledging the exact numbers and revisions. A lost receipt leaves updates queued. A duplicate cannot append another copy. A removed row cannot be edited back into existence. Peers order by capture wall time, author public key and local sequence. This resolves ties deterministically but cannot correct clock skew. This is a pair prototype with no remote queue, automatic retries or recovery after device loss.

## Remaining work

- [ ] Test real microphone authorization, hot disconnects, long sessions, noise, sleep and recovery. Exercise VoiceOver, keyboard focus and scroll preservation under load.
- [ ] Plan recovery and migration for local keys and databases. Preview retention effects before offering any purge. Keep manual deletion as the default and never delete automatically today.
- [ ] Keep personal storage independent of accounts and relay addresses. Design configurable endpoints and replaceable authentication behind a common interface. Scope identity, sessions, device trust and credentials per server. Reject cross-endpoint credential forwarding, including redirects.
- [x] Exercise encrypted two-client delivery on loopback with independent identity keys, encrypted stores and authenticated updates.
- [ ] Design human-verifiable device invitations, app pairing, protected network transport, account authentication, mailbox limits and membership key changes. Review the protocol and key lifecycle before enabling real private communication.
- [ ] Test separate DM and group access, late joins, author ordering, reconnect, revocation and redaction propagation across two Macs.
- [ ] Review redistribution terms, signing, notarization and upgrade permissions before distribution.
