"""Durable invokes through Python (PAR-mrr).

The recovery semantics live in the OCaml tests; this file pins the binding:
the durable flag reaches the runtime, the envelope exposes the id, the
checkpoint is removed on success, and the recovery surface is callable and
fails loudly instead of silently doing nothing.
"""

import json
import sqlite3
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

from _http_test_helpers import _config
from par_runtime import PARInvokeError, Runtime


def _mock_provider():
    requests = []

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            requests.append(json.loads(self.rfile.read(length)))
            body = json.dumps({
                "model": "durable-test",
                "choices": [{
                    "message": {"role": "assistant", "content": "done"},
                    "finish_reason": "stop",
                }],
                "usage": {"prompt_tokens": 3, "completion_tokens": 1, "total_tokens": 4},
            }).encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_args):
            pass

    server = HTTPServer(("127.0.0.1", 0), Handler)
    worker = threading.Thread(target=server.serve_forever, daemon=True)
    worker.start()
    return server, worker, requests


def _agent():
    return json.dumps({
        "id": "durable",
        "system_prompt": "Durability fixture.",
        "model": {"provider": "openai", "model_name": "durable-test", "temperature": 0.0},
        "tools": [],
    })


def _config_with_db(tmp_path, base_url):
    config = json.loads(_config(base_url))
    config["persistence"] = ["Sqlite", str(tmp_path / "durable.db")]
    return json.dumps(config)


@pytest.fixture
def durable_runtime(tmp_path):
    server, worker, _requests = _mock_provider()
    try:
        base_url = f"http://127.0.0.1:{server.server_port}/v1"
        with Runtime(_config_with_db(tmp_path, base_url)) as runtime:
            runtime.register_agent(_agent())
            yield runtime, tmp_path / "durable.db"
    finally:
        server.shutdown()
        worker.join(timeout=5)
        server.server_close()


def test_named_run_returns_its_id_and_leaves_no_checkpoint(durable_runtime):
    runtime, db_path = durable_runtime
    envelope = json.loads(runtime.invoke("durable", "hi", invoke_id="py-run-1"))
    assert envelope["status"] == "ok"
    assert envelope["invoke_id"] == "py-run-1"

    with sqlite3.connect(db_path) as conn:
        rows = conn.execute("SELECT COUNT(*) FROM invoke_checkpoints").fetchone()[0]
    assert rows == 0, "a successful run must not leave an in-flight row"


def test_durable_flag_mints_an_id(durable_runtime):
    runtime, _db_path = durable_runtime
    envelope = json.loads(runtime.invoke("durable", "hi", durable=True))
    assert envelope["status"] == "ok"
    assert isinstance(envelope["invoke_id"], str) and envelope["invoke_id"]


def test_orphan_listing_and_recovery_refusals(durable_runtime):
    runtime, _db_path = durable_runtime
    assert runtime.list_orphaned_invokes() == []
    # Nothing was rehydrated at startup, so recovery must refuse rather than
    # resume an arbitrary id.
    with pytest.raises(PARInvokeError, match="not recorded as an orphan"):
        runtime.recover_invoke("never-existed")


def test_non_durable_envelope_has_no_id(durable_runtime):
    runtime, _db_path = durable_runtime
    envelope = json.loads(runtime.invoke("durable", "hi"))
    assert envelope["status"] == "ok"
    assert envelope["invoke_id"] is None


def _count_conversations(db_path):
    with sqlite3.connect(db_path) as conn:
        return conn.execute("SELECT COUNT(*) FROM conversations").fetchone()[0]


def _latest_session(db_path):
    with sqlite3.connect(db_path) as conn:
        row = conn.execute(
            "SELECT session_id FROM conversations ORDER BY updated_at DESC LIMIT 1"
        ).fetchone()
    return row[0] if row else None


def test_durable_invoke_honors_save_and_update_current(durable_runtime):
    runtime, db_path = durable_runtime
    envelope = json.loads(runtime.invoke(
        "durable", "hi", durable=True, save=True, update_current=False))
    assert envelope["status"] == "ok"
    assert _count_conversations(db_path) == 1
    saved_session = _latest_session(db_path)
    # update_current=False leaves the runtime's current session unset, so the
    # lazy getter mints an id instead of returning the saved one.
    assert runtime.get_session_id() != saved_session


def test_durable_invoke_update_current_defaults_true(durable_runtime):
    runtime, db_path = durable_runtime
    json.loads(runtime.invoke("durable", "hi", durable=True, save=True))
    assert runtime.get_session_id() == _latest_session(db_path)


def _seed_orphan(db_path, invoke_id, session_id, *, updated_at=1.0):
    state = {
        "invoke_id": invoke_id,
        "agent_id": "durable",
        "session_id": session_id,
        "schema_version": 1,
        "iteration": 0,
        "elapsed": 0.0,
        "enable_handoff": False,
        "tool_names": [],
        "conversation": {"messages": [], "metadata": []},
        "updated_at": updated_at,
    }
    with sqlite3.connect(db_path) as conn:
        conn.execute(
            "INSERT INTO invoke_checkpoints (invoke_id, state_json, updated_at) "
            "VALUES (?, ?, ?)",
            (invoke_id, json.dumps(state), updated_at),
        )


def test_recover_invoke_honors_save_and_update_current(tmp_path):
    server, worker, _requests = _mock_provider()
    db_path = tmp_path / "durable.db"
    try:
        base_url = f"http://127.0.0.1:{server.server_port}/v1"
        config = _config_with_db(tmp_path, base_url)
        # The first open creates the schema. Close it before seeding so the row
        # exists when the runtime that will recover it starts.
        with Runtime(config) as setup:
            setup.register_agent(_agent())
        _seed_orphan(db_path, "py-orphan-1", "recovered-session")
        with Runtime(config) as runtime:
            runtime.register_agent(_agent())
            assert runtime.list_orphaned_invokes() == [
                {"invoke_id": "py-orphan-1", "agent_id": "durable"}]
            envelope = json.loads(runtime.recover_invoke(
                "py-orphan-1", save=True, update_current=False))
            assert envelope["status"] == "ok"
            assert _count_conversations(db_path) == 1
            assert _latest_session(db_path) == "recovered-session"
            assert runtime.get_session_id() != "recovered-session"
    finally:
        server.shutdown()
        worker.join(timeout=5)
        server.server_close()


def test_orphan_infos_inspect_restore_and_discard(tmp_path):
    server, worker, _requests = _mock_provider()
    db_path = tmp_path / "durable.db"
    try:
        base_url = f"http://127.0.0.1:{server.server_port}/v1"
        config = _config_with_db(tmp_path, base_url)
        with Runtime(config) as setup:
            setup.register_agent(_agent())
        _seed_orphan(db_path, "py-older", "sess-older", updated_at=1.0)
        _seed_orphan(db_path, "py-newer", "sess-newer", updated_at=2.0)
        with Runtime(config) as runtime:
            runtime.register_agent(_agent())
            infos = runtime.list_orphaned_invoke_infos()
            assert [i["invoke_id"] for i in infos] == ["py-newer", "py-older"]
            assert infos[0]["session_id"] == "sess-newer"
            assert infos[0]["updated_at"] == 2.0
            assert infos[0]["message_count"] == 0
            assert infos[0]["status"] == "interrupted"
            assert infos[0]["pending_approval"] is None

            inspection = runtime.inspect_orphaned_invoke("py-newer")
            assert inspection["info"]["invoke_id"] == "py-newer"
            assert inspection["conversation"]["messages"] == []
            # Inspect does not consume: both orphans are still listed.
            assert len(runtime.list_orphaned_invokes()) == 2

            restored = runtime.restore_orphaned_invoke("py-newer")
            assert restored["info"]["invoke_id"] == "py-newer"
            assert [i["invoke_id"] for i in runtime.list_orphaned_invoke_infos()] == [
                "py-older"]
            # A restored run cannot be recovered or inspected again.
            with pytest.raises(PARInvokeError):
                runtime.recover_invoke("py-newer")
            with pytest.raises(PARInvokeError):
                runtime.inspect_orphaned_invoke("py-newer")

            runtime.discard_orphaned_invoke("py-older")
            assert runtime.list_orphaned_invokes() == []
            assert runtime.list_orphaned_invoke_infos() == []

            with pytest.raises(ValueError):
                runtime.recover_invoke("py-older", on_cancel="bogus")
    finally:
        server.shutdown()
        worker.join(timeout=5)
        server.server_close()
