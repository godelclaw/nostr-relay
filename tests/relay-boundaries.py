#!/usr/bin/env python3
"""tests/relay-boundaries.py -- a connection survives text that is not Unicode, and none waits on another.

JSON can write a lone surrogate (\\ud800), which is no character. The relay hashed,
stored and echoed such text, and each of those raises, so one message ended the
connection. And broadcast sent to each subscriber in turn, so a reader that stopped
reading held up every other reader and the publisher. Now a message that is not
Unicode gets a NOTICE, and each connection has its own queue and writer: broadcast
never waits, a connection that cannot keep up is closed, a reply waits for its own
reader only, and a writer that ends lets go of what waits on it.

The relay runs in-process on fake websockets, which send text as UTF-8 the way a
real one does. Signatures are not under test: without coincurve installed, a stand-in
that refuses to verify anything takes its place.

Run: python3 tests/relay-boundaries.py   (needs websockets; exits non-zero if any case fails)
"""
import asyncio
import importlib.util
import json
import sys
import tempfile
import types
from pathlib import Path

try:
    import coincurve  # noqa: F401
except ImportError:
    stub = types.ModuleType("coincurve")

    class PublicKeyXOnly:  # noqa: D101
        def __init__(self, *_):
            raise RuntimeError("signatures are not under test")

    stub.PublicKeyXOnly = PublicKeyXOnly
    sys.modules["coincurve"] = stub

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("gated_relay", HERE.parent / "relay" / "gated_relay.py")
gr = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gr)

A, B = "a" * 64, "b" * 64
fails = 0


def check(ok, label):
    global fails
    print(("ok: " if ok else "FAIL: ") + label)
    fails += 0 if ok else 1


class FakeWs:
    """A websocket: incoming text, sent text recorded as UTF-8 would carry it. A
    stalled one never finishes a send until `drop`, which ends the connection."""

    def __init__(self, incoming=(), stall=False, held=False, broken=False):
        self.incoming = list(incoming)
        self.sent = []
        self.closed = None
        self.stall = stall
        self.broken = broken
        self.dropped = asyncio.Event()
        self.gate = asyncio.Event()         # a held one sends nothing until released
        if not held:
            self.gate.set()

    def __aiter__(self):
        return self

    async def __anext__(self):
        await asyncio.sleep(0.05)          # let the writer catch up, as time would
        if not self.incoming:
            raise StopAsyncIteration
        return self.incoming.pop(0)

    async def send(self, text):
        if self.broken:
            raise RuntimeError("a fault in the writer")
        if self.stall:
            await self.dropped.wait()
            raise gr.ConnectionClosed(None, None)
        await self.gate.wait()
        text.encode()                       # a str goes out as UTF-8: a surrogate raises here
        self.sent.append(json.loads(text))

    def drop(self):
        self.dropped.set()

    def release(self):
        self.gate.set()

    async def close(self, code=1000, reason=""):
        self.closed = (code, reason)


def make_relay(work):
    conf = work / "config.toml"
    conf.write_text('[authorization]\npubkey_whitelist = ["%s", "%s"]\n' % (A, B))
    return gr.Relay(gr.Config(str(conf)), gr.Store(str(work / "relay.sqlite3")))


class InOrder(dict):
    """The relay's set of connections, iterated in the order they came."""

    def add(self, c):
        self[c] = None

    def discard(self, c):
        self.pop(c, None)


def subscriber(relay, ws, key):
    c = gr.Client(ws)
    c.pubkey = key
    c.subs["s"] = [{"kinds": [1]}]
    relay.clients.add(c)
    return c


def writer(c):
    return asyncio.ensure_future(c.drain()) if hasattr(c, "drain") else None


def event(i, author, to):
    return {"id": "%064x" % i, "pubkey": author, "kind": 1, "created_at": i,
            "tags": [["p", to]], "content": "x", "sig": "f" * 128}


MSG = len(json.dumps(["EVENT", "q", event(100, B, A)]))   # the length of one message of an answer


async def surrogate(work):
    relay = make_relay(work)
    ws = FakeWs(['["REQ", "s\\ud800", {"kinds": [1]}]', '["REQ", "s2", {"kinds": [1]}]'])
    try:
        await asyncio.wait_for(relay.handler(ws), 5)
        ended = None
    except Exception as e:                  # noqa: BLE001
        ended = type(e).__name__
    check(ended is None, f"a message with a lone surrogate does not end the connection ({ended or 'it went on'})")
    verbs = [m[0] for m in ws.sent]
    check("NOTICE" in verbs, "the sender is told the text is not Unicode")
    check(["CLOSED", "s2"] in [m[:2] for m in ws.sent], "and its next message is answered")


async def stalled(work):
    relay = make_relay(work)
    relay.clients = InOrder()               # the reader that stopped comes first
    slow, fast = subscriber(relay, FakeWs(stall=True), A), subscriber(relay, FakeWs(), B)
    writers = [writer(c) for c in (slow, fast)]
    ev = event(1, A, B)
    try:
        await asyncio.wait_for(relay.broadcast(ev), 1)
        returned = True
    except asyncio.TimeoutError:
        returned = False
    await asyncio.sleep(0.1)
    check(returned, "a broadcast returns while one reader has stopped reading")
    check(["EVENT", "s", ev] in fast.ws.sent, "and the reader that reads gets the event")
    for w in writers:
        if w:
            w.cancel()


async def overflow(work):
    gr.OUTBOX = 3 * MSG
    relay = make_relay(work)
    slow = subscriber(relay, FakeWs(stall=True), A)
    w = writer(slow)
    await asyncio.sleep(0)
    for i in range(6):
        try:
            await asyncio.wait_for(relay.broadcast(event(i, B, A)), 1)
        except asyncio.TimeoutError:
            break
    await asyncio.sleep(0.1)
    check(slow.ws.closed is not None and slow.ws.closed[0] == 1008,
          f"a reader that cannot keep up is closed, not waited for ({slow.ws.closed})")
    if w:
        w.cancel()


async def large_answer(work):
    gr.OUTBOX, gr.REPLY_ROOM = 4 * MSG, 2 * MSG
    relay = make_relay(work)
    c = subscriber(relay, FakeWs(held=True), A)
    w = writer(c)

    async def answer():                     # a large answer to this reader's own request
        for i in range(10):
            await c.send(["EVENT", "q", event(100 + i, B, A)])

    task = asyncio.ensure_future(answer())
    await asyncio.sleep(0.05)               # the answer has filled what it may of the queue
    try:                                    # and mail arrives
        await asyncio.wait_for(relay.broadcast(event(1, B, A)), 1)
    except asyncio.TimeoutError:
        pass
    c.ws.release()                          # before the reader reads on
    try:
        await asyncio.wait_for(task, 2)
    except asyncio.TimeoutError:
        pass
    await asyncio.sleep(0.1)
    check(c.ws.closed is None, f"a reader taking a large answer at its own pace is not closed ({c.ws.closed})")
    check(sum(m[0] == "EVENT" for m in c.ws.sent) == 11, "and it gets the answer and the new mail")
    if w:
        w.cancel()


async def dropped(work):
    gr.OUTBOX, gr.REPLY_ROOM = 2 * MSG, 2 * MSG   # an answer longer than the queue
    relay = make_relay(work)
    c = subscriber(relay, FakeWs(stall=True), A)
    w = writer(c)

    async def answer():
        for i in range(10):
            await c.send(["EVENT", "q", event(100 + i, B, A)])

    task = asyncio.ensure_future(answer())
    await asyncio.sleep(0.05)               # the answer now waits for room
    c.ws.drop()                             # and the reader goes away
    try:
        await asyncio.wait_for(task, 1)
        done = True
    except asyncio.TimeoutError:
        done = False
    check(done, "a reply waiting for room is let go when its reader goes away")
    if w:
        w.cancel()


async def broken(work):
    relay = make_relay(work)
    c = subscriber(relay, FakeWs(broken=True), A)
    w = writer(c)
    gr.log.disabled = True                  # the traceback is expected
    try:
        await c.send(["NOTICE", "hello"])
        raised = False
    except RuntimeError:
        raised = True                       # sent in the handler, the fault ends the handler
    await asyncio.sleep(0.1)
    gr.log.disabled = False
    check(raised or (c.ws.closed is not None and c.ws.closed[0] == 1011),
          f"a writer that fails closes its connection ({c.ws.closed})")
    if w:
        w.cancel()


async def main():
    defaults = {k: getattr(gr, k) for k in ("OUTBOX", "REPLY_ROOM") if hasattr(gr, k)}
    for case in (surrogate, stalled, overflow, large_answer, dropped, broken):
        with tempfile.TemporaryDirectory() as d:
            await case(Path(d))
        for k, v in defaults.items():
            setattr(gr, k, v)


asyncio.run(main())
if fails:
    print(f"\n{fails} case(s) FAILED")
    sys.exit(1)
print("\nall relay-boundaries cases passed")
