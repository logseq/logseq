(** Shared constants, mirroring clj-e2e's [const.clj]. *)

(* Run the same scenarios twice, in separate processes, so shared graphs
   and counters never leak between the original and Unicode fixtures. *)
let unicode = Config.env_opt "E2E_UNICODE" = Some "1"

let text s = if unicode then s ^ Unicode_samples.app_rich else s

(* Keep titles short enough for search result rows and single-token tags. *)
let name s = if unicode then s ^ Unicode_samples.app_title else s

let page_counter = ref 0

let next_page_name () =
  incr page_counter;
  name ("page " ^ string_of_int !page_counter)

let graph_name = "e2e-test"
