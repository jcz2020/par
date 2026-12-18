"""High-level Runtime class wrapping the PAR C FFI."""
import ctypes
import itertools
import json
import queue
import threading
import warnings
from dataclasses import dataclass
from typing import (
    Any,
    Callable,
    Dict,
    Generator,
    Iterator,
    List,
    Optional,
    Set,
    Tuple,
    Union,
    cast,
)

from par_runtime.content import ContentBlock
from par_runtime.models import (
    AgentConfig,
    InvokeResult,
    RuntimeConfig,
    WorkflowCommand,
    WorkflowDefinition,
    WorkflowDefinitionInfo,
    WorkflowInboxEvent,
    WorkflowInstance,
    WorkflowRunDefinition,
    WorkflowRunDefinitionInfo,
    WorkflowStatus,
    WorkflowStore,
)

from par_runtime._ffi import (
    _lib,
    _c_str,
    _py_str,
    _free,
    _PYTHON_TOOL_CALLBACK,
    _STREAM_CALLBACK,
    _TRACE_CALLBACK,
    _PAR_STREAM_DONE,
)
from par_runtime._errors import (
    PARError,
    PARInitError,
    PARInvokeError,
    PARToolError,
    PARWorkflowError,
)


def _workflow_json_result(result_ptr: Any) -> Dict[str, Any]:
    parsed = json.loads(_py_str(result_ptr))
    if isinstance(parsed, dict) and "error" in parsed:
        raise PARWorkflowError(parsed["error"])
    return cast(Dict[str, Any], parsed)


def _headers_json(extra_headers: Optional[Dict[str, str]]) -> Optional[str]:
    """Encode per-invoke headers for the C bridge; None means no headers."""
    if not extra_headers:
        return None
    return json.dumps({str(k): str(v) for k, v in extra_headers.items()})


def _headers_bytes(extra_headers: Optional[Dict[str, str]]) -> Optional[bytes]:
    encoded = _headers_json(extra_headers)
    return _c_str(encoded) if encoded is not None else None


@dataclass(frozen=True)
class TextDelta:
    text: str

@dataclass(frozen=True)
class ReasoningDelta:
    """A chunk of a reasoning model's chain of thought.

    Concatenate ``text`` across deltas to rebuild the trace. Reasoning arrives
    before the text it leads to. It is not part of the user-facing answer.
    """
    text: str

@dataclass(frozen=True)
class ReasoningSignature:
    """Anthropic's signature for the thinking block that just streamed.

    The signature arrives after the block's text. It is replayed automatically
    when the assistant turn is sent back with a tool call, so callers only need
    it to persist a conversation themselves.
    """
    signature: str

@dataclass(frozen=True)
class ToolCallStart:
    tool_call_id: str
    name: str

@dataclass(frozen=True)
class ToolCallDelta:
    tool_call_id: str
    args_json: str

@dataclass(frozen=True)
class UsageUpdate:
    prompt_tokens: int
    completion_tokens: int
    total_tokens: int

@dataclass(frozen=True)
class Done:
    finish_reason: str

Event = Union[TextDelta, ReasoningDelta, ReasoningSignature, ToolCallStart,
              ToolCallDelta, UsageUpdate, Done]



def _c_char_p_value(ptr: Any) -> str:
    """Decode a ``char*`` returned by the FFI (NULL becomes "")."""
    value = ctypes.cast(ptr, ctypes.c_char_p).value
    return value.decode("utf-8") if value else ""

def _decode_event(payload: Any) -> Event:
    """Decode a JSON-decoded llm_response_chunk payload into an Event.

    ppx_deriving_yojson (the version in this repo) encodes variants as
    ``[Constructor, {fields}]``. A future ppx_yojson may switch to
    ``{"tag": "Constructor", ...}``; we accept both so an OCaml upgrade
    does not silently break the Python binding.
    """
    if isinstance(payload, list) and len(payload) == 2:
        tag = payload[0]
        fields = payload[1] if isinstance(payload[1], dict) else {}
    elif isinstance(payload, dict):
        tag = payload.get("tag") or payload.get("constructor")
        fields = payload
    else:
        return TextDelta(text=str(payload))

    if tag == "Text_delta":
        return TextDelta(text=fields.get("text", ""))
    if tag == "Reasoning_delta":
        return ReasoningDelta(text=fields.get("text", ""))
    if tag == "Reasoning_signature":
        return ReasoningSignature(signature=fields.get("signature", ""))
    if tag == "Tool_call_start":
        return ToolCallStart(
            tool_call_id=fields.get("tool_call_id", ""),
            name=fields.get("name", ""),
        )
    if tag == "Tool_call_delta":
        return ToolCallDelta(
            tool_call_id=fields.get("tool_call_id", ""),
            args_json=fields.get("args_json", ""),
        )
    if tag == "Usage_update":
        return UsageUpdate(
            prompt_tokens=int(fields.get("prompt_tokens", 0)),
            completion_tokens=int(fields.get("completion_tokens", 0)),
            total_tokens=int(fields.get("total_tokens", 0)),
        )
    if tag == "Done":
        finish_reason = fields.get("finish_reason", "stop")
        # finish_reason is itself a polymorphic variant: ["Stop"], ["Tool_calls"]
        if isinstance(finish_reason, list) and finish_reason:
            finish_reason = finish_reason[0]
        return Done(finish_reason=str(finish_reason).lower())
    return TextDelta(text=str(payload))


def _orphan_inspection(result_ptr: Any, label: str) -> Dict[str, Any]:
    """Decode an inspect/restore envelope, raising the runtime's error."""
    raw = _py_str(result_ptr)
    if not raw:
        raise PARInvokeError(f"{label} failed")
    parsed = json.loads(raw)
    if isinstance(parsed, dict) and "error" in parsed:
        raise PARInvokeError(parsed["error"])
    return cast(Dict[str, Any], parsed)


class _StreamReader:
    """Iterator over streaming chunks from a single invoke_stream call.

    v0.7.10: NO background daemon thread. ``par_stream_start`` enqueues
    work on the OCaml work_loop domain and returns immediately with a
    handle. Chunks flow back through a C-level per-handle queue;
    ``par_stream_poll`` blocks in pure C (pthread_cond_timedwait),
    holding NO OCaml domain slot. This eliminates the foreign-thread
    OCaml acquire that caused the v0.5.4 SIGABRT/hang under
    ``Domain.recommended_domain_count=2``.

    Cancel: per-handle atomic flag set by ``par_stream_cancel``; OCaml's
    ``on_chunk`` polls via ``caml_stream_cancel_state`` at chunk boundary.
    """

    _POLL_TIMEOUT_MS = 100

    _handle: Optional[int]
    _rt: Any
    _cancel_called: bool
    _completed: bool
    _gen: Optional[Generator[Event, None, None]]

    def cancel(self) -> None:
        if self._cancel_called or self._completed or not self._handle:
            return
        self._cancel_called = True
        try:
            _lib.par_stream_cancel(self._handle)
        except Exception:
            pass

    def __del__(self) -> None:
        try:
            self.cancel()
        except Exception:
            pass

    def __iter__(self) -> "_StreamReader":
        return self

    def __next__(self) -> Event:
        if self._gen is None:
            raise StopIteration
        return next(self._gen)

    @property
    def is_done(self) -> bool:
        """True once the stream completed or its handle was released."""
        return self._handle is None or self._completed

    def _poll_once(self, timeout_ms: int) -> Tuple[str, Optional[Event]]:
        """One poll. Returns ("event", Event) / ("pending", None) / ("done", None)."""
        ptr = _lib.par_stream_poll(self._handle, timeout_ms)
        if ptr == 1:  # PAR_STREAM_DONE sentinel (cffi returns int for c_void_p)
            self._completed = True
            final_raw = _lib.par_stream_take_final(self._handle)
            if final_raw:
                final = json.loads(_py_str(final_raw))
                status = final.get("status")
                if status == "cancelled":
                    return ("done", None)
                if status != "ok":
                    err = final.get("error", "stream failed")
                    raise PARInvokeError(f"invoke_stream failed: {err}")
            return ("done", None)
        if not ptr:
            return ("pending", None)
        raw = _py_str(ptr)
        payload = json.loads(raw)
        return (
            "event",
            _decode_event(
                payload["chunk"]
                if isinstance(payload, dict) and "chunk" in payload
                else payload
            ),
        )

    def poll_chunk(self, timeout_ms: int = 0) -> Optional[Event]:
        """Poll without entering the blocking iterator protocol.

        ``None`` means "nothing available right now"; ``is_done`` says
        whether the stream ended. Returns the next :class:`Event` otherwise.
        Used by :class:`~par_runtime.async_runtime.AsyncRuntime`.
        """
        if self._handle is None or self._completed:
            return None
        kind, event = self._poll_once(timeout_ms)
        if kind == "done":
            self.close()
            return None
        return event

    def close(self) -> None:
        """Cancel (if needed) and free the stream handle. Idempotent."""
        if not self._handle:
            return
        if not self._completed:
            _lib.par_stream_cancel(self._handle)
            while _lib.par_stream_poll(self._handle, 1000) != 1:
                pass
        _lib.par_stream_free(self._handle)
        self._handle = None

    def _gen_body(self) -> Generator[Event, None, None]:
        try:
            while True:
                kind, event = self._poll_once(self._POLL_TIMEOUT_MS)
                if kind == "done":
                    return
                if event is not None:
                    yield event
        finally:
            self.close()

    _gen = None

    def __init__(self, rt_handle: Any, agent_id: str, message: str,
                 extra_headers: Optional[Dict[str, str]] = None):
        self._handle = _lib.par_stream_start(
            rt_handle, _c_str(agent_id), _c_str(message),
            _headers_bytes(extra_headers))
        if not self._handle:
            raise PARInvokeError("par_stream_start returned NULL")
        self._rt = rt_handle
        self._cancel_called = False
        self._completed = False
        self._gen = self._gen_body()


class Runtime:
    """PAR Runtime — type-safe agent runtime with formal state guarantees.

    Usage:
        with Runtime('{"persistence": {"sqlite": "par.db"}}') as rt:
            rt.register_tool("echo", "Echoes input", '{"type": "object"}')
            rt.register_agent('{"id": "my-agent", ...}')
            result = rt.invoke("my-agent", "Hello!")
    """

    __slots__ = ("_handle", "_callback_ids")

    _handle: Any
    _callback_ids: Set[int]
    _callbacks: Dict[int, Any] = {}
    _callback_counter = itertools.count()

    def __init__(self, config_json: Union[str, Dict[str, Any], RuntimeConfig]):
        """Initialize PAR runtime.

        Args:
            config_json: A :class:`RuntimeConfig`, a config dict, or a JSON
                string. The typed object is converted at the FFI boundary, so
                the legacy string form keeps working unchanged.

        Raises:
            PARInitError: If initialization fails.
        """
        normalized = self._normalize_config(self._coerce_json(config_json, "config"))
        handle = _lib.par_init(_c_str(normalized))
        if not handle:
            raise PARInitError("Failed to initialize PAR runtime")
        self._handle: Any = handle
        self._callback_ids = set()

    @staticmethod
    def _coerce_json(value: Any, what: str) -> str:
        """Convert a typed model, dict or JSON string to the FFI string form."""
        if isinstance(value, str):
            return value
        to_json = getattr(value, "to_json", None)
        if callable(to_json):
            return cast(str, to_json())
        if isinstance(value, dict):
            try:
                return json.dumps(value)
            except (TypeError, ValueError) as exc:
                raise PARInitError(f"{what} is not JSON-serializable: {exc}")
        raise PARInitError(
            f"{what} must be a typed model, a dict, or a JSON string"
        )

    @staticmethod
    def _normalize_config(config_json: str) -> str:
        """Fill in required OCaml runtime_config fields that the Python
        caller may have omitted, so that the OCaml yojson decoder accepts
        the payload. Returns the original JSON if it already parses.
        """
        try:
            cfg = json.loads(config_json)
        except json.JSONDecodeError as e:
            raise PARInitError(f"config_json is not valid JSON: {e}")
        if not isinstance(cfg, dict):
            raise PARInitError("config_json must decode to a JSON object")

        defaults = {
            "default_quota": {
                "max_concurrent_tasks": 4,
                "max_concurrent_tools_per_agent": 2,
                "max_tokens_per_turn": None,
                "max_total_tokens": None,
            },
            "shutdown": {
                "drain_timeout": 5.0,
                "cancel_grace_period": 2.0,
                "flush_batch_size": 100,
            },
            "eval_limits": {"max_depth": 10, "max_node_visits": 1000},
            "llm_providers": [],
            "parallel_tool_execution": True,
            "event_retention_seconds": 604800.0,
            "event_bus": {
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
            },
        }
        for key, default in defaults.items():
            if key not in cfg:
                cfg[key] = default
            elif isinstance(default, dict) and isinstance(cfg[key], dict):
                for sub_key, sub_default in default.items():
                    cfg[key].setdefault(sub_key, sub_default)
        if "event_bus" in cfg and isinstance(cfg["event_bus"], dict):
            cfg["event_bus"].setdefault("buffer_capacity", 100)
            cfg["event_bus"].setdefault("dlq_enabled", False)
            cfg["event_bus"].setdefault("dlq_max_size", 10)
            cfg["event_bus"].setdefault("critical_event_types", [])
            if isinstance(cfg["event_bus"].get("delivery"), dict):
                cfg["event_bus"]["delivery"].setdefault("max_delivery_attempts", 3)
                cfg["event_bus"]["delivery"].setdefault("initial_retry_delay", 0.1)
                cfg["event_bus"]["delivery"].setdefault("retry_backoff", ["Fixed", 0.5])
                cfg["event_bus"]["delivery"].setdefault("delivery_timeout", 5.0)
        if "vector_store" in cfg and isinstance(cfg["vector_store"], dict):
            cfg["vector_store"].setdefault("backend", "sqlite_vec")
        if "persistence" in cfg and isinstance(cfg["persistence"], dict):
            p = cfg["persistence"]
            if "tag" in p and "contents" in p:
                tag = p["tag"]
                tag = tag[0].upper() + tag[1:] if tag else tag
                cfg["persistence"] = [tag, p["contents"]]
        if "llm_providers" in cfg and isinstance(cfg["llm_providers"], list):
            for entry in cfg["llm_providers"]:
                if isinstance(entry, list) and len(entry) == 2:
                    provider = entry[1]
                    if isinstance(provider, list) and len(provider) == 2:
                        tag, pcfg = provider[0], provider[1]
                        if isinstance(pcfg, dict):
                            if tag in ("Openai", "openai"):
                                pcfg.setdefault("prompt_cache_key", None)
        if isinstance(cfg.get("embedding_provider"), dict):
            embedding = cfg["embedding_provider"]
            headers = embedding.get("headers")
            if isinstance(headers, dict):
                embedding["headers"] = [
                    [str(key), str(value)] for key, value in headers.items()
                ]
        return json.dumps(cfg)

    def __enter__(self) -> "Runtime":
        return self

    def __exit__(self, exc_type: Any, exc_val: Any, exc_tb: Any) -> None:
        self.close()

    def __del__(self) -> None:
        if hasattr(self, "_handle"):
            self.close()

    def close(self) -> None:
        """Shut down the runtime and release resources."""
        if getattr(self, "_handle", None):
            _lib.par_shutdown(self._handle)
            self._handle = None
        for cb_id in getattr(self, "_callback_ids", ()):
            Runtime._callbacks.pop(cb_id, None)
        if hasattr(self, "_callback_ids"):
            self._callback_ids.clear()

    def _check_handle(self) -> None:
        if not self._handle:
            raise PARError("Runtime has been shut down")

    def register_tool(self, name: str, description: str, input_schema: str) -> None:
        """Register a tool with the runtime.

        Args:
            name: Tool name.
            description: Tool description.
            input_schema: JSON Schema for tool input.

        Raises:
            PARToolError: If registration fails.
        """
        self._check_handle()
        result = _lib.par_register_tool(
            self._handle,
            _c_str(name),
            _c_str(description),
            _c_str(input_schema),
        )
        if result != 0:
            raise PARToolError(f"Failed to register tool: {name}")

    def register_tool_with_handler(self, name: str, description: str,
                                   input_schema: str,
                                   handler: Callable[[str], str]) -> None:
        """Register a tool with a Python callback handler.

        Args:
            name: Tool name.
            description: Tool description.
            input_schema: JSON Schema for tool input.
            handler: Python callable (str) -> str that processes tool input
                     JSON and returns output JSON.

        Raises:
            PARToolError: If registration fails.
        """
        self._check_handle()

        def _wrapper(handler_id: int, input_json: bytes) -> bytes:
            try:
                result = handler(input_json.decode("utf-8"))
                return result.encode("utf-8")
            except Exception as e:
                return json.dumps({"error": str(e)}).encode("utf-8")

        c_callback = _PYTHON_TOOL_CALLBACK(_wrapper)

        handler_id = next(Runtime._callback_counter)
        Runtime._callbacks[handler_id] = c_callback

        _lib.par_store_python_handler(handler_id, c_callback)

        result = _lib.par_register_tool_with_handler(
            self._handle,
            _c_str(name),
            _c_str(description),
            _c_str(input_schema),
            handler_id,
        )
        if result != 0:
            Runtime._callbacks.pop(handler_id, None)
            raise PARToolError(f"Failed to register tool with handler: {name}")
        self._callback_ids.add(handler_id)

    def set_trace_callbacks(
        self,
        on_start: Callable[[Dict[str, Any]], None],
        on_end: Callable[[Dict[str, Any], str], None],
    ) -> None:
        """Install a host tracer (v0.18 W2). Spans arrive as decoded dicts.

        ``on_start`` receives the span; ``on_end`` receives it plus one of
        ``"ok"``, ``"error"`` or ``"cancelled"``. The default runtime tracer is
        a no-op, so not calling this keeps the zero-overhead path. Callbacks
        run on the runtime's OCaml domain and must not call back into the FFI.
        """
        self._check_handle()

        def _start(payload: bytes, _status: bytes) -> None:
            try:
                on_start(json.loads(payload.decode("utf-8")))
            except Exception:
                pass

        def _end(payload: bytes, status: bytes) -> None:
            try:
                on_end(json.loads(payload.decode("utf-8")),
                       status.decode("utf-8"))
            except Exception:
                pass

        c_start = _TRACE_CALLBACK(_start)
        c_end = _TRACE_CALLBACK(_end)
        start_id = next(Runtime._callback_counter)
        end_id = next(Runtime._callback_counter)
        Runtime._callbacks[start_id] = c_start
        Runtime._callbacks[end_id] = c_end
        self._callback_ids.add(start_id)
        self._callback_ids.add(end_id)
        _lib.par_store_trace_handler(start_id, c_start)
        _lib.par_store_trace_handler(end_id, c_end)
        _lib.par_set_tracer_callbacks(self._handle, start_id, end_id)

    def set_tool_layer(self, name: str, layer: str) -> None:
        """Move a registered tool between the always and searchable layers.

        ``layer`` is ``"always"`` or ``"searchable"``. Searchable tools are
        hidden from the provider when ``max_tool_schema_tokens`` triggers
        progressive mode, until ``tool_search`` promotes them.

        Raises:
            PARToolError: If the tool is not registered.
        """
        self._check_handle()
        result = _lib.par_set_tool_layer(
            self._handle, _c_str(name), _c_str(layer))
        if result != 0:
            raise PARToolError(f"Failed to set layer for tool: {name}")

    def register_agent(
        self, config_json: Union[str, Dict[str, Any], AgentConfig]
    ) -> None:
        """Register an agent from an :class:`AgentConfig`, dict or JSON string.

        Args:
            config_json: Agent definition. Typed objects are converted at the
                FFI boundary; the legacy JSON-string form is unchanged.

        Raises:
            PARError: If registration fails.
        """
        normalized = self._coerce_json(config_json, "agent config")
        self._check_handle()
        result = _lib.par_register_agent(self._handle, _c_str(normalized))
        if result != 0:
            raise PARError("Failed to register agent")

    def register_agent_as_tool(
        self,
        agent_id: str,
        *,
        tool_name: str | None = None,
        description: str | None = None,
        max_depth: int = 3,
        inherit_cancellation: bool = True,
    ) -> None:
        """Register an existing agent as a callable tool.

        Args:
            agent_id: ID of the previously registered agent.
            tool_name: Tool name (default: ``"agent_" + agent_id``).
            description: Tool description for the LLM.
            max_depth: Maximum nesting depth (default 3).
            inherit_cancellation: If True, parent cancellation propagates.

        Raises:
            PARError: If the agent is not found or registration fails.
        """
        self._check_handle()
        payload: Dict[str, Any] = {"agent_id": agent_id}
        if tool_name is not None:
            payload["tool_name"] = tool_name
        if description is not None:
            payload["description"] = description
        payload["max_depth"] = max_depth
        payload["inherit_cancellation"] = inherit_cancellation
        result = _lib.par_register_agent_as_tool(
            self._handle, _c_str(json.dumps(payload)))
        if result != 0:
            raise PARError(f"Failed to register agent as tool: {agent_id}")

    def register_skill(self, descriptor_json: str) -> None:
        self._check_handle()
        result = _lib.par_register_skill(self._handle, _c_str(descriptor_json))
        if result != 0:
            raise PARError(f"Failed to register skill (code {result})")

    def replace_skill(self, descriptor_json: str) -> None:
        """Replace an existing skill (descriptor and activation).

        Unlike a re-``register_skill``, this applies a rewritten skill's
        frontmatter (prompt override, tool filter, trigger). The id must
        already exist.

        Raises:
            PARError: If the runtime handle is invalid, the descriptor is
                malformed, or the id is not registered.
        """
        self._check_handle()
        result = _lib.par_replace_skill(self._handle, _c_str(descriptor_json))
        if result != 0:
            raise PARError(f"Failed to replace skill (code {result})")

    def unregister_skill(self, skill_id: str) -> None:
        """Remove a skill by id so a rewritten definition can be registered.

        Raises:
            PARError: If the runtime handle is invalid or the id is not
                registered.
        """
        self._check_handle()
        result = _lib.par_unregister_skill(self._handle, _c_str(skill_id))
        if result != 0:
            raise PARError(f"Failed to unregister skill (code {result})")

    def list_skills(self) -> List[Any]:
        self._check_handle()
        ptr = _lib.par_list_skills(self._handle)
        if not ptr:
            return []
        try:
            raw = _c_char_p_value(ptr)
            return json.loads(raw) if raw else []
        finally:
            _free(ptr)

    def set_user_activated_skills(self, skills: list[str]) -> None:
        self._check_handle()
        rc = _lib.par_set_user_activated_skills(
            self._handle, json.dumps(skills).encode("utf-8"))
        if rc != 0:
            raise PARError(f"set_user_activated_skills failed (code {rc})")

    def clear_user_activated_skills(self) -> None:
        self.set_user_activated_skills([])

    def get_user_activated_skills(self) -> list[str]:
        self._check_handle()
        ptr = _lib.par_get_user_activated_skills(self._handle)
        if not ptr:
            return []
        try:
            raw = _c_char_p_value(ptr)
            return json.loads(raw) if raw else []
        finally:
            _free(ptr)

    def list_llm_providers(self) -> list[str]:
        """List registered LLM provider ids (v0.5.4 PAR-tiu)."""
        self._check_handle()
        ptr = _lib.par_list_llm_providers(self._handle)
        if not ptr:
            return []
        try:
            raw = _c_char_p_value(ptr)
            return json.loads(raw) if raw else []
        finally:
            _free(ptr)

    def list_models(self, provider_id: Optional[str] = None) -> List[str]:
        """List models exposed by a provider (default: the current default).

        Raises:
            PARError: If the provider is unknown or does not support listing.
        """
        self._check_handle()
        result_ptr = _lib.par_list_models(
            self._handle, _c_str(provider_id or ""))
        raw = _py_str(result_ptr)
        if not raw:
            raise PARError("list_models returned empty result")
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARError(parsed["error"])
        return [str(model) for model in parsed]

    def set_default_llm_provider(self, provider_id: str) -> None:
        """Switch the default LLM provider (v0.5.4 PAR-tiu).

        Raises PARError if [provider_id] is not registered.
        """
        self._check_handle()
        rc = _lib.par_set_default_llm_provider(
            self._handle, _c_str(provider_id))
        if rc != 0:
            raise PARError(
                f"set_default_llm_provider failed: {provider_id!r}")

    def set_session_id(self, session_id: str) -> None:
        """Set the session id for this runtime (v0.5.4 PAR-mkm)."""
        self._check_handle()
        _lib.par_set_session_id(self._handle, _c_str(session_id))

    def get_session_id(self) -> str:
        """Return the current session id, lazy-initializing if needed."""
        self._check_handle()
        ptr = _lib.par_get_session_id(self._handle)
        if not ptr:
            return ""
        try:
            return _c_char_p_value(ptr)
        finally:
            _free(ptr)

    def save_conversation(self, *, scope: Optional[str] = None) -> int:
        """Persist the current conversation. Returns 0 on success.

        Args:
            scope: Optional scope string (e.g., workspace_id, tenant_id).
                When set, the conversation is stored with this scope and
                only visible to load_most_recent_conversation calls with
                the same scope. When omitted, the conversation is stored
                without a scope (visible to unscoped loads).
        """
        self._check_handle()
        # ctypes.c_char_p marshals Python None to C NULL → OCaml None.
        scope_bytes = _c_str(scope) if scope is not None else None
        return int(_lib.par_save_conversation(self._handle, scope_bytes))

    def load_conversation(self, session_id: str) -> Optional[bool]:
        """Load a conversation by session id. Returns None if not found."""
        self._check_handle()
        rc = _lib.par_load_conversation(
            self._handle, _c_str(session_id))
        if rc == 0:
            return True
        return None

    def load_most_recent_conversation(
        self, *, scope: Optional[str] = None
    ) -> Optional[Dict[str, Any]]:
        """Return the newest conversation, or ``None`` when the store is empty.

        The result is ``{"session_id": str, "conversation": dict}``. ``scope``
        filters exactly like :meth:`save_conversation`.
        """
        self._check_handle()
        result_ptr = _lib.par_load_most_recent_conversation(
            self._handle, _c_str(scope) if scope is not None else None)
        raw = _py_str(result_ptr)
        if not raw or raw == "null":
            return None
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARError(parsed["error"])
        return cast(Dict[str, Any], parsed)

    def list_conversations(self, *, scope: Optional[str] = None,
                           limit: int = 50) -> List[Dict[str, Any]]:
        """List sessions from the conversations table, newest first.

        Unlike event-based session listing, this includes sessions that were
        saved but never emitted an event (for example a forked branch).

        Args:
            scope: Optional scope filter.
            limit: Maximum number of rows (default 50).

        Returns:
            A list of ``{"session_id", "updated_at", "turn_count", "scope"}``
            objects.
        """
        self._check_handle()
        scope_bytes = _c_str(scope) if scope is not None else None
        result_ptr = _lib.par_load_conversations(
            self._handle, scope_bytes, limit)
        raw = _py_str(result_ptr)
        if not raw:
            return []
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARError(parsed["error"])
        return cast(List[Dict[str, Any]], parsed.get("conversations", []))

    def delete_session(self, session_id: str) -> Dict[str, Any]:
        """Atomically delete one saved session.

        Removes its conversation, messages/search rows, events, task metadata,
        durable invoke checkpoints/leases, and pending approvals. Missing
        sessions return zero counts. The id is tombstoned so an in-flight save
        cannot silently recreate it.
        """
        self._check_handle()
        result = _py_str(
            _lib.par_delete_session(self._handle, _c_str(session_id)))
        parsed = json.loads(result)
        if "error" in parsed:
            raise PARError(parsed["error"])
        return cast(Dict[str, Any], parsed)

    def search_conversation_history(
        self,
        query: str,
        *,
        scope: Optional[str] = None,
        session_id: Optional[str] = None,
        limit: int = 10,
    ) -> List[Dict[str, Any]]:
        """Full-text search over stored conversation messages.

        Args:
            query: Search text. Tokens are treated literally and combined with
                AND; FTS operators cannot break the query.
            scope: Optional scope filter (matches the saved conversation's scope).
            session_id: Restrict the search to one conversation.
            limit: Maximum number of hits (default 10, clamped to 1..100).

        Returns:
            Best match first: ``{"session_id", "seq", "role", "snippet"}``
            objects. An empty or whitespace-only query returns ``[]``.
        """
        self._check_handle()
        scope_bytes = _c_str(scope) if scope is not None else None
        session_bytes = _c_str(session_id) if session_id is not None else None
        result_ptr = _lib.par_search_conversation_history(
            self._handle, _c_str(query), scope_bytes, session_bytes, limit)
        raw = _py_str(result_ptr)
        if not raw:
            return []
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARError(parsed["error"])
        return cast(List[Dict[str, Any]], parsed.get("results", []))

    def reindex_conversation_search(self, *, scope: Optional[str] = None) -> int:
        """Migrate v1 sessions into the per-message store and search index.

        One-time upgrade helper; idempotent. Returns the number of sessions
        migrated. Sessions already in the v2 layout are skipped.
        """
        self._check_handle()
        scope_bytes = _c_str(scope) if scope is not None else None
        result_ptr = _lib.par_reindex_conversation_search(
            self._handle, scope_bytes)
        raw = _py_str(result_ptr)
        if not raw:
            return 0
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARError(parsed["error"])
        return int(parsed.get("reindexed", 0))

    def load_tool_result(self, tool_call_id: str, *,
                         session_id: Optional[str] = None) -> Optional[str]:
        """Return the stored text of a finished tool call, or ``None``.

        Use the ``tool_call_id`` carried by ``Tool_completed`` /
        ``Tool_invoked`` events. ``session_id`` defaults to the runtime's
        current session. Returns ``None`` when the result was not stored
        (persistence disabled, ``save=False``, or an unknown id). Rich content
        such as images is only in the conversation; this returns text.
        """
        self._check_handle()
        session_bytes = _c_str(session_id) if session_id is not None else None
        result_ptr = _lib.par_load_tool_result(
            self._handle, session_bytes, _c_str(tool_call_id))
        raw = _py_str(result_ptr)
        if not raw:
            return None
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARError(parsed["error"])
        value = parsed.get("result") if isinstance(parsed, dict) else None
        return str(value) if value is not None else None

    def _invoke_json(self, agent_id: str, message: str,
                     *, save: Optional[bool] = None, update_current: Optional[bool] = None,
                     durable: bool = False, invoke_id: Optional[str] = None,
                     extra_headers: Optional[Dict[str, str]] = None) -> str:
        """Run an invoke and return the raw JSON envelope."""
        self._check_handle()
        save_flag = bool(save) if save is not None else False
        update_flag = bool(update_current) if update_current is not None else True
        headers_json = _headers_bytes(extra_headers)
        if durable or invoke_id is not None:
            if save is None and update_current is None:
                result_ptr = _lib.par_invoke_durable(
                    self._handle, _c_str(agent_id), _c_str(message),
                    _c_str(invoke_id or ""), headers_json,
                )
            else:
                result_ptr = _lib.par_invoke_durable_ext(
                    self._handle, _c_str(agent_id), _c_str(message),
                    _c_str(invoke_id or ""),
                    ctypes.c_int(1 if save_flag else 0),
                    ctypes.c_int(1 if update_flag else 0),
                    headers_json,
                )
        elif save is not None or update_current is not None or extra_headers:
            result_ptr = _lib.par_invoke_ext(
                self._handle, _c_str(agent_id), _c_str(message),
                ctypes.c_int(1 if save_flag else 0),
                ctypes.c_int(1 if update_flag else 0),
                headers_json,
            )
        else:
            result_ptr = _lib.par_invoke(
                self._handle, _c_str(agent_id), _c_str(message)
            )
        result = _py_str(result_ptr)
        if not result:
            raise PARInvokeError(f"Invoke failed for agent: {agent_id}")
        try:
            parsed = json.loads(result)
            if isinstance(parsed, dict) and "error" in parsed:
                raise PARInvokeError(parsed["error"])
        except json.JSONDecodeError:
            pass
        return result

    def invoke(self, agent_id: str, message: str,
               *, save: Optional[bool] = None, update_current: Optional[bool] = None,
               durable: bool = False, invoke_id: Optional[str] = None,
               extra_headers: Optional[Dict[str, str]] = None) -> str:
        """Invoke an agent and return the raw JSON envelope.

        .. deprecated::
            Returns the ``llm_response`` JSON as a string and is scheduled for
            removal in v1.0. Use :meth:`invoke_result` for the typed
            :class:`~par_runtime.models.InvokeResult`.

        ``durable=True`` (or naming the run with ``invoke_id``) checkpoints the
        invoke after every completed tool batch and removes the checkpoint on
        every terminal outcome. Supply ``invoke_id`` when the run must be
        recoverable after a crash: read the id back from the envelope's
        ``invoke_id`` field, or pass your own business key here. Durability
        requires a real persistence backend and is rejected on the noop one.

        ``save`` and ``update_current`` are independent of durability and are
        forwarded to the runtime when supplied (the runtime defaults are
        ``save=False`` and ``update_current=True``). The Python binding does
        not expose ``cancellation_token``, ``on_chunk`` or ``on_tool_event`` on
        this method; use :meth:`invoke_stream` for incremental output.
        """
        warnings.warn(
            "Runtime.invoke() returns the raw JSON envelope and will be "
            "removed in v1.0; use Runtime.invoke_result() instead.",
            DeprecationWarning,
            stacklevel=2,
        )
        return self._invoke_json(
            agent_id, message, save=save, update_current=update_current,
            durable=durable, invoke_id=invoke_id, extra_headers=extra_headers,
        )

    def invoke_result(self, agent_id: str, message: str,
                      *, save: Optional[bool] = None, update_current: Optional[bool] = None,
                      durable: bool = False, invoke_id: Optional[str] = None,
                      extra_headers: Optional[Dict[str, str]] = None
                      ) -> InvokeResult:
        """Invoke an agent and return a typed :class:`InvokeResult`.

        Same runtime semantics and keyword arguments as :meth:`invoke`;
        the envelope is decoded into ``text`` / ``tool_calls`` /
        ``finish_reason`` / ``usage`` / ``model``.
        """
        return InvokeResult.from_json(
            self._invoke_json(
                agent_id, message, save=save,
                update_current=update_current, durable=durable,
                invoke_id=invoke_id, extra_headers=extra_headers,
            )
        )

    def recover_invoke(self, invoke_id: str, *,
                       save: Optional[bool] = None, update_current: Optional[bool] = None,
                       on_cancel: str = "discard") -> str:
        """Resume a durable invoke that was interrupted by a crash.

        Only ids rehydrated at runtime startup are eligible, and a run still in
        flight in this process is refused — recovering a live run would execute
        it twice. Semantics are at-least-once: steps recorded before the
        checkpoint do not run again, a tool that was executing when the process
        died runs again.

        ``save`` and ``update_current`` are forwarded to the runtime when
        supplied (the runtime defaults are ``save=False`` and
        ``update_current=True``). The Python binding does not expose
        ``cancellation_token``, ``on_chunk``, ``on_tool_event``, ``workspace``
        or ``system_prompt_appendix`` here; recovery uses the runtime defaults
        and returns the final envelope.

        ``on_cancel`` is ``"discard"`` (default, historical behaviour: a
        cancelled recovery removes the checkpoint) or
        ``"keep_checkpoint"`` (leave the checkpoint and orphan entry in place
        so the run can be recovered again later).

        Returns the same JSON envelope as ``invoke``.
        """
        if on_cancel not in ("discard", "keep_checkpoint"):
            raise ValueError(
                "on_cancel must be 'discard' or 'keep_checkpoint'")
        self._check_handle()
        save_flag = bool(save) if save is not None else False
        update_flag = bool(update_current) if update_current is not None else True
        keep_flag = 1 if on_cancel == "keep_checkpoint" else 0
        if keep_flag:
            result_ptr = _lib.par_recover_invoke_policy(
                self._handle, _c_str(invoke_id),
                ctypes.c_int(1 if save_flag else 0),
                ctypes.c_int(1 if update_flag else 0),
                ctypes.c_int(1),
            )
        elif save is None and update_current is None:
            result_ptr = _lib.par_recover_invoke(
                self._handle, _c_str(invoke_id))
        else:
            result_ptr = _lib.par_recover_invoke_ext(
                self._handle, _c_str(invoke_id),
                ctypes.c_int(1 if save_flag else 0),
                ctypes.c_int(1 if update_flag else 0),
            )
        result = _py_str(result_ptr)
        if not result:
            raise PARInvokeError(f"recover_invoke failed for id: {invoke_id}")
        parsed = json.loads(result)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARInvokeError(parsed["error"])
        return result

    def list_orphaned_invokes(self) -> List[Dict[str, Any]]:
        """Durable invokes rehydrated at startup as orphans.

        Each entry is ``{"invoke_id": ..., "agent_id": ...}``. These are the
        only ids :meth:`recover_invoke` accepts.
        """
        self._check_handle()
        result_ptr = _lib.par_list_orphaned_invokes(self._handle)
        raw = _py_str(result_ptr)
        if not raw:
            raise PARInvokeError("list_orphaned_invokes failed")
        return cast(List[Dict[str, Any]], json.loads(raw))

    def list_orphaned_invoke_infos(self) -> List[Dict[str, Any]]:
        """Orphan metadata for a recovery picker, newest first.

        Each entry carries ``invoke_id``, ``agent_id``, ``session_id``,
        ``updated_at``, ``iteration``, ``message_count``,
        ``estimated_context_tokens``, ``status`` (``"interrupted"`` or
        ``"awaiting_approval"``) and ``pending_approval``.
        """
        self._check_handle()
        result_ptr = _lib.par_list_orphaned_invoke_infos(self._handle)
        raw = _py_str(result_ptr)
        if not raw:
            raise PARInvokeError("list_orphaned_invoke_infos failed")
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARInvokeError(parsed["error"])
        return cast(List[Dict[str, Any]], parsed)

    def inspect_orphaned_invoke(self, invoke_id: str) -> Dict[str, Any]:
        """Load ``{"info": ..., "conversation": ...}`` without consuming it.

        No model request and no tool execution happen here.
        """
        self._check_handle()
        result_ptr = _lib.par_inspect_orphaned_invoke(
            self._handle, _c_str(invoke_id))
        return _orphan_inspection(result_ptr, "inspect_orphaned_invoke")

    def restore_orphaned_invoke(self, invoke_id: str) -> Dict[str, Any]:
        """Consume an orphan and return ``{"info", "conversation"}``.

        No model request and no tool execution happen here; the checkpoint is
        removed, so no later :meth:`recover_invoke` can run it. A run waiting
        for an approval decision keeps its approvals row, so
        :meth:`resume_approval` still owns that decision.
        """
        self._check_handle()
        result_ptr = _lib.par_restore_orphaned_invoke(
            self._handle, _c_str(invoke_id))
        return _orphan_inspection(result_ptr, "restore_orphaned_invoke")

    def discard_orphaned_invoke(self, invoke_id: str) -> None:
        """Remove an orphan: checkpoint, approvals row and lease.

        All-or-nothing across the store; the runtime orphan entry is dropped
        only after the persistence transaction succeeds.
        """
        self._check_handle()
        result_ptr = _lib.par_discard_orphaned_invoke(
            self._handle, _c_str(invoke_id))
        raw = _py_str(result_ptr)
        if not raw:
            raise PARInvokeError("discard_orphaned_invoke failed")
        parsed = json.loads(raw)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARInvokeError(parsed["error"])
        return None

    def invoke_content(
        self, agent_id: str, content: list[ContentBlock], *,
        save: bool = False, update_current: bool = True,
        extra_headers: Optional[Dict[str, str]] = None,
    ) -> str:
        """Invoke with text and image blocks built by the content helpers.

        Returns the same JSON envelope as ``invoke``. ``save`` persists the
        conversation; ``update_current=False`` avoids replacing shared current
        state. Malformed content raises PARInvokeError before provider I/O.
        """
        self._check_handle()
        result_ptr = _lib.par_invoke_content(
            self._handle, _c_str(agent_id), _c_str(json.dumps(content)),
            int(save), int(update_current),
            _headers_bytes(extra_headers),
        )
        result = _py_str(result_ptr)
        if not result:
            raise PARInvokeError(f"invoke_content failed for agent: {agent_id}")
        parsed = json.loads(result)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARInvokeError(parsed["error"])
        return result

    def invoke_start(self, agent_id: str, message: str,
                     *, save: Optional[bool] = None, update_current: Optional[bool] = None,
                     extra_headers: Optional[Dict[str, str]] = None) -> str:
        self._check_handle()
        handle_id = _lib.par_invoke_start(
            self._handle, _c_str(agent_id), _c_str(message),
            ctypes.c_int(1 if save else 0),
            ctypes.c_int(1 if update_current else 0),
            _headers_bytes(extra_headers),
        )
        if handle_id < 0:
            raise PARInvokeError("invoke_start failed (handle registry full or OCaml error)")
        return str(handle_id)

    def invoke_poll(self, handle_id: str, timeout_ms: int = 0) -> Dict[str, Any]:
        self._check_handle()
        result_ptr = _lib.par_invoke_poll(int(handle_id), timeout_ms)
        if not result_ptr:
            return {"status": "error", "error": "handle not found or already consumed"}
        raw = _py_str(result_ptr)
        if not raw:
            return {"status": "error", "error": "empty poll result"}
        try:
            parsed = json.loads(raw)
            if isinstance(parsed, dict) and "error" in parsed and "status" not in parsed:
                return {"status": "error", "error": parsed["error"]}
            return cast(Dict[str, Any], parsed)
        except json.JSONDecodeError:
            return {"status": "error", "error": f"invalid JSON from poll: {raw[:200]}"}

    def invoke_cancel(self, handle_id: str) -> None:
        self._check_handle()
        _lib.par_invoke_cancel(int(handle_id))

    def invoke_generate(
        self,
        agent_id: str,
        message: str,
        *,
        save: Optional[bool] = None,
        update_current: Optional[bool] = None,
    ) -> Dict[str, Any]:
        self._check_handle()
        if save is not None or update_current is not None:
            result_ptr = _lib.par_generate_ext(
                self._handle, _c_str(agent_id), _c_str(message),
                ctypes.c_int(1 if save else 0),
                ctypes.c_int(1 if update_current else 0),
            )
        else:
            result_ptr = _lib.par_generate(
                self._handle, _c_str(agent_id), _c_str(message)
            )
        result = _py_str(result_ptr)
        if not result:
            raise PARInvokeError(f"Generate failed for agent: {agent_id}")
        try:
            parsed = json.loads(result)
        except json.JSONDecodeError as e:
            raise PARInvokeError(f"Generate returned invalid JSON: {e}") from e
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARInvokeError(parsed["error"])
        if isinstance(parsed, dict) and parsed.get("status") == "ok":
            return cast(Dict[str, Any], parsed["result"])
        raise PARInvokeError(f"Unexpected generate response: {result[:200]}")

    def embed(self, messages: List[str]) -> List[List[float]]:
        """Embed a batch of texts.

        Args:
            messages: List of text strings to embed.

        Returns:
            List of embedding vectors (each a list of floats).

        Raises:
            PARError: If embedding fails.
        """
        self._check_handle()
        messages_json = json.dumps(messages)
        result_ptr = _lib.par_embed(self._handle, _c_str(messages_json))
        result = _py_str(result_ptr)
        if not result:
            raise PARError("Embed failed: null result from runtime")
        parsed = json.loads(result)
        if isinstance(parsed, dict) and "error" in parsed:
            raise PARError(parsed["error"])
        return [[float(x) for x in vec] for vec in parsed]

    def add_documents(self, documents: List[Union[str, Dict[str, Any]]]) -> int:
        """Add documents to the runtime's internal vector store for RAG.

        Documents are embedded via the configured provider and stored
        in the vector store. The store backend is determined by the
        ``vector_store`` config field:

        - ``{"backend": "hnsw", "dimension": N}`` — in-memory HNSW index
          (fast approximate nearest-neighbor).
        - ``{"backend": "sqlite_vec"}`` or omitted — sqlite-vec extension
          (default, in-memory sqlite-vec index).

        The vector store is created lazily on first call.

        Args:
            documents: List of text strings or dicts with id/content/metadata.

        Returns:
            Number of documents added.

        Raises:
            PARError: If embedding or storage fails.
        """
        self._check_handle()
        docs_json = json.dumps(documents)
        result = _lib.par_add_documents(self._handle, _c_str(docs_json))
        if result < 0:
            raise PARError(f"add_documents failed with code {result}")
        return int(result)

    def load_document(self, path: str) -> List[Dict[str, Any]]:
        """Load a single document file. Extension auto-detects loader.

        Supported extensions: .txt, .md, .html/.htm, .csv, .pdf.

        Args:
            path: Path to the document file.

        Returns:
            List of dicts with keys: content (str), metadata (dict), source (str).

        Raises:
            RuntimeError: If loading fails or extension is unsupported.
        """
        self._check_handle()
        result_ptr = _lib.par_load_document(self._handle, _c_str(path))
        raw = _py_str(result_ptr)
        if not raw:
            raise RuntimeError("load_document returned empty result")
        result = json.loads(raw)
        if isinstance(result, dict) and "error" in result:
            raise RuntimeError(result["error"])
        return cast(List[Dict[str, Any]], result)

    def load_directory(self, path: str, loaders: Optional[Dict[str, str]] = None) -> List[Dict[str, Any]]:
        """Recursively load all supported files in a directory.

        Args:
            path: Path to the directory.
            loaders: Optional extension-to-loader mapping dict.
                     Keys are extensions (e.g. ".txt"), values are loader
                     names ("text", "markdown", "html", "csv", "pdf").
                     If None, uses the default mapping.

        Returns:
            List of dicts with keys: content (str), metadata (dict), source (str).

        Raises:
            RuntimeError: If loading fails.
        """
        self._check_handle()
        loaders_json = json.dumps(loaders).encode("utf-8") if loaders else b""
        result_ptr = _lib.par_load_directory(
            self._handle, _c_str(path), loaders_json)
        raw = _py_str(result_ptr)
        if not raw:
            raise RuntimeError("load_directory returned empty result")
        result = json.loads(raw)
        if isinstance(result, dict) and "error" in result:
            raise RuntimeError(result["error"])
        return cast(List[Dict[str, Any]], result)

    def invoke_with_rag(self, agent_id: str, message: str, k: int = 4) -> str:
        """Invoke an agent with RAG-augmented context.

        Embeds the query, retrieves top-k documents from the internal
        vector store, augments the prompt with retrieved context, and
        invokes the agent.

        Args:
            agent_id: The agent's identifier.
            message: The user message.
            k: Number of documents to retrieve (default 4).

        Returns:
            JSON response string.

        Raises:
            PARError: If invocation fails.
        """
        self._check_handle()
        result_ptr = _lib.par_invoke_with_rag(
            self._handle, _c_str(agent_id), _c_str(message), _c_str(str(k))
        )
        result = _py_str(result_ptr)
        if not result:
            raise PARError(f"invoke_with_rag failed for agent: {agent_id}")
        try:
            parsed = json.loads(result)
            if isinstance(parsed, dict) and "error" in parsed:
                raise PARError(parsed["error"])
        except json.JSONDecodeError:
            pass
        return result

    def invoke_stream(self, agent_id: str, message: str,
                      *, extra_headers: Optional[Dict[str, str]] = None
                      ) -> "_StreamReader":
        """Invoke an agent and yield each LLM response chunk as an Event.

        v0.7.10: No background thread. ``par_stream_start`` enqueues work
        on the OCaml work_loop domain and returns immediately; chunks flow
        back through a C-level per-handle queue polled via
        ``par_stream_poll`` (pure C, no OCaml domain slot held). The
        per-iterator ``cancel()`` method interrupts via a per-handle
        atomic flag (no more global cancel-state collisions between
        concurrent streams).

        Earlier versions (v0.5.3–v0.7.9) used a Python daemon thread that
        acquired the OCaml runtime from a foreign thread, which caused
        PAR-7be (SIGABRT under OCaml 5.x domain slot exhaustion).
        v0.7.10 eliminates that failure mode by construction.

        Breaking early from this iterator cancels the stream and frees
        the handle (drain-to-completion in ``__del__`` if needed).

        Raises:
            PARInvokeError: if OCaml returns an error.
            PARError: if the runtime has been shut down.

        Example:
            for event in rt.invoke_stream("agent", "hello"):
                if isinstance(event, TextDelta):
                    print(event.text, end="", flush=True)
        """
        self._check_handle()
        return _StreamReader(self._handle, agent_id, message, extra_headers)

    def cancel_stream(self) -> None:
        """Deprecated: use the iterator's ``.cancel()`` method instead.

        v0.7.10 replaced the global cancel mechanism with per-stream-handle
        cancel. This method now emits a DeprecationWarning and is a no-op
        for streams started via ``invoke_stream()`` (which use the new
        per-handle API). To cancel an in-flight stream, call ``.cancel()``
        on the iterator returned by ``invoke_stream()``.

        Kept for ABI compatibility with any C-level callers that still
        use ``par_cancel_stream`` directly.
        """
        import warnings
        warnings.warn(
            "Runtime.cancel_stream() is deprecated since v0.7.10. "
            "Use iterator.cancel() on the object returned by invoke_stream().",
            DeprecationWarning,
            stacklevel=2,
        )
        self._check_handle()
        _lib.par_cancel_stream(self._handle)

    def invoke_structured(self, agent_id: str, message: str,
                          response_schema: Dict[str, Any]) -> Dict[str, Any]:
        """Invoke an agent with structured output constraint.

        Args:
            agent_id: The agent's identifier.
            message: The user message.
            response_schema: JSON Schema dict describing the desired output.

        Returns:
            Parsed JSON dict matching response_schema.

        Raises:
            PARInvokeError: If invocation fails or output doesn't match schema.
        """
        self._check_handle()
        schema_json = json.dumps(response_schema)
        result_ptr = _lib.par_invoke_structured(
            self._handle, _c_str(agent_id), _c_str(message), _c_str(schema_json)
        )
        result = _py_str(result_ptr)
        if not result:
            raise PARInvokeError(f"Invoke_structured failed for agent: {agent_id}")
        try:
            parsed = json.loads(result)
            if isinstance(parsed, dict) and "status" in parsed:
                if parsed["status"] == "ok":
                    value = parsed["value"]
                    return value if isinstance(value, dict) else json.loads(value)
                if "message" in parsed:
                    raise PARInvokeError(parsed["message"])
            if isinstance(parsed, dict) and "error" in parsed:
                raise PARInvokeError(parsed["error"])
        except json.JSONDecodeError:
            pass
        raise PARInvokeError(f"Invoke_structured returned unexpected: {result}")

    def register_approval_handler(
        self,
        handler: Union[Callable[[Dict[str, Any]], Union[Dict[str, Any], str]], str],
        *,
        secret: str = "",
        timeout: float = 300.0,
    ) -> None:
        """Register a global approval handler for HITL workflows.

        Sets a default approval handler that applies to all agents that
        do not have their own handler. Agents registered after this call
        also inherit the handler.

        Args:
            handler: A callable ``(ctx: dict) -> dict|str`` for sync mode,
                or a URL string for webhook mode.
            secret: HMAC secret for webhook mode (ignored for sync).
            timeout: Timeout in seconds for webhook mode (ignored for sync).

        Raises:
            TypeError: If handler is neither callable nor str.
            PARError: If registration fails.

        .. warning::
            **Sync approval callbacks run inside the OCaml work_loop context.**
            The callback **MUST NOT** call back into ``par_*`` functions
            (``Runtime.invoke``, ``Runtime.resume_approval``, etc.) — doing
            so will deadlock on ``ocaml_lock``. If the handler needs to
            interact with PAR, route through an async queue (e.g.
            ``queue.Queue``) consumed by a separate thread.
        """
        self._check_handle()
        if callable(handler):
            def _wrapper(_handler_id: int, context_json: bytes) -> bytes:
                try:
                    ctx = json.loads(context_json.decode("utf-8"))
                    result = handler(ctx)
                    if isinstance(result, str):
                        return result.encode("utf-8")
                    return json.dumps(result).encode("utf-8")
                except Exception as e:
                    return json.dumps(
                        {"tag": "Rejected", "reason": str(e)}
                    ).encode("utf-8")

            c_callback = _PYTHON_TOOL_CALLBACK(_wrapper)
            handler_id = next(Runtime._callback_counter)
            Runtime._callbacks[handler_id] = c_callback
            _lib.par_store_python_handler(handler_id, c_callback)
            self._callback_ids.add(handler_id)
            config = json.dumps(
                {"mode": "sync_callback", "handler_id": handler_id})
        elif isinstance(handler, str):
            config = json.dumps({
                "mode": "webhook",
                "url": handler,
                "secret": secret,
                "timeout_sec": timeout,
            })
        else:
            raise TypeError(
                "handler must be a callable or URL string, "
                f"got {type(handler).__name__}")

        rc = _lib.par_register_approval_handler(
            self._handle, _c_str(config))
        if rc != 0:
            raise PARError(
                f"register_approval_handler failed (code {rc})")

    def resume_approval(
        self,
        run_id: str,
        outcome: Union[Dict[str, Any], str],
        *,
        approver: str = "python",
    ) -> None:
        """Resume a previously suspended HITL approval.

        Args:
            run_id: The ``run_id`` from ``invoke_result.approval_pending``.
            outcome: A dict like ``{"tag": "Approved"}`` or a convenience
                string: ``"approved"``, ``"rejected"``, ``"timeout"``,
                ``"modified"``, ``"escalated"``.
            approver: Identity of the approver (currently unused in FFI,
                always ``"python"``).

        Raises:
            ValueError: If outcome string is not recognized.
            TypeError: If outcome is neither dict nor str.
            PARError: If the resume fails (e.g. run_id not found or expired).
        """
        self._check_handle()
        if isinstance(outcome, str):
            tag = outcome.lower()
            if tag == "approved":
                outcome_json = '"Approved"'
            elif tag == "rejected":
                outcome_json = json.dumps(
                    {"tag": "Rejected",
                     "reason": f"Rejected by {approver}"})
            elif tag == "timeout":
                outcome_json = '"Timeout"'
            elif tag == "modified":
                outcome_json = json.dumps(
                    {"tag": "Modified", "new_input": {}})
            elif tag == "escalated":
                outcome_json = json.dumps(
                    {"tag": "Escalated", "target": approver})
            else:
                raise ValueError(
                    f"Unknown outcome string: {outcome!r}. "
                    "Expected: approved|rejected|timeout|modified|escalated")
        elif isinstance(outcome, dict):
            outcome_json = json.dumps(outcome)
        else:
            raise TypeError(
                f"outcome must be a dict or str, got {type(outcome).__name__}")

        rc = _lib.par_resume_approval(
            self._handle, _c_str(run_id), _c_str(outcome_json))
        if rc == -2:
            raise PARError(
                f"resume_approval: invalid outcome JSON for run_id={run_id}")
        if rc != 0:
            raise PARError(
                f"resume_approval failed for run_id={run_id} (code {rc})")

    def invoke_parallel(
        self,
        specs: List[Dict[str, Any]],
        *,
        parallel_limit: int = 4,
        failure_policy: Optional[str] = None,
    ) -> Dict[str, Any]:
        """Invoke multiple agents in parallel and collect results.

        Args:
            specs: List of agent dispatch specs, each a dict with:
                - ``agent_id`` (str, required)
                - ``input`` (str, optional)
                - ``blocking_approval`` (bool, optional, default false)
            parallel_limit: Max concurrent agents (default 4).
            failure_policy: ``"Fail_fast"`` or ``"Continue_on_failure"``.
                Default ``"Fail_fast"``.

        Returns:
            Dict with keys:
                - ``successes``: list of ``{"agent_id": ..., "result": ...}``
                - ``failures``: list of ``{"agent_id": ..., "error": ...}``
                - ``merged``: merged result (or null)

        Raises:
            PARError: If invocation fails.
        """
        self._check_handle()
        payload = {
            "specs": specs,
            "parallel_limit": parallel_limit,
            "failure_policy": failure_policy or "Fail_fast",
        }
        result_ptr = _lib.par_invoke_parallel(
            self._handle, _c_str(json.dumps(payload)))
        result = _py_str(result_ptr)
        if not result:
            raise PARError("invoke_parallel returned empty result")
        try:
            parsed = json.loads(result)
            if isinstance(parsed, dict) and "error" in parsed:
                raise PARError(parsed["error"])
            return cast(Dict[str, Any], parsed)
        except json.JSONDecodeError as e:
            raise PARError(f"invoke_parallel returned invalid JSON: {e}")

    def register_workflow(
        self,
        workflow: Union[WorkflowRunDefinition, Dict[str, Any], str],
    ) -> None:
        """Register an immutable step-tree definition by ``(id, version)``."""
        self._check_handle()
        if isinstance(workflow, WorkflowRunDefinition):
            payload_json = json.dumps(workflow.to_json())
        elif isinstance(workflow, str):
            payload_json = workflow
        else:
            payload_json = json.dumps(workflow)
        result_ptr = _lib.par_register_workflow(
            self._handle, _c_str(payload_json)
        )
        _workflow_json_result(result_ptr)

    def get_workflow_definition(
        self, workflow_id: str, version: int
    ) -> Optional[WorkflowRunDefinition]:
        """Return one immutable step-tree definition, or ``None``."""
        self._check_handle()
        result_ptr = _lib.par_get_workflow_definition(
            self._handle, _c_str(workflow_id), version
        )
        parsed = _workflow_json_result(result_ptr)
        definition = parsed.get("definition")
        if definition is None:
            return None
        return WorkflowRunDefinition.from_json(definition)

    def list_workflow_definitions(self) -> List[WorkflowRunDefinitionInfo]:
        """List registered step-tree definitions with deprecation state."""
        self._check_handle()
        result_ptr = _lib.par_list_workflow_definitions(self._handle)
        parsed = _workflow_json_result(result_ptr)
        return [
            WorkflowRunDefinitionInfo.from_json(item)
            for item in parsed.get("definitions", [])
        ]

    def deprecate_workflow(
        self, workflow_id: str, version: int, deprecated: bool = True
    ) -> None:
        """Mark a step-tree definition deprecated or active again."""
        self._check_handle()
        request = {
            "id": workflow_id,
            "version": version,
            "deprecated": deprecated,
        }
        result_ptr = _lib.par_deprecate_workflow(
            self._handle, _c_str(json.dumps(request))
        )
        _workflow_json_result(result_ptr)

    def unregister_workflow(self, workflow_id: str, version: int) -> None:
        """Remove a step-tree definition and persist its tombstone."""
        self._check_handle()
        request = {"id": workflow_id, "version": version}
        result_ptr = _lib.par_unregister_workflow(
            self._handle, _c_str(json.dumps(request))
        )
        _workflow_json_result(result_ptr)

    def submit_workflow(self, workflow_json: str) -> str:
        """Submit a workflow for execution.

        Args:
            workflow_json: Workflow definition as JSON string.

        Returns:
            JSON result string.

        Raises:
            PARWorkflowError: If submission fails.
        """
        self._check_handle()
        result_ptr = _lib.par_submit_workflow(
            self._handle, _c_str(workflow_json)
        )
        result = _py_str(result_ptr)
        try:
            parsed = json.loads(result)
            if isinstance(parsed, dict) and "error" in parsed:
                raise PARWorkflowError(parsed["error"])
        except json.JSONDecodeError:
            pass
        return result

    def submit_workflow_async(self, workflow_json: str) -> str:
        """Submit a workflow for background execution.

        Returns the JSON envelope containing ``workflow_run_id``. The
        definition is parsed and validated strictly before execution.
        """
        self._check_handle()
        result_ptr = _lib.par_submit_workflow_async(
            self._handle, _c_str(workflow_json)
        )
        result = _py_str(result_ptr)
        try:
            parsed = json.loads(result)
            if isinstance(parsed, dict) and "error" in parsed:
                raise PARWorkflowError(parsed["error"])
        except json.JSONDecodeError:
            pass
        return result

    def approve_workflow(self, run_id: str, approver: str) -> None:
        """Approve a pending workflow step.

        Args:
            run_id: Workflow run identifier.
            approver: Approver identity.

        Raises:
            PARWorkflowError: If approval fails.
        """
        self._check_handle()
        result = _lib.par_approve_workflow(
            self._handle, _c_str(run_id), _c_str(approver)
        )
        if result != 0:
            raise PARWorkflowError(f"Failed to approve workflow: {run_id}")

    def resume_workflow(self, run_id: str) -> str:
        """Resume a paused workflow.

        Args:
            run_id: Workflow run identifier.

        Returns:
            JSON result string.

        Raises:
            PARWorkflowError: If resume fails.
        """
        self._check_handle()
        result_ptr = _lib.par_resume_workflow(
            self._handle, _c_str(run_id)
        )
        result = _py_str(result_ptr)
        try:
            parsed = json.loads(result)
            if isinstance(parsed, dict) and "error" in parsed:
                raise PARWorkflowError(parsed["error"])
        except json.JSONDecodeError:
            pass
        return result

    def recover_workflow(self, run_id: str) -> str:
        """Recover an orphaned running workflow from its persisted checkpoint."""
        self._check_handle()
        result_ptr = _lib.par_recover_workflow(
            self._handle, _c_str(run_id)
        )
        result = _py_str(result_ptr)
        try:
            parsed = json.loads(result)
            if isinstance(parsed, dict) and "error" in parsed:
                raise PARWorkflowError(parsed["error"])
        except json.JSONDecodeError:
            pass
        return result

    def register_workflow_definition(
        self,
        definition: Union[WorkflowDefinition, Dict[str, Any], str],
    ) -> WorkflowDefinitionInfo:
        """Register an immutable long-running state-machine definition."""
        self._check_handle()
        if isinstance(definition, WorkflowDefinition):
            payload_json = json.dumps(definition.to_json())
        elif isinstance(definition, str):
            payload_json = definition
        else:
            payload_json = json.dumps(definition)
        result_ptr = _lib.par_workflow_register_definition(
            self._handle, _c_str(payload_json)
        )
        parsed = _workflow_json_result(result_ptr)
        return WorkflowDefinitionInfo.from_json(parsed["definition"])

    def workflow_definitions(self) -> List[WorkflowDefinitionInfo]:
        """List every immutable version registered with this runtime."""
        self._check_handle()
        result_ptr = _lib.par_workflow_list_definitions(self._handle)
        parsed = _workflow_json_result(result_ptr)
        return [
            WorkflowDefinitionInfo.from_json(item)
            for item in parsed.get("definitions", [])
        ]

    def get_registered_workflow_definition(
        self, definition_id: str, definition_version: int
    ) -> Optional[WorkflowDefinition]:
        """Return one immutable state-machine definition, or ``None``."""
        self._check_handle()
        result_ptr = _lib.par_get_workflow_runtime_definition(
            self._handle, _c_str(definition_id), definition_version
        )
        parsed = _workflow_json_result(result_ptr)
        definition = parsed.get("definition")
        if definition is None:
            return None
        return WorkflowDefinition.from_json(definition)

    def create_workflow_instance(
        self,
        definition_id: str,
        definition_version: int,
        state: Any,
        *,
        instance_id: Optional[str] = None,
        business_key: Optional[str] = None,
        state_schema_version: Optional[int] = None,
    ) -> WorkflowInstance:
        """Create a durable instance with a stable id and optional business key."""
        self._check_handle()
        payload: Dict[str, Any] = {
            "definition_id": definition_id,
            "definition_version": definition_version,
            "state": state,
        }
        if instance_id is not None:
            payload["instance_id"] = instance_id
        if business_key is not None:
            payload["business_key"] = business_key
        if state_schema_version is not None:
            payload["state_schema_version"] = state_schema_version
        result_ptr = _lib.par_workflow_create_instance(
            self._handle, _c_str(json.dumps(payload))
        )
        parsed = _workflow_json_result(result_ptr)
        return WorkflowInstance.from_json(parsed["instance"])

    def get_workflow_instance(self, instance_id: str) -> WorkflowStore:
        """Inspect state, wait point, attempts, commands, timers and audit."""
        self._check_handle()
        result_ptr = _lib.par_workflow_get_instance(
            self._handle, _c_str(instance_id)
        )
        parsed = _workflow_json_result(result_ptr)
        return WorkflowStore.from_json(parsed["store"])

    def workflow_instances(
        self,
        *,
        business_key: Optional[str] = None,
        definition_id: Optional[str] = None,
        definition_version: Optional[int] = None,
        phase: Optional[str] = None,
        state: Any = None,
        updated_since: Optional[float] = None,
        limit: Optional[int] = None,
    ) -> List[WorkflowStore]:
        """Query instances by business key, definition, phase or update time."""
        self._check_handle()
        query: Dict[str, Any] = {}
        if business_key is not None:
            query["business_key"] = business_key
        if definition_id is not None:
            query["definition_id"] = definition_id
        if definition_version is not None:
            query["definition_version"] = definition_version
        if phase is not None:
            query["phase"] = phase
        if state is not None:
            query["state"] = state
        if updated_since is not None:
            query["updated_since"] = updated_since
        if limit is not None:
            query["limit"] = limit
        result_ptr = _lib.par_workflow_list_instances(
            self._handle, _c_str(json.dumps(query))
        )
        parsed = _workflow_json_result(result_ptr)
        return [
            WorkflowStore.from_json(item)
            for item in parsed.get("instances", [])
        ]

    def run_workflow_instance(self, instance_id: str) -> WorkflowStore:
        """Lease and advance one instance until it completes or waits."""
        self._check_handle()
        result_ptr = _lib.par_workflow_run_instance(
            self._handle, _c_str(instance_id), 0
        )
        parsed = _workflow_json_result(result_ptr)
        return WorkflowStore.from_json(parsed["store"])

    def run_workflow_instance_async(self, instance_id: str) -> None:
        """Advance one instance on the runtime's background Eio switch."""
        self._check_handle()
        result_ptr = _lib.par_workflow_run_instance(
            self._handle, _c_str(instance_id), 1
        )
        _workflow_json_result(result_ptr)

    def send_workflow_command(
        self,
        instance_id: str,
        name: str,
        payload: Any = None,
        *,
        idempotency_key: Optional[str] = None,
        sequence: Optional[int] = None,
        source: Optional[str] = None,
    ) -> Tuple[WorkflowCommand, bool]:
        """Append an idempotent command; the second value marks a duplicate."""
        self._check_handle()
        request: Dict[str, Any] = {
            "name": name,
            "payload": payload,
        }
        if idempotency_key is not None:
            request["idempotency_key"] = idempotency_key
        if sequence is not None:
            request["sequence"] = sequence
        if source is not None:
            request["source"] = source
        result_ptr = _lib.par_workflow_send_command(
            self._handle, _c_str(instance_id), _c_str(json.dumps(request))
        )
        parsed = _workflow_json_result(result_ptr)
        return (
            WorkflowCommand.from_json(parsed["command"]),
            bool(parsed.get("duplicate", False)),
        )

    def send_workflow_event(
        self,
        instance_id: str,
        name: str,
        payload: Any = None,
        *,
        idempotency_key: Optional[str] = None,
        sequence: Optional[int] = None,
        source: Optional[str] = None,
    ) -> Tuple[WorkflowInboxEvent, bool]:
        """Append an idempotent inbox event; duplicates return the original."""
        self._check_handle()
        request: Dict[str, Any] = {
            "name": name,
            "payload": payload,
        }
        if idempotency_key is not None:
            request["idempotency_key"] = idempotency_key
        if sequence is not None:
            request["sequence"] = sequence
        if source is not None:
            request["source"] = source
        result_ptr = _lib.par_workflow_send_event(
            self._handle, _c_str(instance_id), _c_str(json.dumps(request))
        )
        parsed = _workflow_json_result(result_ptr)
        return (
            WorkflowInboxEvent.from_json(parsed["event"]),
            bool(parsed.get("duplicate", False)),
        )

    def _workflow_control(
        self, instance_id: str, action: str, **extra: Any
    ) -> WorkflowCommand:
        self._check_handle()
        request = {"instance_id": instance_id, "action": action, **extra}
        result_ptr = _lib.par_workflow_control(
            self._handle, _c_str(json.dumps(request))
        )
        parsed = _workflow_json_result(result_ptr)
        return WorkflowCommand.from_json(parsed["command"])

    def cancel_workflow_instance(
        self, instance_id: str, reason: Optional[str] = None
    ) -> WorkflowCommand:
        extra = {"reason": reason} if reason is not None else {}
        return self._workflow_control(instance_id, "cancel", **extra)

    def terminate_workflow_instance(
        self, instance_id: str, reason: Optional[str] = None
    ) -> WorkflowCommand:
        extra = {"reason": reason} if reason is not None else {}
        return self._workflow_control(instance_id, "terminate", **extra)

    def resume_workflow_instance(self, instance_id: str) -> WorkflowCommand:
        return self._workflow_control(instance_id, "resume")

    def approve_workflow_instance(
        self, instance_id: str, approver: str
    ) -> WorkflowCommand:
        return self._workflow_control(
            instance_id, "approve", approver=approver
        )

    def reject_workflow_instance_approval(
        self, instance_id: str, approver: str, reason: str = "rejected"
    ) -> WorkflowCommand:
        return self._workflow_control(
            instance_id, "reject", approver=approver, reason=reason
        )

    def retry_workflow_command(
        self, instance_id: str, command_id: str
    ) -> WorkflowCommand:
        return self._workflow_control(
            instance_id, "retry_command", command_id=command_id
        )

    def migrate_workflow_instance(
        self,
        instance_id: str,
        to_definition_version: int,
        *,
        state: Any = None,
    ) -> WorkflowStore:
        """Atomically migrate an instance to another immutable definition."""
        self._check_handle()
        request: Dict[str, Any] = {
            "instance_id": instance_id,
            "to_definition_version": to_definition_version,
        }
        if state is not None:
            request["state"] = state
        result_ptr = _lib.par_workflow_migrate_instance(
            self._handle, _c_str(json.dumps(request))
        )
        parsed = _workflow_json_result(result_ptr)
        return WorkflowStore.from_json(parsed["store"])

    def health(self) -> Dict[str, Any]:
        """Return runtime health status.

        Returns:
            Dict with keys: runtime_alive (bool), persistence_ok (bool),
            last_llm_call_at (float|None), last_llm_call_status (str).
        """
        self._check_handle()
        result_ptr = _lib.par_health(self._handle)
        result = _py_str(result_ptr)
        if not result:
            raise PARError("health() returned empty")
        try:
            parsed = json.loads(result)
            if "error" in parsed:
                raise PARError(parsed["error"])
            return cast(Dict[str, Any], parsed)
        except json.JSONDecodeError as e:
            raise PARError(f"Invalid health JSON: {e}")

    def metrics(self) -> Dict[str, Any]:
        """Return runtime metrics snapshot.

        Returns:
            Dict with keys: llm_requests_total, task_completed_total,
            task_failed_total, tool_invocations_total,
            events_published_total, events_dropped_total.
        """
        self._check_handle()
        result_ptr = _lib.par_metrics(self._handle)
        result = _py_str(result_ptr)
        if not result:
            raise PARError("metrics() returned empty")
        try:
            parsed = json.loads(result)
            if "error" in parsed:
                raise PARError(parsed["error"])
            return cast(Dict[str, Any], parsed.get("metrics", parsed))
        except json.JSONDecodeError as e:
            raise PARError(f"Invalid metrics JSON: {e}")

    def steer(self, message: str) -> None:
        """Inject a steering message into the agent's running loop.

        Args:
            message: User message to inject.

        Raises:
            PARError: If steering fails.
        """
        self._check_handle()
        rc = _lib.par_steer(self._handle, _c_str(message))
        if rc != 0:
            raise PARError(f"steer() failed with code {rc}")

    def follow_up(self, message: str) -> None:
        """Queue a follow-up message for after the agent's current loop ends."""
        self._check_handle()
        rc = _lib.par_follow_up(self._handle, _c_str(message))
        if rc != 0:
            raise PARError(f"follow_up() failed with code {rc}")

    def mcp_server(self, server_id: str) -> Dict[str, Any]:
        """Query an MCP server's tools by server ID.

        Args:
            server_id: Name of the MCP server to query.

        Returns:
            dict with server_id and tools list.

        Raises:
            PARError: If server not found or query fails.
        """
        self._check_handle()
        result_ptr = _lib.par_mcp_server(self._handle, _c_str(server_id))
        result = _py_str(result_ptr)
        parsed = json.loads(result)
        if "error" in parsed:
            raise PARError(parsed["error"])
        return cast(Dict[str, Any], parsed)

    def mcp_list_tools(self, server_id: str) -> List[Any]:
        """List tools available on an MCP server.

        Args:
            server_id: Name of the MCP server.

        Returns:
            list of dicts with tool name and description.

        Raises:
            PARError: If server not found or query fails.
        """
        self._check_handle()
        result_ptr = _lib.par_mcp_list_tools(self._handle, _c_str(server_id))
        result = _py_str(result_ptr)
        parsed = json.loads(result)
        if "error" in parsed:
            raise PARError(parsed["error"])
        return cast(List[Any], parsed.get("tools", []))

    def mcp_tool_descriptors(self) -> List[Any]:
        """Tool descriptors for every MCP server this runtime was created with.

        The dicts use the same shape ``register_agent`` accepts, so the whole
        list can be passed as an agent's ``tools``, or filtered down to the
        subset that agent should see.

        Selection is explicit by design: a server can expose many tools, and
        advertising all of them to every agent works against the tool-schema
        budget.

        Returns:
            list of tool descriptor dicts.

        Raises:
            PARError: If the runtime handle is invalid.
        """
        self._check_handle()
        result_ptr = _lib.par_mcp_tool_descriptors(self._handle)
        result = _py_str(result_ptr)
        parsed = json.loads(result)
        if "error" in parsed:
            raise PARError(parsed["error"])
        return cast(List[Any], parsed.get("tools", []))

    def reload_mcp_servers(self, servers: List[Any]) -> List[Any]:
        """Reconcile the managed MCP server set with ``servers``.

        Servers are keyed by their ``name``. Unchanged configs keep running;
        new or changed configs are spawned, and removed or changed old
        instances are stopped. The call is transactional for additions: if a
        new server fails to start, the previous set is left running.

        Agents keep their own tool lists, so merge the returned descriptors
        into each agent (``register_agent`` with the new list, or the OCaml
        ``update_agent_tools`` equivalent).

        Args:
            servers: list of server config dicts, the same shape accepted by
                ``Runtime``'s ``mcp_servers`` config entry.

        Returns:
            list of tool descriptor dicts now exposed by the MCP servers.

        Raises:
            PARError: If the runtime handle is invalid, a name is duplicated,
                or a new server fails to start.
        """
        self._check_handle()
        result_ptr = _lib.par_reload_mcp_servers(
            self._handle, _c_str(json.dumps(servers)))
        result = _py_str(result_ptr)
        parsed = json.loads(result)
        if "error" in parsed:
            raise PARError(parsed["error"])
        return cast(List[Any], parsed.get("tools", []))

    def workflow_status(self, run_id: str) -> Dict[str, Any]:
        """Query the status of a workflow run.

        Args:
            run_id: ID of the workflow run.

        Returns:
            dict with run_id and status.

        Raises:
            PARError: If query fails.
        """
        self._check_handle()
        result_ptr = _lib.par_workflow_status(self._handle, _c_str(run_id))
        result = _py_str(result_ptr)
        parsed = json.loads(result)
        if "error" in parsed:
            raise PARError(parsed["error"])
        return cast(Dict[str, Any], parsed)

    def workflow_status_result(self, run_id: str) -> WorkflowStatus:
        """Typed workflow status view for modern Python callers."""
        return WorkflowStatus.from_json(self.workflow_status(run_id))

    def workflow_cancel(self, run_id: str) -> None:
        """Cancel a running workflow.

        Args:
            run_id: ID of the workflow run to cancel.

        Raises:
            PARWorkflowError: If cancellation fails.
        """
        self._check_handle()
        rc = _lib.par_workflow_cancel(self._handle, _c_str(run_id))
        if rc != 0:
            raise PARWorkflowError(f"workflow_cancel({run_id}) failed")

    def quota_state(self, agent_id: Optional[str] = None) -> Dict[str, Any]:
        """Inspect runtime-wide or per-agent token quota state."""
        self._check_handle()
        agent_bytes = _c_str(agent_id) if agent_id is not None else None
        result = _py_str(_lib.par_quota_state(self._handle, agent_bytes))
        parsed = json.loads(result)
        if "error" in parsed:
            raise PARError(parsed["error"])
        return cast(Dict[str, Any], parsed)

    @staticmethod
    def version() -> str:
        """Return the PAR runtime version string."""
        result_ptr = _lib.par_version()
        return _py_str(result_ptr)

    def __repr__(self) -> str:
        status = "active" if self._handle else "closed"
        return f"<PAR Runtime {status}>"
