open Logseq

let () = ignore (ready (fun () ->
  let query = state "" in
  let items = [|item ~id:"one" ~label:"One" (); item ~id:"two" ~label:"Two" ()|] in
  let selected = state "one" in
  let on_select id = set selected id in
  register_sidebar "navigation" (fun () ->
    sidebar ~search:(search_field ~value:query ~placeholder:"Search tabs" ())
      ~shortcuts:(shortcut_dock ~items ~on_select)
      ~content:(tab_list ~items ~selected:(get selected) ~heading:(get query)
        ~on_select ~on_reorder:(fun from target -> set query (from ^ " to " ^ target)) ()) ())))
