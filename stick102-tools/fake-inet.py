#!/usr/bin/env python3
"""Lightweight fake internet (DNS + HTTP) for detonation/lab use.

DNS: answers every A query with --answer-ip (TTL 60), empty NOERROR for
AAAA/other types so clients fall back to IPv4. Listens on UDP and TCP.

HTTP: ThreadingHTTPServer on 0.0.0.0:<http-port>. Serves --http-dir if it
exists and the path stays inside it, otherwise a built-in placeholder page.
"""

import argparse
import html
import ipaddress
import json
import mimetypes
import os
import signal
import socket
import socketserver
import struct
import sys
import threading
import time
import urllib.parse
from datetime import datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_BODY = 4096
DNS_TTL = 60
ANSWER_PACKED = socket.inet_aton("172.16.0.1")
HTTP_ROOT = None
LOG_FILE = None
LOG_LOCK = threading.Lock()

QTYPES = {
    1: "A",
    2: "NS",
    5: "CNAME",
    6: "SOA",
    12: "PTR",
    15: "MX",
    16: "TXT",
    28: "AAAA",
    33: "SRV",
    35: "NAPTR",
    43: "DS",
    46: "RRSIG",
    47: "NSEC",
    48: "DNSKEY",
    64: "SVCB",
    65: "HTTPS",
    255: "ANY",
    257: "CAA",
}


def timestamp():
    return datetime.now().astimezone().isoformat(timespec="seconds")


def clean_text(value, limit=None):
    s = str(value)
    out = []
    for ch in s:
        if ch == "\r":
            out.append("\\r")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\t":
            out.append("\\t")
        elif ch.isprintable():
            out.append(ch)
        else:
            out.append("\\x%02x" % ord(ch))
    s = "".join(out)
    if limit is not None and len(s) > limit:
        s = s[:limit] + "..."
    return s


def log_line(tag, message):
    line = "%s %s %s" % (timestamp(), tag, message)
    with LOG_LOCK:
        if LOG_FILE is not None:
            try:
                LOG_FILE.write(line + "\n")
                LOG_FILE.flush()
            except OSError:
                pass
        else:
            try:
                print(line, flush=True)
            except OSError:
                pass


def qtype_name(qtype):
    return QTYPES.get(qtype, str(qtype))


def parse_qname(data, offset):
    labels = []
    jumped = False
    end_offset = None
    seen = set()
    while True:
        if offset >= len(data):
            raise ValueError("truncated qname")
        if offset in seen:
            raise ValueError("qname pointer loop")
        seen.add(offset)
        length = data[offset]
        if length == 0:
            offset += 1
            if not jumped:
                end_offset = offset
            break
        if (length & 0xC0) == 0xC0:
            if offset + 1 >= len(data):
                raise ValueError("truncated qname pointer")
            pointer = ((length & 0x3F) << 8) | data[offset + 1]
            if not jumped:
                end_offset = offset + 2
            jumped = True
            offset = pointer
            continue
        if length & 0xC0:
            raise ValueError("invalid label length")
        offset += 1
        if offset + length > len(data):
            raise ValueError("truncated label")
        labels.append(data[offset:offset + length].decode("ascii", "replace"))
        offset += length
    if end_offset is None:
        raise ValueError("unterminated qname")
    name = ".".join(labels) if labels else "."
    return name, end_offset


def parse_query(data):
    if len(data) < 12:
        return None
    txid, flags, qdcount, _ancount, _nscount, _arcount = struct.unpack(
        ">HHHHHH", data[:12]
    )
    if qdcount < 1:
        return None
    name, qend = parse_qname(data, 12)
    if qend + 4 > len(data):
        return None
    qtype, qclass = struct.unpack(">HH", data[qend:qend + 4])
    qend += 4
    return txid, flags, name, qtype, qclass, qend


def build_dns_response(data):
    parsed = parse_query(data)
    if parsed is None:
        return None, None
    txid, req_flags, name, qtype, _qclass, qend = parsed
    question = data[12:qend]
    # QR=1, copy RD, RA=1, NOERROR
    flags = 0x8000 | (req_flags & 0x0100) | 0x0080
    if qtype == 1:
        header = struct.pack(">HHHHHH", txid, flags, 1, 1, 0, 0)
        answer = (
            struct.pack(">HHHIH", 0xC00C, 1, 1, DNS_TTL, 4) + ANSWER_PACKED
        )
    else:
        # Empty NOERROR for AAAA/other types so clients fall back to IPv4.
        header = struct.pack(">HHHHHH", txid, flags, 1, 0, 0, 0)
        answer = b""
    return header + question + answer, (name, qtype)


def process_dns(data, client, proto):
    try:
        resp, info = build_dns_response(data)
    except Exception as exc:
        log_line("DNS", "malformed query from %s proto=%s error=%s" % (
            clean_text(client), proto, json.dumps(clean_text(exc))))
        return None
    if resp is None:
        log_line("DNS", "malformed query from %s proto=%s" % (
            clean_text(client), proto))
        return None
    name, qtype = info
    log_line("DNS", "%s %s %s proto=%s" % (
        clean_text(client), qtype_name(qtype), json.dumps(clean_text(name)), proto))
    return resp


def recv_exact(sock, n):
    chunks = []
    remaining = n
    while remaining > 0:
        chunk = sock.recv(remaining)
        if not chunk:
            break
        chunks.append(chunk)
        remaining -= len(chunk)
    return b"".join(chunks)


class UDPDNSHandler(socketserver.BaseRequestHandler):
    def handle(self):
        data, sock = self.request
        client = self.client_address[0]
        try:
            resp = process_dns(data, client, "udp")
            if resp:
                sock.sendto(resp, self.client_address)
        except Exception as exc:
            log_line("DNS", "udp error from %s: %s" % (
                clean_text(client), json.dumps(clean_text(exc))))


class TCPDNSHandler(socketserver.BaseRequestHandler):
    def handle(self):
        client = self.client_address[0]
        try:
            self.request.settimeout(30)
            while True:
                hdr = recv_exact(self.request, 2)
                if not hdr or len(hdr) != 2:
                    break
                length = struct.unpack(">H", hdr)[0]
                if length == 0:
                    break
                data = recv_exact(self.request, length)
                if not data or len(data) != length:
                    break
                resp = process_dns(data, client, "tcp")
                if not resp:
                    break
                self.request.sendall(struct.pack(">H", len(resp)) + resp)
        except (socket.timeout, ConnectionError, OSError):
            pass
        except Exception as exc:
            log_line("DNS", "tcp error from %s: %s" % (
                clean_text(client), json.dumps(clean_text(exc))))


class ThreadingUDPServer(socketserver.ThreadingMixIn, socketserver.UDPServer):
    daemon_threads = True
    allow_reuse_address = True


class ThreadingTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    allow_reuse_address = True


class FakeHTTPHandler(BaseHTTPRequestHandler):
    server_version = "fake-inet/1.0"
    sys_version = ""
    protocol_version = "HTTP/1.0"

    def log_message(self, fmt, *args):
        # Keep stderr quiet; requests are logged to the main log file.
        pass

    def do_GET(self):
        self._handle_request()

    def do_HEAD(self):
        self._handle_request()

    def do_POST(self):
        self._handle_request()

    def do_PUT(self):
        self._handle_request()

    def do_PATCH(self):
        self._handle_request()

    def do_DELETE(self):
        self._handle_request()

    def do_OPTIONS(self):
        self._handle_request()

    def _handle_request(self):
        client = self.client_address[0]
        try:
            split = urllib.parse.urlsplit(self.path)
            raw_path = split.path or "/"
        except Exception:
            raw_path = self.path or "/"

        host = self.headers.get("Host", "")
        ua = self.headers.get("User-Agent", "")
        body_preview = b""
        body_len = 0
        body_truncated = False
        chunked = "chunked" in self.headers.get("Transfer-Encoding", "").lower()

        if chunked:
            body_len = -1
            body_preview_text = "<chunked body not read>"
            self.close_connection = True
        else:
            cl_header = self.headers.get("Content-Length")
            if cl_header:
                try:
                    body_len = max(0, int(cl_header))
                except (TypeError, ValueError):
                    body_len = 0
                if body_len > 0:
                    to_read = min(body_len, MAX_BODY)
                    try:
                        body_preview = self.rfile.read(to_read)
                    except OSError:
                        body_preview = b""
                    if body_len > to_read:
                        body_truncated = True
                        self.close_connection = True
            body_preview_text = clean_text(
                body_preview.decode("utf-8", "replace"), limit=MAX_BODY)
            if body_truncated:
                body_preview_text += "... (truncated)"

        log_line(
            "HTTP",
            "client=%s method=%s path=%s host=%s ua=%s body_len=%s body_preview=%s"
            % (
                clean_text(client),
                json.dumps(clean_text(self.command)),
                json.dumps(clean_text(raw_path)),
                json.dumps(clean_text(host)),
                json.dumps(clean_text(ua)),
                body_len,
                json.dumps(body_preview_text),
            ),
        )

        try:
            status, ctype, body = self._resolve_response(raw_path)
        except Exception as exc:
            log_line("HTTP", "error serving %s: %s" % (
                json.dumps(clean_text(raw_path)), json.dumps(clean_text(exc))))
            status = 500
            ctype = "text/plain; charset=utf-8"
            body = b"Internal error\n"

        try:
            self.send_response(status)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Connection", "close")
            self.end_headers()
            if self.command != "HEAD":
                self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def _builtin_page(self, raw_path):
        host = html.escape(self.headers.get("Host", ""))
        method = html.escape(self.command or "")
        path = html.escape(raw_path or "/")
        body = (
            "<!doctype html>\n"
            "<html><head><meta charset=\"utf-8\">"
            "<title>Simulated internet (fake-inet)</title></head>\n"
            "<body><h1>Simulated internet (fake-inet)</h1>\n"
            "<p>This is a detonation lab sinkhole. No real Internet access.</p>\n"
            "<p>Request: <code>%s %s</code> (Host: <code>%s</code>)</p>\n"
            "</body></html>\n"
        ) % (method, path, host)
        return 200, "text/html; charset=utf-8", body.encode("utf-8")

    def _resolve_response(self, raw_path):
        if HTTP_ROOT and os.path.isdir(HTTP_ROOT):
            try:
                decoded = urllib.parse.unquote(raw_path, errors="strict")
            except Exception:
                return 400, "text/plain; charset=utf-8", b"Bad request\n"
            if "\x00" in decoded:
                return 400, "text/plain; charset=utf-8", b"Bad request\n"
            rel = decoded.lstrip("/")
            candidate = os.path.realpath(os.path.join(HTTP_ROOT, rel))
            try:
                inside = os.path.commonpath([HTTP_ROOT, candidate]) == HTTP_ROOT
            except ValueError:
                inside = False
            if not inside:
                return 403, "text/plain; charset=utf-8", b"Forbidden\n"
            if os.path.isdir(candidate):
                index = os.path.realpath(os.path.join(candidate, "index.html"))
                try:
                    idx_inside = os.path.commonpath([HTTP_ROOT, index]) == HTTP_ROOT
                except ValueError:
                    idx_inside = False
                if idx_inside and os.path.isfile(index):
                    candidate = index
            if os.path.isfile(candidate):
                ctype = mimetypes.guess_type(candidate)[0] or "application/octet-stream"
                with open(candidate, "rb") as fh:
                    return 200, ctype, fh.read()
        return self._builtin_page(raw_path)


def parse_args():
    default_log = os.path.join(
        os.path.dirname(os.path.abspath(__file__)), "logs", "fake-inet.log")
    parser = argparse.ArgumentParser(
        description="Fake Internet (DNS + HTTP sinkhole) for detonation labs.")
    parser.add_argument("--dns-port", type=int, default=1053,
                        help="UDP/TCP DNS port (default: 1053)")
    parser.add_argument("--http-port", type=int, default=8080,
                        help="HTTP port (default: 8080)")
    parser.add_argument("--answer-ip", default="172.16.0.1",
                        help="IPv4 address returned for A queries (default: 172.16.0.1)")
    parser.add_argument("--log", default=default_log,
                        help="log file (append mode; default: %(default)s)")
    parser.add_argument("--http-dir", default=None,
                        help="directory to serve over HTTP (falls back to built-in page)")
    args = parser.parse_args()

    try:
        answer_ip = str(ipaddress.IPv4Address(args.answer_ip))
    except ipaddress.AddressValueError:
        parser.error("--answer-ip must be a valid IPv4 address")
    if not (0 < args.dns_port < 65536):
        parser.error("--dns-port must be 1..65535")
    if not (0 < args.http_port < 65536):
        parser.error("--http-port must be 1..65535")
    if args.dns_port == args.http_port:
        parser.error("--dns-port and --http-port must differ")
    args.answer_ip = answer_ip
    return args


def main():
    global ANSWER_PACKED, HTTP_ROOT, LOG_FILE

    args = parse_args()
    ANSWER_PACKED = socket.inet_aton(args.answer_ip)

    log_path = args.log
    log_parent = os.path.dirname(os.path.abspath(log_path))
    if log_parent:
        os.makedirs(log_parent, exist_ok=True)
    try:
        LOG_FILE = open(log_path, "a", buffering=1, encoding="utf-8")
    except OSError as exc:
        print("fake-inet: cannot open log %s: %s" % (log_path, exc), file=sys.stderr)
        return 1

    if args.http_dir:
        if os.path.isdir(args.http_dir):
            HTTP_ROOT = os.path.realpath(args.http_dir)
        else:
            print("fake-inet: warning: --http-dir %s does not exist; using built-in page"
                  % args.http_dir, file=sys.stderr)
            log_line("SYS", "warning: http-dir not found: %s" % json.dumps(clean_text(args.http_dir)))
            HTTP_ROOT = None
    else:
        HTTP_ROOT = None

    stop_event = threading.Event()

    def handle_signal(signum, _frame):
        if not stop_event.is_set():
            log_line("SYS", "received signal %s; shutting down" % signum)
            stop_event.set()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    servers = []
    threads = []
    udp = tcp = httpd = None
    try:
        udp = ThreadingUDPServer(("0.0.0.0", args.dns_port), UDPDNSHandler)
        servers.append(udp)
        tcp = ThreadingTCPServer(("0.0.0.0", args.dns_port), TCPDNSHandler)
        servers.append(tcp)
        httpd = ThreadingHTTPServer(("0.0.0.0", args.http_port), FakeHTTPHandler)
        servers.append(httpd)
    except OSError as exc:
        print("fake-inet: failed to bind: %s" % exc, file=sys.stderr)
        log_line("SYS", "failed to bind: %s" % json.dumps(clean_text(exc)))
        for srv in servers:
            try:
                srv.server_close()
            except Exception:
                pass
        with LOG_LOCK:
            try:
                LOG_FILE.close()
            except Exception:
                pass
        return 1

    for srv in servers:
        t = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.3}, daemon=True)
        t.start()
        threads.append(t)

    log_line(
        "SYS",
        "started dns=0.0.0.0:%d/udp+tcp http=0.0.0.0:%d answer_ip=%s http_dir=%s pid=%d"
        % (args.dns_port, args.http_port, args.answer_ip,
           json.dumps(clean_text(HTTP_ROOT or "(built-in)")), os.getpid()),
    )

    try:
        while not stop_event.wait(0.5):
            pass
    except KeyboardInterrupt:
        stop_event.set()

    for srv in servers:
        try:
            srv.shutdown()
        except Exception:
            pass
    for srv in servers:
        try:
            srv.server_close()
        except Exception:
            pass
    for t in threads:
        t.join(timeout=2.0)

    log_line("SYS", "shutdown complete")
    with LOG_LOCK:
        try:
            if LOG_FILE is not None:
                LOG_FILE.flush()
                LOG_FILE.close()
        except Exception:
            pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
