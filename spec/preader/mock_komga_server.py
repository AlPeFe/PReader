#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Realistic local mock Komga REST API server (/api/v1/* and /api/v2/*) for PReader E2E tests."""

import argparse
import base64
import io
import json
import os
import secrets
import sys
import time
import urllib.parse
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Ephemeral runtime credentials (never hardcoded secrets)
MOCK_TOKEN = ""
BASIC_USER = os.environ.get("MOCK_KOMGA_USER", "admin")
BASIC_PASS = os.environ.get("MOCK_KOMGA_PASS", "demo-local-only")

# Minimal valid JPEG bytes (SOI + APP0 + EOI)
MINIMAL_JPEG = (
    b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00"
    b"\xff\xdb\x00C\x00" + b"\x08" * 64 + b"\xff\xd9"
)


def make_valid_cbz(label: str) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as zf:
        zf.writestr("0001.jpg", MINIMAL_JPEG)
        zf.writestr("meta.txt", f"Mock Komga chapter: {label}\n".encode("utf-8"))
    return buf.getvalue()


def make_big_cbz(label: str, size: int) -> bytes:
    """Valid ZIP of roughly `size` bytes (stored, so the transfer really takes that long)."""
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_STORED) as zf:
        zf.writestr("0001.jpg", MINIMAL_JPEG + b"\x00" * max(0, size))
        zf.writestr("meta.txt", f"Slow mock chapter: {label}\n".encode("utf-8"))
    return buf.getvalue()


def make_valid_pdf(label: str) -> bytes:
    return (
        f"%PDF-1.4\n% Mock Komga PDF {label}\n"
        "1 0 obj << /Type /Catalog >> endobj\ntrailer << /Root 1 0 R >>\n%%EOF\n"
    ).encode("utf-8")


def make_valid_cbr(label: str) -> bytes:
    return b"Rar!\x1a\x07\x00MOCK_CBR_" + label.encode("utf-8")


class MockKomgaState:
    def __init__(self):
        self.reset()

    def reset(self):
        self.file_request_counts = {}
        self.thumbnail_request_counts = {}
        self.page_requests = []
        self.requests = []         # "METHOD /path" of every API call, in order
        self.progress_writes = []  # every PATCH/DELETE of a chapter's read progress
        self.slow_files = {}       # book id -> seconds its file takes to arrive
        self.plain_pages = set()   # books whose pages are all JPEG (no conversion needed)
        self.failures = []         # {"match": path fragment, "code": int, "times": int}
        self.last_headers = {}
        self.required_cf_id = None
        self.required_cf_secret = None
        self.libraries = [
            {"id": "lib-manga", "name": "Manga", "unavailable": False},
            {"id": "lib-comics", "name": "Comics", "unavailable": False},
        ]
        self.series = {
            "ser-berserk": {
                "id": "ser-berserk",
                "libraryId": "lib-manga",
                "name": "Berserk",
                "lastModified": "2026-01-10T10:00:00Z",
                "booksCount": 5,
                "booksReadCount": 1,
                "booksUnreadCount": 3,
                "booksInProgressCount": 1,
                "oneshot": False,
                "metadata": {
                    "title": "Berserk",
                    "titleSort": "Berserk",
                    "status": "ONGOING",
                    "summary": "Dark fantasy manga by Kentaro Miura.",
                    "readingDirection": "RIGHT_TO_LEFT",
                    "genres": ["Action", "Dark Fantasy"],
                    "tags": ["seinen"],
                },
                "booksMetadata": {
                    "authors": [{"name": "Kentaro Miura", "role": "writer"}],
                },
            },
            "ser-akira": {
                "id": "ser-akira",
                "libraryId": "lib-manga",
                "name": "Akira",
                "lastModified": "2026-01-11T10:00:00Z",
                "booksCount": 3,
                "booksReadCount": 0,
                "booksUnreadCount": 3,
                "booksInProgressCount": 0,
                "oneshot": False,
                "metadata": {
                    "title": "Akira",
                    "titleSort": "Akira",
                    "status": "ENDED",
                    "summary": "Neo-Tokyo cyberpunk classic.",
                    "readingDirection": "RIGHT_TO_LEFT",
                    "genres": ["Sci-Fi"],
                    "tags": ["cyberpunk"],
                },
                "booksMetadata": {
                    "authors": [{"name": "Katsuhiro Otomo", "role": "writer"}],
                },
            },
            "ser-malicious": {
                "id": "ser-malicious",
                "libraryId": "lib-comics",
                "name": "../../etc/passwd/CON",
                "lastModified": "2026-01-12T10:00:00Z",
                "booksCount": 2,
                "booksReadCount": 0,
                "booksUnreadCount": 2,
                "booksInProgressCount": 0,
                "oneshot": False,
                "metadata": {
                    "title": "../../etc/passwd/CON",
                    "titleSort": "Malicious",
                    "status": "ONGOING",
                    "summary": "Path traversal test series.",
                    "readingDirection": "LEFT_TO_RIGHT",
                    "genres": [],
                    "tags": [],
                },
                "booksMetadata": {"authors": []},
            },
            "ser-corrupt": {
                "id": "ser-corrupt",
                "libraryId": "lib-comics",
                "name": "Corrupt Test",
                "lastModified": "2026-01-13T10:00:00Z",
                "booksCount": 1,
                "booksReadCount": 0,
                "booksUnreadCount": 1,
                "booksInProgressCount": 0,
                "oneshot": False,
                "metadata": {
                    "title": "Corrupt Test",
                    "titleSort": "Corrupt Test",
                    "status": "ONGOING",
                    "summary": "Corrupted archive magic check.",
                    "readingDirection": "LEFT_TO_RIGHT",
                    "genres": [],
                    "tags": [],
                },
                "booksMetadata": {"authors": []},
            },
        }

        self.collections = {
            "col-favorites": {
                "id": "col-favorites",
                "name": "Must Read Manga",
                "ordered": True,
                "seriesIds": ["ser-berserk", "ser-akira"],
                "lastModified": "2026-01-14T10:00:00Z",
            }
        }

        self.readlists = {
            "rl-classics": {
                "id": "rl-classics",
                "name": "Dark Sci-Fi Classics",
                "summary": "Curated cross-series reading order",
                "ordered": True,
                "bookIds": ["b-ber-1", "b-aki-1", "b-ber-2", "b-aki-2"],
                "lastModified": "2026-01-16T10:00:00Z",
            }
        }

        self.books = {}
        self.book_files = {}
        self.series_books_order = {
            "ser-berserk": ["b-ber-1", "b-ber-2", "b-ber-3", "b-ber-4", "b-ber-5"],
            "ser-akira": ["b-aki-1", "b-aki-2", "b-aki-3"],
            "ser-malicious": ["b-mal-1", "b-mal-2"],
            "ser-corrupt": ["b-cor-1"],
        }

        def add_book(
            bid,
            sid,
            lib_id,
            s_title,
            num,
            sort_num,
            title,
            media_type,
            profile,
            pages,
            rp,
            payload,
            oneshot=False,
        ):
            self.books[bid] = {
                "id": bid,
                "seriesId": sid,
                "libraryId": lib_id,
                "seriesTitle": s_title,
                "name": title,
                "url": f"/manga/{title}",
                "sizeBytes": len(payload),
                "lastModified": "2026-01-15T12:00:00Z",
                "oneshot": oneshot,
                "media": {
                    "mediaType": media_type,
                    "mediaProfile": profile,
                    "pagesCount": pages,
                },
                "metadata": {
                    "title": title,
                    "number": str(num),
                    "numberSort": sort_num,
                    "summary": f"Summary for {title}",
                    "authors": [{"name": "Test Author", "role": "writer"}],
                },
                "readProgress": rp,
            }
            self.book_files[bid] = payload

        # Berserk chapters (including completed, in-progress, transient-503, fractional 16.5, and PDF!)
        add_book(
            "b-ber-1", "ser-berserk", "lib-manga", "Berserk", "1", 1,
            "The Black Swordsman", "application/zip", "DIVINA", 45,
            {"page": 45, "completed": True, "readDate": "2026-01-01T12:00:00Z"},
            make_valid_cbz("Berserk 1"),
        )
        add_book(
            "b-ber-2", "ser-berserk", "lib-manga", "Berserk", "2", 2,
            "The Brand", "application/zip", "DIVINA", 40,
            {"page": 12, "completed": False, "readDate": "2026-01-02T12:00:00Z"},
            make_valid_cbz("Berserk 2"),
        )
        # b-ber-3 triggers simulated transient HTTP 503 on first download attempt!
        add_book(
            "b-ber-3", "ser-berserk", "lib-manga", "Berserk", "3", 3,
            "Guardians of Desire", "application/zip", "DIVINA", 38,
            None,
            make_valid_cbz("Berserk 3"),
        )
        add_book(
            "b-ber-4", "ser-berserk", "lib-manga", "Berserk", "16.5", 16.5,
            "Interlude", "application/zip", "DIVINA", 24,
            None,
            make_valid_cbz("Berserk 16.5"),
        )
        add_book(
            "b-ber-5", "ser-berserk", "lib-manga", "Berserk", "17", 17,
            "Artbook Guide", "application/pdf", "PDF", 60,
            None,
            make_valid_pdf("Berserk 17"),
        )

        # Akira multi-format chapters (.cbz, .cbr, .epub)
        add_book(
            "b-aki-1", "ser-akira", "lib-manga", "Akira", "1", 1,
            "Volume 1", "application/zip", "DIVINA", 350,
            None,
            make_valid_cbz("Akira 1"),
        )
        add_book(
            "b-aki-2", "ser-akira", "lib-manga", "Akira", "2", 2,
            "Volume 2", "application/x-rar-compressed", "DIVINA", 300,
            None,
            make_valid_cbr("Akira 2"),
        )
        add_book(
            "b-aki-3", "ser-akira", "lib-manga", "Akira", "3", 3,
            "Volume 3 Novel", "application/epub+zip", "EPUB", 200,
            None,
            make_valid_cbz("Akira 3 EPUB"),
        )

        # Malicious path-traversal + colliding sort numbers
        add_book(
            "b-mal-1", "ser-malicious", "lib-comics", "../../etc/passwd/CON", "1", 1,
            "../../../evil\x00chapter", "application/zip", "DIVINA", 10,
            None,
            make_valid_cbz("Malicious 1"),
        )
        add_book(
            "b-mal-2", "ser-malicious", "lib-comics", "../../etc/passwd/CON", "1", 1,
            "PRN", "application/zip", "DIVINA", 10,
            None,
            make_valid_cbz("Malicious 2"),
        )

        # Corrupted CBZ (invalid ZIP magic)
        add_book(
            "b-cor-1", "ser-corrupt", "lib-comics", "Corrupt Test", "1", 1,
            "Broken Archive", "application/zip", "DIVINA", 5,
            None,
            b"NOT_A_ZIP_FILE_CORRUPTED_BYTES_1234567890",
        )


STATE = MockKomgaState()


class MockKomgaHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):
        pass  # Keep test output clean

    def _send_json(self, code: int, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def _send_bytes(self, code: int, content_type: str, data: bytes):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(data)

    def _send_empty(self, code: int):
        self.send_response(code)
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()

    def _send_slowly(self, content_type: str, data: bytes, seconds: float, chunks: int = 24):
        """Real slow transfer: the same socket stays open and delivers a piece every now and then."""
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Connection", "close")
        self.end_headers()
        step = max(1, -(-len(data) // chunks))
        try:
            for start in range(0, len(data), step):
                self.wfile.write(data[start:start + step])
                self.wfile.flush()
                time.sleep(seconds / chunks)
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client cancelled the download

    def _maybe_fail(self, path: str) -> bool:
        for failure in STATE.failures:
            if failure["times"] > 0 and failure["match"] in path:
                failure["times"] -= 1
                self._send_json(failure["code"], {"error": "Simulated failure"})
                return True
        return False

    def _check_api_key(self) -> bool:
        path = urllib.parse.urlparse(self.path).path
        STATE.requests.append(f"{self.command} {path}")
        # Record headers for E2E verification (including CF-Access-Client-Id / Secret)
        STATE.last_headers = {k.lower(): v for k, v in self.headers.items()}
        if STATE.required_cf_id or STATE.required_cf_secret:
            got_id = self.headers.get("CF-Access-Client-Id")
            got_sec = self.headers.get("CF-Access-Client-Secret")
            if got_id != STATE.required_cf_id or got_sec != STATE.required_cf_secret:
                self._send_json(403, {"error": "Cloudflare Access denied"})
                return False
        if self.headers.get("X-API-Key") == MOCK_TOKEN:
            return not self._maybe_fail(path)
        self._send_json(401, {"error": "Unauthorized"})
        return False

    def _check_basic_auth(self) -> bool:
        auth = self.headers.get("Authorization", "")
        expected = "Basic " + base64.b64encode(f"{BASIC_USER}:{BASIC_PASS}".encode()).decode()
        if auth == expected:
            return True
        self._send_json(401, {"error": "Invalid Basic Auth"})
        return False

    def _read_json_body(self):
        length = int(self.headers.get("Content-Length", "0") or "0")
        if length <= 0:
            return {}
        raw = self.rfile.read(length)
        return json.loads(raw.decode("utf-8"))

    def _send_redirect(self, code: int, location: str):
        body = f"<html><body>Redirecting ({code}) to {location}</body></html>".encode("utf-8")
        self.send_response(code)
        self.send_header("Location", location)
        self.send_header("Content-Type", "text/html")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def _maybe_handle_redirect(self, path: str, query: str) -> bool:
        if path.startswith("/redir/cf-login"):
            self._send_redirect(302, "https://myteam.cloudflareaccess.com/cdn-cgi/access/login/komga.example")
            return True
        for code_str in ("301", "302", "303", "307", "308"):
            prefix = f"/redir/{code_str}"
            if path.startswith(prefix + "/"):
                target = path[len(prefix):]
                if query:
                    target = target + "?" + query
                self._send_redirect(int(code_str), target)
                return True
        return False

    def do_GET(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        qs = urllib.parse.parse_qs(parsed.query)

        if self._maybe_handle_redirect(path, parsed.query):
            return

        if path == "/__mock/stats":
            self._send_json(200, {
                "file_request_counts": STATE.file_request_counts,
                "thumbnail_request_counts": STATE.thumbnail_request_counts,
                "page_requests": STATE.page_requests,
                "requests": STATE.requests,
                "progress_writes": STATE.progress_writes,
                "last_headers": STATE.last_headers,
            })
            return

        if not self._check_api_key():
            return

        if path in ("/api/v2/users/me", "/api/v1/users/me"):
            self._send_json(200, {"id": "user-1", "email": "reader@komga.local", "roles": ["USER", "ADMIN"]})
            return

        if path == "/api/v1/libraries":
            self._send_json(200, STATE.libraries)
            return

        if path == "/api/v1/series" or path == "/api/v1/series/new":
            items = list(STATE.series.values())
            lib_filter = qs.get("library_id", [None])[0]
            if lib_filter:
                items = [s for s in items if s["libraryId"] == lib_filter]
            search = (qs.get("search", [""])[0] or "").lower()
            if search:
                items = [s for s in items if search in s["metadata"]["title"].lower()]
            self._send_json(200, {"content": items, "totalPages": 1, "totalElements": len(items), "number": 0})
            return

        if path.startswith("/api/v1/series/"):
            rest = path[len("/api/v1/series/"):]
            parts = rest.split("/")
            sid = urllib.parse.unquote(parts[0])
            if sid not in STATE.series:
                self._send_json(404, {"error": "Series not found"})
                return
            if len(parts) == 1:
                self._send_json(200, STATE.series[sid])
                return
            if parts[1] == "books":
                bids = STATE.series_books_order.get(sid, [])
                books = [STATE.books[b] for b in bids if b in STATE.books]
                self._send_json(200, {"content": books, "totalPages": 1, "totalElements": len(books), "number": 0})
                return
            if parts[1] == "thumbnail":
                key = f"series_{sid}"
                STATE.thumbnail_request_counts[key] = STATE.thumbnail_request_counts.get(key, 0) + 1
                self._send_bytes(200, "image/jpeg", MINIMAL_JPEG)
                return

        if path == "/api/v1/collections":
            items = list(STATE.collections.values())
            self._send_json(200, {"content": items, "totalPages": 1, "totalElements": len(items), "number": 0})
            return

        if path.startswith("/api/v1/collections/"):
            rest = path[len("/api/v1/collections/"):]
            parts = rest.split("/")
            cid = urllib.parse.unquote(parts[0])
            col = STATE.collections.get(cid)
            if not col:
                self._send_json(404, {"error": "Collection not found"})
                return
            if len(parts) >= 2 and parts[1] == "series":
                items = [STATE.series[sid] for sid in col["seriesIds"] if sid in STATE.series]
                self._send_json(200, {"content": items, "totalPages": 1, "totalElements": len(items), "number": 0})
                return
            if len(parts) >= 2 and parts[1] == "thumbnail":
                self._send_bytes(200, "image/jpeg", MINIMAL_JPEG)
                return

        if path == "/api/v1/readlists":
            items = list(STATE.readlists.values())
            self._send_json(200, {"content": items, "totalPages": 1, "totalElements": len(items), "number": 0})
            return

        if path.startswith("/api/v1/readlists/"):
            rest = path[len("/api/v1/readlists/"):]
            parts = rest.split("/")
            rid = urllib.parse.unquote(parts[0])
            rl = STATE.readlists.get(rid)
            if not rl:
                self._send_json(404, {"error": "Read list not found"})
                return
            if len(parts) == 1:
                self._send_json(200, rl)
                return
            if parts[1] == "books":
                items = [STATE.books[bid] for bid in rl["bookIds"] if bid in STATE.books]
                self._send_json(200, {"content": items, "totalPages": 1, "totalElements": len(items), "number": 0})
                return
            if parts[1] == "thumbnail":
                key = f"readlist_{rid}"
                STATE.thumbnail_request_counts[key] = STATE.thumbnail_request_counts.get(key, 0) + 1
                self._send_bytes(200, "image/jpeg", MINIMAL_JPEG)
                return

        if path == "/api/v1/books/ondeck":
            items = [STATE.books["b-ber-3"]]
            self._send_json(200, {"content": items, "totalPages": 1, "totalElements": len(items), "number": 0})
            return

        if path == "/api/v1/books/latest":
            items = [STATE.books["b-ber-5"], STATE.books["b-aki-3"]]
            self._send_json(200, {"content": items, "totalPages": 1, "totalElements": len(items), "number": 0})
            return

        if path == "/api/v1/books":
            items = list(STATE.books.values())
            status = qs.get("read_status", [None])[0]
            if status == "IN_PROGRESS":
                items = [b for b in items if b["readProgress"] and not b["readProgress"]["completed"]]
            self._send_json(200, {"content": items, "totalPages": 1, "totalElements": len(items), "number": 0})
            return

        if path.startswith("/api/v1/books/"):
            rest = path[len("/api/v1/books/"):]
            parts = rest.split("/")
            bid = urllib.parse.unquote(parts[0])
            book = STATE.books.get(bid)
            if not book:
                self._send_json(404, {"error": "Book not found"})
                return
            if len(parts) == 1:
                self._send_json(200, book)
                return
            if parts[1] == "next":
                order = STATE.series_books_order.get(book["seriesId"], [])
                if bid in order:
                    idx = order.index(bid)
                    if idx + 1 < len(order):
                        self._send_json(200, STATE.books[order[idx + 1]])
                        return
                self._send_json(404, {"error": "No next book"})
                return
            if parts[1] == "file":
                cnt = STATE.file_request_counts.get(bid, 0) + 1
                STATE.file_request_counts[bid] = cnt
                # Simulate transient 503 failure on the first attempt of b-ber-3!
                if bid == "b-ber-3" and cnt == 1:
                    self._send_json(503, {"error": "Transient server busy"})
                    return
                payload = STATE.book_files[bid]
                if bid in STATE.slow_files:
                    self._send_slowly(book["media"]["mediaType"], payload, STATE.slow_files[bid])
                    return
                self._send_bytes(200, book["media"]["mediaType"], payload)
                return
            if parts[1] == "thumbnail":
                key = f"book_{bid}"
                STATE.thumbnail_request_counts[key] = STATE.thumbnail_request_counts.get(key, 0) + 1
                self._send_bytes(200, "image/jpeg", MINIMAL_JPEG)
                return
            if parts[1] == "pages":
                if len(parts) == 2 and bid in STATE.plain_pages:
                    self._send_json(200, [
                        {"number": n, "fileName": f"{n:03d}.jpg", "mediaType": "image/jpeg", "width": 1072, "height": 1448}
                        for n in range(1, book["media"]["pagesCount"] + 1)
                    ])
                    return
                if len(parts) == 2:
                    self._send_json(200, [
                        {"number": 1, "fileName": "001.jpg", "mediaType": "image/jpeg", "width": 1072, "height": 1448},
                        {"number": 2, "fileName": "002.avif", "mediaType": "image/avif", "width": 1072, "height": 1448},
                        {"number": 3, "fileName": "003.webp", "mediaType": "image/webp", "width": 1072, "height": 1448},
                        {"number": 4, "fileName": "004.jpg", "mediaType": "image/jpeg", "width": 1072, "height": 1448},
                        {"number": 5, "fileName": "005.png", "mediaType": "image/png", "width": 1072, "height": 1448},
                    ])
                    return
                pnum = int(parts[2]) if len(parts) >= 3 and parts[2].isdigit() else 1
                convert_param = qs.get("convert", [None])[0]
                STATE.page_requests.append({"bookId": bid, "page": pnum, "convert": convert_param})
                ct = "image/png" if convert_param == "png" else "image/jpeg"
                self._send_bytes(200, ct, MINIMAL_JPEG)
                return

        self._send_json(404, {"error": f"Unknown GET path: {path}"})

    def do_POST(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path

        if self._maybe_handle_redirect(path, parsed.query):
            return

        if path == "/__mock/reset":
            STATE.reset()
            self._send_json(200, {"ok": True})
            return

        if path == "/__mock/clear_log":
            STATE.requests = []
            STATE.progress_writes = []
            STATE.page_requests = []
            self._send_json(200, {"ok": True})
            return

        if path == "/__mock/fail":
            body = self._read_json_body()
            STATE.failures.append({
                "match": body["match"], "code": int(body.get("code", 500)), "times": int(body.get("times", 1)),
            })
            self._send_json(200, {"ok": True})
            return

        if path == "/__mock/cf_access":
            body = self._read_json_body()
            cid = body.get("client_id") or ""
            csec = body.get("client_secret") or ""
            STATE.required_cf_id = cid if cid else None
            STATE.required_cf_secret = csec if csec else None
            self._send_json(200, {"ok": True, "enabled": bool(STATE.required_cf_id or STATE.required_cf_secret)})
            return

        if path == "/__mock/add_series":
            body = self._read_json_body()
            sid = body["id"]
            title = body.get("title", sid)
            STATE.series[sid] = {
                "id": sid,
                "libraryId": body.get("libraryId", "lib-manga"),
                "name": title,
                "lastModified": body.get("lastModified", "2026-03-02T10:00:00Z"),
                "booksCount": int(body.get("booksCount", 5)),
                "booksReadCount": 0,
                "booksUnreadCount": int(body.get("booksCount", 5)),
                "booksInProgressCount": 0,
                "oneshot": False,
                "metadata": {
                    "title": title,
                    "titleSort": title,
                    "status": "ONGOING",
                    "summary": f"Series {title}",
                    "readingDirection": "RIGHT_TO_LEFT",
                    "genres": [],
                    "tags": [],
                },
                "booksMetadata": {"authors": []},
            }
            STATE.series_books_order.setdefault(sid, [])
            self._send_json(201, STATE.series[sid])
            return

        if path == "/__mock/add_chapter":
            body = self._read_json_body()
            bid = body["id"]
            sid = body["seriesId"]
            series = STATE.series.get(sid)
            if not series:
                self._send_json(404, {"error": "Series not found"})
                return
            num = str(body.get("number", "99"))
            sort_num = float(body.get("sort", 99))
            title = body.get("title", f"Chapter {num}")
            label = f"{series['name']} {num}"
            payload = make_big_cbz(label, int(body["size"])) if body.get("size") else make_valid_cbz(label)
            # Slow chapters are made of plain JPEG pages, so the file itself is downloaded (no conversion).
            if body.get("plain") or body.get("slow_seconds"):
                STATE.plain_pages.add(bid)
            if body.get("slow_seconds"):
                STATE.slow_files[bid] = float(body["slow_seconds"])
            STATE.books[bid] = {
                "id": bid,
                "seriesId": sid,
                "libraryId": series["libraryId"],
                "seriesTitle": series["name"],
                "name": title,
                "url": f"/manga/{title}",
                "sizeBytes": len(payload),
                "lastModified": "2026-03-01T12:00:00Z",
                "oneshot": False,
                "media": {
                    "mediaType": "application/zip",
                    "mediaProfile": "DIVINA",
                    "pagesCount": int(body.get("pagesCount", 24)),
                },
                "metadata": {
                    "title": title,
                    "number": num,
                    "numberSort": sort_num,
                    "summary": f"New release {title}",
                    "authors": [{"name": "Test Author", "role": "writer"}],
                },
                "readProgress": None,
            }
            STATE.book_files[bid] = payload
            order = STATE.series_books_order.setdefault(sid, [])
            if bid not in order:
                order.append(bid)
            series["booksCount"] = len(order)
            series["booksUnreadCount"] = sum(
                1 for b_id in order if not (STATE.books[b_id]["readProgress"] and STATE.books[b_id]["readProgress"].get("completed"))
            )
            self._send_json(201, STATE.books[bid])
            return

        if path == "/api/v2/users/me/api-keys":
            if not self._check_basic_auth():
                return
            body = self._read_json_body()
            self._send_json(201, {
                "id": "key-generated-1",
                "key": MOCK_TOKEN,
                "comment": body.get("comment", "PReader"),
            })
            return

        if not self._check_api_key():
            return

        if path == "/api/v1/books/list":
            items = [b for b in STATE.books.values() if b.get("oneshot")]
            self._send_json(200, {"content": items, "totalPages": 1, "totalElements": len(items), "number": 0})
            return

        if path.startswith("/api/v1/series/") and path.endswith("/read-progress"):
            sid = urllib.parse.unquote(path[len("/api/v1/series/"):-len("/read-progress")])
            if sid not in STATE.series:
                self._send_json(404, {"error": "Series not found"})
                return
            for bid in STATE.series_books_order.get(sid, []):
                b = STATE.books[bid]
                b["readProgress"] = {"page": b["media"]["pagesCount"], "completed": True, "readDate": "2026-02-01T00:00:00Z"}
            s = STATE.series[sid]
            s["booksReadCount"] = s["booksCount"]
            s["booksUnreadCount"] = 0
            s["booksInProgressCount"] = 0
            self._send_empty(204)
            return

        self._send_json(404, {"error": f"Unknown POST path: {path}"})

    def do_PATCH(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if not self._check_api_key():
            return

        if path.startswith("/api/v1/books/") and path.endswith("/read-progress"):
            bid = urllib.parse.unquote(path[len("/api/v1/books/"):-len("/read-progress")])
            book = STATE.books.get(bid)
            if not book:
                self._send_json(404, {"error": "Book not found"})
                return
            body = self._read_json_body()
            page = int(body.get("page") or book["media"]["pagesCount"] or 1)
            completed = bool(body.get("completed", False))
            STATE.progress_writes.append({"method": "PATCH", "bookId": bid, "page": page, "completed": completed})
            book["readProgress"] = {
                "page": page,
                "completed": completed,
                "readDate": "2026-02-01T12:00:00Z",
            }
            self._send_empty(204)
            return

        self._send_json(404, {"error": f"Unknown PATCH path: {path}"})

    def do_DELETE(self):
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if not self._check_api_key():
            return

        if path.startswith("/api/v1/books/") and path.endswith("/read-progress"):
            bid = urllib.parse.unquote(path[len("/api/v1/books/"):-len("/read-progress")])
            book = STATE.books.get(bid)
            if not book:
                self._send_json(404, {"error": "Book not found"})
                return
            book["readProgress"] = None
            STATE.progress_writes.append({"method": "DELETE", "bookId": bid})
            self._send_empty(204)
            return

        if path.startswith("/api/v1/series/") and path.endswith("/read-progress"):
            sid = urllib.parse.unquote(path[len("/api/v1/series/"):-len("/read-progress")])
            if sid not in STATE.series:
                self._send_json(404, {"error": "Series not found"})
                return
            for bid in STATE.series_books_order.get(sid, []):
                STATE.books[bid]["readProgress"] = None
            s = STATE.series[sid]
            s["booksReadCount"] = 0
            s["booksUnreadCount"] = s["booksCount"]
            s["booksInProgressCount"] = 0
            self._send_empty(204)
            return

        self._send_json(404, {"error": f"Unknown DELETE path: {path}"})


def main():
    global MOCK_TOKEN
    parser = argparse.ArgumentParser(description="Mock Komga REST API server")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--token", default="")
    args = parser.parse_args()

    MOCK_TOKEN = args.token or os.environ.get("MOCK_KOMGA_TOKEN") or ("mock-" + secrets.token_hex(12))

    server = ThreadingHTTPServer((args.host, args.port), MockKomgaHandler)
    actual_port = server.server_address[1]
    print(f"READY {actual_port}", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
