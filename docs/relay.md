# Relay operations and hosting proposal

## What runs today

The [mailbox pilot](mailbox.md) handles encrypted offline delivery for preapproved devices. The service uses SQLite in the example and process tests. It is independent of the status listener and the earlier live routing experiment.

The [Nearby pilot](nearby.md) connects two processes directly. It bypasses the relay and requires no hosting.

The standalone relay listens on loopback for a fixed status check. It has four blocking workers, each with a two-second socket read and write timeout. Start it with `cargo run --locked -p steno-relay`. Run `target/debug/steno-relay --probe` in another terminal. The encrypted two-peer experiment starts a separate, short-lived listener in its own process. Neither listener provides public accounts, room authorization or remote delivery. Keep both on loopback.

The [gateway module](../relay/src/gateway.rs) is a local, stateless routing prototype. Run `cargo test --locked -p steno-relay --test gateway`. The tests supply a trusted connection identity and an authorization snapshot. They exercise revoked devices, stale leases, room epochs and size limits over a text envelope. The router returns a proposed delivery. It has no cloud callback, deployed handler, durable store, production authentication or rate limiter. The paired clients support the original binary format and a routed text format.

Run `cargo test --locked -p steno-peer --test routed -- --nocapture` for a persistent pair over real loopback WebSockets. The harness assigns synthetic credentials to sockets. The clients authenticate the endpoint, room, epoch and ordered device names in the Noise handshake and pin the transport scope in each encrypted store. The test sends simultaneous updates, a correction before receipt, a redaction and heavily escaped text. It then denies a send on a live connection and retries the pending revision after reconnecting to the original scope. The test drives socket readiness explicitly. A blocking read times out after four seconds. There is no background reconnect loop.

The status process writes a startup event and a JSON summary every 15 seconds to stderr. Run `cargo test --locked -p steno-peer --test pair -- --nocapture` for the pair summary. Each process has independent counters. No external monitoring service receives these events.

| Field in `relay.totals` | Meaning |
| --- | --- |
| `unix_s`, `schema` | UTC snapshot time in seconds and schema version |
| `active`, `peak_active` | Current and peak operations. One pair is one operation. |
| `probes_ok`, `probes_rejected`, `probe_failures`, `accept_failures` | Valid status requests, unexpected messages, handshake or I/O failures, and listener errors |
| `pairs_closed`, `pairs_interrupted`, `pair_failures` | WebSocket close, deliberate test interruption, and other failed exchanges |
| `frames_forwarded`, `bytes_forwarded` | Successful binary writes, including handshakes, counted on exchange completion |
| `route_bytes_in`, `route_bytes_approved` | Total incoming text envelope bytes including denials, and outgoing envelope bytes approved for forwarding. A callback can still fail. |
| `mail_queued`, `mail_fetched`, `mail_cleared`, `mail_expired` | Recipient rows inserted or revised, returned including retries, cleared by exact receipt, and swept including empty revision markers. |
| `mail_rejected`, `mail_failures` | Invalid or unauthorized session requests and service errors. |
| `route_allowed`, `route_denied`, `route_invalid`, `route_throttled`, `route_unavailable` | Gateway decisions within a process using the router. Allowed counts authorization, without implying delivery. |
| `duration_le_10ms`, `duration_le_100ms`, `duration_le_1s`, `duration_over_1s` | Disjoint duration buckets. Pair latency includes waiting for both peers. |

Counters reset when the process restarts. Compute rates from successive deltas within one process lifetime. A WebSocket write or clean close cannot establish delivery. Only the authenticated recipient's receipt confirms local commit. A relay cannot reliably diagnose an incorrect encryption key from a socket close.

Only fixed field names, a snapshot time and numbers enter the summary. Keep payloads, keys, raw errors, request headers, tokens, URLs, addresses and user, room and device identifiers out of diagnostics. Even aggregate counts can reveal usage in a small deployment. Restrict log access and keep retention short. The fixture scripts print the two synthetic sentences for test verification.

## Proposed first hosted deployment

Start in one region with invite-only one-to-one sessions. Keep the local and hosted transports behind the same interface. The synchronous local test needs an event loop, protected remote transport and independent endpoint identity before this can ship.

1. **API Gateway WebSocket** owns each secure connection. Authenticate the registered device during connection. Use a short-lived credential and require possession of that device's key. Client-side verification of the peer's key remains independent.
2. **Stateless Rust Lambda handlers** handle connect, route and disconnect. Authorize the current sender, room membership, recipient and limits on every send. Authentication on connect alone cannot cover later removal or revocation. Bound frame size, invitation creation, connections, fan-out and bytes per account. Reject unrecognized routes. Never accept a raw target connection ID from a sender.
3. **DynamoDB on demand** holds durable device approvals and membership plus expiring connection records. Key connections by opaque device ID and store the current connection ID, generation and expiry. Use conditional writes so a late disconnect cannot remove a newer connection. Use strongly consistent authorization reads where a stale allow would leak access. Keep room access bounded and avoid any shared global traffic counter on the write path.
4. **Encrypted delivery** adds pending rows keyed by recipient device, thread, author and phrase. Use conditional writes and a transaction covering the roster and every recipient. A WebSocket callback can notify connected devices to fetch. Retrying a fetch after a lost notification must work independently. Drop the payload on exact recipient acknowledgment and keep a short-lived revision marker. Enforce expiry in application reads and use [DynamoDB TTL](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/TTL.html) for cleanup. The local mailbox uses the same delivery rules. Split and bound uploads and fetch pages for the deployed transport before sending them over WebSockets.

An individual function failure loses no durable peer state. On delivery uncertainty, reconnect with jittered backoff, reauthenticate, establish fresh encryption state and retry outstanding revisions. Preserve redactions across retries. During a regional outage, continue local capture and queue pending changes on the device. This proposal has no cross-region failover.

## Limits to test before launch

- [API Gateway rejects incoming binary messages](https://docs.aws.amazon.com/apigateway/latest/developerguide/websocket-api-develop-binary-media-types.html). Base64-encode ciphertext inside a text envelope and cap the entire serialized envelope below 32 KiB. The peer’s 65,535-byte wire limit is too large. The local gateway prototype caps the opaque payload at 23 KiB and the encoded frame at 32,767 bytes. Bound batching before encryption and test exact encoded lengths.
- [WebSocket quotas](https://docs.aws.amazon.com/apigateway/latest/developerguide/apigateway-execution-service-websocket-limits-table.html) include a two-hour maximum connection, ten-minute idle timeout and a default regional limit of 500 new connections per second per account. Test staggered renewal, idle recovery, delayed callbacks and mass reconnection. Check Lambda concurrency, management API and database limits under the same test.
- [Disconnect is best effort](https://docs.aws.amazon.com/apigateway/latest/developerguide/apigateway-websocket-api-route-keys-connect-disconnect.html). Invalidate stale destinations on failed sends. Check expiry on each read. [DynamoDB TTL](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/TTL.html) may take days to clean up.
- [On-demand capacity](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/on-demand-capacity-mode.html) can throttle during sudden growth. Test throttling, a hot room, downstream timeouts, offline peers, duplicate sends and revocation during retry. A healthy status probe alone says little about these failures.

## Cost and visibility

See the [capacity worksheet and offline calculator](relay-capacity.md) for the full model, retry spikes and assumptions. It assumes persistent WebSockets. The routed harness reuses its sockets. The original binary test reconnects per sync.

Model connection minutes, messages in both directions, acknowledgments, group fan-out and reconnect traffic separately. Never send samples, partial words or mic activity for each audio frame.

For illustration, 1,000 people in 500 pairs talking for one hour daily for 30 days use 1.8 million connection minutes. Six finalized phrases per pair per minute produce 5.4 million updates. One inbound send, one outbound delivery and the same two legs for a receipt give 21.6 million billable messages assuming one small frame each. At the [US East (N. Virginia) pricing example](https://aws.amazon.com/api-gateway/pricing/), the gateway subtotal is $21.60 for messages and $0.45 for connections. This excludes handshakes, presence, retries, other messages, Lambda, database operations, logs, metrics, alarms, transfer and tax. Verify current regional pricing and traffic assumptions before deploying.

Use aggregate CloudWatch metrics for connection attempts, authorization denials, bytes, stale destinations, handler errors, throttles, latency and capacity. Keep dimensions limited to environment, region, route and result class. Disable payload tracing and review platform access logs separately. Use a recurring synthetic two-device exchange to measure end-to-end receipt latency and failures without collecting real message contents. Alert on repeated synthetic failures, sustained throttles, high error rates and unexpected spend. Set concurrency and rate limits as well as budget alerts. Compare managed gateway costs with a pool of long-lived Rust workers only after measuring actual traffic.
