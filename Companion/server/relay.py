#!/usr/bin/env python3
"""Relay between the Aidoku app and aidokuctl.

The app uploads a snapshot of its library and pulls queued operations; aidokuctl reads the
snapshot and queues operations. Standard library only, meant to listen on loopback behind a
TLS reverse proxy.

Environment:
    AIDOKU_RELAY_TOKEN  shared bearer token, at least 32 characters (required)
    AIDOKU_RELAY_DB     SQLite path (default: relay.db)
    AIDOKU_RELAY_HOST   listen address (default: 127.0.0.1)
    AIDOKU_RELAY_PORT   listen port (default: 8787)
"""

import gzip
import hmac
import json
import os
import re
import sqlite3
import sys
import threading
import time
import uuid
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_BODY = 16 * 1024 * 1024
MAX_PENDING = 200
KEEP_FINISHED = 200
OPERATION_TYPES = {"add", "remove"}
RESULT_STATUSES = {"done", "failed"}


class RelayError(Exception):
    def __init__(self, status, message):
        super().__init__(message)
        self.status = status


class Store:
    """SQLite-backed snapshot and operation queue. One connection guarded by a lock."""

    def __init__(self, path):
        self._lock = threading.Lock()
        self._db = sqlite3.connect(path, check_same_thread=False)
        self._db.row_factory = sqlite3.Row
        with self._lock, self._db:
            self._db.executescript(
                """
                CREATE TABLE IF NOT EXISTS snapshot (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    body TEXT NOT NULL,
                    received_at REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS operation (
                    seq INTEGER PRIMARY KEY AUTOINCREMENT,
                    id TEXT NOT NULL UNIQUE,
                    type TEXT NOT NULL,
                    source_key TEXT NOT NULL,
                    manga_key TEXT NOT NULL,
                    title TEXT NOT NULL,
                    categories TEXT NOT NULL,
                    status TEXT NOT NULL,
                    message TEXT,
                    created_at REAL NOT NULL,
                    finished_at REAL
                );
                """
            )

    def close(self):
        self._db.close()

    def put_snapshot(self, snapshot):
        with self._lock, self._db:
            self._db.execute(
                "INSERT INTO snapshot VALUES (1, ?, ?) ON CONFLICT(id) DO UPDATE "
                "SET body = excluded.body, received_at = excluded.received_at",
                (json.dumps(snapshot, ensure_ascii=False), time.time()),
            )

    def get_snapshot(self):
        with self._lock:
            row = self._db.execute("SELECT body, received_at FROM snapshot").fetchone()
        if row is None:
            raise RelayError(404, "no snapshot uploaded yet")
        return {"receivedAt": row["received_at"], "snapshot": json.loads(row["body"])}

    def add_operation(self, kind, source_key, manga_key, title, categories):
        with self._lock, self._db:
            duplicate = self._db.execute(
                "SELECT * FROM operation WHERE status = 'pending' AND type = ? "
                "AND source_key = ? AND manga_key = ?",
                (kind, source_key, manga_key),
            ).fetchone()
            if duplicate:
                return self._to_dict(duplicate), False
            pending = self._db.execute(
                "SELECT COUNT(*) FROM operation WHERE status = 'pending'"
            ).fetchone()[0]
            if pending >= MAX_PENDING:
                raise RelayError(409, "too many pending operations")
            operation_id = uuid.uuid4().hex
            self._db.execute(
                "INSERT INTO operation (id, type, source_key, manga_key, title, categories, status, created_at) "
                "VALUES (?, ?, ?, ?, ?, ?, 'pending', ?)",
                (operation_id, kind, source_key, manga_key, title, json.dumps(categories, ensure_ascii=False), time.time()),
            )
            return self._to_dict(self._row(operation_id)), True

    def list_operations(self, status=None):
        query, args = "SELECT * FROM operation", ()
        if status:
            query, args = query + " WHERE status = ?", (status,)
        with self._lock:
            return [self._to_dict(row) for row in self._db.execute(query + " ORDER BY seq", args)]

    def finish_operation(self, operation_id, status, message=None):
        with self._lock, self._db:
            row = self._row(operation_id)
            if row is None:
                raise RelayError(404, "unknown operation")
            if row["status"] == status:
                return self._to_dict(row)  # a retried report must be harmless
            if row["status"] != "pending":
                raise RelayError(409, f"operation is already {row['status']}")
            self._db.execute(
                "UPDATE operation SET status = ?, message = ?, finished_at = ? WHERE id = ?",
                (status, message, time.time(), operation_id),
            )
            self._db.execute(
                "DELETE FROM operation WHERE status != 'pending' AND seq NOT IN "
                "(SELECT seq FROM operation WHERE status != 'pending' ORDER BY seq DESC LIMIT ?)",
                (KEEP_FINISHED,),
            )
            return self._to_dict(self._row(operation_id) or row)

    def _row(self, operation_id):
        return self._db.execute("SELECT * FROM operation WHERE id = ?", (operation_id,)).fetchone()

    @staticmethod
    def _to_dict(row):
        return {
            "id": row["id"],
            "type": row["type"],
            "sourceKey": row["source_key"],
            "mangaKey": row["manga_key"],
            "title": row["title"],
            "categories": json.loads(row["categories"]),
            "status": row["status"],
            "message": row["message"],
            "createdAt": row["created_at"],
            "finishedAt": row["finished_at"],
        }


def required_string(body, key, limit=2000):
    value = body.get(key)
    if not isinstance(value, str) or not value or len(value) > limit:
        raise RelayError(400, f"{key} must be a non-empty string")
    return value


class Handler(BaseHTTPRequestHandler):
    server_version = "aidoku-relay"
    sys_version = ""
    protocol_version = "HTTP/1.1"
    timeout = 60

    def do_GET(self):
        self._dispatch("GET")

    def do_PUT(self):
        self._dispatch("PUT")

    def do_POST(self):
        self._dispatch("POST")

    def do_DELETE(self):
        self._dispatch("DELETE")

    def _dispatch(self, method):
        try:
            # authenticate before reading the body, so strangers cannot make us buffer it
            if not self._authorized():
                raise RelayError(401, "invalid token")
            body = self._read_body() if method in ("PUT", "POST") else None
            status, payload = self._route(method, body)
        except RelayError as error:
            self.close_connection = True  # the body may be unread
            status, payload = error.status, {"error": str(error)}
        except Exception as error:  # noqa: BLE001 - keep serving, but leave a trace
            self.close_connection = True
            print(f"{type(error).__name__}: {error}", file=sys.stderr, flush=True)
            status, payload = 500, {"error": "internal error"}
        self._send(status, payload)

    def _authorized(self):
        expected = f"Bearer {self.server.token}".encode()
        return hmac.compare_digest(self.headers.get("Authorization", "").encode(), expected)

    def _read_body(self):
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            raise RelayError(411, "Content-Length required") from None
        if not 0 <= length <= MAX_BODY:
            raise RelayError(413, "body too large")
        data = self.rfile.read(length)
        if self.headers.get("Content-Encoding") == "gzip":
            try:
                # bounded, so a small body cannot expand without limit
                data = zlib.decompressobj(wbits=31).decompress(data, MAX_BODY + 1)
            except zlib.error:
                raise RelayError(400, "invalid gzip body") from None
            if len(data) > MAX_BODY:
                raise RelayError(413, "body too large")
        try:
            body = json.loads(data)
        except ValueError:
            raise RelayError(400, "body is not valid JSON") from None
        if not isinstance(body, dict):
            raise RelayError(400, "body must be a JSON object")
        return body

    def _route(self, method, body):
        store = self.server.store
        path, _, query = self.path.partition("?")
        if path == "/v1/snapshot":
            if method == "GET":
                return 200, store.get_snapshot()
            if method == "PUT":
                if body.get("schema") != 1:
                    raise RelayError(400, "unsupported snapshot schema")
                store.put_snapshot(body)
                return 200, {"ok": True}
        elif path == "/v1/operations":
            if method == "GET":
                status = "pending" if query == "status=pending" else None
                return 200, {"operations": store.list_operations(status)}
            if method == "POST":
                kind = required_string(body, "type")
                if kind not in OPERATION_TYPES:
                    raise RelayError(400, "unknown operation type")
                categories = body.get("categories", [])
                if not isinstance(categories, list) or not all(isinstance(c, str) and c for c in categories):
                    raise RelayError(400, "categories must be a list of strings")
                operation, created = store.add_operation(
                    kind, required_string(body, "sourceKey"), required_string(body, "mangaKey"),
                    required_string(body, "title"), categories,
                )
                return (201 if created else 200), operation
        elif match := re.fullmatch(r"/v1/operations/([0-9a-f]{32})(/result)?", path):
            operation_id, result = match.groups()
            if method == "DELETE" and not result:
                return 200, store.finish_operation(operation_id, "cancelled")
            if method == "POST" and result:
                status = body.get("status")
                if status not in RESULT_STATUSES:
                    raise RelayError(400, "status must be done or failed")
                message = body.get("message")
                if message is not None and not isinstance(message, str):
                    raise RelayError(400, "message must be a string")
                return 200, store.finish_operation(operation_id, status, message)
        else:
            raise RelayError(404, "not found")
        raise RelayError(405, "method not allowed")

    def _send(self, status, payload):
        data = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Cache-Control", "no-store")
        if len(data) > 1024 and "gzip" in self.headers.get("Accept-Encoding", ""):
            data = gzip.compress(data, 5)
            self.send_header("Content-Encoding", "gzip")
        self.send_header("Content-Length", str(len(data)))
        if self.close_connection:
            self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)


class RelayServer(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, address, store, token):
        super().__init__(address, Handler)
        self.store = store
        self.token = token


def main():
    token = os.environ.get("AIDOKU_RELAY_TOKEN", "")
    if len(token) < 32:
        sys.exit("AIDOKU_RELAY_TOKEN must be set to at least 32 characters")
    address = (os.environ.get("AIDOKU_RELAY_HOST", "127.0.0.1"), int(os.environ.get("AIDOKU_RELAY_PORT", "8787")))
    server = RelayServer(address, Store(os.environ.get("AIDOKU_RELAY_DB", "relay.db")), token)
    print(f"listening on {address[0]}:{server.server_port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
