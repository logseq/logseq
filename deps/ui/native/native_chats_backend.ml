type t = {
  view :
    frame:Layout_plugin.frame ->
    Layout_model.id ->
    string ->
    Lui_elements.t;
  observe_layout : Lui_ui.ui_context -> Model.t Signal.signal -> Layout_state.t -> unit;
  shutdown : unit -> unit;
  loopback : unit -> (Native_desktop_server.endpoint option, string) result;
  deliver_files : int -> Ui_services.file list -> unit;
  deliver : int -> Js.Json.t list -> unit;
  confirm_paths : int -> open_file:(string -> in_channel option) -> string list -> unit;
  pasted : string -> Ui_services.file option;
}

let registered : t option ref = ref None

let loader : unit Lazy.t ref =
  ref (lazy (failwith "Native chats plugin loader is unavailable"))

let pending_observers :
    (int * Lui_ui.ui_context * Model.t Signal.signal * Layout_state.t) list ref =
  ref []

let next_observer_id = ref 0

let set_loader load = loader := lazy (load ())

let register backend =
  if Option.is_some !registered then
    failwith "Native chats plugin already registered";
  registered := Some backend;
  let observers = List.rev !pending_observers in
  pending_observers := [];
  List.iter
    (fun (_, context, ms, layout) -> backend.observe_layout context ms layout)
    observers

let load () =
  match !registered with
  | Some backend -> backend
  | None -> (
      Lazy.force !loader;
      match !registered with
      | Some backend -> backend
      | None -> failwith "Native chats plugin was not registered")

let view ~frame leaf_id payload = (load ()).view ~frame leaf_id payload

let observe_layout context ms layout =
  match !registered with
  | Some backend -> backend.observe_layout context ms layout
  | None ->
      incr next_observer_id;
      let id = !next_observer_id in
      pending_observers := (id, context, ms, layout) :: !pending_observers;
      Signal.on_dispose context.ui_scope (fun () ->
          pending_observers :=
            List.filter (fun (oid, _, _, _) -> oid <> id) !pending_observers)

let shutdown () =
  pending_observers := [];
  Option.iter (fun backend -> backend.shutdown ()) !registered

let loopback () =
  match Sys.getenv_opt "LOGSEQ_CHATS_ORIGIN" with
  | None -> Ok None
  | Some _ -> (load ()).loopback ()

let deliver_files id files =
  Option.iter (fun backend -> backend.deliver_files id files) !registered

let deliver id files =
  Option.iter (fun backend -> backend.deliver id files) !registered

let confirm_paths id ~open_file paths =
  Option.iter (fun backend -> backend.confirm_paths id ~open_file paths) !registered

let pasted s =
  Option.bind !registered (fun backend -> backend.pasted s)
