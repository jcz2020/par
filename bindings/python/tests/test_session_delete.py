"""Public Runtime.delete_session API and deleted-session fail-closed behavior."""
import json
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

from par_runtime import Runtime


def _start_provider():
    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            self.rfile.read(length)
            body = json.dumps(
                {
                    "model": "delete-test",
                    "choices": [
                        {
                            "message": {"role": "assistant", "content": "hello"},
                            "finish_reason": "stop",
                        }
                    ],
                    "usage": {
                        "prompt_tokens": 1,
                        "completion_tokens": 1,
                        "total_tokens": 2,
                    },
                }
            ).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args):
            pass

    server = HTTPServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server, f"http://127.0.0.1:{server.server_address[1]}"


def test_delete_session_is_atomic_and_blocks_recreation(tmp_path):
    server, base_url = _start_provider()
    config = {
        "persistence": ["Sqlite", str(tmp_path / "sessions.db")],
        "llm_providers": [
            [
                "default",
                [
                    "Openai",
                    {
                        "api_key": "sk-test",
                        "base_url": base_url,
                        "organization": None,
                        "embedding_model": None,
                    },
                ],
            ]
        ],
    }
    session_id = "python-delete-session"
    try:
        with Runtime(json.dumps(config)) as runtime:
            runtime.register_agent(
                json.dumps(
                    {
                        "id": "delete-agent",
                        "system_prompt": "delete fixture",
                        "model": {
                            "provider": "openai",
                            "model_name": "delete-test",
                        },
                        "tools": [],
                    }
                )
            )
            runtime.set_session_id(session_id)
            runtime.invoke("delete-agent", "remember this session")
            assert runtime.save_conversation() == 0
            assert any(
                row["session_id"] == session_id
                for row in runtime.list_conversations()
            )
            time.sleep(0.2)

            deleted = runtime.delete_session(session_id)
            assert deleted["session_id"] == session_id
            assert deleted["conversation_deleted"] is True
            assert deleted["conversation_messages_deleted"] >= 1
            assert deleted["events_deleted"] >= 1
            assert runtime.load_conversation(session_id) is None
            assert all(
                row["session_id"] != session_id
                for row in runtime.list_conversations()
            )
            assert runtime.search_conversation_history(
                "remember", session_id=session_id
            ) == []

            runtime.set_session_id(session_id)
            runtime.invoke("delete-agent", "try to recreate")
            assert runtime.load_conversation(session_id) is None
            assert runtime.save_conversation() != 0
            assert runtime.load_conversation(session_id) is None
            again = runtime.delete_session(session_id)
            assert again["conversation_deleted"] is False
            assert again["conversation_messages_deleted"] == 0
    finally:
        server.shutdown()
        server.server_close()
