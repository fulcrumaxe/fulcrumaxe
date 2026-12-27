"""Check Origin and Host on every request to the local listeners.

Origin: a request that carries one must come from the dashboard: an origin in
dashboard_origins, or the server's own (exact scheme, host and port). Without an
Origin it is a script or curl, unless Sec-Fetch-Site says a browser sent it for
another site with a method that changes something.

Host: a request that does not carry the valid key is taken only for this
machine's loopback names with the listening port, on every path. With the key,
any Host is taken.

A refusal names the origin or host and how to get in, and is logged once.
"""

from __future__ import annotations

import hmac
import json
from urllib.parse import parse_qs, urlsplit

LOOPBACK_BINDS = ("127.0.0.1", "localhost", "::1")
_LOOPBACK_NAMES = ("127.0.0.1", "localhost", "[::1]")
_READ_METHODS = ("GET", "HEAD", "OPTIONS")


def has_key(key: str | None, authorization: str | None, target: str) -> bool:
    """True when the request carries `key`, as a bearer token or as ?token=."""
    if not key:
        return False
    scheme, _, value = (authorization or "").partition(" ")
    offered = [value.strip()] if scheme.lower() == "bearer" else []
    offered += parse_qs(urlsplit(target).query).get("token", [])
    return any(hmac.compare_digest(token.encode(), key.encode()) for token in offered)


def _shown(value: str) -> str:
    """A request's own text, fit for an answer and a log line."""
    return "".join(c for c in value if c.isprintable())[:200]


def _refused(what: str, advice: str) -> str:
    from fx_engine import dashboard_origins  # noqa: PLC0415

    dashboard_origins.log_rejected_origin(what, dashboard_origins.compute_allowed_origins())
    return f"{what} not accepted: {advice}"


def refusal(method: str, host: str, origin: str | None, fetch_site: str | None,
            *, port: int, authorized: bool) -> str | None:
    """Why this request is refused, or None."""
    host = (host or "").lower()
    if not authorized and host not in {f"{name}:{port}" for name in _LOOPBACK_NAMES}:
        return _refused(f"host {_shown(host) or '(none)'}",
                        f"use 127.0.0.1, localhost or [::1] with port {port}, or send the server's key")
    if origin is None:
        if method.upper() not in _READ_METHODS and fetch_site in ("cross-site", "same-site"):
            return "cross-site request not accepted"
        return None
    own = {f"http://{host}"} | ({f"https://{host}"} if authorized else set())
    if origin in own:
        return None
    from fx_engine import dashboard_origins  # noqa: PLC0415

    if origin in dashboard_origins.compute_allowed_origins():
        return None
    advice = "open the dashboard on the port it was started on; a tunnel or port mapping must keep the same port"
    stale = dashboard_origins.port_files()
    # Only for a page on this machine: the answer then names folders.
    if stale and origin.rpartition(":")[0] in {f"http://{name}" for name in _LOOPBACK_NAMES}:
        advice += f". If no dashboard is running on another port, remove {', '.join(stale)}"
    return _refused(f"origin {_shown(origin)}", advice)


def guard(handler, *, authorized: bool) -> bool:
    """For a BaseHTTPRequestHandler, from parse_request: False once refused."""
    hosts = handler.headers.get_all("Host") or []
    origins = handler.headers.get_all("Origin") or []
    reason = refusal(handler.command, hosts[0] if len(hosts) == 1 else "",
                     ",".join(origins) if origins else None, handler.headers.get("Sec-Fetch-Site"),
                     port=handler.server.server_address[1], authorized=authorized)
    if reason is None:
        return True
    body = json.dumps({"error": reason}).encode()
    handler.close_connection = True
    handler.send_response(403)
    handler.send_header("Content-Type", "application/json")
    handler.send_header("Content-Length", str(len(body)))
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.wfile.write(body)
    return False


class OriginGate:
    """The same check for the ASGI app, HTTP and WebSocket, before anything else runs."""

    def __init__(self, app, key) -> None:
        self.app = app
        self.key = key  # called per request: the key is read from the environment

    async def __call__(self, scope, receive, send):
        if scope["type"] not in ("http", "websocket"):
            return await self.app(scope, receive, send)
        found: dict[str, list[str]] = {}
        for name, value in scope.get("headers") or []:
            found.setdefault(name.decode("latin-1").lower(), []).append(value.decode("latin-1"))
        host = found.get("host", [])
        server = scope.get("server") or ("", 0)
        target = f"{scope.get('path', '')}?{scope.get('query_string', b'').decode('latin-1')}"
        authorized = has_key(self.key(), (found.get("authorization") or [None])[0], target)
        reason = refusal(scope.get("method", "GET"), host[0] if len(host) == 1 else "",
                         ",".join(found["origin"]) if "origin" in found else None,
                         (found.get("sec-fetch-site") or [None])[0],
                         port=server[1] or 0, authorized=authorized)
        if reason is None:
            return await self.app(scope, receive, send)
        if scope["type"] == "websocket":
            return await send({"type": "websocket.close", "code": 4403})
        body = json.dumps({"error": reason}).encode()
        await send({"type": "http.response.start", "status": 403,
                    "headers": [(b"content-type", b"application/json"),
                                (b"content-length", str(len(body)).encode())]})
        await send({"type": "http.response.body", "body": body})
