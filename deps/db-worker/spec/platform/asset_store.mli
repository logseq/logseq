(* Per-repo binary asset store (db-sync asset upload/download).
   Platform-resolved: node stores under the graphs dir, the browser uses pfs.
   Bodies are raw byte strings. *)

(* Filesystem path for the asset file, e.g. used by cljs' local-assets-dir
   "assets" layout. *)
val path : repo:string -> name:string -> string

val read_bytes : repo:string -> name:string -> string Db_worker_effect.t
val write_bytes : repo:string -> name:string -> string -> unit Db_worker_effect.t
(* Create without replacing a competing writer. Return false only if the
   destination already exists. Other storage errors reject the task. *)
val write_bytes_if_absent : repo:string -> name:string -> string -> bool Db_worker_effect.t
val exists : repo:string -> name:string -> bool Db_worker_effect.t
val delete : repo:string -> name:string -> unit Db_worker_effect.t

(* Explicit browser graph deletion only, after the database unlink succeeds.
   Native graph storage already owns its attachment directory. *)
val remove_graph_files : repo:string -> unit Db_worker_effect.t
