"""Typed request/response models for the PAR Python binding (v0.18 W1).

JSON stays at the FFI boundary: these dataclasses build the exact payload the
OCaml runtime decodes and parse the envelopes it returns. Defaults mirror
``Runtime._normalize_config`` and ``lib/ffi/par_capi.ml`` so a typed call and a
hand-written JSON call produce the same runtime configuration; the
equivalence tests in ``tests/test_models.py`` lock that promise.

Nothing here imports :mod:`par_runtime.runtime`, so the models can be used
(and tested) without loading ``par_capi.so``.
"""
import json
from dataclasses import dataclass, field
from typing import Any, Dict, List, Optional, Tuple, TypedDict, Union

__all__ = [
    "Sqlite",
    "ModelConfig",
    "ToolSpec",
    "AgentConfig",
    "RuntimeConfig",
    "MCPSampling",
    "Usage",
    "ToolCall",
    "InvokeResult",
    "Error",
    "WorkflowStatus",
    "WorkflowRunDefinition",
    "WorkflowRunDefinitionInfo",
    "WorkflowTransitionAction",
    "WorkflowTransition",
    "WorkflowDefinition",
    "WorkflowDefinitionInfo",
    "WorkflowWait",
    "WorkflowInstance",
    "WorkflowAttempt",
    "WorkflowStepAttempt",
    "WorkflowCommand",
    "WorkflowInboxEvent",
    "WorkflowEffectReceipt",
    "WorkflowTimer",
    "WorkflowAudit",
    "WorkflowStore",
    "RUNTIME_CONFIG_DEFAULTS",
]

# Defaults copied from Runtime._normalize_config. Kept as module constants so
# the equivalence tests have one object to compare against instead of
# re-listing the numbers.
DEFAULT_QUOTA: Dict[str, Any] = {
    "max_concurrent_tasks": 4,
    "max_concurrent_tools_per_agent": 2,
    "max_tokens_per_turn": None,
    "max_total_tokens": None,
}

DEFAULT_SHUTDOWN: Dict[str, Any] = {
    "drain_timeout": 5.0,
    "cancel_grace_period": 2.0,
    "flush_batch_size": 100,
}

DEFAULT_EVAL_LIMITS: Dict[str, Any] = {
    "max_depth": 10,
    "max_node_visits": 1000,
}

DEFAULT_EVENT_BUS: Dict[str, Any] = {
    "buffer_capacity": 100,
    "delivery": {
        "max_delivery_attempts": 3,
        "initial_retry_delay": 0.1,
        "retry_backoff": ["Fixed", 0.5],
        "delivery_timeout": 5.0,
    },
    "dlq_enabled": False,
    "dlq_max_size": 10,
    "critical_event_types": [],
}

RUNTIME_CONFIG_DEFAULTS: Dict[str, Any] = {
    "default_quota": DEFAULT_QUOTA,
    "shutdown": DEFAULT_SHUTDOWN,
    "eval_limits": DEFAULT_EVAL_LIMITS,
    "llm_providers": [],
    "embedding_provider": None,
    "parallel_tool_execution": True,
    "event_retention_seconds": 604800.0,
    "event_bus": DEFAULT_EVENT_BUS,
}


def _load(data: Union[str, Dict[str, Any]]) -> Dict[str, Any]:
    """Accept either a JSON string or an already-decoded object."""
    if isinstance(data, str):
        parsed = json.loads(data)
    else:
        parsed = data
    if not isinstance(parsed, dict):
        raise ValueError("model input must be a JSON object")
    return parsed


def _json_string(data: Union[str, Dict[str, Any]]) -> str:
    return data if isinstance(data, str) else json.dumps(data)


def _merge(base: Dict[str, Any], override: Optional[Dict[str, Any]]) -> Dict[str, Any]:
    """One-level deep merge used for the free-form config escape hatches."""
    merged = dict(base)
    if override:
        for key, value in override.items():
            if isinstance(value, dict) and isinstance(merged.get(key), dict):
                merged[key] = _merge(merged[key], value)
            else:
                merged[key] = value
    return merged


def _provider_name(value: Any) -> str:
    """Accept ``"openai"`` and the OCaml ``["Openai"]`` form."""
    if isinstance(value, list) and value:
        return str(value[0]).lower()
    return str(value)


@dataclass
class Sqlite:
    """Persistence backend: an on-disk (or ``:memory:``) SQLite database."""

    path: str = ":memory:"

    def to_json(self) -> List[str]:
        return ["Sqlite", self.path]

    def to_dict(self) -> List[str]:
        return self.to_json()

    @classmethod
    def from_json(cls, data: Union[str, List[Any]]) -> "Sqlite":
        parsed = json.loads(data) if isinstance(data, str) else data
        if isinstance(parsed, dict) and "path" in parsed:
            return cls(path=str(parsed["path"]))
        if isinstance(parsed, list) and len(parsed) == 2:
            return cls(path=str(parsed[1]))
        if isinstance(parsed, str):
            return cls(path=parsed)
        raise ValueError("persistence must be ['Sqlite', path] or a path string")


@dataclass
class ModelConfig:
    """Model selection and sampling parameters."""

    model_name: str
    provider: str = "openai"
    api_base: Optional[str] = None
    temperature: float = 0.7
    max_tokens: Optional[int] = None
    top_p: Optional[float] = None
    stop_sequences: Optional[List[str]] = None
    thinking_budget_tokens: Optional[int] = None
    context_window: Optional[int] = None

    def to_dict(self) -> Dict[str, Any]:
        return {
            "provider": self.provider,
            "model_name": self.model_name,
            "api_base": self.api_base,
            "temperature": self.temperature,
            "max_tokens": self.max_tokens,
            "top_p": self.top_p,
            "stop_sequences": self.stop_sequences,
            "thinking_budget_tokens": self.thinking_budget_tokens,
            "context_window": self.context_window,
        }

    def to_json(self) -> str:
        return json.dumps(self.to_dict())

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "ModelConfig":
        raw = _load(data)
        return cls(
            model_name=str(raw["model_name"]),
            provider=_provider_name(raw.get("provider", "openai")),
            api_base=raw.get("api_base"),
            temperature=float(raw.get("temperature", 0.7)),
            max_tokens=raw.get("max_tokens"),
            top_p=raw.get("top_p"),
            stop_sequences=raw.get("stop_sequences"),
            thinking_budget_tokens=raw.get("thinking_budget_tokens"),
            context_window=raw.get("context_window"),
        )


@dataclass
class ToolSpec:
    """A tool descriptor registered with the runtime."""

    name: str
    description: str = ""
    input_schema: Optional[Dict[str, Any]] = None
    timeout: Optional[float] = None
    concurrency_limit: Optional[int] = None

    def to_dict(self) -> Dict[str, Any]:
        return {
            "name": self.name,
            "description": self.description,
            "input_schema": (
                self.input_schema
                if self.input_schema is not None
                else {"type": "object"}
            ),
            "timeout": self.timeout,
            "concurrency_limit": self.concurrency_limit,
        }

    def to_json(self) -> str:
        return json.dumps(self.to_dict())

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "ToolSpec":
        raw = _load(data)
        return cls(
            name=str(raw["name"]),
            description=str(raw.get("description", "")),
            input_schema=raw.get("input_schema"),
            timeout=raw.get("timeout"),
            concurrency_limit=raw.get("concurrency_limit"),
        )


@dataclass
class AgentConfig:
    """An agent definition accepted by ``Runtime.register_agent``."""

    id: str
    model: ModelConfig
    system_prompt: str = ""
    tools: List[Union[ToolSpec, Dict[str, Any]]] = field(default_factory=list)
    max_iterations: int = 1_000_000
    max_execution_time: Optional[float] = None
    early_stopping_method: str = "force"
    on_max_tokens: Optional[str] = None
    max_continuation_chunks: Optional[int] = None
    resource_quota: Optional[Dict[str, Any]] = None
    context_compression_threshold: Optional[float] = None
    compression_cooldown_messages: Optional[int] = None
    context_window_override: Optional[int] = None

    def to_dict(self) -> Dict[str, Any]:
        tools = [
            tool.to_dict() if isinstance(tool, ToolSpec) else ToolSpec.from_json(tool).to_dict()
            for tool in self.tools
        ]
        payload = {
            "id": self.id,
            "system_prompt": self.system_prompt,
            "model": self.model.to_dict(),
            "tools": tools,
            "max_iterations": self.max_iterations,
            "max_execution_time": self.max_execution_time,
            "early_stopping_method": self.early_stopping_method,
            "on_max_tokens": self.on_max_tokens,
            "max_continuation_chunks": self.max_continuation_chunks,
            "context_compression_threshold": self.context_compression_threshold,
            "compression_cooldown_messages": self.compression_cooldown_messages,
            "context_window_override": self.context_window_override,
        }
        if self.resource_quota is not None:
            payload["resource_quota"] = dict(self.resource_quota)
        return payload

    def to_json(self) -> str:
        return json.dumps(self.to_dict())

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "AgentConfig":
        raw = _load(data)
        tools: List[Union[ToolSpec, Dict[str, Any]]] = []
        for tool in raw.get("tools") or []:
            tools.append(ToolSpec.from_json(tool))
        model = raw.get("model")
        if not isinstance(model, dict):
            raise ValueError("agent config requires a 'model' object")
        return cls(
            id=str(raw["id"]),
            model=ModelConfig.from_json(model),
            system_prompt=str(raw.get("system_prompt", "")),
            tools=tools,
            max_iterations=int(raw.get("max_iterations", 1_000_000)),
            max_execution_time=raw.get("max_execution_time"),
            early_stopping_method=str(raw.get("early_stopping_method", "force")),
            on_max_tokens=raw.get("on_max_tokens"),
            max_continuation_chunks=raw.get("max_continuation_chunks"),
            resource_quota=(
                dict(raw["resource_quota"])
                if isinstance(raw.get("resource_quota"), dict)
                else None
            ),
            context_compression_threshold=raw.get("context_compression_threshold"),
            compression_cooldown_messages=raw.get("compression_cooldown_messages"),
            context_window_override=raw.get("context_window_override"),
        )


@dataclass
class MCPSampling:
    """Opt-in MCP sampling policy (v0.18 W3).

    ``Disabled`` is the runtime default. ``MCPSampling`` corresponds to the
    ``Auto`` variant: the server's ``sampling/createMessage`` is answered by one
    plain LLM call using ``model``, with hard per-invoke and token limits.
    """

    model: ModelConfig
    max_tokens: int = 1024
    max_requests_per_invoke: int = 8
    timeout: float = 60.0

    def to_dict(self) -> List[Any]:
        return ["Auto", {
            "model": self.model.to_dict(),
            "max_tokens": self.max_tokens,
            "max_requests_per_invoke": self.max_requests_per_invoke,
            "timeout": self.timeout,
        }]

    def to_json(self) -> str:
        return json.dumps(self.to_dict())

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any], List[Any]]) -> "MCPSampling":
        raw = json.loads(data) if isinstance(data, str) else data
        if isinstance(raw, list) and len(raw) == 2 and raw[0] == "Auto":
            fields = raw[1]
            if not isinstance(fields, dict):
                raise ValueError("Auto sampling policy requires an object")
            return cls(
                model=ModelConfig.from_json(fields["model"]),
                max_tokens=int(fields.get("max_tokens", 1024)),
                max_requests_per_invoke=int(fields.get("max_requests_per_invoke", 8)),
                timeout=float(fields.get("timeout", 60.0)),
            )
        raise ValueError("only the Auto sampling policy can be constructed")


@dataclass
class RuntimeConfig:
    """Runtime configuration accepted by ``Runtime``.

    The four config blocks that have no typed surface yet (``event_bus``,
    ``default_quota``, ``shutdown``, ``eval_limits``) accept overrides as
    plain dicts; they are merged over the same defaults the JSON path uses.
    """

    persistence: Union[Sqlite, str] = field(default_factory=Sqlite)
    event_bus: Optional[Dict[str, Any]] = None
    default_quota: Optional[Dict[str, Any]] = None
    shutdown: Optional[Dict[str, Any]] = None
    eval_limits: Optional[Dict[str, Any]] = None
    llm_providers: List[Tuple[str, Any]] = field(default_factory=list)
    embedding_provider: Optional[Dict[str, Any]] = None
    parallel_tool_execution: bool = True
    event_retention_seconds: float = 604800.0
    max_tool_schema_tokens: Optional[int] = None
    max_tool_result_chars: int = 100_000
    tool_result_preview_chars: int = 500
    bash_confirm: Optional[Dict[str, Any]] = None
    mcp_sampling: Optional[MCPSampling] = None

    def _persistence_dict(self) -> List[str]:
        if isinstance(self.persistence, Sqlite):
            return self.persistence.to_json()
        if isinstance(self.persistence, str):
            return ["Sqlite", self.persistence]
        if isinstance(self.persistence, (list, tuple)) and len(self.persistence) == 2:
            return [str(self.persistence[0]), str(self.persistence[1])]
        raise ValueError("persistence must be a Sqlite, a path string, or ['Sqlite', path]")

    def to_dict(self) -> Dict[str, Any]:
        cfg: Dict[str, Any] = {
            "persistence": self._persistence_dict(),
            "event_bus": _merge(DEFAULT_EVENT_BUS, self.event_bus),
            "default_quota": _merge(DEFAULT_QUOTA, self.default_quota),
            "shutdown": _merge(DEFAULT_SHUTDOWN, self.shutdown),
            "eval_limits": _merge(DEFAULT_EVAL_LIMITS, self.eval_limits),
            "llm_providers": [list(entry) for entry in self.llm_providers],
            "parallel_tool_execution": self.parallel_tool_execution,
            "event_retention_seconds": self.event_retention_seconds,
        }
        if self.embedding_provider is not None:
            embedding = dict(self.embedding_provider)
            headers = embedding.get("headers")
            if isinstance(headers, dict):
                embedding["headers"] = [
                    [str(key), str(value)] for key, value in headers.items()
                ]
            cfg["embedding_provider"] = embedding
        if self.max_tool_schema_tokens is not None:
            cfg["max_tool_schema_tokens"] = self.max_tool_schema_tokens
        if self.max_tool_result_chars != 100_000:
            cfg["max_tool_result_chars"] = self.max_tool_result_chars
        if self.tool_result_preview_chars != 500:
            cfg["tool_result_preview_chars"] = self.tool_result_preview_chars
        if self.bash_confirm is not None:
            cfg["bash_confirm"] = dict(self.bash_confirm)
        if self.mcp_sampling is not None:
            cfg["mcp_sampling"] = self.mcp_sampling.to_dict()
        return cfg

    def to_json(self) -> str:
        return json.dumps(self.to_dict())

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "RuntimeConfig":
        raw = _load(data)
        persistence = raw.get("persistence", [":memory:"])
        return cls(
            persistence=Sqlite.from_json(persistence),
            event_bus=raw.get("event_bus"),
            default_quota=raw.get("default_quota"),
            shutdown=raw.get("shutdown"),
            eval_limits=raw.get("eval_limits"),
            llm_providers=[
                (str(entry[0]), entry[1])
                for entry in (raw.get("llm_providers") or [])
                if isinstance(entry, (list, tuple)) and len(entry) == 2
            ],
            embedding_provider=(
                dict(raw["embedding_provider"])
                if isinstance(raw.get("embedding_provider"), dict)
                else None
            ),
            parallel_tool_execution=bool(raw.get("parallel_tool_execution", True)),
            event_retention_seconds=float(raw.get("event_retention_seconds", 604800.0)),
            max_tool_schema_tokens=raw.get("max_tool_schema_tokens"),
            max_tool_result_chars=int(raw.get("max_tool_result_chars", 100_000)),
            tool_result_preview_chars=int(raw.get("tool_result_preview_chars", 500)),
            bash_confirm=raw.get("bash_confirm"),
            mcp_sampling=(
                MCPSampling.from_json(raw["mcp_sampling"])
                if isinstance(raw.get("mcp_sampling"), list)
                else None
            ),
        )


@dataclass(frozen=True)
class Usage:
    """Token accounting from one provider call."""

    prompt_tokens: int = 0
    completion_tokens: int = 0
    total_tokens: int = 0
    cached_tokens: int = 0
    cache_creation_input_tokens: int = 0
    cache_read_input_tokens: int = 0

    def to_dict(self) -> Dict[str, int]:
        return {
            "prompt_tokens": self.prompt_tokens,
            "completion_tokens": self.completion_tokens,
            "total_tokens": self.total_tokens,
            "cached_tokens": self.cached_tokens,
            "cache_creation_input_tokens": self.cache_creation_input_tokens,
            "cache_read_input_tokens": self.cache_read_input_tokens,
        }

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "Usage":
        raw = _load(data)
        return cls(
            prompt_tokens=int(raw.get("prompt_tokens") or 0),
            completion_tokens=int(raw.get("completion_tokens") or 0),
            total_tokens=int(raw.get("total_tokens") or 0),
            cached_tokens=int(raw.get("cached_tokens") or 0),
            cache_creation_input_tokens=int(raw.get("cache_creation_input_tokens") or 0),
            cache_read_input_tokens=int(raw.get("cache_read_input_tokens") or 0),
        )


class ToolCallDict(TypedDict):
    id: str
    name: str
    arguments: Any


@dataclass(frozen=True)
class ToolCall:
    """A tool call requested by the model."""

    id: str
    name: str
    arguments: Any = None

    def to_dict(self) -> ToolCallDict:
        return {"id": self.id, "name": self.name, "arguments": self.arguments}

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "ToolCall":
        raw = _load(data)
        return cls(
            id=str(raw.get("id", "")),
            name=str(raw.get("name", "")),
            arguments=raw.get("arguments"),
        )


_FINISH_REASONS = {
    "stop": "stop",
    "tool_calls": "tool_calls",
    "max_tokens": "max_tokens",
    "content_filter": "content_filter",
}


def _finish_reason(value: Any) -> str:
    if isinstance(value, list) and value:
        value = value[0]
    text = str(value).lower() if value is not None else "stop"
    return _FINISH_REASONS.get(text, text)


@dataclass(frozen=True)
class InvokeResult:
    """Decoded ``llm_response`` envelope returned by ``Runtime.invoke``."""

    text: Optional[str]
    reasoning: List[Dict[str, Any]] = field(default_factory=list)
    tool_calls: List[ToolCall] = field(default_factory=list)
    finish_reason: str = "stop"
    usage: Usage = field(default_factory=Usage)
    model: str = ""

    def to_dict(self) -> Dict[str, Any]:
        return {
            "text": self.text,
            "reasoning": list(self.reasoning),
            "tool_calls": [call.to_dict() for call in self.tool_calls],
            "finish_reason": [self.finish_reason.capitalize()],
            "usage": self.usage.to_dict(),
            "model": self.model,
        }

    def to_json(self) -> str:
        return json.dumps(self.to_dict())

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "InvokeResult":
        raw = _load(data)
        if "error" in raw:
            raise ValueError(str(raw["error"]))
        status = raw.get("status")
        if status == "cancelled":
            raise ValueError(f"invoke was cancelled: {raw.get('reason')}")
        # The FFI envelope is {"status": "ok", "content": <llm_response>}.
        # Accept the bare llm_response too so callers can decode a persisted
        # envelope or a raw provider fixture with the same class.
        for wrapper in ("content", "response"):
            inner = raw.get(wrapper)
            if isinstance(inner, dict):
                raw = inner
                break
        calls = [
            ToolCall.from_json(call) if isinstance(call, dict) else ToolCall(id="", name="", arguments=call)
            for call in (raw.get("tool_calls") or [])
        ]
        return cls(
            text=raw.get("text"),
            reasoning=list(raw.get("reasoning") or []),
            tool_calls=calls,
            finish_reason=_finish_reason(raw.get("finish_reason")),
            usage=Usage.from_json(raw.get("usage") or {}),
            model=str(raw.get("model", "")),
        )


@dataclass(frozen=True)
class Error:
    """An error envelope returned by the FFI (``{"error": ...}``)."""

    message: str
    category: Optional[str] = None

    def to_dict(self) -> Dict[str, Any]:
        payload: Dict[str, Any] = {"error": self.message}
        if self.category is not None:
            payload["category"] = self.category
        return payload

    def to_json(self) -> str:
        return json.dumps(self.to_dict())

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "Error":
        raw = data if isinstance(data, dict) else json.loads(_json_string(data))
        if isinstance(raw, str):
            return cls(message=raw)
        if not isinstance(raw, dict) or "error" not in raw:
            raise ValueError("not an error envelope")
        error = raw["error"]
        if isinstance(error, dict):
            return cls(
                message=str(error.get("message", "")),
                category=error.get("category"),
            )
        return cls(message=str(error), category=raw.get("category"))


@dataclass(frozen=True)
class WorkflowStatus:
    """Typed view over ``Runtime.workflow_status()``."""

    run_id: str
    status: str
    workflow_id: Optional[str] = None
    workflow_version: Optional[int] = None
    state: Any = None

    def to_dict(self) -> Dict[str, Any]:
        return {
            "run_id": self.run_id,
            "status": self.status,
            "workflow_id": self.workflow_id,
            "workflow_version": self.workflow_version,
            "state": self.state,
        }

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "WorkflowStatus":
        raw = _load(data)
        version = raw.get("workflow_version")
        return cls(
            run_id=str(raw.get("run_id", "")),
            status=str(raw.get("status", "not_found")),
            workflow_id=(
                str(raw["workflow_id"])
                if raw.get("workflow_id") is not None
                else None
            ),
            workflow_version=(
                int(version) if version is not None else None
            ),
            state=raw.get("state"),
        )


@dataclass(frozen=True)
class WorkflowRunDefinition:
    """Immutable step-tree workflow registered with ``Runtime.register_workflow``."""

    id: str
    name: str
    version: int = 1
    steps: Any = None
    variables: List[Tuple[str, Any]] = field(default_factory=list)
    failure_policy: Any = "Fail_fast"
    parallel_limit: int = 4
    timeout: float = 3600.0

    def to_json(self) -> Dict[str, Any]:
        return {
            "id": self.id,
            "name": self.name,
            "version": self.version,
            "steps": self.steps,
            "variables": [[key, value] for key, value in self.variables],
            "failure_policy": self.failure_policy,
            "parallel_limit": self.parallel_limit,
            "timeout": self.timeout,
        }

    @classmethod
    def from_json(
        cls, data: Union[str, Dict[str, Any]]
    ) -> "WorkflowRunDefinition":
        raw = _load(data)
        raw_variables = raw.get("variables") or []
        variables: List[Tuple[str, Any]] = []
        if isinstance(raw_variables, dict):
            variables = [(str(key), value) for key, value in raw_variables.items()]
        elif isinstance(raw_variables, list):
            for entry in raw_variables:
                if not isinstance(entry, list) or len(entry) != 2:
                    raise ValueError(
                        "workflow variables entries must be [name, value] pairs"
                    )
                variables.append((str(entry[0]), entry[1]))
        else:
            raise ValueError("workflow variables must be an object or pair list")
        failure_policy = raw.get("failure_policy", "Fail_fast")
        if (
            isinstance(failure_policy, list)
            and len(failure_policy) == 1
            and isinstance(failure_policy[0], str)
        ):
            failure_policy = failure_policy[0]
        return cls(
            id=str(raw.get("id", "")),
            name=str(raw.get("name", "")),
            version=int(raw.get("version", 1)),
            steps=raw.get("steps"),
            variables=variables,
            failure_policy=failure_policy,
            parallel_limit=int(raw.get("parallel_limit", 4)),
            timeout=float(raw.get("timeout", 3600.0)),
        )


@dataclass(frozen=True)
class WorkflowRunDefinitionInfo:
    """Summary row for a registered step-tree workflow definition."""

    id: str
    name: str
    version: int
    deprecated: bool

    @classmethod
    def from_json(
        cls, data: Union[str, Dict[str, Any]]
    ) -> "WorkflowRunDefinitionInfo":
        raw = _load(data)
        return cls(
            id=str(raw.get("id", "")),
            name=str(raw.get("name", "")),
            version=int(raw.get("version", 0)),
            deprecated=bool(raw.get("deprecated", False)),
        )


@dataclass(frozen=True)
class WorkflowTransitionAction:
    """Declarative action executed when a transition fires."""

    set_state: Dict[str, Any] = field(default_factory=dict)
    step: Any = None
    result_var: Optional[str] = None

    def to_json(self) -> Dict[str, Any]:
        return {
            "set_state": [[key, value] for key, value in self.set_state.items()],
            "step": self.step,
            "result_var": self.result_var,
        }

    @classmethod
    def from_json(
        cls, data: Union[str, Dict[str, Any]]
    ) -> "WorkflowTransitionAction":
        raw = _load(data)
        raw_set_state = raw.get("set_state") or []
        set_state: Dict[str, Any]
        if isinstance(raw_set_state, dict):
            set_state = {
                str(key): value for key, value in raw_set_state.items()
            }
        elif isinstance(raw_set_state, list):
            set_state = {}
            for entry in raw_set_state:
                if not isinstance(entry, list) or len(entry) != 2:
                    raise ValueError(
                        "transition set_state entries must be [name, value] pairs"
                    )
                set_state[str(entry[0])] = entry[1]
        else:
            raise ValueError("transition set_state must be an object or pair list")
        return cls(
            set_state=set_state,
            step=raw.get("step"),
            result_var=raw.get("result_var"),
        )


@dataclass(frozen=True)
class WorkflowTransition:
    """A guarded state transition driven by a command or inbox event."""

    name: str
    event_name: str
    action: WorkflowTransitionAction
    on: str = "command_or_event"
    guard: Any = None

    def to_json(self) -> Dict[str, Any]:
        source = {
            "command": "Command",
            "event": "Event",
            "command_or_event": "Command_or_event",
        }.get(self.on.lower(), self.on)
        return {
            "name": self.name,
            "on": [source],
            "event_name": self.event_name,
            "guard": self.guard,
            "action": self.action.to_json(),
        }

    @classmethod
    def from_json(
        cls, data: Union[str, Dict[str, Any]]
    ) -> "WorkflowTransition":
        raw = _load(data)
        source_value = raw.get("on", "Command_or_event")
        if isinstance(source_value, list) and source_value:
            source_value = source_value[0]
        source = {
            "Command": "command",
            "Event": "event",
            "Command_or_event": "command_or_event",
        }.get(str(source_value), str(source_value).lower())
        action_raw = raw.get("action")
        action = (
            WorkflowTransitionAction.from_json(action_raw)
            if isinstance(action_raw, dict)
            else WorkflowTransitionAction()
        )
        return cls(
            name=str(raw.get("name", "")),
            event_name=str(raw.get("event_name", "")),
            action=action,
            on=source,
            guard=raw.get("guard"),
        )


@dataclass(frozen=True)
class WorkflowDefinition:
    """Immutable, versioned long-running workflow definition."""

    id: str
    name: str
    version: int = 1
    state_schema_version: int = 1
    transitions: List[WorkflowTransition] = field(default_factory=list)
    initial_step: Any = None
    timeout: float = 3600.0
    max_transitions: int = 10000

    def to_json(self) -> Dict[str, Any]:
        return {
            "id": self.id,
            "name": self.name,
            "version": self.version,
            "state_schema_version": self.state_schema_version,
            "transitions": [transition.to_json() for transition in self.transitions],
            "initial_step": self.initial_step,
            "timeout": self.timeout,
            "max_transitions": self.max_transitions,
        }

    @classmethod
    def from_json(
        cls, data: Union[str, Dict[str, Any]]
    ) -> "WorkflowDefinition":
        raw = _load(data)
        raw_transitions = raw.get("transitions") or []
        if not isinstance(raw_transitions, list):
            raise ValueError("workflow transitions must be a list")
        transitions = [
            WorkflowTransition.from_json(item) for item in raw_transitions
        ]
        return cls(
            id=str(raw.get("id", "")),
            name=str(raw.get("name", "")),
            version=int(raw.get("version", 1)),
            state_schema_version=int(raw.get("state_schema_version", 1)),
            transitions=transitions,
            initial_step=raw.get("initial_step"),
            timeout=float(raw.get("timeout", 3600.0)),
            max_transitions=int(raw.get("max_transitions", 10000)),
        )


def _variant(value: Any) -> Tuple[str, Any]:
    if isinstance(value, (list, tuple)) and value and isinstance(
        value[0], str
    ):
        return value[0], value[1] if len(value) > 1 else None
    if isinstance(value, str):
        return value, None
    return "", value


@dataclass(frozen=True)
class WorkflowDefinitionInfo:
    """Typed view over a registered long-running workflow definition."""

    id: str
    name: str
    version: int
    state_schema_version: int
    transition_count: int

    @classmethod
    def from_json(
        cls, data: Union[str, Dict[str, Any]]
    ) -> "WorkflowDefinitionInfo":
        raw = _load(data)
        return cls(
            id=str(raw.get("id", "")),
            name=str(raw.get("name", "")),
            version=int(raw.get("version", 0)),
            state_schema_version=int(raw.get("state_schema_version", 0)),
            transition_count=int(raw.get("transition_count", 0)),
        )


@dataclass(frozen=True)
class WorkflowWait:
    """A durable wait point; ``details`` is the variant payload."""

    wait_id: str
    kind: str
    details: Any
    deadline: Optional[float]
    created_at: float
    resume: Any

    @classmethod
    def from_json(cls, raw: Optional[Dict[str, Any]]) -> Optional["WorkflowWait"]:
        if raw is None:
            return None
        kind, details = _variant(raw.get("kind"))
        return cls(
            wait_id=str(raw.get("wait_id", "")),
            kind=kind,
            details=details,
            deadline=(
                float(raw["deadline"])
                if raw.get("deadline") is not None
                else None
            ),
            created_at=float(raw.get("created_at", 0.0)),
            resume=raw.get("resume"),
        )


@dataclass(frozen=True)
class WorkflowInstance:
    """Current durable state of a long-running workflow instance."""

    instance_id: str
    business_key: Optional[str]
    definition_id: str
    definition_version: int
    state_schema_version: int
    state: Any
    state_version: int
    phase: str
    wait: Optional[WorkflowWait]
    active_attempt: Optional[str]
    fencing_token: int
    lease_owner: Optional[str]
    lease_pid: Optional[int]
    lease_expires_at: Optional[float]
    last_error: Any
    created_at: float
    updated_at: float

    @classmethod
    def from_json(
        cls, data: Union[str, Dict[str, Any]]
    ) -> "WorkflowInstance":
        raw = _load(data)
        phase, _ = _variant(raw.get("phase"))
        lease_pid = raw.get("lease_pid")
        lease_expires_at = raw.get("lease_expires_at")
        return cls(
            instance_id=str(raw.get("instance_id", "")),
            business_key=raw.get("business_key"),
            definition_id=str(raw.get("definition_id", "")),
            definition_version=int(raw.get("definition_version", 0)),
            state_schema_version=int(raw.get("state_schema_version", 0)),
            state=raw.get("state"),
            state_version=int(raw.get("state_version", 0)),
            phase=phase,
            wait=WorkflowWait.from_json(raw.get("wait")),
            active_attempt=raw.get("active_attempt"),
            fencing_token=int(raw.get("fencing_token", 0)),
            lease_owner=raw.get("lease_owner"),
            lease_pid=int(lease_pid) if lease_pid is not None else None,
            lease_expires_at=(
                float(lease_expires_at)
                if lease_expires_at is not None
                else None
            ),
            last_error=raw.get("last_error"),
            created_at=float(raw.get("created_at", 0.0)),
            updated_at=float(raw.get("updated_at", 0.0)),
        )


@dataclass(frozen=True)
class WorkflowAttempt:
    attempt_id: str
    instance_id: str
    attempt_no: int
    fencing_token: int
    owner: str
    status: str
    error: Any
    started_at: float
    finished_at: Optional[float]
    elapsed: Optional[float]

    @classmethod
    def from_json(cls, raw: Dict[str, Any]) -> "WorkflowAttempt":
        status, _ = _variant(raw.get("status"))
        return cls(
            attempt_id=str(raw.get("attempt_id", "")),
            instance_id=str(raw.get("instance_id", "")),
            attempt_no=int(raw.get("attempt_no", 0)),
            fencing_token=int(raw.get("fencing_token", 0)),
            owner=str(raw.get("owner", "")),
            status=status,
            error=raw.get("error"),
            started_at=float(raw.get("started_at", 0.0)),
            finished_at=(
                float(raw["finished_at"])
                if raw.get("finished_at") is not None
                else None
            ),
            elapsed=(
                float(raw["elapsed"])
                if raw.get("elapsed") is not None
                else None
            ),
        )


@dataclass(frozen=True)
class WorkflowStepAttempt:
    step_attempt_id: str
    instance_id: str
    attempt_id: str
    attempt_no: int
    step_id: str
    step_path: List[int]
    status: str
    result: Any
    error: Any
    started_at: float
    finished_at: Optional[float]
    elapsed: Optional[float]
    fencing_token: int

    @classmethod
    def from_json(cls, raw: Dict[str, Any]) -> "WorkflowStepAttempt":
        status, _ = _variant(raw.get("status"))
        finished = raw.get("finished_at")
        elapsed = raw.get("elapsed")
        return cls(
            step_attempt_id=str(raw.get("step_attempt_id", "")),
            instance_id=str(raw.get("instance_id", "")),
            attempt_id=str(raw.get("attempt_id", "")),
            attempt_no=int(raw.get("attempt_no", 0)),
            step_id=str(raw.get("step_id", "")),
            step_path=[int(v) for v in raw.get("step_path") or []],
            status=status,
            result=raw.get("result"),
            error=raw.get("error"),
            started_at=float(raw.get("started_at", 0.0)),
            finished_at=float(finished) if finished is not None else None,
            elapsed=float(elapsed) if elapsed is not None else None,
            fencing_token=int(raw.get("fencing_token", 0)),
        )


@dataclass(frozen=True)
class WorkflowCommand:
    command_id: str
    instance_id: str
    idempotency_key: str
    sequence: int
    source: str
    name: str
    payload: Any
    status: str
    result: Any
    error: Any
    created_at: float
    processed_at: Optional[float]

    @classmethod
    def from_json(cls, raw: Dict[str, Any]) -> "WorkflowCommand":
        status, _ = _variant(raw.get("status") or "Command_pending")
        processed = raw.get("processed_at")
        return cls(
            command_id=str(raw.get("command_id", "")),
            instance_id=str(raw.get("instance_id", "")),
            idempotency_key=str(raw.get("idempotency_key", "")),
            sequence=int(raw.get("sequence", 0)),
            source=str(raw.get("source", "")),
            name=str(raw.get("name", "")),
            payload=raw.get("payload"),
            status=status,
            result=raw.get("result"),
            error=raw.get("error"),
            created_at=float(raw.get("created_at", 0.0)),
            processed_at=(
                float(processed) if processed is not None else None
            ),
        )


@dataclass(frozen=True)
class WorkflowInboxEvent:
    event_id: str
    instance_id: str
    idempotency_key: str
    sequence: int
    source: str
    name: str
    payload: Any
    status: str
    error: Any
    created_at: float
    consumed_at: Optional[float]

    @classmethod
    def from_json(cls, raw: Dict[str, Any]) -> "WorkflowInboxEvent":
        status, _ = _variant(raw.get("status") or "Inbox_pending")
        consumed = raw.get("consumed_at")
        return cls(
            event_id=str(raw.get("event_id", "")),
            instance_id=str(raw.get("instance_id", "")),
            idempotency_key=str(raw.get("idempotency_key", "")),
            sequence=int(raw.get("sequence", 0)),
            source=str(raw.get("source", "")),
            name=str(raw.get("name", "")),
            payload=raw.get("payload"),
            status=status,
            error=raw.get("error"),
            created_at=float(raw.get("created_at", 0.0)),
            consumed_at=(
                float(consumed) if consumed is not None else None
            ),
        )


@dataclass(frozen=True)
class WorkflowEffectReceipt:
    effect_key: str
    instance_id: str
    step_id: str
    result: Any
    committed_at: float
    fencing_token: int

    @classmethod
    def from_json(cls, raw: Dict[str, Any]) -> "WorkflowEffectReceipt":
        return cls(
            effect_key=str(raw.get("effect_key", "")),
            instance_id=str(raw.get("instance_id", "")),
            step_id=str(raw.get("step_id", "")),
            result=raw.get("result"),
            committed_at=float(raw.get("committed_at", 0.0)),
            fencing_token=int(raw.get("fencing_token", 0)),
        )


@dataclass(frozen=True)
class WorkflowTimer:
    timer_id: str
    instance_id: str
    wait_id: str
    wake_at: float
    fired: bool
    fired_at: Optional[float]

    @classmethod
    def from_json(cls, raw: Dict[str, Any]) -> "WorkflowTimer":
        fired_at = raw.get("fired_at")
        return cls(
            timer_id=str(raw.get("timer_id", "")),
            instance_id=str(raw.get("instance_id", "")),
            wait_id=str(raw.get("wait_id", "")),
            wake_at=float(raw.get("wake_at", 0.0)),
            fired=bool(raw.get("fired", False)),
            fired_at=float(fired_at) if fired_at is not None else None,
        )


@dataclass(frozen=True)
class WorkflowAudit:
    audit_sequence: int
    instance_id: str
    kind: str
    state_version_from: Optional[int]
    state_version_to: Optional[int]
    command_id: Optional[str]
    run_attempt: Optional[str]
    step_id: Optional[str]
    data: Any
    timestamp: float

    @classmethod
    def from_json(cls, raw: Dict[str, Any]) -> "WorkflowAudit":
        return cls(
            audit_sequence=int(raw.get("audit_sequence", 0)),
            instance_id=str(raw.get("instance_id", "")),
            kind=str(raw.get("kind", "")),
            state_version_from=raw.get("state_version_from"),
            state_version_to=raw.get("state_version_to"),
            command_id=raw.get("command_id"),
            run_attempt=raw.get("run_attempt"),
            step_id=raw.get("step_id"),
            data=raw.get("data"),
            timestamp=float(raw.get("timestamp", 0.0)),
        )


@dataclass(frozen=True)
class WorkflowStore:
    """Full durable view of an instance, including inbox and attempts."""

    instance: WorkflowInstance
    checkpoint: Any
    attempts: List[WorkflowAttempt]
    step_attempts: List[WorkflowStepAttempt]
    commands: List[WorkflowCommand]
    inbox: List[WorkflowInboxEvent]
    effects: List[WorkflowEffectReceipt]
    timers: List[WorkflowTimer]
    audits: List[WorkflowAudit]

    @classmethod
    def from_json(cls, data: Union[str, Dict[str, Any]]) -> "WorkflowStore":
        raw = _load(data)
        return cls(
            instance=WorkflowInstance.from_json(raw.get("instance") or {}),
            checkpoint=raw.get("checkpoint"),
            attempts=[
                WorkflowAttempt.from_json(item)
                for item in raw.get("attempts") or []
            ],
            step_attempts=[
                WorkflowStepAttempt.from_json(item)
                for item in raw.get("step_attempts") or []
            ],
            commands=[
                WorkflowCommand.from_json(item)
                for item in raw.get("commands") or []
            ],
            inbox=[
                WorkflowInboxEvent.from_json(item)
                for item in raw.get("inbox") or []
            ],
            effects=[
                WorkflowEffectReceipt.from_json(item)
                for item in raw.get("effects") or []
            ],
            timers=[
                WorkflowTimer.from_json(item)
                for item in raw.get("timers") or []
            ],
            audits=[
                WorkflowAudit.from_json(item)
                for item in raw.get("audits") or []
            ],
        )
