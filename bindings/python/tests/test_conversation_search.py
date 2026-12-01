"""Conversation history search through the Python binding (GitHub #45)."""

import json
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

from _http_test_helpers import _config
from par_runtime import Runtime


@pytest.fixture
def search_runtime(tmp_path):
    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            self.rfile.read(length)
            body = json.dumps({
                "model": "search-test",
                "choices": [{
                    "message": {"role": "assistant", "content": "ok"},
                    "finish_reason": "stop",
                }],
                "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_args):
            pass

    server = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        config = json.loads(_config(
            f"http://127.0.0.1:{server.server_address[1]}/v1"))
        config["persistence"] = ["Sqlite", str(tmp_path / "search.db")]
        with Runtime(json.dumps(config)) as runtime:
            runtime.register_agent(json.dumps({
                "id": "searcher",
                "system_prompt": "Reply briefly.",
                "model": {
                    "provider": "openai",
                    "model_name": "search-test",
                    "temperature": 0.0,
                },
                "tools": [],
            }))
            yield runtime
    finally:
        server.shutdown()
        server.server_close()


def test_search_finds_saved_turns(search_runtime):
    runtime = search_runtime
    runtime.set_session_id("s-alpha")
    runtime.invoke("searcher", "alpha unique-needle one", save=True)

    hits = runtime.search_conversation_history("unique-needle")
    assert hits, "the saved user turn must be searchable"
    first = hits[0]
    assert first["session_id"] == "s-alpha"
    assert isinstance(first["seq"], int)
    assert first["role"] == "user"
    assert "unique-needle" in first["snippet"]

    runtime.set_session_id("s-beta")
    runtime.invoke("searcher", "gamma second-token", save=True)
    second = runtime.search_conversation_history("second-token")
    assert second and second[0]["session_id"] == "s-beta"
    still_there = runtime.search_conversation_history("unique-needle")
    assert still_there and still_there[0]["session_id"] == "s-alpha"


def test_search_scope_session_and_limit(search_runtime):
    runtime = search_runtime
    runtime.set_session_id("s-a")
    runtime.invoke("searcher", "scoped needle", save=True)
    assert runtime.save_conversation(scope="A") == 0
    runtime.set_session_id("s-b")
    runtime.invoke("searcher", "scoped needle", save=True)
    assert runtime.save_conversation(scope="B") == 0

    scoped_a = runtime.search_conversation_history("needle", scope="A")
    assert {hit["session_id"] for hit in scoped_a} == {"s-a"}
    by_session = runtime.search_conversation_history(
        "needle", session_id="s-b")
    assert {hit["session_id"] for hit in by_session} == {"s-b"}
    both = runtime.search_conversation_history(
        "needle", scope="A", session_id="s-a")
    assert {hit["session_id"] for hit in both} == {"s-a"}
    assert runtime.search_conversation_history(
        "needle", scope="A", session_id="s-b") == []
    assert len(runtime.search_conversation_history("needle", limit=1)) == 1


def test_search_query_is_sanitized(search_runtime):
    runtime = search_runtime
    runtime.set_session_id("s-ops")
    runtime.invoke("searcher", "C++ foo:bar", save=True)
    for query in ["C++", "foo:bar", '"unbalanced', "OR NEAR -"]:
        runtime.search_conversation_history(query)  # must not raise
    assert runtime.search_conversation_history("   ") == []


def test_reindex_is_idempotent(search_runtime):
    runtime = search_runtime
    runtime.set_session_id("s-reindex")
    runtime.invoke("searcher", "reindex needle", save=True)
    assert runtime.reindex_conversation_search() == 0
