"""Independent embedding provider configuration and local-service wiring."""
import json
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

from par_runtime import Runtime, RuntimeConfig


class _EmbeddingHandler(BaseHTTPRequestHandler):
    requests = []

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        payload = json.loads(self.rfile.read(length))
        type(self).requests.append(
            {
                "path": self.path,
                "authorization": self.headers.get("Authorization"),
                "local_header": self.headers.get("X-Local-Runtime"),
                "payload": payload,
            }
        )
        body = json.dumps(
            {"data": [{"index": 0, "embedding": [0.25, 0.5, 0.75]}]}
        ).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def test_independent_embedding_provider_reaches_loopback_service(tmp_path):
    _EmbeddingHandler.requests = []
    server = HTTPServer(("127.0.0.1", 0), _EmbeddingHandler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    base_url = f"http://127.0.0.1:{server.server_port}/v1"
    config = RuntimeConfig(
        embedding_provider={
            "base_url": base_url,
            "api_key": None,
            "headers": {"X-Local-Runtime": "par"},
            "model": "local-embed",
            "dimension": 3,
        }
    )
    try:
        with Runtime(config) as runtime:
            vectors = runtime.embed(["hello"])
        assert vectors == [[0.25, 0.5, 0.75]]
    finally:
        server.shutdown()
        server.server_close()
    assert _EmbeddingHandler.requests == [
        {
            "path": "/v1/embeddings",
            "authorization": None,
            "local_header": "par",
            "payload": {"model": "local-embed", "input": ["hello"]},
        }
    ]
