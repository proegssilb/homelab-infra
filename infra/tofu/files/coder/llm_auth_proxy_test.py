"""Tests for proxmox-vm/llm_auth_proxy.py (run from this directory:
python3 -m unittest llm_auth_proxy_test). Kept outside the template dir so it isn't pushed to Coder."""
import json
import os
import socket
import sys
import threading
import time
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "proxmox-vm"))
import llm_auth_proxy  # noqa: E402


class Fake:
    """An http.server on an ephemeral port; `handle(handler)` answers, every request is recorded."""

    def __init__(self, handle):
        self.requests = []
        fake = self

        class H(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a):
                pass

            def _any(self):
                n = int(self.headers.get("content-length") or 0)
                body = self.rfile.read(n) if n else b""
                fake.requests.append({"path": self.path, "headers": dict(self.headers), "body": body})
                handle(self, body)

            do_GET = do_POST = _any

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def reply(h, status, obj):
    data = json.dumps(obj).encode()
    h.send_response(status)
    h.send_header("content-type", "application/json")
    h.send_header("content-length", str(len(data)))
    h.end_headers()
    h.wfile.write(data)


def coder_with_tokens(*tokens):
    """A fake Coder handing out the given tokens in turn (the last one repeats)."""
    seq = list(tokens)

    def handle(h, _):
        reply(h, 200, {"access_token": seq.pop(0) if len(seq) > 1 else seq[0], "type": "authentik"})
    return Fake(handle)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class ProxyTest(unittest.TestCase):
    def start(self, coder_url, upstream_url):
        srv = llm_auth_proxy.make_server(coder_url=coder_url, agent_token="agent-tok", upstream=upstream_url,
                                         port=0, auth_id="authentik", ttl=60)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        self.addCleanup(srv.server_close)
        self.addCleanup(srv.shutdown)
        return f"http://127.0.0.1:{srv.server_address[1]}"

    def fake(self, f):
        self.addCleanup(f.close)
        return f

    def post(self, url, body=b'{"model":"m"}', headers=None, timeout=20):
        req = urllib.request.Request(url + "/llm/v1/chat/completions", data=body, method="POST",
                                     headers={"content-type": "application/json", **(headers or {})})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.status, r.read()
        except urllib.error.HTTPError as e:
            return e.code, e.read()

    def ok_upstream(self):
        return self.fake(Fake(lambda h, _: reply(h, 200, {"ok": True})))

    def test_injects_user_token_and_strips_client_key(self):
        coder = self.fake(coder_with_tokens("tok-1"))
        up = self.ok_upstream()
        proxy = self.start(coder.url, up.url)
        status, _ = self.post(proxy, headers={"Authorization": "Bearer workspace-junk", "x-api-key": "k"})
        self.assertEqual(status, 200)
        seen = {k.lower(): v for k, v in up.requests[0]["headers"].items()}
        self.assertEqual(seen["authorization"], "Bearer tok-1")
        self.assertNotIn("x-api-key", seen)
        self.assertEqual(up.requests[0]["path"], "/llm/v1/chat/completions")
        asked = coder.requests[0]
        self.assertEqual({k.lower(): v for k, v in asked["headers"].items()}["coder-session-token"], "agent-tok")
        self.assertIn("id=authentik", asked["path"])

    def test_token_cached_between_requests(self):
        coder = self.fake(coder_with_tokens("tok-1"))
        proxy = self.start(coder.url, self.ok_upstream().url)
        self.post(proxy)
        self.post(proxy)
        self.assertEqual(len(coder.requests), 1)

    def test_refetches_token_after_upstream_401(self):
        coder = self.fake(coder_with_tokens("tok-1", "tok-2"))

        def handle(h, _):
            if h.headers.get("authorization") == "Bearer tok-2":
                reply(h, 200, {"ok": True})
            else:
                reply(h, 401, {"error": "expired"})
        proxy = self.start(coder.url, self.fake(Fake(handle)).url)
        status, _ = self.post(proxy)
        self.assertEqual(status, 200)
        self.assertEqual(len(coder.requests), 2)

    def test_unlinked_user_gets_401_with_link_url(self):
        link = "https://dev.example/external-auth/authentik"
        coder = self.fake(Fake(lambda h, _: reply(h, 200, {"url": link, "type": "authentik"})))
        proxy = self.start(coder.url, self.ok_upstream().url)
        status, body = self.post(proxy)
        self.assertEqual(status, 401)
        self.assertIn(link, json.loads(body)["error"]["message"])

    def test_coder_unreachable_gives_503(self):
        proxy = self.start(f"http://127.0.0.1:{free_port()}", self.ok_upstream().url)
        t0 = time.monotonic()
        status, body = self.post(proxy)
        self.assertEqual(status, 503)
        self.assertIn("message", json.loads(body)["error"])
        self.assertLess(time.monotonic() - t0, 15)

    def test_streams_chunks_incrementally(self):
        coder = self.fake(coder_with_tokens("tok-1"))

        def handle(h, _):
            h.send_response(200)
            h.send_header("content-type", "text/event-stream")
            h.send_header("transfer-encoding", "chunked")
            h.end_headers()
            for i, chunk in enumerate([b"data: 1\n\n", b"data: 2\n\n"]):
                if i:
                    time.sleep(1)
                h.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                h.wfile.flush()
            h.wfile.write(b"0\r\n\r\n")
        proxy = self.start(coder.url, self.fake(Fake(handle)).url)
        req = urllib.request.Request(proxy + "/llm/v1/chat/completions", data=b"{}", method="POST")
        t0 = time.monotonic()
        with urllib.request.urlopen(req, timeout=10) as r:
            first = r.read1(64)
            elapsed = time.monotonic() - t0
            rest = r.read()
        self.assertEqual(first, b"data: 1\n\n")
        self.assertLess(elapsed, 0.5)
        self.assertEqual(rest, b"data: 2\n\n")

    def test_upstream_timeout_gives_504(self):
        coder = self.fake(coder_with_tokens("tok-1"))

        def slow(h, _):
            time.sleep(2)
            reply(h, 200, {"ok": True})
        proxy = self.start(coder.url, self.fake(Fake(slow)).url)
        old = llm_auth_proxy.UPSTREAM_TIMEOUT
        llm_auth_proxy.UPSTREAM_TIMEOUT = 0.5
        self.addCleanup(setattr, llm_auth_proxy, "UPSTREAM_TIMEOUT", old)
        status, body = self.post(proxy)
        self.assertEqual(status, 504)
        self.assertIn("timed out", json.loads(body)["error"]["message"])

    def test_body_passed_through_intact(self):
        coder = self.fake(coder_with_tokens("tok-1"))
        up = self.ok_upstream()
        proxy = self.start(coder.url, up.url)
        body = json.dumps({"messages": [{"content": "x" * (3 * 1024 * 1024)}]}).encode()
        status, _ = self.post(proxy, body=body)
        self.assertEqual(status, 200)
        self.assertEqual(up.requests[0]["body"], body)


class FetchTokenTest(unittest.TestCase):
    def test_raises_needs_link(self):
        f = Fake(lambda h, _: reply(h, 200, {"url": "https://x/link"}))
        self.addCleanup(f.close)
        with self.assertRaises(llm_auth_proxy.NeedsLink) as cm:
            llm_auth_proxy.fetch_token(f.url, "agent-tok", "authentik")
        self.assertEqual(cm.exception.url, "https://x/link")

    def test_raises_coder_unavailable_on_5xx(self):
        f = Fake(lambda h, _: reply(h, 502, {"message": "bad gateway"}))
        self.addCleanup(f.close)
        with self.assertRaises(llm_auth_proxy.CoderUnavailable):
            llm_auth_proxy.fetch_token(f.url, "agent-tok", "authentik")


if __name__ == "__main__":
    unittest.main()
