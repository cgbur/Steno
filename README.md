# Steno

Steno is a native macOS timeline for keeping spoken ideas and typed notes together. Start a solo session, talk, type a link while you speak, then search for the moment you need. English transcription runs on the Mac.

**Current status** — A local development build. The solo timeline works in memory. People, groups, DMs, shared sessions and membership events are fictional examples. There are no accounts, remote participants or message delivery.

## Run on Apple silicon

Use installed Cargo and rustc, Apple Command Line Tools (Swift and Clang), Git and CMake. Tested with Rust 1.100.1 and Swift 6.4.4. Quit the bundle you intend to rebuild after saving anything you need elsewhere. Quitting discards the timeline.

```sh
./build.sh
open target/Steno.app
```

The first build needs internet access to fetch locked Rust crates, a pinned [Handy transcribe.cpp](https://github.com/handy-computer/transcribe.cpp) checkout and roughly 505 MiB of checksum-verified GGUF weights. The build copies Cohere Transcribe 2.0 Nano Q8_0 and Silero VAD 6.2 F32 into the ad hoc signed bundle. Git ignores the local models/ and target/ directories.

To run a separate demo alongside a live standard app, build the distinct preview bundle when it is closed.

```sh
./build.sh --preview
open -n target/StenoPreview.app --args --demo
```

## Try the workflow

1. In **Solo session**, type a message and press Return. Start mic requests microphone permission. Wait for Listening, speak, then pause. A placeholder reserves the speech position so you can keep typing.
2. Stop mic flushes the last phrase. End session waits for completion and leaves the timeline searchable. New session asks before clearing it. An eraser immediately removes your entry.
3. Select **Night train** to inspect an overnight conversation. Choose a person to see a separate private DM and dated sessions. Switch back to solo to resume your draft. Demo changes last until quit.
4. Press **⌘K** to switch conversations or **⇧⌘P** for commands. Type to filter, use ↑ and ↓, then Return or Escape. The gear and **⌘,** open the same settings. Auto follows macOS. Dark and Light override it.
5. Press **⌘F** or **/** outside text entry. Search Here or All conversations, filter by person and speech or text, and press Return to jump to the selected result. Try `tmtbl` or `timxtablx` in Night train. Try `campxng` across all conversations.

If the mic fails, check System Settings → Privacy & Security → Microphone and Sound → Input. Rebuilding an ad hoc signed app may require permission again. Stop listening before switching conversations.

## Local checks

```sh
cargo test --locked
cargo clippy --workspace --all-targets --locked -- -D warnings
target/Steno.app/Contents/MacOS/Steno --check
./test-audio.sh
codesign --verify --deep --strict target/Steno.app
```

The bridge check covers ordering-related data access, search, dates, redaction and reset. The Rust suite covers delayed speech, pending rows, tombstones, session end and the loopback protocol. The audio script uses macOS say with Samantha and Eddy (English US) and afconvert. Both voices must be installed. It writes synthetic audio under target/ and replays mono and 48 kHz stereo through Core Media buffer conversion, resampling, voice detection, real decoding and the timeline. It checks silence, two exact sentences, pause splitting, typing during speech and final flush. A separate forced-voice check exercises the continuous-speech cap. Fixture names do not indicate speaker recognition.

These checks passed locally. The physical microphone, permission prompts, noisy rooms and long-running sessions still need hands-on validation. The synthetic test bypasses the device and permission path.

## Privacy and limits

- Microphone audio stays in memory. Steno has no cloud speech fallback, system-audio capture or app-managed transcript history. Appearance persists. Memory is not securely erased. OS snapshots, swap, crash reports and local process inspection remain possible.
- Rust owns the solo clock, ordering and local redactions. SwiftUI presents the timeline and searches the current in-memory data. Local erasure does not recall anything copied elsewhere.
- The optional development relay runs with `cargo run --locked -p steno-relay`. The app probes 127.0.0.1:47321 every five seconds using a fixed status message. The probe carries no session content. A false relay status is normal when the service is stopped. Following a demo link can open a browser.
- The [interaction notes](docs/interaction.md) describe phrase boundaries, layout, keyboard behavior and search limitations.

## Before a two-Mac test

Two Macs can independently run solo sessions today. They cannot join the same session or exchange messages. Keep voice on a separate call and use consenting local tests only.

A shared test needs verified identities and device invitations, authenticated encrypted transport, membership-scoped access, independent author ordering, redaction propagation and reconnect tests. Validate that a late joiner cannot recover earlier content and that private DMs stay separate. Review model and library distribution terms, signing, notarization and microphone permission behavior before distributing a build. The loopback probe provides none of these capabilities.
