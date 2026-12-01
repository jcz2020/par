(* Turn a free-form user query into an FTS5 MATCH expression.

   Each whitespace-separated token is quoted and the tokens are joined with
   AND. Quoting makes operators (OR, NEAR, -, *, :) and unbalanced quotes
   literal text instead of syntax, so arbitrary user input cannot produce a
   MATCH parse error. Empty input yields the empty string; callers must treat
   that as "no query" instead of handing it to MATCH. *)

let sanitize (query : string) : string =
  let tokens = Str.split (Str.regexp "[ \t\r\n]+") (String.trim query) in
  let quoted =
    List.map
      (fun token ->
         let buf = Buffer.create (String.length token + 2) in
         Buffer.add_char buf '"';
         String.iter
           (fun c ->
              if c = '"' then Buffer.add_string buf "\"\""
              else Buffer.add_char buf c)
           token;
         Buffer.add_char buf '"';
         Buffer.contents buf)
      tokens
  in
  String.concat " AND " quoted
