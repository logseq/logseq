(* Block drag & drop via @dnd-kit/dom — replaces the native HTML5
   dragstart/dragover/drop/dragend path (cljs block.cljs on-drag-start /
   block-drag-over / block-drop).

   A MutationObserver keeps one dnd-kit Draggable per mounted
   .bullet-container[data-blockid] (drag source) and one Droppable per
   .ls-block[data-blockid]. Drop-target resolution mirrors the native
   closest('.ls-block'): nested blocks outrank their ancestors via
   collisionPriority = nesting depth, so the innermost block under the
   pointer always wins the collision sort. *)

module K = Dnd_kit
module S = Editor_state
module A = Editor_actions
module Session = Block_drag_session

type element = Web_dom.el

(* ---------- registration ---------- *)

let draggables : Web_dom.js_map = Web_dom.new_js_map ()
let droppables : Web_dom.js_map = Web_dom.new_js_map ()
let uid = ref 0

let next_id prefix =
  incr uid;
  prefix ^ string_of_int !uid

(* number of ancestor .ls-block elements — nested blocks get a higher
   collision priority so the innermost candidate wins, mirroring
   el.closest('.ls-block') on the native path *)
let rec block_depth acc el =
  match Web_dom.el_parent el with
  | Some p -> block_depth (acc + if Web_dom.el_matches p ".ls-block" then 1 else 0) p
  | None -> acc

let register_source m el =
  if not (Web_dom.js_map_has draggables el) then
    match Web_dom.el_get_attr el "data-blockid" with
    | Some u ->
        let d =
          K.new_draggable
            (K.draggable_opts ~id:(next_id "src") ~element:el
               ~data:(K.uuid_data ~uuid:u ()) ())
            m
        in
        Web_dom.js_map_set draggables el d
    | None -> ()

let register_target m el =
  if not (Web_dom.js_map_has droppables el) then
    match Web_dom.el_get_attr el "data-blockid" with
    | Some u ->
        let dp =
          K.new_droppable
            (K.droppable_opts ~id:(next_id "tgt") ~element:el
               ~data:(K.uuid_data ~uuid:u ())
               ~collisionPriority:(block_depth 0 el)
               ())
            m
        in
        Web_dom.js_map_set droppables el dp
    | None -> ()

let sweep map destroy =
  Web_dom.js_map_each map (fun entity el ->
      if not (Web_dom.el_is_connected el) then begin
        destroy entity;
        Web_dom.js_map_del map el
      end)

let scan m =
  Array.iter (register_source m)
    (Web_dom.query_selector_all_arr ".bullet-container[data-blockid]");
  Array.iter (register_target m) (Web_dom.query_selector_all_arr ".ls-block[data-blockid]");
  sweep draggables K.destroy_draggable;
  sweep droppables K.destroy_droppable

(* dnd-kit supplies the browser's pointer and keyboard sensors. The
   drag session owns activation, validation, preview and commit on both hosts. *)
let keyboard_drag = ref false

let on_drag_start ev _m =
  let op = K.ev_operation ev in
  keyboard_drag := Option.fold ~none:false
      ~some:(fun event -> K.native_type event = "keydown") (K.ev_native ev);
  Option.iter (fun source ->
    Option.iter (fun el ->
      let uuid = K.entity_uuid (K.entity_data source) in
      if S.ready () && S.find uuid <> None then
        Session.activate (S.drag_owner ~scope:(A.scope_of_el (Ui_dom_web.el_of el)) uuid))
      (K.draggable_element source)) (K.op_source op)

let coords_of ev op =
  match K.ev_native ev with
  | Some nev when not !keyboard_drag -> K.client_x nev, K.client_y nev
  | _ ->
      match K.pos_current (K.op_position op) with
      | Some pt -> K.pt_x pt, K.pt_y pt
      | None -> 0., 0.

let target_at op ~x ~y =
  let hit =
    if !keyboard_drag then
      Option.bind (K.op_target op) (fun target ->
        Option.map Ui_dom_web.el_of (K.droppable_element target))
    else Ui_services.dom_element_at x y in
  Option.bind (Session.source ()) (fun source ->
    Option.bind hit (fun hit ->
      Option.bind (hit.Ui_services.closest ".ls-block[data-blockid]") (fun row ->
        fst (Session.target_at ~source ~hit ~row ~x ~y))))

let pending_move = ref None
let move_scheduled = ref false

let update_from_event ev =
  if Session.ready () then begin
    let op = K.ev_operation ev in
    let x, y = coords_of ev op in
    pending_move := Some (x, y, target_at op ~x ~y);
    if not !move_scheduled then begin
      move_scheduled := true;
      Web_dom.request_animation_frame (fun () ->
        move_scheduled := false;
        let event = !pending_move in
        pending_move := None;
        if Session.ready () then
          Option.iter (fun (x, y, target) -> Session.move ~x ~y ~target) event)
    end
  end

let on_drag_end ev _m =
  pending_move := None;
  if Session.ready () && not (K.ev_canceled ev) then begin
    let op = K.ev_operation ev in
    let x, y = coords_of ev op in
    let alt = Option.fold ~none:false ~some:Web_dom.ev_alt (K.ev_native ev) in
    Session.drop ~alt (target_at op ~x ~y)
  end else Session.cancel ()

(* ---------- install ---------- *)

let installed = State_cell.Once.make ()

let install () =
  State_cell.Once.run installed (fun () ->
    let sensors =
      [| K.sensor_configure K.pointer_sensor
           (K.sensor_opts
              (* the bullet sits inside an interactive a.bullet-link-wrap,
                 which the default preventActivation would reject; and a
                 distance-only constraint keeps plain clicks (no pointer
                 move) from activating a drag, like the native path *)
              ~preventActivation:(fun _ev _src -> false)
              ~activationConstraints:(fun _ev _src ->
                [| K.new_distance (K.distance_opts ~value:4.0 ()) |])
              ());
         (* Enter follows the page link. Space still picks up the row. *)
         K.sensor_configure K.keyboard_sensor
           (K.keyboard_opts ~preventActivation:(fun ev source ->
              K.prevent_activation (K.sensor_defaults K.keyboard_sensor) ev source
              || (Web_dom.ev_key ev = "Enter"
                  && Option.exists (fun el -> Web_dom.el_matches el "a.bullet-container")
                       (Web_dom.ev_target ev))) ()) |]
    in
    let plugins =
      K.preset_plugins K.default_preset
      |> Array.to_list
      |> List.filter (fun plugin -> plugin != K.feedback_plugin)
      |> Array.of_list in
    let m = K.make_manager (K.manager_opts ~sensors ~plugins ()) in
    let mon = K.monitor m in
    K.on mon "dragstart" on_drag_start ();
    K.on mon "dragmove" (fun ev _ -> update_from_event ev) ();
    K.on mon "dragover" (fun ev _ -> update_from_event ev) ();
    K.on mon "dragend" on_drag_end ();
    let cancel ev =
      pending_move := None;
      Session.cancel ();
      K.stop (K.actions m) (K.stop_opts ~event:ev ~canceled:true ())
    in
    Web_dom.add_window_listener "blur" cancel;
    Web_dom.on_document_event "visibilitychange" (fun ev ->
      if not (Web_dom.document_visible ()) then cancel ev);
    scan m;
    let obs = Web_dom.new_observer (fun () -> scan m) in
    Web_dom.obs_observe obs Web_dom.document_element (Web_dom.mo_opts ~childList:true ~subtree:true))
