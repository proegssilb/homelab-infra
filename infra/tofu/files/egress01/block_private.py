"""mitmproxy addon: refuse every destination that isn't a public address.

The egress proxy exists so workspaces (AI agents) can reach the internet. It
sits on egress01, which itself may reach a few lab services (Loki for its own
logs, proxy01, the apt cache), so without this a workspace could CONNECT
through it to any of them, e.g. Loki's query API.

Each request is checked before mitmproxy picks a server connection for it
(http_connect for CONNECT tunnels, requestheaders for plain HTTP): the host is
resolved here, every address must be globally routable (no RFC 1918,
loopback, link-local, CGNAT/Tailscale, ...), and the request's target is then
set to the vetted address so a second DNS answer can't swap in a private one
(DNS rebinding). The Host header, and a tunnel's SNI, stay as the client sent
them.

The vetted address is pinned per client connection and host, so every request
to a host on one client connection carries the same target. mitmproxy reuses a
server connection only for a request whose (host, port) equals that
connection's address, and allows 5 open server connections per address per
client connection: rewriting the address at server_connect instead (as this
addon once did) made each plain-HTTP request open a new one, and the 6th on a
keep-alive connection waited forever (apt: 5 packages per 30 s timeout).

server_connect is the backstop: a server connection whose address isn't a
public IP literal (one these hooks didn't vet) is refused.

Pushed by Tofu (tofu/egress01.tf).
"""

import asyncio
import ipaddress
import logging
import socket

from mitmproxy import connection, http
from mitmproxy.proxy import server_hooks


def _public(addr: str) -> bool:
    ip = ipaddress.ip_address(addr)
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped:
        ip = ip.ipv4_mapped
    return ip.is_global


def _ip_literal(host: str) -> bool:
    try:
        ipaddress.ip_address(host)
    except ValueError:
        return False
    return True


def _peer(client: connection.Client) -> str:
    return client.peername[0] if client.peername else "?"


class BlockPrivate:
    def __init__(self) -> None:
        # client connection id -> {(host, port): vetted address}
        self.pins: dict[str, dict[tuple[str, int], str]] = {}

    async def _vet(self, flow: http.HTTPFlow) -> None:
        if flow.response or flow.error:  # already refused (allowlist.py, enforce mode)
            return
        host, port = flow.request.host, flow.request.port
        pins = self.pins.setdefault(flow.client_conn.id, {})
        addr = pins.get((host, port))
        if addr is None:
            try:
                infos = await asyncio.get_running_loop().getaddrinfo(host, port, type=socket.SOCK_STREAM)
            except OSError as e:
                flow.response = http.Response.make(
                    502, f"egress refused: cannot resolve {host}: {e}\n", {"Content-Type": "text/plain"}
                )
                return
            addrs = list(dict.fromkeys(info[4][0] for info in infos))
            private = [a for a in addrs if not _public(a)]
            if not addrs or private:
                flow.response = http.Response.make(
                    403,
                    f"egress refused: {host} is not a public address ({', '.join(private or addrs)})\n",
                    {"Content-Type": "text/plain"},
                )
                logging.warning(
                    "egress refused: client %s -> %s:%s resolves to %s",
                    _peer(flow.client_conn),
                    host,
                    port,
                    ", ".join(private or addrs),
                )
                return
            addr = pins[(host, port)] = addrs[0]
            # mitmproxy logs only the IP from here on, so log the name: the
            # logging phase is about learning which hosts agents need.
            logging.info("egress allowed: client %s -> %s:%s (%s)", _peer(flow.client_conn), host, port, addr)
        # data.host, not .host: the setter would rewrite the Host header too.
        flow.request.data.host = addr

    async def http_connect(self, flow: http.HTTPFlow) -> None:
        await self._vet(flow)

    async def requestheaders(self, flow: http.HTTPFlow) -> None:
        await self._vet(flow)

    def server_connect(self, data: server_hooks.ServerConnectionHookData) -> None:
        if data.server.error:
            return
        host, port = data.server.address
        if not (_ip_literal(host) and _public(host)):
            data.server.error = f"egress refused: {host} was not vetted"
            logging.warning("egress refused: client %s -> %s:%s was not vetted", _peer(data.client), host, port)

    def client_disconnected(self, client: connection.Client) -> None:
        self.pins.pop(client.id, None)


addons = [BlockPrivate()]
