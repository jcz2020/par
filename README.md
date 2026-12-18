# PAR — Programmable Agent Runtime

**English** · [简体中文](docs/zh/index.md)

A modular, type-safe agent runtime. LangChain + LangGraph for OCaml — but you can use it from Python or OCaml without writing a single line of the other.

> **Looking for the CLI?** Use [par-code](https://github.com/jcz2020/par-code) — an interactive coding agent built on this SDK.

[![Build Status](https://github.com/jcz2020/par/actions/workflows/ci.yml/badge.svg)](https://github.com/jcz2020/par/actions/workflows/ci.yml)
[![PyPI](https://img.shields.io/pypi/v/par-runtime?color=blue&label=PyPI)](https://pypi.org/project/par-runtime/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![OCaml](https://img.shields.io/badge/OCaml-5.4+-blue)]()

> **Status**: v0.10.0 — first-class cancellation + actionable tool errors. 1551 tests passing.
> **Latest pre-release**: [v0.22.0-beta.20261218](https://github.com/jcz2020/par/releases/tag/v0.22.0-beta.20261218) — durable workflow instances are complete end to end: strict P0 contracts, immutable definitions, typed state codecs/migrations, ordered command/event inboxes, waits/timers/approvals, bounded control flow, retries/effect receipts, lease fencing, query/control, audit/tracing, deterministic crash injection and Python parity; 1951 OCaml tests at the tag. Install explicitly with `pip install --index-url https://pypi.org/simple par-runtime==0.22.0b20261218`.

---

## What is PAR?

PAR is an agent runtime that handles the plumbing — ReAct loop, tool dispatch, multi-provider LLM calls, persistence, event bus, middleware — so you can focus on your agent's logic, not on infrastructure. Think of it as the server framework for LLM-powered applications, written in OCaml for type safety and structured concurrency, accessible from two surfaces: OCaml SDK and Python bindings.

## Who is this for?

- **Python backend engineers** who want type-safe agent infrastructure without rewriting their stack in OCaml — `pip install par-runtime` and call the same runtime from Python.
- **OCaml developers** building production LLM applications — the SDK is first-class, every public API has a typed interface.

## Hero

```bash
$ pip install par-runtime
$ python3 -c 'from par_runtime import Runtime, Agent; print("OK")'
OK
```

Build a real agent end-to-end:

```python
from par_runtime import Runtime

config = '{"persistence": {"tag": "sqlite", "contents": ":memory:"}}'
with Runtime(config) as rt:
    agent = rt.make_agent(id="assistant", model="openai/gpt-4o-mini")
    rt.invoke(agent, "Summarize the last 3 log entries")
```

## Why PAR?

| Aspect | LangChain (Python) | OpenAI Agents SDK | PAR (OCaml) |
|--------|--------------------|--------------------|-------------|
| Type safety | Runtime crashes | Runtime crashes | **Compile-time guarantees** |
| Concurrency | asyncio callbacks | asyncio callbacks | **Eio structured effects** |
| Shell safety | `exec` with raw strings | raw subprocess | **Type-safe ADT, injection-free** |
| Tool count | 50+ (bloat risk) | 5 (LLM-only) | **24 builtin + custom registration** |
| MCP client | separate lib | not built-in | **stdio + HTTP/SSE builtin** |

## Quick install

**Interactive SDK wizard** (detects system, picks Python or OCaml):
```bash
curl -fsSL https://raw.githubusercontent.com/jcz2020/par/main/install.sh | bash
```

**Python binding** (Linux x86_64 + macOS arm64 + Windows x86_64):
```bash
pip install par-runtime
```

Native Windows wheels bundle `par_capi.dll` and `vec0.dll`; no WSL, Cygwin,
Git Bash, or host process shim is required. Source builds and OCaml hosts need
OCaml 5.4+ with the MinGW-w64 toolchain, Eio 1.7+, and SQLite 3 with extension
loading enabled. Windows process signalling maps to `TerminateProcess`, so
timeouts and cancellation terminate the child. PAR supplies a readiness-based
anonymous-pipe layer for Eio's FD resources because Eio 1.7's Windows process
helper calls socket-only `Unix.set_nonblock` on pipe handles.

**OCaml SDK**:
```bash
opam pin add par https://github.com/jcz2020/par.git
```

**Build from source:**
```bash
git clone https://github.com/jcz2020/par.git && cd par
make install-dev   # builds library + installs .so + syncs Python version
```

## Documentation

Full docs live in [`docs/`](docs/) (also published at **jcz2020.github.io/par**):

- [Quickstart](docs/quickstart.md) — 30-minute tutorial, first agent with tool calls
- [SDK Overview](docs/sdk/overview.md) — the SDK hub (architecture, five-minute tour, module map)
- [Python API](docs/sdk/python.md) — typed models, `invoke_result()`, `AsyncRuntime`, JSON migration
- [Agent API](docs/sdk/agent.md) — `agent_config`, `Runtime.invoke`, tool handlers
- [HITL API](docs/sdk/hitl.md) — suspend-resume approval, cross-process persistence
- [Parallel Dispatch](docs/sdk/parallel.md) — parallel multi-agent dispatch, typed merge
- [Workflow API](docs/sdk/workflow.md) — sequential, parallel, conditional, map-reduce
- [Middleware](docs/sdk/middleware.md) — Logging, Retry, Rate_limit, Timeout, Arg_validation, Output_validation, PII_mask, Think_tag_strip
- [Tools](docs/sdk/tools.md) — 24 built-in tools including type-safe bash and atomic patch application
- [MCP Client](docs/sdk/mcp.md) — connect any Model Context Protocol server
- [Streaming API](docs/sdk/streaming.md) — token streaming, tool call events
- [Generate API](docs/sdk/generate.md) — long-output generation, on_max_tokens policy
- [RAG API](docs/sdk/rag.md) — embeddings, vector store, retrieval
- [Document Loaders](docs/sdk/document_loaders.md) — load text, Markdown, HTML, CSV, PDF into `Document.t` for RAG
- [Memory API](docs/sdk/memory.md) — cross-session agent memory with FTS5 search + 3 builtin tools
- [Skills API](docs/sdk/skills.md) — reusable prompt + tool bundles with triggers
- [Architecture](docs/explanation/architecture.md) — how PAR works internally
- [How-to guides](docs/howto/) — concurrency, custom providers, error handling
- [Doc index](docs/index.md) — complete table of contents

## Features

- **ReAct agent loop** with bounded iterations, middleware at every LLM/tool boundary
- **Workflow engine** — sequential, parallel, conditional, map-reduce with checkpoints; `Agent_call` supports `response_schema` for structured output
- **Multi-provider LLM** — OpenAI, Anthropic, Ollama (local), Mock (tests), + custom registration for any OpenAI-compatible endpoint
- **Multimodal input** — OCaml and Python `Runtime.invoke_content` accept mixed text/image blocks; URL, base64 and local-file helpers share the existing content-block format. See [Content blocks](docs/sdk/content_blocks.md).
- **MCP client** (stdio + HTTP/SSE) — connect any Model Context Protocol server for tools, resources, prompts
- **24 built-in tools** including type-safe bash (`Bash_safe_command` ADT), atomic unified-diff patching (`apply_patch`), memory tools (`recall_memory`, `remember_memory`, `search_history`)
- **9 middleware** — Logging, Retry, Rate_limit, Timeout, Arg_validation, Output_validation, PII_mask, Sanitize_tool_output, Think_tag_strip
- **SQLite persistence** — embedded audit log with generic `scope` dimension for session grouping (workspace/user/tenant); Noop backend for tests
- **Structured concurrency** — OCaml 5.4 effects with Eio, no orphan fibers, no callback hell. `invoke_context` per-call isolation via `Eio.Fiber.with_binding` makes `Runtime.invoke` safe for reentrancy, parallelism, and `invoke_async`.
- **Agent memory** — cross-session `Memory_service` (FTS5 keyword search) + 3 builtin tools. Scoped per-session via `invoke_context`. Pluggable like `llm_service`.
- **Dynamic system prompt** — per-turn `system_prompt_appendix` via `invoke_context`. Appends after template + skill overlay + tool suffix. Covers invoke/generate/handoff paths.
- **HITL approval** (Sync / Async / Webhook) — agents pause mid-execution for human approval, persist state to SQLite, and resume after external resolution. Approvals survive process restarts.
- **Parallel multi-agent dispatch** — `Runtime.invoke_parallel` runs N agents concurrently with typed merge, per-agent workspace isolation, per-agent approval handler overrides, and per-branch conversations.
- **Deprecation framework** — `warn_once` helper + `Deprecated_api_called` event + `[@@deprecated]` annotations + migration guides. Breaking changes no longer happen silently.
- **Progressive tool loading** — set `max_tool_schema_tokens` and 50+ tool registrations stop bloating the prompt: the engine exposes an Always-layer floor plus a `tool_search` meta-tool, and the model promotes matched tools on demand per invocation. See [Tools](docs/sdk/tools.md).
- **Bounded tool results** — `max_tool_result_chars` (default 100k) caps what a tool can put into the conversation; `grep` skips binaries, truncates long lines and stops after 1,000 matches.
- **MCP sampling** — opt-in `mcp_sampling` policy answers server `sampling/createMessage` with one plain LLM call, a hard token cap and a per-invoke budget; `Disabled` by default.
- **Distributed tracing** — `Par.Tracing` spans at invoke / LLM / tool / MCP / workflow boundaries, W3C `traceparent` propagation on outbound HTTP, and an optional Python `par-runtime[otel]` adapter; the runtime never bundles an exporter.
- **Python ctypes binding** — `par_runtime` package, thread-safe, no GIL contention with OCaml runtime. Persistent Eio domain per Runtime for full concurrency support.
- **OCaml and Python regression suites** — test totals and release-specific coverage are recorded in [CHANGES.md](CHANGES.md).
- **Skill system** — drop a `skill.md` in `~/.par/skills/<id>/` and it auto-activates during `Runtime.invoke` based on trigger conditions (Auto / Manual / Keyword). Auto-trigger skills no longer replace the system prompt. See [Skills API](docs/sdk/skills.md).

## Language tracks

### Python binding
```python
from par_runtime import AgentConfig, ModelConfig, Runtime, RuntimeConfig

agent = AgentConfig(
    id="assistant",
    system_prompt="You are helpful.",
    model=ModelConfig(provider="openai", model_name="gpt-4o", temperature=0.2),
)

with Runtime(RuntimeConfig(persistence="par.db")) as rt:
    rt.register_agent(agent)
    result = rt.invoke_result("assistant", "hello")
    print(result.text, result.usage.total_tokens)
```

Typed models, `invoke_result()` and `AsyncRuntime` landed in v0.18; the legacy
JSON-string API still works. See [Python API](docs/sdk/python.md) and
[`bindings/python/examples/basic_agent.py`](bindings/python/examples/basic_agent.py).

### OCaml SDK
```ocaml
open Par
let () = Eio_main.run (fun _env ->
  Eio.Switch.run (fun switch ->
    match Runtime.create ~config switch with
    | Ok rt -> ignore (Runtime.close rt)
    | Error e -> prerr_endline (Runtime.string_of_error_category e)))
```
See [`docs/quickstart.md`](docs/quickstart.md) for the full tutorial.

## Status & roadmap

**Current**: v0.10.0 — first-class cancellation (`cancel_reason` ADT, replay-valid recovery with synthetic tool results, dispatch/chunk-granularity cooperative checks, cancellable Python `invoke_start`/`invoke_poll`/`invoke_cancel`) + actionable tool validation errors (teach-at-rejection markers `[workspace]`/`[bash-policy]`, edit no-op fix).

**Latest beta**: v0.22.0-beta.20261218 completes the workflow platform from strict P0 contracts through durable long-running instances: immutable versioned definitions, typed state codecs and migrations, idempotent command/event inboxes, event/condition/timer/approval waits, bounded `Loop`/`For_each`/`Try`/`Catch`/`Finally`/`Compensate`/`Retry`, effect receipts, lease fencing, queries/control, audit/tracing, deterministic crash injection and aligned Python bindings. It builds on v0.21.0-beta (orphan recovery controls), v0.20.0-beta (custom provider headers and per-invoke HTTP headers), v0.19.0-beta (tool result references and on-demand lookup), v0.18.0-beta (typed Python API, tracing/OTel, MCP sampling, cancellable HTTP), and the v0.17.x fixes. 1951 OCaml tests and 288 Python tests pass. The stable default remains v0.10.0.

**In development**: no next milestone is scoped yet. The OCaml 5.5 compiler upgrade remains a separate trial project; the P3 backlog (`bd ready`) tracks smaller follow-ups.

**Recent releases**: v0.8.4 (test_mcp_runtime mock-path portability fix) → v0.8.5 (test mock-path portability fix round 2) → v0.8.6 (Streaming HTTP error propagation fix) → v0.9.0 (Skill activation API completion) → v0.9.1 (tool_call_id correlation fixes) → v0.10.0 (first-class cancellation + actionable tool errors) → v0.15.0-beta (durable invokes, branch sessions) → v0.16.0-beta (vision tool results, invoke leases, approval recovery, TLS identity) → v0.16.1-beta (grep mid-line matches and directory globs) → v0.16.2-beta (tool-call hooks on every agent and tool path) → v0.16.3-beta (restored HTTP transport for MCP HTTP and the web builtins) → v0.17.0-beta (reload MCP servers and rewrite skills without a restart) → v0.17.1-beta (MCP JSON-RPC 2.0 conformance and `Runtime.mcp_tool_bindings`) → v0.17.2-beta (integer numbers for bash/Python inputs and literal substitution fixes) → v0.17.3-beta (model discovery for OpenAI-compatible and Anthropic providers) → v0.18.0-beta (typed Python API, tracing/OTel, MCP sampling, cancellable owned-socket HTTP, bounded tool results) → v0.18.1-beta (incremental conversation persistence and FTS5 history search) → v0.18.2-beta (camlpdf 2.9.4 build fix) → v0.19.0-beta (tool result references and on-demand lookup) → v0.20.0-beta (custom provider headers and per-invoke HTTP headers) → v0.21.0-beta (orphan recovery controls: metadata, inspect, restore, atomic discard, keep-on-cancel) → v0.22.0-beta (durable workflow runtime: P0 contracts, state machines, inbox/waits, retries/effects, leases, migrations and Python parity).

## Getting help

- [GitHub Issues](https://github.com/jcz2020/par/issues) — bug reports, feature requests
- [GitHub Discussions](https://github.com/jcz2020/par/discussions) — questions, show & tell
- [CONTRIBUTING.md](CONTRIBUTING.md) — how to contribute
- [CHANGES.md](CHANGES.md) — version history

## Contributing

Contributions welcome. See [CONTRIBUTING.md](CONTRIBUTING.md) for dev setup, PR conventions, and code style. The project uses the Diataxis documentation framework — when adding docs, follow the [tutorial / how-to / reference / explanation](docs/index.md) structure.

## License

MIT. See [LICENSE](LICENSE).

## Acknowledgements

PAR builds on OCaml 5.4 effects, the Eio concurrency library, the dune build system, and draws architectural inspiration from LangChain and LangGraph. Thanks to every maintainer of the libraries PAR depends on.
