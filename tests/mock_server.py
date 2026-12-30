#!/usr/bin/env python3
"""Tiny programmable mock LLM server for wtf.nvim's test suite.

Usage: python3 mock_server.py <logfile>

Prints the listening port on stdout, then serves requests on 127.0.0.1.
Every request is appended to <logfile> as one JSON object per line.

The first path segment selects a scenario:
  /ok/...        successful OpenAI/Ollama-style response
  /err500/...    HTTP 500 JSON error
  /err401/...    HTTP 401 JSON error
  /empty/...     HTTP 200 with empty content
  /garbage/...   HTTP 200 with a non-JSON body
  /slow/...      sleeps before answering (cancellation/timeout tests)
  /flaky/...     HTTP 503 on the first request, success afterwards
  /token         Copilot token exchange response
  /copilot-api/chat/completions   Copilot chat response
Any path ending in /token is treated as a token endpoint; its scenario
segment can be err401/slow to simulate failure.
"""

import json
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse

LOGFILE = sys.argv[1] if len(sys.argv) > 1 else "/tmp/wtf-mock.log"
LOCK = threading.Lock()
COUNTERS = {}


def log_request(entry):
    with LOCK:
        try:
            with open(LOGFILE, "a", encoding="utf-8") as fh:
                fh.write(json.dumps(entry) + "\n")
        except OSError:
            pass


def next_counter(key):
    with LOCK:
        value = COUNTERS.get(key, 0) + 1
        COUNTERS[key] = value
        return value


def last_user_message(body):
    try:
        data = json.loads(body)
    except Exception:
        return ""
    messages = data.get("messages") if isinstance(data, dict) else None
    if not isinstance(messages, list):
        return ""
    for message in reversed(messages):
        if isinstance(message, dict) and message.get("role") == "user":
            return str(message.get("content", ""))
    return ""


def message_count(body):
    try:
        data = json.loads(body)
    except Exception:
        return 0
    messages = data.get("messages") if isinstance(data, dict) else None
    return len(messages) if isinstance(messages, list) else 0


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _read_body(self):
        try:
            length = int(self.headers.get("Content-Length") or 0)
        except ValueError:
            length = 0
        return self.rfile.read(length) if length > 0 else b""

    def _send(self, status, body_bytes, content_type="application/json"):
        try:
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body_bytes)))
            self.end_headers()
            self.wfile.write(body_bytes)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def _send_json(self, status, obj):
        self._send(status, json.dumps(obj).encode("utf-8"))

    def do_GET(self):
        path = urlparse(self.path).path
        headers = {k.lower(): v for k, v in self.headers.items()}
        log_request(
            {
                "method": "GET",
                "path": path,
                "headers": headers,
                "body": "",
                "time": time.time(),
            }
        )
        segments = [s for s in path.strip("/").split("/") if s]
        scenario = segments[0] if segments else "ok"
        if path.endswith("/token"):
            self._token_response(scenario)
            return
        self._send_json(404, {"error": {"message": "not found"}})

    def _token_response(self, scenario):
        base = "http://127.0.0.1:%d" % self.server.server_port
        if scenario == "slow":
            for _ in range(150):
                time.sleep(0.1)
        if scenario == "err401":
            self._send_json(401, {"error": {"message": "mock token unauthorized"}})
        elif scenario == "err500":
            self._send_json(500, {"error": {"message": "mock token endpoint failed"}})
        else:
            self._send_json(
                200,
                {
                    "token": "mock-session-token",
                    "expires_at": int(time.time()) + 3600,
                    "endpoints": {"api": base + "/copilot-api"},
                },
            )

    def do_POST(self):
        body = self._read_body().decode("utf-8", "replace")
        path = urlparse(self.path).path
        headers = {k.lower(): v for k, v in self.headers.items()}
        log_request(
            {
                "method": "POST",
                "path": path,
                "headers": headers,
                "body": body,
                "time": time.time(),
            }
        )
        segments = [s for s in path.strip("/").split("/") if s]
        scenario = segments[0] if segments else "ok"
        base = "http://127.0.0.1:%d" % self.server.server_port

        if scenario == "slow":
            for _ in range(150):
                time.sleep(0.1)

        if path.endswith("/token"):
            self._token_response(scenario)
            return

        if scenario == "err500":
            self._send_json(500, {"error": {"message": "mock upstream exploded"}})
            return
        if scenario == "err401":
            self._send_json(401, {"error": {"message": "mock invalid credentials"}})
            return
        if scenario == "empty":
            self._send_json(
                200,
                {
                    "choices": [{"message": {"role": "assistant", "content": ""}}],
                    "message": {"role": "assistant", "content": ""},
                },
            )
            return
        if scenario == "garbage":
            self._send(200, b"<html>this is not json</html>", "text/html")
            return
        if scenario == "flaky" and next_counter(path) == 1:
            self._send_json(503, {"error": {"message": "mock temporary failure"}})
            return

        if "/api/chat" in path:
            content = "Ollama mock answer to: " + last_user_message(body)
            self._send_json(200, {"message": {"role": "assistant", "content": content}})
        elif path.startswith("/copilot-api"):
            self._send_json(
                200,
                {
                    "choices": [
                        {
                            "message": {
                                "role": "assistant",
                                "content": "Copilot mock answer.\n\n```lua\nreturn 42\n```",
                            }
                        }
                    ]
                },
            )
        else:
            content = "Mock explanation [msgs=%d] for: %s\n\n```lua\nlocal x = 1\n```"
            content = content % (message_count(body), last_user_message(body))
            self._send_json(
                200,
                {"choices": [{"message": {"role": "assistant", "content": content}}]},
            )


def main():
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    print(server.server_port, flush=True)
    try:
        server.serve_forever(poll_interval=0.05)
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
