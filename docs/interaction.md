# Steno interaction decisions

## Product direction

Steno works alongside an existing call. Start a transcript, find a passage, then reuse it with an explicitly approved [thread link](agent.md). No inbox or separate chat is needed.

## Connections and people

**Available today.** Private transcription needs no account. People shows local labels. Selecting one opens content search with the matching name. The demo directory is separate. In Shared examples, ⌘K finds a prior thread or prepares a new one with the matching readers. Review the exact names before starting. The exercise uses scripted speech and fictional accounts. It sends no invitations and never starts the microphone.

**Proposed connected flow.** Use one optional connection at a time. No extra workspace or room setup.

1. Choose **People → Connect**. Enter the server URL once, review the server identity and sign in using its configured provider. Keep private capture available even when sign-in fails. Changing servers clears directory suggestions and requires fresh authentication. Private transcripts and names stay local.
2. The directory returns only people the signed-in account may discover. An invitation-only server shows accepted contacts. A managed server can offer an authorized roster. Never expose a public account lookup. Match names locally within that set. Bind selections to the connection and stable account and verified device identities. A matching name alone grants nothing.
3. ⌘K shows matching history and **Start with…**. Review readers once. Anyone included at the start can receive the transcript even while offline. Joining a live view and turning on a microphone are independent choices. A single mic can supply the whole conversation.
4. **Readers** shows the actual audience. Adding someone defaults to future phrases. Earlier content requires separate contributor approval. Removing someone stops future delivery. Do not imply that their earlier copies disappeared.
5. If authorization or device identity changes, block new sharing until access is verified again. Private labels, directory discovery, reader access and agent grants each have separate scopes.

The [encrypted mailbox](mailbox.md) currently has a fixed roster. Remote sign-in, a live directory and cryptographic membership changes still need implementation.

## Personal history

Start appends a transcript after the microphone starts successfully. Mute drains the current phrase and stops Steno’s input. Unmute continues the same entry. Stop closes it. The compact artwork responds to speech, respects Reduce Motion and gains detail as phrases accumulate. A check indicates saved speech. Hover for the last phrase. Existing standalone notes and typed entries remain accessible.

Click the time to inspect, correct or redact a phrase. Consecutive phrases share a selectable native text view. Manual scrolling pauses follow. Copy Transcript reads all pages in capture order, including earlier typed notes. Removed entries, unfinished speech and join notices are omitted. The clipboard receives plaintext on request.

## Shared examples

The library includes a fictional live transcript and completed examples. Select one or more faces to show past transcripts with everyone selected. Start with people opens a reader review. The live card shows presence alone. View starts scripted playback with the demo mic off. The mic button adds a sample contribution. Mute demo keeps incoming phrases running. Next phrase advances the finite script manually. Browsing away preserves participation. Leave exits. The hikers example keeps two simulated participants until the demo menu ends their participation. Locally started practice transcripts close on leave. Only examples you took part in appear in history. This illustrates the flow without network membership or cryptographic access enforcement. Any existing private capture continues separately.

### Reader access in the practice transcript

The Readers panel models a reader separately from a speaker. A reader included from the start can see speech without contributing any audio. Each reader has a set of delivered phrase IDs. Adding a reader from now on includes the next finalized phrase. Removing a reader stops delivery and preserves the phrases already received. Restoring future access leaves gaps intact. Sharing the entire thread requires a separate simulated approval from all contributors and fills those gaps. The panel projects the latest visible speech from the original rows, so a redaction also applies to a former reader’s preview. Leaving the practice transcript makes the previews read-only.

This is a local UI simulation. The relay, personal people labels and MCP link permissions never consult this model. A real group implementation would need authenticated membership changes, key rotation and explicit consent for any transfer of earlier history.

## Speech

AVFoundation supplies PCM audio. A bounded queue decouples capture from serial CPU inference. Audio is converted to 16 kHz mono. Silero evaluates 32 ms frames with 0.50 onset and 0.35 continuation thresholds. Steno keeps 256 ms of leading context and requires four voiced frames before decoding. Each must contain a sample of magnitude at least 1/32768. This rejects digital silence even if a detector stays high after a split. Real background noise can still trigger recognition. Silence normally ends a phrase after 576 ms. After eight seconds, a 192 ms pause is sufficient. A forced split at about 15 seconds can cut words. Brief or quiet utterances can be missed.

Capture and decoding have separate queues. The input budget is six seconds or 24 MiB. The decoder budget is sixty seconds or 5 MiB. Overload stops capture with an explicit warning. Conversion changes rebuild the resampler while preserving the speech clock. An explicitly selected missing device never authorizes recording from another device.

Speech reserves its place at onset and receives a single final result or disappears for noise. Steno uses Handy’s library directly with its own capture, segmentation and presentation. It shows no estimated confidence.

## Navigation and search

⌘K searches the current library. Personal names live in a separate table inside the encrypted database and cascade on transcript deletion. The People editor accepts up to 32 names per transcript and 160 UTF-8 bytes per name. Suggestions come exclusively from names already on the Mac. There is no contact discovery or identity match. Labels only organize history.

Quick open matches name parts in any order, including initials, accent-insensitive prefixes, scattered letters and small spelling errors. It requires a distinct name component for each term in a people match. Title matches can also combine a topic with a name. The picker reads the name index when opened, then looks up at most 160 name matches and 160 full-text candidates beyond loaded history. ⌘Return on a personal result opens grant review and leaves access unchanged until approval. The With filter in content search narrows records before applying the search result limits. It finds every utterance in labeled conversations regardless of the microphone source.

⌘F searches content. Tab keeps the query when switching. Escape closes the panel. ⇧⌘P opens app commands. ⇧⌘R starts, mutes or unmutes private capture. In the demo library it previews a scripted transcript or returns to the current practice. Slash outside a field opens search. ⌘+ and ⌘− adjust text size and ⌘0 resets it.

One Filters menu holds scope, type and author. Demo content search scopes to here or all examples, with authors derived from visible messages. Personal content search uses the encrypted store. Examples are explicitly selectable as a separate scope. Newest-first pages contain 50 records. SQLite triggers maintain FTS5 in the same transaction as edits. Swift checks up to 160 indexed matches plus 240 recent records. Old approximate matches can be missed. Search jumps may load intervening pages synchronously. Large archives still need profiling.

Search folds case and accents, accepts fragments and ordered noncontiguous characters, and checks word edit distance. Terms of four or five characters allow one edit and longer terms allow two. Each query term must match. Exact fragments rank before approximate matches. When exact results exist, scattered letter matches are suppressed. Notices, pending rows and removed entries are excluded.

## Local pair experiment

**Pairing demo** is a separate local exercise for Maya and Leo. The window shows both stores in one process. Each side creates a new identity, computes a comparison string from both ordered public keys, and needs explicit approval. After five minutes the pending comparison expires. A changed key invalidates approval. The fixture holds the original full keys and pins them before connecting. This flow illustrates verification. It still needs independent review.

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
- [x] Test encrypted mailbox delivery after both writers and their service processes close.
- [ ] Design persistent device trust, account authentication, mailbox limits and membership key changes. Review the protocol and key lifecycle before enabling real private communication.
- [ ] Test transcript access, late joins, author ordering, reconnect, revocation and redaction propagation across two Macs.
- [ ] Review redistribution terms, signing, notarization and upgrade permissions before distribution.
