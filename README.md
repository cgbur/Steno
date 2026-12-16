# Steno

Steno is a private transcript library for macOS. Start your microphone, mark a decision as it happens, and return to the exact words later. Speech recognition and search run on your Mac. Keep using your usual calling app for audio.

**Local developer preview.** Personal transcription, encrypted history, bookmarks, search, editing and copying work locally. Steno hears the selected microphone only. It does no speaker identification. The [Nearby pilot](docs/nearby.md) shares a temporary transcript between two app instances. Shared examples and the pairing demo use scripted speech. There are no audio calls or hosted accounts. Use **Copy thread link** to ask your agent about a conversation while it’s happening or revisit a saved decision later. The [read-only MCP helper](docs/agent.md) requires explicit approval for one thread at a time.

## Run on Apple silicon

Use installed Cargo and rustc, Apple Command Line Tools (Swift and Clang), Git and CMake. Tested with Rust 1.100.1 and Swift 6.4.4. Build a separate variant if an older build is running. Older memory-only builds lose their contents on quit and have no automatic import path.

```sh
./build.sh
open target/Steno.app
```

The first build needs internet access to fetch locked Rust crates, a pinned [Handy transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) checkout and roughly 505 MiB of checksum-verified GGUF weights. The build copies Cohere Transcribe 2.0 Nano Q8_0 and Silero VAD 6.2 F32 into the ad hoc signed bundle. Git ignores the local models/ and target/ directories.

For a separate installation alongside an older build, run `./build.sh --people` and open `target/StenoPeople.app`. Each bundle identifier has independent preferences, history and key. Use `open target/StenoPeople.app --args --demo --practice` for a scripted transcript with no microphone or network. Omit `--practice` to browse the fictional library.

## Try it

1. Open **My transcripts**. Choose an input beside **Start transcript** or in **Settings** (⌘,). Start or ⇧⌘R requests microphone access. The compact entry shows the start time and finalized word count. Hover for the latest phrase. Open it to read along.
2. Press **⌘B** to bookmark the current phrase, or the last completed phrase during silence. Click a marked moment to jump to it. The timestamp menu also lets you bookmark, correct or redact a specific phrase.
3. **Pause** and **Resume** keep one transcript. **Stop** drains the last phrase and closes it. Stop before quitting. Use the ellipsis menu to rename, copy or delete a finished transcript. Notes saved by older builds remain readable in their original library.
4. **⌘K** finds transcripts by title, opening words or names. **⌘F** searches passages. Combine **Filters → With** and **Bookmarks only** to revisit decisions with one person. Tab switches between them. **⇧⌘P** opens commands. Use **⌘+**, **⌘−** and **⌘0** for reading size.
5. [Connect your agent](docs/agent.md) once. Choose **Copy thread link** while transcribing, or click the chain beside a finished transcript. Review the selection and paste the link with any question. Live links exclude later phrases and expire when the transcript ends. All links expire within 15 minutes. Revoke with **Agent access**. Your agent may send text to the cloud.
6. Open **Shared examples** to try the fictional flow. Filter past transcripts by participant. **Join** opens the hikers example from the point of entry. **Next phrase** adds scripted speech. Browse elsewhere and **Return** without leaving. **Leave** ends your participation. The examples never turn on your microphone or send data. A private recording already in progress continues independently.

### Try offline delivery

Open **Shared examples → Try sharing → Offline delivery** or choose **Try Offline Delivery** in ⇧⌘P. To launch directly in an isolated build, run

```sh
./build.sh --mailbox
open -n target/StenoMailbox.app --args --mailbox-demo
```

Nora is an approved reader with her Mac offline. Try **Correct time** and **Redact code**, then **Take both speakers offline → Open Nora’s copy**. The app closes both writers and reopens the local [encrypted mailbox](docs/mailbox.md) to deliver her copy. Use **Copy thread link** to let a connected agent read it. The demo uses three temporary device stores and scripted speech. **Done** revokes its link and discards the example.

### Try sharing with a late reader

In **Shared examples → Start demo**, open **Audience**. Nora can read the transcript from the beginning without speaking. Select Kit, choose **Add reader → From now on**, then click **Next phrase**. Switch between readers to compare their copies. Remove Kit and advance again. Kit keeps earlier phrases and misses new ones. **Add reader → Entire thread** simulates each contributor approving the earlier history.

Choose **Done → Leave** and reopen **Departure plans → Audience** to review both copies. This exercise runs in memory and disappears on quit. Nearby supports two app instances. Group access is simulated only.

### Find a conversation by people

Choose **People** during capture or **… → People in Transcript** on a saved entry. Add names with Return or separate them with commas, then Save. These are private labels inside the encrypted database. Adding a name never sends an invitation, identifies a speaker or grants access. Steno excludes labels from transcript copies and MCP responses.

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

The UI check mounts a separate native view, exercises its actions with simulated microphone events and a temporary database, then saves synthetic screenshots in `target/ui/`. It requires a graphical login. The Rust tests cover SQLCipher, FTS5, wrong keys, redaction, ordering and a loopback status exchange. The app check uses temporary databases and tests history, presentation, search and input selection. To exercise Keychain with a disposable random item, run the executable with `--check-keychain`.

The audio script uses installed macOS Samantha and Eddy (English US) voices and afconvert. It writes synthetic fixtures under target/ and checks exact phrases, silence, pause splitting, final flush, format changes and delayed decoding with interleaved typing. Pass a variant path as the first argument to test that bundle. Voice labels identify fixtures. Steno does no speaker recognition. Real permission prompts, physical device changes, noisy rooms and extended live capture need hands-on testing.

## Privacy and limits

Microphone audio is processed in memory. There is no cloud fallback or system-audio capture. Steno stores personal text, timestamps and the search index in `~/Library/Application Support/<bundle identifier>/notes.sqlite3`. Rust checks [SQLCipher](https://www.zetetic.net/sqlcipher/sqlcipher-api/) before using the database. A random 32-byte secret is kept in a [non-syncing Keychain item](https://developer.apple.com/documentation/security/ksecattrsynchronizable). An unavailable key or unreadable database blocks access. Keep the original file and key together. There is no recovery service or automatic expiry.

Redaction removes local text from the live database, previews and search. It cannot recall copies or guarantee forensic erasure. Unlocked processes, backups, OS snapshots, swap and crash reports remain relevant. A copy placed on the clipboard is plaintext. Opening a link may launch a browser.

The standalone development relay and the app’s optional `--check` probe use only fixed status messages. A false probe is normal. The separate encrypted test runs its own short-lived loopback relay. It never reads your private library.

## Try Nearby with two windows

Select **Nearby** in the sidebar, choose **File → New Nearby Transcript…** or find it in **⇧⌘P**. For a separate build that opens directly into Nearby, run the following.

```sh
./build.sh --nearby
open -n target/StenoNearby.app
```

1. Leave **This Mac only** selected. Click **Create invitation**, then **Copy and open second window**.
2. Paste into the second window, choose **Review invitation**, check the address and click **Connect**. Compare all four groups and confirm in both windows within five minutes.
3. Choose **Send sample phrase** in each window. Open **View transcript**. Click the timestamp beside your phrase to correct or redact it. Wait for the delivery receipt before leaving.
4. **Share my speech** is optional. Each microphone starts off. **Stop sharing** finishes the current phrase. **Leave** ends the connection for both people. Copy what you need before **Done**. During the session, **Copy thread link** shares only the speech available so far. Nearby has no saved history or reconnect.

For an experimental two-Mac test, the host can select a private network address and share the secret invitation privately. Compare the codes on a trusted call. Use fictional content. Read the [pilot limits and test plan](docs/nearby.md) first. Physical two-Mac testing and independent security review are still pending.

## Try pairing on one Mac

Open **Shared examples → Try sharing → Pairing demo** or use **⇧⌘P → Open Pairing Demo**. Finish any personal recording first. To launch an isolated build directly into this view, run the following from the repository.

```sh
./build.sh --pair
open target/StenoPair.app --args --pair-demo
```

1. Compare the codes on Maya’s and Leo’s sides. Approve both within five minutes. **Start over** generates new identities and codes.
2. Add a sample phrase from each speaker. Both copies should show the same text. The highlighted timestamps belong to the speaker who can correct or redact that phrase.
3. **Disconnect** and change a phrase on Maya’s side. Her copy shows **Queued** while Leo’s still shows the previous words. **Reconnect** and check that they agree.
4. **Done** discards the two temporary copies. This test uses one app process and two independent local databases. It never requests microphone access or contacts another Mac. Use fictional corrections.

## Two-client local test

Run `./test-pair.sh target/StenoStudio.app` after `./build.sh --studio`. For the default bundle use `./test-pair.sh`. The script passes the two recognized synthetic sentences from the audio check to independent Rust devices and then to two separate Steno processes over Nearby. Run `python3 tests/nearby.py target/StenoNearby.app` for the process check alone with fixed text. For a faster protocol-only test with fixed strings, run `cargo test --locked -p steno-peer -- --nocapture`.

The Rust pairing harness runs two clients on separate threads with independent keys and temporary SQLCipher files. They authenticate pinned keys with [Noise KK](https://noiseprotocol.org/noise.html) via [snow](https://docs.rs/snow/latest/snow/) and exchange encrypted updates and receipts over actual loopback WebSockets. Tests cover rejected keys and altered ciphertext, lost receipts, duplicate delivery, offline edits, restart, ordering, redaction and batch limits. A plaintext scan of frames and files is a regression check, not a security audit.

The local harness supplies the trusted public keys directly. Nearby uses a separate one-time invitation and creates fresh identities on each connection. Nearby and the pairing harness require both devices online together. The separate mailbox pilot supports offline delivery to a fixed group locally. Internet invitations, accounts and hosted mailboxes remain unimplemented. The routed test keeps the same sockets open for concurrent speech, corrections and redactions. It checks revoked access and retries across reconnects. Run `cargo test --locked -p steno-peer --test routed -- --nocapture` for aggregate routing counters. See [interaction decisions and remaining work](docs/interaction.md).

## Relay operations

Run `cargo run --locked -p steno-relay` for the local status listener. It emits aggregate JSON counters to stderr every 15 seconds. See [relay operations and the proposed AWS design](docs/relay.md) for the metric definitions, failure behavior, capacity limits and an example cost calculation. The [offline cost worksheet](docs/relay-capacity.md) models persistent connections and reconnect spikes. No hosted services are required.
