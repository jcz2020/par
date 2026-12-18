"""End-to-end workflow contract tests through the Python FFI."""

import json
import sqlite3
import threading
import time
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pytest

from par_runtime import (
    PARWorkflowError,
    Runtime,
    WorkflowRunDefinition,
    WorkflowRunDefinitionInfo,
    WorkflowStatus,
)


def _config(db_path=":memory:", llm_providers=None):
    return json.dumps(
        {
            "persistence": ["Sqlite", str(db_path)],
            "default_quota": {
                "max_concurrent_tasks": 4,
                "max_concurrent_tools_per_agent": 2,
            },
            "llm_providers": llm_providers or [],
        }
    )


def _runtime_with_echo(db_path=":memory:"):
    runtime = Runtime(_config(db_path))
    runtime.register_tool_with_handler(
        "echo",
        "Echo",
        '{"type":"object"}',
        lambda input_json: input_json,
    )
    runtime.register_agent(
        json.dumps(
            {
                "id": "workflow-agent",
                "system_prompt": "unused",
                "model": {"provider": "openai", "model_name": "unused"},
                "tools": [
                    {
                        "name": "echo",
                        "description": "Echo",
                        "input_schema": {"type": "object"},
                    }
                ],
            }
        )
    )
    return runtime


def _workflow(
    steps,
    *,
    workflow_id="python-workflow",
    version=1,
    variables=None,
    failure_policy="Fail_fast",
    parallel_limit=2,
    timeout=5.0,
):
    return json.dumps(
        {
            "id": workflow_id,
            "name": "Python workflow",
            "version": version,
            "steps": steps,
            "variables": variables or [],
            "failure_policy": failure_policy,
            "parallel_limit": parallel_limit,
            "timeout": timeout,
        }
    )


def _run_id(envelope: str) -> str:
    parsed = json.loads(envelope)
    assert parsed["status"] == "ok"
    return parsed["workflow_run_id"]


def test_workflow_status_is_real_and_typed():
    with _runtime_with_echo() as runtime:
        run_id = _run_id(
            runtime.submit_workflow(
                _workflow(
                    [
                        "Tool_call",
                        {"tool_name": "echo", "input": {"message": "hello"}},
                    ]
                )
            )
        )
        raw = runtime.workflow_status(run_id)
        assert raw["run_id"] == run_id
        assert raw["status"] == "completed"
        assert raw["workflow_id"] == "python-workflow"
        assert raw["workflow_version"] == 1
        assert raw["state"][0] == "Wf_completed"

        typed = runtime.workflow_status_result(run_id)
        assert isinstance(typed, WorkflowStatus)
        assert typed.status == "completed"
        assert typed.workflow_id == "python-workflow"


def test_async_submit_and_terminal_cancel():
    with _runtime_with_echo() as runtime:
        run_id = _run_id(
            runtime.submit_workflow_async(
                _workflow(["Sequential", []])
            )
        )
        deadline = time.monotonic() + 2.0
        state = runtime.workflow_status(run_id)
        while state["status"] in {"pending", "running"} and time.monotonic() < deadline:
            time.sleep(0.01)
            state = runtime.workflow_status(run_id)
        assert state["status"] == "completed"
        with pytest.raises(PARWorkflowError):
            runtime.workflow_cancel(run_id)


def test_strict_parse_preserves_failure_policy():
    with _runtime_with_echo() as runtime:
        with pytest.raises(PARWorkflowError, match="steps is required"):
            runtime.submit_workflow(
                json.dumps(
                    {
                        "id": "no-steps",
                        "name": "missing steps",
                    }
                )
            )
        with pytest.raises(PARWorkflowError, match="steps"):
            runtime.submit_workflow(
                _workflow(["Not_a_step", {}])
            )
        with pytest.raises(PARWorkflowError, match="timeout"):
            runtime.submit_workflow(
                _workflow(["Sequential", []], timeout=0)
            )

        run_id = _run_id(
            runtime.submit_workflow(
                _workflow(
                    [
                        "Sequential",
                        [
                            ["Tool_call", {"tool_name": "missing", "input": {}}],
                            ["Tool_call", {"tool_name": "echo", "input": {"ok": True}}],
                        ],
                    ],
                    failure_policy="Continue_on_failure",
                )
            )
        )
        state = runtime.workflow_status(run_id)
        assert state["status"] == "completed"
        assert state["state"][0] == "Wf_completed"


def test_recover_unknown_run_errors():
    with _runtime_with_echo() as runtime:
        with pytest.raises(PARWorkflowError):
            runtime.recover_workflow("does-not-exist")
        with pytest.raises(PARWorkflowError):
            runtime.resume_workflow("does-not-exist")


def test_definitions_are_immutable_and_versioned():
    with _runtime_with_echo() as runtime:
        run_id = _run_id(
            runtime.submit_workflow(
                _workflow(
                    ["Sequential", []],
                    workflow_id="immutable-workflow",
                    version=1,
                )
            )
        )
        state = runtime.workflow_status(run_id)
        assert state["workflow_id"] == "immutable-workflow"
        assert state["workflow_version"] == 1

        with pytest.raises(PARWorkflowError, match="different content"):
            runtime.submit_workflow(
                _workflow(
                    ["Sequential", [["Tool_call", {"tool_name": "echo", "input": {}}]]],
                    workflow_id="immutable-workflow",
                    version=1,
                )
            )

        v2_run = _run_id(
            runtime.submit_workflow(
                _workflow(
                    ["Sequential", []],
                    workflow_id="immutable-workflow",
                    version=2,
                )
            )
        )
        assert runtime.workflow_status(v2_run)["workflow_version"] == 2


def test_workflow_definition_management_api():
    with _runtime_with_echo() as runtime:
        assert runtime.get_workflow_definition("managed", 3) is None
        with pytest.raises(PARWorkflowError):
            runtime.register_workflow("{not-json")
        definition = WorkflowRunDefinition(
            id="managed",
            name="Managed workflow",
            version=3,
            steps=["Sequential", []],
            variables=[("answer", 42)],
            failure_policy="Continue_on_failure",
            parallel_limit=2,
            timeout=30.0,
        )
        runtime.register_workflow(definition)

        loaded = runtime.get_workflow_definition("managed", 3)
        assert isinstance(loaded, WorkflowRunDefinition)
        assert loaded == definition

        listed = runtime.list_workflow_definitions()
        assert all(
            isinstance(item, WorkflowRunDefinitionInfo) for item in listed
        )
        entry = next(
            item
            for item in listed
            if item.id == "managed" and item.version == 3
        )
        assert entry.name == "Managed workflow"
        assert entry.deprecated is False

        with pytest.raises(PARWorkflowError):
            runtime.register_workflow(definition)

        runtime.deprecate_workflow("managed", 3, deprecated=True)
        entry = next(
            item
            for item in runtime.list_workflow_definitions()
            if item.id == "managed" and item.version == 3
        )
        assert entry.deprecated is True

        runtime.deprecate_workflow("managed", 3, deprecated=False)
        entry = next(
            item
            for item in runtime.list_workflow_definitions()
            if item.id == "managed" and item.version == 3
        )
        assert entry.deprecated is False

        runtime.unregister_workflow("managed", 3)
        assert runtime.get_workflow_definition("managed", 3) is None
        assert all(
            not (item.id == "managed" and item.version == 3)
            for item in runtime.list_workflow_definitions()
        )
        with pytest.raises(PARWorkflowError):
            runtime.unregister_workflow("managed", 3)
        with pytest.raises(PARWorkflowError):
            runtime.deprecate_workflow("managed", 3)


def test_map_reduce_collect_all_reports_indexed_results():
    with _runtime_with_echo() as runtime:
        variables = {"items": ["a", "b"]}
        success_run = _run_id(
            runtime.submit_workflow(
                _workflow(
                    [
                        "Map_reduce",
                        {
                            "over": "items",
                            "step": [
                                "Tool_call",
                                {"tool_name": "echo", "input": "{{items}}"},
                            ],
                            "reduce": ["Collect_all"],
                        },
                    ],
                    workflow_id="map-success",
                    variables=variables,
                )
            )
        )
        success = runtime.workflow_status(success_run)
        assert success["state"][0] == "Wf_completed"
        outputs = success["state"][1]["outputs"]
        assert outputs[0][0] == "result"
        assert outputs[0][1] == [
            {"index": 0, "status": "ok", "value": "a"},
            {"index": 1, "status": "ok", "value": "b"},
        ]

        failed_run = _run_id(
            runtime.submit_workflow(
                _workflow(
                    [
                        "Map_reduce",
                        {
                            "over": "items",
                            "step": [
                                "Tool_call",
                                {"tool_name": "missing", "input": {}},
                            ],
                            "reduce": ["Collect_all"],
                        },
                    ],
                    workflow_id="map-error",
                    variables=variables,
                )
            )
        )
        failed = runtime.workflow_status(failed_run)
        assert failed["state"][0] == "Wf_completed"
        items = failed["state"][1]["outputs"][0][1]
        assert [item["index"] for item in items] == [0, 1]
        assert [item["status"] for item in items] == ["error", "error"]
        assert items[0]["error"][0] == "Invalid_input"


def test_malformed_definitions_are_rejected_atomically():
    with _runtime_with_echo() as runtime:
        malformed = [
            _workflow(
                ["Sequential", [["Tool_call", {"tool_name": "", "input": {}}]]],
                workflow_id="reusable-definition",
            ),
            _workflow(
                ["Map_reduce", {"over": "", "step": ["Sequential", []], "reduce": ["Collect_all"]}],
                workflow_id="reusable-definition",
            ),
            _workflow(
                ["Human_approval", {"prompt_template": "x", "timeout": 0, "allowed_roles": []}],
                workflow_id="reusable-definition",
            ),
            _workflow(
                ["With_timeout", {"timeout": 0, "step": ["Sequential", []]}],
                workflow_id="reusable-definition",
            ),
            _workflow(
                ["Sequential", []],
                workflow_id="bad-vars",
                variables=[["a", 1], ["a", 2]],
            ),
            _workflow(
                ["Sequential", []],
                workflow_id="bad-limit",
                parallel_limit=0,
            ),
        ]
        for definition in malformed:
            with pytest.raises(PARWorkflowError):
                runtime.submit_workflow(definition)

        run_id = _run_id(
            runtime.submit_workflow(
                _workflow(["Sequential", []], workflow_id="reusable-definition")
            )
        )
        assert runtime.workflow_status(run_id)["status"] == "completed"


def test_approve_and_resume_workflow():
    approval = [
        "Human_approval",
        {
            "prompt_template": "approve?",
            "timeout": 60.0,
            "allowed_roles": ["admin"],
        },
    ]
    echo = ["Tool_call", {"tool_name": "echo", "input": {"ok": True}}]
    with _runtime_with_echo() as runtime:
        approved_run = _run_id(
            runtime.submit_workflow(
                _workflow(
                    ["Sequential", [approval, echo]],
                    workflow_id="approve-workflow",
                )
            )
        )
        assert runtime.workflow_status(approved_run)["status"] == "suspended"
        with pytest.raises(PARWorkflowError):
            runtime.approve_workflow(approved_run, "not-admin")
        runtime.approve_workflow(approved_run, "admin")
        assert runtime.workflow_status(approved_run)["status"] == "completed"

        resumed_run = _run_id(
            runtime.submit_workflow(
                _workflow(
                    ["Sequential", [approval, echo]],
                    workflow_id="resume-workflow",
                )
            )
        )
        persisted = json.loads(runtime.resume_workflow(resumed_run))
        assert persisted["status"] == "ok"
        assert runtime.workflow_status(resumed_run)["status"] == "completed"


@pytest.mark.parametrize(
    ("workflow_timeout", "approval_timeout"),
    [(0.05, 10.0), (10.0, 0.05)],
)
def test_suspended_workflow_honors_earliest_deadline(
    workflow_timeout, approval_timeout
):
    with _runtime_with_echo() as runtime:
        run_id = _run_id(
            runtime.submit_workflow(
                _workflow(
                    [
                        "Human_approval",
                        {
                            "prompt_template": "approve?",
                            "timeout": approval_timeout,
                            "allowed_roles": [],
                        },
                    ],
                    workflow_id=(
                        f"suspended-{workflow_timeout}-{approval_timeout}"
                    ),
                    timeout=workflow_timeout,
                )
            )
        )
        assert runtime.workflow_status(run_id)["status"] == "suspended"
        deadline = time.monotonic() + 2.0
        state = runtime.workflow_status(run_id)
        while state["status"] == "suspended" and time.monotonic() < deadline:
            time.sleep(0.01)
            state = runtime.workflow_status(run_id)
        assert state["status"] == "failed"
        assert state["state"] == ["Wf_failed", ["Timeout"]]


def test_recover_suspended_checkpoint_after_restart(tmp_path):
    db_path = tmp_path / "workflow-recovery.db"
    definition = _workflow(
        [
            "Sequential",
            [
                [
                    "Human_approval",
                    {
                        "prompt_template": "approve?",
                        "timeout": 60.0,
                        "allowed_roles": ["admin"],
                    },
                ],
                ["Tool_call", {"tool_name": "echo", "input": {"resumed": True}}],
            ],
        ],
        workflow_id="recover-workflow",
        version=3,
    )

    with _runtime_with_echo(db_path) as runtime:
        run_id = _run_id(runtime.submit_workflow(definition))
        assert runtime.workflow_status(run_id)["status"] == "suspended"

    with sqlite3.connect(db_path) as conn:
        conn.execute(
            "UPDATE workflow_states SET status = 'running' WHERE id = ?",
            (run_id,),
        )

    with _runtime_with_echo(db_path) as runtime:
        state = runtime.workflow_status(run_id)
        assert state["status"] == "running"
        assert state["workflow_id"] == "recover-workflow"
        assert state["workflow_version"] == 3
        recovered = json.loads(runtime.recover_workflow(run_id))
        assert recovered["status"] == "ok"
        assert runtime.workflow_status(run_id)["status"] == "completed"


@contextmanager
def _delayed_llm_runtime():
    started = threading.Event()

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            self.rfile.read(length)
            started.set()
            time.sleep(2.5)
            body = json.dumps(
                {
                    "model": "delayed",
                    "choices": [
                        {
                            "message": {"role": "assistant", "content": "late"},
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
            try:
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            except OSError:
                pass

        def log_message(self, *_args):
            pass

    class Server(ThreadingHTTPServer):
        daemon_threads = True
        block_on_close = False

    server = Server(("127.0.0.1", 0), Handler)
    worker = threading.Thread(target=server.serve_forever, daemon=True)
    worker.start()
    base_url = f"http://127.0.0.1:{server.server_port}/v1"
    config = json.loads(
        _config(
            llm_providers=[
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
            ]
        )
    )
    runtime = Runtime(json.dumps(config))
    runtime.register_agent(
        json.dumps(
            {
                "id": "slow-agent",
                "system_prompt": "slow provider",
                "model": {"provider": "openai", "model_name": "delayed"},
                "tools": [],
            }
        )
    )
    try:
        yield runtime, started
    finally:
        runtime.close()
        server.shutdown()
        server.server_close()
        worker.join(timeout=1.0)


def test_timeout_and_cancel_interrupt_delayed_llm():
    slow_step = ["Agent_call", {"agent_id": "slow-agent", "prompt_template": "hi"}]
    with _delayed_llm_runtime() as (runtime, started):
        began = time.monotonic()
        timed_out_run = _run_id(
            runtime.submit_workflow(
                _workflow(
                    slow_step,
                    workflow_id="timeout-workflow",
                    timeout=0.15,
                )
            )
        )
        assert time.monotonic() - began < 2.0
        assert started.wait(5.0)
        state = runtime.workflow_status(timed_out_run)
        assert state["status"] == "failed"
        assert state["state"] == ["Wf_failed", ["Timeout"]]

        started.clear()
        cancelled_run = _run_id(
            runtime.submit_workflow_async(
                _workflow(
                    slow_step,
                    workflow_id="cancel-workflow",
                    timeout=10.0,
                )
            )
        )
        assert started.wait(5.0)
        live = runtime.workflow_status(cancelled_run)
        assert live["status"] == "running"
        began = time.monotonic()
        runtime.workflow_cancel(cancelled_run)
        assert time.monotonic() - began < 1.0

        deadline = time.monotonic() + 1.0
        state = runtime.workflow_status(cancelled_run)
        while state["status"] == "running" and time.monotonic() < deadline:
            time.sleep(0.01)
            state = runtime.workflow_status(cancelled_run)
        assert state["status"] == "failed"
        assert state["state"] == [
            "Wf_failed",
            ["Cancelled", ["User_cancelled"]],
        ]

        started.clear()
        queued_run = _run_id(
            runtime.submit_workflow_async(
                _workflow(
                    slow_step,
                    workflow_id="cancel-before-start-workflow",
                    timeout=10.0,
                )
            )
        )
        runtime.workflow_cancel(queued_run)
        deadline = time.monotonic() + 1.0
        queued_state = runtime.workflow_status(queued_run)
        while queued_state["status"] == "running" and time.monotonic() < deadline:
            time.sleep(0.01)
            queued_state = runtime.workflow_status(queued_run)
        assert queued_state["state"] == [
            "Wf_failed",
            ["Cancelled", ["User_cancelled"]],
        ]
