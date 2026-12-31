"""Session-scoped desktop MCP client. No installation, global config or UI automation.

Use one context manager for the whole edit. Never auto-retry a write or a grant.
"""
from __future__ import annotations
import base64
from dataclasses import dataclass
import json
import os
from pathlib import Path
import select
import subprocess
import time


@dataclass(frozen=True)
class Reply:
    fields: dict
    jpeg: bytes | None
    elapsed_ms: float

    @classmethod
    def parse(cls, result, elapsed_ms):
        blocks = result["content"]
        text = [block["text"] for block in blocks if block["type"] == "text"]
        if result.get("isError"):
            raise RuntimeError(" ".join(text))
        images = [block for block in blocks if block["type"] == "image"]
        if len(text) != 1 or len(images) > 1:
            raise ValueError("Unexpected desktop response")
        fields = json.loads(text[0])
        jpeg = None
        if images:
            if images[0]["mimeType"] != "image/jpeg":
                raise ValueError("Unsupported image")
            jpeg = base64.b64decode(images[0]["data"], validate=True)
            if not jpeg.startswith(b"\xff\xd8") or not jpeg.endswith(b"\xff\xd9"):
                raise ValueError("Invalid JPEG")
        if "width" in fields and jpeg is None:
            raise ValueError("Missing preview. Do not repeat a write; inspect the current photo.")
        return cls(fields, jpeg, elapsed_ms)


class DesktopClient:
    def __init__(self, executable, name="MCP"):
        self.executable = Path(executable).resolve(strict=True)
        self.name = name
        self.sequence = 0

    def __enter__(self):
        self.server = subprocess.Popen([self.executable, "mcp", "--desktop"],
                                       stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        try:
            self.rpc("initialize", dict(protocolVersion="2025-03-26", capabilities={},
                                        clientInfo=dict(name=self.name, version="1")))
            self.server.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
            return self
        except BaseException:
            self.close()
            raise

    def rpc(self, method, params):
        self.sequence += 1
        request = dict(jsonrpc="2.0", id=self.sequence, method=method, params=params)
        data = json.dumps(request, allow_nan=False).encode() + b"\n"
        if len(data) > 16384 or self.server.stdin.write(data) != len(data):
            raise ValueError("Unsent or incomplete request")
        deadline = time.monotonic() + 80
        line = bytearray()
        while not line.endswith(b"\n"):
            if not select.select([self.server.stdout], [], [], max(0, deadline-time.monotonic()))[0]:
                raise TimeoutError("No reply; check the editor before continuing")
            part = os.read(self.server.stdout.fileno(), 65536)
            if not part or len(line) + len(part) > 3_145_728:
                raise IOError("Desktop connection closed or oversized")
            line.extend(part)
        message = json.loads(line)
        if message.get("id") != self.sequence or "error" in message:
            raise RuntimeError(message.get("error", {}).get("message", "Mismatched response"))
        return message["result"]

    def call(self, name, **arguments):
        started = time.perf_counter()
        response = self.rpc("tools/call", dict(name=name, arguments=arguments))
        return Reply.parse(response, (time.perf_counter()-started)*1000)

    def close(self):
        self.server.stdin.close()
        try:
            self.server.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.server.terminate()
            self.server.wait(timeout=3)
        finally:
            self.server.stdout.close()

    def __exit__(self, *_):
        self.close()
