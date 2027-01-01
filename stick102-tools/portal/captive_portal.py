#!/usr/bin/env python3
"""Tiny fake captive-portal HTTP server for authorized Wi-Fi simulations.

Standard library only. Serves portal/index.html, logs POSTed form fields
(including any credentials) to an append-only log file, and answers common
captive-portal probe URLs with a redirect to the portal.
"""

import argparse
import html
import json
import os
import pwd
import re
import signal
import sys
import threading
import time
import urllib.parse
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

BASE_DIR = Path(__file__).resolve().parent.parent
DEFAULT_LOG = BASE_DIR / "logs" / "portal.log"
DEFAULT_HTML = BASE_DIR / "portal" / "index.html"
MAX_BODY = 16 * 1024  # 16 KiB request-body limit

PROBE_PATHS = {
    "/generate_204",
    "/gen_204",
    "/hotspot-detect.html",
    "/connecttest.txt",
    "/ncsi.txt",
    "/canonical.html",
}

LOG_LOCK = threading.Lock()
LOG_PATH = None
HTML_PATH = None
ANSWER_IP = "172.16.0.1"

CONNECTED_HTML = """<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Connected</title>
<style>
  body { margin: 0; min-height: 100vh; display: flex; align-items: center;
         justify-content: center; padding: 24px; background: #eef3f8;
         color: #172033; font-family: -apple-system, BlinkMacSystemFont,
         "Segoe UI", Roboto, Helvetica, Arial, sans-serif; }
  .card { max-width: 420px; width: 100%; background: #fff; border: 1px solid
          #d7dfeb; border-radius: 18px; padding: 28px 24px; box-shadow: 0 18px
          50px rgba(23,32,51,.12); }
  h1 { margin: 0 0 10px; font-size: 1.3rem; }
  p { margin: 0 0 12px; color: #5b677a; line-height: 1.45; }
  .sim { margin-top: 16px; padding: 10px 12px; font-size: .8rem;
         color: #7a4b00; background: #fff7e6; border: 1px solid #f0d49a;
         border-radius: 10px; }
</style>
</head>
<body>
  <main class="card">
    <h1>Connected</h1>
    <p>Your sign-in was received. You can close this window now.</p>
    <div class="sim">This is a simulated portal for authorized testing only.
      No real network access was granted by this page.</div>
  </main>
</body>
</html>
"""


def now_iso():
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def chown_to_sudo_user(path):
    """If running as root via sudo, give created files back to the invoking user."""
    if os.geteuid() != 0:
        return
    user = os.environ.get("SUDO_USER") or os.environ.get("REAL_USER")
    if not user or user == "root":
        return
    try:
        pw = pwd.getpwnam(user)
        os.chown(path, pw.pw_uid, pw.pw_gid)
    except (KeyError, OSError):
        pass


def ensure_log_file(path):
    parent = os.path.dirname(os.path.abspath(path))
    if parent:
        os.makedirs(parent, exist_ok=True)
    existed = os.path.exists(path)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    os.close(fd)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass
    if not existed:
        chown_to_sudo_user(path)


def append_log(line):
    with LOG_LOCK:
        ensure_log_file(LOG_PATH)
        fd = os.open(LOG_PATH, os.O_WRONLY | os.O_APPEND)
        try:
            os.write(fd, (line + "\n").encode("utf-8", "replace"))
            os.fsync(fd)
        finally:
            os.close(fd)


class PortalHandler(BaseHTTPRequestHandler):
    server_version = "CaptivePortal/1.0"

    def log_message(self, fmt, *args):
        # Request log goes to stderr (daemon stderr log when backgrounded);
        # submissions go to the --log file.
        sys.stderr.write("%s %s\n" % (now_iso(), fmt % args))
        sys.stderr.flush()

    def _send(self, status, body=b"", content_type="text/plain; charset=utf-8", headers=None):
        self.send_response(status)
        if content_type:
            self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        if headers:
            for key, value in headers.items():
                self.send_header(key, value)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _serve_index(self):
        try:
            body = HTML_PATH.read_bytes()
        except OSError as exc:
            self._send(500, f"portal index.html not available: {exc}\n".encode("utf-8"))
            return
        self._send(200, body, "text/html; charset=utf-8")

    def _redirect_to_portal(self):
        host = self.headers.get("Host", "").strip()
        # Reject characters that are not valid in a Host header/URL authority.
        if not host or not re.match(r"^[A-Za-z0-9.\-:\[\]]+$", host):
            host = ANSWER_IP
        location = f"http://{host}/"
        self._send(302, b"", content_type=None, headers={"Location": location})

    def do_GET(self):
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path or "/"
        if path == "/favicon.ico":
            self._send(204, b"", content_type=None)
            return
        if path in PROBE_PATHS:
            self._redirect_to_portal()
            return
        # "/" and any unknown path serve the login page.
        self._serve_index()

    def do_POST(self):
        parsed = urllib.parse.urlsplit(self.path)
        path = parsed.path or "/"
        if path != "/login":
            self._send(404, b"Not found\n")
            return

        try:
            length = int(self.headers.get("Content-Length", "0") or "0")
        except ValueError:
            self._send(400, b"Bad Content-Length\n")
            return
        if length < 0:
            self._send(400, b"Bad Content-Length\n")
            return
        if length > MAX_BODY:
            self._send(413, b"Request body too large\n")
            return
        try:
            raw_body = self.rfile.read(length) if length else b""
        except OSError:
            self._send(400, b"Could not read request body\n")
            return

        # Parse form-urlencoded body and query string; keep every field.
        merged = {}
        query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
        for key, values in query.items():
            merged.setdefault(key, [])
            merged[key].extend(values)
        try:
            body_text = raw_body.decode("utf-8", "replace")
        except Exception:
            body_text = ""
        form = urllib.parse.parse_qs(body_text, keep_blank_values=True)
        for key, values in form.items():
            merged.setdefault(key, [])
            merged[key].extend(values)

        flat = {}
        for key, values in merged.items():
            if len(values) == 1:
                flat[key] = values[0]
            elif values:
                flat[key] = values
            else:
                flat[key] = ""
        if not flat:
            # No form fields at all; still record that a POST happened.
            pass

        client_ip = self.client_address[0] if self.client_address else "?"
        user_agent = self.headers.get("User-Agent", "")
        line = (
            f"{now_iso()} client_ip={client_ip} "
            f"method=POST path={json.dumps(path)} "
            f"user_agent={json.dumps(user_agent, ensure_ascii=True)} "
            f"fields={json.dumps(flat, sort_keys=True, ensure_ascii=True)}"
        )
        try:
            append_log(line)
        except OSError as exc:
            sys.stderr.write(f"{now_iso()} error writing portal log: {exc}\n")
            sys.stderr.flush()
            self._send(500, b"Could not record submission\n")
            return

        self._send(200, CONNECTED_HTML.encode("utf-8"), "text/html; charset=utf-8")


class PortalServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


def parse_args(argv):
    parser = argparse.ArgumentParser(
        description="Tiny fake Wi-Fi captive portal (authorized simulations only)."
    )
    parser.add_argument("--port", type=int, default=80, help="TCP port to listen on (default: 80)")
    parser.add_argument("--bind", default="0.0.0.0", help="address to bind (default: 0.0.0.0)")
    parser.add_argument("--log", default=str(DEFAULT_LOG), help=f"submission log file (default: {DEFAULT_LOG})")
    parser.add_argument("--html", default=str(DEFAULT_HTML), help=f"login page HTML file (default: {DEFAULT_HTML})")
    parser.add_argument("--answer-ip", default="172.16.0.1", help="fallback IP for probe redirects (default: 172.16.0.1)")
    return parser.parse_args(argv)


def main(argv=None):
    global LOG_PATH, HTML_PATH, ANSWER_IP
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if not (1 <= args.port <= 65535):
        print("Error: --port must be between 1 and 65535", file=sys.stderr)
        return 2

    LOG_PATH = os.path.abspath(os.path.expanduser(args.log))
    HTML_PATH = Path(os.path.expanduser(args.html)).resolve()
    ANSWER_IP = args.answer_ip or "172.16.0.1"

    if not HTML_PATH.is_file():
        print(f"Error: HTML file not found: {HTML_PATH}", file=sys.stderr)
        return 1
    try:
        ensure_log_file(LOG_PATH)
    except OSError as exc:
        print(f"Error: cannot open log file {LOG_PATH}: {exc}", file=sys.stderr)
        return 1

    try:
        httpd = PortalServer((args.bind, args.port), PortalHandler)
    except OSError as exc:
        print(f"Error: cannot bind {args.bind}:{args.port}: {exc}", file=sys.stderr)
        return 1

    stop_event = threading.Event()

    def _handle_signal(signum, frame):
        stop_event.set()

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    thread = threading.Thread(
        target=httpd.serve_forever,
        kwargs={"poll_interval": 0.2},
        daemon=True,
    )
    thread.start()

    display_host = args.bind
    if display_host in ("0.0.0.0", "::", ""):
        display_host = "0.0.0.0"
    print(
        f"Captive portal listening on http://{display_host}:{args.port}/ "
        f"(html: {HTML_PATH}; log: {LOG_PATH}; answer-ip: {ANSWER_IP})",
        flush=True,
    )

    try:
        while not stop_event.is_set():
            stop_event.wait(0.5)
    except KeyboardInterrupt:
        stop_event.set()
    finally:
        httpd.shutdown()
        httpd.server_close()
        thread.join(timeout=2.0)
        print(f"{now_iso()} captive portal stopped", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
