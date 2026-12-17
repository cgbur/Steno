# Steno

Steno is a private transcript library for macOS. Transcribe a conversation, find the words you need and give your agent a link to that thread. Speech recognition and search run on your Mac. Keep using your usual calling app for audio.

**Local developer preview.** Personal transcription, encrypted history, search, editing and copying work locally. Steno hears the selected microphone only. It does no speaker identification. Shared delivery uses the [local relay and encrypted mailbox](docs/mailbox.md) in developer exercises. Remote invitations are unavailable. Shared examples and the pairing demo use scripted speech. There are no audio calls or hosted accounts. Use **Copy thread link** to ask your agent about a conversation while it’s happening or revisit a saved decision later. The [read-only MCP helper](docs/agent.md) requires explicit approval for one thread at a time.

The [workspace pilot](infra/README.md) is a separate opt-in test path. The default build includes no hosted credentials. For a local Apple silicon disk image, run `./tools/package-mac.sh`. The script verifies the mounted app, helper and checksum. Distribution with Developer ID and notarization uses `--distribute` and requires a configured signing identity and notary profile.

## Run on Apple silicon

Use installed Cargo and rustc, Apple Command Line Tools (Swift and Clang), Git and CMake. Tested with Rust 1.100.1 and Swift 6.4.4. Finish recording and quit Steno before rebuilding. Older memory-only builds lose their contents on quit and have no automatic import path.

```sh
./build.sh
open target/Steno.app
```

The first build needs internet access to fetch locked Rust crates, a pinned [Handy transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) checkout and roughly 505 MiB of checksum-verified GGUF weights. The build copies Cohere Transcribe 2.0 Nano Q8_0 and Silero VAD 6.2 F32 into the ad hoc signed bundle. Git ignores the local models/ and target/ directories.

Open the fictional library with `open target/Steno.app --args --demo`. All preview modes use one app. Quit before switching launch modes. Older test bundles used separate keys and histories. Rebuilding leaves those libraries untouched.

## Try it

1. Open **My transcripts**. Choose an input beside **Start transcript** or in **Settings** (⌘,). Start or ⇧⌘R requests microphone access. Each finished phrase appears in the live reading view. Open **Transcript** to read or copy several lines. **Library** keeps capture running while you browse. Select **Return to live transcript** to go back.
2. Select a passage to copy it. Click its timestamp to correct or redact an individual phrase.
3. **Mute** and **Unmute** control only Steno and keep one transcript. **Stop** drains the last phrase and closes it. Stop before quitting. Use the ellipsis menu to rename, copy or delete a finished transcript. Notes saved by older builds remain readable in their original library.
4. **⌘K** finds transcripts by title, opening words or names. **⌘F** searches passages. Choose **Filters → With** to revisit a conversation with one person. Tab switches between them. **⇧⌘P** opens commands. Use **⌘+**, **⌘−** and **⌘0** for reading size.
5. [Connect your agent](docs/agent.md) once. Choose **Copy thread link** while transcribing, or click the chain beside a finished transcript. Review the selection and paste the link with any question. Live links exclude later phrases and expire when the transcript ends. All links expire within 15 minutes. Revoke with **Agent access**. Your agent may send text to the cloud.
6. Open **Shared examples** to try the fictional flow. Click a name to see your history together. **Start with…** opens a transcript for that person. The pencil opens **New transcript** for multiple readers. Switching to a different live example asks you to leave the current one. Use **Start again** to review a frequent group, or filter past transcripts by participant. On **Trailhead plans**, choose **View** to follow the conversation with the mic off, or click the mic to contribute a sample phrase. **Try demo mic** and **Mute demo** switch modes without leaving. The scene advances automatically every few seconds. **Pause demo** stops playback. Use **Next phrase** to step manually. The latest phrase comes into focus as the previous one recedes. Each mark beneath the participants represents one phrase in speaking order. Hover to preview it or click to open it in context. Choose **Transcript** for continuous, selectable text and **Back to live** to return. Reduce Motion skips the reveal. Browse elsewhere and **Return** without leaving. **Leave** ends your participation. The examples never turn on your microphone or send data. A private recording already in progress continues independently.

For a hands-free preview, quit Steno, run `open target/Steno.app --args --demo --practice` and choose **Play demo**. **Offline maps review** is a fictional product discussion with longer turns and quick replies. It leaves your microphone off. In **Transcript**, click a time beneath a speaker to inspect the original phrases. Each keeps its own timestamp and editing permissions.

### Replay a recorded meeting locally

After building Steno, run `./tools/test-meeting.sh` to compare four individual headset tracks with a single mixed track. This optional test downloads about 55 MiB on first use and verifies checksums. It runs the local detector and recognizer on minutes 1–4, checks phrase order and renders the transcript in both appearances. The recordings stay under `target/ami/` and the generated text and screenshots under `target/ui/ami*`. Neither is included in the app.

The [EN2002b recordings](https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus/EN2002b/audio/) come from the [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/download/), AMI Consortium / University of Edinburgh, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Steno excerpts the tracks, transcribes each independently and orders the phrases by onset. A headset label identifies a microphone. Crosstalk can put the same words on several tracks. Steno flags a **Possible echo** when different inputs have at least nine consecutive words in common, covering at least 80% of the longer phrase, within 2.5 seconds. Look for the overlapping squares beside the timestamp. It’s a reading aid only. Both versions stay available in the transcript, selection and copy.

### Start with people

In **My transcripts**, **People** lists names you have assigned on this Mac. A name opens your local search results. **Try demo directory** switches to fictional people and leaves the private library alone. This option also appears in Settings.

In **Shared examples**, press **⌘K**, type `mc lr` and select **Start with Maya and Leo…**. Check the names, then choose **Start demo transcript** (⌘Return). Select **Readers** to compare what each person can read, add a reader from this point or remove one. Use **Next phrase** to see the effect. During a live demo, select a name in the sidebar or use ⌘K to review that person’s access. Opening the transcript and contributing audio are separate choices. This preview uses a script and never contacts anyone. [Connection and access design](docs/interaction.md#connections-and-people) covers the planned server flow.

### Try offline delivery

Open **Shared examples → Try sharing → Offline delivery** or choose **Try Offline Delivery** in ⇧⌘P. To launch directly after quitting Steno, run

```sh
open target/Steno.app --args --mailbox-demo
```

Nora is an approved reader with her Mac offline. Try **Correct time** and **Redact code**, then **Take both speakers offline → Open Nora’s copy**. The app closes both writers and reopens the local [encrypted mailbox](docs/mailbox.md) to deliver her copy. Use **Copy thread link** to let a connected agent read it. The demo uses three temporary device stores and scripted speech. **Done** revokes its link and discards the example.

### Try sharing with a late reader

In **Shared examples → Try sharing → Practice transcript**, open **Readers**. Nora can read the transcript from the beginning without speaking. Select Kit, choose **Add reader → From now on**, then click **Next phrase**. Switch between readers to compare their copies. Remove Kit and advance again. Kit keeps earlier phrases and misses new ones. **Add reader → Entire thread** simulates each contributor approving the earlier history.

Choose **Done → Leave** and reopen **Offline maps review → Readers** to review both copies. This exercise runs in memory and disappears on quit. Changes to group membership are simulated only.

### Find a conversation by people

Choose **Label people** during capture or **… → People in Transcript** on a saved entry. Add names with Return or separate them with commas, then Save. These are private labels inside the encrypted database. Adding a name never sends an invitation, identifies a speaker or grants access. Steno excludes labels from transcript copies and MCP responses.

Try **⌘K** in **Shared examples** and type `mc lr` or `my lo` to find conversations with both Maya Chen and Leo Rivera. You can also select multiple faces in the example library. Personal and example results stay separate. In **My transcripts**, select a result and press **Return** to open it or **⌘Return** to review a thread link before copying.

An explicitly chosen missing input stops capture. Reconnect it or choose another input and retry. System default resolves on each start. Check System Settings → Privacy & Security → Microphone if needed. Rebuilding an ad hoc signed app can trigger permission prompts.

## Local checks

```sh
cargo test --locked
cargo clippy --workspace --all-targets --locked -- -D warnings
target/Steno.app/Contents/MacOS/Steno --check
target/Steno.app/Contents/MacOS/Steno --check-pair
./test-audio.sh
./test-ui.sh
./test-pair.sh
codesign --verify --deep --strict target/Steno.app
```

The UI check mounts a separate native view, exercises its actions with simulated microphone events and a temporary database, then saves synthetic screenshots in `target/ui/`. It requires a graphical login. Use `STENO_RENDER_SAMPLE=1 ./test-ui.sh` to export a silent, scripted MP4 to the same folder instead. This samples only the test view. Capture speed varies with the Mac. The Rust tests cover SQLCipher, FTS5, wrong keys, redaction, ordering and a loopback status exchange. The app check uses temporary databases and tests history, presentation, search and input selection. To exercise Keychain with a disposable random item, run the executable with `--check-keychain`.

The audio script uses installed macOS Samantha and Eddy (English US) voices and afconvert. It writes synthetic fixtures under target/ and checks exact phrases, silence, pause splitting, final flush, format changes and delayed decoding with interleaved typing. Pass a variant path as the first argument to test that bundle. Voice labels identify fixtures. Steno does no speaker recognition. Real permission prompts, physical device changes, noisy rooms and extended live capture need hands-on testing.

## Privacy and limits

Microphone audio is processed in memory. There is no cloud fallback or system-audio capture. Steno stores personal text, timestamps and the search index in `~/Library/Application Support/<bundle identifier>/notes.sqlite3`. Rust checks [SQLCipher](https://www.zetetic.net/sqlcipher/sqlcipher-api/) before using the database. A random 32-byte secret is kept in a [non-syncing Keychain item](https://developer.apple.com/documentation/security/ksecattrsynchronizable). An unavailable key or unreadable database blocks access. Keep the original file and key together. There is no recovery service or automatic expiry.

Redaction removes local text from the live database, previews and search. It cannot recall copies or guarantee forensic erasure. Unlocked processes, backups, OS snapshots, swap and crash reports remain relevant. A copy placed on the clipboard is plaintext. Opening a link may launch a browser.

The standalone development relay and the app’s optional `--check` probe use only fixed status messages. A false probe is normal. The separate encrypted test runs its own short-lived loopback relay. It never reads your private library.

## Try pairing on one Mac

Open **Shared examples → Try sharing → Pairing demo** or use **⇧⌘P → Open Pairing Demo**. Finish any personal recording first. To launch an isolated build directly into this view, run the following from the repository.

```sh
open target/Steno.app --args --pair-demo
```

1. Compare the codes on Maya’s and Leo’s sides. Approve both within five minutes. **Start over** generates new identities and codes.
2. Add a sample phrase from each speaker. Both copies should show the same text. The highlighted timestamps belong to the speaker who can correct or redact that phrase.
3. **Disconnect** and change a phrase on Maya’s side. Her copy shows **Queued** while Leo’s still shows the previous words. **Reconnect** and check that they agree.
4. **Done** discards the two temporary copies. This test uses one app process and two independent local databases. It never requests microphone access or contacts another Mac. Use fictional corrections.

## Two-client local test

After building, run `./test-pair.sh`. The script passes the two recognized synthetic sentences from the audio check to independent Rust devices. It also runs the routed WebSocket and offline mailbox tests. For a faster protocol-only test with fixed strings, run `cargo test --locked -p steno-peer -- --nocapture`.

The Rust pairing harness runs two clients on separate threads with independent keys and temporary SQLCipher files. They authenticate pinned keys with [Noise KK](https://noiseprotocol.org/noise.html) via [snow](https://docs.rs/snow/latest/snow/) and exchange encrypted updates and receipts over actual loopback WebSockets. Tests cover rejected keys and altered ciphertext, lost receipts, duplicate delivery, offline edits, restart, ordering, redaction and batch limits. A plaintext scan of frames and files is a regression check, not a security audit.

The local harness supplies the trusted public keys directly. The live pairing harness requires both clients online together. The separate mailbox pilot supports offline delivery to a fixed group locally. Internet invitations, accounts and hosted mailboxes remain unimplemented. The routed test keeps the same sockets open for concurrent speech, corrections and redactions. It checks revoked access and retries across reconnects. Run `cargo test --locked -p steno-peer --test routed -- --nocapture` for aggregate routing counters. See [interaction decisions and remaining work](docs/interaction.md).

## Relay operations

Run `cargo run --locked -p steno-relay` for the local status listener. It emits aggregate JSON counters to stderr every 15 seconds. See [relay operations and the proposed AWS design](docs/relay.md) for the metric definitions, failure behavior, capacity limits and an example cost calculation. The [offline cost worksheet](docs/relay-capacity.md) models persistent connections and reconnect spikes. No hosted services are required.
