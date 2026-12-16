# Steno interaction decisions

## Conversations and ownership

The solo session is the only live destination. Recent shows the last two demo destinations. A person opens a private text thread with separate date tabs for spoken sessions. Groups have dated sessions. The overnight tab spans both local dates. Each example is independent of the Rust solo session. Switching preserves the solo draft and entries. Switching is unavailable during capture and finalization.

Actors in the demo are fictional. The viewer is **You**. Only completed entries by You offer an eraser. A join notice and a redaction marker illustrate how a future shared view might read. They do not implement access control or remote erasure.

## Time and reading order

Every timeline is chronological. Wide session views put speech on the left, elapsed time in the middle and typing on the right. Notices follow the same clock. Narrow windows collapse to one list, as do DMs. System colors, speaker labels and waveform or keyboard symbols distinguish entries without relying on color alone.

Rust records monotonic elapsed milliseconds and wall time for the solo session. Speech uses its detected onset, including when processing completes after a typed message. SwiftUI formats dates and times with local settings. Hover on a timestamp for the full date and seconds.

## Speech

AVFoundation supplies PCM audio. A bounded queue decouples capture from serial CPU inference. Audio is converted to 16 kHz mono. Silero evaluates 32 ms frames with 0.50 onset and 0.35 continuation thresholds. Steno keeps 256 ms of leading context and requires four voiced frames before decoding. Silence normally ends a phrase after 576 ms. After eight seconds, a 192 ms pause is sufficient. A forced split at about 15 seconds can cut words. Brief or quiet utterances can be missed.

The pending row gets a stable ID at onset. It receives one final transcript or disappears for discarded noise. Stop and End drain delivered audio. Quit discards the session. Steno owns segmentation and uses Handy’s library directly. It does not reproduce the full Handy app or estimate confidence.

## Keyboard and search

Commands and destination lookup have separate shortcuts and input focus. Escape closes the active panel. Slash opens search only outside text entry so it remains usable in URLs. The search pane defaults to the current room. Expanding the scope includes the solo timeline, demo DMs and dated sessions. Selecting a hit opens its original timeline and highlights the moment without filtering out the surrounding context.

Search folds case and accents, accepts fragments and ordered noncontiguous characters, and checks word edit distance. Terms of four or five characters allow one edit and longer terms allow two. Each query term must match. Exact fragments rank before approximate matches. Notices, pending rows and removed entries are excluded. Results are computed in memory on the UI thread and have not been benchmarked on large archives.
