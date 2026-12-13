#!/usr/bin/env python3
"""Smoke доставки подій WebSocket (День 28): те, що робить браузер на сторінці генерації.

    scripts/smoke-ws.py <base-url> <listing-id> <reverb-app-key> [timeout-s]

1. WebSocket до Reverb через край (Caddy / Ingress) → pusher:connection_established (socket_id).
2. POST /api/listings/{id}/ads → 202, id генерації + одноразовий токен.
3. POST /api/broadcasting/auth з X-Ad-Token → підпис приватного каналу; pusher:subscribe.
4. Чекаємо подій воркера: ad.started → ad.chunk… → ad.completed (або ad.failed).

Так перевіряється весь шлях подій: воркер → HTTP API Reverb → Redis pub/sub (scaling) → Reverb →
браузер. Рукостискання 101 у smoke.sh цього не ловить: на Дні 28 Reverb у k8s не міг підписатися на
Redis (DNS), а smoke був зелений. Лише стандартна бібліотека Python 3 — є на Amazon Linux 2023 і в CI.

Вивід — рядки KEY=VALUE для smoke.sh. Код виходу: 0 — є ad.completed; 1 — помилка; 2 — 409 (генерація
вже йде); 3 — 429 (ліміт генерацій на IP).
"""

import base64
import json
import os
import socket
import ssl
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


def out(**kv):
    for k, v in kv.items():
        print(f"{k}={v}", flush=True)


def fail(message):
    out(error=message.replace("\n", " "))
    sys.exit(1)


class WebSocket:
    """Мінімальний клієнт RFC 6455: текстові кадри, ping/pong, close. Без розширень і фрагментації на відправці."""

    def __init__(self, url, origin, insecure, timeout):
        parsed = urllib.parse.urlsplit(url)
        tls = parsed.scheme == "wss"
        port = parsed.port or (443 if tls else 80)
        raw = socket.create_connection((parsed.hostname, port), timeout=timeout)
        if tls:
            ctx = ssl.create_default_context()
            if insecure:
                ctx.check_hostname = False
                ctx.verify_mode = ssl.CERT_NONE
            raw = ctx.wrap_socket(raw, server_hostname=parsed.hostname)
        self.sock = raw
        self.buf = b""

        path = parsed.path + ("?" + parsed.query if parsed.query else "")
        key = base64.b64encode(os.urandom(16)).decode()
        host = parsed.hostname + (f":{parsed.port}" if parsed.port else "")
        request = (
            f"GET {path} HTTP/1.1\r\nHost: {host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\nOrigin: {origin}\r\n\r\n"
        )
        self.sock.sendall(request.encode())
        while b"\r\n\r\n" not in self.buf:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("connection closed during handshake")
            self.buf += chunk
        head, self.buf = self.buf.split(b"\r\n\r\n", 1)
        status = head.split(b"\r\n", 1)[0].decode(errors="replace")
        if " 101 " not in status + " ":
            raise ConnectionError(f"handshake: {status}")

    def _read(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(65536)
            if not chunk:
                raise ConnectionError("connection closed")
            self.buf += chunk
        data, self.buf = self.buf[:n], self.buf[n:]
        return data

    def _send_frame(self, opcode, payload):
        mask = os.urandom(4)
        header = bytes([0x80 | opcode])
        n = len(payload)
        if n < 126:
            header += bytes([0x80 | n])
        elif n < 65536:
            header += bytes([0x80 | 126]) + struct.pack("!H", n)
        else:
            header += bytes([0x80 | 127]) + struct.pack("!Q", n)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self.sock.sendall(header + mask + masked)

    def send_json(self, obj):
        self._send_frame(0x1, json.dumps(obj).encode())

    def recv_json(self):
        """Наступне текстове повідомлення як dict; ping відповідає pong сам."""
        message = b""
        while True:
            b1, b2 = self._read(2)
            opcode, length = b1 & 0x0F, b2 & 0x7F
            if length == 126:
                (length,) = struct.unpack("!H", self._read(2))
            elif length == 127:
                (length,) = struct.unpack("!Q", self._read(8))
            payload = self._read(length)  # сервер кадри не маскує
            if opcode == 0x9:
                self._send_frame(0xA, payload)
                continue
            if opcode == 0x8:
                raise ConnectionError("server closed the WebSocket")
            if opcode in (0x1, 0x0):
                message += payload
                if b1 & 0x80:
                    return json.loads(message)

    def close(self):
        try:
            self._send_frame(0x8, b"")
            self.sock.close()
        except OSError:
            pass


def http(method, url, insecure, headers=None, body=None):
    ctx = None
    if url.startswith("https://") and insecure:
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    request = urllib.request.Request(url, data=body, method=method, headers=headers or {})
    try:
        with urllib.request.urlopen(request, timeout=30, context=ctx) as response:
            return response.status, response.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode(errors="replace")


def main():
    if len(sys.argv) < 4:
        print(__doc__.strip().splitlines()[2].strip(), file=sys.stderr)
        sys.exit(2)
    base, listing_id, app_key = sys.argv[1].rstrip("/"), sys.argv[2], sys.argv[3]
    timeout = float(sys.argv[4]) if len(sys.argv) > 4 else 60.0
    host = urllib.parse.urlsplit(base).hostname or ""
    insecure = base.startswith("https://") and host in ("localhost", "127.0.0.1")
    ws_base = "wss://" + base[len("https://"):] if base.startswith("https://") else "ws://" + base[len("http://"):]

    # 1. Спершу WebSocket: socket_id потрібен для підпису каналу, і чим раніше підписка — тим менше подій до неї.
    try:
        ws = WebSocket(f"{ws_base}/app/{app_key}?protocol=7&client=smoke&version=8.4.0", base, insecure, timeout=10)
        hello = ws.recv_json()
    except (OSError, ConnectionError, ValueError) as e:
        fail(f"WebSocket: {e}")
    if hello.get("event") != "pusher:connection_established":
        fail(f"WebSocket: expected connection_established, got {hello.get('event')}")
    socket_id = json.loads(hello["data"])["socket_id"]

    # 2. Генерація.
    code, body = http("POST", f"{base}/api/listings/{listing_id}/ads", insecure,
                      {"Content-Type": "application/json", "Accept": "application/json"},
                      json.dumps({"platform": "olx"}).encode())
    out(code=code)
    if code == 409:
        sys.exit(2)
    if code == 429:
        sys.exit(3)
    if code != 202:
        fail(f"POST ads: {code} {body[:200]}")
    created = json.loads(body)
    ad, meta = created["data"], created["meta"]
    out(ad_id=ad["id"], token=meta["access_token"])

    # 3. Підпис приватного каналу (шлях — від base: auth_endpoint будується з APP_URL, а smoke може йти іншим хостом).
    channel = "private-" + ad["channel"]
    auth_path = urllib.parse.urlsplit(meta["auth_endpoint"]).path
    code, body = http("POST", base + auth_path, insecure,
                      {meta["token_header"]: meta["access_token"], "Accept": "application/json",
                       "Content-Type": "application/x-www-form-urlencoded"},
                      urllib.parse.urlencode({"socket_id": socket_id, "channel_name": channel}).encode())
    if code != 200:
        fail(f"broadcasting/auth: {code} {body[:200]}")
    ws.send_json({"event": "pusher:subscribe", "data": {"channel": channel, "auth": json.loads(body)["auth"]}})

    # 4. Події воркера.
    seen = {"subscribed": 0, "started": 0, "chunks": 0, "completed": 0, "failed": 0}
    deadline = time.monotonic() + timeout
    try:
        while time.monotonic() < deadline:
            ws.sock.settimeout(max(0.1, deadline - time.monotonic()))
            msg = ws.recv_json()
            event = msg.get("event", "")
            if event == "pusher_internal:subscription_succeeded":
                seen["subscribed"] = 1
            elif event == "pusher:error":
                fail(f"pusher:error {msg.get('data')}")
            elif event == "ad.started":
                seen["started"] += 1
            elif event == "ad.chunk":
                seen["chunks"] += 1
            elif event in ("ad.completed", "ad.failed"):
                seen[event[3:]] = 1
                break
    except (socket.timeout, TimeoutError):
        pass
    except (OSError, ConnectionError, ValueError) as e:
        fail(f"WebSocket while waiting for events: {e}")
    finally:
        ws.close()

    out(**seen)
    sys.exit(0 if seen["completed"] else 1)


if __name__ == "__main__":
    main()
