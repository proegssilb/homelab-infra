"""llm-auth-proxy: the workspace's way to the lab models (mcp.<domain>/llm) as its *user*.

Listens on 127.0.0.1 only. Every request is forwarded unchanged to UPSTREAM, except that the
client's Authorization / x-api-key are dropped and replaced by the workspace owner's Authentik
token, which Coder holds as external auth (id EXTERNAL_AUTH_ID) and refreshes itself; this asks
Coder's agent API for it, caches it for TOKEN_TTL_SECONDS and re-asks after an upstream 401.
Kilo Code and code-server point here, so no token sits in their config.

Env: CODER_URL, CODER_AGENT_TOKEN, UPSTREAM (origin, e.g. https://mcp.<domain>),
LISTEN_PORT (4141), EXTERNAL_AUTH_ID (authentik), TOKEN_TTL_SECONDS (60). Python stdlib only.
Tests: ../llm_auth_proxy_test.py (not pushed to Coder).

Known limits, left as is because Kilo Code and code-server Chat never hit them (review of
2026-12-06). Look here first if another harness misbehaves through this proxy:
- Request bodies are read by Content-Length only: a chunked request body (Transfer-Encoding)
  reaches the gateway empty, and its unread bytes then break the keep-alive connection.
- A response without Content-Length always gets chunked framing, even for HEAD, 204 and 304,
  which have no body: a client reusing the connection after one of those can misread it.
- Any path is forwarded to UPSTREAM with the user's token, not only /llm/. Harmless while no
  other route on that host accepts coder-llm tokens (/mcp wants a different audience).
- Any local caller gets the user's model access. That's only the owner, unless port 4141 is
  shared through Coder's port sharing.
- The 401-retry test checks the status, not that the resent body arrived intact.
"""
import http.client
import json
import os
import ssl
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Not forwarded either way: hop-by-hop, and what this proxy sets itself.
HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailer",
       "transfer-encoding", "upgrade", "host", "content-length"}
DROP_FROM_CLIENT = HOP | {"authorization", "x-api-key"}
# Seconds per read, as long as Kilo's timeout and proxy01's proxy_read_timeout: a long prompt's
# prefill can take many minutes before the first token.
UPSTREAM_TIMEOUT = 3600


class NeedsLink(Exception):
    def __init__(self, url: str):
        super().__init__(url)
        self.url = url


class CoderUnavailable(Exception):
    pass


def fetch_token(coder_url: str, agent_token: str, auth_id: str, timeout: float = 10) -> str:
    """The user's current access token for external auth `auth_id`, from Coder's agent API."""
    q = urllib.parse.urlencode({"id": auth_id})
    req = urllib.request.Request(f"{coder_url.rstrip('/')}/api/v2/workspaceagents/me/external-auth?{q}",
                                 headers={"Coder-Session-Token": agent_token})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            data = json.load(r)
    except urllib.error.HTTPError as e:
        raise CoderUnavailable(f"Coder answered {e.code} for external auth {auth_id!r}") from e
    except (OSError, ValueError) as e:
        raise CoderUnavailable(f"Coder unreachable: {e}") from e
    if data.get("access_token"):
        return data["access_token"]
    if data.get("url"):
        raise NeedsLink(data["url"])
    raise CoderUnavailable(f"Coder returned no token and no link URL for {auth_id!r}")


class TokenCache:
    def __init__(self, fetch, ttl: float):
        self._fetch, self._ttl = fetch, ttl
        self._lock = threading.Lock()
        self._token, self._expires = None, 0.0

    def get(self) -> str:
        with self._lock:
            if self._token is None or time.monotonic() >= self._expires:
                self._token = self._fetch()
                self._expires = time.monotonic() + self._ttl
            return self._token

    def invalidate(self) -> None:
        with self._lock:
            self._token = None


def make_server(coder_url: str, agent_token: str, upstream: str, port: int = 4141,
                auth_id: str = "authentik", ttl: float = 60) -> ThreadingHTTPServer:
    cache = TokenCache(lambda: fetch_token(coder_url, agent_token, auth_id), ttl)
    up = urllib.parse.urlsplit(upstream)
    tls = ssl.create_default_context() if up.scheme == "https" else None

    def connect():
        if tls:
            return http.client.HTTPSConnection(up.hostname, up.port, timeout=UPSTREAM_TIMEOUT, context=tls)
        return http.client.HTTPConnection(up.hostname, up.port, timeout=UPSTREAM_TIMEOUT)

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt, *args):
            sys.stderr.write("llm-auth-proxy: " + (fmt % args) + "\n")

        def error(self, status: int, message: str):
            data = json.dumps({"error": {"message": message, "type": "llm_auth_proxy"}}).encode()
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def forward(self, token: str, body: bytes):
            headers = {k: v for k, v in self.headers.items() if k.lower() not in DROP_FROM_CLIENT}
            headers["Authorization"] = f"Bearer {token}"
            headers["Host"] = up.netloc
            if body or self.command in ("POST", "PUT", "PATCH"):
                headers["Content-Length"] = str(len(body))
            conn = connect()
            conn.request(self.command, self.path, body=body or None, headers=headers)
            return conn, conn.getresponse()

        def relay(self, conn, resp):
            try:
                self.send_response(resp.status, resp.reason)
                for k, v in resp.getheaders():
                    if k.lower() not in HOP:
                        self.send_header(k, v)
                length = resp.getheader("content-length")
                if length is not None:
                    self.send_header("Content-Length", length)
                    self.end_headers()
                    while chunk := resp.read1(65536):
                        self.wfile.write(chunk)
                else:
                    # Unknown length (SSE): pass each piece on as it arrives.
                    self.send_header("Transfer-Encoding", "chunked")
                    self.end_headers()
                    while chunk := resp.read1(65536):
                        self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                        self.wfile.flush()
                    self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
            finally:
                conn.close()

        def proxy(self):
            n = int(self.headers.get("content-length") or 0)
            body = self.rfile.read(n) if n else b""
            try:
                conn, resp = self.forward(cache.get(), body)
                if resp.status == 401:
                    # The cached token expired between fetches: get a fresh one, try once more.
                    resp.read()
                    conn.close()
                    cache.invalidate()
                    conn, resp = self.forward(cache.get(), body)
            except NeedsLink as e:
                return self.error(401, f"Link Authentik in Coder first: {e.url}")
            except CoderUnavailable as e:
                return self.error(503, f"llm-auth-proxy: {e}")
            except TimeoutError:
                return self.error(504, f"llm-auth-proxy: upstream {upstream} timed out after {UPSTREAM_TIMEOUT}s")
            except OSError as e:
                return self.error(502, f"llm-auth-proxy: upstream {upstream} unreachable: {e}")
            self.relay(conn, resp)

        do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = do_OPTIONS = proxy

    return ThreadingHTTPServer(("127.0.0.1", port), Handler)


def main():
    env = os.environ
    srv = make_server(coder_url=env["CODER_URL"], agent_token=env["CODER_AGENT_TOKEN"],
                      upstream=env["UPSTREAM"], port=int(env.get("LISTEN_PORT", "4141")),
                      auth_id=env.get("EXTERNAL_AUTH_ID", "authentik"),
                      ttl=float(env.get("TOKEN_TTL_SECONDS", "60")))
    srv.daemon_threads = True
    srv.serve_forever()


if __name__ == "__main__":
    main()
