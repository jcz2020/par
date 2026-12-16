"""Custom provider headers and per-invoke HTTP headers (GitHub #48)."""

import json
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

from _http_test_helpers import _config
from par_runtime import Runtime


@pytest.fixture
def custom_runtime(tmp_path):
    seen = []

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            payload = json.loads(self.rfile.read(length))
            seen.append(dict(self.headers))
            if payload.get("stream"):
                body = (
                    'data: {"choices":[{"delta":{"content":"ok"},'
                    '"finish_reason":"stop"}]}\n\n'
                    "data: [DONE]\n\n"
                ).encode()
                content_type = "text/event-stream"
            else:
                body = json.dumps({
                    "model": "custom-test",
                    "choices": [{
                        "message": {"role": "assistant", "content": "ok"},
                        "finish_reason": "stop",
                    }],
                    "usage": {
                        "prompt_tokens": 1,
                        "completion_tokens": 1,
                        "total_tokens": 2,
                    },
                }).encode()
                content_type = "application/json"
            self.send_response(200)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_args):
            pass

    server = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base_url = f"http://127.0.0.1:{server.server_port}/v1"
    try:
        config = json.loads(_config(base_url))
        config["persistence"] = ["Sqlite", str(tmp_path / "custom.db")]
        config["llm_providers"] = [[
            "d",
            ["Custom", {
                "base_url": base_url,
                "headers": [
                    ["authorization", "Bearer sk-custom"],
                    ["x-gateway-session", "sess-static"],
                ],
                "request_format": ["Openai_compatible"],
            }],
        ]]
        with Runtime(json.dumps(config)) as runtime:
            runtime.register_agent(json.dumps({
                "id": "custom",
                "system_prompt": "Reply briefly.",
                "model": {
                    "provider": "openai",
                    "model_name": "custom-test",
                    "temperature": 0.0,
                },
                "tools": [],
            }))
            yield runtime, seen
    finally:
        server.shutdown()
        server.server_close()


def _header(headers, name):
    return next((v for k, v in headers.items() if k.lower() == name.lower()), None)


def test_custom_provider_static_headers(custom_runtime):
    runtime, seen = custom_runtime
    envelope = json.loads(runtime.invoke("custom", "hi"))
    assert envelope["status"] == "ok"
    assert _header(seen[-1], "authorization") == "Bearer sk-custom"
    assert _header(seen[-1], "x-gateway-session") == "sess-static"


def test_per_invoke_headers_override_static(custom_runtime):
    runtime, seen = custom_runtime
    envelope = json.loads(runtime.invoke(
        "custom", "hi",
        extra_headers={
            "x-gateway-session": "sess-dynamic",
            "x-request-id": "req-1",
        },
    ))
    assert envelope["status"] == "ok"
    assert _header(seen[-1], "x-gateway-session") == "sess-dynamic"
    assert _header(seen[-1], "x-request-id") == "req-1"
    assert _header(seen[-1], "authorization") == "Bearer sk-custom"


def test_stream_invoke_carries_headers(custom_runtime):
    runtime, seen = custom_runtime
    list(runtime.invoke_stream(
        "custom", "hi", extra_headers={"x-stream": "1"}))
    assert _header(seen[-1], "x-stream") == "1"
    assert _header(seen[-1], "x-gateway-session") == "sess-static"


def test_invoke_content_carries_headers(custom_runtime):
    runtime, seen = custom_runtime
    from par_runtime import text

    envelope = json.loads(runtime.invoke_content(
        "custom", [text("hi")], extra_headers={"x-content": "1"}))
    assert envelope["status"] == "ok"
    assert _header(seen[-1], "x-content") == "1"
