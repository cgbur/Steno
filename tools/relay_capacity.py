#!/usr/bin/env python3
"""Estimate a proposed persistent, pairwise WebSocket relay. See docs/relay-capacity.md."""
import argparse
import math

# First-tier USD, us-east-1. No free tier. All request rates per million.
MESSAGE, MINUTE = 1.00, 0.25
INVOKE, GB_SECOND = 0.20, 0.0000166667
READ, WRITE = 0.125, 0.625


def estimate(rooms=500, people=2, minutes=60, days=30, updates=6, reconnects=0,
             retry_pct=0, spread=60, duration_ms=50, memory_mb=256,
             reads=5, writes=0):
    users = rooms * people
    fanout = people - 1
    # One simultaneous daily session per room. Renew every 110 minutes.
    connections = users * days * (math.ceil(minutes / 110) + reconnects)
    connection_minutes = users * days * minutes
    events = rooms * days * minutes * updates
    # One update and one authenticated receipt per recipient. One handshake
    # envelope each way per pair on each full-room connection round.
    update_routes = events * fanout * 2 * (1 + retry_pct / 100)
    handshake_routes = connections * fanout
    routes = update_routes + handshake_routes
    messages = 2 * routes  # inbound + outbound
    invocations = routes + 2 * connections  # connect and disconnect
    seconds = duration_ms / 1000
    compute = invocations * seconds * memory_mb / 1024
    rru = routes * reads + connections
    wru = routes * writes + 2 * connections
    costs = {
        "Gateway messages": messages * MESSAGE / 1e6,
        "Gateway connections": connection_minutes * MINUTE / 1e6,
        "Lambda requests": invocations * INVOKE / 1e6,
        "Lambda compute": compute * GB_SECOND,
        "DynamoDB reads": rru * READ / 1e6,
        "DynamoDB writes": wru * WRITE / 1e6,
    }
    volumes = {
        "Connection minutes": connection_minutes,
        "Connections opened": connections,
        "Room updates": events,
        "Routed updates + receipts": update_routes,
        "Routed handshakes": handshake_routes,
        "Gateway message units": messages,
        "Lambda invocations": invocations,
        "Lambda GB-seconds": compute,
        "DynamoDB read units": rru,
        "DynamoDB write units": wru,
    }

    def demand(opens):
        # Rejoin while normal traffic continues, with old sockets disconnecting.
        inbound = update_routes / (days * minutes * 60) + opens * fanout
        calls = inbound + 2 * opens
        return {
            "Socket opens/s": opens,
            "Callback requests/s": inbound,
            "Gateway requests/s": inbound * 2 + 2 * opens,
            "Lambda calls/s": calls,
            "Lambda concurrency floor": math.ceil(max(calls * seconds, calls / 10)),
            "DynamoDB read units/s": inbound * reads + opens,
            "DynamoDB write units/s": inbound * writes + 2 * opens,
        }

    return costs, volumes, demand(0), demand(users / spread)


def self_check():
    costs, volumes, steady, storm = estimate()
    assert volumes["Room updates"] == 5_400_000
    assert volumes["Routed handshakes"] == 30_000
    assert math.isclose(costs["Gateway messages"] + costs["Gateway connections"], 22.11)
    assert steady["Lambda concurrency floor"] == 10
    assert storm["Lambda concurrency floor"] == 15
    _, group, _, _ = estimate(people=4, retry_pct=10)
    assert math.isclose(group["Routed updates + receipts"], 10_800_000 * 3 * 1.1)
    _, renewal, _, _ = estimate(minutes=111, reconnects=1, updates=0)
    assert renewal["Connections opened"] == 90_000
    assert renewal["Gateway message units"] == 180_000
    print("Passed pair, fan-out, retries, concurrency, renewal and idle checks.")


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.ArgumentDefaultsHelpFormatter)
    p.add_argument("--rooms", type=int, default=500, help="simultaneous active rooms")
    p.add_argument("--people", type=int, default=2, help="devices per room")
    p.add_argument("--minutes", type=int, default=60, help="connected minutes per device per day")
    p.add_argument("--days", type=int, default=30, help="active days in the month")
    p.add_argument("--updates", type=float, default=6, help="updates per room per minute")
    p.add_argument("--reconnects", type=int, default=0, help="extra full reconnect rounds per day")
    p.add_argument("--retry-pct", type=float, default=0, help="extra percent of update and receipt routes")
    p.add_argument("--spread", type=int, default=60, help="seconds to spread a full reconnect wave")
    p.add_argument("--duration-ms", type=int, default=50, help="mean billed duration per Lambda call")
    p.add_argument("--memory-mb", type=int, default=256, help="Lambda memory in MB")
    p.add_argument("--reads", type=int, default=5, help="DynamoDB read units per inbound route")
    p.add_argument("--writes", type=int, default=0, help="DynamoDB write units per inbound route")
    p.add_argument("--self-check", action="store_true", help="run model checks and exit")
    args = vars(p.parse_args())
    if args.pop("self_check"):
        self_check()
        return
    for name, value in args.items():
        if not math.isfinite(value) or value < 0:
            p.error(name + " must be finite and nonnegative")
    if min(args[k] for k in ("rooms", "spread", "duration_ms")) < 1 or args["people"] < 2:
        p.error("use positive rooms, spread and duration, and at least two people")
    if not 1 <= args["minutes"] <= 1440 or not 1 <= args["days"] <= 31:
        p.error("use 1–1440 minutes and 1–31 days")
    if not 128 <= args["memory_mb"] <= 10240:
        p.error("use 128–10240 MB of Lambda memory")

    costs, volumes, steady, storm = estimate(**args)
    print("Proposed persistent relay | us-east-1 | first-tier USD | no free tier")
    print("Monthly volume")
    for key, value in volumes.items():
        print(f"  {key:29} {value:16,.2f}")
    print("Monthly charges")
    for key, value in costs.items():
        print(f"  {key:29} {value:16,.4f}")
    print(f"  {'Modeled subtotal':29} {sum(costs.values()):16,.4f}")
    print("Excludes storage, logging, monitoring, transfer, tax and supporting services.")
    print(f"\n  {'Simultaneous load':29} {'Steady':>12} {'Reconnect':>12}")
    for key in steady:
        print(f"  {key:29} {steady[key]:12,.2f} {storm[key]:12,.2f}")
    limits = {"Socket opens/s": 500, "Gateway requests/s": 10000,
              "Lambda concurrency floor": 1000, "DynamoDB read units/s": 12000,
              "DynamoDB write units/s": 4000}
    for key, reference in limits.items():
        if storm[key] >= reference:
            print(f"Review {key} against reference {reference:,} before adding headroom.")
    print("Check shared account quotas and table warm throughput. This is a model, not a load test.")


if __name__ == "__main__":
    main()
