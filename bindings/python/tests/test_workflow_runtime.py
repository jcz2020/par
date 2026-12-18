"""End-to-end tests for durable workflow instances through Python FFI."""

import json
import time

import pytest

from par_runtime import (
    PARWorkflowError,
    Runtime,
    WorkflowDefinition,
    WorkflowDefinitionInfo,
    WorkflowInstance,
    WorkflowStore,
    WorkflowTransition,
    WorkflowTransitionAction,
)


def _config(db_path: str = ":memory:") -> str:
    return json.dumps(
        {
            "persistence": ["Sqlite", db_path],
            "default_quota": {
                "max_concurrent_tasks": 4,
                "max_concurrent_tools_per_agent": 2,
            },
            "llm_providers": [],
        }
    )


def _wait_for_phase(
    runtime: Runtime, instance_id: str, phase: str, timeout: float = 3.0
) -> WorkflowStore:
    deadline = time.monotonic() + timeout
    store = runtime.get_workflow_instance(instance_id)
    while store.instance.phase != phase and time.monotonic() < deadline:
        time.sleep(0.01)
        store = runtime.get_workflow_instance(instance_id)
    assert store.instance.phase == phase
    return store


def test_commands_order_idempotency_and_typed_store():
    with Runtime(_config()) as runtime:
        runtime.register_tool_with_handler(
            "write_state",
            "Write state",
            '{"type":"object"}',
            lambda _input: json.dumps({"count": 1, "status": "running"}),
        )
        definition = WorkflowDefinition(
            id="counter",
            name="Counter",
            transitions=[
                WorkflowTransition(
                    name="increment",
                    event_name="increment",
                    action=WorkflowTransitionAction(
                        step=[
                            "Tool_call",
                            {"tool_name": "write_state", "input": {}},
                        ]
                    ),
                )
            ],
        )
        info = runtime.register_workflow_definition(definition)
        assert isinstance(info, WorkflowDefinitionInfo)
        assert info.version == 1
        assert info.transition_count == 1
        assert runtime.workflow_definitions() == [info]
        assert (
            runtime.get_registered_workflow_definition("counter", 1)
            == definition
        )

        instance = runtime.create_workflow_instance(
            "counter",
            1,
            {"count": 0, "status": "new"},
            business_key="order-1",
        )
        assert isinstance(instance, WorkflowInstance)
        first, duplicate = runtime.send_workflow_command(
            instance.instance_id,
            "increment",
            {},
            idempotency_key="command-1",
        )
        again, duplicate_again = runtime.send_workflow_command(
            instance.instance_id,
            "increment",
            {},
            idempotency_key="command-1",
        )
        assert duplicate is False
        assert duplicate_again is True
        assert first.command_id == again.command_id
        assert first.status == "Command_pending"

        store = runtime.run_workflow_instance(instance.instance_id)
        assert isinstance(store, WorkflowStore)
        assert store.instance.state == {"count": 1, "status": "running"}
        assert store.instance.state_version == 2
        assert store.commands[0].status == "Command_applied"
        assert store.audits[-1].kind == "attempt_finished"
        assert runtime.workflow_instances(
            business_key="order-1", state={"status": "running"}
        )

        with pytest.raises(PARWorkflowError):
            runtime.create_workflow_instance(
                "counter",
                1,
                {"count": 0},
                business_key="order-1",
            )


def test_await_event_and_timer_survive_runtime_restart(tmp_path):
    db_path = str(tmp_path / "workflow.db")
    definition = WorkflowDefinition(
        id="payment",
        name="Payment",
        initial_step=[
            "Sequential",
            [
                [
                    "Await_event",
                    {
                        "event_name": "paid",
                        "timeout": 60.0,
                        "result_var": "payment",
                    },
                ],
                ["Tool_call", {"tool_name": "finish", "input": None}],
            ],
        ],
    )
    with Runtime(_config(db_path)) as runtime:
        runtime.register_tool_with_handler(
            "finish",
            "Finish",
            '{"type":"object"}',
            lambda _input: json.dumps({"count": 9, "status": "done"}),
        )
        runtime.register_workflow_definition(definition)
        instance = runtime.create_workflow_instance(
            "payment", 1, {"count": 0, "status": "waiting"}
        )
        waiting = runtime.run_workflow_instance(instance.instance_id)
        assert waiting.instance.phase == "Instance_waiting"
        assert waiting.instance.wait is not None
        assert waiting.instance.wait.kind == "Wait_for_event"
        assert waiting.timers

    with Runtime(_config(db_path)) as runtime:
        runtime.register_tool_with_handler(
            "finish",
            "Finish",
            '{"type":"object"}',
            lambda _input: json.dumps({"count": 9, "status": "done"}),
        )
        runtime.register_workflow_definition(definition)
        event, duplicate = runtime.send_workflow_event(
            instance.instance_id,
            "paid",
            {"amount": 42},
            idempotency_key="payment-event",
        )
        _, duplicate_again = runtime.send_workflow_event(
            instance.instance_id,
            "paid",
            {"amount": 42},
            idempotency_key="payment-event",
        )
        assert event.status == "Inbox_pending"
        assert duplicate is False
        assert duplicate_again is True
        completed = runtime.run_workflow_instance(instance.instance_id)
        assert completed.instance.phase == "Instance_completed"
        assert completed.instance.state == {"count": 9, "status": "done"}
        assert completed.inbox[0].status == "Inbox_consumed"
        assert len(completed.attempts) == 2


def test_approval_control_and_async_run():
    with Runtime(_config()) as runtime:
        runtime.register_workflow_definition(
            WorkflowDefinition(
                id="approval",
                name="Approval",
                initial_step=[
                    "Human_approval",
                    {
                        "prompt_template": "approve",
                        "timeout": 60.0,
                        "allowed_roles": ["admin"],
                    },
                ],
            )
        )
        instance = runtime.create_workflow_instance(
            "approval", 1, {"status": "pending"}
        )
        suspended = runtime.run_workflow_instance(instance.instance_id)
        assert suspended.instance.phase == "Instance_suspended"
        runtime.approve_workflow_instance(instance.instance_id, "alice")
        approved = runtime.run_workflow_instance(instance.instance_id)
        assert approved.instance.phase == "Instance_completed"

        runtime.register_workflow_definition(
            WorkflowDefinition(id="empty", name="Empty")
        )
        async_instance = runtime.create_workflow_instance(
            "empty", 1, {"status": "new"}
        )
        runtime.run_workflow_instance_async(async_instance.instance_id)
        done = _wait_for_phase(
            runtime, async_instance.instance_id, "Instance_completed"
        )
        assert done.instance.state_version == 1


def test_definition_and_state_migration():
    with Runtime(_config()) as runtime:
        v1 = WorkflowDefinition(id="migrate", name="Migrate", version=1)
        v2 = WorkflowDefinition(
            id="migrate",
            name="Migrate v2",
            version=2,
            state_schema_version=2,
        )
        runtime.register_workflow_definition(v1)
        runtime.register_workflow_definition(v2)
        instance = runtime.create_workflow_instance(
            "migrate", 1, {"count": 5}, state_schema_version=1
        )
        migrated = runtime.migrate_workflow_instance(
            instance.instance_id,
            2,
            state={"count": 15},
        )
        assert migrated.instance.definition_version == 2
        assert migrated.instance.state_schema_version == 2
        assert migrated.instance.state == {"count": 15}

        with pytest.raises(PARWorkflowError):
            runtime.register_workflow_definition(
                WorkflowDefinition(
                    id="migrate", name="Changed", version=1
                )
            )

        before = runtime.get_workflow_instance(instance.instance_id)
        with pytest.raises(PARWorkflowError):
            runtime.migrate_workflow_instance(
                instance.instance_id,
                99,
                state={"count": 99},
            )
        after = runtime.get_workflow_instance(instance.instance_id)
        assert after == before


def test_definition_lookup_and_control_errors():
    with Runtime(_config()) as runtime:
        definition = WorkflowDefinition(
            id="lookup-wait",
            name="Lookup wait",
            initial_step=[
                "Await_event",
                {
                    "event_name": "go",
                    "timeout": 60.0,
                    "result_var": "go",
                },
            ],
        )
        info = runtime.register_workflow_definition(definition)
        assert info == WorkflowDefinitionInfo(
            id="lookup-wait",
            name="Lookup wait",
            version=1,
            state_schema_version=1,
            transition_count=0,
        )
        with pytest.raises(PARWorkflowError):
            runtime.register_workflow_definition("{not-json")
        loaded = runtime.get_registered_workflow_definition("lookup-wait", 1)
        assert isinstance(loaded, WorkflowDefinition)
        assert loaded == definition
        assert runtime.get_registered_workflow_definition("missing", 1) is None

        with pytest.raises(PARWorkflowError):
            runtime.get_workflow_instance("missing")
        with pytest.raises(PARWorkflowError):
            runtime.run_workflow_instance("missing")
        with pytest.raises(PARWorkflowError):
            runtime.create_workflow_instance(
                "lookup-wait", 99, {"status": "new"}
            )

        instance = runtime.create_workflow_instance(
            "lookup-wait",
            1,
            {"status": "waiting"},
            business_key="lookup-business",
        )
        waiting = runtime.run_workflow_instance(instance.instance_id)
        assert waiting.instance.phase == "Instance_waiting"
        matches = runtime.workflow_instances(
            business_key="lookup-business",
            definition_id="lookup-wait",
            definition_version=1,
            phase="waiting",
            limit=1,
        )
        assert [item.instance.instance_id for item in matches] == [
            instance.instance_id
        ]
        resumed_command = runtime.resume_workflow_instance(instance.instance_id)
        assert resumed_command.status == "Command_pending"
        resumed = runtime.run_workflow_instance(instance.instance_id)
        assert resumed.instance.phase == "Instance_completed"

        cancelled_instance = runtime.create_workflow_instance(
            "lookup-wait", 1, {"status": "cancelled"}
        )
        runtime.run_workflow_instance(cancelled_instance.instance_id)
        runtime.cancel_workflow_instance(
            cancelled_instance.instance_id, reason="operator"
        )
        cancelled = runtime.run_workflow_instance(
            cancelled_instance.instance_id
        )
        assert cancelled.instance.phase == "Instance_cancelled"
        assert cancelled.instance.last_error == [
            "Cancelled",
            ["Guard_cancelled", "operator"],
        ]

        terminated_instance = runtime.create_workflow_instance(
            "lookup-wait", 1, {"status": "terminated"}
        )
        runtime.run_workflow_instance(terminated_instance.instance_id)
        runtime.terminate_workflow_instance(
            terminated_instance.instance_id, reason="operator"
        )
        terminated = runtime.run_workflow_instance(
            terminated_instance.instance_id
        )
        assert terminated.instance.phase == "Instance_failed"

        runtime.register_workflow_definition(
            WorkflowDefinition(
                id="reject-approval",
                name="Reject approval",
                initial_step=[
                    "Human_approval",
                    {
                        "prompt_template": "approve",
                        "timeout": 60.0,
                        "allowed_roles": ["admin"],
                    },
                ],
            )
        )
        approval = runtime.create_workflow_instance(
            "reject-approval", 1, {"status": "pending"}
        )
        suspended = runtime.run_workflow_instance(approval.instance_id)
        assert suspended.instance.phase == "Instance_suspended"
        runtime.reject_workflow_instance_approval(
            approval.instance_id, "alice", "not allowed"
        )
        rejected = runtime.run_workflow_instance(approval.instance_id)
        assert rejected.instance.phase == "Instance_failed"


def test_manual_retry_command_and_unknown_command_error():
    with Runtime(_config()) as runtime:
        runtime.register_workflow_definition(
            WorkflowDefinition(
                id="retry-command",
                name="Retry command",
                transitions=[
                    WorkflowTransition(
                        name="run",
                        event_name="run",
                        action=WorkflowTransitionAction(
                            step=[
                                "Tool_call",
                                {
                                    "tool_name": "recoverable",
                                    "input": {},
                                },
                            ]
                        ),
                    )
                ],
            )
        )
        instance = runtime.create_workflow_instance(
            "retry-command", 1, {"count": 0, "status": "new"}
        )
        command, _ = runtime.send_workflow_command(
            instance.instance_id,
            "run",
            {},
            idempotency_key="manual-retry-source",
        )
        failed = runtime.run_workflow_instance(instance.instance_id)
        assert failed.instance.phase == "Instance_failed"
        assert failed.commands[0].status == "Command_rejected"

        runtime.register_tool_with_handler(
            "recoverable",
            "Recoverable",
            '{"type":"object"}',
            lambda _input: json.dumps({"count": 1, "status": "recovered"}),
        )
        runtime.retry_workflow_command(instance.instance_id, command.command_id)
        reopened = runtime.get_workflow_instance(instance.instance_id)
        assert reopened.instance.phase == "Instance_active"
        recovered = runtime.run_workflow_instance(instance.instance_id)
        assert recovered.instance.state == {
            "count": 1,
            "status": "recovered",
        }
        assert recovered.commands[-1].status == "Command_applied"

        with pytest.raises(PARWorkflowError):
            runtime.retry_workflow_command(
                instance.instance_id, "missing-command"
            )
