#!/usr/bin/env python3
"""tests/relay-boundaries.py -- a connection survives text that is not Unicode.

JSON can write a lone surrogate (\\ud800), which is no character. The relay hashed,
stored and echoed such text, and each of those raises, so one message ended the
connection. Now a message that is not Unicode gets a NOTICE.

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
    """A websocket: incoming text, sent text recorded as UTF-8 would carry it."""

    def __init__(self, incoming=()):
        self.incoming = list(incoming)
        self.sent = []

    def __aiter__(self):
        return self

    async def __anext__(self):
        await asyncio.sleep(0.05)          # let replies go out, as time would
        if not self.incoming:
            raise StopAsyncIteration
        return self.incoming.pop(0)

    async def send(self, text):
        text.encode()                       # a str goes out as UTF-8: a surrogate raises here
        self.sent.append(json.loads(text))

    async def close(self, code=1000, reason=""):
        pass


def make_relay(work):
    conf = work / "config.toml"
    conf.write_text('[authorization]\npubkey_whitelist = ["%s", "%s"]\n' % (A, B))
    return gr.Relay(gr.Config(str(conf)), gr.Store(str(work / "relay.sqlite3")))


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


async def main():
    for case in (surrogate,):
        with tempfile.TemporaryDirectory() as d:
            await case(Path(d))


asyncio.run(main())
if fails:
    print(f"\n{fails} case(s) FAILED")
    sys.exit(1)
print("\nall relay-boundaries cases passed")
