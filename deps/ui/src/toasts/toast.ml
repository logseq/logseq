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

let ready_callbacks = ref []
let ready_watch_installed = ref false

let flush_ready_callbacks () =
  let callbacks = List.rev !ready_callbacks in
  ready_callbacks := [];
  List.iter (fun callback -> callback ()) callbacks

let when_ready callback =
  if (Runtime.model ()).Model.phase = Model.Ready then callback ()
  else
    match !Runtime.model_source with
    | None -> callback ()
    | Some source ->
        ready_callbacks := callback :: !ready_callbacks;
        if not !ready_watch_installed then begin
          ready_watch_installed := true;
          ignore
            (Signal.subscribe ~emit_initial:false source (fun model ->
                 if model.Model.phase = Model.Ready then
                   !Runtime.schedule_flush flush_ready_callbacks))
        end

let warning_when_ready msg = when_ready (fun () -> warning msg)
let reserved_graph_name_key = "reserved-graph-name"
let code ?(prefix = "") ?(copy_first = false) msg =
  show ~kind:"success"
    ~code:(Model.Code {code_text = msg; code_copy_first = copy_first})
    (prefix ^ msg)

let link ~label url =
  show ~kind:"success" ~duration:0 ~code:(Model.Link url) label
