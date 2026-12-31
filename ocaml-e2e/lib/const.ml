(** Shared constants, mirroring clj-e2e's [const.clj]. *)

let text s = s ^ Unicode_samples.app_rich

(* Keep titles short enough for search result rows and single-token tags. *)
let name s = s ^ Unicode_samples.app_title

let page_counter = ref 0

let next_page_name () =
  incr page_counter;
  name ("page " ^ string_of_int !page_counter)

let graph_name = "e2e-test"
