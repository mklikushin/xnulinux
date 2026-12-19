#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-only
"""Local HTTP-to-GCS proxy for ccache 4.x HTTP remote storage.

Ubuntu 24.04 builds ccache without TLS support (http:// only). This proxy
listens on 127.0.0.1, forwards GET/HEAD/PUT/DELETE requests to Google Cloud
Storage's XML API over persistent per-thread HTTPS connections, and keeps the
OAuth2 bearer token out of ccache's environment and config logs.
"""

import argparse
import http.client
import http.server
import json
import os
import posixpath
import signal
import sys
import threading
import urllib.parse
from pathlib import Path


class TokenProvider:
    def __init__(self, token_file: Path | None) -> None:
        self._file = token_file
        self._lock = threading.Lock()
        self._mtime = -1.0
        self._token = ""

    def get(self) -> str:
        if self._file is None:
            return ""
        with self._lock:
            st = self._file.stat()
            if st.st_mtime != self._mtime:
                self._token = self._file.read_text(encoding="utf-8").strip()
                self._mtime = st.st_mtime
            return self._token


class GCSBackend:
    def __init__(self, endpoint: str, bucket: str, prefix: str, tokens: TokenProvider, timeout: float) -> None:
        parsed = urllib.parse.urlparse(endpoint)
        if parsed.scheme not in ("http", "https") or not parsed.hostname:
            raise ValueError(f"unsupported endpoint: {endpoint}")
        self.scheme = parsed.scheme
        self.host = parsed.hostname
        self.port = parsed.port or (443 if self.scheme == "https" else 80)
        self.base_path = parsed.path.rstrip("/")
        self.bucket = bucket.strip("/")
        self.prefix = prefix.strip("/")
        self.tokens = tokens
        self.timeout = timeout
        self._tls = threading.local()

    def _conn(self) -> http.client.HTTPConnection:
        conn = getattr(self._tls, "conn", None)
        if conn is None:
            if self.scheme == "https":
                conn = http.client.HTTPSConnection(self.host, self.port, timeout=self.timeout)
            else:
                conn = http.client.HTTPConnection(self.host, self.port, timeout=self.timeout)
            self._tls.conn = conn
        return conn

    def _reset_conn(self) -> None:
        conn = getattr(self._tls, "conn", None)
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass
            self._tls.conn = None

    def object_path(self, key: str) -> str:
        parts = [p for p in (self.base_path, self.bucket, self.prefix, key) if p]
        return "/" + "/".join(urllib.parse.quote(p, safe="/") for p in parts)

    def request(self, method: str, key: str, body: bytes | None = None) -> tuple[int, bytes]:
        path = self.object_path(key)
        headers: dict[str, str] = {"Connection": "keep-alive"}
        token = self.tokens.get()
        if token:
            headers["Authorization"] = f"Bearer {token}"
        if body is not None:
            headers["Content-Length"] = str(len(body))
            headers["Content-Type"] = "application/octet-stream"

        last_err: Exception | None = None
        for attempt in range(2):
            try:
                conn = self._conn()
                conn.request(method, path, body=body, headers=headers)
                resp = conn.getresponse()
                data = resp.read()
                return resp.status, data
            except (http.client.HTTPException, OSError) as exc:
                last_err = exc
                self._reset_conn()
                if attempt == 1:
                    raise
        raise RuntimeError(f"request failed: {last_err}")


def sanitize_key(raw_path: str) -> str | None:
    path = urllib.parse.urlsplit(raw_path).path
    if not path.startswith("/"):
        return None
    stripped = path.lstrip("/")
    if not stripped or "\x00" in stripped:
        return None
    segments = stripped.split("/")
    if any(seg in ("", ".", "..") for seg in segments):
        return None
    norm = posixpath.normpath(stripped)
    if norm.startswith("/") or norm.startswith("..") or norm == ".":
        return None
    return norm


def make_handler(backend: GCSBackend, read_only: bool, stats: dict[str, int], lock: threading.Lock):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, format: str, *args) -> None:
            return

        def _send(self, code: int, body: bytes = b"", content_type: str = "application/octet-stream") -> None:
            self.send_response(code)
            self.send_header("Content-Length", str(len(body)))
            if body:
                self.send_header("Content-Type", content_type)
            self.end_headers()
            if body and self.command != "HEAD":
                self.wfile.write(body)

        def do_GET(self) -> None:
            if self.path == "/_stats":
                with lock:
                    payload = json.dumps(stats, sort_keys=True).encode("utf-8")
                self._send(200, payload, "application/json")
                return
            key = sanitize_key(self.path)
            if key is None:
                self._send(400)
                return
            try:
                status, data = backend.request("GET", key)
            except Exception:
                with lock:
                    stats["errors"] += 1
                self._send(502)
                return
            with lock:
                if status == 200:
                    stats["hits"] += 1
                elif status == 404:
                    stats["misses"] += 1
                else:
                    stats["errors"] += 1
            if status == 200:
                self._send(200, data)
            elif status == 404:
                self._send(404)
            else:
                self._send(502)

        def do_HEAD(self) -> None:
            key = sanitize_key(self.path)
            if key is None:
                self._send(400)
                return
            try:
                status, _ = backend.request("HEAD", key)
            except Exception:
                with lock:
                    stats["errors"] += 1
                self._send(502)
                return
            self._send(200 if status == 200 else (404 if status == 404 else 502))

        def do_PUT(self) -> None:
            key = sanitize_key(self.path)
            if key is None:
                self._send(400)
                return
            length = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(length) if length > 0 else b""
            if read_only:
                self._send(403)
                return
            try:
                status, _ = backend.request("PUT", key, body=body)
            except Exception:
                with lock:
                    stats["errors"] += 1
                self._send(502)
                return
            with lock:
                if 200 <= status < 300:
                    stats["puts"] += 1
                else:
                    stats["errors"] += 1
            self._send(200 if 200 <= status < 300 else 502)

        def do_DELETE(self) -> None:
            key = sanitize_key(self.path)
            if key is None:
                self._send(400)
                return
            if read_only:
                self._send(403)
                return
            try:
                status, _ = backend.request("DELETE", key)
            except Exception:
                with lock:
                    stats["errors"] += 1
                self._send(502)
                return
            self._send(200 if status in (200, 204, 404) else 502)

    return Handler


def main() -> None:
    parser = argparse.ArgumentParser(description="Local HTTP-to-GCS proxy for ccache")
    parser.add_argument("--bucket", required=True)
    parser.add_argument("--prefix", default="")
    parser.add_argument("--endpoint", default="https://storage.googleapis.com")
    parser.add_argument("--token-file", type=Path, default=None)
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--port-file", type=Path, default=None)
    parser.add_argument("--read-only", action="store_true")
    parser.add_argument("--timeout", type=float, default=15.0)
    args = parser.parse_args()

    tokens = TokenProvider(args.token_file)
    backend = GCSBackend(args.endpoint, args.bucket, args.prefix, tokens, args.timeout)
    stats = {"hits": 0, "misses": 0, "puts": 0, "errors": 0}
    lock = threading.Lock()

    server = http.server.ThreadingHTTPServer(("127.0.0.1", args.port), make_handler(backend, args.read_only, stats, lock))
    server.daemon_threads = True
    actual_port = server.server_address[1]

    if args.port_file is not None:
        tmp = args.port_file.with_suffix(".tmp")
        tmp.write_text(f"{actual_port}\n", encoding="utf-8")
        os.replace(tmp, args.port_file)

    def stop(*_args) -> None:
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)

    try:
        server.serve_forever()
    finally:
        server.server_close()
        with lock:
            print(f"ccache-gcs-proxy stats: {json.dumps(stats, sort_keys=True)}", file=sys.stderr, flush=True)


if __name__ == "__main__":
    main()
