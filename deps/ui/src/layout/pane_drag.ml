(* One drag, from the pane handle or the tab strip to its drop. *)

module L = Layout_model

(* A pane is picked up by its handle, a tab by pulling it out of the strip.
   Both end in the same place: a column of this workspace or a tab. *)

type cargo = Pane of L.id | Tab of L.id

type pane_drag = {
  cargo : cargo;
  leaf : L.id; (* the document on the card *)
  title : string;
  return_to : L.id; (* the tab to show again if the drag is cancelled *)
  mutable canvas : Pane_motion.rect option;
  mutable tabs : (L.id * Pane_motion.rect) list;
  mutable x : float;
  mutable y : float;
  mutable folded : bool;
  mutable released : bool; (* before the workspace was ready *)
}

let active : pane_drag option ref = ref None

let rect_of_measure (x, y, w, h) : Pane_motion.rect = { x; y; w; h }

let measure id ok =
  ignore (Ui_task.bind (Ui_services.dom_measure_rect id)
    (fun r -> ok (rect_of_measure r); Ui_task.resolve ()))

let driver () = Pane_driver.current ()

let drag_target st d =
  match d.canvas with
  | None -> None
  | Some canvas when d.y < canvas.y -> Some `Strip
  | Some canvas ->
      let layout = Runtime.signal_get st.Layout_state.layout in
      let panes = L.leaf_count layout in
      let count, carried = match d.cargo with
        | Pane id -> panes, Some id
        | Tab _ -> panes + 1, None in
      let columns = float count in
      let width = Float.max canvas.w
          (Pane_motion.min_pane *. columns +. Pane_motion.gap *. (columns -. 1.)) in
      Some (`Slot { Layout_state.carried;
        index = Pane_motion.slot ~width ~count (d.x -. canvas.x) })

let track_drag st d =
  (driver ()).drag ~x:d.x ~y:d.y;
  let fold folded =
    if d.folded <> folded then begin
      d.folded <- folded;
      (driver ()).fold (if folded then Some d.title else None)
    end in
  match drag_target st d with
  | None -> ()
  | Some `Strip ->
      fold true;
      (match d.cargo with Tab _ -> Layout_state.show_preview st None | Pane _ -> ())
  | Some (`Slot preview) ->
      fold false;
      Layout_state.show_preview st (Some preview)

(* [reveal] shows the workspace under the card and then calls back. *)
let rec start st ~cargo ~leaf ~title ~return_to ~partner ~reveal ~x ~y =
  let layout = Runtime.signal_get st.Layout_state.layout in
  let d = { cargo; leaf; title; return_to; canvas = None; tabs = []; x; y; folded = false;
            released = false } in
  active := Some d;
  let tab = match cargo with
    | Pane _ -> None
    | Tab _ ->
        let panes = match List.find_opt (fun (w : L.workspace) -> w.ws_id = partner) layout.workspaces with
          | Some w -> List.length (L.leaves w.root)
          | None -> 1 in
        let width = float (Runtime.signal_get st.canvas_width) in
        Some (title, (width -. Pane_motion.gap *. float panes) /. float (panes + 1)) in
  (driver ()).lift ~leaf ~tab ~x ~y;
  let live () = match !active with Some current -> current == d | None -> false in
  List.iter (fun (w : L.workspace) ->
    measure (Printf.sprintf "ws-%d" w.ws_id) (fun r ->
      if live () then d.tabs <- (w.ws_id, r) :: d.tabs)) layout.workspaces;
  reveal (fun () -> if live () then
    measure Pane_driver.canvas_id (fun r ->
      if live () then begin
        d.canvas <- Some r;
        track_drag st d;
        if d.released then finish st
      end))

and move st x y =
  Option.iter (fun d -> d.x <- x; d.y <- y; track_drag st d) !active

(* The tab that the card would push to the right. *)
and tab_after st d =
  let layout = Runtime.signal_get st.Layout_state.layout in
  let right_of (w : L.workspace) =
    match List.assoc_opt w.ws_id d.tabs with
    | Some r -> d.x < r.x +. r.w /. 2.
    | None -> false in
  match List.find_opt right_of layout.workspaces with
  | Some w -> w.ws_id
  | None -> -1

and settle st ~leaf change =
  (driver ()).drop ~leaf (fun () ->
    Runtime.signal_set st.Layout_state.preview None;
    change ())

and cancel st =
  Option.iter (fun d ->
    active := None;
    let leaf = match d.cargo with Pane id -> Some id | Tab _ -> None in
    settle st ~leaf (fun () ->
      if (Runtime.signal_get st.Layout_state.layout).active_ws <> d.return_to then
        Layout_state.commit st (fun l -> L.switch_workspace l d.return_to))) !active

and finish st =
  Option.iter (fun d ->
    match drag_target st d with
    | None -> d.released <- true
    | Some target ->
        active := None;
        let commit change = Layout_state.commit ~focus:"#main-content-container" st change in
        match target, d.cargo with
        | `Slot { index; _ }, Pane id ->
            settle st ~leaf:(Some id) (fun () ->
              commit (fun l -> L.focus_leaf (L.move_leaf l id index) id))
        | `Slot { index; _ }, Tab ws ->
            let join l = L.join_workspace ~index l ws in
            !Layout_state.prepare (join (Runtime.signal_get st.layout)) (fun () ->
              settle st ~leaf:(Some d.leaf) (fun () -> commit join))
        | `Strip, Pane id ->
            let before = tab_after st d in
            settle st ~leaf:None (fun () -> commit (fun l -> L.extract_leaf ~before l id))
        | `Strip, Tab ws ->
            let before = tab_after st d in
            settle st ~leaf:None (fun () -> commit (fun l ->
              L.switch_workspace (if before = ws then l else L.reorder_workspace l ws before) ws)))
    !active

let listen_for_escape ~scope st =
  Ui_services.dom_subscribe_document_event ~scope ~capture:true "keydown" (fun event ->
    if event.key = Some "Escape" && Option.is_some !active then begin
      event.prevent_default ();
      event.stop_propagation ();
      cancel st
    end)
