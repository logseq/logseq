(* Toast helpers: Toast.show pushes a toast straight into the model.
   Document 'ls:toast'/'ls:toast-close' CustomEvents are wired by
   Worker_events.init; don't double-listen here. *)

let dismiss id =
  Runtime.send (Action.Toast_dismiss id);
  Runtime.flush ()

let show ?key ?code ?duration ~kind msg =
  Option.iter (fun key -> Runtime.send (Action.Toast_dismiss_key key)) key;
  Runtime.send
    (Action.Toast_push
       { Model.toast_id = 0
       ; toast_text = msg
       ; toast_code = code
       ; toast_kind = kind
       ; toast_key = key
       ; toast_duration = duration
       });
  Runtime.flush ()

let success msg = show ~kind:"success" msg
let error msg = show ~kind:"error" msg
let warning msg = show ~kind:"warning" msg
let reserved_graph_name_key = "reserved-graph-name"
let code ?(prefix = "") ?(copy_first = false) msg =
  show ~kind:"success"
    ~code:(Model.Code {code_text = msg; code_copy_first = copy_first})
    (prefix ^ msg)

let link ~label url =
  show ~kind:"success" ~duration:0 ~code:(Model.Link url) label
