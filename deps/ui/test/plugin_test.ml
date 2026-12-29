open Test_check

let model_stub = ref Model.initial

let run suite =
  Stub_dom.install ();
  Platform_web.install ~request_flush:Runtime.flush ~dom:Ui_dom_web.ops
    ~timers:Ui_dom_web.timers ~files:Ui_dom_web.files;
  Runtime.read_model := (fun () -> !model_stub);
  let timeout = Js.Global.setTimeout ~f:(fun () -> failwith "Plugin test did not finish") 10000 in
  let finish () =
    Js.Global.clearTimeout timeout;
    if !failures <> 0 then failwith (Printf.sprintf "%d failed checks" !failures);
    Js.log (Printf.sprintf "Passed %d checks" !checks)
  in
  suite ~finish

(* Only test drivers can replace the worker or drive layout restoration. *)
module Runtime = struct
  let signal_get = Runtime.signal_get
  let signal_set = Runtime.signal_set
  let worker = Runtime.worker
end

module Layout_state = struct
  include Plugin_api.Layout_state
  type scroll_restore_context = Layout_state.scroll_restore_context =
    | Fresh_route_commit
    | Stored_position
  let restores_scroll = Layout_state.restores_scroll
  let entity_key_hit = Layout_state.entity_key_hit
  let layout_uuids = Layout_state.layout_uuids
  let payload_uuid = Layout_state.payload_uuid
  let pane_loaded = Layout_state.pane_loaded
  let route_committed = Layout_state.route_committed
  let route_target = Layout_state.route_target
  let sync_pane_from_route = Layout_state.sync_pane_from_route
end

module Layout_model = Layout_model
module Model = Plugin_api.Model
module Drag_drop = Plugin_api.Drag_drop
module Ui_unicode = Plugin_api.Ui_unicode

module Core_plugins = struct
  let picker = Core_plugins.picker
  let terminal_ids = Core_plugins.terminal_ids
end

module Platform = struct
  let local_storage_set = Platform.local_storage_set
  let local_storage_remove = Platform.local_storage_remove
end
