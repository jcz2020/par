type t = {
  db : Sqlite3.db;
  mutex : Eio.Mutex.t;
  mutable dimension : int;
  mutable infer_dimension : bool;
  embedding_model : string option;
  embedding : Memory_service.embedding_fn option;
}

val create :
  ?dimension:int ->
  ?embedding_model:string ->
  ?infer_dimension:bool ->
  ?rebuild_embeddings:bool ->
  ?embedding_fn:Memory_service.embedding_fn ->
  string ->
  (t, Memory_error.memory_error) result
(** Open or create the store. The embedding model and dimension are persisted
    in [memory_store_meta]. If an existing store contains vectors for another
    model/dimension, opening fails with a clear error unless
    [rebuild_embeddings:true] is supplied. With rebuild enabled, all entries
    are re-embedded transactionally before the store is returned.

    [infer_dimension:true] adopts the stored dimension on reopen and, while the
    vector table is still empty, adopts the dimension returned by the first
    embedding call. This is useful for local/Ollama embeddings whose dimension
    is not configured in advance. *)

val rebuild_embeddings :
  t ->
  (int, Memory_error.memory_error) result
(** Drop and repopulate the vector table using the store's configured
    embedding function and model. Returns the number of re-embedded entries.
    A failure rolls the vector-table replacement back. *)

val add :
  t ->
  content:string ->
  ?summary:string ->
  ?scope:string ->
  ?metadata:(string * Yojson.Safe.t) list ->
  ?categories:string list ->
  ?source:string ->
  unit ->
  (Memory_object.memory_object, Memory_error.memory_error) result

val search :
  t ->
  ?mode:Memory_service.search_mode ->
  ?scope:string ->
  ?limit:int ->
  string ->
  (Memory_object.memory_object list, Memory_error.memory_error) result

val hybrid_search :
  t ->
  ?scope:string ->
  ?limit:int ->
  ?weight_fts:float ->
  ?weight_vec:float ->
  ?rrf_k:int ->
  query:string ->
  query_vec:float array ->
  unit ->
  (Memory_object.memory_object list, Memory_error.memory_error) result

val update :
  t ->
  Memory_object.memory_object ->
  (Memory_object.memory_object, Memory_error.memory_error) result

val delete :
  t ->
  string ->
  (unit, Memory_error.memory_error) result

val list_all :
  t ->
  ?scope:string ->
  ?limit:int ->
  unit ->
  (Memory_object.memory_object list, Memory_error.memory_error) result

val get :
  t ->
  string ->
  (Memory_object.memory_object option, Memory_error.memory_error) result

val upsert :
  t ->
  Memory_object.memory_object ->
  (Memory_object.memory_object, Memory_error.memory_error) result

val close : t -> unit

val render_index :
  t ->
  ?max_entries:int ->
  ?scope:string ->
  unit ->
  string

val make_service :
  ?dimension:int ->
  ?embedding_model:string ->
  ?infer_dimension:bool ->
  ?rebuild_embeddings:bool ->
  ?embedding_fn:Memory_service.embedding_fn ->
  string ->
  (Memory_service.memory_service, Memory_error.memory_error) result
