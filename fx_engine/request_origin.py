"""Check Origin and Host on every request to the local listeners.

Origin: a request that carries one must come from the dashboard: an origin in
dashboard_origins, or the server's own (exact scheme, host and port). Without an
Origin it is a script or curl, unless Sec-Fetch-Site says a browser sent it for
another site with a method that changes something.

Host: without a key, only this machine's loopback names with the listening port.
With a key, the key decides and any Host is taken, except on /api/config, which
hands out the dashboard's token without asking for the key.
"""

from __future__ import annotations

import json

LOOPBACK_BINDS = ("127.0.0.1", "localhost", "::1")
_LOOPBACK_NAMES = ("127.0.0.1", "localhost", "[::1]")
_READ_METHODS = ("GET", "HEAD", "OPTIONS")


def refusal(method: str, host: str, origin: str | None, fetch_site: str | None,
            *, path: str, port: int, keyed: bool) -> str | None:
    """Why this request is refused, or None."""
    host = (host or "").lower()
    keyed = keyed and not path.split("?")[0].rstrip("/").endswith("/api/config")
    if not keyed and host not in {f"{name}:{port}" for name in _LOOPBACK_NAMES}:
        return "host not accepted without a key: use 127.0.0.1, localhost or [::1] and the port"
    if origin is None:
        if method.upper() not in _READ_METHODS and fetch_site in ("cross-site", "same-site"):
            return "cross-site request refused"
        return None
    own = {f"http://{host}"} | ({f"https://{host}"} if keyed else set())
    if origin in own:
        return None
    from fx_engine.dashboard_origins import compute_allowed_origins  # noqa: PLC0415

    return None if origin in compute_allowed_origins() else "origin not accepted"


def guard(handler, *, keyed: bool) -> bool:
    """For a BaseHTTPRequestHandler, from parse_request: False once refused."""
    hosts = handler.headers.get_all("Host") or []
    origins = handler.headers.get_all("Origin") or []
    reason = refusal(handler.command, hosts[0] if len(hosts) == 1 else "",
                     ",".join(origins) if origins else None, handler.headers.get("Sec-Fetch-Site"),
                     path=handler.path, port=handler.server.server_address[1], keyed=keyed)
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

    def __init__(self, app, keyed) -> None:
        self.app = app
        self.keyed = keyed  # called per request: the key is read from the environment

    async def __call__(self, scope, receive, send):
        if scope["type"] not in ("http", "websocket"):
            return await self.app(scope, receive, send)
        found: dict[str, list[str]] = {}
        for name, value in scope.get("headers") or []:
            found.setdefault(name.decode("latin-1").lower(), []).append(value.decode("latin-1"))
        host = found.get("host", [])
        server = scope.get("server") or ("", 0)
        reason = refusal(scope.get("method", "GET"), host[0] if len(host) == 1 else "",
                         ",".join(found["origin"]) if "origin" in found else None,
                         (found.get("sec-fetch-site") or [None])[0],
                         path=scope.get("path", ""), port=server[1] or 0, keyed=self.keyed())
        if reason is None:
            return await self.app(scope, receive, send)
        if scope["type"] == "websocket":
            return await send({"type": "websocket.close", "code": 4403})
        body = json.dumps({"error": reason}).encode()
        await send({"type": "http.response.start", "status": 403,
                    "headers": [(b"content-type", b"application/json"),
                                (b"content-length", str(len(body)).encode())]})
        await send({"type": "http.response.body", "body": body})
