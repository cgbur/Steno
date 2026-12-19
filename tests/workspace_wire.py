#!/usr/bin/env python3
"""Run native clients on a private, disposable WebSocket gateway.

The relay uses the real AWS SDKs with fixed loopback endpoints. Moto emulates
DynamoDB. No real tokens, service profiles, clipboard, or stored Stenos.
"""
import asyncio
import contextlib
import json
import os
from pathlib import Path
from socketserver import ThreadingMixIn
import secrets
import subprocess
import sys
import threading
from urllib.parse import unquote
from wsgiref.simple_server import WSGIRequestHandler, WSGIServer, make_server

import boto3
from moto.server import create_backend_app
from websockets.asyncio.server import serve
from websockets.exceptions import ConnectionClosed

from workspace_identity import TestIdentity


HOST = "127.0.0.1"
ROOT = Path(__file__).resolve().parents[1]
TABLE = "test-steno"


class Quiet(WSGIRequestHandler):
    def log_message(self, *_):
        pass


class CallbackServer(ThreadingMixIn, WSGIServer):
    daemon_threads = True
    request_queue_size = 16


@contextlib.contextmanager
def http(app, server_class=WSGIServer):
    # Keep the database single-threaded. Gateway callbacks must be able to
    # arrive concurrently, including while another socket is unresponsive.
    with make_server(HOST, 0, app, handler_class=Quiet, server_class=server_class) as server:
        thread = threading.Thread(target=server.serve_forever, args=(0.05,), daemon=True)
        thread.start()
        try:
            yield server.server_port
        finally:
            server.shutdown()
            thread.join()


def database(port):
    db = boto3.client("dynamodb", region_name="us-west-2",
                      aws_access_key_id="test", aws_secret_access_key="test",
                      endpoint_url=f"http://{HOST}:{port}")
    db.create_table(TableName=TABLE, BillingMode="PAY_PER_REQUEST",
                    AttributeDefinitions=[dict(AttributeName=k, AttributeType="S")
                                          for k in ("pk", "sk")],
                    KeySchema=[dict(AttributeName=k, KeyType=t)
                               for k, t in (("pk", "HASH"), ("sk", "RANGE"))])
    return db


def relay_binary():
    rows = subprocess.check_output(["cargo", "test", "--locked", "--offline", "--no-run",
                                    "--bin", "steno-workspace", "--message-format=json"],
                                   cwd=ROOT / "infra/relay", text=True)
    return next(row["executable"] for row in map(json.loads, rows.splitlines())
                if row.get("executable") and row["target"]["name"] == "steno-workspace")


class Gateway:
    def __init__(self):
        self.path = "/" + secrets.token_hex(24)
        self.identity = TestIdentity(self.path)
        self.seq = 0
        self.pending = {}
        self.names = {}
        self.clients = {}
        self.faults = {}
        self.failure = None
        self.counts = {}
        self.largest = 0
        self.pages = 0
        self.scoped = 0
        self.transient = None
        self.failures_left = 0
        self.retry_hints = 0
        self.throttled = {}
        self.gates = {}
        self.blocked = []

    async def read(self):
        async for line in self.relay.stdout:
            if line.startswith(b"WIRE "):
                _, seq, result = line.decode().strip().split(" ", 2)
                reply = self.pending.pop(int(seq), None)
                if reply and not reply.done():
                    reply.set_result(result)

    async def call(self, socket, **args):
        self.seq += 1
        data = json.dumps(dict(socket=socket, seq=self.seq, **args))
        future = self.loop.create_future()
        seq = self.seq
        self.pending[seq] = future
        try:
            self.relay.stdin.write((data + "\n").encode())
            await self.relay.stdin.drain()
            return await asyncio.wait_for(future, 10)
        finally:
            self.pending.pop(seq, None)

    async def admit(self, connection, request):
        from http import HTTPStatus
        headers = request.headers
        name = self.identity.tokens.get(headers.get("Authorization", "").removeprefix("Bearer "))
        if request.path == self.path and name:
            sid = str(connection.id)
            if os.environ.get("STENO_WIRE_LEGACY") == "1":
                status = await self.call(sid, name=name, key=headers.get("X-Steno-Key"),
                                         invite=headers.get("X-Steno-Invite", ""))
            else:
                fields = {key.lower(): headers[key] for key in
                          ("Authorization", "X-Steno-Key", "X-Steno-Invite") if key in headers}
                status = await self.call(sid, headers=fields)
            if status == "ok":
                self.names[sid] = name
                return None
            print("Fixture connect declined:", status, flush=True)
        return connection.respond(HTTPStatus.FORBIDDEN, "Invalid fixture")

    async def command(self, connection, body):
        action = json.loads(body)
        kind = action["action"]
        if kind == "documents" and action.get("room"):
            self.scoped += 1
        self.counts[kind] = self.counts.get(kind, 0) + 1
        if "Fixture phrase" in body or "Fixture replacement" in body or "Loopback fixture" in body:
            self.failure = "Unexpected plaintext in command"
            raise AssertionError(self.failure)
        sid = str(connection.id)
        key = (self.names[sid], "send:" + kind)
        if self.faults.pop(key, None) == "throttle":
            # A simulated gateway rejection, before any Lambda invocation.
            self.throttled[key] = action
            await connection.send(json.dumps({
                "message": "Too Many Requests", "statusCode": 429, "connectionId": sid,
                "requestId": secrets.token_hex(10),
            }))
            return
        if key in self.throttled and self.throttled.pop(key) != action:
            self.failure = "Throttle retry changed the original command"
            raise AssertionError(self.failure)
        status = await self.call(sid, body=body)
        if status != "ok":
            print("Fixture request declined:", kind, status, flush=True)
            with contextlib.suppress(ConnectionClosed):
                await connection.send('{"type":"rejected"}')

    async def session(self, connection):
        sid = str(connection.id)
        self.clients[sid] = connection
        work = set()

        def done(task):
            work.discard(task)
            if not task.cancelled() and task.exception() is not None:
                self.failure = f"Gateway callback failed: {task.exception()}"

        try:
            async for text in connection:
                # Gateway may have several independent Lambda invocations in flight.
                task = asyncio.create_task(self.command(connection, text))
                work.add(task)
                task.add_done_callback(done)
        except ConnectionClosed:
            pass
        finally:
            self.clients.pop(sid, None)
            await self.call(sid)
            if work:
                await asyncio.gather(*work)
            self.names.pop(sid, None)

    async def callback(self, path, body):
        if path == self.path:
            spec = json.loads(body)
            fault = (spec["name"], spec["type"])
            if fault == ("Gateway", "deliveries") and spec["op"] == "barrier":
                self.gates = {kind: (asyncio.Event(), set()) for kind in ("workspace", "phrase")}
                return "200 OK"
            if fault == ("DynamoDB", "TransactWriteItems"):
                # Cause a completed cancellation, never an actual AWS write.
                if self.failures_left or spec["op"] not in ("conflict", "capacity"):
                    return "400 Bad Request"
                self.transient = spec["op"]
                self.failures_left = 1 if self.transient == "conflict" else 4
                return "200 OK"
            allowed = ("throttle",) if fault[1].startswith("send:") else ("drop", "repeat", "close")
            if fault in self.faults or spec["op"] not in allowed:
                return "400 Bad Request"
            self.faults[fault] = spec["op"]
            return "200 OK"
        if not path.startswith("/@connections/"):
            return "404 Not Found"
        sid = path.split("/")[-1]
        client = self.clients.get(sid)
        if not client:
            return "410 Gone"
        frame = json.loads(body)
        self.largest = max(len(body), self.largest)
        if frame["type"] == "documents":
            self.pages += 1
        if frame["type"] == "retry":
            self.retry_hints += 1
        if len(body) > 32768:
            self.failure = "WebSocket frame too large"
            return "413 Payload Too Large"
        name = self.names[sid]
        kind = frame["type"]
        if kind in self.gates:
            # Hold the first callback of this three-person launch. The two
            # other requests should reach the gateway before it returns.
            rows = frame.get("rooms", []) if kind == "workspace" else [frame["phrase"]]
            if any(len(row["readers"]) == 3 for row in rows):
                release, arrived = self.gates[kind]
                if not release.is_set():
                    arrived.add(name)
                    if len(arrived) == 3:
                        release.set()
                    elif len(arrived) == 1:
                        try:
                            await asyncio.wait_for(release.wait(), 0.7)
                        except asyncio.TimeoutError:
                            self.blocked.append(kind)
                            release.set()
        if kind == "workspace" and frame.get("rooms") and (name, "rooms") in self.faults:
            kind = "rooms"
        if kind == "documents" and frame.get("next") is None and (name, "finalPage") in self.faults:
            kind = "finalPage"
        op = self.faults.pop((name, kind), None)
        if op == "drop":
            return "200 OK"
        if op == "close":
            client.transport.abort()
            return "410 Gone"
        try:
            await client.send(body)
            if op == "repeat":
                await client.send(body)
        except ConnectionClosed:
            return "410 Gone"
        return "200 OK"

    def application(self, env, respond):
        size = int(env.get("CONTENT_LENGTH") or 0)
        body = env["wsgi.input"].read(size)
        path = unquote(env["PATH_INFO"])
        reply = self.identity.handle(env["REQUEST_METHOD"], path, env["QUERY_STRING"], body, respond)
        if reply is not None:
            return reply
        call = self.callback(path, body)
        result = asyncio.run_coroutine_threadsafe(call, self.loop).result(5)
        respond(result, [("Content-Length", "0")])
        return [b""]

    def storage(self, env, respond):
        if self.failures_left and env.get("HTTP_X_AMZ_TARGET", "").endswith(".TransactWriteItems"):
            self.failures_left -= 1
            # A contention or capacity cancellation is not a stale revision.
            reason = "TransactionConflict" if self.transient == "conflict" else "ProvisionedThroughputExceeded"
            body = json.dumps({
                "__type": "com.amazonaws.dynamodb.v20120810#TransactionCanceledException",
                "message": "Simulated transaction cancellation",
                "CancellationReasons": [{"Code": code} for code in ("None", "None", reason, "None", "None")]
            }).encode()
            respond("400 Bad Request", [("Content-Type", "application/x-amz-json-1.0"),
                                        ("Content-Length", str(len(body)))])
            return [body]
        return self.db(env, respond)

    async def run(self, binary):
        self.loop = asyncio.get_running_loop()
        self.db = create_backend_app("dynamodb")
        with http(self.storage) as ddb, http(self.application, CallbackServer) as gateway:
            table = database(ddb)
            env = dict(os.environ, TEST_DDB_PORT=str(ddb), TEST_GATEWAY_PORT=str(gateway))
            self.relay = await asyncio.create_subprocess_exec(
                binary, "wire_check::loopback", "--ignored", "--nocapture",
                env=env, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE)
            try:
                await asyncio.wait_for(self.relay.stdout.readuntil(b"WIRE_READY\n"), 15)
                watch = asyncio.create_task(self.read())
                async with serve(self.session, HOST, 0, process_request=self.admit,
                                 max_size=32768, compression=None, close_timeout=1) as server:
                    port = server.sockets[0].getsockname()[1]
                    swift = await asyncio.create_subprocess_exec(
                        ROOT / "target/ui/check", "--wire-check", cwd=ROOT,
                        env=dict(env, TEST_SOCKET=f"ws://{HOST}:{port}{self.path}",
                                 TEST_CONTROL=f"http://{HOST}:{gateway}{self.path}"))
                    try:
                        code = await asyncio.wait_for(swift.wait(), 180)
                    finally:
                        if swift.returncode is None:
                            swift.kill()
                            await swift.wait()
                if code or self.failure:
                    raise SystemExit(self.failure or f"Client assertions failed ({code})")
                if self.identity.denials != 1 or self.identity.exchanges < 3 or self.identity.codes:
                    raise SystemExit("Missing expected browser callback or token exchange")
                if os.environ.get("STENO_WIRE_LEGACY") != "1" and self.identity.lookups < 3:
                    raise SystemExit("Missing relay identity checks")
                print(f"Identity checks passed. {self.identity.exchanges} test logins, "
                      f"{self.identity.lookups} relay key fetches.")
                if self.blocked:
                    raise SystemExit("A delayed callback blocked other clients on " + ", ".join(self.blocked))
                if self.gates:
                    if not all(len(arrived) == 3 for _, arrived in self.gates.values()):
                        raise SystemExit("Incomplete three-client fan-out test")
                    print("Slow callback test passed for live status and encrypted phrases.")
                if self.throttled:
                    raise SystemExit("Gateway retry missing")
                if self.faults:
                    raise SystemExit(f"Unconsumed faults: {self.faults}")
                rows = []
                for page in table.get_paginator("scan").paginate(TableName=TABLE):
                    rows.extend(page["Items"])
                stored = json.dumps(rows)
                for marker in ["Fixture phrase", "Fixture replacement", "Loopback fixture",
                               "First proposal", "Second proposal", "Superseded edit"]:
                    if marker in stored:
                        raise SystemExit("Unexpected plaintext in database")
                if os.environ.get("STENO_WIRE_LEGACY") == "1":
                    if self.scoped:
                        raise SystemExit("Sent unsupported requests to previous relay")
                elif self.scoped == 0:
                    raise SystemExit("No scoped refresh observed")
                elif self.failures_left or self.retry_hints == 0:
                    raise SystemExit("Transient failure did not exercise the retry path")
                print(f"Loopback SDK calls verified. {self.pages} pages, {self.scoped} scoped requests, "
                      f"largest frame {self.largest} bytes.", self.counts)
                self.relay.stdin.close()
                await asyncio.wait_for(watch, 5)
                assert await self.relay.wait() == 0
            finally:
                if self.relay.returncode is None:
                    self.relay.kill()
                    await self.relay.wait()


if __name__ == "__main__":
    # Keep local endpoints isolated even on machines with existing AWS profiles.
    for key in list(os.environ):
        if key.startswith("AWS_"):
            del os.environ[key]
    os.environ.update(AWS_EC2_METADATA_DISABLED="true", AWS_CONFIG_FILE=os.devnull,
                      AWS_SHARED_CREDENTIALS_FILE=os.devnull, NO_PROXY=HOST, no_proxy=HOST)
    asyncio.run(Gateway().run(relay_binary()))
