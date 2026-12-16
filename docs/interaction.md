# Steno interaction decisions

## Personal history

My Notes is continuous. A successful Start appends an expanded transcript. Pause drains it, Resume keeps its identity, and Stop collapses it after finalization. The summary uses the first surviving phrase. Rename changes the title. Typed notes submitted in My Notes during capture or pause belong to the open transcript. Outside it, notes are independent. A schema upgrade keeps all historical standalone notes independent because their original intent cannot be inferred. During final drain new submissions are disabled. Edits preserve identity and time. Removed entries cannot be edited. Manual deletion requires confirmation. Redaction leaves a marker and removes the text from previews and indexed search.

Consecutive speech shares paragraphs with a static elapsed gutter. An optional speaker index lists loaded phrase starts for finished transcripts and demo sessions. It makes no estimate of volume or duration. A speaker change or substantial gap restores the name and wall time. Use the timestamp menu for individual offsets and own-phrase redaction. Dates and wall times follow macOS preferences. Wide views align speech and notes side by side. Compact views stack them. While following live, a scrolled-away recent note offers a jump back to context. Manual scrolling pauses follow. Focus hides notes while keeping the same capture and composer. Its steady mic label exposes detailed status through accessibility and hover. Errors and final drain stay visible. There is no ticking clock.

## Fictional conversations

The sidebar stays in a fixed order. Selecting a person or group opens its own demo thread with local clock times and calendar breaks. Shared sessions have separate titles and dates in Session History. Start Session previews a simulated invitation. Joining opens a separate practice timeline and ending returns to the original destination. Only You can redact your own messages. Join and removal notices illustrate intended behavior without enforcing remote membership. Changing rooms keeps capture pinned to My Notes. The sidebar shows its state and offers Stop from another room. Drafts and edits retain their original destination. Focus uses actual phrase onsets, including pending detections. Its axis moves only when events exceed the time range. Reduce Motion disables the scale animation and placeholder shimmer.

## Speech

AVFoundation supplies PCM audio. A bounded queue decouples capture from serial CPU inference. Audio is converted to 16 kHz mono. Silero evaluates 32 ms frames with 0.50 onset and 0.35 continuation thresholds. Steno keeps 256 ms of leading context and requires four voiced frames before decoding. Silence normally ends a phrase after 576 ms. After eight seconds, a 192 ms pause is sufficient. A forced split at about 15 seconds can cut words. Brief or quiet utterances can be missed.

Capture and decoding have separate queues. The input budget is six seconds or 24 MiB. The decoder budget is sixty seconds or 5 MiB. Overload stops capture with an explicit warning. Conversion changes rebuild the resampler while preserving the speech clock. An explicitly selected missing device never authorizes recording from another device.

Speech reserves its place at onset and receives a single final result or disappears for noise. Steno uses Handy’s library directly with its own capture, segmentation and presentation. It shows no estimated confidence.

## Navigation and search

⌘K and ⌘F open Conversations and Content inside one panel. Tab changes category and keeps the query. Escape closes the panel. ⇧⌘P opens app commands. Slash outside a field opens content search. At the start of an eligible draft, /start, /history and /search offer contextual actions. Escape keeps the literal draft. Embedded slashes remain ordinary text.

Demo content search scopes to here or all examples, with media and exact From filters derived from visible authors. Demo conversations include private demo threads, groups and session history. My Notes searches only the encrypted store. Newest-first pages contain 50 records. SQLite triggers maintain FTS5 in the same transaction as edits. Swift checks up to 160 indexed matches plus 240 recent records. Old approximate matches can be missed. Search jumps may load intervening pages synchronously. Large archives still need profiling.

Search folds case and accents, accepts fragments and ordered noncontiguous characters, and checks word edit distance. Terms of four or five characters allow one edit and longer terms allow two. Each query term must match. Exact fragments rank before approximate matches. Notices, pending rows and removed entries are excluded.

## Remaining work

- [ ] Test real microphone authorization, hot disconnects, long sessions, noise, sleep and recovery. Exercise VoiceOver, keyboard focus and scroll preservation under load.
- [ ] Plan recovery and migration for local keys and databases. Preview retention effects before offering any purge. Keep manual deletion as the default and never delete automatically today.
- [ ] Keep personal storage independent of accounts and relay addresses. Design configurable endpoints and replaceable authentication behind a common interface. Scope identity, sessions, device trust and credentials per server. Reject cross-endpoint credential forwarding, including redirects.
- [ ] Replace the loopback status experiment with authenticated encrypted transport, verified device invitations, end-to-end content protection and membership key changes.
- [ ] Test separate DM and group access, late joins, author ordering, reconnect, revocation and redaction propagation across two Macs.
- [ ] Review redistribution terms, signing, notarization and upgrade permissions before distribution.
