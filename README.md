# Steno

A temporary solo timeline for macOS. No account required. Quit with ⌘Q to discard the session. Ending stops the clock and microphone and leaves entries searchable until reset or quit.

## Run

Use Cargo, rustc, Git, CMake and Apple Command Line Tools. Tested on Apple silicon with Cargo and rustc 1.100.1 and Apple Swift 6.4.4. The first build fetches locked crates, a pinned Handy transcribe.cpp checkout under target/ and two checksum-verified GGUF models under models/ (about 505 MiB total). The models are copied into the signed app for offline use. Keep both directories out of Git.

```sh
cargo test --locked
./build.sh
open target/Steno.app
```

The optional local status service runs in a separate terminal.

```sh
cargo run --locked -p steno-relay
```

Check the service and the native bridge from the project root. The second command uses isolated in-memory test strings without accessing the microphone.

```sh
target/debug/steno-relay --probe
target/Steno.app/Contents/MacOS/Steno --check
```

To run alongside an existing session, use `./build.sh --preview` then `open -n target/StenoPreview.app --args --demo`. This uses a separate bundle identifier. Avoid rebuilding a running bundle.

## Try it

- Press Return to post. The eraser immediately redacts a message. Each row shows elapsed time and the local date and time, formatted by macOS. Settings (⌘,) stores Auto, Dark or Light. Auto follows the system.
- Try demo shows a fictional overnight conversation including a late join and a redaction. Search and redact within the example, then choose Back to solo. The demo resets on entry. It illustrates membership and does not connect to other users.
- Choose Start mic and grant microphone permission. Wait for Listening, speak in English and pause. Speech detected reserves a timeline row. Type while speaking to test ordering. Transcribing replaces that row with one stable result. Stop mic and End session drain the last phrase. If denied, check System Settings → Privacy & Security → Microphone. For missing input check Sound → Input. Ad hoc builds may require permission again.
- Run `./test-audio.sh target/StenoPreview.app` (omit the argument for the standard build). It writes synthetic Samantha and Eddy speech under target/ using macOS say. Both voices must be installed. It tests native-rate mono and 48 kHz stereo, silence, a pause, final flush, exact English output, interleaved typing and a forced continuous-speech limit. Names are fixture labels. There is no speaker identification. No mic is opened.

## Offline speech

AVFoundation delivers PCM buffers. Steno converts to 16 kHz mono and uses Handy transcribe.cpp with Silero VAD 6.2 F32 and Cohere Transcribe 2.0 Nano Q8_0 on CPU. Steno controls phrase boundaries. It keeps 256 ms of leading context, requires four voiced 32 ms frames and normally waits 576 ms of silence. After eight seconds a 192 ms pause suffices. A hard split near 15 seconds can cut a word. Very short or quiet speech can be missed. Stop flushes without waiting for silence. No Apple Speech permission, cloud fallback, saved microphone files or system audio capture.

## Boundaries

- Rust owns monotonic session time, mixed event ordering, search, local redaction tombstones and WebSocket status. The core has no dependencies or I/O. Each session has one author. Replay tests cover stale local events only.
- SwiftUI owns the window, drafts and presentation. AVFoundation handles permission and capture. A C ABI links the Rust static library. JSON snapshots stay in process.
- The optional server binds 127.0.0.1:47321. The client probes every five seconds with a fixed steno/1/probe message and expects steno/1/ready. No identifiers, transcript fields or audio. This unauthenticated development check only indicates availability.
- No app-managed disk history or transcript logs. Memory is not securely zeroed. This prototype does not protect against OS snapshots, swap or local process inspection. The build is ad hoc signed.

## Roadmap

Keep Zoom or Slack for voice. Each consenting Mac transcribes only its own mic and discards audio. Encrypt history and search locally under Keychain-protected keys before persistence.

Google sign-in restores verified friends only. No remote backup. Invite verified devices to ad hoc groups, show elapsed time, and restrict content to membership intervals. Keep DMs separate. Use MLS key changes and signed independent event streams over an untrusted WebSocket relay with no hidden admins or content logs. Author redactions win on sync. No CRDT required.

Expose scoped live references for external agents through local MCP list, search and read. Require in-app approval for proposed redactions. No built-in agents. Plan signed Sparkle updates.
