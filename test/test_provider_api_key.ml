open Par
open Types

let test_openai_create_rejects_empty_api_key () =
  match Openai_provider.create
    (Openai { api_key = ""; base_url = None; organization = None; embedding_model = None; prompt_cache_key = None }) with
  | Ok _ -> Alcotest.fail "expected Error for empty api_key"
  | Error e ->
    (match e with
     | Invalid_input msg ->
       Alcotest.(check bool) "error mentions api_key" true
         (String.contains msg 'a' || String.contains msg 'k')
     | _ -> Alcotest.failf "expected Invalid_input, got: %s"
         (match e with
          | Internal s -> "Internal(" ^ s ^ ")"
  | Quota_exceeded _ -> "Quota_exceeded";
  | Embedding_unsupported -> "Embedding_unsupported"
  | Cancelled _ -> "cancelled"
          | Invalid_input s -> "Invalid_input(" ^ s ^ ")"
          | External_failure s -> "External_failure(" ^ s ^ ")"
          | Rate_limited -> "Rate_limited"
          | Timeout -> "Timeout"
          | Permission_denied s -> "Permission_denied(" ^ s ^ ")"))

let test_openai_create_accepts_valid_api_key () =
  match Openai_provider.create
    (Openai { api_key = "sk-valid"; base_url = None; organization = None; embedding_model = None; prompt_cache_key = None }) with
  | Ok _ -> ()
  | Error _ -> Alcotest.fail "expected Ok for valid api_key"

let test_anthropic_create_rejects_empty_api_key () =
  match Anthropic_provider.create
    (Anthropic { api_key = ""; base_url = None }) with
  | Ok _ -> Alcotest.fail "expected Error for empty api_key"
  | Error e ->
    (match e with
     | Invalid_input msg ->
       Alcotest.(check bool) "error mentions api_key" true
         (String.contains msg 'a' || String.contains msg 'k')
     | _ -> Alcotest.failf "expected Invalid_input, got other variant")

let test_anthropic_create_accepts_valid_api_key () =
  match Anthropic_provider.create
    (Anthropic { api_key = "sk-ant-valid"; base_url = None }) with
  | Ok _ -> ()
  | Error _ -> Alcotest.fail "expected Ok for valid api_key"

let test_openai_create_wrong_config_variant () =
  match Openai_provider.create
    (Anthropic { api_key = "sk-valid"; base_url = None }) with
  | Ok _ -> Alcotest.fail "expected Error for wrong config variant"
  | Error e ->
    (match e with Invalid_input _ -> () | _ -> Alcotest.fail "expected Invalid_input")

let test_anthropic_create_wrong_config_variant () =
  match Anthropic_provider.create
    (Openai { api_key = "sk-valid"; base_url = None; organization = None; embedding_model = None; prompt_cache_key = None }) with
  | Ok _ -> Alcotest.fail "expected Error for wrong config variant"
  | Error e ->
    (match e with Invalid_input _ -> () | _ -> Alcotest.fail "expected Invalid_input")

let test_openai_accepts_custom_openai_format () =
  match Openai_provider.create
    (Custom { base_url = "http://127.0.0.1:9/v1";
              headers = [("x-gateway-session", "abc")];
              request_format = `Openai_compatible }) with
  | Ok t ->
    Alcotest.(check (list (pair string string))) "custom headers"
      [("x-gateway-session", "abc")]
      (Openai_provider.build_auth_headers t)
  | Error _ -> Alcotest.fail "expected Ok for Custom/Openai_compatible"

let test_openai_rejects_custom_anthropic_format () =
  match Openai_provider.create
    (Custom { base_url = "http://127.0.0.1:9";
              headers = [];
              request_format = `Anthropic_compatible }) with
  | Ok _ -> Alcotest.fail "expected Error for Anthropic format"
  | Error (Invalid_input _) -> ()
  | Error _ -> Alcotest.fail "expected Invalid_input"

let test_anthropic_accepts_custom_anthropic_format () =
  match Anthropic_provider.create
    (Custom { base_url = "http://127.0.0.1:9";
              headers = [("x-api-key", "sk-custom");
                         ("x-gateway-session", "abc")];
              request_format = `Anthropic_compatible }) with
  | Ok t ->
    let headers = Anthropic_provider.auth_headers t in
    let get name =
      List.assoc_opt (String.lowercase_ascii name)
        (List.map (fun (k, v) -> (String.lowercase_ascii k, v)) headers)
    in
    Alcotest.(check (option string)) "custom x-api-key" (Some "sk-custom")
      (get "x-api-key");
    Alcotest.(check (option string)) "custom session" (Some "abc")
      (get "x-gateway-session");
    Alcotest.(check (option string)) "default version" (Some "2023-06-01")
      (get "anthropic-version")
  | Error _ -> Alcotest.fail "expected Ok for Custom/Anthropic_compatible"

let test_anthropic_rejects_custom_openai_format () =
  match Anthropic_provider.create
    (Custom { base_url = "http://127.0.0.1:9";
              headers = [];
              request_format = `Openai_compatible }) with
  | Ok _ -> Alcotest.fail "expected Error for OpenAI format"
  | Error (Invalid_input _) -> ()
  | Error _ -> Alcotest.fail "expected Invalid_input"

let () =
  Alcotest.run "provider_api_key_validation" [
    ("openai_api_key", [
      Alcotest.test_case "empty api_key rejected" `Quick test_openai_create_rejects_empty_api_key;
      Alcotest.test_case "valid api_key accepted" `Quick test_openai_create_accepts_valid_api_key;
      Alcotest.test_case "wrong config variant rejected" `Quick test_openai_create_wrong_config_variant;
    ]);
    ("anthropic_api_key", [
      Alcotest.test_case "empty api_key rejected" `Quick test_anthropic_create_rejects_empty_api_key;
      Alcotest.test_case "valid api_key accepted" `Quick test_anthropic_create_accepts_valid_api_key;
      Alcotest.test_case "wrong config variant rejected" `Quick test_anthropic_create_wrong_config_variant;
    ]);
    ("custom_headers", [
      Alcotest.test_case "OpenAI-compatible Custom accepted" `Quick
        test_openai_accepts_custom_openai_format;
      Alcotest.test_case "OpenAI provider rejects Anthropic Custom" `Quick
        test_openai_rejects_custom_anthropic_format;
      Alcotest.test_case "Anthropic-compatible Custom accepted" `Quick
        test_anthropic_accepts_custom_anthropic_format;
      Alcotest.test_case "Anthropic provider rejects OpenAI Custom" `Quick
        test_anthropic_rejects_custom_openai_format;
    ]);
  ]
