"""Runtime-wide and per-agent token quota enforcement over Python FFI."""
import json
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

from par_runtime import PARInvokeError, Runtime


class _QuotaHandler(BaseHTTPRequestHandler):
    calls = 0
    total_tokens = 8
    completion_tokens = 6

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        self.rfile.read(length)
        type(self).calls += 1
        body = json.dumps(
            {
                "model": "quota-mock",
                "choices": [
                    {
                        "message": {"role": "assistant", "content": "ok"},
                        "finish_reason": "stop",
                    }
                ],
                "usage": {
                    "prompt_tokens": max(
                        0, type(self).total_tokens - type(self).completion_tokens
                    ),
                    "completion_tokens": type(self).completion_tokens,
                    "total_tokens": type(self).total_tokens,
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


def _runtime(tmp_path, default_quota):
    server = HTTPServer(("127.0.0.1", 0), _QuotaHandler)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base_url = f"http://127.0.0.1:{server.server_port}"
    config = json.dumps(
        {
            "persistence": ["Sqlite", str(tmp_path / "quota.db")],
            "default_quota": default_quota,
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
    )
    return server, Runtime(config)


def test_runtime_quota_rejects_before_and_after_provider(tmp_path):
    _QuotaHandler.calls = 0
    _QuotaHandler.total_tokens = 8
    _QuotaHandler.completion_tokens = 6
    server, runtime = _runtime(
        tmp_path,
        {
            "max_concurrent_tasks": 4,
            "max_concurrent_tools_per_agent": 2,
            "max_tokens_per_turn": None,
            "max_total_tokens": 5,
        },
    )
    try:
        runtime.register_agent(
            json.dumps(
                {
                    "id": "quota-agent",
                    "system_prompt": "quota test",
                    "model": {"provider": "openai", "model_name": "quota-mock"},
                    "tools": [],
                }
            )
        )
        with pytest.raises(PARInvokeError) as exc:
            runtime.invoke_result("quota-agent", "first")
        assert "Quota_exceeded" in str(exc.value.args[0])

        state = runtime.quota_state()
        assert state["max_total_tokens"] == 5
        assert state["consumed_tokens"] == 8
        assert state["remaining_tokens"] == 0
        assert state["reserved_tokens"] == 0
        assert state["rejected_after_request"] == 1
        assert state["last_rejection"] is not None

        with pytest.raises(PARInvokeError) as exc:
            runtime.invoke_result("quota-agent", "second")
        assert "Quota_exceeded" in str(exc.value.args[0])
        state = runtime.quota_state()
        assert state["rejected_before_request"] == 1
        assert state["rejected_after_request"] == 1
        assert _QuotaHandler.calls == 1
    finally:
        runtime.close()
        server.shutdown()
        server.server_close()


def test_agent_resource_quota_is_inspectable(tmp_path):
    _QuotaHandler.calls = 0
    _QuotaHandler.total_tokens = 4
    _QuotaHandler.completion_tokens = 3
    server, runtime = _runtime(
        tmp_path,
        {
            "max_concurrent_tasks": 4,
            "max_concurrent_tools_per_agent": 2,
            "max_tokens_per_turn": None,
            "max_total_tokens": None,
        },
    )
    try:
        runtime.register_agent(
            json.dumps(
                {
                    "id": "quota-agent",
                    "system_prompt": "quota test",
                    "model": {"provider": "openai", "model_name": "quota-mock"},
                    "tools": [],
                    "resource_quota": {
                        "max_concurrent_tasks": 4,
                        "max_concurrent_tools_per_agent": 2,
                        "max_tokens_per_turn": 2,
                        "max_total_tokens": 5,
                    },
                }
            )
        )
        with pytest.raises(PARInvokeError) as exc:
            runtime.invoke_result("quota-agent", "first")
        assert "Quota_exceeded" in str(exc.value.args[0])
        assert _QuotaHandler.calls == 1

        agent_state = runtime.quota_state("quota-agent")
        assert agent_state["max_tokens_per_turn"] == 2
        assert agent_state["max_total_tokens"] == 5
        assert agent_state["consumed_tokens"] == 4
        assert agent_state["remaining_tokens"] == 1
        assert agent_state["rejected_after_request"] == 1
        assert agent_state["last_rejection"] is not None
        assert agent_state["last_rejection"]["phase"] == ["After_request"]
    finally:
        runtime.close()
        server.shutdown()
        server.server_close()
