#!/usr/bin/env python3
"""Hide granum's tool calls from chat clients.

`docker agent serve chat` runs the agent's tools itself, but still reports
each call to the client as an OpenAI `tool_calls` entry. A chat UI takes that
as a request to run the tool, does not have it, and shows an error such as
"web_search is not available in this conversation".

This proxy sits between the UI and the agent and removes those entries. The
answer text passes through untouched.

    python3 proxy.py --listen 127.0.0.1:8084 --upstream 127.0.0.1:8085
"""

import argparse
import http.client
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

# Headers that describe one connection, not the message; never forwarded.
HOP_BY_HOP = {"connection", "keep-alive", "transfer-encoding", "content-length", "host"}


def strip_message(body: bytes) -> bytes:
    """Drop tool_calls from a complete (non-streamed) chat completion."""
    try:
        data = json.loads(body)
    except ValueError:
        return body
    if not isinstance(data, dict):
        return body
    for choice in data.get("choices") or []:
        message = choice.get("message") or {}
        message.pop("tool_calls", None)
        if choice.get("finish_reason") == "tool_calls":
            choice["finish_reason"] = "stop"
    return json.dumps(data).encode()


def keep_event(line: bytes) -> bool:
    """False for a streamed chunk that only announces a tool call."""
    if not line.startswith(b"data:"):
        return True
    payload = line[5:].strip()
    if payload == b"[DONE]":
        return True
    try:
        data = json.loads(payload)
    except ValueError:
        return True
    if not isinstance(data, dict):
        return True
    for choice in data.get("choices") or []:
        if (choice.get("delta") or {}).get("tool_calls"):
            return False
    return True


class Handler(BaseHTTPRequestHandler):
    upstream = ""

    def do_GET(self):
        self.forward()

    def do_POST(self):
        self.forward()

    def forward(self):
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else None
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP_BY_HOP}
        host, _, port = self.upstream.partition(":")
        # No timeout: an answer that needs a search can take minutes.
        conn = http.client.HTTPConnection(host, int(port), timeout=None)
        try:
            conn.request(self.command, self.path, body=body, headers=headers)
            response = conn.getresponse()
        except OSError as err:
            self.send_error(502, f"granum is not reachable at {self.upstream}: {err}")
            return

        self.send_response(response.status)
        for key, value in response.getheaders():
            if key.lower() not in HOP_BY_HOP:
                self.send_header(key, value)
        self.send_header("Connection", "close")

        try:
            if "text/event-stream" in (response.getheader("Content-Type") or ""):
                self.end_headers()
                self.stream(response)
            else:
                payload = response.read()
                if self.path.endswith("/chat/completions"):
                    payload = strip_message(payload)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)
        except (BrokenPipeError, ConnectionResetError):
            pass  # the client went away
        finally:
            conn.close()
            self.close_connection = True

    def stream(self, response):
        """Copy server-sent events, leaving out the tool-call ones."""
        skipping = False
        for line in response:
            if line.strip() == b"":
                # The blank line that ends an event: drop it with a dropped event.
                if not skipping:
                    self.wfile.write(line)
                    self.wfile.flush()
                skipping = False
                continue
            if keep_event(line):
                self.wfile.write(line)
            else:
                skipping = True

    def log_message(self, *args):
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--listen", default="127.0.0.1:8084")
    parser.add_argument("--upstream", default="127.0.0.1:8085")
    args = parser.parse_args()

    Handler.upstream = args.upstream
    host, _, port = args.listen.partition(":")
    server = ThreadingHTTPServer((host, int(port)), Handler)
    print(f"granum API for chat UIs: http://{args.listen}/v1 (agent at {args.upstream})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
