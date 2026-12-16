# Relay cost and capacity worksheet

**Live routing baseline only.** The estimates exclude durable mailbox writes, recipient fetches, receipt updates, revision markers, storage and offline retries. Recalculate these before budgeting for offline delivery.

Run this offline before deciding whether to provision anything. The calculator needs Python 3.9+ and no credentials. It models the [hosted proposal](relay.md). The binary harness opens a fresh connection and performs six frame transfers for each sync. The persistent routed harness exercises the model below. Its first connection carries two handshake routes and seven update/receipt pairs for a total of 16 routes. Each route involves one inbound and one outbound message. That test verifies the frame count only. Production usage, idle recovery and billing remain unmeasured.

```sh
python3 tools/relay_capacity.py --self-check
python3 tools/relay_capacity.py --rooms 1
python3 tools/relay_capacity.py
python3 tools/relay_capacity.py --reads 11 --writes 1
python3 tools/relay_capacity.py --rooms 5000 --spread 10
python3 tools/relay_capacity.py --rooms 5000 --spread 60
python3 tools/relay_capacity.py --help
```

## Monthly example

The default is 500 simultaneous pairs with six updates **per pair** per minute, an hour daily for 30 days. Each update goes from sender to relay to recipient, followed by an authenticated receipt in reverse. Add two handshake routes per pair. Each route has one inbound and one outbound message. This produces 21.66 million messages, including 60,000 handshake messages beyond the example in the hosting proposal.

| Component | Monthly volume | Estimated USD |
| --- | --- | ---: |
| WebSocket gateway | 21.66 million messages and 1.8 million connection minutes | 22.11 |
| Lambda | 10.89 million calls and 136,125 GB-seconds | 4.45 |
| DynamoDB Standard | 54.18 million read units and 60,000 write units | 6.81 |
| **Modeled subtotal** | | **33.37** |

The table uses five read units per inbound route and no per-route database writes. This is an optimistic budget until the authorization store is implemented. If permission checks use a transactional snapshot of five small items plus a separate connection lookup, and the rate limiter writes once per inbound route, use `--reads 11 --writes 1`. The subtotal rises to **$48.26**. Keep membership checks intact when optimizing. For a two-person pilot the same assumptions give roughly $0.07–$0.10 for those three components.

These are list-price illustrations, excluding free tiers, discounts, high-volume tiers, data transfer, logs, metrics, alarms, storage, separate authorizers, other infrastructure and tax. Use measured billed durations and operations before forecasting spend. The estimate covers healthy operation with small messages. Lost receipts, reconnect loops, delayed outboxes and abusive traffic can raise costs.

## Assumptions and limits

- One connected device per participant and one daily session per room. A full connection round occurs at start and every 110 minutes to allow renewal before the two-hour limit. Add more rounds with `--reconnects`. This assumes connections stay active despite the ten-minute idle timeout. Application-level keepalives, idle presence, typing indicators and membership changes need separate accounting.
- Each update includes one small routed envelope per recipient and one receipt per delivery. `--people` above two is a hypothetical pairwise fan-out model. The hosted group path is unimplemented. A group of four sends to three recipients per update and establishes six pairwise handshakes per round. `--retry-pct` adds repeat deliveries and receipts. Each envelope must fit in one 32 KB frame after encoding.
- One x86 Lambda invocation per connection open, disconnect and inbound message. The default is 256 MB at 50 ms mean billed duration, including time spent calling dependencies. Each invocation sends its own callback directly. Allow separately for additional functions or async queues.
- One read unit per open, one write unit per open and close, plus the specified read and write units per route. DynamoDB [unit accounting](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/read-write-operations.html) depends on consistency, transactions, indexes and item sizes.
- The steady column assumes all rooms are simultaneously active. The reconnect column adds a full wave of opens, handshakes and old disconnects while normal traffic continues. `--spread` sets the window for the capacity calculation, independent of monthly extra reconnect rounds. It assumes evenly distributed retries. Real one-second peaks can be higher.
- Lambda concurrency is the larger of rate times mean duration and synchronous request rate divided by ten, rounded up. This is a floor with no safety margin. Cold starts and per-function ramp rates need load testing. Consider other workloads consuming shared regional quotas.

For 10,000 connected devices in pairs, spreading a reconnect over ten seconds would require 1,000 opens/s, twice the default quota. Sixty seconds lowers the average to about 167 opens/s. Use randomized backoff, renew sockets at staggered times and test throttled delivery with synthetic clients. Check actual regional quotas, DynamoDB partition distribution, table warm throughput and tail latency before a rollout. A low average does not rule out hot keys.

## AWS references

US East (N. Virginia) illustrative rates, checked December 15, 2026. Recheck before deployment.

- [API Gateway pricing](https://aws.amazon.com/api-gateway/pricing/) uses $1 per million messages and $0.25 per million connection minutes. [WebSocket quotas](https://docs.aws.amazon.com/apigateway/latest/developerguide/apigateway-execution-service-websocket-limits-table.html) include 500 opens/s by default. [Regional throttles](https://docs.aws.amazon.com/apigateway/latest/developerguide/limits.html) include callbacks in the shared 10,000 requests/s reference for this region.
- [Lambda pricing](https://aws.amazon.com/lambda/pricing/) uses $0.20 per million requests and $0.0000166667 per x86 GB-second. [Lambda quotas](https://docs.aws.amazon.com/lambda/latest/dg/gettingstarted-limits.html) list a typical 1,000 concurrent executions and ten synchronous requests/s per execution environment. New accounts may start lower.
- [DynamoDB pricing](https://aws.amazon.com/dynamodb/pricing/) uses $0.125 per million reads and $0.625 per million writes in request units. [On-demand throughput](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/on-demand-capacity-mode.html) gives a new table baseline of 12,000 reads/s and 4,000 writes/s. These are starting references rather than hard ceilings.
