# Steno

A temporary solo timeline for macOS. No account required. Quit with ⌘Q to discard the session. Ending stops the clock and microphone and leaves entries searchable until reset or quit.

## Run

Use Cargo, rustc and Apple Command Line Tools. Tested on Apple silicon with Cargo and rustc 1.100.1 and Apple Swift 6.4.4. The first build fetches locked crates.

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

Press Return to post. Use the eraser to immediately redact an entry. Choose Start mic to request permissions. Apple Speech must support on-device US English. Partial text appears above the composer. Final results or the latest partial on stop enter the timeline at the first segment's offset. Stopping can omit the last words. No cloud fallback, audio files, system audio capture or bundled models. If local recognition fails, typing remains available.

## Boundaries

- Rust owns monotonic session time, mixed event ordering, search, local redaction tombstones and WebSocket status. The core has no dependencies or I/O. Each session has one author. Replay tests cover stale local events only.
- SwiftUI owns the window, drafts and presentation. AVFoundation and Speech handle permission, capture and local recognition. A C ABI links the Rust static library. JSON snapshots stay in process.
- The optional server binds 127.0.0.1:47321. The client probes every five seconds with a fixed steno/1/probe message and expects steno/1/ready. No identifiers, transcript fields or audio. This unauthenticated development check only indicates availability.
- No app-managed disk history or transcript logs. Memory is not securely zeroed. This prototype does not protect against OS snapshots, swap or local process inspection. The build is ad hoc signed.

## Roadmap

Keep Zoom or Slack for voice. Each consenting Mac transcribes only its own mic and discards audio. Evaluate Handy transcribe.cpp with Cohere Transcribe 2 Nano, speech detection and timestamps. Encrypt history and search locally under Keychain-protected keys before persistence.

Google sign-in restores verified friends only. No remote backup. Invite verified devices to ad hoc groups, show elapsed time, and restrict content to membership intervals. Keep DMs separate. Use MLS key changes and signed independent event streams over an untrusted WebSocket relay with no hidden admins or content logs. Author redactions win on sync. No CRDT required.

Expose scoped live references for external agents through local MCP list, search and read. Require in-app approval for proposed redactions. No built-in agents. Plan signed Sparkle updates.
