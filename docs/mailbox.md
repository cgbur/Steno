# Offline transcript delivery

Two speakers finish a thread while an approved reader is away. Both speakers can close Steno after the service accepts their changes. The reader later saves the current authorized phrases on their own device. Microphone use is independent of read access.

**Local pilot.** The [relay store](../relay/src/mailbox.rs), [device](../peer/src/mailbox.rs) and [Mac example](../mac/src/mail_demo.rs) implement this for a fixed set of 2–8 preapproved devices. The native demo runs in one process with separate temporary SQLCipher stores. A test also runs the service in separate processes over private sockets. No hosted service, account, network discovery or personal recording participates.

## What survives a disconnect

1. **On the speaker’s Mac** a phrase, correction or redaction commits to the encrypted local outbox with a fixed retry deadline. Each device has its own key pair. The fixture pins the roster and writer permissions independently on each Mac.
2. **Put** supplies an encrypted copy for every other authorized device. The mailbox checks the submitting identity, role and entire recipient set and commits all copies together. Only after acceptance can the sender clear that pending revision. Acceptance does not prove that a reader saw anything.
3. **Fetch** reads up to 32 pending updates at a time for the authenticated device and thread. Online and returning readers use this same operation. A future WebSocket notification can prompt a fetch. No open socket is needed for delivery while away.
4. **Ack** follows authentication, decryption and local database commit. It clears only that reader’s exact revision. If a receipt is lost, the same update can be delivered again. The local merge accepts newer revisions and preserves terminal redactions.
5. **Read** uses the recipient’s saved copy. The example can grant an agent limited read access after pickup. Closing the example revokes its link and deletes the disposable databases. A separate personal library stays outside the exercise.

## Data model

One table holds logical mailboxes. The row key is recipient device, thread, author device and phrase number. Its values are revision, expiry and opaque ciphertext. A later correction or deletion replaces the waiting payload. The server sees device relationships, counts, revisions, sizes and timing. It has no audio, transcript plaintext or device secrets. Diagnostics report aggregate operations only.

After acknowledgment the empty row retains its revision until expiry to suppress retries. Each new revision gets up to 30 days from creation. A retry keeps its original deadline. Reads enforce expiry directly. On the next service request at startup and at most hourly thereafter the SQLite adapter sweeps expired rows. Local changes that expired before acceptance are marked unsent. A new device cannot restore an old library. An offline reader who misses the retention window can also miss a redaction. Copies already obtained or exported cannot be recalled.

This is a delivery queue. A complete event log would replay superseded content to a reader who never needed it. The pilot caps a thread at 4,096 phrases per writer and uses the existing 23 KiB per-envelope limit. Each client merges by author and phrase number, then sorts by capture time with deterministic ties.

## Trust and limits

The local host binds each request channel to a preselected device. Clients can submit, fetch and acknowledge. Provisioning and revocation are host operations. A new reader or a changed roster requires a new thread in this pilot. Revoking a device drops its waiting packets and stops submissions under the old roster. The separate Audience screen simulates additional policies for late access and sharing earlier history.

Each sealed copy uses a fresh [Noise K one-way handshake](https://noiseprotocol.org/noise.html#one-way-handshake-patterns) through snow. The authenticated context includes the thread, ordered roster, permissions, author, recipient, phrase number, revision and expiry. This prototype lacks forward secrecy against later compromise of the recipient’s static key. It is unaudited. Use fictional data. A malicious service could drop, delay or selectively withhold updates. Clients cannot prove that a missing redaction or newer revision exists.

Before hosted use, implement authenticated device enrollment, trusted roster changes and key rotation, delivery gap detection, overload limits, explicit history grants, a reviewed group protocol and recovery after expiry. The current app only runs the scripted scenario. Arbitrary personal transcripts cannot be uploaded through it.

## Reproduce

```sh
cargo test --locked -p steno-relay -p steno-peer --test mailbox
cargo test --locked -p steno-peer --lib mailbox
cargo test --locked -p steno-mac --test agent
./test-ui.sh
```

The process test binds identity outside the request, rejects a submission through the wrong device channel, closes both service processes, then starts a fresh one for the absent reader. The agent test reads the closed speakers’ corrected transcript through the stdio helper and checks that the removed text and revoked link are unavailable.
