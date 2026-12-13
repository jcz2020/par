(* Fiber-local extra headers for outbound provider requests.

   The binding is inherited by forked fibers (the engine's parallel tool calls
   and parallel invokes), so a host sets it once per invoke and every LLM
   request in that conversation carries it. Provider-level static headers
   (llm_provider_config.Custom.headers) are a separate layer; this one
   overrides them. *)

let key : (string * string) list Eio.Fiber.key = Eio.Fiber.create_key ()

let current () =
  (* Outside an Eio fiber there is no binding; treat that as "no extra
     headers" rather than raising. *)
  match (try Eio.Fiber.get key with _ -> None) with
  | Some headers -> headers
  | None -> []

let with_headers headers f = Eio.Fiber.with_binding key headers f

(* Case-insensitive merge: later layers win. The winning entry keeps its
   casing; the position is the first place the name appeared. *)
let merge layers =
  let values = Hashtbl.create 16 in
  let order = ref [] in
  List.iter
    (fun layer ->
       List.iter
         (fun (name, value) ->
            let lower = String.lowercase_ascii name in
            if not (Hashtbl.mem values lower) then order := lower :: !order;
            Hashtbl.replace values lower (name, value))
         layer)
    layers;
  List.map (fun lower -> Hashtbl.find values lower) (List.rev !order)
