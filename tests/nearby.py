"""Two independent copies of the signed binary. Only synthetic text and loopback."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import time


@contextmanager
def client(binary, *args):
    process = subprocess.Popen([binary, *args], stdin=subprocess.PIPE,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        yield process
    finally:
        process.stdin.close()
        try:
            process.wait(timeout=6)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        assert process.returncode == 0


def send(client, op, **args):
    print(json.dumps(dict(op=op, **args)), file=client.stdin, flush=True)


def read(client):
    assert select.select([client.stdout], [], [], 7)[0], "Steno stopped responding"
    return json.loads(client.stdout.readline())


def command(client, op, **args):
    send(client, op, **args)
    return read(client)


def poll(client):
    for _ in range(150):
        view = command(client, "poll")
        if view is not None:
            return view
        time.sleep(0.01)
    raise AssertionError("No state change")


def run(binary):
    first = os.environ.get("STENO_FIXTURE_FIRST", "The quick brown fox jumps over the lazy dog.")
    second = os.environ.get("STENO_FIXTURE_PHRASE", "The train leaves tomorrow morning.")
    assert first.lower() == "the quick brown fox jumps over the lazy dog."
    assert second.lower() == "the train leaves tomorrow morning."
    helper = binary.parent.parent / "Helpers" / "steno-mcp"
    with client(binary, "--test-nearby") as host, client(binary, "--test-nearby") as guest, client(helper) as agent:
        wait = command(host, "host", ip="127.0.0.1")
        assert host.pid != guest.pid
        invitation = wait["invite"]
        assert command(guest, "inspect", invite=invitation)["address"] == wait["address"]
        send(guest, "join", invite=invitation)
        a, b = poll(host), read(guest)
        assert a["phase"] == b["phase"] == "verify" and a["code"] == b["code"]
        assert "reference" not in command(guest, "snapshot")
        assert command(host, "approve", code=a["code"])["phase"] == "verify"
        assert poll(guest)["remoteApproved"]
        assert command(guest, "approve", code=b["code"])["phase"] == "live"
        assert poll(host)["phase"] == "live"
        for sender, receiver, text in ((host, guest, first), (guest, host, second)):
            assert command(sender, "phrase", text=text, wall=0)["pending"]
            assert any(r["text"] == text and not r["mine"] for r in poll(receiver)["rows"])
            assert not poll(sender)["pending"]
        def rpc(method, params, notify=False):
            req = dict(jsonrpc="2.0", method=method, params=params)
            if not notify:
                req["id"] = 1
            print(json.dumps(req), file=agent.stdin, flush=True)
            if not notify:
                return read(agent)["result"]

        rpc("initialize", dict(protocolVersion="2025-11-25", capabilities={},
                               clientInfo=dict(name="fixture", version="1")))
        rpc("notifications/initialized", {}, notify=True)
        reference = command(guest, "snapshot")["reference"]

        assert reference.startswith("steno://thread/")
        info = rpc("tools/call", dict(name="steno_thread", arguments=dict(reference=reference)))
        meta = json.loads(info["content"][0]["text"])
        assert meta["kind"] == "nearby" and meta["state"] == "live"
        assert meta["phraseCount"] == 2 and "phrases" not in meta

        def read_link(query=None):
            args = dict(reference=reference)
            if query:
                args["query"] = query
            result = rpc("tools/call", dict(name="steno_search" if query else "steno_read",
                                             arguments=args))
            assert reference not in str(result)
            if result["isError"]:
                return None
            return json.loads(result["content"][0]["text"])["phrases"]

        assert {row["source"]:row["text"] for row in read_link()} == {"peer": first, "local":second}
        command(host, "phrase", text="Later speech", wall=0)
        assert "Later speech" in str(poll(guest)["rows"])
        assert not poll(host)["pending"]
        assert read_link("Later speech") == []
        command(host, "edit", id=2, text="Revised sample")
        assert "Revised sample" in str(poll(guest)["rows"])
        assert not poll(host)["pending"]
        assert read_link("revised")[0]["text"] == "Revised sample"
        command(host, "redact", id=2)
        final = poll(guest)
        assert "Revised sample" not in str(final) and second in str(final)
        assert not poll(host)["pending"]
        assert [row["text"] for row in read_link()] == [second]
        command(guest, "leave")
        assert read_link() is None
        assert poll(host)["phase"] == "ended"
        assert command(guest, "join", invite=invitation)["phase"] == "closed"
        for app in (host, guest, agent):
            app.stdin.close()
            app.wait(timeout=5)
            logs = app.stderr.read()
            assert all(item not in logs for item in (invitation, a["code"], first, second, reference))
    print("Separate Steno processes passed invitation, approval, two-way speech, MCP thread-link, edit, redaction, disconnect and replay rejection")


if __name__ == "__main__":
    run(Path(sys.argv[1]).resolve() / "Contents/MacOS/Steno")
