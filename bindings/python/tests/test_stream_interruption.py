"""Exercise HTTP interruption through the native stream reader (#78)."""

import json
from http.server import BaseHTTPRequestHandler

import pytest

from _http_test_helpers import _config, _start_server
from par_runtime import PARInvokeError, Runtime, TextDelta


@pytest.mark.parametrize("partial", [False, True])
def test_interrupted_stream_reports_delivered_output(partial):
    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            self.rfile.read(int(self.headers["Content-Length"]))
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            if partial:
                data = b'data: {"choices":[{"delta":{"content":"private-text"}}]}\n\n'
                self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
            self.wfile.write(b"20\r\nabc")
            self.close_connection = True

    server, port = _start_server(Handler)
    try:
        with Runtime(_config(f"http://127.0.0.1:{port}/v1")) as rt:
            rt.register_agent(json.dumps({
                "id": "a", "system_prompt": "test",
                "model": {"provider": "openai", "model_name": "test"},
                "tools": [],
            }))
            events = []
            with pytest.raises(PARInvokeError) as exc:
                events.extend(rt.invoke_stream("a", "private-prompt"))
            assert events == ([TextDelta(text="private-text")] if partial else [])
            error = str(exc.value)
            assert "External_failure" in error
            assert "phase=chunk_data" in error
            assert ("output=partial" if partial else "output=none") in error
            for secret in ("private-prompt", "private-text", "abc", "sk-x"):
                assert secret not in error
    finally:
        server.shutdown()
        server.server_close()
