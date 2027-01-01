#!/usr/bin/env python3
"""Lightweight multi-service TCP honeypot logger (Python stdlib only).

Services: HTTP, SSH, FTP, Telnet. Each connection is handled in its own
thread; events are appended to a log file with a timestamp, service, peer
ip:port and details. Intended for authorized lab/field testing only.
"""

import argparse
import os
import signal
import socket
import sys
import threading
from datetime import datetime

MAX_BODY = 4096
CONN_TIMEOUT = 5.0

HTTP_PAGE = b"""<!DOCTYPE html>
<html>
<head><meta charset="utf-8"><title>Device Login</title></head>
<body>
<h3>Router Configuration</h3>
<form method="post" action="/login">
<p><label>Username <input type="text" name="username" autocomplete="off"></label></p>
<p><label>Password <input type="password" name="password"></label></p>
<p><button type="submit">Login</button></p>
</form>
</body>
</html>
"""


class Logger:
    """Thread-safe append-only line logger."""

    def __init__(self, path):
        parent = os.path.dirname(os.path.abspath(path))
        if parent:
            os.makedirs(parent, exist_ok=True)
        self._fh = open(path, "a", encoding="utf-8", buffering=1)
        self._lock = threading.Lock()

    @staticmethod
    def _clean(value, limit=MAX_BODY):
        if value is None:
            return ""
        text = str(value)
        text = text.replace("\r", "\\r").replace("\n", "\\n").replace("\t", "\\t")
        text = "".join(ch if ch.isprintable() else "\\x%02x" % ord(ch) for ch in text)
        if len(text) > limit:
            text = text[:limit] + "..."
        return text

    def log(self, service, peer, **fields):
        timestamp = datetime.now().astimezone().isoformat(timespec="seconds")
        parts = [timestamp, "service=%s" % service, "peer=%s" % peer]
        for key, value in fields.items():
            parts.append("%s=%s" % (key, self._clean(value)))
        line = " ".join(parts) + "\n"
        with self._lock:
            try:
                self._fh.write(line)
                self._fh.flush()
            except Exception:
                pass

    def close(self):
        with self._lock:
            try:
                self._fh.close()
            except Exception:
                pass


class LineReader:
    """Small buffered line reader that respects socket timeouts."""

    def __init__(self, sock, max_buffer=8192):
        self.sock = sock
        self.buf = b""
        self.eof = False
        self.max_buffer = max_buffer

    def readline(self, limit=1024):
        while b"\n" not in self.buf and len(self.buf) < limit and not self.eof:
            try:
                chunk = self.sock.recv(1024)
            except (socket.timeout, OSError):
                break
            if not chunk:
                self.eof = True
                break
            self.buf += chunk
            if len(self.buf) > self.max_buffer:
                self.buf = self.buf[: self.max_buffer]
        if b"\n" in self.buf:
            idx = self.buf.index(b"\n") + 1
            line, self.buf = self.buf[:idx], self.buf[idx:]
            return line[:limit]
        if self.buf:
            line, self.buf = self.buf, b""
            return line[:limit]
        return b""


def decode(data):
    if isinstance(data, (bytes, bytearray)):
        return bytes(data).decode("utf-8", errors="replace")
    return str(data)


def safe_send(sock, data):
    try:
        sock.sendall(data)
        return True
    except OSError:
        return False


def handle_http(conn, peer, logger):
    conn.settimeout(CONN_TIMEOUT)
    raw = bytearray()
    while b"\r\n\r\n" not in raw and len(raw) < MAX_BODY:
        try:
            chunk = conn.recv(min(1024, MAX_BODY - len(raw)))
        except (socket.timeout, OSError):
            break
        if not chunk:
            break
        raw.extend(chunk)
    data = bytes(raw)
    head, sep, rest = data.partition(b"\r\n\r\n")
    lines = head.split(b"\r\n") if head else []
    request_line = decode(lines[0]) if lines else ""
    parts = request_line.split()
    method = parts[0] if len(parts) > 0 else "-"
    path = parts[1] if len(parts) > 1 else "-"
    version = parts[2] if len(parts) > 2 else "-"

    headers = {}
    for line in lines[1:]:
        if b":" in line:
            key, _, value = line.partition(b":")
            headers[decode(key).strip().lower()] = decode(value).strip()

    body = bytearray(rest)
    content_length = headers.get("content-length", "")
    header_bytes = len(head) + len(sep)
    if sep and content_length.isdigit():
        need = int(content_length)
        while len(body) < need and header_bytes + len(body) < MAX_BODY:
            want = min(1024, need - len(body), MAX_BODY - header_bytes - len(body))
            if want <= 0:
                break
            try:
                chunk = conn.recv(want)
            except (socket.timeout, OSError):
                break
            if not chunk:
                break
            body.extend(chunk)
    if sep:
        body = body[: max(0, MAX_BODY - header_bytes)]
    else:
        body = bytearray()

    logger.log(
        "http",
        peer,
        event="request",
        method=method,
        path=path,
        http_version=version,
        host=headers.get("host", ""),
        user_agent=headers.get("user-agent", ""),
        body=decode(body),
    )

    response = (
        b"HTTP/1.1 200 OK\r\n"
        b"Server: nginx/1.24.0\r\n"
        b"Content-Type: text/html; charset=utf-8\r\n"
        b"Content-Length: " + str(len(HTTP_PAGE)).encode("ascii") + b"\r\n"
        b"Connection: close\r\n"
        b"\r\n" + HTTP_PAGE
    )
    safe_send(conn, response)


def handle_ftp(conn, peer, logger):
    conn.settimeout(CONN_TIMEOUT)
    reader = LineReader(conn)
    if not safe_send(conn, b"220 (vsFTPd 3.0.5)\r\n"):
        return
    logged_in = False
    user = ""
    commands = 0
    while commands < 100:
        line = reader.readline(1024)
        if not line:
            break
        text = decode(line).strip("\r\n")
        if not text:
            continue
        commands += 1
        cmd, _, arg = text.partition(" ")
        cmd_upper = cmd.upper()
        if cmd_upper == "USER":
            user = arg
            logger.log("ftp", peer, event="command", cmd="USER", user=user)
            safe_send(conn, b"331 Please specify the password.\r\n")
        elif cmd_upper == "PASS":
            logger.log("ftp", peer, event="command", cmd="PASS", user=user, password=arg)
            logged_in = True
            safe_send(conn, b"230 Login successful.\r\n")
        elif cmd_upper == "QUIT":
            logger.log("ftp", peer, event="command", cmd="QUIT")
            safe_send(conn, b"221 Goodbye.\r\n")
            break
        elif cmd_upper == "SYST":
            logger.log("ftp", peer, event="command", cmd="SYST")
            safe_send(conn, b"215 UNIX Type: L8\r\n")
        elif cmd_upper == "FEAT":
            logger.log("ftp", peer, event="command", cmd="FEAT")
            safe_send(conn, b"211-Features:\r\n211 End\r\n")
        elif not logged_in:
            logger.log("ftp", peer, event="command", cmd=cmd_upper, arg=arg)
            safe_send(conn, b"530 Please login with USER and PASS.\r\n")
        else:
            logger.log("ftp", peer, event="command", cmd=cmd_upper, arg=arg)
            safe_send(conn, b"502 Command not implemented.\r\n")


def handle_telnet(conn, peer, logger):
    conn.settimeout(CONN_TIMEOUT)
    reader = LineReader(conn)
    if not safe_send(conn, b"\r\nUbuntu 22.04.4 LTS\r\nlogin: "):
        return
    user_line = reader.readline(512)
    if not user_line:
        return
    username = decode(user_line).strip("\r\n")
    logger.log("telnet", peer, event="login", username=username)
    if not safe_send(conn, b"Password: "):
        return
    pass_line = reader.readline(512)
    if not pass_line:
        return
    password = decode(pass_line).strip("\r\n")
    logger.log("telnet", peer, event="password", username=username, password=password)
    safe_send(conn, b"\r\nLogin incorrect\r\n")


def handle_ssh(conn, peer, logger):
    conn.settimeout(CONN_TIMEOUT)
    safe_send(conn, b"SSH-2.0-OpenSSH_9.6\r\n")
    reader = LineReader(conn)
    line = reader.readline(512)
    banner = decode(line).strip("\r\n") if line else ""
    logger.log("ssh", peer, event="banner", client_banner=banner)


def make_listener(port):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", port))
    srv.listen(64)
    srv.settimeout(0.5)
    return srv


def accept_loop(name, port, handler, srv, logger, stop_event):
    while not stop_event.is_set():
        try:
            conn, addr = srv.accept()
        except socket.timeout:
            continue
        except OSError:
            break
        peer = "%s:%s" % (addr[0], addr[1])
        worker = threading.Thread(
            target=handle_connection,
            args=(name, handler, conn, peer, logger),
            daemon=True,
        )
        worker.start()


def handle_connection(name, handler, conn, peer, logger):
    try:
        logger.log(name, peer, event="connect")
        conn.settimeout(CONN_TIMEOUT)
        handler(conn, peer, logger)
    except Exception:
        # Ignore per-connection errors; keep the listener alive.
        pass
    finally:
        try:
            conn.close()
        except OSError:
            pass


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description="Lightweight multi-service TCP honeypot logger (stdlib only)."
    )
    parser.add_argument("--http-port", type=int, default=None, help="HTTP port (default 8080; 80 with --standard)")
    parser.add_argument("--ssh-port", type=int, default=None, help="SSH port (default 2222; unchanged by --standard)")
    parser.add_argument("--ftp-port", type=int, default=None, help="FTP port (default 2121; 21 with --standard)")
    parser.add_argument("--telnet-port", type=int, default=None, help="Telnet port (default 2323; 23 with --standard)")
    parser.add_argument("--log", required=True, help="Log file to append events to")
    parser.add_argument(
        "--standard",
        action="store_true",
        help="Use standard ports HTTP 80, FTP 21, Telnet 23 (SSH remains 2222); requires root",
    )
    args = parser.parse_args(argv)

    defaults = {"http": 8080, "ssh": 2222, "ftp": 2121, "telnet": 2323}
    if args.standard:
        defaults.update({"http": 80, "ftp": 21, "telnet": 23})

    ports = {
        "http": args.http_port if args.http_port is not None else defaults["http"],
        "ssh": args.ssh_port if args.ssh_port is not None else defaults["ssh"],
        "ftp": args.ftp_port if args.ftp_port is not None else defaults["ftp"],
        "telnet": args.telnet_port if args.telnet_port is not None else defaults["telnet"],
    }
    for name, port in ports.items():
        if port < 1 or port > 65535:
            parser.error("--%s-port must be between 1 and 65535" % name)
    return args, ports


def main(argv=None):
    args, ports = parse_args(argv)

    try:
        logger = Logger(args.log)
    except OSError as exc:
        print("ERROR: cannot open log file %s: %s" % (args.log, exc), file=sys.stderr)
        return 1

    specs = [
        ("http", ports["http"], handle_http),
        ("ssh", ports["ssh"], handle_ssh),
        ("ftp", ports["ftp"], handle_ftp),
        ("telnet", ports["telnet"], handle_telnet),
    ]

    listeners = []
    for name, port, handler in specs:
        try:
            srv = make_listener(port)
        except OSError as exc:
            print(
                "ERROR: cannot bind %s on 0.0.0.0:%d: %s" % (name, port, exc),
                file=sys.stderr,
            )
            for _, _, _, other in listeners:
                try:
                    other.close()
                except OSError:
                    pass
            logger.close()
            return 1
        listeners.append((name, port, handler, srv))

    stop_event = threading.Event()

    def on_signal(signum, frame):
        stop_event.set()

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)

    threads = []
    for name, port, handler, srv in listeners:
        print("listening %s on 0.0.0.0:%d" % (name, port), flush=True)
        thread = threading.Thread(
            target=accept_loop,
            args=(name, port, handler, srv, logger, stop_event),
            daemon=True,
        )
        thread.start()
        threads.append(thread)

    logger.log(
        "honeypot",
        "-",
        event="start",
        pid=os.getpid(),
        ports="http=%d,ssh=%d,ftp=%d,telnet=%d"
        % (ports["http"], ports["ssh"], ports["ftp"], ports["telnet"]),
        standard=int(args.standard),
    )

    while not stop_event.is_set():
        stop_event.wait(1.0)

    for _, _, _, srv in listeners:
        try:
            srv.close()
        except OSError:
            pass
    for thread in threads:
        thread.join(timeout=2.0)

    logger.log("honeypot", "-", event="stop")
    logger.close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
