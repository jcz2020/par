"""Typed models (v0.18 W1-S1).

The point of this file is drift detection:

- every model round-trips through its own JSON form;
- ``RuntimeConfig().to_json()`` normalizes to exactly the same OCaml config as
  a hand-written minimal JSON object;
- the OCaml FFI accepts an agent built from the typed models.
"""
import json

import pytest

from par_runtime import (
    AgentConfig,
    Error,
    InvokeResult,
    MCPSampling,
    ModelConfig,
    Runtime,
    RuntimeConfig,
    Sqlite,
    ToolSpec,
    Usage,
)


def test_model_config_round_trip():
    model = ModelConfig(
        model_name="gpt-4o",
        provider="openai",
        api_base="http://127.0.0.1:9/v1",
        temperature=0.2,
        max_tokens=256,
        top_p=0.9,
        stop_sequences=["</end>"],
        thinking_budget_tokens=1024,
        context_window=128000,
    )
    assert ModelConfig.from_json(model.to_json()).to_dict() == model.to_dict()


def test_model_config_defaults_match_ffi():
    model = ModelConfig(model_name="gpt-4o")
    payload = model.to_dict()
    assert payload["provider"] == "openai"
    assert payload["temperature"] == 0.7
    assert payload["api_base"] is None
    assert payload["max_tokens"] is None


def test_tool_spec_default_schema_is_an_object():
    tool = ToolSpec(name="echo")
    assert tool.to_dict()["input_schema"] == {"type": "object"}
    assert ToolSpec.from_json(tool.to_json()).to_dict() == tool.to_dict()


def test_agent_config_round_trip():
    agent = AgentConfig(
        id="assistant",
        system_prompt="You are helpful.",
        model=ModelConfig(model_name="gpt-4o", temperature=0.2),
        tools=[ToolSpec(name="echo", description="Echo input")],
        max_iterations=8,
        max_execution_time=30.0,
        early_stopping_method="generate",
        on_max_tokens="continue",
        max_continuation_chunks=2,
        context_compression_threshold=0.8,
        compression_cooldown_messages=6,
        context_window_override=32000,
    )
    assert AgentConfig.from_json(agent.to_json()).to_dict() == agent.to_dict()


def test_agent_config_accepts_plain_dict_tools():
    agent = AgentConfig(
        id="assistant",
        model=ModelConfig(model_name="gpt-4o"),
        tools=[{"name": "echo", "description": "", "input_schema": {"type": "object"}}],
    )
    assert AgentConfig.from_json(agent.to_json()).to_dict() == agent.to_dict()


def test_agent_config_resource_quota_round_trip():
    agent = AgentConfig(
        id="quota-agent",
        model=ModelConfig(model_name="gpt-4o"),
        resource_quota={
            "max_concurrent_tasks": 4,
            "max_concurrent_tools_per_agent": 2,
            "max_tokens_per_turn": 512,
            "max_total_tokens": 4096,
        },
    )
    payload = agent.to_dict()
    assert payload["resource_quota"]["max_total_tokens"] == 4096
    assert AgentConfig.from_json(agent.to_json()).to_dict() == payload


def test_runtime_config_defaults_match_json_normalization():
    typed = json.loads(Runtime._normalize_config(json.dumps(RuntimeConfig().to_dict())))
    legacy = json.loads(
        Runtime._normalize_config(json.dumps({"persistence": ["Sqlite", ":memory:"]}))
    )
    assert typed == legacy


def test_runtime_config_round_trip():
    config = RuntimeConfig(
        persistence=Sqlite(":memory:"),
        parallel_tool_execution=False,
        event_retention_seconds=60.0,
        max_tool_schema_tokens=4000,
        bash_confirm={"enabled": True},
        default_quota={"max_concurrent_tasks": 2},
    )
    assert RuntimeConfig.from_json(config.to_json()).to_dict() == config.to_dict()


def test_runtime_config_independent_embedding_provider_round_trip():
    config = RuntimeConfig(
        embedding_provider={
            "base_url": "http://127.0.0.1:11434/v1",
            "api_key": None,
            "headers": {"X-Local-Runtime": "par"},
            "model": "nomic-embed-text",
            "dimension": 768,
        }
    )
    payload = config.to_dict()
    assert payload["embedding_provider"]["headers"] == [["X-Local-Runtime", "par"]]
    parsed = RuntimeConfig.from_json(config.to_json())
    assert parsed.to_dict() == payload


def test_runtime_config_raw_embedding_headers_are_normalized():
    normalized = Runtime._normalize_config(
        json.dumps(
            {
                "persistence": ["Sqlite", ":memory:"],
                "embedding_provider": {
                    "base_url": "http://127.0.0.1:11434/v1",
                    "headers": {"X-Local-Runtime": "par"},
                    "model": "nomic-embed-text",
                },
            }
        )
    )
    payload = json.loads(normalized)
    assert payload["embedding_provider"]["headers"] == [
        ["X-Local-Runtime", "par"]
    ]


def test_runtime_config_persistence_accepts_a_path():
    config = RuntimeConfig(persistence="par.db")
    assert config.to_dict()["persistence"] == ["Sqlite", "par.db"]


def test_typed_agent_registers_with_the_runtime():
    agent = AgentConfig(
        id="typed-agent",
        system_prompt="You are a typed fixture.",
        model=ModelConfig(model_name="gpt-4o", temperature=0.0),
    )
    with Runtime(RuntimeConfig().to_json()) as rt:
        rt.register_agent(agent.to_json())


def test_invoke_result_decodes_the_llm_response_envelope():
    raw = {
        "text": "hello",
        "reasoning": [],
        "tool_calls": [
            {"id": "call_1", "name": "echo", "arguments": {"text": "hi"}}
        ],
        "finish_reason": ["Tool_calls"],
        "usage": {
            "prompt_tokens": 5,
            "completion_tokens": 2,
            "total_tokens": 7,
            "cached_tokens": 0,
            "cache_creation_input_tokens": 0,
            "cache_read_input_tokens": 0,
        },
        "model": "gpt-4o",
    }
    result = InvokeResult.from_json(json.dumps(raw))
    assert result.text == "hello"
    assert result.finish_reason == "tool_calls"
    assert result.usage == Usage(prompt_tokens=5, completion_tokens=2, total_tokens=7)
    assert result.tool_calls[0].name == "echo"
    assert result.tool_calls[0].arguments == {"text": "hi"}
    assert InvokeResult.from_json(result.to_json()).to_dict() == result.to_dict()


def test_invoke_result_decodes_the_ffi_status_envelope():
    envelope = {
        "status": "ok",
        "content": {
            "text": "hello",
            "reasoning": [],
            "tool_calls": None,
            "finish_reason": ["Stop"],
            "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
            "model": "gpt-4o",
        },
        "invoke_id": None,
    }
    result = InvokeResult.from_json(envelope)
    assert result.text == "hello"
    assert result.finish_reason == "stop"
    assert result.usage.total_tokens == 2


def test_invoke_result_rejects_an_error_envelope():
    with pytest.raises(ValueError):
        InvokeResult.from_json({"error": "provider exploded"})


def test_error_decodes_both_shapes():
    assert Error.from_json({"error": "boom"}) == Error(message="boom")
    assert Error.from_json({"error": {"message": "boom", "category": "timeout"}}) == Error(
        message="boom", category="timeout"
    )
    assert Error.from_json(Error(message="boom", category="internal").to_json()) == Error(
        message="boom", category="internal"
    )


def test_mcp_sampling_policy_round_trip():
    policy = MCPSampling(
        model=ModelConfig(model_name="gpt-4o-mini", temperature=0.0),
        max_tokens=256,
        max_requests_per_invoke=2,
        timeout=15.0,
    )
    assert MCPSampling.from_json(policy.to_json()).to_dict() == policy.to_dict()
    assert policy.to_dict()[0] == "Auto"


def test_runtime_config_emits_mcp_sampling_only_when_set():
    base = RuntimeConfig().to_dict()
    assert "mcp_sampling" not in base
    policy = MCPSampling(model=ModelConfig(model_name="gpt-4o-mini"))
    cfg = RuntimeConfig(mcp_sampling=policy).to_dict()
    assert cfg["mcp_sampling"][0] == "Auto"


def test_runtime_accepts_an_mcp_sampling_config():
    policy = MCPSampling(model=ModelConfig(model_name="gpt-4o-mini"))
    with Runtime(RuntimeConfig(mcp_sampling=policy)) as rt:
        rt.register_agent(AgentConfig(
            id="sampling-fixture",
            model=ModelConfig(model_name="gpt-4o-mini"),
            system_prompt="sampling fixture",
        ))


def test_max_tool_result_chars_is_emitted_only_when_changed():
    assert "max_tool_result_chars" not in RuntimeConfig().to_dict()
    cfg = RuntimeConfig(max_tool_result_chars=4096).to_dict()
    assert cfg["max_tool_result_chars"] == 4096


def test_tool_result_preview_chars_is_emitted_only_when_changed():
    assert "tool_result_preview_chars" not in RuntimeConfig().to_dict()
    cfg = RuntimeConfig(tool_result_preview_chars=4096).to_dict()
    assert cfg["tool_result_preview_chars"] == 4096
    assert RuntimeConfig.from_json(cfg).tool_result_preview_chars == 4096
    assert RuntimeConfig.from_json(cfg).to_dict() == cfg
