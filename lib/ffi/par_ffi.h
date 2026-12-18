#ifndef PAR_FFI_H
#define PAR_FFI_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque handles */
typedef struct par_runtime par_runtime_t;
typedef struct par_result  par_result_t;

/* Lifecycle */
par_runtime_t* par_init(const char* config_json);
void           par_shutdown(par_runtime_t* rt);

/* Tool registration */
int par_register_tool(par_runtime_t* rt, const char* name,
                      const char* description, const char* input_schema);
int par_register_tool_with_handler(par_runtime_t* rt, const char* name,
                                    const char* description,
                                    const char* input_schema,
                                    int handler_id);
int par_set_tool_layer(par_runtime_t* rt, const char* name, const char* layer);

typedef char* (*par_tool_callback)(int handler_id, const char* input_json);
void par_store_python_handler(int handler_id, par_tool_callback fn);

/* Trace callbacks: [status] is "" for on_start and "ok"/"error"/"cancelled"
   for on_end. span_json is a JSON object; see Par.Tracing.span_to_yojson. */
typedef void (*par_trace_callback)(const char* span_json, const char* status);
void par_store_trace_handler(int handler_id, par_trace_callback fn);
void par_set_tracer_callbacks(par_runtime_t* rt, int start_id, int end_id);

/* Agent registration */
int par_register_agent(par_runtime_t* rt, const char* config_json);
int par_register_agent_as_tool(par_runtime_t* rt, const char* config_json);
int par_register_skill(par_runtime_t* rt, const char* json);
/** Replace an existing skill (descriptor + activation) by its JSON descriptor.
 *  Returns 0 on success, -1 on an exception, -2 on a bad descriptor,
 *  -4 when the skill id is not registered. */
int par_replace_skill(par_runtime_t* rt, const char* json);
/** Remove a skill by id. Returns 0 on success, -1 on an exception, -4 when the
 *  id is not registered. */
int par_unregister_skill(par_runtime_t* rt, const char* skill_id);
char* par_list_skills(par_runtime_t* rt);
int par_set_user_activated_skills(par_runtime_t* rt, const char* skills_json);
char* par_get_user_activated_skills(par_runtime_t* rt);

/* LLM provider registry (v0.5.4 PAR-tiu) */
char* par_list_llm_providers(par_runtime_t* rt);
char* par_list_models(par_runtime_t* rt, const char* provider_id);
char* par_load_most_recent_conversation(par_runtime_t* rt, const char* scope);
int par_set_default_llm_provider(par_runtime_t* rt, const char* provider_id);

/* Session resume (v0.5.4 PAR-mkm) */
void par_set_session_id(par_runtime_t* rt, const char* session_id);
char* par_get_session_id(par_runtime_t* rt);
int par_save_conversation(par_runtime_t* rt, const char* scope);
int par_load_conversation(par_runtime_t* rt, const char* session_id);
char* par_load_conversations(par_runtime_t* rt, const char* scope, int limit);
char* par_search_conversation_history(par_runtime_t* rt, const char* query,
                                      const char* scope, const char* session_id,
                                      int limit);
char* par_reindex_conversation_search(par_runtime_t* rt, const char* scope);
char* par_load_tool_result(par_runtime_t* rt, const char* session_id,
                           const char* tool_call_id);

/* Synchronous invocation — returns JSON string, caller must free() */
char* par_invoke(par_runtime_t* rt, const char* agent_id,
                 const char* message);

/* Extended invocation with save/update_current control.
   save: 1 = call save_conversation after success, 0 = skip
   update_current: 1 = write to rt.current_conversation, 0 = skip (concurrent-safe) */
char* par_invoke_ext(par_runtime_t* rt, const char* agent_id,
                     const char* message, int save, int update_current,
                     const char* extra_headers_json);

/* Tagged-array content_block JSON list. Returns the same envelope and owned
   string as par_invoke. Explicit flags preserve the extended call contract. */
char* par_invoke_content(par_runtime_t* rt, const char* agent_id,
                        const char* content_json, int save, int update_current,
                        const char* extra_headers_json);

/* Durable invocation (PAR-mrr). Pass an empty string (or NULL) as invoke_id to
   mint one; the id is echoed in the JSON envelope as "invoke_id". Requires a
   real persistence backend. Returns the same envelope and owned string as
   par_invoke. */
char* par_invoke_durable(par_runtime_t* rt, const char* agent_id,
                         const char* message, const char* invoke_id,
                         const char* extra_headers_json);

/* Durable invocation with the same save/update_current contract as
   par_invoke_ext. Durability and conversation saving are separate decisions:
   save=0 still writes checkpoints while the run is in flight. */
char* par_invoke_durable_ext(par_runtime_t* rt, const char* agent_id,
                             const char* message, const char* invoke_id,
                             int save, int update_current,
                             const char* extra_headers_json);

/* Resume a durable invoke whose writer died. Only ids rehydrated at runtime
   startup are eligible; a live run is refused. Returns the same envelope and
   owned string as par_invoke. */
char* par_recover_invoke(par_runtime_t* rt, const char* invoke_id);

/* Resume with save/update_current control, matching the OCaml entry point. */
char* par_recover_invoke_ext(par_runtime_t* rt, const char* invoke_id,
                             int save, int update_current);

/* Durable invokes rehydrated at startup as orphans, as a JSON array of
   {"invoke_id","agent_id"} objects. Caller must free() the returned string. */
char* par_list_orphaned_invokes(par_runtime_t* rt);

/* Orphan metadata for a recovery picker: same ids plus session, updated_at,
   iteration, message count, estimated context tokens and approval status.
   Newest first. Caller must free() the returned string. */
char* par_list_orphaned_invoke_infos(par_runtime_t* rt);

/* Load an orphan (metadata + conversation) without consuming it, as JSON. */
char* par_inspect_orphaned_invoke(par_runtime_t* rt, const char* invoke_id);

/* Consume an orphan and return its metadata + conversation. No model or tool
   work happens; the checkpoint is removed. */
char* par_restore_orphaned_invoke(par_runtime_t* rt, const char* invoke_id);

/* Remove an orphan: checkpoint, pending approvals row and lease. */
char* par_discard_orphaned_invoke(par_runtime_t* rt, const char* invoke_id);

/* Resume with a cancellation policy: keep_checkpoint != 0 leaves the
   checkpoint and orphan entry in place when the run is cancelled. */
char* par_recover_invoke_policy(par_runtime_t* rt, const char* invoke_id,
                                int save, int update_current,
                                int keep_checkpoint);

/* Long-output pure generation — returns JSON envelope with the
   generate_result fields. Skips the ReAct loop; auto-continues on
   Max_tokens. Caller must free() the returned string. */
char* par_generate(par_runtime_t* rt, const char* agent_id,
                   const char* message);

/* Extended generation with save/update_current control. */
char* par_generate_ext(par_runtime_t* rt, const char* agent_id,
                       const char* message, int save, int update_current);

char* par_embed(par_runtime_t* rt, const char* messages_json);

int par_add_documents(par_runtime_t* rt, const char* docs_json);

char* par_load_document(par_runtime_t* rt, const char* path);
char* par_load_directory(par_runtime_t* rt, const char* path, const char* loaders_json);

char* par_invoke_with_rag(par_runtime_t* rt, const char* agent_id,
                         const char* message, const char* k_str);

/* Streaming invocation — invokes an agent and dispatches each
   llm_response_chunk to the supplied callback as a JSON string. The
   callback receives the chunk JSON plus the user_data pointer that
   was registered with par_invoke_stream; ownership of the JSON
   string is held by the runtime, so the callback must copy it
   before returning if it needs to outlive the call.
   Returns the final result JSON string (caller must free()) or
   NULL on error. */
typedef void (*par_chunk_callback)(const char* json_chunk, void* user_data);
char* par_invoke_stream(par_runtime_t* rt, const char* agent_id,
                        const char* message,
                        par_chunk_callback cb, void* user_data);

/* Synchronous structured invocation — returns JSON envelope with value/raw/attempts.
   Caller must free(). schema_json is a JSON-encoded JSON Schema string. */
char* par_invoke_structured(par_runtime_t* rt, const char* agent_id,
                            const char* message, const char* schema_json);

/* Workflow API */
char* par_submit_workflow(par_runtime_t* rt, const char* workflow_json);
char* par_submit_workflow_async(par_runtime_t* rt, const char* workflow_json);
int   par_approve_workflow(par_runtime_t* rt, const char* run_id,
                           const char* approver);
char* par_resume_workflow(par_runtime_t* rt, const char* run_id);
char* par_recover_workflow(par_runtime_t* rt, const char* run_id);
char* par_register_workflow(par_runtime_t* rt, const char* workflow_json);
char* par_get_workflow_definition(par_runtime_t* rt, const char* workflow_id,
                                  int version);
char* par_list_workflow_definitions(par_runtime_t* rt);
char* par_deprecate_workflow(par_runtime_t* rt, const char* json);
char* par_unregister_workflow(par_runtime_t* rt, const char* json);
char* par_get_workflow_runtime_definition(par_runtime_t* rt,
                                          const char* definition_id,
                                          int version);

/* Observability — returns JSON string, caller must free() */
char* par_health(par_runtime_t* rt);
char* par_metrics(par_runtime_t* rt);

/* Steering — inject messages into in-flight or queued agent runs */
int par_steer(par_runtime_t* rt, const char* message);
int par_follow_up(par_runtime_t* rt, const char* message);

/* MCP access */
char* par_mcp_server(par_runtime_t* rt, const char* server_id);
char* par_mcp_list_tools(par_runtime_t* rt, const char* server_id);
/** Tool descriptors for every configured MCP server, as the same JSON shape
 *  register_agent accepts. Pass them straight through, or pick a subset. */
char* par_mcp_tool_descriptors(par_runtime_t* rt);
/** Reconcile the managed MCP server set with a JSON array of server configs.
 *  Returns {"tools": [...]} on success or {"error": "..."} on failure. */
char* par_reload_mcp_servers(par_runtime_t* rt, const char* configs_json);

/* Workflow status/cancel */
char* par_workflow_status(par_runtime_t* rt, const char* run_id);
int   par_workflow_cancel(par_runtime_t* rt, const char* run_id);

/* Durable workflow state machines and long-running instances. */
char* par_workflow_register_definition(par_runtime_t* rt, const char* json);
char* par_workflow_list_definitions(par_runtime_t* rt);
char* par_workflow_create_instance(par_runtime_t* rt, const char* json);
char* par_workflow_get_instance(par_runtime_t* rt, const char* instance_id);
char* par_workflow_list_instances(par_runtime_t* rt, const char* query_json);
char* par_workflow_send_command(par_runtime_t* rt, const char* instance_id,
                                const char* json);
char* par_workflow_send_event(par_runtime_t* rt, const char* instance_id,
                              const char* json);
char* par_workflow_control(par_runtime_t* rt, const char* json);
char* par_workflow_run_instance(par_runtime_t* rt, const char* instance_id,
                                int async_flag);
char* par_workflow_migrate_instance(par_runtime_t* rt, const char* json);

/* Inspect runtime- or agent-scoped token quota state. Pass NULL/"" for runtime. */
char* par_quota_state(par_runtime_t* rt, const char* agent_id);

/* Atomically delete a saved session and return the affected-record counts. */
char* par_delete_session(par_runtime_t* rt, const char* session_id);

/* Cancel an in-flight par_invoke_stream. Safe to call from any thread
   (including signal handlers and Python GC-triggered __del__ on a
   different pthread). Sets a process-global atomic flag that the
   streaming on_chunk callback checks at each chunk boundary; cancel
   takes effect at the next chunk (typically 50-300ms for streaming
   providers, ~1s worst case). Does NOT acquire ocaml_lock — that lock
   is held by the in-flight stream itself, so acquiring it here would
   deadlock until the stream completes naturally. The flag is reset to
   0 at the start of the next par_invoke_stream. Single-stream-at-a-time
   design (see par_ffi.c) makes a process-global flag sufficient. */
void par_cancel_stream(par_runtime_t* rt);

/* v0.7.10+: per-stream-handle async API. Eliminates the Python daemon
   thread that caused PAR-7be SIGABRT under OCaml 5.x domain slot limits.
   par_stream_start enqueues work from main thread and returns a handle;
   par_stream_poll is pure C (no OCaml runtime access, no domain slot);
   caller drives chunk consumption via repeated polls. */
typedef struct par_stream_handle par_stream_handle_t;
par_stream_handle_t* par_stream_start(par_runtime_t* rt, const char* agent_id,
                                       const char* message,
                                       const char* extra_headers_json);
/* Returns: malloc'd JSON chunk (caller frees), or (char*)1 sentinel when
   stream done (then call par_stream_take_final), or NULL on timeout. */
char* par_stream_poll(par_stream_handle_t* h, int timeout_ms);
void  par_stream_cancel(par_stream_handle_t* h);
char* par_stream_take_final(par_stream_handle_t* h);
void  par_stream_free(par_stream_handle_t* h);

/* v0.9.x Wave 3: async invoke start/poll/cancel. Mirrors the streaming
   handle API but for non-streaming invoke. par_invoke_start enqueues
   work on the work_loop domain and returns an integer handle ID;
   par_invoke_poll returns JSON status (pending/ok/cancelled/error);
   par_invoke_cancel sets per-handle atomic cancel flag. */
int   par_invoke_start(par_runtime_t* rt, const char* agent_id,
                       const char* message, int save, int update_current,
                       const char* extra_headers_json);
char* par_invoke_poll(int handle_id, int timeout_ms);
void  par_invoke_cancel(int handle_id);

/* Event subscription */
typedef void (*par_event_callback)(const char* event_type, const char* event_json);
int par_event_subscribe(par_runtime_t* rt, par_event_callback cb);

/* Version */
char* par_version(void);
int   par_set_request_timeout(double seconds);

/* Override the sqlite-vec extension path. Must be called BEFORE par_init
   (or before the first add_documents). Returns 0 on success, -1 on failure. */
int   par_set_vec_extension_path(const char* path);

/* Cleanup */
void par_result_free(par_result_t* result);

/* HITL approval (v0.8.0) */
int   par_register_approval_handler(par_runtime_t* rt, const char* config_json);
int   par_resume_approval(par_runtime_t* rt, const char* run_id,
                          const char* outcome_json);
char* par_invoke_parallel(par_runtime_t* rt, const char* specs_json);

#ifdef __cplusplus
}
#endif

#endif /* PAR_FFI_H */
