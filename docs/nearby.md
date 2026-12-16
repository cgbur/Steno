# Nearby pilot

Nearby lets two people test an encrypted live transcript without an account, relay or saved library. Start with fictional speech on one Mac. The protocol and the handling of secrets have not had an independent security review.

## Lifecycle

1. **Create invitation** binds one TCP listener on an ephemeral port. The default is 127.0.0.1. A host can instead select a private IPv4 address assigned to an active interface, which could include a VPN. Check that the address belongs to the intended network. There is no discovery or port forwarding.
2. **Copy invitation** places a secret on the clipboard. Share it privately. The app requests a host-only, concealed pasteboard item and clears an unchanged copy when the invitation ends. Clipboard managers, other apps, crash reports and the service used to share the invitation can retain it.
3. **Review invitation** decodes an address locally. Confirm the address with the host before clicking **Connect**. Both sides reject public addresses. Both machines need working clocks. The first successful handshake closes the listener. Cancel, expiry or five unsuccessful handshakes also close it.
4. Compare **all four groups** on a separate trusted call. Cancel if anything differs. Each side must approve before the original five-minute deadline. Approval binds this connection only. There are no accounts, remembered identities, automatic reconnections or third participants.
5. **Send sample phrase** works with the mic off. **Share my speech** starts local capture on this copy only. The microphone may pick up other voices in the room or on speakers. **Stop sharing** finishes the last phrase and keeps the connection open. Use headphones, get consent and wait for delivery before leaving.
6. **Leave** ends the pair. On disconnection, capture stops when the app detects the loss. Pending changes and unfinished speech can be lost. Each side keeps its own last view in memory until **Done** or close. Copying puts plaintext on the clipboard. A new invitation starts empty. While connected, [Copy thread link](agent.md) grants a local agent temporary read access to the available speech so far. Either side leaving or a detected connection loss invalidates that link. Nearby stays out of personal history.

## Wire and limits

The versioned invitation encodes a private or loopback IPv4 address, port, Unix expiry and 32 random bytes. It uses unpadded base64url. Possession allows an attempt to join. The initial [Noise handshake](https://noiseprotocol.org/noise.html) uses `Noise_XXpsk0_25519_ChaChaPoly_BLAKE2s` via snow, the random bytes as a pre-shared key, fresh key pairs and a prologue covering the protocol version and invitation header. The comparison string displays the first 64 bits of the handshake hash. Both approval events travel over the encrypted connection. Trust depends on actually comparing the codes with the intended person. The network can observe addresses, packet sizes and timing.

Transport uses two-byte length prefixes, a 32 KiB ciphertext ceiling and four-second socket timeouts. Polling checks for changes roughly every 180 ms. Idle connections send a heartbeat after five seconds and expire after twenty seconds without an incoming frame while polling. A stalled Mac or a sleeping process may detect loss later. No raw microphone samples or interim recognition results are sent.

Each participant can contribute up to 4,096 phrases of up to 1,024 UTF-8 bytes. Revisions and removals refer to the author's sequence number. Delivery is confirmed when the other in-memory database acknowledges the exact revisions. A receipt does not guarantee deletion of copies. A disconnected pair has no retry queue. Rows sort by local capture wall time with deterministic tie breaking. Clock differences can affect order.

## Before testing with another person

On two separate Macs with the same build and a trusted private network, check local network prompts and firewall behavior. Start with a synthetic phrase each way. Verify mismatched codes are rejected, edits and redactions reach the other window, and leaving stops the other side's capture. Test sleep, network interruption, a rejected permission and a fresh invitation. Do not use sensitive conversations for this pilot. Review distribution, identity, privacy and recovery before wider use.
