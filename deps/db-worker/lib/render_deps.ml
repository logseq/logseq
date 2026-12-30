(* search-handler/search-blocks — repo, query string, limit -> matching
   block entities, in the order search returns them. Used by
   :block-unlinked-ref-exists and by quoted-string DSL query resources. *)
let search_blocks_fn :
    (repo:string -> db:Datascript.db -> string -> int -> Datascript.entity list) option ref =
  ref None

(* None means the index could not answer and generic search is needed. *)
let search_substring_blocks_fn :
    (repo:string -> db:Datascript.db -> string -> int ->
     matches:(uuid:string -> bool) -> bool option) option ref =
  ref None

let search_blocks ~repo ~db query limit : Datascript.entity list =
  match !search_blocks_fn with
  | Some f -> f ~repo ~db query limit
  | None ->
      raise
        (Dispatcher.Exn_info
           ("Search is not available in this worker", []))

let search_substring_blocks ~repo ~db query limit ~matches =
  match !search_substring_blocks_fn with
  | Some f -> f ~repo ~db query limit ~matches
  | None -> None
