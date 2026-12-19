# Steno

Steno is a private transcript library for macOS. Transcribe a conversation, find the words you need and give your agent a link to that thread. Speech recognition and search run on your Mac. Keep using your usual calling app for audio.

**Source review · Apple silicon, macOS 15+**

Read [Workspace authentication](docs/workspace-auth.md) for the sign-in path, the limits of the pilot and a proposed interface for workplace deployments. This source edition omits private publishing and automatic updates. It contains no workspace credentials or prebuilt app.

Personal transcription, encrypted history, search, editing and copying work locally. Start with a microphone and optionally include the output of one playing app. Only capture controls show the active inputs. Transcript text and agent results have no speaker or input labels. See [One meeting, one Steno](docs/one-recorder.md) for the design and remaining limits. Developer builds include scripted examples. Packaged builds hide them and ignore demo flags. Shared delivery requires a configured workspace or the [local encrypted mailbox](docs/mailbox.md) exercise. Use **Copy thread link** to ask your agent about a conversation while it’s happening or revisit a saved decision later. The [read-only MCP helper](docs/agent.md) requires explicit approval for one thread at a time.

The [workspace pilot](infra/README.md) is a separate opt-in test path. The default build includes no hosted credentials. To make an invite-only DMG for an existing workspace, follow [Package a workspace pilot](infra/README.md#package-a-workspace-pilot). For a local Apple silicon disk image, run `./tools/package-mac.sh`. The script verifies the mounted app, helper and checksum. Distribution with Developer ID and notarization uses `--distribute` and requires a configured signing identity and notary profile.

## Run on Apple silicon

Use installed Cargo and rustc, Apple Command Line Tools (Swift and Clang), Git and CMake. Tested with Rust 1.100.1 and Swift 6.4.4. Finish recording and quit Steno before rebuilding. Older memory-only builds lose their contents on quit and have no automatic import path.

```sh
./build.sh
open target/Steno.app
```

The first build needs internet access to fetch locked Rust crates, a pinned [Handy transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) checkout and roughly 505 MiB of checksum-verified GGUF weights. The build copies Cohere Transcribe 2.0 Nano Q8_0 and Silero VAD 6.2 F32 into the ad hoc signed bundle. Git ignores the local models/ and target/ directories.

**Slim DMGs** contain no model weights. On first launch Steno fetches both pinned files from Handy’s [Nano](https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf) and [Silero](https://huggingface.co/handy-computer/silero-vad-v6.2-gguf) repositories. It checks length and SHA-256, opens the engines and caches the files in Application Support for offline use. A failed download can be retried without starting capture. Only verified replacements retire older managed files. `./tests/test-model-cache.sh --download` exercises a disposable install.

Open the fictional library with `open target/Steno.app --args --demo`. All preview modes use one app. Quit before switching launch modes. Older test bundles used separate keys and histories. Rebuilding leaves those libraries untouched.

### Import a recording

Open **My transcripts**. Drop one or more local audio or video files onto the window, or press **⌘O** to choose files. The speech model must be ready and live capture stopped. Steno reads audio tracks supported by macOS, including common MP4, M4A, MP3, AIFF and WAV recordings. Protected media and some codecs may be unreadable.

Files run one at a time. The import card shows the current file, its progress and a short excerpt as speech is recognized. The time estimate applies to that file. Each completed transcript appears in the encrypted library and search immediately. Cancel skips the rest of the queue and leaves completed transcripts in place. Steno keeps the text and elapsed times. It does not keep a copy of the original media. Choose **… → Rename** to change the filename-based title.

Click a saved transcript to read and edit it on its own page. The chevron previews it inside the library. Click a timestamp for individual edits or **Redact from Here to End**.

Long saved transcripts show a miniature overview on the right. Hover for a timestamp and excerpt, click to jump, or drag to skim. The outline follows your reading position. **⌘F** searches within the open transcript. Choose a result to highlight matching words in the saved reader. **⌘G** and **⇧⌘G** move between matching passages. Click an orange marker to jump to a matching paragraph, or click the query to refine it. **Esc** dismisses the results. The content search scope menu also lets you search across transcripts.

In a finished local transcript, select a word or a passage with the mouse. Click the scissors beside the selection and confirm to remove just that text on this Mac. The rest of each phrase keeps its timestamp. **⌘C** copies the selection. **Esc** deselects it.

For several cuts, choose **… → Redact multiple phrases** in the reader or the library. Click a phrase or its stroke on the vertical map to toggle it. Shift-click extends the selection. Drag over the text or the map to select whole phrases. Start on a selected phrase to deselect a range. The two views update together. Hold at an edge to scroll. In search results, dragging affects matching phrases only. Scroll the map independently and zoom with **⌘+** or **⌘−**. **⌘0** resets the zoom. Undo the last selection change or choose **Deselect all** (**⇧⌘A**). Search and **Select matches** can add whole phrases containing the search text. Enable **Whole phrase** to isolate standalone matches such as “Thank you.” If search hides selected phrases, show them before confirming redaction.

Bulk redaction permanently removes those phrases from the local transcript and its search index. It preserves timestamps, shared copies, original media and earlier exports. Use the shared transcript’s individual redaction action to update readers.

Choose **Overview** on a saved recording or import. Long outlines scroll automatically as you record. Scroll back to browse, then click the down arrow to return to live. Section labels use timestamped excerpts from your transcript. Hover to preview, click a line to read the passage or use **Transcript** to open the text. **⌘F** searches that recording. **⇧⌘C** copies the complete transcript and **⇧⌘S** saves a UTF-8 text file. Both commands work during capture, in Overview and on an expanded transcript, including earlier pages. You can also choose them from a saved transcript’s **…** menu. The commands use the most recently opened transcript when several are expanded.

Live copy and save include finished phrases so far and leave capture running. **Settings → Copy and save** controls paragraph timestamps. A text file or clipboard copy is outside Steno’s encryption and cannot receive later edits or redactions.

In the connected Pilot, choose **Share** in Overview and confirm the verified readers. This starts a new shared copy, sends the saved speech using the existing workspace delivery channel and closes the channel after delivery. Readers can briefly see a live entry during transfer. No microphone opens. The Local release offers text export and agent links.

### Reading and organizing transcripts

In **My transcripts**, click a title to open it. The highlighted header and outline enclose the whole transcript. Click the header again, use **Collapse transcript** at the end, or press Escape.

Choose **… → Select local transcripts** or ⌘-click a finished local transcript. **⇧⌘A** clears your selection. The same **…** menu offers Import (**⌘O**) and Manage history. Click to toggle more rows or ⇧-click to extend a range. **Copy** includes titles and dates in library order and respects the timestamp preference. **Delete** asks for confirmation and removes the selected local copies together. Workspace copies are unaffected. Selection is available when recording is stopped and excludes incoming transcripts. **Select loaded** covers only the rows loaded so far.

The centered recording outline highlights words in place. Violet marks full questions, amber marks numbers and times, and ember marks phrases like “I’ll send” or “let’s meet.” Hover over a line to see the matching words, then click to read the passage. The app uses punctuation, digits and a few English word patterns on this Mac. It samples representative phrases in long recordings.

## Try it

1. Get permission, press **⌘N**, optionally type a title and press **Return**. Escape cancels. A blank title is fine. Change your microphone in **Settings** (⌘,).
2. Use **⌥↓** to choose a playing app with the arrow keys. **Return** applies the choice. Check the displayed source, then press **Return** to record. **⌘Return** starts mic only without forgetting a saved app. Steno remembers your explicit choice by default. Settings also offers microphone only and an optional suggestion for one recognized meeting app. All tabs of the chosen app can be heard. Headphones reduce echo. **Pause** and **Resume** control both inputs. **Stop** finishes the transcript.
3. Choose **Transcript** to read or copy multiple lines. Click a timestamp to edit or redact a local phrase. Closing a finished transcript frees the loaded pages. The inline preview starts with the newest 50 entries. **Library** keeps capture running. Click your live row at the top of **My transcripts** to return. In the connected pilot, incoming live transcripts appear alongside yours, then move into dated history. Opening one leaves your own recording running. **Shared** shows workspace transcripts and people. Reader chips below a title show handles when available. Only the recorder can stop capture. **Stop sharing** ends future delivery while local capture continues. The ellipsis menu on a finished transcript lets you rename, copy or delete it. Older notes remain readable. **Copy transcript** groups speech into paragraphs. Turn on optional timestamps in **Settings**. Selecting text and using ⌘C still copies just the selection.
4. **⌘K** finds transcripts by title, opening words or names. **⌘F** searches the open transcript. Use the scope menu for **All transcripts** or choose another title. In the library, ⌘F starts across all transcripts. In **Shared examples**, choose **Filters → From** to narrow results to one speaker. Tab switches between them. **⇧⌘P** opens commands. Use **⌘+**, **⌘−** and **⌘0** for reading size.
5. [Connect your agent](docs/agent.md) once. Choose **Copy thread link** while transcribing, or click the chain beside a finished transcript. Review the selection and paste the link with any question. Live links exclude later phrases and expire when the transcript ends. All links expire within 15 minutes. Revoke with **Agent access**. Your agent may send text to the cloud.
6. Open **Shared examples** to explore the flow with fictional people. Select **View** on a live transcript to read along or **Try demo mic** to add a sample phrase. Neither uses the microphone. Playback controls sit at the top right. Click a colored mark to read that passage in context, or choose **Transcript** to select and copy text. **Back to live** returns to the latest phrase. Reduce Motion skips the reveal.
7. Developer examples still simulate a group with several microphones. The connected pilot uses the one-recorder flow below.

For a hands-free preview, quit Steno, run `open target/Steno.app --args --demo --practice` and choose **Play demo**. The scripted **Offline maps review** leaves the microphone off.

### Laptop speakers

With a meeting app selected, Steno sends that app's digital playback directly to its recognizer. A separate worker uses [Sonora's WebRTC AEC3 port](https://docs.rs/sonora/) to remove speaker echo from the microphone **before** detecting speech and transcribing. The streams run locally in 10 ms frames with a short playback reference in memory. The mic path adds up to about 90 ms of buffering. Missing reference frames pass through unfiltered. This can miss echoes or attenuate speech, especially after a device switch. The test suite simulates delayed reflections and overlapping speech without accessing a live microphone.

As a fallback, the first matching phrase is retained when the mic and selected app report the same three or more words within 1.1 seconds. Matching ignores case and punctuation. Same-input repeats, short responses and differences in wording stay intact. The check runs after decoding and before storage or sharing. Existing transcripts are unchanged. Headphones still help, especially with overlapping voices. The multi-mic replay below has a separate display hint.

### Replay a recorded meeting locally

After building Steno, run `./tools/test-meeting.sh` to compare four individual headset tracks with a single mixed track. This optional test downloads about 55 MiB on first use and verifies checksums. It runs the local detector and recognizer on minutes 1–4, checks phrase order and renders the transcript in both appearances. The recordings stay under `target/ami/` and the generated text and screenshots under `target/ui/ami*`. Neither is included in the app.

The [EN2002b recordings](https://groups.inf.ed.ac.uk/ami/AMICorpusMirror/amicorpus/EN2002b/audio/) come from the [AMI Meeting Corpus](https://groups.inf.ed.ac.uk/ami/download/), AMI Consortium / University of Edinburgh, [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). Steno excerpts the tracks, transcribes each independently and orders the phrases by onset. A headset label identifies a microphone. Crosstalk can put the same words on several tracks. Steno flags a **Possible echo** when different inputs have at least nine consecutive words in common, covering at least 80% of the longer phrase, within 2.5 seconds. Look for the overlapping squares beside the timestamp. It’s a reading aid only. Both versions stay available in the transcript, selection and copy.

### Start with people

Open **Workspace** in the sidebar of a configured Pilot build. Sign in with Google on your enrolled Mac. Any member can choose **Copy invite**. Send the link privately. It works once within 24 hours and replaces your previous unused link. The recipient pastes it into Steno and chooses **Join with Google**. Both people choose **Compare codes**, compare the codes on a separate call and confirm only if they match.

Press **⌘N**, type a title and add readers with **@** and Tab. You can compare codes directly from the list. Review the names, then choose **Start & share**. If you started privately, type **@** in the live title. **Sign in to share** opens the workspace without interrupting capture. Escape returns to your draft. Choose **Share full transcript** to include earlier speech. For a saved recording, open it and choose **Share**. Each shared copy has a fixed audience. **Stop sharing** ends publication while local recording continues.

**My transcripts** opens on **All**, combining local recordings and incoming shares. **Mine** shows local recordings. **Shared** shows both incoming and outgoing shared copies. Open a live row to read it without activating the mic. ⌘K searches shared text locally. Select a timestamp to correct or redact a phrase.

**Use test content.** The [one-recorder flow](docs/one-recorder.md) and [versioned relay](infra/relay/DOCUMENTS.md) run in the local test suite. Upgrade a hosted relay separately for reliable retries. For short interruptions the Mac reconnects and reconciles queued changes automatically. If the login expires, sign in again on the same Mac. Words recorded after sharing stopped stay private. A workspace document lasts 30 days by default. An offline reader who misses that window can miss changes. Exports and independent copies can’t be recalled.

Under **My transcripts**, choose a row’s **••• → Delete transcript** or choose **… → Manage history** beside **New Steno**. Personal cleanup defaults to off. It offers a preview, a date cutoff or an optional automatic policy for completed local transcripts. Shared copies stay untouched.

## Developer examples

Launch the interactive two-client rehearsal with `./test-ui.sh --rehearse` or `target/ui/check --rehearse` after building the UI tests. Choose **View** on the other side, enable a simulated mic and press **Speak sample**. Two temporary identities exercise the Rust workspace model without live audio, Google or AWS. Closing the window ends the rehearsal.

In **Shared examples**, press **⌘K**, type `mc lr` and select **Start with Maya and Leo…**. Review the names, then press **⌘Return**. An existing live transcript for those exact people opens in place. Changing the group starts a separate transcript. See [Connections and people](docs/interaction.md#connections-and-people).

### Try offline delivery

Open **Shared examples → Try sharing → Offline delivery** or choose **Try Offline Delivery** in ⇧⌘P. To launch directly after quitting Steno, run

```sh
open target/Steno.app --args --mailbox-demo
```

Nora is an approved reader with her Mac offline. Try **Correct time** and **Redact code**, then **Take both speakers offline → Open Nora’s copy**. The app closes both writers and reopens the local [encrypted mailbox](docs/mailbox.md) to deliver her copy. Use **Copy thread link** to let a connected agent read it. The demo uses three temporary device stores and scripted speech. **Done** revokes its link and discards the example.

### Find a conversation by people

If an older transcript already has private labels, you can still search them with **⌘K** or change them under **… → Edit saved labels…**. They stay on this Mac and are excluded from copies and MCP responses.

Try **⌘K** in **Shared examples** and type `mc lr` or `my lo` to find conversations with both Maya Chen and Leo Rivera. Use **Filter** in the example library to find larger conversations that included both people. Personal and example results stay separate. In **My transcripts**, select a result and press **Return** to open it or **⌘Return** to review a thread link before copying.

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

Starting in 0.2.18, the local search index reads transcript text from the original records. The first open upgrades the encrypted library to schema 3 in a single transaction. Steno verifies the rebuilt index before committing. A failed migration rolls back. Earlier app versions cannot open an upgraded database. Keep a backup of the closed library and its original Keychain key if you need to roll back. SQLite reuses freed pages for new recordings, so Finder may show the same file size.

Microphone and optional selected-app audio are processed in memory. There is no cloud transcription fallback. Steno stores personal text, timestamps and the search index in `~/Library/Application Support/<bundle identifier>/notes.sqlite3`. Rust checks [SQLCipher](https://www.zetetic.net/sqlcipher/sqlcipher-api/) before using the database. A random 32-byte secret is kept in a [non-syncing Keychain item](https://developer.apple.com/documentation/security/ksecattrsynchronizable). An unavailable key or unreadable database blocks access. Keep the original file and key together. There is no recovery service. Local expiry is opt-in.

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

## Workspace relay test

Use `./tests/test-workspace.sh` on a Mac to run three disposable clients against a local WebSocket gateway and the Rust workspace handler. The suite simulates dropped messages, temporary load, a recorder disconnect, offline verification and simultaneous edits. See [workspace tests](infra/README.md#local-rehearsal) for the longer backlog check and the separate hosted trial.

## Two-client local test

After building, run `./test-pair.sh`. The script passes the two recognized synthetic sentences from the audio check to independent Rust devices. It also runs the routed WebSocket and offline mailbox tests. For a faster protocol-only test with fixed strings, run `cargo test --locked -p steno-peer -- --nocapture`.

The Rust pairing harness runs two clients on separate threads with independent keys and temporary SQLCipher files. They authenticate pinned keys with [Noise KK](https://noiseprotocol.org/noise.html) via [snow](https://docs.rs/snow/latest/snow/) and exchange encrypted updates and receipts over actual loopback WebSockets. Tests cover rejected keys and altered ciphertext, lost receipts, duplicate delivery, offline edits, restart, ordering, redaction and batch limits. A plaintext scan of frames and files is a regression check, not a security audit.

The local harness supplies the trusted public keys directly. The live pairing harness requires both clients online together. The separate mailbox pilot supports offline delivery to a fixed group locally. The separate [workspace pilot](infra/README.md) tests Google sign-in, invitations and hosted delivery. The routed test keeps the same sockets open for concurrent speech, corrections and redactions. It checks revoked access and retries across reconnects. Run `cargo test --locked -p steno-peer --test routed -- --nocapture` for aggregate routing counters. See [interaction decisions and remaining work](docs/interaction.md).

## Relay operations

Run `cargo run --locked -p steno-relay` for the local status listener. It emits aggregate JSON counters to stderr every 15 seconds. See [relay operations and the proposed AWS design](docs/relay.md) for the metric definitions, failure behavior, capacity limits and an example cost calculation. The [offline cost worksheet](docs/relay-capacity.md) models persistent connections and reconnect spikes. No hosted services are required.
