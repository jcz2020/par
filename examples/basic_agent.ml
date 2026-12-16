open Par

let () =
  let config = {
    Types.persistence = `Sqlite "par.db";
    event_bus = Runtime.default_event_bus_config;
    default_quota = Runtime.default_quota;
    shutdown = Runtime.default_shutdown_config;
    embedding_provider = None;
    llm_providers = [];
    eval_limits = { max_depth = 10; max_node_visits = 1000 };
  parallel_tool_execution = true;
  bash_confirm = Runtime.default_bash_confirm;
  event_retention_seconds = 604800.0;
  } in
  Eio_main.run (fun _env ->
    Eio.Switch.run (fun switch ->
      match Runtime.create ~config switch with
      | Error _err ->
        Printf.eprintf "Failed to create runtime: %s\n"
          (Printexc.to_string (Failure "error"))
      | Ok rt ->
        let tool = match Runtime.register_tool rt
          ~name:"echo"
          ~description:"Echoes back the input"
          ~input_schema:(`Assoc [ ("type", `String "object"); ("properties", `Assoc []) ])
          ~handler:(fun input _token ->
            Types.Success (`String (Printf.sprintf "Echo: %s" (Yojson.Safe.to_string input))))
          () with
        | Ok t -> t
        | Error _ -> failwith "Tool registration failed" in
        let agent = {
          Types.id = "echo-agent";
          system_prompt = stable_prompt "You are an echo assistant.";
          system_prompt_template = None;
          model = {
            provider = `Openai;
            model_name = "gpt-4";
            api_base = None;
            temperature = 0.7;
            max_tokens = None;
            top_p = None;
            stop_sequences = None;
          };
          tools = [ tool.descriptor ];
          max_iterations = 5;
          middleware = [];
          retry_policy = None;
          context_strategy = None;
          resource_quota = None; max_execution_time = None; early_stopping_method = Force;
          on_max_tokens = Some Return_partial; max_continuation_chunks = Some 3;
          tool_timeout = None;
          context_compression_threshold = None; compression_cooldown_messages = None; context_window_override = None; cache_strategy = No_caching;
        } in
        ignore (Runtime.register_agent rt agent);
        Printf.printf "Agent registered: %s\n" agent.id;
        ignore (Runtime.close rt)
    )
  )
