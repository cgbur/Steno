# Steno

Steno is a native macOS timeline for keeping spoken ideas and typed notes together. Start a solo session, talk, type a link while you speak, then search for the moment you need. English transcription runs on the Mac.

**Local developer preview.** My Notes saves typed notes and transcripts in an encrypted database on this Mac. People, groups, private chats and invitations are fictional examples. Two Macs can use My Notes independently. The SwiftUI app cannot exchange messages or join a shared session. A separate Rust harness exercises encrypted one-to-one delivery on loopback.

## Run on Apple silicon

Use installed Cargo and rustc, Apple Command Line Tools (Swift and Clang), Git and CMake. Tested with Rust 1.100.1 and Swift 6.4.4. Build a separate variant if an older build is running. Older memory-only builds lose their contents on quit and have no automatic import path.

```sh
./build.sh
open target/Steno.app
```

The first build needs internet access to fetch locked Rust crates, a pinned [Handy transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) checkout and roughly 505 MiB of checksum-verified GGUF weights. The build copies Cohere Transcribe 2.0 Nano Q8_0 and Silero VAD 6.2 F32 into the ad hoc signed bundle. Git ignores the local models/ and target/ directories.

For a separate installation alongside an older build, run `./build.sh --preview` and open `target/StenoPreview.app`. Each bundle identifier has independent preferences, history and key. Use `open target/StenoPreview.app --args --demo --practice` for a simulated session with no microphone or network. Omit `--practice` to browse the fictional library.

## Try it

1. In **My Notes**, type a note and press Return. **⇧⌘R** or **Start** requests microphone permission. A compact entry shows the start time. Only typed notes appear underneath. The mic in the composer changes to a waveform while it detects speech. **⇧⌘R** pauses or resumes the same transcript. **Stop** finishes the last phrase and collapses the entry. Stop before quitting.
2. Click **View transcript** to read along. Click the header to fold it away. An inline ellipsis marks unfinished speech. Use the text-size button to enlarge the words. Select across paragraphs and copy with **⌘C**, or use **… → Copy Transcript** for the whole transcript with times, speakers and typed notes. Only finished, unredacted entries are included. A clipboard copy is outside Steno’s encrypted store. Use the timestamp menu to edit or redact a phrase. Notes sent during capture or pause belong to that transcript. Standalone notes survive transcript deletion.
3. Choose the input beside Start or in Settings (⌘,). System Default follows macOS. A selected device must be present. If it disconnects, reconnect it or explicitly choose another input and retry. Check System Settings → Privacy & Security → Microphone and Sound → Input. Rebuilding an ad hoc signed app can trigger permission prompts.
4. **⌘K** finds conversations and **⌘F** searches content. Use **Filters** to change scope, author or type. Tab switches categories with the same query. Use arrows and Return to jump, Escape to dismiss. **⇧⌘P** opens commands. Slash outside a field opens search. In a composer try `/search`.
5. Open Night train and search for `tmtbl` or `timxtablx`. Pick a person to see a private demo thread. Try Session History or **⇧⌘R** to preview an invitation, simulate joining, then end the simulation. Demos never send messages or start recording. You can switch while My Notes records. Its sidebar indicator and Stop control stay visible and demo text stays separate. Switch back to My Notes to continue. Demo changes disappear on quit.

## Local checks

```sh
cargo test --locked
cargo clippy --workspace --all-targets --locked -- -D warnings
target/Steno.app/Contents/MacOS/Steno --check
./test-audio.sh
./test-ui.sh
./test-pair.sh
codesign --verify --deep --strict target/Steno.app
```

The UI check mounts a separate native view, exercises its actions with simulated microphone events and a temporary database, then saves synthetic screenshots in `target/ui/`. It requires a graphical login. The Rust tests cover SQLCipher, FTS5, wrong keys, redaction, ordering and a loopback status exchange. The app check uses temporary databases and tests history, presentation, search and input selection. To exercise Keychain with a disposable random item, run the executable with `--check-keychain`.

The audio script uses installed macOS Samantha and Eddy (English US) voices and afconvert. It writes synthetic fixtures under target/ and checks exact phrases, silence, pause splitting, final flush, format changes and delayed decoding with interleaved typing. Pass a variant path as the first argument to test that bundle. Voice labels identify fixtures. Steno does no speaker recognition. Real permission prompts, physical device changes, noisy rooms and extended live capture need hands-on testing.

## Privacy and limits

Microphone audio is processed in memory. There is no cloud fallback or system-audio capture. Steno stores personal text, timestamps and the search index in `~/Library/Application Support/<bundle identifier>/notes.sqlite3`. Rust checks [SQLCipher](https://www.zetetic.net/sqlcipher/sqlcipher-api/) before using the database. A random 32-byte secret is kept in a [non-syncing Keychain item](https://developer.apple.com/documentation/security/ksecattrsynchronizable). An unavailable key or unreadable database blocks access. Keep the original file and key together. There is no recovery service or automatic expiry.

Redaction removes local text from the live database, previews and search. It cannot recall copies or guarantee forensic erasure. Unlocked processes, backups, OS snapshots, swap and crash reports remain relevant. Opening a link may launch a browser.

The standalone development relay and the app’s optional `--check` probe use only fixed status messages. A false probe is normal. The separate encrypted test runs its own short-lived loopback relay. It never reads My Notes.

## Two-client local test

Run `./test-pair.sh target/StenoFlow.app` after building the Flow variant. For the default bundle use `./test-pair.sh`. The script passes the two recognized synthetic sentences from the audio check to independent Rust devices. For a faster protocol-only test with fixed strings, run `cargo test --locked -p steno-peer -- --nocapture`.

The two clients run on separate threads with independent keys and temporary SQLCipher files. They authenticate pinned keys with [Noise KK](https://noiseprotocol.org/noise.html) via [snow](https://docs.rs/snow/latest/snow/) and exchange encrypted updates and receipts over actual loopback WebSockets. Tests cover rejected keys and altered ciphertext, lost receipts, duplicate delivery, offline edits, restart, ordering, redaction and batch limits. A plaintext scan of frames and files is a regression check, not a security audit.

The harness supplies the trusted public keys directly. It has no user-facing pairing, account authentication, remote mailbox, group membership or GUI integration. Both devices must reconnect together. See [interaction decisions and remaining work](docs/interaction.md).

## Relay operations

Run `cargo run --locked -p steno-relay` for the local status listener. It emits aggregate JSON counters to stderr every 15 seconds. See [relay operations and the proposed AWS design](docs/relay.md) for the metric definitions, failure behavior, capacity limits and an example cost calculation. No hosted services are required.
