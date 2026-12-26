type outcome =
  | Cancelled
  | Inside_graph
  | Saved of { saved : int; missing : int }

(** Copies the files out of the graph under their own names. The desktop app
    asks for a folder; the browser downloads one ZIP. *)
val save : repo:string -> Asset_export_plan.file list -> outcome Js.Promise.t

val drain : choose:(unit -> string option) -> unit
