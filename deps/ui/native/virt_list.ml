(* Native twin of virt/virt_list.ml — emits every row as a real child
   (children spine identical to the web backend / master) and lets the
   OCaml host virtualize at render time: views materialize only
   when scrolled into view, the same model as logseq/chat.

   The data-virt-count attribute selects the lazy column path on the
   host side; the last child's onAppear fires a "virt-end" dom-event
   which drives [on_end] pagination (journals scroll-back; a no-op on
   fixed-size lists). *)

open Lui_elements

type section_measurements =
  { spacing_for : string -> float Signal.signal
  ; on_row_measure : string -> string -> string -> float -> unit
  ; on_width_change : float -> unit
  ; observe_eager : Lui_ui.ui_context -> root_id:string -> unit
  }

let section_spacings ?(blocks_only = false) ctx ~minimum:_ ~rows =
  ignore blocks_only;
  ignore rows;
  let spacing_for _ = Signal.constant ctx.Lui_ui.ui_scheduler 0. in
  { spacing_for
  ; on_row_measure = (fun _ _ _ _ -> ())
  ; on_width_change = (fun _ -> ())
  ; observe_eager = (fun _ ~root_id:_ -> ())
  }
module D = Logseq_el

let enabled_min ~virtualize ~min count =
  virtualize && count >= min

let enabled ~virtualize count = enabled_min ~virtualize ~min:64 count

(* the native host's eager rows sit inside one shared taffy layout, so the
   viewport's full warmup is far above its cold-start budget — a single
   viewport of eager rows keeps the first frame cheap; the lazy-mount
   sweep fills in the overscan margin right after paint *)
let clamp_initial_rows ctx n =
  if n >= 0 && Lui_ui.host ctx = Lui_protocol.GenericHost then min n 16 else n

(* The OCaml host delivers lazy-mount and virt-end notifications. *)
let lazy_spine ctx =
  match Lui_ui.host ctx with
  | Lui_protocol.GenericHost -> true
  | _ -> false

(* Lazy child rows are host-event driven rather than [view_row] phases.
   Export is a separate visibility input so ending it cannot overwrite a
   host visibility change; disposal unregisters the row's export input. *)
let exporting = ref false
let lazy_export_rows = Hashtbl.create 256
let lazy_export_row_ids = ref 0

let set_lazy_rows_exporting active =
  Hashtbl.iter (fun _ export -> Signal.set export active) lazy_export_rows

let register_lazy_export_row ctx =
  incr lazy_export_row_ids;
  let id = !lazy_export_row_ids in
  let export = Signal.state ctx.Lui_ui.ui_scheduler !exporting in
  Hashtbl.replace lazy_export_rows id export;
  Signal.on_dispose ctx.Lui_ui.ui_scope (fun () ->
      Hashtbl.remove lazy_export_rows id);
  export

let lazy_row ?node_key ?(style_class="") ?(pinned=fun () -> false)
    ?(visibility_changed=fun _ -> ()) ?(shared_extent=None)
    ~key ~estimate_size near ns render_child : t =
 Lui_elements.scoped (fun ctx ->
  let export = register_lazy_export_row ctx in
  let visible = Signal.map2 (fun near exporting -> near || exporting) ns (Signal.value export) in
  let extent = Signal.state ctx.Lui_ui.ui_scheduler (estimate_size 0) in
  let measured = ref false in
  (* The native viewport widget owns this binding through Logseq_el.
     A measured floating-point extent preserves scrolling coordinates
     when its content leaves the window. Never-measured rows price at
     the list's running average instead of the static estimate — real
     journal rows average far above 32px, and a fixed undershoot lets
     fast scrolling overrun the estimated document end so every row
     unmounts at once (white frames). *)
  let height =
    match shared_extent with
    | Some shared ->
        Signal.map2 (fun mounted (height, avg) ->
          Lui_protocol.StringValue
            (if mounted then "auto"
             else string_of_float (if !measured then height else Float.max height avg)))
          visible
          (Signal.map2 (fun h a -> (h, a)) (Signal.value extent) (Signal.value shared))
    | None ->
        Signal.map2 (fun mounted height ->
          Lui_protocol.StringValue (if mounted then "auto" else string_of_float height))
          visible (Signal.value extent)
  in
  (Logseq_el.el ?key:node_key ~style_class ~attrs:["data-lazy-mount",key]
    ~ext_prop_signals:["height",height] ~events:"lazy-mount lazy-unmount"
    ~on_dom_event:(fun name payload ->
      if name="lazy-mount" then begin
        visibility_changed true;
        Signal.set near true
      end
      else if name="lazy-unmount" then begin
        let fields = Option.get (Js.Json.decodeObject (Js.Json.parseExn (Option.get payload))) in
        let height = Option.get (Option.bind (Js.Dict.get fields "height") Js.Json.decodeNumber) in
        if not (Float.is_finite height) || height < 0. then
          invalid_arg "Invalid lazy row measured height";
        measured := true;
        (match shared_extent with
         | Some shared when height > 0. ->
             let cur = Runtime.signal_get shared in
             Signal.set shared
               (if cur <= 0. then height else (cur *. 0.8) +. (height *. 0.2))
         | _ -> ());
        Signal.set extent height;
        visibility_changed false;
        if not (pinned ()) then Signal.set near false
      end)
    [if_ ~test:visible
       (Lui_elements.custom (fun child_ctx child_parent ->
          Lui_elements.mount child_ctx ?parent:child_parent (render_child ())))]))

(* The desktop host can collect the incoming rows before painting the scroll
   transform. Keep the measured height on the same keyed row across a fling,
   and retain interactive rows until they leave the overscan band. *)
type row_phase = Spacer of int | Interactive

type viewport = {
  set_exporting : bool -> unit;
  visible_gap : right:int -> y:float -> height:float -> bool;
  update : right:int -> y:float -> h:float -> height:float -> pinned:bool -> bool;
}

let view_rows = Hashtbl.create 64
let has_view_rows () = Hashtbl.length view_rows > 0

let register_view ctx node view =
  let canonical () = Lui_runtime.canonical_node ctx.Lui_ui.ui_application node in
  Hashtbl.add view_rows node (canonical, view);
  Signal.on_dispose ctx.ui_scope (fun () -> Hashtbl.remove view_rows node)

let has_visible_spacer ~height ~rect_of =
  Hashtbl.to_seq_values view_rows |> Seq.exists (fun (canonical, view) ->
    match rect_of (canonical ()) with
    | Some (y, h, right) when h > 0. && y < height && y +. h > 0. ->
        view.visible_gap ~right ~y ~height
    | _ -> false)

let update_view_rows ~rect_of ~height ~pinned =
  Hashtbl.fold (fun _ (canonical, view) changed ->
    let node = canonical () in
    match rect_of node with
    | Some (y, h, right) when h > 0. ->
        view.update ~right ~y ~h ~height ~pinned:(pinned node) || changed
    | _ -> changed) view_rows false

(* PDF export also mounts outline footers that were outside the window.
   Rows created during that flush must see the same export state. *)
let set_exporting active =
  exporting := active;
  set_lazy_rows_exporting active;
  Hashtbl.iter (fun _ (_, view) -> view.set_exporting active) view_rows

let view_row ?(wrap = fun child -> column ~shrink:0. ~min_width:0 [child])
    ?retain_scope ~initial ~estimate render =
  Lui_elements.custom (fun ctx parent ->
    let initial_phase = if initial then Interactive else Spacer estimate in
    let phase = Signal.state ctx.Lui_ui.ui_scheduler
        (if !exporting then Interactive else initial_phase) in
    let saved = ref initial_phase in
    let set_exporting active =
      if active then begin
        saved := Signal.get_state phase;
        Signal.set phase Interactive
      end else Signal.set phase !saved in
    let draw = function
      | Spacer _ -> Logseq_el.nothing
      | Interactive -> render () in
    let node = Lui_elements.mount ctx ?parent
        (Ui_parts.int_prop Lui_protocol.MinHeight
          ~value:(reactive (function Spacer h -> h | _ -> 0) (Signal.value phase))
          (wrap (reactive draw (Signal.value phase)))) in
    let visible_gap ~right:_ ~y:_ ~height:_ =
      match Signal.get_state phase with Spacer _ -> true | _ -> false in
    let update ~right:_ ~y ~h ~height ~pinned =
        let current = Signal.get_state phase in
        let next =
          (* Keep a viewport of measured content for a quick reversal. *)
          let margin = match retain_scope, current with
            | Some _, Interactive -> max height 192.
            | _ -> 192. in
          if y >= height +. margin || y +. h <= -.margin then
            match current with
            | Interactive when pinned || Option.exists (fun scope ->
                Editor_state.selection_scope () = scope ||
                Option.exists (fun edit -> edit.Editor_state.scope = scope) (Editor_state.editing ()))
                retain_scope -> current
            | Interactive -> Spacer (int_of_float (Float.round h))
            | Spacer _ -> current
          else Interactive in
        if next = current then false else (Signal.set phase next; true) in
    register_view ctx node {visible_gap; update; set_exporting};
    node)

let list ?(prepaint = false) ?(scroll_parent_id = "main-content-container") ?(overscan = 5)
    ?(estimate_size = fun _ -> 32.) ?(initial_rows = -1) ?(list_attrs = [])
    ?(list_class = "ls-virt-list") ?(pin_key = fun () -> None)
    ?(pin_sig = fun () -> None)
    ?(data_sig = fun (_ : Lui_ui.ui_context) -> None)
    ?(on_end = fun () -> ())
    ?(same_item = fun (a : 'a) (b : 'a) -> a == b || a = b)
    ~key_of ~render (data : 'a array) : t =
  ignore scroll_parent_id;
  ignore overscan;
  Lui_elements.scoped (fun ctx ->
    let sched = ctx.Lui_ui.ui_scheduler in
    let arr_sig =
      match data_sig ctx with
      | Some s -> s
      | None -> Signal.constant sched data
    in
    let attrs_sig =
      Logseq_el.attrs_signal arr_sig (fun (arr : 'a array) ->
          list_attrs
          @ [ ("data-virt-count", string_of_int (Array.length arr)) ])
    in
    (* keyed rows with a per-key render version — mirrors the web twin:
       a splice keeps untouched rows mounted (adopted by key), and only
       rows whose item fails [same_item] get a version bump that remounts
       their row.  Callers whose items repaint internally from their own
       signals (journals' journal_page_sig) pass a key-only equality so
       splices never remount a whole day subtree. *)
    let versions : (string, int) Hashtbl.t = Hashtbl.create 16 in
    let prev_items : (string, 'a) Hashtbl.t = Hashtbl.create 16 in
    let source_sig =
      let prev : 'a array option ref = ref None in
      Signal.map
        (fun (arr : 'a array) ->
          (match !prev with
           | Some old ->
               Hashtbl.reset prev_items;
               Array.iter
                 (fun it -> Hashtbl.replace prev_items (key_of it) it)
                 old;
               Array.iter
                 (fun it ->
                   let k = key_of it in
                   match Hashtbl.find_opt prev_items k with
                   | Some old_it when same_item old_it it -> ()
                   | _ ->
                       (if Sys.getenv_opt "LOGSEQ_PERF" <> None then
                          Printf.eprintf "[virt-bump] %s\n%!" k);
                       Hashtbl.replace versions k
                         (1 + Option.value (Hashtbl.find_opt versions k)
                            ~default:0))
                 arr
           | None -> ());
          prev := Some arr;
          arr)
        arr_sig
    in
    let key_of_versioned (it : 'a) =
      Printf.sprintf "%s|%d" (key_of it)
        (Option.value (Hashtbl.find_opt versions (key_of it)) ~default:0)
    in
    (* [initial_rows >= 0]: every row has a viewport-owned mount state.
       The first [initial_rows] keys start mounted for the initial paint;
       they can leave the viewport like any later row. The
       placeholder is a childless `.ls-virt-row[data-lazy-mount]` the
       flat spine reads as a spacer; its onAppear dom-event flips `near`
       and the real row mounts in place. Row data stays in the keyed
       source, so splices keep identity either way. The eager set is
       keyed by row id, not index — indexing the source would dirty
       every downstream row signal on any splice. *)
    let initial_rows = clamp_initial_rows ctx initial_rows in
    let eager : (string, unit) Hashtbl.t = Hashtbl.create 64 in
    if initial_rows >= 0 then
      Array.iteri
        (fun i it ->
          if i < initial_rows then Hashtbl.replace eager (key_of it) ())
        (Signal.get arr_sig);
    let near_states : (string, bool Signal.state) Hashtbl.t =
      Hashtbl.create 8
    in
    let visible : (string, bool) Hashtbl.t = Hashtbl.create 8 in
    let near_of (k : string) : bool Signal.state =
      match Hashtbl.find_opt near_states k with
      | Some s -> s
      | None ->
          let in_view = Hashtbl.mem eager k in
          Hashtbl.replace visible k in_view;
          let s = Signal.state sched (in_view || pin_key () = Some k) in
          Hashtbl.replace near_states k s;
          s
    in
    (* Programmatic edit/insert can select an offscreen row before the
       viewport sees it. Keep the same pin contract as the web twin. *)
    Option.iter
      (fun source ->
        let last_pin = ref None in
        ignore (Signal.own ctx.Lui_ui.ui_scope
          (Signal.subscribe ~emit_initial:true source (fun _ ->
            let next_pin = pin_key () in
            if next_pin <> !last_pin then begin
              Option.iter (fun k ->
                if Hashtbl.find_opt visible k = Some false then
                  Signal.set (near_of k) false) !last_pin;
              last_pin := next_pin;
              Option.iter (fun k -> Signal.set (near_of k) true) next_pin
            end))))
      (pin_sig ());
    let shared_extent = Signal.state sched 0. in
    let estimates = Hashtbl.create 32 in
    if prepaint then Array.iteri (fun i it ->
      Hashtbl.replace estimates (key_of it) (int_of_float (estimate_size i))) data;
    let row_mount (it : 'a) : t =
      let k = key_of it in
      (* Hosts without a lazy-mount spine emit every
         row eagerly — the spacer would otherwise latch at 0px forever *)
      if initial_rows < 0 || not (lazy_spine ctx) then
        box [ render it ]
      else if prepaint then
          let estimate = match Hashtbl.find_opt estimates k with
            | Some size -> size | None -> int_of_float (estimate_size 0) in
          view_row ~initial:(Hashtbl.mem eager k) ~estimate (fun () -> render it)
      else
        let near = near_of k in
        let ns = (Signal.value (near)) in
        lazy_row ~key:k ~estimate_size ~pinned:(fun () -> pin_key () = Some k)
          ~shared_extent:(Some shared_extent)
          ~visibility_changed:(fun in_view -> Hashtbl.replace visible k in_view)
          near ns (fun () -> render it)
    in
    (* TODO(component): data-virt-count could ride ~data_attrs but the
       virt-end dom-event driving pagination has no component
       equivalent *)
    (Logseq_el.el ~style_class:list_class ~events:"virt-end"
      ~attrs_signal_v:attrs_sig
      ~on_dom_event:(fun _name _payload -> on_end ())
      [ Lui_elements.keyed
          ~source:(Signal.map Array.to_list source_sig)
          ~key:key_of_versioned ~cmp:String.compare
          ~mount:(fun item_sig -> row_mount (Signal.get item_sig)) ]))

(* Signal-driven row stream: same [ls-virt-list] shell but children are
   a keyed collection, so a splice republishes only the touched rows —
   on this backend every row is a real child anyway, so diffing per row
   is what keeps outliner ops cheap on huge pages (a single-block edit
   must not re-emit the whole stream). *)
type 'a window = { first : int; count : int; items : 'a array }

let table_windows = ref false
let enable_table_windows () = table_windows := true
let table_windows_supported () = !table_windows
let deferred_row ~scope ~estimate ~wrap render =
  if table_windows_supported () then view_row ~initial:false ~retain_scope:scope ~wrap ~estimate render
  else wrap (render ())

let table_window_overscan = 2

let recycled_rows (ctx : Lui_ui.ui_context) ~row_height ~rows ~count ~render_live =
  let height n = int_of_float (float n *. row_height) in
  (* Keep each visible index bound to a stable slot id even when the band
     grows (e.g. a page header scrolling offscreen). Indices that leave the
     band return their slots to the pool; entering indices reuse them. *)
  let active = Hashtbl.create 32 in
  let free_slots = ref [] in
  let next_slot = ref 0 in
  let slots = Signal.own_signal ctx.ui_scope (Signal.map (fun rows ->
    let present = Hashtbl.create (max 16 (List.length rows * 2)) in
    List.iter (fun (index, _) -> Hashtbl.replace present index ()) rows;
    Hashtbl.filter_map_inplace (fun index slot ->
      if Hashtbl.mem present index then Some slot
      else begin
        free_slots := slot :: !free_slots;
        None
      end) active;
    List.map (fun (index, item) ->
      let slot = match Hashtbl.find_opt active index with
        | Some s -> s
        | None ->
            let s = match !free_slots with
              | s :: rest -> free_slots := rest; s
              | [] -> let s = !next_slot in incr next_slot; s
            in
            Hashtbl.replace active index s;
            s
      in
      slot, item) rows) rows) in
       [ Ui_parts.int_prop Lui_protocol.HeightValue
           ~value:(reactive (function
             | (first, _) :: _ -> height first
             | [] -> 0) rows) (box ~shrink:0. [])
       ; keyed ~source:slots ~cmp:Int.compare ~key:fst
           ~mount:(fun slot -> Lui_elements.scoped (fun ctx ->
             let item = Signal.own_signal ctx.ui_scope
               (Signal.cutoff ( == ) (Signal.own_signal ctx.ui_scope (Signal.map snd slot))) in
             (render_live item)))
       ; Ui_parts.int_prop Lui_protocol.HeightValue
           ~value:(reactive (fun rows count ->
             let stop = List.fold_left (fun _ (i, _) -> i + 1) 0 rows in
             height (max 0 (count - stop))) rows count) (box ~shrink:0. [])
       ]

(* Class tables have a loaded prefix and a fixed row height. Publish the
   visible slice before paint, using the same row pool as All Pages. *)
let table ~initial_rows ~key_of:_ ~row_height ~items ~on_end ~render_live ~render:_ =
  Lui_elements.custom (fun ctx parent ->
    let own s = Signal.own_signal ctx.Lui_ui.ui_scope s in
    let data = own (Signal.map Array.of_list items) in
    let count = own (Signal.map Array.length data) in
    (* The desktop host resolves the visible band before presenting.
       Reserve the full height, but do not lay out a speculative prefix. *)
    let initial = if table_windows_supported () then 0 else initial_rows in
    let band = Signal.state ctx.ui_scheduler (0, initial) in
    (* Keep revealed editors mounted when the user scrolls back left. *)
    let extent = Signal.state ctx.ui_scheduler (if table_windows_supported () then 0 else max_int) in
    let render_live = render_live (Signal.value extent) in
    let rows = own (Signal.cutoff
      (List.equal (fun (i1, a) (i2, b) -> i1 = i2 && a == b))
      (own (Signal.map2 (fun (first, stop) data ->
        List.init (max 0 (min (Array.length data) stop - first))
          (fun i -> first+i, data.(first+i))) (Signal.value band) data))) in
    let row_height = float row_height in
    let node = Lui_elements.mount ctx ?parent
      (column ~shrink:0. ~min_width:0
        ~data_attrs:(reactive (fun n -> ["data-virt-count", string_of_int n]) count)
        (recycled_rows ctx ~row_height ~rows ~count ~render_live)) in
    Platform.register_dom_handler node ~events:"virt-end" (fun _ _ -> on_end ());
    Signal.on_dispose ctx.ui_scope (fun () -> Platform.unregister_dom_handlers node);
    let span ~y ~height =
      let index x = max 0 (min (Signal.get count) (int_of_float x)) in
      index (floor (-.y /. row_height)), index (ceil ((height -. y) /. row_height)) in
    let row_gap (first, stop) =
      let a, b = Signal.get_state band in
      (* A jump past the table leaves an empty span at either end.
         Keep the current rows until the table comes back into view. *)
      first < stop && (first < a || stop > b) in
    let visible_gap ~right ~y ~height =
      right > Signal.get_state extent || row_gap (span ~y ~height) in
    let update ~right ~y ~h:_ ~height ~pinned:_ =
      let wider = right > Signal.get_state extent in
      if wider then Signal.set extent right;
      let first, stop as visible = span ~y ~height in
      if not (row_gap visible) then wider
      else begin
        let prev_start, prev_stop = Signal.get_state band in
        let available = max 0. (height -. max 0. y) in
        let size =
          if first = 0 then
            int_of_float (ceil (available /. row_height)) + table_window_overscan
          else
            int_of_float (ceil (available /. row_height)) + 2 * table_window_overscan + 1
        in
        let lead =
          if prev_stop = 0 then table_window_overscan
          else if first < prev_start then table_window_overscan + 1
          else max 0 (table_window_overscan - 1)
        in
        let start = max 0 (min (Signal.get count - size) (first - lead)) in
        Signal.set band (start, max stop (start + size));
        true
      end in
    register_view ctx node {visible_gap; update; set_exporting=ignore};
    node)

let windowed ~label:_ ~entry_href:_ ~row_height ~rows ~count ~offset ~request
    ~on_viewport ~key_of:_ ~render:_ ~render_live : t =
 Lui_elements.custom (fun ctx parent ->
  let node =
    Lui_elements.mount ctx ?parent (column ~accessibility_identifier:"all-pages-window" ~shrink:0.
       ~data_attrs:(reactive (fun offset ->
         [ "data-window-offset", string_of_float offset ]) offset)
       (recycled_rows ctx ~row_height ~rows ~count ~render_live)) in
  let geometry = ref None in
  Platform.register_dom_handler node ~events:"virt-window" (fun _ payload ->
    let open Js.Json in
    let fields = Option.get (decodeObject (parseExn (Option.get payload))) in
    let number key = Option.get (Option.bind (Js.Dict.get fields key) decodeNumber) in
    let top, height = number "origin", number "height" in
    if !geometry <> Some (top, height) then begin
      geometry := Some (top, height);
      on_viewport top height ignore
    end;
    Option.iter request (Option.bind (Js.Dict.get fields "offset") decodeNumber));
  Signal.on_dispose ctx.ui_scope (fun () -> Platform.unregister_dom_handlers node);
  node)

let rows_sig ~key ~cmp ~mount ?preview:_ ?(on_end = fun () -> ())
    ?(initial_rows = -1) ?overscan
    ?(on_projection_measure = fun (_ : string) (_ : string) (_ : string) (_ : float) -> ())
    ?(on_projection_width = fun (_ : float) -> ()) ~estimate_size
    (source : 'a list Signal.signal) : t =
 Lui_elements.scoped (fun ctx ->
  (* rows are real children on this backend; overscan is a windowing concept *)
  ignore overscan;
  ignore on_projection_measure;
  ignore on_projection_width;
  let sched = ctx.Lui_ui.ui_scheduler in
  let count_sig = Signal.map List.length source in
  let attrs_sig =
    Logseq_el.attrs_signal count_sig (fun n ->
        [ ("data-virt-count", string_of_int n) ])
  in
  (* Same viewport-owned state as [list]: warmup rows start mounted,
     and the other keys start as a childless spacer. Both retain their
     measured extent when unmounted. The native spine's entry event
     mounts real content when the row approaches the viewport.
     Keyed by row id — index-based gating would dirty every
     downstream signal on a splice. *)
  let initial_rows = clamp_initial_rows ctx initial_rows in
  let eager : (string, unit) Hashtbl.t = Hashtbl.create 64 in
  if initial_rows >= 0 then
    List.iteri
      (fun i it ->
        if i < initial_rows then Hashtbl.replace eager (key it) ())
      (Signal.get source);
  let near_states : (string, bool Signal.state) Hashtbl.t =
    Hashtbl.create 8
  in
  let near_of (k : string) : bool Signal.state =
    match Hashtbl.find_opt near_states k with
    | Some s -> s
    | None ->
        let s = Signal.state sched (Hashtbl.mem eager k) in
        Hashtbl.replace near_states k s;
        s
  in
  let row_mount (item_sig : 'a Signal.signal) : t =
    let k = key (Signal.get item_sig) in
    (* hosts without a lazy-mount spine (GenericHost/SDL) emit every
       row eagerly — the spacer would otherwise latch at 0px forever *)
    if initial_rows < 0 || not (lazy_spine ctx) then
      box  [ mount item_sig ]
    else
      let near = near_of k in
      let ns = (Signal.value (near)) in
      lazy_row ~key:k ~estimate_size:(fun _ -> estimate_size (Signal.get item_sig)) near ns (fun () -> mount item_sig)
  in
  (* TODO(component): same data-virt-count + virt-end dom-event Swift spine
     contract as [list] — stays a logseq-div *)
  (Logseq_el.el  ~events:"virt-end"
     ~attrs_signal_v:attrs_sig
     ~on_dom_event:(fun _name _payload -> on_end ())
     [ Lui_elements.keyed ~source:source ~key ~cmp ~mount:row_mount ]))
